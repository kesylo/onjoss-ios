#if os(iOS)
#if canImport(OnjossCore)
import OnjossCore
#endif

/**
 * Calls without CallKit, for the Simulator, which has no CallKit service (ADR 0019): the SDK's own screens ring and
 * show the Call, WebRTC runs the audio session itself, and the routes are the audio session's.
 */
@MainActor
final class NoCallKit: CallKit {
	func setup(_ events: CallKitEvents) async throws { AudioRoutes.observe(events) }

	func reportIncoming(_ uuid: String, handle: String, name: String, completion: @escaping @MainActor (Error?) -> Void) {
		completion(nil)
	}

	func startOutgoing(_ uuid: String, handle: String, name: String) {}

	func reportConnected(_ uuid: String) {}

	func answer(_ uuid: String) {}

	func setMuted(_ uuid: String, _ muted: Bool) {}

	func setHeld(_ uuid: String, _ held: Bool) {}

	func end(_ uuid: String) {}

	func reportEnded(_ uuid: String, _ reason: CallKitEnd) {}

	func routes() async throws -> [AudioRouteOption] { AudioRoutes.options() }

	func setRoute(_ option: AudioRouteOption) async throws { try AudioRoutes.select(option) }
}
#endif
