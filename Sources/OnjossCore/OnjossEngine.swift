import Foundation

public let defaultApiUrl = "https://api.onjoss.app"
public let defaultSiteUrl = "https://site.onjoss.app"

public struct OnjossConfig: Equatable, Sendable {
	/** The Environment this app talks to (`env_…`, from the dashboard or `onjoss apps`). */
	public let environmentId: String
	/** Onjoss's API address. */
	public let apiUrl: String
	/** Onjoss's HTTP address (token exchange, error reports). */
	public let siteUrl: String

	public init(environmentId: String, apiUrl: String = defaultApiUrl, siteUrl: String = defaultSiteUrl) {
		self.environmentId = environmentId
		self.apiUrl = apiUrl
		self.siteUrl = siteUrl
	}
}

/** What the app's backend does for Onjoss (`@onjoss/server`). */
@MainActor
public protocol OnjossHandlers: AnyObject {
	/** Signs a Session token for the signed-in user (`createSessionToken`). */
	func getSessionToken() async throws -> String

	/** Checks the app's own rules and signs a Call grant (`createCallGrant`). */
	func authorizeCall(callee: String, context: String?) async throws -> String
}

public struct OnjossSnapshot: Equatable, Sendable {
	public var configured = false
	public var signedIn = false
	public var deviceId: String?
	/** The current Call, or the last one until another starts (its `endReason` says how it ended). */
	public var call: OnjossCall?

	public init(configured: Bool = false, signedIn: Bool = false, deviceId: String? = nil, call: OnjossCall? = nil) {
		self.configured = configured
		self.signedIn = signedIn
		self.deviceId = deviceId
		self.call = call
	}
}

@MainActor
public protocol Permissions: AnyObject {
	/** Asks when not decided yet. */
	func microphone() async -> Bool
}

/** The phone underneath: iOS in the app, fakes in tests. */
@MainActor
public struct OnjossDeps {
	public let appVersion: String
	/** The bundle ID: VoIP tokens are bound to it. */
	public let appIdentifier: String
	/** BCP 47 language of the phone, for the few strings the SDK shows itself. */
	public let language: String
	public let createTransport: (_ convexUrl: String, _ siteUrl: String) -> Transport
	public let platform: Platform
	public let credentialStore: (_ environmentId: String) -> CredentialStore
	public let callKit: CallKit
	public let permissions: Permissions
	/** This phone's PushKit VoIP token, once iOS gave one. */
	public let voipToken: () -> String?
	public let clock: Clock
	public let timings: CallTimings
	/** Read at each registration, so an SDK that wraps this one may name its version after `configure`. */
	public let sdkVersion: () -> String

	public init(
		appVersion: String, appIdentifier: String, language: String,
		createTransport: @escaping (_ convexUrl: String, _ siteUrl: String) -> Transport, platform: Platform,
		credentialStore: @escaping (_ environmentId: String) -> CredentialStore, callKit: CallKit,
		permissions: Permissions, voipToken: @escaping () -> String?, clock: Clock = SystemClock(),
		timings: CallTimings = CallTimings(), sdkVersion: @escaping () -> String = { OnjossSdk.version }
	) {
		self.appVersion = appVersion
		self.appIdentifier = appIdentifier
		self.language = language
		self.createTransport = createTransport
		self.platform = platform
		self.credentialStore = credentialStore
		self.callKit = callKit
		self.permissions = permissions
		self.voipToken = voipToken
		self.clock = clock
		self.timings = timings
		self.sdkVersion = sdkVersion
	}
}

private struct Display {
	let name: String?
	var avatar: String? = nil
}

private struct Configured {
	let environmentId: String
	let client: CallClient
	let ui: CallUi
	/** Held here: the call UI holds its commands weakly. */
	let commands: NativeCommands
}

/** What CallKit asks of the SDK. An end from CallKit is CallKit's own, never this app's hang-up. */
@MainActor
private final class NativeCommands: CallUiCommands {
	weak var engine: OnjossEngine?
	let client: CallClient

	init(_ engine: OnjossEngine, _ client: CallClient) {
		self.engine = engine
		self.client = client
	}

	func accept() async throws { try await engine?.accept() }

	func end() async throws { try await client.end() }

	func setMuted(_ muted: Bool) throws { try client.setMuted(muted) }

