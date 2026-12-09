import XCTest
@testable import OnjossCore

/** One ActiveCall over a scripted transport and peers driven by hand. */
@MainActor
private final class Setup {
	let clock: TestClock
	let transport: Scripted
	var peers: [ManualPeer] = []
	/** New peer connections fail to create an offer or an answer. */
	var negotiationFails: Error?
	var offerGate: Deferred<Bool>?
	var platformFails: Error?
	var random = 0.5
	var timings = CallTimings()
	let auth: Auth
	private(set) var call: ActiveCall!
	private var platform: ManualPlatform!

	@MainActor
	final class ManualPlatform: Platform {
		weak var setup: Setup?

		func createPeerConnection(_ ice: IceConfiguration, audio: Bool) throws -> PeerConnection {
			let setup = setup!
			if let failure = setup.platformFails { throw failure }
			let peer = ManualPeer(audio: audio)
			peer.negotiationFails = setup.negotiationFails
			peer.offerGate = setup.offerGate
			setup.peers.append(peer)
			return peer
		}

		func log(_ level: LogLevel, _ message: String) {}
	}

	init(_ clock: TestClock, _ initial: CallReply = reply(), timings: CallTimings = CallTimings()) {
		self.clock = clock
		self.timings = timings
		transport = Scripted(clock: clock)
		auth = Auth(transport: transport, store: MemoryStore(), getSessionToken: { "session" }, log: { _, _ in }, clock: clock)
		platform = ManualPlatform()
		platform.setup = self
		let transport = transport
		call = ActiveCall(
			initial,
			deps: CallDeps(
				timings: timings, transport: transport, auth: auth, platform: platform,
				reporter: Reporter(transport: transport, peek: { "t" }),
				request: { fn, args in try await transport.request(fn, args, token: "t") }, onChange: {},
				random: { [weak self] in self?.random ?? 0.5 }, clock: clock))
	}

	var links: [ScriptedLink] { transport.links }
	var requests: [(fn: SdkFunction, args: [String: JSON])] { transport.requests }
	var peer: ManualPeer { peers[0] }

	func on(_ fn: SdkFunction, _ handler: @escaping ([String: JSON]) async throws -> JSON) {
		transport.handlers[fn] = handler
	}

	func signals() -> [String] {
		sent(.signal).map { "\($0["kind"]!.stringValue!):\($0["generation"]!.intValue!)" }
	}

	func sent(_ fn: SdkFunction) -> [[String: JSON]] { requests.filter { $0.fn == fn }.map(\.args) }

	func candidates() -> [[String]] {
		sent(.signal).filter { $0["kind"] == "candidates" }.map { args in
			guard case .array(let items)? = args["candidates"] else { return [] }
			return items.compactMap(\.stringValue)
		}
	}

	func reported(_ kind: String) -> [String] { transport.reports.filter { $0.kind == kind }.map(\.message) }

	func update(_ link: Int, _ reply: WatchReply) async {
		links[link].update(reply)
		await clock.settle()
	}

	/** Onjoss no longer signs this Device in. */
	func signOut() async throws {
		try await auth.forget()
		transport.signedOut = true
	}

	/** A caller whose Call was accepted: the offer left, its peer connection gathers. */
	@discardableResult
	func negotiating() async throws -> Setup {
		try await call.openLink()
		await update(0, watch(state: .connecting))
		return self
	}

	/** Media connected and reported: the Call is active, its link closed. */
	@discardableResult
	func active() async throws -> Setup {
		if transport.handlers[.heartbeat] == nil { on(.heartbeat) { _ in ["action": "continue"] } }
		try await negotiating()
		peer.state(.connected)
		await clock.settle()
		return self
	}
}

@MainActor
final class ActiveCallTests: XCTestCase {
	let clock = TestClock()

	private func setup(_ initial: CallReply = reply()) -> Setup { Setup(clock, initial) }

	func testOpensOneCallLinkAndNoneOnceEnded() async throws {
		let s = setup()
		// Both wait for the same sign-in.
		let signedIn = Deferred<Bool>()
		s.transport.sessionGate = signedIn
		let first = Task { try await s.call.openLink() }
		let second = Task { try await s.call.openLink() }
		await clock.settle()
		signedIn.complete(true)
		try await first.value
		try await second.value
		XCTAssertEqual(s.links.count, 1)
		s.call.apply(reply(state: .ended, endReason: .cancelled))
		try await s.call.openLink()
		XCTAssertEqual(s.links.count, 1)
		await s.update(0, watch(state: .connecting))
		XCTAssertEqual(s.call.state, .ended)
		// Ended while it waited for the Device JWT.
		let late = setup()
		let gate = Deferred<Bool>()
		late.transport.sessionGate = gate
		let opening = Task { try await late.call.openLink() }
		await clock.settle()
		late.call.apply(reply(state: .ended, endReason: .cancelled))
		gate.complete(true)
		try await opening.value
		XCTAssertEqual(late.links.count, 0)
	}

