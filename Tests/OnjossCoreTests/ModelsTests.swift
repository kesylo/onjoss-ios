import XCTest
@testable import OnjossCore

final class ModelsTests: XCTestCase {
	private let pushSchema = ProtocolJson.protocolJson["push"]!["payload"]!

	func testEncodesAPushAsAFlatStringMapAndDecodesItBack() throws {
		let payload = PushPayload(
			callId: "c1", kind: "ring", callerEndUserId: "user:1", callerName: "Ada",
			callerAvatar: "https://example.com/a.png", ringsUntil: 1_700_000_065_000)
		let data = payload.encode()
		XCTAssertEqual(
			data,
			[
				"onjoss": "1", "callId": "c1", "kind": "ring", "callerEndUserId": "user:1", "callerName": "Ada",
				"callerAvatar": "https://example.com/a.png", "ringsUntil": "1700000065000",
			])
		XCTAssertEqual(PushPayload.decode(data), payload)
		var fields: [String: JSON] = [:]
		for (key, value) in data where key != "onjoss" {
			fields[key] = key == "ringsUntil" ? .number(Double(value)!) : .string(value)
		}
		XCTAssertEqual(ProtocolJson.violations(pushSchema, .object(fields)), [])
	}

	func testMarksAConnectionTestAndLeavesOutWhatAPushDoesNotCarry() {
		let test = PushPayload(callId: "t1", kind: "ring", connectionTest: true)
		XCTAssertEqual(test.encode(), ["onjoss": "1", "callId": "t1", "kind": "ring", "connectionTest": "1"])
		XCTAssertEqual(PushPayload.decode(test.encode()), test)
		var no = test.encode()
		no["connectionTest"] = "no"
		XCTAssertEqual(PushPayload.decode(no), PushPayload(callId: "t1", kind: "ring"))
		XCTAssertEqual(
			PushPayload.decode(["onjoss": "1", "callId": "c1", "kind": "stop"]), PushPayload(callId: "c1", kind: "stop"))
		for until in ["soon", "Infinity"] {
			XCTAssertEqual(
				PushPayload.decode(["onjoss": "1", "callId": "c1", "kind": "ring", "ringsUntil": until]),
				PushPayload(callId: "c1", kind: "ring"))
		}
	}

	func testIgnoresMessagesThatAreNotOnjossPushesInThisFormat() {
		XCTAssertNil(PushPayload.decode(["title": "Promo"]))
		XCTAssertNil(PushPayload.decode(["onjoss": "2", "callId": "c1", "kind": "ring"]))
		XCTAssertNil(PushPayload.decode(["onjoss": "1", "kind": "ring"]))
		XCTAssertNil(PushPayload.decode(["onjoss": "1", "callId": "", "kind": "ring"]))
		XCTAssertNil(PushPayload.decode(["onjoss": "1", "callId": "c1", "kind": "video"]))
	}

	func testReadsACallLinkUpdateTheProtocolDescribes() throws {
		let text = """
			{"callId":"k1","role":"callee","state":"active","endReason":null,"peerEndUserId":"alice",
			"ice":{"iceTransportPolicy":"relay","iceServers":[{"urls":["turn:t"],"username":"u","credential":"c"}],"expiresAt":1.5},
			"negotiation":2,"signals":[{"id":"s1","kind":"offer","generation":2,"sdp":"v=0"},
			{"id":"s2","kind":"candidates","generation":2,"candidates":["{}"]}],"later":true}
			"""
		let reply: WatchReply = try JSON(parsing: text).read()
		XCTAssertEqual(reply.state, .active)
		XCTAssertEqual(reply.role, .callee)
		XCTAssertEqual(reply.ice?.iceTransportPolicy, "relay")
		XCTAssertEqual(reply.signals.map(\.kind), [.offer, .candidates])
		XCTAssertEqual(
			reply.call,
			CallReply(callId: "k1", role: .callee, state: .active, peerEndUserId: "alice", ice: reply.ice))
		var back = try JSON(encoding: reply).fields
		back["endReason"] = .null
		XCTAssertEqual(ProtocolJson.violations(ProtocolJson.function("watch")["returns"]!, .object(back)), [])
	}