	func setHeld(_ held: Bool) throws { try client.setHeld(held) }
}

/**
 * `Onjoss` (docs/calling-platform-plan.md, ADR 0048): one per process, configured at launch so a VoIP push to a killed
 * app can take a Call. Commands go to the Call client; CallKit mirrors it. Idle, it holds no connection (ADR 0008).
 * The same names as `@onjoss/expo`.
 */
@MainActor
public final class OnjossEngine {
	private let deps: OnjossDeps
	private var configured: Configured?
	private var handlers: OnjossHandlers?
	private var started: Deferred<Bool>?
	private var route: AudioRoute?
	private var outgoing: (endUserId: String, name: String)?
	private var connected: (callId: String, at: Int64)?
	private var display: [String: Display] = [:]
	private var registering = false
	private var waiting: Deferred<Bool>?
	private var queue: [CheckedContinuation<Void, Never>] = []
	private let copy: SdkCopy
	private var listeners: [Int: (OnjossSnapshot) -> Void] = [:]
	private var nextListener = 0
	public private(set) var state = OnjossSnapshot()

	public init(_ deps: OnjossDeps) {
		self.deps = deps
		copy = sdkCopy(deps.language)
	}

	/** Hears every new state, until the returned cancel runs. */
	public func observe(_ listener: @escaping (OnjossSnapshot) -> Void) -> () -> Void {
		nextListener += 1
		let id = nextListener
		listeners[id] = listener
		return { [weak self] in self?.listeners[id] = nil }
	}

	private func configuredOrThrow() throws -> Configured {
		guard let configured else { throw OnjossError("not_configured") }
		return configured
	}

	/** Before the app's handlers are set (a push to a killed app), only the stored Device credential can sign in. */
	fileprivate func handlersOrThrow() throws -> OnjossHandlers {
		guard let handlers else { throw OnjossError("not_signed_in") }
		return handlers
	}

	/** Keeps the display data of one Call only: the one starting, as earlier Calls are over. */
	private func remember(_ callId: String, _ shown: Display) {
		display = [callId: shown]
	}

	private func displayOf(_ view: CallView) -> Display {
		// The Call `call` is placing: named once.
		if let pending = outgoing, pending.endUserId == view.peerEndUserId {
			remember(view.callId, Display(name: pending.name))
			outgoing = nil
		}
		return display[view.callId] ?? Display(name: nil)
	}

	private func onjossCall(_ view: CallView) -> OnjossCall {
		let shown = displayOf(view)
		var connectedAt: Int64?
		if let since = connected, since.callId == view.callId {
			connectedAt = since.at
		} else if view.state == .active {
			let now = deps.clock.now()
			connected = (view.callId, now)
			connectedAt = now
		}
		return OnjossCall(
			view: view, peerName: shown.name, peerAvatar: shown.avatar, audioRoute: route, connectedAt: connectedAt)
	}

	private func refresh(_ snapshot: CallSnapshot) {
		let call = snapshot.call.map(onjossCall)
		state = OnjossSnapshot(configured: true, signedIn: snapshot.signedIn, deviceId: snapshot.deviceId, call: call)
		configured?.ui.sync(snapshot.call, name: call?.peerName)
		for listener in listeners.values { listener(state) }
	}

	/**
	 * Logs an error for the developer and reports it to Onjoss (D08), with the step the SDK was on and the error's
	 * description, so a failure on a real phone says where it happened.
	 */
	private func report(_ kind: String, _ error: Error, callId: String? = nil, step: String? = nil) {
		// A refusal's code says it all; any other error is logged with its full description.
		let stack = error is OnjossError ? nil : String(reflecting: error)
		let message = "\(error)"
		let at = step.map { " (\($0))" } ?? ""
		let trace = stack.map { "\n\($0)" } ?? ""
		deps.platform.log(.error, "\(kind)\(at): \(message)\(trace)")
		configured?.client.reportError(kind, message, callId: callId, step: step, stack: stack)
	}