	func testReportsCallLinkErrorsAndClosesTheLinkAtOnce() async throws {
		let s = setup()
		try await s.call.openLink()
		s.links[0].error(Boom("socket closed"))
		await clock.settle()
		XCTAssertEqual(s.reported("call_link_failed"), ["Error: socket closed"])
		XCTAssertTrue(s.links[0].closed)
		XCTAssertFalse(s.call.view.linkOpen)
	}

	func testTheCallerQueuesCandidatesUntilTheAnswerBatchingThem() async throws {
		let s = try await setup().negotiating()
		s.peer.candidate("c1")
		s.peer.candidate("c2")
		await clock.advance(200)
		await s.update(
			0,
			watch(
				state: .connecting, negotiation: 1,
				signals: [
					Signal(id: "s1", kind: .candidates, generation: 1, candidates: ["r1"]),
					Signal(id: "s2", kind: .answer, generation: 1, sdp: "answer"),
					Signal(id: "s3", kind: .endOfCandidates, generation: 1),
					Signal(id: "s4", kind: .candidates, generation: 1, candidates: ["r2"]),
					Signal(id: "s5", kind: .candidates, generation: 1),
				]))
		XCTAssertEqual(s.peer.candidates, ["r1", "r2"])
		s.peer.candidate(nil)
		await clock.settle()
		// `endOfCandidates` is read from older SDKs (s3) and never sent: nothing uses it.
		XCTAssertEqual(s.signals(), ["offer:1", "candidates:1"])
	}

	func testSendsAFullBatchOfCandidatesAtOnce() async throws {
		let s = try await setup().negotiating()
		for i in 0..<64 { s.peer.candidate("c\(i)") }
		await clock.settle()
		XCTAssertEqual(s.signals(), ["offer:1", "candidates:1"])
	}

	func testACalleeThatResumesAnActiveCallAsksTheCallerForANewOfferOnce() async throws {
		let s = setup(reply(role: .callee, state: .active))
		try await s.call.openLink()
		// The offer this negotiation already carried was for the peer connection the app lost: not answered again.
		let stale = Signal(id: "old", kind: .offer, generation: 2, sdp: "old-offer")
		await s.update(0, watch(role: .callee, state: .active, negotiation: 2, signals: [stale]))
		await s.update(0, watch(role: .callee, state: .active, negotiation: 2, signals: [stale]))
		XCTAssertEqual(s.signals(), ["restartRequest:2"])
		XCTAssertEqual(s.peers.count, 0)
		await s.update(
			0,
			watch(
				role: .callee, state: .active, negotiation: 3,
				signals: [Signal(id: "new", kind: .offer, generation: 3, sdp: "new-offer")]))
		XCTAssertEqual(s.signals(), ["restartRequest:2", "answer:3"])
		XCTAssertEqual(s.peer.calls, ["acceptOffer:new-offer"])
	}

	func testTheCallerAnswersARestartRequestForTheCurrentNegotiationOnly() async throws {
		let s = try await setup().negotiating()
		await s.update(
			0,
			watch(
				state: .active, negotiation: 1,
				signals: [
					Signal(id: "old", kind: .restartRequest, generation: 0),
					Signal(id: "future", kind: .restartRequest, generation: 5),
					Signal(id: "r", kind: .restartRequest, generation: 1),
				]))
		XCTAssertEqual(s.signals(), ["offer:1", "offer:2"])
	}

	func testIgnoresAnAnswerThatLandsAfterARestartReplacedThePeerConnection() async throws {
		let s = try await setup().negotiating()
		let gate = Deferred<Bool>()
		s.peer.answerGate = gate
		await s.update(
			0,
			watch(
				state: .active, negotiation: 1,
				signals: [
					Signal(id: "a", kind: .answer, generation: 1),
					Signal(id: "c", kind: .candidates, generation: 1, candidates: ["r1"]),
				]))
		s.peer.state(.disconnected)
		await clock.settle()
		gate.complete(true)
		await clock.settle()
		XCTAssertEqual(s.peers[0].candidates, [])
		XCTAssertEqual(s.peers.count, 2)
	}

	func testReportsSignalsThatFailExceptStaleOnes() async throws {
		let s = setup()
		var attempt = 0
		s.on(.signal) { _ in
			attempt += 1
			throw OnjossError(attempt == 1 ? "stale_negotiation" : "rate_limited")
		}
		try await s.negotiating()
		await s.update(0, watch(state: .connecting, signals: [Signal(id: "x", kind: .offer, generation: 1)]))
		let failed = s.reported("signal_failed")
		XCTAssertEqual(failed.count, 1)
		XCTAssertTrue(failed[0].hasPrefix("sent answer 1: "))
		XCTAssertTrue(failed[0].contains("rate_limited"))
	}

