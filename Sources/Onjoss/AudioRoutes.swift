#if os(iOS)
import AVFoundation
#if canImport(OnjossCore)
import OnjossCore
#endif
import UIKit

/** A main-actor value carried through a `@Sendable` callback that iOS runs on the main queue. */
struct MainBox<Value>: @unchecked Sendable {
	let value: Value
}

/** The audio session's outputs as the SDK's routes, and switching between them (`setAudioRoute`). */
@MainActor
enum AudioRoutes {
	private static var session: AVAudioSession { AVAudioSession.sharedInstance() }

	private static func route(_ port: AVAudioSession.Port) -> AudioRoute? {
		switch port {
		case .builtInReceiver, .builtInMic: .earpiece
		case .builtInSpeaker: .speaker
		case .bluetoothHFP, .bluetoothA2DP, .bluetoothLE: .bluetooth
		case .headphones, .headsetMic, .usbAudio, .lineOut: .headset
		default: nil
		}
	}

	/** Voice over the earpiece by default, Bluetooth headsets allowed: set before CallKit activates the session. */
	static func configure() {
		do {
			try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP])
		} catch {
			Log.warn("audio session category: \(error)")
		}
	}

	/** Tells `events` each time the output changes: a headset plugged in, AirPods connected, the speaker turned on. */
	static func observe(_ events: CallKitEvents) {
		observer.map(NotificationCenter.default.removeObserver)
		weak let listener = events
		let box = MainBox(value: { @MainActor () -> Void in listener?.onRouteChanged() })
		observer = NotificationCenter.default.addObserver(
			forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
		) { _ in onMain(box.value) }
	}

	nonisolated(unsafe) private static var observer: NSObjectProtocol?

	static func options() -> [AudioRouteOption] {
		let selected = session.currentRoute.outputs.first.flatMap { route($0.portType) }
		var options: [AudioRouteOption] = []
		if UIDevice.current.userInterfaceIdiom == .phone {
			options.append(AudioRouteOption(route: .earpiece, name: "iPhone", selected: selected == .earpiece))
		}
		options.append(AudioRouteOption(route: .speaker, name: "Speaker", selected: selected == .speaker))
		// One option per kind, as `setAudioRoute` takes a kind: the port in use first, then the inputs (a headset
		// with a mic, a Bluetooth headset), so headphones without a mic show while they play.
		let current = session.currentRoute.outputs.first
		let ports = (current.map { [$0] } ?? []) + (session.availableInputs ?? [])
		var seen = Set<AudioRoute>()
		for port in ports {
			guard let kind = route(port.portType), kind == .bluetooth || kind == .headset, seen.insert(kind).inserted
			else { continue }
			options.append(AudioRouteOption(route: kind, name: port.portName, selected: selected == kind, portId: port.uid))
		}
		return options
	}

	static func select(_ option: AudioRouteOption) throws {
		if option.route == .speaker { return try session.overrideOutputAudioPort(.speaker) }
		try session.overrideOutputAudioPort(.none)
		let inputs = session.availableInputs ?? []
		let input = option.route == .earpiece
			? inputs.first { $0.portType == .builtInMic }
			: inputs.first { $0.uid == option.portId }
		try session.setPreferredInput(input)
	}
}
#endif
