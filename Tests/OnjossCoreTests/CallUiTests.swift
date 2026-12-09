import XCTest
@testable import OnjossCore

/** What CallKit asks of the SDK, as a log. */
@MainActor
private final class Commands: CallUiCommands {
	var log: [String] = []
	var acceptFails: Error?
	var endFails: Error?
	var accepting: Deferred<Bool>?

	func accept() async throws {
		log.append("accept")
		if let accepting { _ = try await accepting.value() }
		if let acceptFails { throw acceptFails }
	}

	func end() async throws {
		log.append("end")
		if let endFails { throw endFails }
	}

	func setMuted(_ muted: Bool) throws { log.append("mute \(muted)") }

	func setHeld(_ held: Bool) throws { log.append("hold \(held)") }
}

private func view(
	_ state: CallState, role: Role = .callee, end: EndReason? = nil, muted: Bool = false, held: Bool = false,
	id: String = "c1"
) -> CallView {
	var view = CallView(
		callId: id, role: role, state: state, endReason: end, peerEndUserId: role == .callee ? "alice" : "bob")
	view.muted = muted
	view.held = held
	return view
}

private func ring(_ callId: String = "c1", until: Int64? = nil, test: Bool = false) -> [String: String] {
	var data = ["onjoss": "1", "callId": callId, "kind": "ring", "callerEndUserId": "alice", "callerName": "Alice"]
	if let until { data["ringsUntil"] = String(until) }
	if test { data["connectionTest"] = "1" }
	return data
}

/** CallKit (ADR 0019) for the SDK's Call. */
@MainActor
final class CallUiTests: XCTestCase {
	private let uuid = callUuid("c1")
	private let callKit = FakeCallKit()
	private let commands = Commands()
	private let clock = TestClock()
	private var errors: [String] = []
	private var routes: [AudioRoute?] = []
	private var audio: [Bool] = []
	private lazy var ui = CallUi(
		callKit: callKit, copy: sdkCopy("fr"), clock: clock, commands: commands,
		onRoute: { [unowned self] in routes.append($0) }, onAudioSession: { [unowned self] in audio.append($0) },
		onError: { [unowned self] kind, error, callId in errors.append("\(kind) \(error) \(callId ?? "-")") })

	private func settle() async { await clock.settle() }

	func testSetsCallKitUpOnceAndHoldsWhatItShowsUntilThen() async throws {
		ui.sync(view(.ringing), name: "Alice")
		try await ui.setup()
		await settle()
		try await ui.setup()
		XCTAssertEqual(callKit.take(), ["setup", "incoming alice Alice"])
	}

	func testReportsACallKitThatFailsToSetUpAndTriesAgainOnTheNextCall() async throws {
		callKit.setupFails = Boom("no provider")
		ui.sync(view(.ringing), name: nil)
		await settle()
		XCTAssertEqual(errors, ["call_ui_failed Error: no provider c1"])
		XCTAssertEqual(callKit.take(), ["setup"])
		callKit.setupFails = nil
		ui.sync(view(.ended, end: .cancelled), name: nil)
		ui.sync(view(.ringing, id: "c2"), name: nil)
		await settle()
		XCTAssertEqual(callKit.take(), ["setup", "ended remoteEnded", "incoming alice alice"])
	}

	func testAnswersFromCallKitOnceAndHearsTheCallConnect() async throws {
		try await ui.setup()
		ui.sync(view(.ringing), name: nil)
		ui.onAnswer(uuid)
		ui.onAnswer(uuid)
		await settle()
		XCTAssertEqual(commands.log, ["accept"])
		ui.sync(view(.connecting), name: nil)
		ui.sync(view(.active), name: nil)
		await settle()
		// CallKit answered it: it hears no answer again; an incoming Call is not reported connected.
		XCTAssertEqual(callKit.take(), ["setup", "incoming alice alice"])
		XCTAssertEqual(routes, [.earpiece])
		ui.onAudioSession(true)
		XCTAssertEqual(audio, [true])
	}

