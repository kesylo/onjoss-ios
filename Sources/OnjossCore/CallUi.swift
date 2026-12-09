import Foundation

/** CallKit's `CXCallEndedReason` for a Call that ended without this phone hanging up. */
public enum CallKitEnd: Sendable {
	case failed, remoteEnded, unanswered, answeredElsewhere, declinedElsewhere
}

/** What CallKit and the audio session tell the SDK. Called on the main actor. */
@MainActor
public protocol CallKitEvents: AnyObject {
	/** CallKit answered (the lock screen, a headset's button, CarPlay). */
	func onAnswer(_ uuid: String)

	/** CallKit ended it (the lock screen's button, Siri). */
	func onEnd(_ uuid: String)

	func onMuted(_ uuid: String, _ muted: Bool)

	/** A phone call (GSM) took the audio, or gave it back. */
	func onHold(_ uuid: String, _ held: Bool)

	/** CallKit activated the audio session: WebRTC may play from now on. */
	func onAudioSession(_ active: Bool)

	func onRouteChanged()
}

/**
 * iOS's CallKit (ADR 0019): a `CXProvider` and a `CXCallController`, plus the audio session's routes. The Simulator
 * has no CallKit service: there the SDK runs Calls without it (`NoCallKit`).
 */
@MainActor
public protocol CallKit: AnyObject {
	/** Creates the provider; `events` hears CallKit from then on. */
	func setup(_ events: CallKitEvents) async throws

	/**
	 * Reports an incoming Call. Synchronous, so a VoIP push reports in the same run loop (iOS ends an app that does
	 * not); `completion` hears CallKit's answer.
	 */
	func reportIncoming(_ uuid: String, handle: String, name: String, completion: @escaping @MainActor (Error?) -> Void)

	/** An outgoing Call: `CXStartCallAction`. */
	func startOutgoing(_ uuid: String, handle: String, name: String)

	func reportConnected(_ uuid: String)

	/** The Call was answered in the app: `CXAnswerCallAction`. */
	func answer(_ uuid: String)

	func setMuted(_ uuid: String, _ muted: Bool)

	func setHeld(_ uuid: String, _ held: Bool)

	/** This phone hung up: `CXEndCallAction`. */
	func end(_ uuid: String)

	/** The Call ended elsewhere: `reportCall(with:endedAt:reason:)`. */
	func reportEnded(_ uuid: String, _ reason: CallKitEnd)

	func routes() async throws -> [AudioRouteOption]

	func setRoute(_ option: AudioRouteOption) async throws
}

/** What the native call UI asks of the SDK. */
@MainActor
public protocol CallUiCommands: AnyObject {
	func accept() async throws

	func end() async throws

	func setMuted(_ muted: Bool) throws

	func setHeld(_ held: Bool) throws
}

/** The Call CallKit shows right now. */
private final class ShownCall {
	let callId: String
	let uuid: String
	var answered = false
	/** An answer from CallKit is being taken. */
	var accepting = false
	var connected = false
	var muted = false
	var held = false

	init(callId: String, uuid: String) {
		self.callId = callId
		self.uuid = uuid
	}
}

/**
 * Who is ending the shown Call, so CallKit hears it right: `app` (a hang-up from the app), `native` (CallKit already
 * knows), `failed` (answered in CallKit but the SDK could not take it).
 */
private enum By { case app, native, failed }

private struct Ending: Equatable {
	let callId: String
	let by: By
}

func callKitEnd(_ view: CallView) -> CallKitEnd {
	switch view.endReason {
	case .unanswered: return .unanswered
	case .answeredElsewhere: return .answeredElsewhere
	// The callee declined on another of its Devices; a caller hears a decline as the other side ending.
	case .declined where view.role == .callee: return .declinedElsewhere
	case .connectionFailed, .networkLost: return .failed
	default: return .remoteEnded
	}
}

/** A VoIP push as PushKit hands it to the SDK: already reported to CallKit under `uuid`. */
public struct ReportedPush: Sendable {
	public let uuid: String
	/** The Onjoss ring it carried; nil when it was reported only to be ended (late, repeated, unreadable). */
	public let payload: PushPayload?
}

/**
 * The native call UI (ADR 0019): CallKit. It shows the SDK's Call as the Call changes, and turns what the person does
 * there (answer, hang up, mute) into SDK commands. Every Call has the UUID `callUuid(callId)`, which the VoIP push
 * handler also uses. On the main actor.
 */
@MainActor
public final class CallUi: CallKitEvents {
	private let callKit: CallKit
	private let copy: SdkCopy
	private let clock: Clock
	private weak var commands: CallUiCommands?
	private let onRoute: (AudioRoute?) -> Void
	private let audioSession: (Bool) -> Void
	private let onError: (_ kind: String, _ error: Error, _ callId: String?) -> Void
	private let registering = Shared<Bool, Bool>()
	private var ready = false
	/** CallKit calls waiting for the provider; their order across snapshots is kept. */
	private var waiting: [() -> Void] = []
	private var view: CallView?
	private var shown: ShownCall?
	private var ending: Ending?
	private var route: AudioRoute?
	/** Calls PushKit already reported to CallKit: shown, not reported again. */
	private var reported = Set<String>()
	/** VoIP pushes already reported, by Call: a second push for one is a duplicate. */
	private var pushed = Set<String>()
	/** An answer from CallKit for a Call not shown yet (PushKit started the app). */
	private var pendingAnswer: String?
	/** A hang-up in CallKit of a Call not shown yet. */
	private var pendingEnd: String?

