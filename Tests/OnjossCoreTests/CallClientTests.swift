import XCTest
@testable import OnjossCore

@MainActor
final class CallClientTests: XCTestCase {
	private var world: World!

	override func setUp() async throws { world = World() }

	override func tearDown() async throws { XCTAssertEqual(world.onjoss.schemaErrors, []) }

	private func settle(_ ms: Int64 = 1_000) async { await world.settle(ms) }

	func testConnectsACallClosesBothCallLinksAndReportsTheMediaPath() async throws {
		let w = world!
		let alice = w.phone("alice")
		let bob = w.phone("bob")
		try await bob.client.signIn()
		var states: [CallSnapshot] = []
		let stop = alice.client.observe { states.append($0) }
		try await alice.client.call("bob", context: "order:1")
		XCTAssertEqual(alice.client.openConnections(), 1)
		await bob.deliverPushes()
		XCTAssertEqual(bob.call?.role, .callee)
		XCTAssertEqual(bob.call?.state, .ringing)
		XCTAssertTrue(bob.call!.linkOpen)
		try await bob.client.accept()
		await settle()
		XCTAssertEqual(alice.call?.state, .active)
		XCTAssertEqual(bob.call?.state, .active)
		XCTAssertFalse(alice.call!.linkOpen || bob.call!.linkOpen)
		XCTAssertEqual(w.onjoss.openConnections(), 0)
		await settle(sampleIntervalMs)
		XCTAssertEqual(alice.call?.path, .direct)
		XCTAssertEqual(alice.call?.peerEndUserId, "bob")
		XCTAssertGreaterThan(states.count, 2)
		stop()
		let count = states.count
		try alice.client.setMuted(true)
		XCTAssertEqual(states.count, count)
	}

	func testHangsUpOverTheDataChannelTheOtherSideEndsAtOnce() async throws {
		let w = world!
		let (alice, bob) = try await w.active()
		try await alice.client.end()
		XCTAssertEqual(alice.call?.endReason, .remoteEnded)
		await settle()
		XCTAssertEqual(bob.call?.state, .ended)
		XCTAssertEqual(bob.call?.endReason, .remoteEnded)
		XCTAssertTrue(w.media.peers.allSatisfy(\.closed))
		try await alice.client.end()
		// Bob's end report carries its metrics.
		XCTAssertTrue(w.onjoss.sentOf(.end).contains { $0.args["metrics"] != nil })
	}

	func testPassesMuteToTheOtherSide() async throws {
		let (alice, bob) = try await world.active()
		try alice.client.setMuted(true)
		await settle()
		XCTAssertTrue(alice.call!.muted)
		XCTAssertTrue(bob.call!.peerMuted)
		try alice.client.setMuted(false)
		await settle()
		XCTAssertFalse(bob.call!.peerMuted)
	}

	func testHoldsForAPhoneCallTheMicrophoneStaysOffUntilItResumesWhateverMuteSays() async throws {
		let w = world!
		let (alice, bob) = try await w.active()
		let mic = w.media.peer("alice0")
		try alice.client.setHeld(true)
		try alice.client.setHeld(true)
		await settle()
		XCTAssertTrue(alice.call!.held)
		XCTAssertFalse(alice.call!.muted)
		XCTAssertTrue(bob.call!.peerHeld)
		XCTAssertEqual(mic.muted, true)
		try alice.client.setMuted(false)
		XCTAssertEqual(mic.muted, true)
		try alice.client.setMuted(true)
		try alice.client.setHeld(false)
		await settle()
		XCTAssertFalse(bob.call!.peerHeld)
		XCTAssertEqual(mic.muted, true)
		try alice.client.setMuted(false)
		XCTAssertEqual(mic.muted, false)
	}

	func testRestartsIceWhenTheNetworkChangesLinksReopenMediaReconnectsLinksClose() async throws {
		let w = world!
		let (alice, bob) = try await w.active()
		try alice.client.setHeld(true)
		var seen: [CallView?] = []
		let stop = alice.client.observe { seen.append($0.call) }
		await settle()
		w.media.peer("alice0").drop()
		await settle()
		XCTAssertTrue(seen.contains { $0?.linkOpen == true })
		XCTAssertTrue(seen.contains { $0?.reconnecting == true })
		XCTAssertEqual(alice.call?.state, .active)
		XCTAssertFalse(alice.call!.linkOpen || alice.call!.reconnecting || bob.call!.linkOpen)
		// The new peer connection keeps the microphone off while held.
		XCTAssertEqual(w.media.peers.last { !$0.closed && $0.id.hasPrefix("alice") }?.muted, true)
		XCTAssertEqual(w.onjoss.lastCall.negotiation, 2)
		await settle(20_000)
		XCTAssertEqual(alice.call?.state, .active)
		stop()
	}

