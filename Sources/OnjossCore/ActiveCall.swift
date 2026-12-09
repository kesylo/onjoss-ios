import Foundation

/** A Call rung from its push ends this long after its ring deadline if the Call link never answered. */
public let ringGraceMs: Int64 = 5_000
/** Each bound Device heartbeats every 120 s while connected (ADR 0008, 0034). */
public let heartbeatIntervalMs: Int64 = 120_000
/** Each beat is up to this fraction early or late: two phones beating in step would conflict on the same Call. */
public let heartbeatJitter = 0.1

/** Refusals that can never succeed for this Call on this Device: gone, not a party, or revoked. */
private let goneCodes: Set<String> = ["not_found", "forbidden", "device_revoked"]
private func gone(_ error: Error) -> Bool { error.onjossCode.map(goneCodes.contains) ?? false }

/** What the app sees of the Call: `Onjoss.state` and the prebuilt UI read it. */
public struct CallView: Equatable, Sendable {
	public let callId: String
	public let role: Role
	public let state: CallState
	public let endReason: EndReason?
	public let peerEndUserId: String
	public var muted = false
	public var peerMuted = false
	/** A phone call (GSM) holds this Call: the microphone is off until it resumes. */
	public var held = false
	public var peerHeld = false
	/** The selected media path once connected. */
	public var path: MediaPath?
	/** Whether this Device's Call link is open right now (ADR 0008). */
	public var linkOpen = false
	/** Media dropped and the SDK is restarting ICE; ends `connection_failed` if not back in 15 s. */
	public var reconnecting = false
	/** A Connection test (C10) rings like a Call but carries no audio. */
	public var isConnectionTest = false

	public init(callId: String, role: Role, state: CallState, endReason: EndReason?, peerEndUserId: String) {
		self.callId = callId
		self.role = role
		self.state = state
		self.endReason = endReason
		self.peerEndUserId = peerEndUserId
	}
}

/** How often things happen during a Call; protocol suites shorten them. */
public struct CallTimings: Sendable {
	public var heartbeatMs = heartbeatIntervalMs
	public var sampleMs = sampleIntervalMs
	/** A dropped connection may restart for this long before the Call ends `connection_failed`. */
	public var restartGraceMs: Int64 = 15_000
	/** Candidates gathered within this window travel in one signal (ADR 0017). */
	public var candidateBatchMs: Int64 = 200
	/** A Call link that errors is reopened once, after half to one and a half times this. */
	public var linkRetryMs: Int64 = 500

	public init(heartbeatMs: Int64 = heartbeatIntervalMs) { self.heartbeatMs = heartbeatMs }
}

/** What a Call needs from its client. Everything runs on the main actor. */
@MainActor
struct CallDeps {
	let timings: CallTimings
	let transport: Transport
	let auth: Auth
	let platform: Platform
	let reporter: Reporter
	let request: (SdkFunction, [String: JSON]) async throws -> JSON
	let onChange: () -> Void
	let random: () -> Double
	let clock: Clock

	func report(_ kind: String, _ message: String, callId: String) {
		reporter.report(kind, message, callId: callId)
	}
}

/** A Call or a Connection test on this Device: what the client holds while one runs. */
@MainActor
protocol Running: AnyObject {
	var callId: String { get }
	var state: CallState { get }
	var view: CallView { get }

	func accept() async throws
	func decline() async throws
	func hangup() async throws
	func setMuted(_ muted: Bool)
	func setHeld(_ held: Bool)
	func dispose()
}

/** Jobs run one at a time, in order (signals out, signals in). Closed, it takes no more. */
@MainActor
final class SerialQueue {
	private var jobs: [() async -> Void] = []
	private var running = false
	private var closed = false

	func enqueue(_ job: @escaping () async -> Void) {
		guard !closed else { return }
		jobs.append(job)
		guard !running else { return }
		running = true
		Task {
			while !jobs.isEmpty { await jobs.removeFirst()() }
			running = false
		}
	}

	func close() { closed = true }
}

/** Timers of one Call, cancelled together when it ends. */
@MainActor
final class Timers {
	private let clock: Clock
	private var next = 0
	private var tasks: [Int: Task<Void, Never>] = [:]

	init(clock: Clock) { self.clock = clock }