	func testTellsCallKitOfAnAnswerInTheApp() async throws {
		try await ui.setup()
		ui.sync(view(.ringing), name: nil)
		ui.sync(view(.connecting), name: nil)
		ui.onAnswer(uuid)
		await settle()
		XCTAssertEqual(commands.log, [])
		XCTAssertEqual(callKit.take(), ["setup", "incoming alice alice", "answer"])
	}

	func testEndsEverywhereACallAnsweredInCallKitTheSdkCouldNotTake() async throws {
		commands.acceptFails = OnjossError("microphone_denied")
		try await ui.setup()
		ui.sync(view(.ringing), name: nil)
		ui.onAnswer(uuid)
		await settle()
		XCTAssertEqual(commands.log, ["accept", "end"])
		XCTAssertEqual(errors, ["native_answer_failed Onjoss refused: microphone_denied c1"])
		ui.sync(view(.ended, end: .declined), name: nil)
		XCTAssertEqual(callKit.take(), ["setup", "incoming alice alice", "ended failed"])
	}

	func testIgnoresAnAnswerWhileOneIsUnderWayOrForAnOutgoingCall() async throws {
		let gate = Deferred<Bool>()
		commands.accepting = gate
		try await ui.setup()
		ui.sync(view(.ringing), name: nil)
		ui.onAnswer(uuid)
		await settle()
		ui.onAnswer(uuid)
		gate.complete(true)
		await settle()
		XCTAssertEqual(commands.log, ["accept"])
		ui.sync(view(.ended, end: .remoteEnded), name: nil)
		ui.sync(view(.ringing, role: .caller, id: "c2"), name: nil)
		ui.onAnswer(callUuid("c2"))
		await settle()
		XCTAssertEqual(commands.log, ["accept"])
	}

	func testTakesACallKitAnswerThatCameBeforeTheCallShowedUnlessItStoppedRinging() async throws {
		try await ui.setup()
		ui.onAnswer(uuid)
		ui.sync(view(.ringing), name: nil)
		await settle()
		XCTAssertEqual(commands.log, ["accept"])
		ui.sync(view(.ended, end: .remoteEnded), name: nil)

		ui.onAnswer(callUuid("c2"))
		ui.sync(view(.connecting, id: "c2"), name: nil)
		await settle()
		XCTAssertEqual(commands.log, ["accept"])
	}

	func testLeavesACallCallKitEndedToCallKitEvenWhenTheSdkCouldNotEndIt() async throws {
		try await ui.setup()
		ui.sync(view(.ringing), name: nil)
		commands.endFails = Boom("offline")
		ui.onEnd(uuid)
		await settle()
		XCTAssertEqual(errors, ["native_end_failed Error: offline c1"])
		ui.sync(view(.ended, end: .declined), name: nil)
		XCTAssertEqual(callKit.take(), ["setup", "incoming alice alice"])
		XCTAssertEqual(routes, [nil])
	}

	func testEndsACallCallKitEndedBeforeItShowed() async throws {
		try await ui.setup()
		ui.onEnd(uuid)
		ui.onAnswer(uuid)
		ui.sync(view(.ringing), name: nil)
		await settle()
		XCTAssertEqual(commands.log, ["end"])
		ui.sync(view(.ended, end: .declined), name: nil)
		XCTAssertEqual(callKit.take(), ["setup", "incoming alice alice"])
	}

	func testHangsUpInCallKitWhenTheAppEndsTheCall() async throws {
		try await ui.setup()
		ui.sync(view(.ringing), name: nil)
		ui.endingInApp("c1")
		ui.sync(view(.ended, end: .declined), name: nil)
		XCTAssertEqual(callKit.take(), ["setup", "incoming alice alice", "end"])
	}

	func testForgetsAnAppHangUpThatFailedALaterEndIsTheOtherSide() async throws {
		try await ui.setup()
		ui.sync(view(.active, role: .caller), name: "Bob")
		ui.endingInApp("c1")
		ui.endingInApp(nil)
		ui.sync(view(.ended, role: .caller, end: .remoteEnded), name: nil)
		await settle()
		XCTAssertEqual(callKit.take(), ["setup", "outgoing bob Bob", "connected", "ended remoteEnded"])
	}