	func testEndsConnectionFailedWhenMediaCannotComeBackWithin15S() async throws {
		let w = world!
		let (alice, _) = try await w.active()
		w.media.autoConnect = false
		// A second drop while restarting waits for the same grace period.
		w.media.peer("alice0").drop()
		await settle()
		XCTAssertTrue(alice.call!.reconnecting)
		w.media.peers.last!.state(.failed)
		await settle(15_000)
		XCTAssertEqual(alice.call?.endReason, .connectionFailed)
		XCTAssertFalse(alice.call!.reconnecting)
	}

	func testDeclinesAndCancelsWhileRinging() async throws {
		let (alice, bob) = try await world.ringing()
		try await bob.client.end()
		XCTAssertEqual(bob.call?.endReason, .declined)
		await settle()
		XCTAssertEqual(alice.call?.endReason, .declined)
		try await alice.client.call("bob")
		try await alice.client.end()
		XCTAssertEqual(alice.call?.endReason, .cancelled)
	}

	func testRefusesASecondCallAndCommandsWithoutOne() async throws {
		let (alice, _) = try await world.ringing()
		var failed = await codeOf { try await alice.client.call("carol") }
		XCTAssertEqual(failed, "in_call")
		let carol = world.phone("carol")
		failed = await codeOf { try await carol.client.accept() }
		XCTAssertEqual(failed, "not_found")
		failed = await codeOf { try await carol.client.decline() }
		XCTAssertEqual(failed, "not_found")
		XCTAssertThrowsError(try carol.client.setMuted(true))
		XCTAssertThrowsError(try carol.client.setHeld(true))
		try await carol.client.end()
	}

	func testMeetsACrossedInviteInTheRingingCall() async throws {
		let (alice, bob) = try await world.ringing()
		let met = try await bob.client.call("alice")
		XCTAssertEqual(met, alice.call?.callId)
		// Not from someone else.
		let carol = world.phone("carol")
		try await carol.client.signIn()
		let failed = await codeOf { try await bob.client.call("carol") }
		XCTAssertEqual(failed, "in_call")
	}

	func testIgnoresPushesForTheCurrentCallWhileBusyAndStopPushes() async throws {
		let (_, bob) = try await world.ringing()
		let callId = bob.call!.callId
		try await bob.client.handlePush(PushPayload(callId: callId, kind: "ring"))
		try await bob.client.handlePush(PushPayload(callId: "other", kind: "ring"))
		try await bob.client.handlePush(PushPayload(callId: callId, kind: "stop"))
		// The stop of a Connection test while a Call rings.
		try await bob.client.handlePush(PushPayload(callId: callId, kind: "stop", connectionTest: true))
		XCTAssertEqual(bob.call?.callId, callId)
		XCTAssertEqual(bob.call?.state, .ringing)
	}

	func testHandlesAPushDeliveredTwiceAtOnceOnlyOnce() async throws {
		let w = world!
		let alice = w.phone("alice")
		let bob = w.phone("bob")
		try await alice.client.signIn()
		try await bob.client.signIn()
		let callId = try await alice.client.call("bob")
		// No caller in it: Onjoss is asked, slowly.
		let push = PushPayload(callId: callId, kind: "ring")
		w.onjoss.onRequest[.watch] = { _ in
			try await w.clock.sleep(ms: 10)
			return nil
		}
		let first = Task { try await bob.client.handlePush(push) }
		let second = Task { try await bob.client.handlePush(push) }
		await settle(20)
		try await first.value
		try await second.value
		XCTAssertEqual(bob.call?.callId, callId)
		XCTAssertEqual(bob.call?.state, .ringing)
		XCTAssertEqual(w.onjoss.sentOf(.watch).count, 1)
	}