	/** Runs `body` after `ms`, unless cancelled first; its ID. */
	@discardableResult
	func after(_ ms: Int64, _ body: @escaping @MainActor () async -> Void) -> Int {
		next += 1
		let id = next
		tasks[id] = Task { [clock, weak self] in
			do { try await clock.sleep(ms: ms) } catch { return }
			// Cancelled with the others after waking: nothing runs.
			guard let self, self.tasks.removeValue(forKey: id) != nil else { return }
			await body()
		}
		return id
	}

	func cancel(_ id: Int?) {
		guard let id else { return }
		tasks.removeValue(forKey: id)?.cancel()
	}

	func cancelAll() {
		for task in tasks.values { task.cancel() }
		tasks.removeAll()
	}
}

/**
 * One Call on this Device (ADR 0008): the Call link while setting up or restarting, the peer connection and its
 * negotiation, the data channel for hang-up and mute, and the 120 s heartbeat with metrics. An ICE restart is a
 * fresh peer connection and the next negotiation: the caller offers, the callee asks for it (ADR 0017).
 */
@MainActor
final class ActiveCall: Running {
	let callId: String
	let role: Role
	private(set) var state = CallState.ringing
	private(set) var endReason: EndReason?
	private(set) var peerEndUserId = ""
	private var muted = false
	private var peerMuted = false
	private var held = false
	private var peerHeld = false
	private var ice: IceConfiguration?
	private var link: CallLink?
	private var linkAnswered = false
	private var pc: PeerConnection?
	private var negotiation = 0
	/** The negotiation the current peer connection gathers candidates for. */
	private var gathering = 0
	private var seen = Set<String>()
	private var remoteReady = false
	private var queued: [String] = []
	private var batch: [String] = []
	private var batchTimer: Int?
	private var linkRetried = false
	private let inFlight = Shared<String, Bool>()
	private let outbound = SerialQueue()
	private let inbound = SerialQueue()
	private var recorder = MetricsRecorder()
	private let timers: Timers
	private var grace: Int?
	private var lastSampleAt: Int64 = 0
	private var media = false
	private var askedRestart = false
	private var endReported = false
	private let deps: CallDeps

	init(_ reply: CallReply, deps: CallDeps) {
		callId = reply.callId
		role = reply.role
		self.deps = deps
		timers = Timers(clock: deps.clock)
		apply(reply)
	}

	var view: CallView {
		var view = CallView(callId: callId, role: role, state: state, endReason: endReason, peerEndUserId: peerEndUserId)
		view.muted = muted
		view.peerMuted = peerMuted
		view.held = held
		view.peerHeld = peerHeld
		view.path = recorder.path
		view.linkOpen = link != nil
		view.reconnecting = grace != nil
		return view
	}

	/** Takes a reply from Onjoss (a command's, or the Call link's); one that lands after the end changes nothing. */
	func apply(_ reply: CallReply) {
		if ended { return }
		state = reply.state
		endReason = reply.endReason
		peerEndUserId = reply.peerEndUserId
		if let ice = reply.ice { self.ice = ice }
		if reply.state == .ended { return finish() }
		deps.onChange()
	}

	/** `force`: with a new Device JWT, when Onjoss refused the one the link was opened with. */
	func openLink(force: Bool = false) async throws {
		if link != nil || state == .ended { return }
		let token = try await deps.auth.token(force: force)
		// Media connected meanwhile: the link is no longer needed.
		if link != nil || ended || mediaUp { return }
		do {
			link = try deps.transport.openCallLink(
				callId: callId, token: token,
				onUpdate: { [weak self] reply in Task { self?.onLink(reply) } },
				onError: { [weak self] error in Task { await self?.onLinkError(error) } })
		} catch {
			// A link that cannot open at all is a link that errored.
			return await onLinkError(error)
		}
		deps.onChange()
	}

	/** Media flows and no restart runs: the Call needs no link (ADR 0008). */
	private var mediaUp: Bool { media && grace == nil }

	/**
	 * A Call link that errored delivers nothing more, so it closes at once. While the Call still needs one it is
	 * reopened once, a little later; a second error, or a refusal that can never succeed, ends the Call here.
	 */
	private func onLinkError(_ error: Error) async {
		deps.report("call_link_failed", "\(error)", callId: callId)
		closeLink()
		if ended { return }
		if mediaUp { return deps.onChange() }
		if gone(error) { return endLocally(.revoked, report: false) }
		if linkRetried { return abandon() }
		linkRetried = true
		deps.onChange()
		let force = error.onjossCode == "not_signed_in"
		timers.after(jittered(deps.timings.linkRetryMs, spread: 0.5)) { [weak self] in
			guard let self else { return }
			do {
				try await self.openLink(force: force)
			} catch {
				self.deps.report("call_link_failed", "\(error)", callId: self.callId)
				self.abandon()
			}
		}
	}

