import XCTest
@testable import OnjossCore

/** A clock that records each wait and returns at once. */
@MainActor
private final class Waits: Clock {
	var waits: [Int64] = []
	func now() -> Int64 { 0 }
	func sleep(ms: Int64) async throws { waits.append(ms) }
}

/** One opened Call link, as convex-swift would hold it. */
@MainActor
private final class Opened {
	let callId: String
	let token: String
	let value: @MainActor (JSON) -> Void
	let error: @MainActor (Error) -> Void
	var closed = 0

	init(_ callId: String, _ token: String, _ value: @escaping @MainActor (JSON) -> Void,
		_ error: @escaping @MainActor (Error) -> Void) {
		self.callId = callId
		self.token = token
		self.value = value
		self.error = error
	}
}

@MainActor
private final class Opener: CallLinkOpener {
	var opened: [Opened] = []

	func open(
		callId: String, token: String, onValue: @escaping @MainActor (JSON) -> Void,
		onError: @escaping @MainActor (Error) -> Void
	) -> CallLink {
		let link = Opened(callId, token, onValue, onError)
		opened.append(link)
		return CallLink { link.closed += 1 }
	}
}

@MainActor
final class HttpTransportTests: XCTestCase {
	private let clock = Waits()
	private let opener = Opener()
	private var sdk = "ios/1.0.0"
	private lazy var transport = HttpTransport(
		convexUrl: "https://api.test/api-host", siteUrl: "https://api.test/site", linkOpener: opener,
		sdk: { [unowned self] in sdk }, session: StubHttp.session(), clock: clock, random: { 0.5 })

	override func setUp() { StubHttp.reset() }

	private func reply(_ status: Int, _ body: String, _ headers: [String: String] = [:]) {
		StubHttp.enqueue(.init(status: status, body: body, headers: headers))
	}

