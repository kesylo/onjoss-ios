@testable import OnjossCore

func reply(role: Role = .caller, state: CallState = .ringing, endReason: EndReason? = nil) -> CallReply {
	CallReply(
		callId: "c1", role: role, state: state, endReason: endReason, peerEndUserId: "bob",
		ice: IceConfiguration(iceTransportPolicy: "all", iceServers: [], expiresAt: 0))
}

func watch(role: Role = .caller, state: CallState = .ringing, negotiation: Int = 0, signals: [Signal] = []) -> WatchReply {
	WatchReply(
		callId: "c1", role: role, state: state, peerEndUserId: "bob",
		ice: IceConfiguration(iceTransportPolicy: "all", iceServers: [], expiresAt: 0), negotiation: negotiation,
		signals: signals)
}

extension CallReply {
	var json: JSON { try! JSON(encoding: self) }
}

@MainActor
final class ScriptedLink {
	let update: @MainActor (WatchReply) -> Void
	let error: @MainActor (Error) -> Void
	var closed = false

	init(update: @escaping @MainActor (WatchReply) -> Void, error: @escaping @MainActor (Error) -> Void) {
		self.update = update
		self.error = error
	}
}

/** A Transport whose replies each test scripts per function; the Call link's callbacks are exposed. */
@MainActor
final class Scripted: Transport {
	private let clock: Clock
	var requests: [(fn: SdkFunction, args: [String: JSON])] = []
	var links: [ScriptedLink] = []
	var reports: [ErrorReport] = []
	/** `session` or `device`, per exchange. */
	var exchanges: [String] = []
	var sessionGate: Deferred<Bool>?
	var signedOut = false
	var openFails: Error?
	var reportFails: Error?
	var handlers: [SdkFunction: ([String: JSON]) async throws -> JSON] = [
		.signal: { _ in .null },
		.report: { args in
			let connected = args["connected"]?.boolValue == true
			return reply(state: connected ? .active : .ended, endReason: connected ? nil : .connectionFailed).json
		},
	]

	init(clock: Clock) { self.clock = clock }

	func exchangeSession(_ sessionToken: String) async throws -> TokenGrant {
		exchanges.append("session")
		if let sessionGate { _ = try await sessionGate.value() }
		if signedOut { throw Boom("signed out") }
		return TokenGrant(token: "t", expiresAt: clock.now() + 900_000, deviceId: "d1", deviceCredential: "cred")
	}

	func exchangeDevice(_ device: DeviceCredential) async throws -> TokenGrant {
		exchanges.append("device")
		return TokenGrant(token: "t2", expiresAt: clock.now() + 900_000, deviceId: "d1")
	}

	func request(_ fn: SdkFunction, _ args: [String: JSON], token: String) async throws -> JSON {
		requests.append((fn, args))
		let violations = ProtocolJson.violations(ProtocolJson.function(fn.key)["args"]!, .object(args))
		precondition(violations.isEmpty, "\(fn.key) args: \(violations)")
		guard let handler = handlers[fn] else { throw Boom("unscripted \(fn.key)") }
		return try await handler(args)
	}

	func openCallLink(
		callId: String, token: String, onUpdate: @escaping @MainActor (WatchReply) -> Void,
		onError: @escaping @MainActor (Error) -> Void
	) throws -> CallLink {
		if let openFails { throw openFails }
		let link = ScriptedLink(update: onUpdate, error: onError)
		links.append(link)
		return CallLink { MainActor.assumeIsolated { link.closed = true } }
	}

	func reportError(_ report: ErrorReport, token: String) async throws {
		if let reportFails { throw reportFails }
		reports.append(report)
	}

	func openConnections() -> Int { links.filter { !$0.closed }.count }
}

/** A peer connection driven by the test: events are emitted by hand. */
@MainActor
final class ManualPeer: PeerConnection {
	let audio: Bool
	var calls: [String] = []
	var candidates: [String] = []
	var candidate: @MainActor (String?) -> Void = { _ in }
	var state: @MainActor (ConnectionState) -> Void = { _ in }
	var control: @MainActor (ControlMessage) -> Void = { _ in }
	var answerGate: Deferred<Bool>?
	var addGate: Deferred<Bool>?
	var addFails: Error?
	var negotiationFails: Error?
	var offerGate: Deferred<Bool>?
	var sampleResult: () async throws -> MediaSample = { MediaSample(path: .relay, relayBytes: 10, rttMs: 50) }
	var muted: Bool?
	var closed = false

	init(audio: Bool = true) { self.audio = audio }

	func createOffer() async throws -> String {
		calls.append("createOffer")
		if let offerGate { _ = try await offerGate.value() }
		if let negotiationFails { throw negotiationFails }
		return "offer-sdp"
	}

	func acceptOffer(_ sdp: String) async throws -> String {
		calls.append("acceptOffer:\(sdp)")
		if let negotiationFails { throw negotiationFails }
		return "answer-sdp"
	}

	func acceptAnswer(_ sdp: String) async throws {
		calls.append("acceptAnswer:\(sdp)")
		if let answerGate { _ = try await answerGate.value() }
	}

	func addCandidate(_ candidate: String) async throws {
		if let addFails { throw addFails }
		if let addGate { _ = try await addGate.value() }
		candidates.append(candidate)
	}

	func onCandidate(_ listener: @escaping @MainActor (String?) -> Void) { candidate = listener }
	func onStateChange(_ listener: @escaping @MainActor (ConnectionState) -> Void) { state = listener }
	func sendControl(_ message: ControlMessage) { calls.append("control:\(message.rawValue)") }
	func onControl(_ listener: @escaping @MainActor (ControlMessage) -> Void) { control = listener }
	func sample() async throws -> MediaSample { try await sampleResult() }
	func setMuted(_ muted: Bool) { self.muted = muted }
	func close() { closed = true }
}