	public init(
		callKit: CallKit, copy: SdkCopy, clock: Clock, commands: CallUiCommands,
		onRoute: @escaping (AudioRoute?) -> Void, onAudioSession: @escaping (Bool) -> Void,
		onError: @escaping (_ kind: String, _ error: Error, _ callId: String?) -> Void
	) {
		self.callKit = callKit
		self.copy = copy
		self.clock = clock
		self.commands = commands
		self.onRoute = onRoute
		self.audioSession = onAudioSession
		self.onError = onError
	}

	/** Creates the provider once per process. */
	public func setup() async throws {
		_ = try await registering.run(true) {
			if !ready {
				try await callKit.setup(self)
				ready = true
			}
			while !waiting.isEmpty { waiting.removeFirst()() }
			return true
		}
	}

	/**
	 * A VoIP push, reported to CallKit before this returns (iOS ends an app that does not): an Onjoss ring under its
	 * Call's UUID, and anything late, repeated or unreadable under a new UUID, ended at once (ADR 0015).
	 */
	public func reportPush(_ data: [String: String], completion: @escaping @MainActor () -> Void) -> ReportedPush {
		let payload = PushPayload.decode(data)
		let ring = payload.flatMap { $0.kind == "ring" ? $0 : nil }
		let expired = ring?.ringsUntil.map { $0 <= clock.now() } ?? false
		let name = payload?.connectionTest == true ? copy.connectionTest : data["callerName"] ?? copy.unknownCaller
		let handle = data["callerEndUserId"] ?? "onjoss"
		guard let ring, !expired, pushed.insert(ring.callId).inserted else {
			let uuid = UUID().uuidString.lowercased()
			callKit.reportIncoming(uuid, handle: handle, name: name) { [callKit] _ in
				callKit.reportEnded(uuid, .remoteEnded)
				completion()
			}
			return ReportedPush(uuid: uuid, payload: nil)
		}
		let uuid = callUuid(ring.callId)
		reported.insert(uuid)
		callKit.reportIncoming(uuid, handle: handle, name: name) { [weak self] error in
			// Refused (Do Not Disturb, a blocked caller): the Call is declined as if the person did.
			if let error, let self {
				self.reported.remove(uuid)
				self.onError("incoming_call_ui_failed", error, ring.callId)
				self.pendingEnd = uuid
			}
			completion()
		}
		return ReportedPush(uuid: uuid, payload: ring)
	}

	/**
	 * A reported push whose Call does not ring here (cancelled, answered elsewhere, unreadable): ends the CallKit call
	 * PushKit reported. A Call already shown is not touched: it ends with the Call.
	 */
	public func dropReported(_ callId: String) {
		let uuid = callUuid(callId)
		if reported.remove(uuid) != nil { callKit.reportEnded(uuid, .remoteEnded) }
	}

	/** The shown Call, if it is `uuid`'s. A shown Call always has a view, and is hidden once it ends. */
	private func shownAs(_ uuid: String) -> ShownCall? { shown?.uuid == uuid ? shown : nil }

	public func onAnswer(_ uuid: String) {
		// Answered in CallKit before the SDK shows the Call: taken once it does.
		guard let shown = shownAs(uuid) else {
			pendingAnswer = uuid
			return
		}
		// Only an incoming Call can be answered, once: past ringing, `sync` marks it answered.
		guard !shown.answered, !shown.accepting, view!.role == .callee else { return }
		shown.answered = true
		shown.accepting = true
		Task {
			do {
				try await commands?.accept()
			} catch {
				// Answered in CallKit but the SDK cannot take the Call (a refused microphone): end it everywhere.
				onError("native_answer_failed", error, shown.callId)
				ending = Ending(callId: shown.callId, by: .failed)
				end(shown.callId)
			}
		}
	}

	public func onEnd(_ uuid: String) {
		// A shown Call is hidden once it ends, so a shown one still runs.
		guard let shown = shownAs(uuid) else {
			pendingEnd = uuid
			return
		}
		ending = Ending(callId: shown.callId, by: .native)
		end(shown.callId)
	}

	private func end(_ callId: String) {
		Task {
			do {
				try await commands?.end()
			} catch {
				// The Call goes on: a later end from the other side is not this app's hang-up.
				if ending == Ending(callId: callId, by: .app) { ending = nil }
				onError("native_end_failed", error, callId)
			}
		}
	}

	public func onMuted(_ uuid: String, _ muted: Bool) {
		guard let shown = shownAs(uuid), view!.muted != muted else { return }
		shown.muted = muted
		try? commands?.setMuted(muted)
	}