	func testResumesAConnectedCallAfterAColdStartOnEitherSide() async throws {
		let w = world!
		for side in ["caller", "callee"] {
			let (alice, bob) = try await w.active()
			let (restarted, other) = side == "caller" ? (alice, bob) : (bob, alice)
			let callId = restarted.call!.callId
			restarted.client.dispose()
			let again = w.phone(restarted.endUserId, store: restarted.store)
			try await again.client.reconcile()
			XCTAssertEqual(again.call?.callId, callId)
			XCTAssertEqual(again.call?.state, .active)
			XCTAssertEqual(again.deviceId, restarted.deviceId)
			// The other phone sees the media drop.
			w.media.peers.last { $0.id.hasPrefix(other.endUserId) && !$0.closed }!.drop()
			await settle(500)
			XCTAssertEqual(again.call?.state, .active)
			XCTAssertFalse(again.call!.linkOpen)
			XCTAssertFalse(other.call!.linkOpen)
			XCTAssertTrue(w.media.peers.last!.connected)
			try await other.client.end()
			await settle()
			again.client.dispose()
		}
	}

	func testLearnsFromTheNextHeartbeatThatTheIntegratorEndedTheCall() async throws {
		world.timings = CallTimings(heartbeatMs: 1_000)
		let (alice, bob) = try await world.active()
		world.onjoss.end(world.onjoss.lastCall, "revoked")
		await settle(2_000)
		XCTAssertEqual(alice.call?.endReason, .revoked)
		XCTAssertEqual(bob.call?.endReason, .revoked)
	}

	func testKeepsTheCallItRunsWhenTheAppSignsInDuringIt() async throws {
		let (alice, bob) = try await world.active()
		await settle(30_000)
		let before = bob.call
		XCTAssertEqual(before?.path, .direct)
		try await bob.client.reconcile()
		await settle(30_000)
		XCTAssertEqual(bob.call, before)
		XCTAssertEqual(alice.call?.state, .active)
		XCTAssertTrue(world.onjoss.reports.isEmpty)
	}

	func testFindsNoCallToResumeWhenIdleAndAsksOnceWhenAskedTwiceAtOnce() async throws {
		let w = world!
		let alice = w.phone("alice")
		w.onjoss.onRequest[.current] = { _ in
			try await w.clock.sleep(ms: 10)
			return nil
		}
		let first = Task { try await alice.client.reconcile() }
		let second = Task { try await alice.client.reconcile() }
		await settle(20)
		try await first.value
		try await second.value
		XCTAssertNil(alice.call)
		XCTAssertEqual(w.onjoss.sentOf(.current).count, 1)
	}

	func testRetriesOnceWithAFreshJwtOrANewSignInWhenTheDeviceWasRevoked() async throws {
		let w = world!
		let carol = w.phone("carol")
		var failures: [Error] = [OnjossError("not_signed_in")]
		w.onjoss.onRequest[.current] = { _ in
			if !failures.isEmpty { throw failures.removeFirst() }
			return nil
		}
		try await carol.client.reconcile()
		failures.append(OnjossError("device_revoked"))
		try await carol.client.reconcile()
		XCTAssertEqual(carol.sessions, 2)
		failures.append(Boom("network down"))
		var failed = await codeOf { try await carol.client.reconcile() }
		XCTAssertEqual(failed, "Error: network down")
		failures.append(OnjossError("rate_limited"))
		failed = await codeOf { try await carol.client.reconcile() }
		XCTAssertEqual(failed, "rate_limited")
	}

	func testLogsAScheduledProtocolRaiseThroughThePlatformOnce() async throws {
		world.onjoss.deprecation = "2@2027-03-01"
		let dan = world.phone("dan")
		try await dan.client.signIn()
		try await dan.client.reconcile()
		XCTAssertEqual(world.media.logs.map(\.level), [.warn])
		XCTAssertEqual(
			world.media.logs.map(\.message), ["Onjoss: this SDK's Protocol stops working at 2@2027-03-01. Update the SDK."])
	}

	func testSignsOutTheDeviceIsRevokedAndTheStoreForgetsIt() async throws {
		let (alice, _) = try await world.ringing()
		let deviceId = alice.deviceId!
		try await alice.client.signOut()
		XCTAssertEqual(alice.client.state, CallSnapshot())
		XCTAssertTrue(world.onjoss.device(deviceId).revoked)
		XCTAssertNil(alice.store.device)
	}