	/**
	 * This phone cannot follow the Call any more: it ends here as `network_lost`, and Onjoss hears what a hang-up
	 * would tell it, best effort. A ringing callee says nothing: its other Devices may still answer.
	 */
	private func abandon() {
		let ringing = state == .ringing
		// Once media has flowed, the end report of `finish` is that `end`.
		if ringing ? role == .caller : !media {
			let fn: SdkFunction = ringing ? .cancel : .end
			let request = deps.request
			let callId = callId
			Task { _ = try? await request(fn, ["callId": .string(callId)]) }
		}
		endLocally(.networkLost)
	}

	private func jittered(_ ms: Int64, spread: Double) -> Int64 {
		Int64(Double(ms) * (1 - spread + 2 * spread * deps.random()))
	}

	private func closeLink() {
		link?.close()
		link = nil
	}

	/** For a Call rung from its push alone: ends it if the Call link said nothing by the end of the ring. */
	func ringUntil(_ at: Int64) {
		timers.after(max(0, at - deps.clock.now()) + ringGraceMs) { [weak self] in
			guard let self, self.state == .ringing, !self.linkAnswered else { return }
			self.endLocally(.unanswered)
		}
	}

	private func onLink(_ reply: WatchReply) {
		if state == .ended { return }
		linkAnswered = true
		negotiation = max(negotiation, reply.negotiation)
		apply(reply.call)
		if ended { return }
		// Accepted with no media yet (first setup, or a cold start resuming): the caller offers; a resuming callee asks
		// for a new offer.
		if state != .ringing, pc == nil {
			if role == .caller {
				offer()
			} else if state == .active, !askedRestart {
				askedRestart = true
				// What this negotiation carried was for the peer connection the app lost.
				for signal in reply.signals { seen.insert(signal.id) }
				send(.restartRequest, generation: negotiation)
			}
		}
		for signal in reply.signals where seen.insert(signal.id).inserted {
			inbound.enqueue { [weak self] in
				guard let self else { return }
				do {
					try await self.receive(signal)
				} catch {
					self.deps.report(
						"signal_failed", "received \(signal.kind.rawValue) \(signal.generation): \(error)", callId: self.callId)
				}
			}
		}
	}

	private func receive(_ signal: Signal) async throws {
		if signal.generation < negotiation || ended { return }
		switch signal.kind {
		case .offer:
			negotiation = signal.generation
			let pc = try replacePeer(generation: signal.generation)
			let answer = Deferred<String>()
			send(.answer, generation: signal.generation) { ["sdp": .string(try await answer.value())] }
			do {
				answer.complete(try await pc.acceptOffer(signal.sdp ?? ""))
			} catch {
				answer.fail(error)
				throw error
			}
			try await remoteSet(pc)
		case .answer:
			// Only the caller receives answers, and it created its peer connection with the offer.
			let pc = pc!
			try await pc.acceptAnswer(signal.sdp ?? "")
			try await remoteSet(pc)
		case .candidates:
			for candidate in signal.candidates ?? [] {
				// Ready only while the peer connection that took the remote description is current.
				if remoteReady { try await pc!.addCandidate(candidate) } else { queued.append(candidate) }
			}
		case .restartRequest:
			if signal.generation == negotiation { offer() }
		case .endOfCandidates:
			break
		}
	}

	private func remoteSet(_ pc: PeerConnection) async throws {
		guard pc === self.pc else { return }
		remoteReady = true
		let pending = queued
		queued = []
		for candidate in pending { try await pc.addCandidate(candidate) }
	}

	/** A new peer connection for negotiation `generation`; the previous one is closed. */
	private func replacePeer(generation: Int) throws -> PeerConnection {
		pc?.close()
		gathering = generation
		remoteReady = false
		queued = []
		batch = []
		// Accepted, so Onjoss gave this Device the Call's ICE servers.
		let pc = try deps.platform.createPeerConnection(ice!, audio: true)
		self.pc = pc
		pc.onCandidate { [weak self, weak pc] candidate in
			Task { if let self, pc != nil, pc === self.pc { self.gathered(candidate) } }
		}
		pc.onStateChange { [weak self, weak pc] state in
			Task { if let self, pc != nil, pc === self.pc { await self.onState(state) } }
		}
		pc.onControl { [weak self, weak pc] message in
			Task { if let self, pc != nil, pc === self.pc { self.onControl(message) } }
		}
		pc.setMuted(muted || held)
		return pc
	}