	func testReadsWholeNumbersConvexWritesAsFloats() throws {
		let reply: WatchReply = try JSON(
			parsing: """
				{"callId":"k1","role":"caller","state":"active","endReason":null,"peerEndUserId":"b","ice":null,
				"negotiation":2.0,"signals":[{"id":"s","kind":"offer","generation":2.0,"sdp":"v=0"}]}
				""").read()
		XCTAssertEqual(reply.negotiation, 2)
		XCTAssertEqual(reply.signals.first?.generation, 2)
		XCTAssertEqual(try JSON(encoding: reply.signals[0]).description, #"{"generation":2,"id":"s","kind":"offer","sdp":"v=0"}"#)
		XCTAssertThrowsError(try JSON(parsing: #"{"id":"s","kind":"offer","generation":2.5}"#).read(Signal.self))
	}

	func testWritesEndReasonsAndStatesAsTheProtocolNamesThemAndRefusesUnknownOnes() throws {
		let ended = CallReply(callId: "k1", role: .caller, state: .ended, endReason: .answeredElsewhere, peerEndUserId: "b")
		let json = try JSON(encoding: ended)
		XCTAssertEqual(json["endReason"], "answered_elsewhere")
		XCTAssertEqual(json["state"], "ended")
		XCTAssertEqual(json["role"], "caller")
		XCTAssertThrowsError(
			try JSON(parsing: #"{"callId":"k","role":"caller","state":"paused","peerEndUserId":"b"}"#).read(CallReply.self))
		XCTAssertEqual(ControlMessage(rawValue: "mute"), .mute)
		XCTAssertNil(ControlMessage(rawValue: "reboot"))
	}

	func testHoldsAnyJsonValueAndLeavesOutNilArguments() throws {
		let value: JSON = ["a": [1, 2.5, true, nil, "x"], "b": ["c": "d"]]
		XCTAssertEqual(try JSON(parsing: value.description), value)
		XCTAssertEqual(value.description, #"{"a":[1,2.5,true,null,"x"],"b":{"c":"d"}}"#)
		XCTAssertNil(value["a"]?["c"])
		XCTAssertNil(JSON.number(1).stringValue)
		XCTAssertTrue(JSON.null.isNull)
		XCTAssertEqual(args(["a": "x", "b": nil, "c": (nil as String?).json, "d": ("y" as String?).json]), ["a": "x", "d": "y"])
	}

	func testRedactsSdpAddressesAndSecretsFromErrorReports() {
		XCTAssertEqual(redact("offer failed: v=0\r\no=- 1 2 IN IP4 127.0.0.1"), "offer failed: [sdp]")
		XCTAssertEqual(redact("peer 192.168.1.20 and fe80::1:2:3 unreachable"), "peer [ip] and [ip] unreachable")
		XCTAssertEqual(redact("at 12:30:45 from 2001:db8:0:0:0:0:0:1"), "at 12:30:45 from [ip]")
		XCTAssertEqual(
			redact("token eyJhbGc.eyJzdWI.sig, odc_abc, onjoss_sk.key_x.y, Bearer abc"),
			"token [secret], [secret], [secret], [secret]")
		XCTAssertEqual(redact(String(repeating: "x", count: 600)).count, 500)
		XCTAssertEqual(redact(String(repeating: "x", count: 3000), max: 2000).count, 2000)
		// Counted in UTF-16 as the backend does, never splitting an emoji.
		XCTAssertEqual(prefix("ab😀c", utf16: 3), "ab")
		XCTAssertEqual(prefix("ab😀c", utf16: 4), "ab😀")
	}

	func testMapsRefusalCodesUnknownOnesToUnknown() {
		XCTAssertEqual(ErrorCodes.of("company_suspended"), "company_suspended")
		XCTAssertEqual(ErrorCodes.of("brand_new"), "unknown")
		XCTAssertEqual(ErrorCodes.of(nil), "unknown")
		let error = OnjossError("rate_limited", retryAfter: 2)
		XCTAssertEqual(error.description, "Onjoss refused: rate_limited")
		XCTAssertEqual(error.retryAfter, 2)
		XCTAssertEqual((error as Error).onjossCode, "rate_limited")
		XCTAssertNil((Boom() as Error).onjossCode)
	}

	func testReadsJsonValuesOnlyOfTheirOwnKind() {
		let text: JSON = "1"
		XCTAssertNil(text.intValue)
		XCTAssertNil(JSON.number(1.5).intValue)
		XCTAssertNil(JSON.number(1e16).intValue)
		XCTAssertEqual(JSON.number(-3).intValue, -3)
		XCTAssertNil(text.boolValue)
		XCTAssertEqual(text.fields, [:])
		XCTAssertEqual((["a": true] as JSON).fields, ["a": true])
		// The last of a repeated key wins, as in a JSON object.
		XCTAssertEqual(JSON(dictionaryLiteral: ("a", 1), ("a", 2)), ["a": 2])
	}

	func testBuildsIceServersForTheApp() {
		let server = IceServer(urls: ["turn:relay.onjoss.app"], username: "u", credential: "c")
		XCTAssertEqual(server.urls, ["turn:relay.onjoss.app"])
		XCTAssertNil(IceServer(urls: []).username)
	}

	@MainActor
	func testReadsTheWallClock() {
		let now = SystemClock().now()
		XCTAssertGreaterThan(now, 1_700_000_000_000)
	}
}