	func testReportsASignalItCannotApply() async throws {
		let s = setup(reply(role: .callee, state: .connecting))
		try await s.call.openLink()
		await s.update(
			0,
			watch(
				role: .callee, state: .connecting, negotiation: 1,
				signals: [Signal(id: "o", kind: .offer, generation: 1, sdp: "o")]))
		s.peer.addFails = Boom("bad candidate")
		await s.update(
			0,
			watch(
				role: .callee, state: .connecting, negotiation: 1,
				signals: [Signal(id: "c", kind: .candidates, generation: 1, candidates: ["x"])]))
		XCTAssertEqual(s.reported("signal_failed"), ["received candidates 1: Error: bad candidate"])
	}

	func testReportsAnOfferItCannotAnswer() async throws {
		let s = setup(reply(role: .callee, state: .connecting))
		try await s.call.openLink()
		s.negotiationFails = Boom("no offer")
		await s.update(
			0,
			watch(
				role: .callee, state: .connecting, negotiation: 1,
				signals: [Signal(id: "o", kind: .offer, generation: 1, sdp: "o")]))
		XCTAssertEqual(s.reported("signal_failed"), ["received offer 1: Error: no offer"])
		// The answer it promised never leaves.
		XCTAssertEqual(s.signals(), [])
	}

	func testDropsWhatTheCallLinkBroughtOnceTheCallEnds() async throws {
		let s = setup(reply(role: .callee, state: .connecting))
		try await s.call.openLink()
		await s.update(
			0,
			watch(
				role: .callee, state: .connecting, negotiation: 1,
				signals: [Signal(id: "o", kind: .offer, generation: 1, sdp: "o")]))
		let adding = Deferred<Bool>()
		s.peer.addGate = adding
		s.links[0].update(
			watch(
				role: .callee, state: .connecting, negotiation: 1,
				signals: [Signal(id: "c1", kind: .candidates, generation: 1, candidates: ["a"])]))
		s.links[0].update(
			watch(
				role: .callee, state: .connecting, negotiation: 1,
				signals: [Signal(id: "c2", kind: .candidates, generation: 1, candidates: ["b"])]))
		await clock.settle()
		s.call.apply(reply(role: .callee, state: .ended, endReason: .remoteEnded))
		adding.complete(true)
		await clock.settle()
		XCTAssertEqual(s.peer.candidates, ["a"])
	}

	func testIgnoresWhatAReplacedPeerConnectionStillSaysAndStartsTheNewOneMuted() async throws {
		let s = try await setup().active()
		s.call.setMuted(true)
		let old = s.peer
		old.state(.disconnected)
		await clock.settle()
		XCTAssertEqual(s.peers[1].muted, true)
		old.candidate("late")
		old.control(.hangup)
		await clock.advance(1_000)
		XCTAssertEqual(s.call.state, .active)
		XCTAssertEqual(s.candidates(), [])
	}

	func testKeepsMuteAndHoldBeforeMediaForThePeerConnectionToCome() async throws {
		let s = setup()
		s.call.setMuted(true)
		s.call.setHeld(true)
		XCTAssertTrue(s.call.view.muted && s.call.view.held)
		try await s.negotiating()
		XCTAssertEqual(s.peer.muted, true)
	}

	func testDropsSignalsOnceTheCallEnds() async throws {
		let s = setup()
		let offer = Deferred<Bool>()
		s.offerGate = offer
		try await s.call.openLink()
		await s.update(0, watch(state: .connecting))
		s.call.apply(reply(state: .ended, endReason: .remoteEnded))
		offer.complete(true)
		await clock.settle()
		XCTAssertEqual(s.signals(), [])
	}

	func testAConnectionThatFailsBeforeMediaConnectsEndsTheCall() async throws {
		let s = try await setup().negotiating()
		s.peer.state(.disconnected)
		s.peer.state(.closed)
		await clock.settle()
		XCTAssertEqual(s.call.state, .connecting)
		s.peer.state(.failed)
		await clock.settle()
		XCTAssertEqual(s.call.endReason, .connectionFailed)
	}

	func testStopsWhenOnjossSaysTheCallEndedAsMediaConnects() async throws {
		let s = setup()
		s.on(.report) { _ in reply(state: .ended, endReason: .cancelled).json }
		try await s.negotiating()
		s.peer.state(.connected)
		await clock.advance(10_000)
		XCTAssertEqual(s.call.view.state, .ended)
		XCTAssertEqual(s.call.view.endReason, .cancelled)
		XCTAssertNil(s.call.view.path)
	}

	func testReportsAConnectionReportItCouldNotSend() async throws {
		let s = setup()
		s.on(.report) { _ in throw Boom("offline") }
		try await s.negotiating()
		s.peer.state(.connected)
		await clock.settle()
		XCTAssertEqual(s.reported("report_failed"), ["Error: offline"])
	}