	/** Call once, at launch, with the same `environmentId` on every start. */
	public func configure(_ config: OnjossConfig) throws {
		if let configured {
			if configured.environmentId == config.environmentId { return }
			throw OnjossError("invalid_argument")
		}
		let client = CallClient(
			CallClientOptions(
				transport: deps.createTransport(config.apiUrl, config.siteUrl),
				platform: deps.platform,
				credentialStore: deps.credentialStore(config.environmentId),
				getSessionToken: { [weak self] in try await self.handlersOrThrow().getSessionToken() },
				authorizeCall: { [weak self] callee, context in
					try await self.handlersOrThrow().authorizeCall(callee: callee, context: context)
				},
				timings: deps.timings,
				clock: deps.clock,
				sdkVersion: deps.sdkVersion))
		let commands = NativeCommands(self, client)
		let ui = CallUi(
			callKit: deps.callKit, copy: copy, clock: deps.clock, commands: commands,
			onRoute: { [weak self, unowned client] next in
				self?.route = next
				self?.refresh(client.state)
			},
			onAudioSession: { [platform = deps.platform] active in (platform as? AudioSessionAware)?.audioSession(active) },
			onError: { [weak self] kind, error, callId in self?.report(kind, error, callId: callId) })
		configured = Configured(environmentId: config.environmentId, client: client, ui: ui, commands: commands)
		refresh(client.state)
		_ = client.observe { [weak self] snapshot in self?.refresh(snapshot) }
	}

	/** The app's handlers; the latest ones win. nil once the app signs its user out of its own UI. */
	public func setHandlers(_ next: OnjossHandlers?) {
		handlers = next
	}

	/**
	 * Once per launch, once the handlers are set: sign in, register this Device, resume a Call the app was in (cold
	 * start). HTTP only: no connection stays open. Failures are reported, never thrown; the next start tries again.
	 */
	public func start() async throws {
		let configured = try configuredOrThrow()
		if let started { _ = try? await started.value(); return }
		let run = Deferred<Bool>()
		started = run
		defer { run.complete(true) }
		// The step each failure is reported with (D08).
		var step = "call_ui_setup"
		do {
			try await configured.ui.setup()
			step = "sign_in"
			try await configured.client.signIn()
			step = "register"
			try await registerDevice(configured.client)
			step = "reconcile"
			try await configured.client.reconcile()
		} catch {
			started = nil
			// Cancelled with its caller: not a failure, the next start tries again.
			if !(error is CancellationError) { report("start_failed", error, step: step) }
		}
	}

	/**
	 * Platform, version and VoIP token, bound to this app's bundle ID (C10). One registration at a time, each reading
	 * the token when it runs (D08); one still waiting covers every request made meanwhile, and the client registers
	 * only when something changed.
	 */
	private func registerDevice(_ client: CallClient) async throws {
		if let waiting { _ = try await waiting.value(); return }
		let next = Deferred<Bool>()
		waiting = next
		if registering { await withCheckedContinuation { queue.append($0) } }
		registering = true
		waiting = nil
		do {
			try await client.register(
				DeviceInfo(
					platform: "ios", appVersion: deps.appVersion, appIdentifier: deps.appIdentifier,
					voipToken: deps.voipToken()))
			next.complete(true)
		} catch {
			next.fail(error)
		}
		registering = false
		if !queue.isEmpty { queue.removeFirst().resume() }
		_ = try await next.value()
	}

	/**
	 * A push for this phone from the app (an Onjoss message it received itself, or a test entry). Returns whether it
	 * was Onjoss's. VoIP pushes reach `voipPush` instead, from PushKit.
	 */
	@discardableResult
	public func handlePush(_ data: [String: String]) async throws -> Bool {
		guard let payload = PushPayload.decode(data) else { return false }
		let client = try configuredOrThrow().client
		if payload.kind == "ring" { rememberRing(payload, client) }
		try await client.handlePush(payload)
		return true
	}

	/**
	 * A VoIP push from PushKit: reported to CallKit before this returns, in the same run loop, as iOS requires; then
	 * the Call rings. `completion` is PushKit's.
	 */
	public func voipPush(_ data: [String: String], completion: @escaping @MainActor () -> Void) throws {
		let (client, ui) = try { let c = try configuredOrThrow(); return (c.client, c.ui) }()
		let push = ui.reportPush(data, completion: completion)
		guard let payload = push.payload else { return }
		Task {
			// PushKit may have started the app for this push: CallKit's answer reaches the SDK once its provider listens.
			do {
				try await ui.setup()
			} catch {
				report("call_ui_failed", error, callId: payload.callId, step: "call_ui_setup")
			}
			rememberRing(payload, client)
			do {
				try await client.handlePush(payload)
			} catch {
				report("push_failed", error, callId: payload.callId, step: "handle_push")
			}
			if client.state.call?.callId != payload.callId || client.state.call?.state == .ended {
				ui.dropReported(payload.callId)
			}
		}
	}