	func testNeverSignsADeviceInToSignItOut() async throws {
		let alice = world.phone("alice")
		try await alice.client.signOut()
		try await alice.client.signOut()
		XCTAssertEqual(alice.sessions, 0)
		// Revoked by Onjoss: signed out without a Session token.
		try await alice.client.signIn()
		world.onjoss.revoke(alice.deviceId!)
		await settle(16 * 60_000)
		try await alice.client.signOut()
		XCTAssertEqual(alice.sessions, 1)
		XCTAssertNil(alice.store.device)
	}

	func testSignsOutWhenOnjossNoLongerAcceptsTheJwtAndForgetsTheDeviceWhenUnreachable() async throws {
		let w = world!
		let carol = w.phone("carol")
		try await carol.client.signIn()
		w.onjoss.onRequest[.signOut] = { _ in throw OnjossError("not_signed_in") }
		try await carol.client.signOut()
		XCTAssertFalse(carol.client.state.signedIn)
		try await carol.client.signIn()
		w.onjoss.onRequest[.signOut] = { _ in throw Boom("network unreachable") }
		var failed = await codeOf { try await carol.client.signOut() }
		XCTAssertEqual(failed, "Error: network unreachable")
		XCTAssertFalse(carol.client.state.signedIn)
		XCTAssertNil(carol.store.device)
		try await carol.client.signIn()
		w.onjoss.onRequest[.signOut] = { _ in throw OnjossError("rate_limited") }
		failed = await codeOf { try await carol.client.signOut() }
		XCTAssertEqual(failed, "rate_limited")
		XCTAssertNil(carol.store.device)
	}

	func testRegistersTheDeviceAndReportsErrorsOncePerKind() async throws {
		let alice = world.phone("alice")
		try await alice.client.register(
			DeviceInfo(platform: "ios", appVersion: "1.0.0", appIdentifier: "app.example", voipToken: "voip-1"))
		XCTAssertEqual(world.onjoss.device(alice.deviceId!).registered?["voipToken"], "voip-1")
		XCTAssertTrue(alice.client.reportError("push_failed", "no handler for 10.0.0.1"))
		XCTAssertFalse(alice.client.reportError("push_failed", "again"))
		await settle()
		XCTAssertEqual(world.onjoss.reports.map(\.report.message), ["no handler for [ip]"])
	}

	func testRingsFromThePushNoWatchRequestBeforeTheCallLink() async throws {
		let (_, bob) = try await world.ringing()
		XCTAssertEqual(world.onjoss.sentOf(.watch).count, 0)
		XCTAssertEqual(bob.call?.state, .ringing)
		XCTAssertTrue(bob.call!.linkOpen)
	}

	func testAsksOnjossAboutAPushWhoseRingDeadlineHasPassedALatePushDoesNotRing() async throws {
		let w = world!
		let alice = w.phone("alice")
		let bob = w.phone("bob")
		try await alice.client.signIn()
		try await bob.client.signIn()
		try await alice.client.call("bob")
		try await alice.client.end()
		let push = w.onjoss.pushes.last!.payload
		await settle(ringMs + 1)
		try await bob.client.handlePush(push)
		XCTAssertEqual(w.onjoss.sentOf(.watch).count, 1)
		XCTAssertEqual(bob.call?.state, .ended)
		XCTAssertEqual(bob.client.openConnections(), 0)
	}

	func testStopsRingingByItselfWhenTheCallLinkNeverConfirmsARingTakenFromItsPush() async throws {
		let w = world!
		let alice = w.phone("alice")
		let bob = w.phone("bob")
		try await alice.client.signIn()
		try await bob.client.signIn()
		try await alice.client.call("bob")
		let push = w.onjoss.pushes.last!.payload
		// The link opens but never answers.
		w.onjoss.onOpenLink = { _ in throw Boom("stuck") }
		w.onjoss.onRequest[.decline] = { _ in
			XCTFail("never sent")
			return nil
		}
		try await bob.client.handlePush(push)
		await settle(400)
		XCTAssertEqual(bob.call?.state, .ringing)
		await settle(ringMs + ringGraceMs)
		XCTAssertEqual(bob.call?.state, .ended)
	}

