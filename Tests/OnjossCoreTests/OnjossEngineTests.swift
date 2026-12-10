import XCTest
@testable import OnjossCore

/** `Onjoss` on one phone: configure, start, pushes, commands and CallKit (ADR 0048). */
@MainActor
final class OnjossEngineTests: XCTestCase {
	private var w: World!

	override func setUp() { w = World() }

	private func settle(_ ms: Int64 = 1_000) async { await w.settle(ms) }
	private var lastLog: String { w.media.logs.last?.message ?? "" }

	private func ringing() async throws -> (EngineApp, EngineApp) {
		let alice = try await EngineApp(w, "alice").ready()
		let bob = try await EngineApp(w, "bob").ready()
		try await alice.engine.call("bob", displayName: "Bob B.")
		await bob.deliverPushes()
		await settle(10)
		return (alice, bob)
	}

	func testRefusesCommandsBeforeConfigureHoldsNoConnectionAndStillTellsOtherPushesApart() async throws {
		let app = EngineApp(w, "alice")
		var code = await codeOf { try await app.engine.call("bob") }
		XCTAssertEqual(code, "not_configured")
		code = await codeOf { try await app.engine.start() }
		XCTAssertEqual(code, "not_configured")
		code = await codeOf { try app.engine.voipPush([:]) {} }
		XCTAssertEqual(code, "not_configured")
		XCTAssertEqual(app.engine.openConnections(), 0)
		let handled = try await app.engine.handlePush(["from": "someone else"])
		XCTAssertFalse(handled)
		app.engine.voipTokenChanged()
		XCTAssertFalse(app.engine.state.configured)
	}

	func testUsesTheProductionAddressesByDefaultIgnoresARepeatAndRefusesAnotherEnvironment() throws {
		let app = EngineApp(w, "alice")
		try app.engine.configure(OnjossConfig(environmentId: "env_1"))
		try app.engine.configure(OnjossConfig(environmentId: "env_1"))
		XCTAssertEqual(app.urls, [[defaultApiUrl, defaultSiteUrl]])
		XCTAssertThrowsError(try app.engine.configure(OnjossConfig(environmentId: "env_2"))) {
			XCTAssertEqual($0.onjossCode, "invalid_argument")
		}
		XCTAssertTrue(app.engine.state.configured)
		let other = EngineApp(w, "bob")
		try other.engine.configure(
			OnjossConfig(environmentId: "env_1", apiUrl: "http://127.0.0.1:13210", siteUrl: "http://127.0.0.1:13211"))
		XCTAssertEqual(other.urls, [["http://127.0.0.1:13210", "http://127.0.0.1:13211"]])
	}

	func testStartsOnceCallKitSignInOneRegistrationWithTheVoipTokenAndNoConnection() async throws {
		let app = try await EngineApp(w, "alice").ready()
		try await app.engine.start()
		XCTAssertTrue(app.engine.state.signedIn)
		XCTAssertNotNil(app.engine.state.deviceId)
		XCTAssertEqual(app.callKit.take(), ["setup"])
		let register = w.onjoss.sentOf(.register)
		XCTAssertEqual(register.count, 1)
		XCTAssertEqual(register.first?.args["platform"], "ios")
		XCTAssertEqual(register.first?.args["appIdentifier"], "app.demo")
		XCTAssertEqual(register.first?.args["voipToken"], "voip-1")
		XCTAssertEqual(app.engine.openConnections(), 0)
	}

	func testJoinsAStartAlreadyUnderWay() async throws {
		let app = EngineApp(w, "alice")
		let gate = Deferred<Bool>()
		app.handlers.sessionGate = gate
		try app.engine.configure(OnjossConfig(environmentId: "env_1"))
		app.engine.setHandlers(app.handlers)
		let first = Task { try await app.engine.start() }
		await w.clock.settle()
		let second = Task { try await app.engine.start() }
		await w.clock.settle()
		gate.complete(true)
		try await first.value
		try await second.value
		XCTAssertEqual(w.onjoss.sentOf(.register).count, 1)
	}