	func testASecondDropDuringARestartWaitsForTheSameGracePeriod() async throws {
		let s = try await setup().active()
		s.peer.state(.disconnected)
		await clock.settle()
		XCTAssertEqual(s.peers.count, 2)
		s.peers[1].state(.failed)
		await clock.settle()
		XCTAssertEqual(s.peers.count, 2)
		XCTAssertEqual(s.call.state, .active)
		XCTAssertTrue(s.call.view.reconnecting)
		await clock.advance(CallTimings().restartGraceMs)
		XCTAssertEqual(s.call.endReason, .connectionFailed)
	}

	func testSamplesMediaReportsFailuresAndStopsAfterTheEnd() async throws {
		let s = try await setup().active()
		await clock.advance(sampleIntervalMs)
		XCTAssertEqual(s.call.view.path, .relay)
		s.peer.sampleResult = { throw Boom("stats gone") }
		await clock.advance(sampleIntervalMs)
		XCTAssertEqual(s.reported("stats_failed"), ["Error: stats gone"])
		s.call.dispose()
		await clock.advance(120_000)
		s.call.dispose()
	}

	func testReportsHeartbeatsThatFailAndKeepsBeatingEndsWhenToldTo() async throws {
		let s = setup()
		var beats = 0
		s.on(.heartbeat) { _ in
			beats += 1
			if beats == 1 { throw Boom("offline") }
			return ["action": "end", "reason": "revoked"]
		}
		s.on(.end) { _ in reply(state: .ended).json }
		try await s.active()
		await clock.advance(heartbeatIntervalMs)
		XCTAssertEqual(s.reported("heartbeat_failed"), ["Error: offline"])
		await clock.advance(heartbeatIntervalMs)
		XCTAssertEqual(s.call.endReason, .revoked)
		// The end report carries the metrics.
		XCTAssertEqual(s.sent(.end).count, 1)
		XCTAssertNotNil(s.sent(.end).first?["metrics"])
	}

	func testEndsRemoteEndedWhenABeatSaysEndWithoutAReason() async throws {
		let s = setup()
		s.on(.heartbeat) { _ in ["action": "end"] }
		s.on(.end) { _ in reply(state: .ended).json }
		try await s.active()
		await clock.advance(heartbeatIntervalMs)
		XCTAssertEqual(s.call.endReason, .remoteEnded)
	}

	func testAPeerHangUpEndsTheCallEvenWhenTellingOnjossFails() async throws {
		let s = setup()
		s.on(.end) { _ in throw Boom("offline") }
		try await s.negotiating()
		s.peer.control(.hangup)
		await clock.settle()
		XCTAssertEqual(s.call.endReason, .remoteEnded)
	}

	func testReportsACallLinkItCannotReopenDuringARestartAndAnEndReportItCannotSend() async throws {
		let s = setup()
		s.on(.end) { _ in throw Boom("offline") }
		try await s.active()
		try await s.signOut()
		s.peer.state(.disconnected)
		await clock.settle()
		XCTAssertEqual(s.peers.count, 2)
		XCTAssertEqual(s.reported("call_link_failed"), ["Error: signed out"])
		s.call.apply(reply(state: .ended, endReason: .revoked))
		await clock.settle()
		XCTAssertEqual(s.reported("end_report_failed"), ["Error: offline"])
	}

	func testStopsSamplingAndHeartbeatingWhenTheCallEndsWhileAReadingOrHeartbeatIsInFlight() async throws {
		let s = setup()
		let beat = Deferred<JSON>()
		s.on(.heartbeat) { _ in try await beat.value() }
		s.on(.end) { _ in reply(state: .ended).json }
		try await s.active()
		let reading = Deferred<MediaSample>()
		s.peer.sampleResult = { try await reading.value() }
		await clock.advance(heartbeatIntervalMs)
		s.call.apply(reply(state: .ended, endReason: .remoteEnded))
		reading.complete(MediaSample(path: .direct))
		beat.complete(["action": "continue"])
		await clock.advance(2 * heartbeatIntervalMs)
		XCTAssertEqual(s.sent(.heartbeat).count, 1)
	}

	func testMutesAndHoldsTheMicrophoneAndTellsThePeer() async throws {
		let s = try await setup().active()
		s.call.setMuted(true)
		s.call.setHeld(true)
		s.call.setHeld(true)
		s.call.setMuted(false)
		XCTAssertEqual(s.peer.muted, true)
		s.call.setHeld(false)
		XCTAssertEqual(s.peer.muted, false)
		XCTAssertEqual(
			s.peer.calls.filter { $0.hasPrefix("control") },
			["control:mute", "control:hold", "control:unmute", "control:unhold"])
		s.peer.control(.mute)
		s.peer.control(.hold)
		await clock.settle()
		XCTAssertTrue(s.call.view.peerMuted && s.call.view.peerHeld)
		s.peer.control(.unmute)
		s.peer.control(.unhold)
		await clock.settle()
		XCTAssertFalse(s.call.view.peerMuted || s.call.view.peerHeld)
	}

