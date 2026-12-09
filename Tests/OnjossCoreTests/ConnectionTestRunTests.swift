import XCTest
@testable import OnjossCore

/** Relay check credentials without servers. */
private func iceJson(_ policy: String) -> JSON {
	["iceTransportPolicy": .string(policy), "iceServers": [], "expiresAt": 0]
}

/** A Connection test on the phone (C10). */
@MainActor
final class ConnectionTestRunTests: XCTestCase {
	private var world: World!
	private var bob: World.Phone!

	override func setUp() async throws {
		world = World()
		bob = world.phone("bob")
		try await bob.client.signIn()
	}

	override func tearDown() async throws { XCTAssertEqual(world.onjoss.schemaErrors, []) }

	private func steps(_ testId: String) -> [String] { world.onjoss.connectionTests[testId]!.steps }
	private var lastReport: ErrorReport { world.onjoss.reports.last!.report }
	private func settle(_ ms: Int64) async { await world.settle(ms) }

	func testRingsLikeACallThenAnswersChecksTheRelayAndReportsItReachable() async throws {
		let w = world!
		let testId = w.onjoss.startConnectionTest("bob")
		await bob.deliverPushes()
		var expected = CallView(callId: testId, role: .callee, state: .ringing, endReason: nil, peerEndUserId: "")
		expected.isConnectionTest = true
		XCTAssertEqual(bob.call, expected)
		XCTAssertEqual(bob.client.openConnections(), 0)
		XCTAssertEqual(steps(testId), ["rang"])
		// No audio controls in a test.
		try bob.client.setMuted(true)
		try bob.client.setHeld(true)
		try await bob.client.accept()
		await settle(10)
		XCTAssertEqual(steps(testId), ["rang", "answered", "relay:true"])
		XCTAssertEqual(w.onjoss.connectionTests[testId]!.status, "passed")
		XCTAssertEqual(bob.call?.endReason, .remoteEnded)
		// A second copy of the push, or its stop, changes nothing.
		try await bob.client.handlePush(PushPayload(callId: testId, kind: "ring", connectionTest: true))
		try await bob.client.handlePush(PushPayload(callId: testId, kind: "stop", connectionTest: true))
		try? await bob.client.accept()
		XCTAssertEqual(bob.call?.state, .ended)
		XCTAssertEqual(w.media.peers.count, 1)
		XCTAssertTrue(w.media.peers[0].closed)
		XCTAssertFalse(w.media.peers[0].audio)
	}

	func testReportsTheRelayUnreachableWhenNoRelayCandidateComesAfterWaitingOutThe10S() async throws {
		let w = world!
		w.media.relayReachable = false
		let testId = w.onjoss.startConnectionTest("bob")
		await bob.deliverPushes()
		let accepting = Task { try await bob.client.accept() }
		await settle(9_000)
		XCTAssertEqual(steps(testId), ["rang", "answered"])
		await settle(1_000)
		try await accepting.value
		XCTAssertEqual(steps(testId), ["rang", "answered", "relay:false"])
		XCTAssertEqual(w.onjoss.connectionTests[testId]!.status, "failed")
		XCTAssertEqual(
			lastReport,
			ErrorReport(kind: "relay_unreachable", message: "gathering ended; servers 1; candidates none", callId: testId))
	}

