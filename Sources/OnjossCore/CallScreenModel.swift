import Foundation

/** The audio outputs a Call can use (`setAudioRoute`). */
public enum AudioRoute: String, CaseIterable, Sendable {
	case earpiece, speaker, bluetooth, headset

	/** A headset or Bluetooth device takes the sound. */
	var elsewhere: Bool { self == .bluetooth || self == .headset }
}

public struct AudioRouteOption: Equatable, Sendable {
	public let route: AudioRoute
	/** The device's own name for it, e.g. the Bluetooth headset's. */
	public let name: String
	public let selected: Bool
	/** The port to select (an `AVAudioSessionPortDescription`'s UID); empty for the speaker. */
	public let portId: String

	public init(route: AudioRoute, name: String, selected: Bool, portId: String = "") {
		self.route = route
		self.name = name
		self.selected = selected
		self.portId = portId
	}
}

/** The SDK's Call with what the app adds: the other person's name and photo, the audio route, the duration's start. */
public struct OnjossCall: Equatable, Sendable {
	public let view: CallView
	/** From the push that rang this phone, or the `displayName` given to `call`. */
	public let peerName: String?
	public let peerAvatar: String?
	public let audioRoute: AudioRoute?
	/** When the Call became active on this phone (ms since the epoch); kept once it ends. */
	public let connectedAt: Int64?

	public init(
		view: CallView, peerName: String? = nil, peerAvatar: String? = nil, audioRoute: AudioRoute? = nil,
		connectedAt: Int64? = nil
	) {
		self.view = view
		self.peerName = peerName
		self.peerAvatar = peerAvatar
		self.audioRoute = audioRoute
		self.connectedAt = connectedAt
	}

	public var callId: String { view.callId }
	public var role: Role { view.role }
	public var state: CallState { view.state }
	public var endReason: EndReason? { view.endReason }
	public var peerEndUserId: String { view.peerEndUserId }
	public var muted: Bool { view.muted }
	public var peerMuted: Bool { view.peerMuted }
	public var held: Bool { view.held }
	public var peerHeld: Bool { view.peerHeld }
	public var path: MediaPath? { view.path }
	public var linkOpen: Bool { view.linkOpen }
	public var reconnecting: Bool { view.reconnecting }
	public var isConnectionTest: Bool { view.isConnectionTest }
}

/** What the prebuilt call screen and bar show, as pure functions of the Call (D06): the screens only lay these out. */
public enum CallPhase: Sendable {
	case incoming, outgoing, connecting, active, reconnecting, held, ended
}

public func callPhase(_ call: CallView) -> CallPhase {
	switch call.state {
	case .ended: return .ended
	case .ringing: return call.role == .callee ? .incoming : .outgoing
	case .connecting: return .connecting
	case .active:
		if call.reconnecting { return .reconnecting }
		// Either side's phone call (GSM) holds it.
		return call.held || call.peerHeld ? .held : .active
	}
}

public func callPhase(_ call: OnjossCall) -> CallPhase { callPhase(call.view) }

/** `0:07`, `12:34`, `1:02:03`. */
public func formatDuration(_ ms: Int64) -> String {
	let total = max(0, ms / 1000)
	let hours = total / 3600
	let minutes = (total % 3600) / 60
	let seconds = total % 60
	func two(_ value: Int64) -> String { value < 10 ? "0\(value)" : "\(value)" }
	return hours > 0 ? "\(hours):\(two(minutes)):\(two(seconds))" : "\(minutes):\(two(seconds))"
}

public func endedText(_ call: OnjossCall, _ strings: CallStrings) -> String {
	let reason = call.endReason
	// A Call this phone rang but never answered, whether the caller gave up or nobody picked up.
	if call.role == .callee, reason == .unanswered || reason == .cancelled { return strings.missed }
	return strings.ended[reason ?? .remoteEnded]!
}

/** The line under the name: the duration while active, else what is happening. */
public func statusLine(_ call: OnjossCall, _ strings: CallStrings, now: Int64) -> String {
	let status = strings.status
	switch callPhase(call) {
	case .active: return formatDuration(now - (call.connectedAt ?? now))
	case .ended: return endedText(call, strings)
	case .incoming: return status.incoming
	case .outgoing: return status.outgoing
	case .connecting: return status.connecting
	case .reconnecting: return status.reconnecting
	case .held: return status.held
	}
}