	func testEndsACallRungFromItsPushWhenTheCallLinkNeverConfirmsIt() async throws {
		let s = setup(reply(role: .callee))
		s.call.ringUntil(clock.now() - 1_000)
		await clock.advance(ringGraceMs)
		XCTAssertEqual(s.call.endReason, .unanswered)
		let confirmed = setup(reply(role: .callee))
		try await confirmed.call.openLink()
		await confirmed.update(0, watch(role: .callee))
		confirmed.call.ringUntil(clock.now() + 1_000)
		await clock.advance(1_000 + ringGraceMs)
		XCTAssertEqual(confirmed.call.state, .ringing)
	}

	// MARK: Candidate signals

	func testWaits200MsForMoreCandidatesBeforeASignalLeaves() async throws {
		let s = try await setup().negotiating()
		s.peer.candidate("c1")
		await clock.advance(199)
		s.peer.candidate("c2")
		await clock.settle()
		XCTAssertEqual(s.candidates(), [])
		await clock.advance(1)
		XCTAssertEqual(s.candidates(), [["c1", "c2"]])
	}

	func testNeverStartsASignalWhileOneIsOnItsWayWhatIsGatheredMeanwhileIsTheNextBatch() async throws {
		let s = setup()
		let gates = [Deferred<Bool>(), Deferred<Bool>()]
		var signal = 0
		s.on(.signal) { args in
			if args["kind"] == "candidates" {
				signal += 1
				_ = try await gates[signal - 1].value()
			}
			return .null
		}
		try await s.negotiating()
		s.peer.candidate("c1")
		await clock.advance(200)
		// On its way. Three windows pass and gathering ends: still one signal.
		s.peer.candidate("c2")
		await clock.advance(200)
		s.peer.candidate("c3")
		await clock.advance(200)
		s.peer.candidate("c4")
		s.peer.candidate(nil)
		await clock.advance(200)
		XCTAssertEqual(s.candidates(), [["c1"]])
		gates[0].complete(true)
		await clock.settle()
		// The final partial batch leaves without waiting for a window, and nothing follows it.
		XCTAssertEqual(s.candidates(), [["c1"], ["c2", "c3", "c4"]])
		gates[1].complete(true)
		await clock.advance(1_000)
		XCTAssertEqual(s.signals(), ["offer:1", "candidates:1", "candidates:1"])
	}

	func testSendsWhatWasGatheredWhileTheOfferWasOnItsWayInOneSignal() async throws {
		let s = setup()
		let offer = Deferred<Bool>()
		s.on(.signal) { args in
			if args["kind"] == "offer" { _ = try await offer.value() }
			return .null
		}
		try await s.negotiating()
		s.peer.candidate("c1")
		await clock.advance(200)
		s.peer.candidate("c2")
		await clock.advance(200)
		s.peer.candidate("c3")
		offer.complete(true)
		await clock.settle()
		XCTAssertEqual(s.candidates(), [["c1", "c2", "c3"]])
		await clock.advance(1_000)
		XCTAssertEqual(s.signals(), ["offer:1", "candidates:1"])
	}

	func testKeepsTo64CandidatesASignalTheRestIsTheNextBatch() async throws {
		let s = try await setup().negotiating()
		for i in 0..<70 { s.peer.candidate("c\(i)") }
		s.peer.candidate(nil)
		await clock.settle()
		XCTAssertEqual(s.candidates().map(\.count), [64, 6])
	}

	func testDropsTheBatchOfANegotiationANewPeerConnectionReplaced() async throws {
		let s = try await setup().negotiating()
		s.peer.candidate("old")
		// The callee asks for a restart before the window ends.
		await s.update(
			0, watch(state: .active, negotiation: 1, signals: [Signal(id: "r", kind: .restartRequest, generation: 1)]))
		await clock.advance(200)
		XCTAssertEqual(s.peers.count, 2)
		XCTAssertEqual(s.candidates(), [])
	}

	func testNeverSendsAnOldPeerConnectionsCandidatesUnderANegotiationItHasOnlyHeardOf() async throws {
		let s = setup(reply(role: .callee, state: .connecting))
		try await s.call.openLink()
		let offer = Signal(id: "o1", kind: .offer, generation: 1, sdp: "v=0")
		await s.update(0, watch(role: .callee, state: .connecting, negotiation: 1, signals: [offer]))
		// The caller's candidate is still being added when the link announces the next offer.
		let adding = Deferred<Bool>()
		let old = s.peer
		old.addGate = adding
		await s.update(
			0,
			watch(
				role: .callee, state: .connecting, negotiation: 1,
				signals: [offer, Signal(id: "c1", kind: .candidates, generation: 1, candidates: ["remote"])]))
		await s.update(
			0,
			watch(
				role: .callee, state: .connecting, negotiation: 2,
				signals: [Signal(id: "o2", kind: .offer, generation: 2, sdp: "v=0")]))
		old.candidate("late")
		old.candidate(nil)
		await clock.settle()
		// It leaves as what it is, a candidate of negotiation 1 (Onjoss drops a stale one), never as one of 2.
		XCTAssertEqual(s.signals(), ["answer:1", "candidates:1"])
		adding.complete(true)
		await clock.settle()
		XCTAssertEqual(s.signals(), ["answer:1", "candidates:1", "answer:2"])
	}