	func testForgetsAnAppHangUpWhoseEndFailedWhileCallKitWasEnding() async throws {
		try await ui.setup()
		ui.sync(view(.ringing), name: nil)
		commands.endFails = Boom("offline")
		ui.onEnd(uuid)
		// The app hangs up while CallKit's end is on its way; that end fails, so the Call goes on.
		ui.endingInApp("c1")
		await settle()
		ui.sync(view(.ended, end: .remoteEnded), name: nil)
		XCTAssertEqual(callKit.take(), ["setup", "incoming alice alice", "ended remoteEnded"])
	}

	func testTellsCallKitTheOtherSideEndedACallWhileTheAppWasEndingAnother() async throws {
		try await ui.setup()
		ui.sync(view(.ringing), name: nil)
		ui.endingInApp("other")
		ui.sync(view(.ended, end: .cancelled), name: nil)
		XCTAssertEqual(callKit.take(), ["setup", "incoming alice alice", "ended remoteEnded"])
	}

	func testMapsEachEndReasonToCallKits() {
		let cases: [(EndReason?, Role, CallKitEnd)] = [
			(.unanswered, .callee, .unanswered), (.answeredElsewhere, .callee, .answeredElsewhere),
			(.declined, .callee, .declinedElsewhere), (.declined, .caller, .remoteEnded),
			(.connectionFailed, .caller, .failed), (.networkLost, .callee, .failed),
			(.remoteEnded, .caller, .remoteEnded), (.busy, .caller, .remoteEnded), (nil, .callee, .remoteEnded),
		]
		for (reason, role, expected) in cases {
			XCTAssertEqual(callKitEnd(view(.ended, role: role, end: reason)), expected, "\(String(describing: reason))")
		}
	}

	func testNeverShowsACallFirstSeenEndedOrNoCall() async throws {
		try await ui.setup()
		ui.sync(nil, name: nil)
		ui.sync(view(.ended, end: .cancelled), name: nil)
		XCTAssertEqual(callKit.take(), ["setup"])
	}

	func testHangsUpInCallKitWhenTheSdkDropsAShownCallWithoutEndingIt() async throws {
		try await ui.setup()
		ui.sync(view(.ringing), name: nil)
		ui.sync(nil, name: nil)
		ui.sync(nil, name: nil)
		XCTAssertEqual(callKit.take(), ["setup", "incoming alice alice", "end"])
		XCTAssertEqual(routes, [nil])
	}

	func testPassesMuteAndHoldBothWaysAPhoneCallHoldingIt() async throws {
		try await ui.setup()
		ui.sync(view(.active), name: nil)
		ui.onMuted(uuid, true)
		ui.onMuted(uuid, false)
		ui.onHold(uuid, true)
		ui.onHold(uuid, true)
		XCTAssertEqual(commands.log, ["mute true", "hold true"])
		ui.sync(view(.active, muted: true, held: true), name: nil)
		ui.sync(view(.active, muted: false, held: false), name: nil)
		await settle()
		XCTAssertEqual(callKit.take(), ["setup", "incoming alice alice", "answer", "muted false", "held false"])
	}

	func testIgnoresCallKitEventsOnceNothingShows() async throws {
		try await ui.setup()
		ui.onMuted(uuid, true)
		ui.onHold(uuid, true)
		ui.onRouteChanged()
		await settle()
		XCTAssertEqual(commands.log, [])
		XCTAssertEqual(routes, [])
	}

	func testFollowsTheRouteAndSetsIt() async throws {
		try await ui.setup()
		ui.sync(view(.active), name: nil)
		await settle()
		try await ui.setRoute(.speaker)
		ui.onRouteChanged()
		await settle()
		XCTAssertEqual(routes, [.earpiece, .speaker, .speaker])
		XCTAssertEqual(callKit.take().last, "route speaker")
		let options = try await ui.routes()
		XCTAssertEqual(options.map(\.route), [.earpiece, .speaker])
	}

	func testRefusesARouteWithoutACallOrOneThePhoneLacksAndReportsRoutesItCannotRead() async throws {
		try await ui.setup()
		var code = await codeOf { try await self.ui.setRoute(.speaker) }
		XCTAssertEqual(code, "not_found")
		ui.sync(view(.active), name: nil)
		await settle()
		code = await codeOf { try await self.ui.setRoute(.bluetooth) }
		XCTAssertEqual(code, "invalid_argument")
		callKit.routesFail = Boom("no session")
		ui.onRouteChanged()
		await settle()
		XCTAssertEqual(errors, ["audio_route_failed Error: no session c1"])
	}