public func peerLabel(_ call: OnjossCall) -> String { call.peerName ?? call.peerEndUserId }

/** Up to two letters for the avatar without a photo: `Alice Martin` is `AM`. */
public func initials(_ name: String) -> String {
	let words = name.trimmingCharacters(in: .whitespacesAndNewlines)
		.components(separatedBy: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "._-")))
		.filter { !$0.isEmpty }
	let letters = words.prefix(2).map { String($0.first!) }.joined().uppercased()
	return letters.isEmpty ? "?" : letters
}

/** Whether the person can put the screen away: not while it rings, nor once the Call is over. */
public func canMinimize(_ phase: CallPhase) -> Bool { phase != .incoming && phase != .ended }

/** Mute and the audio route mean nothing for a Connection test, which carries no audio (C10). */
public func hasAudioControls(_ call: OnjossCall, _ phase: CallPhase) -> Bool {
	!call.isConnectionTest && canMinimize(phase)
}

/** What the route button does: with a headset or Bluetooth device it opens the list, else it toggles the speaker. */
public enum RouteChoice: Equatable, Sendable {
	case pick
	case set(AudioRoute)
}

/** nil when there is nothing to switch to. */
public func routeChoice(_ options: [AudioRouteOption]) -> RouteChoice? {
	if options.contains(where: { $0.route.elsewhere }) { return .pick }
	let onSpeaker = options.contains { $0.route == .speaker && $0.selected }
	let next: AudioRoute = onSpeaker ? .earpiece : .speaker
	return options.contains { $0.route == next } ? .set(next) : nil
}

public struct RouteButton: Equatable, Sendable {
	public let label: String
	public let onSpeaker: Bool
}

/** Named Audio when a headset or Bluetooth device can take the sound, else Speaker; lit on the speaker. */
public func routeButton(_ call: OnjossCall, _ strings: CallStrings) -> RouteButton {
	let elsewhere = call.audioRoute?.elsewhere ?? false
	return RouteButton(label: elsewhere ? strings.audio : strings.speaker, onSpeaker: call.audioRoute == .speaker)
}

/** A route in the list: the device's own name for Bluetooth (`AirPods`), else ours. */
public func routeLabel(_ option: AudioRouteOption, _ strings: CallStrings) -> String {
	option.route == .bluetooth && !option.name.isEmpty ? option.name : strings.routes[option.route]!
}

public func errorText(_ error: Error, _ strings: CallStrings) -> String {
	switch error.onjossCode {
	case "microphone_denied": strings.errors.microphone
	case "bluetooth_denied": strings.errors.bluetooth
	default: strings.errors.failed
	}
}

/** How long the call screen shows how a Call ended before it goes away. */
public let endedVisibleMs: Int64 = 3_000

/**
 * Where the current Call shows: on the call screen or in the minimized bar (D06). Shared by both, so each is placed
 * anywhere in the app and they never show together. The last Call stays once it ended: it shows only if this run saw
 * it live, for `endedVisibleMs`, and not when it ended minimized.
 */
@MainActor
public final class Presentation: ObservableObject {
	private var minimized: String?
	private var live: String?
	private var dismissed: String?
	/** Changes with every move, for SwiftUI to read again. */
	@Published public private(set) var version = 0

	public init() {}

	/** Every Call the screens see: a live one may later show how it ended. */
	public func observe(_ call: CallView?) {
		if let call, call.state != .ended { live = call.callId }
	}

	public func minimize(_ callId: String) {
		minimized = callId
		version += 1
	}

	public func restore() {
		minimized = nil
		version += 1
	}

	public func dismiss(_ callId: String) {
		dismissed = callId
		version += 1
	}

	public func screen(_ call: CallView?) -> Bool {
		guard let call else { return false }
		let isMinimized = minimized == call.callId
		if call.state == .ended { return live == call.callId && dismissed != call.callId && !isMinimized }
		// A ringing Call takes the screen, whatever was minimized.
		return callPhase(call) == .incoming || !isMinimized
	}

	public func bar(_ call: CallView?) -> Bool {
		guard let call else { return false }
		return call.state != .ended && callPhase(call) != .incoming && minimized == call.callId
	}
}