	func testReportsAFailedStartWithItsStepAndTriesAgainOnTheNext() async throws {
		let app = EngineApp(w, "alice")
		app.handlers.sessionFails = Boom("backend down")
		try await app.ready()
		XCTAssertFalse(app.engine.state.signedIn)
		XCTAssertEqual(w.media.logs.last?.level, .error)
		XCTAssertTrue(lastLog.hasPrefix("start_failed (sign_in): Error: backend down\n"), lastLog)
		app.handlers.sessionFails = nil
		try await app.engine.start()
		XCTAssertTrue(app.engine.state.signedIn)
	}

	func testAStartCancelledWithItsCallerIsNotReportedTheNextOneRuns() async throws {
		let app = EngineApp(w, "alice")
		app.handlers.sessionFails = CancellationError()
		try await app.ready()
		XCTAssertFalse(w.media.logs.contains { $0.message.hasPrefix("start_failed") })
		app.handlers.sessionFails = nil
		try await app.engine.start()
		XCTAssertTrue(app.engine.state.signedIn)
	}

	func testNeedsTheAppsHandlersToSignInANewDevice() async throws {
		let app = EngineApp(w, "alice")
		try app.engine.configure(OnjossConfig(environmentId: "env_1"))
		try await app.engine.start()
		XCTAssertTrue(lastLog.hasPrefix("start_failed (sign_in): Onjoss refused: not_signed_in"), lastLog)
		XCTAssertFalse(lastLog.contains("\n"))
		app.engine.setHandlers(app.handlers)
		try await app.engine.start()
		let code = await codeOf {
			try await app.engine.end()
			try await app.engine.decline()
		}
		XCTAssertEqual(code, "not_found")
	}

	func testRegistersAgainUnderTheSdkVersionGivenAfterConfigureAsFlutterNamesItsOwnOnAnUpdate() async throws {
		let app = try await EngineApp(w, "alice").ready()
		app.sdk = "flutter/10.0.0"
		app.engine.voipTokenChanged()
		await w.clock.settle()
		XCTAssertEqual(w.onjoss.sentOf(.register).count, 2)
	}

	func testNamesThisSdkVersionByDefault() {
		let app = EngineApp(w, "alice")
		let deps = OnjossDeps(
			appVersion: "1", appIdentifier: "app.demo", language: "en", createTransport: { [w] _, _ in w!.onjoss },
			platform: app.platform, credentialStore: { _ in MemoryStore() }, callKit: app.callKit,
			permissions: app.permissions, voipToken: { nil })
		XCTAssertEqual(deps.sdk(), "ios/\(OnjossSdk.version)")
	}

	func testRegistersARotatedTokenOnlyOnceSignedIn() async throws {
		let app = EngineApp(w, "alice")
		let gate = Deferred<Bool>()
		app.handlers.sessionGate = gate
		try app.engine.configure(OnjossConfig(environmentId: "env_1"))
		app.engine.setHandlers(app.handlers)
		let starting = Task { try await app.engine.start() }
		await w.clock.settle()
		app.engine.voipTokenChanged()
		gate.complete(true)
		try await starting.value
		await w.clock.settle()
		XCTAssertEqual(w.onjoss.sentOf(.register).count, 1)
	}

	func testTakesAStopPushAndRefusesAnAnswerWithoutACall() async throws {
		let app = try await EngineApp(w, "alice").ready()
		let handled = try await app.engine.handlePush(PushPayload(callId: "gone", kind: "stop").encode())
		XCTAssertTrue(handled)
		let code = await codeOf { try await app.engine.accept() }
		XCTAssertEqual(code, "not_found")
	}

	func testNamesAndTimesTheNextCallAfresh() async throws {
		let (alice, bob) = try await ringing()
		try await bob.engine.accept()
		await settle()
		try await alice.engine.end()
		await settle()
		try await alice.engine.call("bob")
		await bob.deliverPushes()
		XCTAssertEqual(bob.call?.peerName, "Alice A.")
		XCTAssertEqual(bob.call?.state, .ringing)
		XCTAssertNil(bob.call?.connectedAt)
	}