	func testDropsAQueuedBatchTooThenSendsTheNewNegotiationItsOwn() async throws {
		let s = setup()
		let offer = Deferred<Bool>()
		var offers = 0
		s.on(.signal) { args in
			if args["kind"] == "offer" {
				offers += 1
				if offers == 1 { _ = try await offer.value() }
			}
			return .null
		}
		try await s.negotiating()
		s.peer.candidate("old")
		await clock.advance(200)
		await s.update(
			0, watch(state: .active, negotiation: 1, signals: [Signal(id: "r", kind: .restartRequest, generation: 1)]))
		s.peers[1].candidate("new")
		s.peers[1].candidate(nil)
		offer.complete(true)
		await clock.settle()
		XCTAssertEqual(s.signals(), ["offer:1", "offer:2", "candidates:2"])
		XCTAssertEqual(s.candidates(), [["new"]])
	}

	func testEndsTheOfferItCouldNotCreateWithoutSendingIt() async throws {
		let s = setup()
		s.negotiationFails = Boom("no offer")
		try await s.negotiating()
		XCTAssertEqual(s.signals(), [])
		XCTAssertEqual(s.reported("signal_failed"), ["sent offer 1: Error: no offer"])
	}

	// MARK: Heartbeat

	func testBeatsEvery120SEachBeatUpTo10PercentEarlyOrLate() async throws {
		let s = setup()
		s.random = 0
		try await s.active()
		await clock.advance(107_999)
		XCTAssertEqual(s.sent(.heartbeat).count, 0)
		s.random = 0.999_999
		await clock.advance(1)
		XCTAssertEqual(s.sent(.heartbeat).count, 1)
		await clock.advance(131_998)
		XCTAssertEqual(s.sent(.heartbeat).count, 1)
		await clock.advance(2)
		XCTAssertEqual(s.sent(.heartbeat).count, 2)
	}

	func testStopsAndEndsTheCallWhenOnjossRefusesForGoodNoLaterBeatCanSucceed() async throws {
		for code in ["not_found", "forbidden", "device_revoked"] {
			let s = setup()
			s.on(.heartbeat) { _ in throw OnjossError(code) }
			try await s.active()
			await clock.advance(heartbeatIntervalMs)
			XCTAssertEqual(s.call.view.endReason, .revoked)
			XCTAssertEqual(s.reported("heartbeat_failed").count, 1)
			XCTAssertTrue(s.reported("heartbeat_failed")[0].contains(code))
			await clock.advance(600_000)
			XCTAssertEqual(s.sent(.heartbeat).count, 1)
			// No end report: it would be refused the same way.
			XCTAssertEqual(s.sent(.end).count, 0)
		}
	}

	func testKeepsBeatingAfterARefusalThatMayPass() async throws {
		let s = setup()
		s.on(.heartbeat) { _ in throw OnjossError("rate_limited") }
		try await s.active()
		await clock.advance(2 * heartbeatIntervalMs)
		XCTAssertEqual(s.sent(.heartbeat).count, 2)
		XCTAssertEqual(s.call.state, .active)
	}

	func testKeepsHowTheCallEndedWhenABeatIsRefusedAfterIt() async throws {
		let s = setup()
		let beat = Deferred<JSON>()
		s.on(.heartbeat) { _ in try await beat.value() }
		s.on(.end) { _ in reply().json }
		try await s.active()
		await clock.advance(heartbeatIntervalMs)
		s.call.apply(reply(state: .ended, endReason: .remoteEnded))
		beat.fail(OnjossError("not_found"))
		await clock.settle()
		XCTAssertEqual(s.call.endReason, .remoteEnded)
	}

	// MARK: Call link

	func testClosesBeforeTheConnectionReportWhoseReplyStillApplies() async throws {
		let s = setup()
		let reported = Deferred<JSON>()
		s.on(.report) { _ in try await reported.value() }
		try await s.negotiating()
		s.peer.state(.connected)
		// Connected twice while the report is on its way: one report.
		s.peer.state(.connected)
		await clock.settle()
		XCTAssertEqual(s.sent(.report).count, 1)
		XCTAssertTrue(s.links[0].closed)
		XCTAssertEqual(s.call.view.state, .connecting)
		XCTAssertFalse(s.call.view.linkOpen)
		s.on(.heartbeat) { _ in ["action": "continue"] }
		reported.complete(reply(state: .active).json)
		await clock.settle()
		XCTAssertEqual(s.call.state, .active)
		// It reopens for an ICE restart, as before.
		s.peer.state(.disconnected)
		await clock.settle()
		XCTAssertEqual(s.links.count, 2)
		XCTAssertTrue(s.call.view.linkOpen)
	}