	/** Caller: the next negotiation with a fresh peer connection. */
	private func offer() {
		do {
			try offerOrThrow()
		} catch {
			deps.report("signal_failed", "offer \(negotiation): \(error)", callId: callId)
		}
	}

	private func offerOrThrow() throws {
		let generation = negotiation + 1
		negotiation = generation
		let pc = try replacePeer(generation: generation)
		let offer = Deferred<String>()
		Task {
			do {
				offer.complete(try await pc.createOffer())
			} catch {
				offer.fail(error)
			}
		}
		send(.offer, generation: generation) { ["sdp": .string(try await offer.value())] }
	}

	private func gathered(_ candidate: String?) {
		// Gathering is over: what is left leaves now. No `endOfCandidates` follows: no SDK reads it.
		guard let candidate else { return flush() }
		batch.append(candidate)
		if batch.count >= OnjossProtocol.candidatesPerSignal { return flush() }
		if batchTimer == nil {
			batchTimer = timers.after(deps.timings.candidateBatchMs) { [weak self] in self?.flush() }
		}
	}

	/**
	 * One `candidates` signal at a time: a batch takes its candidates when its request leaves, so those gathered while
	 * an earlier signal is on its way travel together in the next one.
	 */
	private func flush() {
		timers.cancel(batchTimer)
		batchTimer = nil
		if batch.isEmpty { return }
		// The peer connection's own negotiation, not the newest one heard of.
		let generation = gathering
		send(.candidates, generation: generation) { [weak self] in
			// A newer peer connection took over, or an earlier batch took these.
			guard let self, generation == self.gathering, !self.batch.isEmpty else { return nil }
			let taken = Array(self.batch.prefix(OnjossProtocol.candidatesPerSignal))
			self.batch.removeFirst(taken.count)
			return ["candidates": .array(taken.map(JSON.string))]
		}
	}

	/** Signals leave in order; a stale one is dropped silently. A `payload` of nil sends nothing. */
	private func send(
		_ kind: SignalKind, generation: Int, payload: @escaping @MainActor () async throws -> [String: JSON]? = { [:] }
	) {
		outbound.enqueue { [weak self] in
			guard let self else { return }
			do {
				guard let body = try await payload() else { return }
				// Ended while the description was being made: nothing leaves.
				if self.ended { return }
				var fields: [String: JSON] = [
					"callId": .string(self.callId), "kind": .string(kind.rawValue), "generation": .number(Double(generation)),
				]
				for (key, value) in body { fields[key] = value }
				_ = try await self.deps.request(.signal, fields)
			} catch {
				if error.onjossCode == "stale_negotiation" { return }
				self.deps.report("signal_failed", "sent \(kind.rawValue) \(generation): \(error)", callId: self.callId)
			}
		}
	}

	private func onState(_ state: ConnectionState) async {
		if state == .connected { return await connected() }
		guard state == .disconnected || state == .failed else { return }
		if self.state != .active {
			if state == .failed { await reportConnection(false) }
			return
		}
		if grace != nil { return }
		// Both phones see the drop: each reopens its link, the caller offers again, the callee asks for it.
		grace = timers.after(deps.timings.restartGraceMs) { [weak self] in await self?.reportConnection(false) }
		deps.onChange()
		Task {
			do {
				try await openLink()
			} catch {
				deps.report("call_link_failed", "\(error)", callId: callId)
			}
		}
		if role == .caller { offer() } else { send(.restartRequest, generation: negotiation) }
	}

	private func connected() async {
		timers.cancel(grace)
		grace = nil
		// The link closes before `report`, which writes the Call: an end comes back in the reply to `report` or to a
		// heartbeat, and a restart reopens it.
		closeLink()
		linkRetried = false
		if state == .connecting { _ = try? await once("report") { await self.reportConnection(true) } }
		if ended { return }
		if !media {
			media = true
			lastSampleAt = deps.clock.now()
			sampleLoop()
			heartbeatLoop()
		}
		deps.onChange()
	}

	private func reportConnection(_ connected: Bool) async {
		do {
			apply(try await deps.request(.report, ["callId": .string(callId), "connected": .bool(connected)]).read())
		} catch {
			deps.report("report_failed", "\(error)", callId: callId)
		}
	}