	func testTimesTheRelayCheckOutAndReportsAGatheringThatFails() async throws {
		let w = world!
		let first = w.onjoss.startConnectionTest("bob")
		await bob.deliverPushes()
		w.onjoss.relayCheckIce = iceJson("all")
		let answering = Task { try await bob.client.accept() }
		await settle(10_000)
		try await answering.value
		XCTAssertEqual(steps(first), ["rang", "answered", "relay:false"])
		XCTAssertEqual(lastReport.message, "gathering ended; servers 0; candidates host")

		w.media.gatheringStalls = true
		let second = w.onjoss.startConnectionTest("bob")
		await bob.deliverPushes()
		w.onjoss.relayCheckIce = iceJson("relay")
		let accepting = Task { try await bob.client.accept() }
		await settle(10)
		// Answering twice, or declining during the check, changes nothing.
		try await bob.client.accept()
		try await bob.client.decline()
		await settle(10_000)
		try await accepting.value
		XCTAssertEqual(steps(second), ["rang", "answered", "relay:false"])
		XCTAssertEqual(lastReport.message, "timeout; servers 0; candidates none")

		w.media.gatheringStalls = false
		w.media.failOffer = Boom("no microphone")
		let third = w.onjoss.startConnectionTest("bob")
		await bob.deliverPushes()
		try await bob.client.accept()
		await settle(10)
		XCTAssertEqual(steps(third), ["rang", "answered", "relay:false"])
		XCTAssertTrue(lastReport.message.hasPrefix("offer failed: Error: no microphone"), lastReport.message)

		w.media.failOffer = nil
		w.media.malformedCandidates = true
		let fourth = w.onjoss.startConnectionTest("bob")
		await bob.deliverPushes()
		let typeless = Task { try await bob.client.accept() }
		await settle(10_000)
		try await typeless.value
		XCTAssertEqual(lastReport.message, "gathering ended; servers 0; candidates unknown")
		XCTAssertEqual(steps(fourth), ["rang", "answered", "relay:false"])
	}

	func testDeclinesAndStopsWhenAnotherDeviceAnswered() async throws {
		let w = world!
		let other = w.phone("bob")
		try await other.client.signIn()
		let testId = w.onjoss.startConnectionTest("bob")
		await bob.deliverPushes()
		await other.deliverPushes()
		try await other.client.accept()
		await bob.deliverPushes()
		XCTAssertEqual(bob.call?.endReason, .answeredElsewhere)

		let declined = w.onjoss.startConnectionTest("bob")
		await bob.deliverPushes()
		// The stop of another test does not end this one.
		try await bob.client.handlePush(PushPayload(callId: "test-other", kind: "stop", connectionTest: true))
		XCTAssertEqual(bob.call?.state, .ringing)
		try await bob.client.end()
		XCTAssertEqual(bob.call?.endReason, .declined)
		XCTAssertTrue(steps(declined).contains("declined"))
		try? await bob.client.decline()
		await settle(10)
		XCTAssertEqual(w.onjoss.connectionTests[testId]!.status, "passed")
	}

	func testLearnsAtAnswerTimeThatAnotherDeviceAnsweredFirst() async throws {
		let testId = world.onjoss.startConnectionTest("bob")
		await bob.deliverPushes()
		// The other Device's answer lands, but its stop push is lost.
		world.onjoss.connectionTests[testId]!.answeredBy = "elsewhere"
		try await bob.client.accept()
		XCTAssertEqual(bob.call?.endReason, .answeredElsewhere)
	}

	func testStopsRingingWhenOnjossSaysAnotherDeviceAnsweredOrTheTestFinished() async throws {
		let w = world!
		let testId = w.onjoss.startConnectionTest("bob")
		await bob.deliverPushes()
		w.onjoss.connectionTests[testId]!.answeredBy = "elsewhere"
		await settle(testStatusIntervalMs)
		XCTAssertEqual(bob.call?.endReason, .answeredElsewhere)

		let finished = w.onjoss.startConnectionTest("bob")
		await bob.deliverPushes()
		w.onjoss.connectionTests[finished]!.status = "failed"
		await settle(testStatusIntervalMs)
		XCTAssertEqual(bob.call?.callId, finished)
		XCTAssertEqual(bob.call?.endReason, .unanswered)

		// A step on a finished test ends it on the phone too.
		let late = w.onjoss.startConnectionTest("bob")
		await bob.deliverPushes()
		w.onjoss.connectionTests[late]!.status = "failed"
		try await bob.client.accept()
		XCTAssertEqual(bob.call?.callId, late)
		XCTAssertEqual(bob.call?.endReason, .unanswered)
	}

