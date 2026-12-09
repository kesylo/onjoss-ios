import Foundation

/** How often a ringing test asks Onjoss whether it still rings here. */
public let testStatusIntervalMs: Int64 = 3_000

/**
 * A Connection test on this Device (C10): it rings like a Call so the person sees the real call UI, but it is not a
 * Call. Ringing reports `rang`; answering reports `answered`, then gathers candidates with the Relay check's
 * credentials and reports whether a relay candidate came (`relay`); declining reports `declined`.
 */
@MainActor
final class ConnectionTestRun: Running {
	let callId: String
	private(set) var state = CallState.ringing
	private var endReason: EndReason?
	private let deps: CallDeps
	private let timers: Timers
	/** Settles a running Relay check without reporting it, when the test ends on the phone. */
	private var abortCheck: (() -> Void)?

	init(_ payload: PushPayload, deps: CallDeps) {
		callId = payload.callId
		self.deps = deps
		timers = Timers(clock: deps.clock)
		let ringsFor = (payload.ringsUntil ?? deps.clock.now()) - deps.clock.now()
		timers.after(max(0, ringsFor)) { [weak self] in self?.end(.unanswered) }
		poll()
	}

	/** While ringing, asks Onjoss every few seconds whether it still rings here. */
	private func poll() {
		timers.after(testStatusIntervalMs) { [weak self] in
			guard let self else { return }
			await self.check()
			self.poll()
		}
	}

	var view: CallView {
		var view = CallView(callId: callId, role: .callee, state: state, endReason: endReason, peerEndUserId: "")
		view.isConnectionTest = true
		return view
	}

	/** A step for Onjoss; nil when this Device goes on, else how the test ended for it. */
	private func step(_ step: String, reachable: Bool? = nil) async throws -> EndReason? {
		let reply: TestStepReply = try await deps.request(
			.testStep, args(["testId": .string(callId), "step": .string(step), "reachable": reachable.map(JSON.bool)])
		).read()
		if reply.proceed { return nil }
		return reply.ended == "answered_elsewhere" ? .answeredElsewhere : .unanswered
	}

	private func failed(_ error: Error) {
		deps.reporter.report(
			"connection_test_failed", "\(error)", callId: callId, step: "connection_test",
			stack: String(reflecting: error))
	}

	/** Shown: tells Onjoss this Device rang. */
	func ring() async {
		deps.onChange()
		do {
			_ = try await step("rang")
		} catch {
			failed(error)
		}
	}

	private func check() async {
		do {
			let status: TestStatusReply = try await deps.request(.testStatus, ["testId": .string(callId)]).read()
			if state == .ringing, !status.ringing { end(status.answeredElsewhere ? .answeredElsewhere : .unanswered) }
		} catch {
			// The next check, or the ring deadline, decides.
		}
	}

	/** Answers: the check runs once; any failure ends the test on this phone. */
	func accept() async throws {
		guard state == .ringing else { return }
		state = .connecting
		timers.cancelAll()
		deps.onChange()
		do {
			if let reason = try await step("answered") { return end(reason) }
			let ice: IceConfiguration = try await deps.request(.relayCheck, ["testId": .string(callId)]).read()
			let reachable = try await gatherRelay(ice)
			// Released while gathering (sign-out): nothing more to report.
			if ended { return }
			_ = try await step("relay", reachable: reachable)
			end(.remoteEnded)
		} catch {
			failed(error)
			end(.connectionFailed)
		}
	}

	private var ended: Bool { state == .ended }

	/** Gathers candidates with the Relay check's credentials until a relay one comes or it times out. */
	private func gatherRelay(_ ice: IceConfiguration) async throws -> Bool {
		let relay = Deferred<Bool>()
		let pc = try deps.platform.createPeerConnection(ice, audio: false)
		var seen: [String] = []
		var gatheringEnded = false
		var failure: String?
		var aborted = false
		abortCheck = {
			aborted = true
			relay.complete(false)
		}
		pc.onCandidate { candidate in
			Task { @MainActor in
				// Not final: a platform can report gathering complete before a TURN server answers (C10).
				guard let candidate else {
					gatheringEnded = true
					return
				}
				let type = candidate.range(of: "\\styp (\\w+)", options: .regularExpression)
					.map { String(candidate[$0].dropFirst(5)) }
				seen.append(type ?? "unknown")
				if candidate.range(of: "\\styp relay\\b", options: .regularExpression) != nil { relay.complete(true) }
			}
		}
		Task {
			do {
				_ = try await pc.createOffer()
			} catch {
				failure = "offer failed: \(error)"
				relay.complete(false)
			}
		}
		let timeout = timers.after(OnjossProtocol.relayCheckTimeoutMs) { relay.complete(false) }
		let reachable = try await relay.value()
		timers.cancel(timeout)
		abortCheck = nil
		pc.close()
		// Released by the phone: no false Relay report.
		if !reachable, !aborted {
			let ending = failure ?? (gatheringEnded ? "gathering ended" : "timeout")
			let candidates = seen.isEmpty ? "none" : seen.joined(separator: ",")
			deps.report(
				"relay_unreachable", "\(ending); servers \(ice.iceServers.count); candidates \(candidates)", callId: callId)
		}
		return reachable
	}

	func decline() async throws {
		guard state == .ringing else { return }
		end(.declined)
		_ = try await step("declined")
	}

	/** Hanging up the ringing test declines it; once answered, the check finishes by itself. */
	func hangup() async throws { try await decline() }

	func setMuted(_ muted: Bool) {}

	func setHeld(_ held: Bool) {}

	/** A `stop` push: another Device answered, or the test finished. */
	func stop() {
		if state == .ringing { end(.answeredElsewhere) }
	}

	private func end(_ reason: EndReason) {
		if ended { return }
		state = .ended
		endReason = reason
		timers.cancelAll()
		abortCheck?()
		deps.onChange()
	}

	func dispose() { end(endReason ?? .remoteEnded) }
}