	func testStaysEndedWhenTheConnectionReportRepliesAfterAHangUp() async throws {
		let s = setup()
		let reported = Deferred<JSON>()
		s.on(.report) { _ in try await reported.value() }
		s.on(.end) { _ in reply(state: .ended).json }
		try await s.negotiating()
		s.peer.state(.connected)
		await clock.settle()
		s.peer.control(.hangup)
		await clock.settle()
		reported.complete(reply(state: .active).json)
		await clock.advance(300_000)
		XCTAssertEqual(s.call.state, .ended)
		XCTAssertEqual(s.call.endReason, .remoteEnded)
		XCTAssertEqual(s.sent(.heartbeat).count, 0)
		XCTAssertEqual(s.transport.reports.count, 0)
	}

	func testReopensOnceAfterAnErrorALittleLaterAndRingsOn() async throws {
		let s = setup()
		s.random = 0
		try await s.call.openLink()
		s.links[0].error(Boom("socket closed"))
		await clock.settle()
		XCTAssertEqual(s.call.view.state, .ringing)
		XCTAssertFalse(s.call.view.linkOpen)
		await clock.advance(249)
		XCTAssertEqual(s.links.count, 1)
		await clock.advance(1)
		XCTAssertEqual(s.links.count, 2)
		XCTAssertEqual(s.transport.exchanges, ["session"])
		await s.update(1, watch(state: .connecting))
		XCTAssertEqual(s.call.view.state, .connecting)
		XCTAssertTrue(s.call.view.linkOpen)
	}

	func testACallerWhoseLinkFailsTwiceWhileRingingCancelsAndEnds() async throws {
		let s = setup()
		s.on(.cancel) { _ in reply().json }
		try await s.call.openLink()
		s.links[0].error(Boom("socket closed"))
		await clock.advance(500)
		s.links[1].error(Boom("socket closed again"))
		await clock.settle()
		XCTAssertEqual(s.call.view.endReason, .networkLost)
		XCTAssertFalse(s.call.view.linkOpen)
		XCTAssertTrue(s.links.allSatisfy(\.closed))
		XCTAssertEqual(s.requests.map(\.fn), [.cancel])
		XCTAssertEqual(s.reported("call_link_failed"), ["Error: socket closed"])
		// Bounded: nothing is retried after that.
		await clock.advance(60_000)
		XCTAssertEqual(s.links.count, 2)
	}

	func testARingingCalleeWhoseLinkFailsTwiceEndsHereOnly() async throws {
		let s = setup(reply(role: .callee))
		try await s.call.openLink()
		s.links[0].error(Boom("socket closed"))
		await clock.advance(500)
		s.links[1].error(Boom("socket closed"))
		await clock.settle()
		XCTAssertEqual(s.call.view.endReason, .networkLost)
		XCTAssertTrue(s.requests.isEmpty)
	}

	func testAnAcceptedCallWhoseLinkFailsTwiceBeforeMediaEndsOnOnjossTooEvenUnreachable() async throws {
		let s = setup()
		s.on(.end) { _ in throw Boom("offline") }
		try await s.negotiating()
		s.links[0].error(Boom("socket closed"))
		await clock.advance(500)
		s.links[1].error(Boom("socket closed"))
		await clock.settle()
		XCTAssertEqual(s.call.view.endReason, .networkLost)
		XCTAssertEqual(s.sent(.end), [["callId": "c1"]])
	}

	func testARestartWhoseLinkFailsTwiceEndsWithTheOneEndReport() async throws {
		let s = setup()
		s.on(.end) { _ in reply(state: .ended).json }
		try await s.active()
		s.peer.state(.disconnected)
		await clock.settle()
		s.links[1].error(Boom("socket closed"))
		await clock.advance(500)
		s.links[2].error(Boom("socket closed"))
		await clock.settle()
		XCTAssertEqual(s.call.view.endReason, .networkLost)
		XCTAssertEqual(s.sent(.end).count, 1)
		XCTAssertNotNil(s.sent(.end).first?["metrics"])
	}

	func testEachRestartHasItsOwnSingleRetryMediaThatConnectsResetsIt() async throws {
		let s = try await setup().active()
		for round in 0...1 {
			s.peers.last!.state(.disconnected)
			await clock.settle()
			s.links.last!.error(Boom("socket closed"))
			await clock.advance(500)
			XCTAssertEqual(s.links.count, 3 + 2 * round)
			s.peers.last!.state(.connected)
			await clock.settle()
		}
		XCTAssertEqual(s.call.view.state, .active)
		XCTAssertFalse(s.call.view.linkOpen)
	}

