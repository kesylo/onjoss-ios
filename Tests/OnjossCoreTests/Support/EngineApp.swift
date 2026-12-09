@testable import OnjossCore

/** The microphone as the person answered. */
@MainActor
final class FakePermissions: Permissions {
	var granted = true
	func microphone() async -> Bool { granted }
}

/** The app's backend for Onjoss. */
@MainActor
final class FakeHandlers: OnjossHandlers {
	let endUserId: String
	var sessionFails: Error?
	var sessionGate: Deferred<Bool>?

	init(_ endUserId: String) { self.endUserId = endUserId }

	func getSessionToken() async throws -> String {
		if let sessionGate { _ = try await sessionGate.value() }
		if let sessionFails { throw sessionFails }
		return "session:\(endUserId)"
	}

	func authorizeCall(callee: String, context: String?) async throws -> String { "grant:\(callee)" }
}

/** One app with the SDK on one phone, against the World's Onjoss and media. */
@MainActor
final class EngineApp {
	let world: World
	let endUserId: String
	let store: MemoryStore
	let callKit = FakeCallKit()
	let permissions = FakePermissions()
	let handlers: FakeHandlers
	let platform: FakeMedia.FakePlatform
	var urls: [[String]] = []
	var token: String? = "voip-1"
	var sdkVersion = "9.9.9"
	var tokenReads = 0
	private(set) var engine: OnjossEngine!
	private var delivered = 0

	init(_ world: World, _ endUserId: String, store: MemoryStore? = nil) {
		self.world = world
		self.endUserId = endUserId
		self.store = store ?? MemoryStore()
		handlers = FakeHandlers(endUserId)
		platform = world.media.platform(endUserId)
		engine = OnjossEngine(
			OnjossDeps(
				appVersion: "1.2.3", appIdentifier: "app.demo", language: "fr-FR",
				createTransport: { [unowned self] api, site in
					urls.append([api, site])
					return world.onjoss
				},
				platform: platform, credentialStore: { [store = self.store] _ in store }, callKit: callKit,
				permissions: permissions,
				voipToken: { [unowned self] in
					tokenReads += 1
					return token
				},
				clock: world.clock, timings: world.timings, sdkVersion: { [unowned self] in sdkVersion }))
	}

	var call: OnjossCall? { engine.state.call }
	var uuid: String { callUuid(call!.callId) }
	var events: CallKitEvents { callKit.events! }

	@discardableResult
	func ready() async throws -> EngineApp {
		try engine.configure(OnjossConfig(environmentId: "env_1"))
		engine.setHandlers(handlers)
		try await engine.start()
		await world.clock.settle()
		return self
	}

	/** The pushes Onjoss sent this Device since the last delivery, with the caller's name, as the app hands them on. */
	func deliverPushes(voip: Bool = false) async {
		let fresh = world.onjoss.pushes.dropFirst(delivered)
		delivered = world.onjoss.pushes.count
		for push in fresh where push.deviceId == engine.state.deviceId {
			let p = push.payload
			let named = p.connectionTest
				? p
				: PushPayload(
					callId: p.callId, kind: p.kind, callerEndUserId: p.callerEndUserId, callerName: "Alice A.",
					callerAvatar: p.callerAvatar, ringsUntil: p.ringsUntil, connectionTest: p.connectionTest)
			if voip {
				try? engine.voipPush(named.encode()) {}
			} else {
				_ = try? await engine.handlePush(named.encode())
			}
		}
		await world.settle(10)
	}
}


/** WebRTC on a real iPhone plays only once CallKit activates the audio session. */
extension FakeMedia.FakePlatform: AudioSessionAware {
	func audioSession(_ active: Bool) { log(.warn, "audio session \(active)") }
}