	private func sampleLoop() {
		timers.after(deps.timings.sampleMs) { [weak self] in
			guard let self else { return }
			// Media started, so a peer connection exists until the Call ends, which stops this timer.
			let pc = self.pc!
			do {
				let sample = try await pc.sample()
				let now = self.deps.clock.now()
				self.recorder.record(sample, seconds: Double(now - self.lastSampleAt) / 1000)
				self.lastSampleAt = now
				self.deps.onChange()
			} catch {
				self.deps.report("stats_failed", "\(error)", callId: self.callId)
			}
			if !self.ended { self.sampleLoop() }
		}
	}

	private func heartbeatLoop() {
		timers.after(jittered(deps.timings.heartbeatMs, spread: heartbeatJitter)) { [weak self] in
			guard let self else { return }
			do {
				let metrics = try JSON(encoding: self.recorder.metrics())
				let reply: HeartbeatReply = try await self.deps.request(
					.heartbeat, ["callId": .string(self.callId), "metrics": metrics]
				).read()
				if reply.action == "end" { return self.endLocally(reply.reason ?? .remoteEnded) }
			} catch {
				self.deps.report("heartbeat_failed", "\(error)", callId: self.callId)
				// No later beat can succeed: Onjoss took the Call away from this Device, as `endCall` does. No end report
				// follows: it would be refused the same way.
				if gone(error) { return self.endLocally(.revoked, report: false) }
			}
			if !self.ended { self.heartbeatLoop() }
		}
	}

	private func onControl(_ message: ControlMessage) {
		// The end report (finish) also tells Onjoss, in case the peer's own `end` has not landed yet.
		switch message {
		case .hangup: return endLocally(.remoteEnded)
		case .hold, .unhold: peerHeld = message == .hold
		case .mute, .unmute: peerMuted = message == .mute
		}
		deps.onChange()
	}

	/** One request per command at a time: a second tap, or the native UI and the app together, shares the first. */
	private func once(_ key: String, _ run: () async throws -> Void) async throws {
		_ = try await inFlight.run(key) {
			try await run()
			return true
		}
	}

	private func command(_ fn: SdkFunction) async throws {
		try await once(fn.key) {
			self.apply(try await self.deps.request(fn, ["callId": .string(self.callId)]).read())
		}
	}

	func accept() async throws { try await command(.accept) }

	func decline() async throws { try await command(.decline) }

	/** Hang up: cancel or decline while ringing; otherwise tell the peer over the data channel, then Onjoss. */
	func hangup() async throws {
		if ended { return }
		if state == .ringing { return try await command(role == .caller ? .cancel : .decline) }
		try await once("end") {
			self.pc?.sendControl(.hangup)
			self.endReported = self.media
			let metrics = try JSON(encoding: self.recorder.metrics())
			self.apply(try await self.deps.request(.end, ["callId": .string(self.callId), "metrics": metrics]).read())
		}
	}

	func setMuted(_ muted: Bool) {
		self.muted = muted
		pc?.setMuted(muted || held)
		pc?.sendControl(muted ? .mute : .unmute)
		deps.onChange()
	}

	/** A phone call took the audio, or gave it back: the microphone stays off while held, whatever mute says. */
	func setHeld(_ held: Bool) {
		if self.held == held { return }
		self.held = held
		pc?.setMuted(muted || held)
		pc?.sendControl(held ? .hold : .unhold)
		deps.onChange()
	}

	/** Ends the Call on this phone, unless it already ended: how it ended first stays. */
	private func endLocally(_ reason: EndReason, report: Bool = true) {
		if ended { return }
		state = .ended
		endReason = reason
		finish(report: report)
	}

	/** Once media has flowed, every way a Call ends sends this Device's end report with its final metrics (C08). */
	private func finish(report: Bool = true) {
		if report, media, !endReported {
			endReported = true
			let metrics = recorder.metrics()
			let deps = deps
			let callId = callId
			Task {
				do {
					_ = try await deps.request(.end, ["callId": .string(callId), "metrics": try JSON(encoding: metrics)])
				} catch {
					deps.report("end_report_failed", "\(error)", callId: callId)
				}
			}
		}
		closeLink()
		pc?.close()
		pc = nil
		grace = nil
		timers.cancelAll()
		outbound.close()
		inbound.close()
		deps.onChange()
	}

	private var ended: Bool { state == .ended }

	/** Releases everything without telling Onjoss (sign-out, dispose). */
	func dispose() {
		if ended { return }
		state = .ended
		endReason = .remoteEnded
		finish(report: false)
	}
}
