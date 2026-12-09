#if os(iOS)
import AVFoundation
@preconcurrency import CallKit
#if canImport(OnjossCore)
import OnjossCore
#endif

private func endedReason(_ end: CallKitEnd) -> CXCallEndedReason {
	switch end {
	case .failed: .failed
	case .remoteEnded: .remoteEnded
	case .unanswered: .unanswered
	case .answeredElsewhere: .answeredElsewhere
	case .declinedElsewhere: .declinedElsewhere
	}
}

/**
 * CallKit on an iPhone (ADR 0019): one `CXProvider` for the process, a `CXCallController` for what the app does, and
 * the audio session CallKit activates. Created at the first VoIP push or at `start`, whichever comes first.
 */
@MainActor
final class CallKitProvider: NSObject, CallKit {
	private let appName: String
	private let iconTemplate: Data?
	private var provider: CXProvider?
	private let controller = CXCallController()
	private weak var events: CallKitEvents?
	/** Calls this app asked CallKit to end: their end action is not news to the SDK. */
	private var ending = Set<UUID>()
	/** Calls CallKit knows: a reset ends them for the SDK too. */
	private var calls = Set<UUID>()

	init(appName: String, iconTemplate: Data?) {
		self.appName = appName
		self.iconTemplate = iconTemplate
	}

	private func ready() -> CXProvider {
		if let provider { return provider }
		let configuration = CXProviderConfiguration()
		configuration.supportsVideo = false
		configuration.maximumCallGroups = 1
		configuration.maximumCallsPerCallGroup = 1
		configuration.supportedHandleTypes = [.generic]
		configuration.iconTemplateImageData = iconTemplate
		let created = CXProvider(configuration: configuration)
		created.setDelegate(self, queue: nil)
		provider = created
		return created
	}

	func setup(_ events: CallKitEvents) async throws {
		self.events = events
		AudioRoutes.observe(events)
		_ = ready()
	}

	private func update(handle: String, name: String) -> CXCallUpdate {
		let update = CXCallUpdate()
		update.remoteHandle = CXHandle(type: .generic, value: handle)
		update.localizedCallerName = name
		update.hasVideo = false
		update.supportsHolding = true
		update.supportsGrouping = false
		update.supportsUngrouping = false
		update.supportsDTMF = false
		return update
	}

	func reportIncoming(_ uuid: String, handle: String, name: String, completion: @escaping @MainActor (Error?) -> Void) {
		AudioRoutes.configure()
		let id = UUID(uuidString: uuid)!
		calls.insert(id)
		let done = MainBox(value: { @MainActor (error: Error?) -> Void in
			if error != nil { self.calls.remove(id) }
			completion(error)
		})
		ready().reportNewIncomingCall(with: id, update: update(handle: handle, name: name)) { error in
			onMain { done.value(error) }
		}
	}

	private func request(_ action: CXCallAction) {
		let name = "\(type(of: action))"
		controller.request(CXTransaction(action: action)) { error in
			if let error { Log.warn("CallKit refused \(name): \(error)") }
		}
	}

	func startOutgoing(_ uuid: String, handle: String, name: String) {
		let id = UUID(uuidString: uuid)!
		let provider = ready()
		AudioRoutes.configure()
		calls.insert(id)
		let named = MainBox(value: (provider, update(handle: handle, name: name)))
		// Refused (another call, Do Not Disturb): no audio session would come, so the Call ends.
		let refused = MainBox(value: { @MainActor () -> Void in
			self.calls.remove(id)
			self.events?.onEnd(uuid)
		})
		controller.request(CXTransaction(action: CXStartCallAction(call: id, handle: CXHandle(type: .generic, value: handle)))) {
			error in
			if let error {
				Log.warn("CallKit refused the outgoing Call: \(error)")
				return onMain { refused.value() }
			}
			onMain { named.value.0.reportCall(with: id, updated: named.value.1) }
		}
	}

	func reportConnected(_ uuid: String) { ready().reportOutgoingCall(with: UUID(uuidString: uuid)!, connectedAt: nil) }

	func answer(_ uuid: String) { request(CXAnswerCallAction(call: UUID(uuidString: uuid)!)) }

	func setMuted(_ uuid: String, _ muted: Bool) { request(CXSetMutedCallAction(call: UUID(uuidString: uuid)!, muted: muted)) }

	func setHeld(_ uuid: String, _ held: Bool) { request(CXSetHeldCallAction(call: UUID(uuidString: uuid)!, onHold: held)) }

	func end(_ uuid: String) {
		let id = UUID(uuidString: uuid)!
		ending.insert(id)
		request(CXEndCallAction(call: id))
	}

	func reportEnded(_ uuid: String, _ reason: CallKitEnd) {
		let id = UUID(uuidString: uuid)!
		calls.remove(id)
		ready().reportCall(with: id, endedAt: nil, reason: endedReason(reason))
	}

	func routes() async throws -> [AudioRouteOption] { AudioRoutes.options() }

	func setRoute(_ option: AudioRouteOption) async throws { try AudioRoutes.select(option) }

	/** What CallKit did, for the SDK: its own id for the Call is the lowercase UUID. */
	fileprivate func uuid(_ action: CXCallAction) -> String { action.callUUID.uuidString.lowercased() }

	fileprivate func ended(_ action: CXEndCallAction) {
		calls.remove(action.callUUID)
		if ending.remove(action.callUUID) == nil { events?.onEnd(uuid(action)) }
	}

	/** CallKit dropped every call (its daemon restarted): the SDK ends the ones it did not end itself. */
	fileprivate func reset() {
		let lost = calls.subtracting(ending)
		calls.removeAll()
		ending.removeAll()
		for id in lost { events?.onEnd(id.uuidString.lowercased()) }
	}

	fileprivate var heard: CallKitEvents? { events }
}

extension CallKitProvider: @preconcurrency CXProviderDelegate {
	func providerDidReset(_ provider: CXProvider) { reset() }

	func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
		provider.reportOutgoingCall(with: action.callUUID, startedConnectingAt: nil)
		action.fulfill()
	}

	func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
		AudioRoutes.configure()
		heard?.onAnswer(uuid(action))
		action.fulfill()
	}

	func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
		ended(action)
		action.fulfill()
	}

	func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
		heard?.onMuted(uuid(action), action.isMuted)
		action.fulfill()
	}

	func provider(_ provider: CXProvider, perform action: CXSetHeldCallAction) {
		heard?.onHold(uuid(action), action.isOnHold)
		action.fulfill()
	}

	func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) { heard?.onAudioSession(true) }

	func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) { heard?.onAudioSession(false) }
}
#endif