	func testKeepsARingTheCallLinkConfirmedOnjossEndsAnUnansweredCallItself() async throws {
		let (_, bob) = try await world.ringing()
		await settle(ringMs + ringGraceMs)
		XCTAssertEqual(bob.call?.state, .ringing)
	}

	func testShowsNoCallOnAPhoneThatCannotSignIn() async throws {
		let w = world!
		let alice = w.phone("alice")
		try await alice.client.signIn()
		try await alice.client.call("bob")
		let bob = w.phone("bob")
		w.onjoss.onExchange = { _ in throw Boom("offline") }
		let failed = await codeOf {
			try await bob.client.handlePush(
				PushPayload(callId: "k1", kind: "ring", callerEndUserId: "alice", ringsUntil: w.clock.now() + ringMs))
		}
		XCTAssertEqual(failed, "Error: offline")
		XCTAssertNil(bob.call)
	}

	func testReusesTheKeptDeviceJwtNoExchangeOnTheNextLaunch() async throws {
		let store = MemoryStore()
		try await world.phone("alice", store: store).client.signIn()
		let again = world.phone("alice", store: store)
		try await again.client.reconcile()
		XCTAssertEqual(world.onjoss.exchanges, ["session"])
	}

	func testSignsInAgainAndRegistersWhenOnjossNoLongerKnowsTheDeviceItKept() async throws {
		let store = MemoryStore()
		let first = world.phone("alice", store: store)
		try await first.client.register(
			DeviceInfo(platform: "ios", appVersion: "1.0.0", appIdentifier: "app.example", voipToken: "voip-1"))
		let old = first.deviceId!
		world.onjoss.revoke(old)
		try await first.client.reconcile()
		await settle()
		let fresh = first.deviceId!
		XCTAssertNotEqual(fresh, old)
		XCTAssertEqual(world.onjoss.device(fresh).registered?["voipToken"], "voip-1")
	}

	func testReportsANewDeviceItCouldNotRegisterAndGoesOn() async throws {
		let alice = world.phone("alice")
		try await alice.client.register(DeviceInfo(platform: "ios", appVersion: "1.0.0"))
		world.onjoss.revoke(alice.deviceId!)
		world.onjoss.onRequest[.register] = { _ in throw Boom("offline") }
		try await alice.client.reconcile()
		await settle()
		XCTAssertEqual(world.onjoss.reports.map(\.report.kind), ["register_failed"])
	}

	func testRegistersOnlyWhenSomethingChangedAndAnUnchangedDeviceOnceADay() async throws {
		let w = world!
		let store = MemoryStore()
		let info = DeviceInfo(platform: "ios", appVersion: "1.0.0", appIdentifier: "app.example", voipToken: "voip-1")
		let changed = DeviceInfo(platform: "ios", appVersion: "1.0.0", appIdentifier: "app.example", voipToken: "voip-2")
		try await w.phone("alice", store: store).client.register(info)
		try await w.phone("alice", store: store).client.register(info)
		XCTAssertEqual(w.onjoss.sentOf(.register).count, 1)
		try await w.phone("alice", store: store).client.register(changed)
		XCTAssertEqual(w.onjoss.sentOf(.register).count, 2)
		await settle(registerEveryMs)
		try await w.phone("alice", store: store).client.register(changed)
		XCTAssertEqual(w.onjoss.sentOf(.register).count, 3)
		// A mark from the future proves nothing.
		store.device!.notes = store.device!.notes.mapValues {
			"\($0.split(separator: "@")[0])@\(w.clock.now() + 60_000)"
		}
		try await w.phone("alice", store: store).client.register(changed)
		XCTAssertEqual(w.onjoss.sentOf(.register).count, 4)
	}

	func testSendsTheSameRegistrationOnceWhenAskedTwiceAtOnceAndAgainAfterAFailure() async throws {
		let w = world!
		let alice = w.phone("alice")
		try await alice.client.signIn()
		let info = DeviceInfo(platform: "ios", appVersion: "1.0.0")
		let first = Task { try await alice.client.register(info) }
		let second = Task { try await alice.client.register(info) }
		try await first.value
		try await second.value
		XCTAssertEqual(w.onjoss.sentOf(.register).count, 1)
		let bob = w.phone("bob")
		w.onjoss.onRequest[.register] = { _ in throw Boom("offline") }
		let failed = await codeOf { try await bob.client.register(info) }
		XCTAssertEqual(failed, "Error: offline")
		w.onjoss.onRequest[.register] = nil
		bob.store.failSave = Boom("locked")
		try await bob.client.register(info)
		bob.store.failSave = nil
		// Unsaved, the next launch registers again.
		try await w.phone("bob", store: bob.store).client.register(info)
		XCTAssertEqual(w.onjoss.sentOf(.register).count, 4)
	}

