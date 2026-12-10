import Foundation

/** How often the SDK reads the selected candidate pair while a Call is active. */
public let sampleIntervalMs: Int64 = 5_000

private func quality(_ values: [Double]) -> Quality? {
	guard !values.isEmpty else { return nil }
	let sorted = values.sorted()
	let avg = (values.reduce(0, +) / Double(values.count) * 1000).rounded() / 1000
	let index = min(sorted.count - 1, Int((Double(sorted.count) * 0.95).rounded(.up)) - 1)
	return Quality(avg: avg, p95: sorted[index])
}

/**
 * Turns media samples into the heartbeat's metrics (C06, ADR 0013): seconds on a direct and a relayed path, relay
 * bytes, and RTT, packet loss and jitter as average and p95 since the Call became active.
 */
struct MetricsRecorder {
	private var directSeconds = 0.0
	private var relaySeconds = 0.0
	private var relayBytes: Int64 = 0
	private var rtt: [Double] = []
	private var loss: [Double] = []
	private var jitter: [Double] = []
	private(set) var path: MediaPath?

	mutating func record(_ sample: MediaSample, seconds: Double) {
		if sample.path == .direct { directSeconds += seconds }
		if sample.path == .relay { relaySeconds += seconds }
		path = sample.path
		relayBytes = max(relayBytes, sample.relayBytes)
		if let value = sample.rttMs { rtt.append(value) }
		if let value = sample.packetLoss { loss.append(value) }
		if let value = sample.jitterMs { jitter.append(value) }
	}

	func metrics() -> CallMetrics {
		CallMetrics(
			directSeconds: Int64(directSeconds.rounded()),
			relaySeconds: Int64(relaySeconds.rounded()),
			relayBytes: relayBytes,
			rttMs: quality(rtt),
			packetLoss: quality(loss),
			jitterMs: quality(jitter)
		)
	}
}

/** One WebRTC stats report: its `type`, `id` and members. */
public struct Stat: Sendable {
	public let type: String
	public let id: String
	public let values: [String: StatValue]

	public init(type: String, id: String, values: [String: StatValue] = [:]) {
		self.type = type
		self.id = id
		self.values = values
	}

	public subscript(key: String) -> StatValue? { values[key] }
}

/** A stats member as WebRTC hands it over. */
public enum StatValue: Equatable, Sendable {
	case number(Double)
	case string(String)
	case bool(Bool)

	var number: Double? {
		switch self {
		case .number(let value): value.isFinite ? value : nil
		case .string(let value): Double(value).flatMap { $0.isFinite ? $0 : nil }
		case .bool: nil
		}
	}

	var text: String? {
		switch self {
		case .string(let value): value
		case .number(let value): String(value)
		case .bool(let value): String(value)
		}
	}
}

/**
 * Reads the selected candidate pair from WebRTC stats (docs/calls-plan.md): relayed if either selected candidate is a
 * relay; RTT from the pair, loss and jitter from the receiver reports. libwebrtc names the pair on its transport.
 */
public func sampleFromStats(_ stats: [Stat]) -> MediaSample {
	let byId = Dictionary(stats.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
	let pair: Stat?
	if let transport = stats.first(where: { $0.type == "transport" && $0["selectedCandidatePairId"] != nil }) {
		pair = transport["selectedCandidatePairId"]?.text.flatMap { byId[$0] }
	} else {
		pair = stats.first { $0.type == "candidate-pair" && ($0["nominated"] == .bool(true) || $0["selected"] == .bool(true)) }
	}
	guard let pair else { return MediaSample(path: nil) }
	let relay = [pair["localCandidateId"], pair["remoteCandidateId"]].contains { id in
		id?.text.flatMap { byId[$0] }?["candidateType"] == .string("relay")
	}
	let report = stats.first { $0.type == "remote-inbound-rtp" }
	let inbound = stats.first { $0.type == "inbound-rtp" }
	let bytes = (pair["bytesSent"]?.number ?? 0) + (pair["bytesReceived"]?.number ?? 0)
	// Loss and jitter as the peer saw our stream, else as we see theirs.
	let jitter = report?["jitter"]?.number ?? inbound?["jitter"]?.number
	return MediaSample(
		path: relay ? .relay : .direct,
		relayBytes: relay ? Int64(bytes) : 0,
		rttMs: pair["currentRoundTripTime"]?.number.map { ($0 * 1000 * 10).rounded() / 10 },
		packetLoss: report?["fractionLost"]?.number ?? receivedLoss(inbound),
		jitterMs: jitter.map { $0 * 1000 }
	)
}

/**
 * The share of the peer's packets lost on the way here, since the stream started. libwebrtc has a
 * `remote-inbound-rtp` only once the peer reported on RTP this side sent: none while this side sends no audio (an
 * iPhone whose microphone is not running yet, the Simulator). `inbound-rtp` counts what arrives either way.
 */
private func receivedLoss(_ inbound: Stat?) -> Double? {
	guard let lost = inbound?["packetsLost"]?.number, let received = inbound?["packetsReceived"]?.number else {
		return nil
	}
	// Negative when duplicates outnumber losses.
	let missing = max(lost, 0)
	return missing + received > 0 ? missing / (missing + received) : nil
}