	private func success(_ value: String) { reply(200, #"{"status":"success","value":\#(value),"logLines":[]}"#) }

	private func failure(_ message: String, data: String? = nil) {
		let extra = data.map { #","errorData":\#($0)"# } ?? ""
		reply(560, #"{"status":"error","errorMessage":"\#(message)"\#(extra)}"#)
	}

	private func body(_ seen: StubHttp.Seen) throws -> JSON { try JSON(parsing: seen.body) }

	func testExchangesTokensOverHttpWithSdkAndProtocolHeadersReadingTheDeprecationFlag() async throws {
		reply(200, #"{"token":"t","expiresAt":1.0,"deviceId":"d1","deviceCredential":"odc"}"#,
			["Onjoss-Deprecation": "2@2027-03-01"])
		reply(200, #"{"token":"t2","expiresAt":2,"deviceId":"d1"}"#)
		let session = try await transport.exchangeSession("s")
		XCTAssertEqual(session, TokenGrant(token: "t", expiresAt: 1, deviceId: "d1", deviceCredential: "odc",
			deprecation: "2@2027-03-01"))
		let device = try await transport.exchangeDevice(DeviceCredential(deviceId: "d1", credential: "odc"))
		XCTAssertEqual(device, TokenGrant(token: "t2", expiresAt: 2, deviceId: "d1"))
		let first = StubHttp.take()
		XCTAssertEqual(first.path, "/site/v1/session")
		XCTAssertEqual(first.method, "POST")
		XCTAssertEqual(first.headers["Onjoss-Sdk"], "ios/1.0.0")
		XCTAssertEqual(first.headers["Onjoss-Protocol"], "1")
		XCTAssertEqual(first.headers["Content-Type"], "application/json")
		XCTAssertNil(first.headers["Authorization"])
		XCTAssertEqual(try body(first), ["sessionToken": "s"])
		let second = StubHttp.take()
		XCTAssertEqual(second.path, "/site/v1/device-token")
		XCTAssertEqual(try body(second), ["deviceId": "d1", "credential": "odc"])
	}

	func testNamesTheSdkGivenAtEachRequestSoAWrappingSdkRenamedAfterConfigureAppliesAtOnce() async throws {
		reply(200, #"{"token":"t","expiresAt":1,"deviceId":"d1"}"#)
		reply(200, #"{"token":"t","expiresAt":1,"deviceId":"d1"}"#)
		_ = try await transport.exchangeSession("s")
		sdk = "flutter/2.0.0"
		_ = try await transport.exchangeSession("s")
		XCTAssertEqual(StubHttp.take().headers["Onjoss-Sdk"], "ios/1.0.0")
		XCTAssertEqual(StubHttp.take().headers["Onjoss-Sdk"], "flutter/2.0.0")
	}

	func testTurnsRefusedExchangesIntoOnjossError() async {
		let credential = DeviceCredential(deviceId: "d", credential: "c")
		reply(401, #"{"error":{"code":"device_revoked"}}"#)
		var code = await codeOf { _ = try await self.transport.exchangeDevice(credential) }
		XCTAssertEqual(code, "device_revoked")
		for (status, body) in [(502, "Bad gateway"), (200, #"{"token":1}"#), (400, #"{"error":null}"#)] {
			reply(status, body)
			code = await codeOf { _ = try await self.transport.exchangeSession("s") }
			XCTAssertEqual(code, "unknown", body)
		}
	}

	func testCallsQueriesAndMutationsByPathWithTheDeviceJwt() async throws {
		success("null")
		success(#"{"callId":"k1"}"#)
		let current = try await transport.request(.current, [:], token: "jwt1")
		XCTAssertEqual(current, .null)
		let invited = try await transport.request(.invite, ["grant": "g"], token: "jwt2")
		XCTAssertEqual(invited, ["callId": "k1"])
		let query = StubHttp.take()
		XCTAssertEqual(query.path, "/api-host/api/query")
		XCTAssertEqual(query.headers["Authorization"], "Bearer jwt1")
		XCTAssertNil(query.headers["Onjoss-Sdk"])
		XCTAssertEqual(try body(query), ["path": "v1/calls:current", "args": [:], "format": "json"])
		let mutation = StubHttp.take()
		XCTAssertEqual(mutation.path, "/api-host/api/mutation")
		XCTAssertEqual(mutation.headers["Authorization"], "Bearer jwt2")
		XCTAssertEqual(try body(mutation), ["path": "v1/calls:invite", "args": ["grant": "g"], "format": "json"])
	}

	func testRetriesAWriteConflictWithGrowingRandomWaitsThenGivesUp() async throws {
		for _ in 0..<2 { failure("Mutation failed: OptimisticConcurrencyControlFailure") }
		success(#""admitted""#)
		let admitted = try await transport.request(.invite, [:], token: "j")
		XCTAssertEqual(admitted, "admitted")
		XCTAssertEqual(clock.waits, [100, 200])
		for _ in 0..<5 { failure("OptimisticConcurrencyControlFailure") }
		let code = await codeOf { _ = try await self.transport.request(.invite, [:], token: "j") }
		XCTAssertEqual(code, "OptimisticConcurrencyControlFailure")
		XCTAssertEqual(clock.waits, [100, 200, 100, 200, 400, 800])
	}

	func testMapsRefusalsAndRejectedTokensAndPassesOtherErrorsOn() async throws {
		failure("Uncaught ConvexError", data: #"{"code":"rate_limited","retryAfter":3}"#)
		do {
			_ = try await transport.request(.invite, [:], token: "j")
			XCTFail("expected a refusal")
		} catch let error as OnjossError {
			XCTAssertEqual(error, OnjossError("rate_limited", retryAfter: 3))
		}
		failure("Uncaught ConvexError", data: #"{"code":"not_a_code"}"#)
		failure("Uncaught ConvexError", data: #""just text""#)
		reply(401, #"{"code":"Unauthenticated","message":"Could not verify OIDC token claim"}"#)
		reply(500, #"{"status":"error"}"#)
		var codes: [String?] = []
		for _ in 0..<4 { codes.append(await codeOf { _ = try await self.transport.request(.end, [:], token: "j") }) }
		XCTAssertEqual(codes, ["unknown", "unknown", "not_signed_in", #"{"status":"error"}"#])
		let unreachable = HttpTransport(
			convexUrl: "http://127.0.0.1:1", siteUrl: "http://127.0.0.1:1", linkOpener: opener)
		do {
			_ = try await unreachable.request(.end, [:], token: "j")
			XCTFail("expected a network failure")
		} catch {
			XCTAssertTrue(error is URLError, "\(error)")
		}
	}

	func testCancelsARequestWhoseCallerGaveUp() async {
		StubHttp.enqueue(.init(status: 200, body: "", hangs: true))
		let asking = Task { try await transport.request(.me, [:], token: "j") }
		try? await Task.sleep(nanoseconds: 50_000_000)
		asking.cancel()
		let result = await asking.result
		XCTAssertThrowsError(try result.get())
	}

	func testOpensOneSubscriptionPerCallLinkReadsItsValuesAndCountsItUntilClosed() throws {
		var updates: [WatchReply] = []
		var errors: [Error] = []
		let link = try transport.openCallLink(
			callId: "c1", token: "jwt", onUpdate: { updates.append($0) }, onError: { errors.append($0) })
		XCTAssertEqual(transport.openConnections(), 1)
		XCTAssertEqual(opener.opened.count, 1)
		let opened = opener.opened[0]
		XCTAssertEqual([opened.callId, opened.token], ["c1", "jwt"])
		opened.value(try JSON(parsing: #"""
			{"callId":"c1","role":"callee","state":"ringing","endReason":null,"peerEndUserId":"a","ice":null,
			"negotiation":0,"signals":[]}
			"""#))
		XCTAssertEqual(updates.map(\.state), [.ringing])
		opened.value(["callId": "c1"])
		XCTAssertTrue(errors.removeFirst() is DecodingError)
		opened.error(ConvexFailure("Uncaught ConvexError", data: ["code": "not_found"]))
		XCTAssertEqual(errors.map(\.onjossCode), ["not_found"])
		link.close()
		link.close()
		XCTAssertEqual(transport.openConnections(), 0)
		XCTAssertEqual(opened.closed, 1)
	}

	func testPostsErrorReportsWithTheDeviceJwt() async throws {
		reply(204, "")
		try await transport.reportError(ErrorReport(kind: "ice_failed", message: "x"), token: "jwt")
		let posted = StubHttp.take()
		XCTAssertEqual(posted.path, "/site/v1/errors")
		XCTAssertEqual(posted.headers["Authorization"], "Bearer jwt")
		XCTAssertEqual(posted.headers["Onjoss-Sdk"], "ios/1.0.0")
		XCTAssertEqual(try body(posted), ["kind": "ice_failed", "message": "x"])
	}

	func testWaitsForRealBetweenRetriesByDefault() async throws {
		let real = HttpTransport(
			convexUrl: "https://api.test/c", siteUrl: "unused", linkOpener: opener, session: StubHttp.session())
		failure("OptimisticConcurrencyControlFailure")
		success("1")
		let value = try await real.request(.end, [:], token: "j")
		XCTAssertEqual(value, 1)
	}

	func testNamesThisSdkByDefault() async throws {
		let plain = HttpTransport(
			convexUrl: "https://api.test/c", siteUrl: "https://api.test/site", linkOpener: opener,
			session: StubHttp.session())
		reply(200, #"{"token":"t","expiresAt":1,"deviceId":"d1"}"#)
		_ = try await plain.exchangeSession("s")
		XCTAssertEqual(StubHttp.take().headers["Onjoss-Sdk"], "ios/\(OnjossSdk.version)")
	}

	func testPassesAnythingThatIsNotAConvexRefusalOnAsItIs() {
		let error = URLError(.notConnectedToInternet)
		XCTAssertEqual(refusal(error) as? URLError, error)
		XCTAssertEqual(refusal(ConvexFailure("boom")).localizedDescription, ConvexFailure("boom").localizedDescription)
		XCTAssertEqual("\(ConvexFailure("boom"))", "boom")
	}
}