	/** Who rings, unless a Call already runs here: the caller's name and photo, or the Connection test's name. */
	private func rememberRing(_ payload: PushPayload, _ client: CallClient) {
		let known = client.state.call
		let same = known?.callId == payload.callId
		if let known, known.state != .ended, !same { return }
		// The same Call again: a repeated push, or a Call seen before its push. Only what is missing is filled in.
		if same, display[payload.callId]?.name != nil { return }
		remember(
			payload.callId,
			payload.connectionTest
				? Display(name: copy.connectionTest) : Display(name: payload.callerName, avatar: payload.callerAvatar))
		if same { refresh(client.state) }
	}

	/** PushKit gave a new VoIP token, or iOS invalidated it: the Device registers again, once signed in. */
	public func voipTokenChanged() {
		guard let client = configured?.client, started != nil, client.state.signedIn else { return }
		Task {
			do {
				try await registerDevice(client)
			} catch {
				report("register_failed", error, step: "register")
			}
		}
	}

	private func microphone() async throws {
		if !(await deps.permissions.microphone()) { throw OnjossError("microphone_denied") }
	}

	/** Rings `endUserId` once the app's backend grants it; `displayName` is shown while it rings. */
	@discardableResult
	public func call(_ endUserId: String, context: String? = nil, displayName: String? = nil) async throws -> String {
		let client = try configuredOrThrow().client
		try await microphone()
		outgoing = displayName.map { (endUserId, $0) }
		defer { outgoing = nil }
		let callId = try await client.call(endUserId, context: context)
		// Named before the next snapshot reaches the screens and CallKit.
		refresh(client.state)
		return callId
	}

	public func accept() async throws {
		let client = try configuredOrThrow().client
		// A Connection test checks the Relay over a data channel only: no microphone.
		if client.state.call?.isConnectionTest != true { try await microphone() }
		try await client.accept()
	}

	/** Ends the Call from the app: CallKit hears a hang-up. */
	private func endInApp(_ command: (CallClient) async throws -> Void) async throws {
		let configured = try configuredOrThrow()
		configured.ui.endingInApp(configured.client.state.call?.callId)
		do {
			try await command(configured.client)
		} catch {
			// The Call goes on: a later end from the other side is not this app's hang-up.
			configured.ui.endingInApp(nil)
			throw error
		}
	}

	public func decline() async throws { try await endInApp { try await $0.decline() } }

	public func end() async throws { try await endInApp { try await $0.end() } }

	public func setMuted(_ muted: Bool) throws { try configuredOrThrow().client.setMuted(muted) }

	/** Resumes a Call a phone call (GSM) held, or holds it; CallKit holds it on its own. */
	public func setHeld(_ held: Bool) throws { try configuredOrThrow().client.setHeld(held) }

	public func getAudioRoutes() async throws -> [AudioRouteOption] { try await configuredOrThrow().ui.routes() }

	public func setAudioRoute(_ next: AudioRoute) async throws { try await configuredOrThrow().ui.setRoute(next) }

	/** Revokes this Device and forgets its credential (ADR 0012). */
	public func signOut() async throws {
		let configured = try configuredOrThrow()
		// A Call in progress is dropped with the Device: CallKit hears this app hang up.
		if let call = configured.client.state.call { configured.ui.endingInApp(call.callId) }
		defer {
			started = nil
			display = [:]
		}
		try await configured.client.signOut()
	}

	/** Convex connections open right now: 0 while idle (ADR 0008). */
	public func openConnections() -> Int { configured?.client.openConnections() ?? 0 }
}

/** A Platform that plays audio only once CallKit activates the audio session (WebRTC on a real iPhone). */
@MainActor
public protocol AudioSessionAware: AnyObject {
	func audioSession(_ active: Bool)
}

extension Optional where Wrapped == OnjossEngine {
	/** The handlers of an engine still alive: a client outliving its engine signs nothing in. */
	@MainActor
	fileprivate func handlersOrThrow() throws -> OnjossHandlers {
		guard let engine = self else { throw OnjossError("not_signed_in") }
		return try engine.handlersOrThrow()
	}
}