	func testEndsAtOnceWhenOnjossRefusesTheLinkForGood() async throws {
		for code in ["not_found", "forbidden", "device_revoked"] {
			let s = setup(reply(role: .callee))
			try await s.call.openLink()
			s.links[0].error(OnjossError(code))
			await clock.settle()
			XCTAssertEqual(s.call.view.endReason, .revoked)
			XCTAssertFalse(s.call.view.linkOpen)
			await clock.advance(60_000)
			XCTAssertEqual(s.links.count, 1)
			XCTAssertTrue(s.requests.isEmpty)
		}
	}

	func testReopensWithANewDeviceJwtWhenOnjossRefusedTheOneItHad() async throws {
		let s = setup()
		try await s.call.openLink()
		s.links[0].error(OnjossError("not_signed_in"))
		await clock.advance(500)
		XCTAssertEqual(s.transport.exchanges, ["session", "device"])
		XCTAssertEqual(s.links.count, 2)
	}

	func testEndsTheCallWhenTheLinkCannotBeReopened() async throws {
		let s = setup(reply(role: .callee))
		try await s.call.openLink()
		try await s.signOut()
		s.links[0].error(Boom("socket closed"))
		await clock.advance(500)
		XCTAssertEqual(s.call.view.endReason, .networkLost)
	}

	func testTakesALinkTheTransportCannotOpenAsALinkError() async throws {
		let s = setup(reply(role: .callee))
		s.transport.openFails = OnjossError("not_found")
		try await s.call.openLink()
		XCTAssertEqual(s.call.view.endReason, .revoked)
		XCTAssertFalse(s.call.view.linkOpen)
		await clock.settle()
		XCTAssertEqual(s.reported("call_link_failed").count, 1)
	}

	func testIgnoresAnErrorOnceMediaFlowsOrTheCallEnded() async throws {
		let s = try await setup().active()
		s.links[0].error(Boom("late"))
		await clock.advance(1_000)
		XCTAssertEqual(s.links.count, 1)
		XCTAssertEqual(s.call.state, .active)
		s.call.dispose()
		s.links[0].error(Boom("later"))
		await clock.advance(1_000)
		XCTAssertEqual(s.links.count, 1)
	}

	func testOpensNoLinkWhenMediaConnectedWhileItWaitedForTheDeviceJwt() async throws {
		let s = try await setup().active()
		let gate = Deferred<Bool>()
		try await s.auth.forget()
		s.transport.sessionGate = gate
		s.peers[0].state(.disconnected)
		await clock.settle()
		s.peers[1].state(.connected)
		await clock.settle()
		gate.complete(true)
		await clock.settle()
		XCTAssertEqual(s.links.count, 1)
		XCTAssertFalse(s.call.view.linkOpen)
		XCTAssertFalse(s.call.view.reconnecting)
		XCTAssertEqual(s.call.view.state, .active)
	}

	// MARK: Commands

	func testSendsOneRequestForACommandTappedTwice() async throws {
		let s = setup(reply(role: .callee))
		let accepted = Deferred<JSON>()
		s.on(.accept) { _ in try await accepted.value() }
		s.on(.end) { _ in reply(role: .callee, state: .ended).json }
		let first = Task { try await s.call.accept() }
		let second = Task { try await s.call.accept() }
		await clock.settle()
		accepted.complete(reply(role: .callee, state: .connecting).json)
		try await first.value
		try await second.value
		XCTAssertEqual(s.sent(.accept).count, 1)
		let a = Task { try await s.call.hangup() }
		let b = Task { try await s.call.hangup() }
		try await a.value
		try await b.value
		XCTAssertEqual(s.sent(.end).count, 1)
		XCTAssertEqual(s.call.state, .ended)
		try await s.call.hangup()
	}

	func testPassesAFailedCommandOnAndTheNextTapSendsItAgain() async throws {
		let s = setup(reply(role: .callee))
		s.on(.decline) { _ in throw Boom("offline") }
		let failed = await codeOf { try await s.call.decline() }
		XCTAssertEqual(failed, "Error: offline")
		s.on(.decline) { _ in reply(role: .callee, state: .ended, endReason: .declined).json }
		try await s.call.hangup()
		XCTAssertEqual(s.sent(.decline).count, 2)
		XCTAssertEqual(s.call.endReason, .declined)
	}

	func testStartsNoPeerConnectionThePlatformRefuses() async throws {
		let s = setup()
		s.platformFails = Boom("no WebRTC")
		try await s.negotiating()
		XCTAssertEqual(s.reported("signal_failed"), ["offer 1: Error: no WebRTC"])
	}
}
