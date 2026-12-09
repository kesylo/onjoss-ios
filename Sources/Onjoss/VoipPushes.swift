#if os(iOS)
#if canImport(OnjossCore)
import OnjossCore
#endif
import PushKit

/**
 * PushKit for the app (ADR 0019), registered by `Onjoss.configure` at launch. Each VoIP push is reported to CallKit
 * before PushKit's handler returns, as iOS requires, then rings; the token reaches the Device's registration.
 */
@MainActor
final class VoipPushes: NSObject {
	private var registry: PKPushRegistry?
	private(set) var token: String?
	private let engine: OnjossEngine

	init(engine: OnjossEngine) { self.engine = engine }

	func start() {
		guard registry == nil else { return }
		let registry = PKPushRegistry(queue: .main)
		registry.delegate = self
		registry.desiredPushTypes = [.voIP]
		self.registry = registry
	}

	fileprivate func tokenChanged(_ next: String?) {
		token = next
		engine.voipTokenChanged()
	}

	fileprivate func push(_ payload: [AnyHashable: Any], completion: @escaping @MainActor () -> Void) {
		let data = payload.reduce(into: [String: String]()) { result, entry in
			if let key = entry.key as? String, let value = entry.value as? String { result[key] = value }
		}
		Onjoss.handleVoipPush(data, completion: completion)
	}
}

extension VoipPushes: @preconcurrency PKPushRegistryDelegate {
	func pushRegistry(_ registry: PKPushRegistry, didUpdate credentials: PKPushCredentials, for type: PKPushType) {
		tokenChanged(credentials.token.map { String(format: "%02x", $0) }.joined())
	}

	func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) { tokenChanged(nil) }

	func pushRegistry(
		_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload, for type: PKPushType,
		completion: @escaping () -> Void
	) {
		nonisolated(unsafe) let done = completion
		push(payload.dictionaryPayload) { done() }
	}
}
#endif