	func testReportsALastingConditionOnceForTheSameMarkAndNotWhenItCouldNotBeSent() async throws {
		let w = world!
		let alice = w.phone("alice")
		try await alice.client.reportErrorOnce("call_setup_incomplete", "voip", mark: "1.0:voip")
		XCTAssertTrue(w.onjoss.reports.isEmpty)
		try await alice.client.signIn()
		try await alice.client.reportErrorOnce("call_setup_incomplete", "voip", mark: "1.0:voip")
		try await alice.client.reportErrorOnce("call_setup_incomplete", "voip", mark: "1.0:voip")
		let again = w.phone("alice", store: alice.store)
		try await again.client.signIn()
		try await again.client.reportErrorOnce("call_setup_incomplete", "voip", mark: "1.0:voip")
		try await again.client.reportErrorOnce("call_setup_incomplete", "", mark: nil)
		await settle()
		XCTAssertEqual(w.onjoss.reports.count, 1)
		XCTAssertNil(alice.store.device!.notes["reported.call_setup_incomplete"])
	}

	func testShowsNoCallForAPushAboutACallOnjossDoesNotKnow() async throws {
		let bob = world.phone("bob")
		try await bob.client.signIn()
		var failed = await codeOf { try await bob.client.handlePush(PushPayload(callId: "k-unknown", kind: "ring")) }
		XCTAssertEqual(failed, "not_found")
		XCTAssertNil(bob.call)
		// Not stuck: the same push is handled again.
		failed = await codeOf { try await bob.client.handlePush(PushPayload(callId: "k-unknown", kind: "ring")) }
		XCTAssertEqual(failed, "not_found")
		XCTAssertEqual(world.onjoss.sentOf(.watch).count, 2)
	}

	func testRingsFromAPushWithoutADeadlineAndDisposesAnIdleClient() async throws {
		let w = world!
		let alice = w.phone("alice")
		let bob = w.phone("bob")
		try await alice.client.signIn()
		try await bob.client.signIn()
		let callId = try await alice.client.call("bob")
		try await bob.client.handlePush(PushPayload(callId: callId, kind: "ring", callerEndUserId: "alice"))
		await settle(ringMs + ringGraceMs + 1)
		XCTAssertEqual(bob.call?.state, .ringing)
		w.phone("carol").client.dispose()
	}

	func testResumesACallThisPhoneGaveUpOnOrANewerOneAfterTheEarlierOneEnded() async throws {
		let w = world!
		let (alice, bob) = try await w.ringing()
		let first = bob.call!.callId
		// Bob's Call link fails twice: the Call ends on his phone only, Onjoss still rings him.
		w.onjoss.failLinks(first, Boom("socket closed"), deviceId: bob.deviceId)
		await settle(500)
		w.onjoss.failLinks(first, Boom("socket closed"), deviceId: bob.deviceId)
		await settle()
		XCTAssertEqual(bob.call?.endReason, .networkLost)
		try await bob.client.reconcile()
		XCTAssertEqual(bob.call?.callId, first)
		XCTAssertEqual(bob.call?.state, .ringing)
		try await alice.client.end()
		await settle()
		let second = try await alice.client.call("bob")
		try await bob.client.reconcile()
		XCTAssertEqual(bob.call?.callId, second)
	}

	func testSignsOutADeviceOnjossRevokedMeanwhile() async throws {
		let alice = world.phone("alice")
		try await alice.client.signIn()
		world.onjoss.revoke(alice.deviceId!)
		try await alice.client.signOut()
		XCTAssertFalse(alice.client.state.signedIn)
	}

	func testFingerprintsWhatWasRegisteredAsSdkCoreDoes() {
		XCTAssertEqual(fingerprint(["a", nil, "b"]), fingerprint(["a", nil, "b"]))
		XCTAssertNotEqual(fingerprint(["a", nil]), fingerprint([nil, "a"]))
	}
}
