import XCTest
@testable import OnjossCore

final class MetricsTests: XCTestCase {
	private func pair(_ extra: [String: StatValue?] = [:], id: String = "pair") -> Stat {
		var values: [String: StatValue] = [
			"nominated": .bool(true), "localCandidateId": .string("l"), "remoteCandidateId": .string("r"),
			"currentRoundTripTime": .number(0.0423), "bytesSent": .number(1000), "bytesReceived": .number(500),
		]
		for (key, value) in extra { values[key] = value }
		return Stat(type: "candidate-pair", id: id, values: values)
	}

	private func candidate(_ type: String, _ id: String, _ kind: String) -> Stat {
		Stat(type: type, id: id, values: ["candidateType": .string(kind)])
	}

	private func metrics(_ direct: Int64, _ relay: Int64, _ bytes: Int64, _ qualities: Quality?...) -> CallMetrics {
		CallMetrics(
			directSeconds: direct, relaySeconds: relay, relayBytes: bytes, rttMs: qualities.first ?? nil,
			packetLoss: qualities.dropFirst().first ?? nil, jitterMs: qualities.dropFirst(2).first ?? nil)
	}

	func testSumsPathSecondsKeepsRelayBytesAndGivesAverageAndP95Quality() {
		var recorder = MetricsRecorder()
		XCTAssertEqual(recorder.metrics(), metrics(0, 0, 0))
		for i in 1...20 {
			recorder.record(
				MediaSample(
					path: i <= 10 ? .direct : .relay, relayBytes: Int64(i) * 100, rttMs: Double(i) * 10, packetLoss: 0.01,
					jitterMs: 2),
				seconds: 5)
		}
		recorder.record(MediaSample(path: nil), seconds: 5)
		XCTAssertNil(recorder.path)
		XCTAssertEqual(
			recorder.metrics(),
			metrics(50, 50, 2000, Quality(avg: 105, p95: 190), Quality(avg: 0.01, p95: 0.01), Quality(avg: 2, p95: 2)))
	}

	func testTakesThePairTheTransportSelectedNotAnotherNominatedOne() {
		XCTAssertEqual(
			sampleFromStats([
				pair(["localCandidateId": .string("lr")], id: "old"),
				pair(["currentRoundTripTime": .number(0.01)], id: "chosen"),
				Stat(type: "transport", id: "t", values: ["selectedCandidatePairId": .string("chosen")]),
				candidate("local-candidate", "lr", "relay"),
				candidate("local-candidate", "l", "host"),
				candidate("remote-candidate", "r", "host"),
			]),
			MediaSample(path: .direct, rttMs: 10))
		XCTAssertEqual(
			sampleFromStats([Stat(type: "transport", id: "t", values: ["selectedCandidatePairId": .string("gone")])]),
			MediaSample(path: nil))
		// Two stats under one ID: the first is read.
		XCTAssertEqual(
			sampleFromStats([
				pair(["currentRoundTripTime": .number(0.01)], id: "p"),
				pair(["currentRoundTripTime": .number(0.5)], id: "p"),
				Stat(type: "transport", id: "t", values: ["selectedCandidatePairId": .string("p")]),
				candidate("local-candidate", "l", "host"),
				candidate("remote-candidate", "r", "host"),
			]),
			MediaSample(path: .direct, rttMs: 10))
	}

	func testReadsADirectPairWithQualityFromTheReceiverReport() {
		XCTAssertEqual(
			sampleFromStats([
				pair(),
				candidate("local-candidate", "l", "host"),
				candidate("remote-candidate", "r", "srflx"),
				Stat(type: "remote-inbound-rtp", id: "x", values: ["fractionLost": .string("0.02"), "jitter": .number(0.004)]),
			]),
			MediaSample(path: .direct, rttMs: 42.3, packetLoss: 0.02, jitterMs: 4))
	}

	func testCallsTheMediaRelayedIfEitherSelectedCandidateIsARelayCountingItsBytes() {
		XCTAssertEqual(
			sampleFromStats([
				pair([
					"nominated": .bool(false), "selected": .bool(true), "currentRoundTripTime": nil, "bytesReceived": nil,
				]),
				candidate("local-candidate", "l", "host"),
				candidate("remote-candidate", "r", "relay"),
				Stat(type: "remote-inbound-rtp", id: "x", values: ["jitter": .string("n/a"), "fractionLost": .number(.nan)]),
			]),
			MediaSample(path: .relay, relayBytes: 1000))
		XCTAssertEqual(
			sampleFromStats([pair(["bytesSent": .bool(true)]), candidate("local-candidate", "l", "relay")]).relayBytes, 500)
	}

	func testKnowsNothingBeforeAPairIsSelectedAndReadsJitterAsThisSideSeesIt() {
		XCTAssertEqual(sampleFromStats([pair(["nominated": .bool(false)])]), MediaSample(path: nil))
		// A transport that selected nothing yet; a pair marked `selected` (older stacks); numbers as text.
		XCTAssertEqual(
			sampleFromStats([
				Stat(type: "transport", id: "t"),
				Stat(
					type: "candidate-pair", id: "p",
					values: [
						"selected": .bool(true), "currentRoundTripTime": .string("0.012"), "bytesSent": .string("lots"),
					]),
			]),
			MediaSample(path: .direct, rttMs: 12))
		XCTAssertNil(sampleFromStats([pair(["currentRoundTripTime": .string("Infinity")])]).rttMs)
		XCTAssertEqual(
			sampleFromStats([
				pair(), candidate("local-candidate", "l", "host"),
				Stat(type: "inbound-rtp", id: "in", values: ["jitter": .number(0.006)]),
			]).jitterMs, 6)
		// Ids read as text whatever WebRTC typed them as.
		XCTAssertEqual(StatValue.number(1.5).text, "1.5")
		XCTAssertEqual(StatValue.bool(true).text, "true")
	}

	func testReadsLossAsThisSideSeesItWithoutAReportFromThePeer() {
		// An iPhone not sending audio gets no receiver report: what it received gives the loss (iOS, react-native).
		let received = { (values: [String: StatValue]) in
			sampleFromStats([self.pair(), Stat(type: "inbound-rtp", id: "in", values: values)]).packetLoss
		}
		XCTAssertEqual(received(["packetsLost": .number(5), "packetsReceived": .number(95), "jitter": .number(0.002)]), 0.05)
		XCTAssertEqual(received(["packetsLost": .number(-2), "packetsReceived": .string("40")]), 0)
		XCTAssertNil(received(["packetsLost": .number(0), "packetsReceived": .number(0)]))
		XCTAssertNil(received(["packetsReceived": .number(10)]))
		XCTAssertNil(received(["packetsLost": .number(1)]))
		// The peer's report wins when it has one.
		XCTAssertEqual(
			sampleFromStats([
				pair(), Stat(type: "remote-inbound-rtp", id: "x", values: ["fractionLost": .number(0.01)]),
				Stat(type: "inbound-rtp", id: "in", values: ["packetsLost": .number(5), "packetsReceived": .number(95)]),
			]).packetLoss, 0.01)
	}
}