	func testPlacesACallWithItsDisplayNameTimesItFromWhenItConnectsAndKeepsThatTime() async throws {
		let (alice, bob) = try await ringing()
		XCTAssertEqual(alice.call?.peerName, "Bob B.")
		XCTAssertEqual(bob.call?.peerName, "Alice A.")
		XCTAssertTrue(alice.callKit.take().contains("outgoing bob Bob B."))
		XCTAssertTrue(bob.callKit.take().contains("incoming alice Alice A."))
		XCTAssertNil(alice.call?.connectedAt)
		var heard: [OnjossSnapshot] = []
		let stop = alice.engine.observe { heard.append($0) }
		try await bob.engine.accept()
		await settle()
		let connectedAt = try XCTUnwrap(alice.call?.connectedAt)
		XCTAssertFalse(heard.isEmpty)
		stop()
		let count = heard.count
		XCTAssertEqual(alice.callKit.take(), ["connected"])
		XCTAssertEqual(bob.callKit.take(), ["answer"])
		XCTAssertEqual(bob.call?.audioRoute, .earpiece)
		try await alice.engine.end()
		await settle()
		XCTAssertEqual(heard.count, count)
		XCTAssertEqual(alice.call?.connectedAt, connectedAt)
		XCTAssertEqual(alice.callKit.take(), ["end"])
		XCTAssertEqual(bob.callKit.take(), ["ended remoteEnded"])
	}

	func testNamesTheCalleeByEndUserIdWithoutADisplayNameAndForgetsTheNameWhenTheInviteFails() async throws {
		let alice = try await EngineApp(w, "alice").ready()
		try await EngineApp(w, "bob").ready()
		try await alice.engine.call("bob")
		await settle(10)
		XCTAssertNil(alice.call?.peerName)
		XCTAssertTrue(alice.callKit.take().contains("outgoing bob bob"))
		try await alice.engine.end()
		w.onjoss.onRequest[.invite] = { _ in throw OnjossError("quota_exceeded") }
		let code = await codeOf { try await alice.engine.call("bob", displayName: "Bob B.") }
		XCTAssertEqual(code, "quota_exceeded")
		w.onjoss.onRequest = [:]
		try await alice.engine.call("bob")
		XCTAssertNil(alice.call?.peerName)
	}

	func testNeedsTheMicrophoneToCallAndToAnswer() async throws {
		let (_, bob) = try await ringing()
		bob.permissions.granted = false
		var code = await codeOf { try await bob.engine.accept() }
		XCTAssertEqual(code, "microphone_denied")
		code = await codeOf { try await bob.engine.call("alice") }
		XCTAssertEqual(code, "microphone_denied")
	}

	func testEndsACallKitAnswerTheSdkCannotTake() async throws {
		let (alice, bob) = try await ringing()
		bob.permissions.granted = false
		bob.events.onAnswer(bob.uuid)
		await settle()
		XCTAssertEqual(bob.call?.state, .ended)
		XCTAssertEqual(bob.callKit.take().last, "ended failed")
		XCTAssertEqual(alice.call?.endReason, .declined)
		XCTAssertTrue(w.media.logs.contains { $0.message.hasPrefix("native_answer_failed: Onjoss refused: microphone_denied") })
	}

	func testDeclinesFromTheAppWithACallKitHangUpTheCallerHearingTheOtherSideEnd() async throws {
		let (alice, bob) = try await ringing()
		try await bob.engine.decline()
		await settle()
		XCTAssertEqual(bob.callKit.take().last, "end")
		XCTAssertEqual(alice.callKit.take().last, "ended remoteEnded")
	}

	func testKeepsTheCallShownWhenEndingItFromTheAppFails() async throws {
		let (alice, _) = try await ringing()
		w.onjoss.onRequest[.cancel] = { _ in throw OnjossError("unreachable") }
		let code = await codeOf { try await alice.engine.end() }
		XCTAssertEqual(code, "unreachable")
		w.onjoss.onRequest = [:]
		XCTAssertEqual(alice.call?.state, .ringing)
	}

	func testHangsUpFromCallKitAndAnswersFromItWithoutEchoingItBack() async throws {
		let (alice, bob) = try await ringing()
		bob.events.onAnswer(bob.uuid)
		await settle()
		XCTAssertEqual(bob.call?.state, .active)
		XCTAssertFalse(bob.callKit.take().contains("answer"))
		alice.events.onEnd(alice.uuid)
		await settle()
		XCTAssertEqual(alice.call?.state, .ended)
		XCTAssertFalse(alice.callKit.take().contains { $0.hasPrefix("end") })
	}