	func testAnAnswerWhileAStatusCheckIsOnItsWayIsNotUndoneByIt() async throws {
		let w = world!
		let testId = w.onjoss.startConnectionTest("bob")
		await bob.deliverPushes()
		// The check's reply arrives after the answer, as a call that does not stop when cancelled would.
		w.onjoss.onRequest[.testStatus] = { [clock = w.clock] _ in
			await Task { try? await clock.sleep(ms: 100) }.value
			w.onjoss.connectionTests[testId]!.answeredBy = "elsewhere"
			return nil
		}
		await settle(testStatusIntervalMs + 10)
		try await bob.client.accept()
		await settle(200)
		XCTAssertEqual(bob.call?.endReason, .remoteEnded)
		XCTAssertEqual(steps(testId), ["rang", "answered", "relay:true"])
	}

	func testKeepsRingingThroughAFailedStatusCheck() async throws {
		let testId = world.onjoss.startConnectionTest("bob")
		await bob.deliverPushes()
		await settle(testStatusIntervalMs)
		XCTAssertEqual(bob.call?.state, .ringing)
		world.onjoss.connectionTests.removeValue(forKey: testId)
		await settle(testStatusIntervalMs)
		XCTAssertEqual(bob.call?.state, .ringing)
	}

	func testEndsTheTestOnThePhoneWhenTheCheckFailsOrThePhoneSignsOutMidCheck() async throws {
		let w = world!
		_ = w.onjoss.startConnectionTest("bob")
		await bob.deliverPushes()
		w.onjoss.relayCheckRefused = true
		try await bob.client.accept()
		XCTAssertEqual(bob.call?.endReason, .connectionFailed)
		await settle(10)
		let failed = w.onjoss.reports.map(\.report).filter { $0.kind == "connection_test_failed" }
		XCTAssertEqual(failed.count, 1)
		XCTAssertEqual(failed.first?.step, "connection_test")
		XCTAssertNotNil(failed.first?.stack)
		w.onjoss.relayCheckRefused = false

		w.media.gatheringStalls = true
		let second = w.onjoss.startConnectionTest("bob")
		await bob.deliverPushes()
		let reports = w.onjoss.reports.count
		let accepting = Task { try await bob.client.accept() }
		await settle(10)
		try await bob.client.signOut()
		try await accepting.value
		XCTAssertEqual(steps(second), ["rang", "answered"])
		// Released mid-check: settled at once, and no false Relay report.
		await settle(10)
		XCTAssertEqual(w.onjoss.reports.count, reports)
	}

	func testEndsUnansweredAtTheRingDeadlineAndIgnoresTestsWhileInACall() async throws {
		let w = world!
		_ = w.onjoss.startConnectionTest("bob", ringsUntil: w.clock.now() + 1_000)
		await bob.deliverPushes()
		await settle(1_000)
		XCTAssertEqual(bob.call?.endReason, .unanswered)
		// A push without a deadline ends at once when unanswered.
		try await bob.client.handlePush(PushPayload(callId: "test-x", kind: "ring", connectionTest: true))
		await settle(10)
		XCTAssertEqual(bob.call?.callId, "test-x")
		XCTAssertEqual(bob.call?.endReason, .unanswered)

		let alice = w.phone("alice")
		try await alice.client.signIn()
		try await alice.client.call("bob")
		await bob.deliverPushes()
		let testId = w.onjoss.startConnectionTest("bob")
		await bob.deliverPushes()
		XCTAssertEqual(bob.call?.isConnectionTest, false)
		XCTAssertEqual(steps(testId), [])
	}

	func testReportsAStepOnjossRefusedAndIsReleasedBySignOut() async throws {
		let w = world!
		try await bob.client.handlePush(
			PushPayload(callId: "unknown", kind: "ring", ringsUntil: w.clock.now() + 5_000, connectionTest: true))
		await settle(10)
		let failed = w.onjoss.reports.map(\.report).filter { $0.kind == "connection_test_failed" }
		XCTAssertEqual(failed.map(\.step), ["connection_test"])
		try await bob.client.signOut()
		XCTAssertNil(bob.call)
	}
}