	func testDropsARouteReadThatEndsAfterTheCall() async throws {
		try await ui.setup()
		let gate = Deferred<Bool>()
		callKit.routesGate = gate
		ui.sync(view(.active), name: nil)
		await settle()
		ui.sync(view(.ended, end: .remoteEnded), name: nil)
		gate.complete(true)
		await settle()
		XCTAssertEqual(routes, [nil])
	}

	func testReportsARingPushUnderItsCallsUuidAndShowsItWithoutReportingAgain() async throws {
		var completed = 0
		let pushed = ui.reportPush(ring()) { completed += 1 }
		XCTAssertEqual(pushed.uuid, uuid)
		XCTAssertEqual(pushed.payload?.callId, "c1")
		XCTAssertEqual(completed, 1)
		ui.sync(view(.ringing), name: "Alice")
		await settle()
		XCTAssertEqual(callKit.take(), ["incoming alice Alice"])
		XCTAssertEqual(errors, [])
	}

	func testReportsAndEndsAtOnceAPushThatIsLateRepeatedOrUnreadable() async {
		await clock.advance(10_000)
		var completed = 0
		_ = ui.reportPush(ring()) { completed += 1 }
		let repeated = ui.reportPush(ring()) { completed += 1 }
		let late = ui.reportPush(ring("c2", until: clock.now())) { completed += 1 }
		let stop = ui.reportPush(["onjoss": "1", "callId": "c3", "kind": "stop"]) { completed += 1 }
		let unreadable = ui.reportPush(["hello": "world"]) { completed += 1 }
		for push in [repeated, late, stop, unreadable] {
			XCTAssertNil(push.payload)
			XCTAssertNotEqual(push.uuid, uuid)
		}
		XCTAssertEqual(completed, 5)
		XCTAssertEqual(callKit.take(), [
			"incoming alice Alice", "incoming alice Alice", "ended remoteEnded", "incoming alice Alice",
			"ended remoteEnded", "incoming onjoss Appel", "ended remoteEnded", "incoming onjoss Appel",
			"ended remoteEnded",
		])
	}

	func testNamesAConnectionTestAndEndsAReportedPushWhoseCallDoesNotRingHere() {
		let pushed = ui.reportPush(ring("t1", test: true)) {}
		XCTAssertEqual(pushed.payload?.connectionTest, true)
		ui.dropReported("t1")
		ui.dropReported("t1")
		XCTAssertEqual(callKit.take(), ["incoming alice Test de connexion Onjoss", "ended remoteEnded"])
	}

	func testDeclinesARingCallKitRefusedOnceItShows() async throws {
		callKit.holdCompletions = true
		callKit.refuseIncoming = Boom("do not disturb")
		var completed = false
		_ = ui.reportPush(ring()) { completed = true }
		XCTAssertFalse(completed)
		callKit.completions.removeFirst()()
		XCTAssertTrue(completed)
		XCTAssertEqual(errors, ["incoming_call_ui_failed Error: do not disturb c1"])
		try await ui.setup()
		ui.sync(view(.ringing), name: nil)
		await settle()
		// Refused, so not reported: CallKit hears it again, and the Call is declined.
		XCTAssertEqual(commands.log, ["end"])
		XCTAssertEqual(callKit.take(), ["incoming alice Alice", "setup", "incoming alice alice"])
	}

	func testForgetsTheUiOnceCommandsAreGone() async throws {
		var gone: Commands? = Commands()
		let orphan = CallUi(
			callKit: callKit, copy: sdkCopy("en"), clock: clock, commands: gone!, onRoute: { _ in },
			onAudioSession: { _ in }, onError: { _, _, _ in })
		gone = nil
		try await orphan.setup()
		orphan.sync(view(.ringing), name: nil)
		orphan.onAnswer(uuid)
		orphan.onEnd(uuid)
		await settle()
		XCTAssertEqual(callKit.take(), ["setup", "incoming alice alice"])
	}
}