	func testMirrorsMuteAndHoldBothWays() async throws {
		let (alice, bob) = try await ringing()
		try await bob.engine.accept()
		await settle()
		try alice.engine.setMuted(true)
		await settle()
		XCTAssertTrue(alice.callKit.take().contains("muted true"))
		alice.events.onMuted(alice.uuid, false)
		alice.events.onHold(alice.uuid, true)
		await settle()
		XCTAssertEqual(alice.call?.muted, false)
		XCTAssertEqual(alice.call?.held, true)
		XCTAssertEqual(bob.call?.peerHeld, true)
		try alice.engine.setHeld(false)
		await settle()
		XCTAssertTrue(alice.callKit.take().contains("held false"))
	}

	func testListsRoutesSwitchesToOneAndKeepsTheRouteInTheSnapshot() async throws {
		let (alice, bob) = try await ringing()
		try await bob.engine.accept()
		await settle()
		let routes = try await alice.engine.getAudioRoutes()
		XCTAssertEqual(routes.count, 2)
		try await alice.engine.setAudioRoute(.speaker)
		XCTAssertEqual(alice.call?.audioRoute, .speaker)
		let code = await codeOf { try await alice.engine.setAudioRoute(.bluetooth) }
		XCTAssertEqual(code, "invalid_argument")
		alice.callKit.routeOptions = [AudioRouteOption(route: .headset, name: "Casque", selected: true)]
		alice.events.onRouteChanged()
		await settle(10)
		XCTAssertEqual(alice.call?.audioRoute, .headset)
	}

	func testHandsCallKitsAudioSessionToThePlatform() async throws {
		let (_, bob) = try await ringing()
		bob.events.onAudioSession(true)
		XCTAssertEqual(lastLog, "audio session true")
	}

	func testRingsOnceForARepeatedPushAndIgnoresACallerNameWhileBusyWithAnotherCall() async throws {
		let (alice, bob) = try await ringing()
		let ring = w.onjoss.pushes.last!.payload
		func named(_ callId: String, _ name: String) -> [String: String] {
			PushPayload(callId: callId, kind: "ring", callerEndUserId: "alice", callerName: name).encode()
		}
		try await bob.engine.handlePush(named(ring.callId, "Someone else"))
		XCTAssertEqual(bob.call?.peerName, "Alice A.")
		try await bob.engine.handlePush(named("other", "Carol"))
		await settle(10)
		XCTAssertEqual(bob.call?.peerName, "Alice A.")
		XCTAssertEqual(bob.call?.callId, alice.call?.callId)
	}

	func testNamesACallItSawBeforeItsPush() async throws {
		let alice = try await EngineApp(w, "alice").ready()
		let bob = try await EngineApp(w, "bob").ready()
		try await alice.engine.call("bob")
		// Bob's app restarts and resumes the Call before the push arrives (a cold start).
		let restarted = try await EngineApp(w, "bob", store: bob.store).ready()
		XCTAssertEqual(restarted.call?.state, .ringing)
		XCTAssertNil(restarted.call?.peerName)
		await restarted.deliverPushes()
		XCTAssertEqual(restarted.call?.peerName, "Alice A.")
	}

	func testRingsAVoipPushReportedToCallKitAtOnceAndAnswersFromCallKit() async throws {
		let alice = try await EngineApp(w, "alice").ready()
		let bob = try await EngineApp(w, "bob").ready()
		_ = bob.callKit.take()
		try await alice.engine.call("bob")
		await bob.deliverPushes(voip: true)
		XCTAssertEqual(bob.callKit.take(), ["incoming alice Alice A."])
		XCTAssertEqual(bob.call?.state, .ringing)
		bob.events.onAnswer(bob.uuid)
		await settle()
		XCTAssertEqual(bob.call?.state, .active)
	}