	public func onHold(_ uuid: String, _ held: Bool) {
		guard let shown = shownAs(uuid), shown.held != held else { return }
		shown.held = held
		try? commands?.setHeld(held)
	}

	public func onAudioSession(_ active: Bool) { audioSession(active) }

	public func onRouteChanged() { Task { await refreshRoute() } }

	/** The app is about to end this Call itself; nil once that failed and the Call goes on. */
	public func endingInApp(_ callId: String?) {
		ending = callId.map { Ending(callId: $0, by: .app) }
	}

	private func hide() {
		shown = nil
		route = nil
		onRoute(nil)
	}

	/** Shows the SDK's Call in CallKit: call it with every snapshot, with the name to show. */
	public func sync(_ next: CallView?, name: String?) {
		view = next
		guard let next else {
			// The SDK dropped the Call without ending it (sign-out): hang it up in CallKit too.
			guard let shown else { return }
			hide()
			return perform(shown.callId, [{ [callKit] in callKit.end(shown.uuid) }])
		}
		var actions: [() -> Void] = []
		let shown: ShownCall
		if let current = self.shown, current.callId == next.callId {
			shown = current
		} else {
			if next.state == .ended { return dropReported(next.callId) }
			shown = show(next, name: name ?? next.peerEndUserId, &actions)
		}
		let uuid = shown.uuid
		if pendingEnd == uuid {
			// A Call first seen ended is never shown, so this one still runs.
			pendingEnd = nil
			pendingAnswer = nil
			ending = Ending(callId: shown.callId, by: .native)
			end(shown.callId)
		}
		if pendingAnswer == uuid {
			pendingAnswer = nil
			if next.state == .ringing { onAnswer(uuid) }
		}
		if next.state == .ended { return ended(shown, next, actions) }
		// Accepted in the app: CallKit hears it, and activates the audio session.
		if next.role == .callee, next.state != .ringing, !shown.answered {
			shown.answered = true
			actions.append { [callKit] in callKit.answer(uuid) }
		}
		if next.state == .active, !shown.connected {
			shown.connected = true
			if next.role == .caller { actions.append { [callKit] in callKit.reportConnected(uuid) } }
			actions.append { [weak self] in Task { await self?.refreshRoute() } }
		}
		if next.muted != shown.muted {
			shown.muted = next.muted
			actions.append { [callKit] in callKit.setMuted(uuid, next.muted) }
		}
		// Resumed (or held) from the app: CallKit hears it.
		if next.held != shown.held {
			shown.held = next.held
			actions.append { [callKit] in callKit.setHeld(uuid, next.held) }
		}
		perform(shown.callId, actions)
	}

	private func show(_ view: CallView, name: String, _ actions: inout [() -> Void]) -> ShownCall {
		let shown = ShownCall(callId: view.callId, uuid: callUuid(view.callId))
		self.shown = shown
		// CallKit needs a handle: a Connection test has no peer.
		let handle = view.peerEndUserId.isEmpty ? "onjoss" : view.peerEndUserId
		let uuid = shown.uuid
		if view.role == .callee, reported.remove(uuid) != nil {
			// PushKit reported it to CallKit already.
		} else if view.role == .callee {
			actions.append { [callKit] in callKit.reportIncoming(uuid, handle: handle, name: name) { _ in } }
		} else {
			actions.append { [callKit] in callKit.startOutgoing(uuid, handle: handle, name: name) }
		}
		return shown
	}

	private func ended(_ shown: ShownCall, _ view: CallView, _ actions: [() -> Void]) {
		hide()
		let by = ending?.callId == view.callId ? ending?.by : nil
		ending = nil
		var actions = actions
		let uuid = shown.uuid
		switch by {
		case .app: actions.append { [callKit] in callKit.end(uuid) }
		case .failed: actions.append { [callKit] in callKit.reportEnded(uuid, .failed) }
		// CallKit already knows of an end it asked for.
		case .native: break
		case nil: actions.append { [callKit] in callKit.reportEnded(uuid, callKitEnd(view)) }
		}
		perform(shown.callId, actions)
	}

	private func perform(_ callId: String, _ actions: [() -> Void]) {
		if actions.isEmpty { return }
		if ready { return actions.forEach { $0() } }
		waiting.append(contentsOf: actions)
		Task {
			do {
				try await setup()
			} catch {
				waiting.removeAll()
				onError("call_ui_failed", error, callId)
			}
		}
	}

	public func routes() async throws -> [AudioRouteOption] { try await callKit.routes() }

	private func refreshRoute() async {
		guard let shown else { return }
		do {
			let options = try await routes()
			// The Call ended while the routes were read.
			guard self.shown === shown else { return }
			route = options.first { $0.selected }?.route
			onRoute(route)
		} catch {
			onError("audio_route_failed", error, shown.callId)
		}
	}

	public func setRoute(_ next: AudioRoute) async throws {
		guard shown != nil else { throw OnjossError("not_found") }
		guard let option = try await routes().first(where: { $0.route == next }) else {
			throw OnjossError("invalid_argument")
		}
		try await callKit.setRoute(option)
		await refreshRoute()
	}
}