	func testEndsAVoipPushWhoseCallNoLongerRingsAndReportsWhatFails() async throws {
		let alice = try await EngineApp(w, "alice").ready()
		let bob = try await EngineApp(w, "bob").ready()
		try await alice.engine.call("bob")
		try await alice.engine.end()
		_ = bob.callKit.take()
		await bob.deliverPushes(voip: true)
		XCTAssertEqual(bob.callKit.take(), ["incoming alice Alice A.", "ended remoteEnded"])

		// A phone that cannot sign in shows no Call.
		await settle(16 * 60_000)
		try await alice.engine.call("bob")
		w.onjoss.revoke(bob.engine.state.deviceId!)
		bob.handlers.sessionFails = Boom("backend down")
		await bob.deliverPushes(voip: true)
		await settle()
		XCTAssertTrue(w.media.logs.contains { $0.message.hasPrefix("push_failed (handle_push)") }, "\(w.media.logs)")
		XCTAssertEqual(bob.callKit.take(), ["incoming alice Alice A.", "ended remoteEnded"])
	}

	func testReportsACallKitThatCannotSetUpForAVoipPush() async throws {
		let app = EngineApp(w, "bob")
		app.callKit.setupFails = Boom("no provider")
		try app.engine.configure(OnjossConfig(environmentId: "env_1"))
		try app.engine.voipPush(PushPayload(callId: "c9", kind: "ring", callerName: "Alice").encode()) {}
		await settle(10)
		XCTAssertTrue(w.media.logs.contains { $0.message.hasPrefix("call_ui_failed (call_ui_setup)") })
		XCTAssertTrue(w.media.logs.contains { $0.message.hasPrefix("push_failed (handle_push): Onjoss refused: not_signed_in") })
	}

	func testRingsAConnectionTestUnderItsFrenchNameAndAnswersItWithoutTheMicrophone() async throws {
		let bob = try await EngineApp(w, "bob").ready()
		bob.permissions.granted = false
		_ = w.onjoss.startConnectionTest("bob")
		await bob.deliverPushes()
		XCTAssertEqual(bob.call?.peerName, "Test de connexion Onjoss")
		try await bob.engine.accept()
		await settle()
		XCTAssertEqual(bob.call?.isConnectionTest, true)
	}

	func testRegistersAgainWhenTheTokenRotatesOnceSignedInAndReportsAFailure() async throws {
		let app = EngineApp(w, "alice")
		try app.engine.configure(OnjossConfig(environmentId: "env_1"))
		app.engine.voipTokenChanged()
		app.engine.setHandlers(app.handlers)
		try await app.engine.start()
		app.token = "voip-2"
		app.engine.voipTokenChanged()
		await w.clock.settle()
		XCTAssertEqual(w.onjoss.sentOf(.register).count, 2)
		w.onjoss.onRequest[.register] = { _ in throw OnjossError("rate_limited") }
		app.token = "voip-3"
		app.engine.voipTokenChanged()
		await w.clock.settle()
		XCTAssertTrue(lastLog.hasPrefix("register_failed (register)"), lastLog)
		w.onjoss.onRequest = [:]
		try await app.engine.signOut()
		app.engine.voipTokenChanged()
	}

	func testReadsTheTokenOnceForEveryRotationThatArrivesWhileARegistrationWaits() async throws {
		let app = try await EngineApp(w, "alice").ready()
		let reads = app.tokenReads
		let gate = Deferred<Bool>()
		w.onjoss.onRequest[.register] = { _ in
			_ = try await gate.value()
			return nil
		}
		app.token = "voip-2"
		app.engine.voipTokenChanged()
		await w.clock.settle()
		app.token = "voip-3"
		app.engine.voipTokenChanged()
		app.engine.voipTokenChanged()
		await w.clock.settle()
		gate.complete(true)
		await w.clock.settle()
		XCTAssertEqual(app.tokenReads, reads + 2)
		XCTAssertEqual(w.onjoss.sentOf(.register).count, 3)
	}

	func testSignsOutDuringACallWithACallKitHangUpAndForgetsTheCallerNames() async throws {
		let (_, bob) = try await ringing()
		_ = bob.callKit.take()
		try await bob.engine.signOut()
		await settle(10)
		XCTAssertEqual(bob.callKit.take(), ["end"])
		XCTAssertFalse(bob.engine.state.signedIn)
		try await EngineApp(w, "carol").ready().engine.signOut()
	}
}
