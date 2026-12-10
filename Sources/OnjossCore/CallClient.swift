import Foundation

/** The notes kept with the Device credential (`Auth.remember`). */
private let registeredNote = "registered"
/** An unchanged Device still registers this often: Onjoss drops push tokens APNs called dead. */
public let registerEveryMs: Int64 = 24 * 60 * 60_000
private func reportedNote(_ kind: String) -> String { "reported.\(kind)" }
/** Refusals that say the Device is already signed out. */
private let signedOutCodes: Set<String> = ["device_revoked", "not_signed_in"]

public struct CallSnapshot: Equatable, Sendable {
	public var signedIn = false
	public var deviceId: String?
	public var call: CallView?

	public init(signedIn: Bool = false, deviceId: String? = nil, call: CallView? = nil) {
		self.signedIn = signedIn
		self.deviceId = deviceId
		self.call = call
	}
}

/** What a Device tells Onjoss when it registers (C06, C10). */
public struct DeviceInfo: Equatable, Sendable {
	public let platform: String
	public let appVersion: String
	/** The bundle ID: required with a push token, which is bound to it. */
	public let appIdentifier: String?
	public let voipToken: String?
	public let fcmToken: String?

	public init(
		platform: String, appVersion: String, appIdentifier: String? = nil, voipToken: String? = nil,
		fcmToken: String? = nil
	) {
		self.platform = platform
		self.appVersion = appVersion
		self.appIdentifier = appIdentifier
		self.voipToken = voipToken
		self.fcmToken = fcmToken
	}
}

public struct CallClientOptions {
	public let transport: Transport
	public let platform: Platform
	public let credentialStore: CredentialStore
	/** The app's backend signs a Session token for the signed-in user (`@onjoss/server` `createSessionToken`). */
	public let getSessionToken: () async throws -> String
	/** The app's backend checks its own rules and signs a Call grant (`createCallGrant`). */
	public let authorizeCall: (_ callee: String, _ context: String?) async throws -> String
	public var timings: CallTimings
	public var random: () -> Double
	public var clock: Clock
	/**
	 * The `Onjoss-Sdk` value (`ios/<version>`, or the SDK that wraps this one), read at each sign-in and registration:
	 * a Device JWT kept by another SDK or version is exchanged again, and a Device registers again after an update.
	 */
	public var sdk: () -> String

	@MainActor
	public init(
		transport: Transport, platform: Platform, credentialStore: CredentialStore,
		getSessionToken: @escaping () async throws -> String,
		authorizeCall: @escaping (_ callee: String, _ context: String?) async throws -> String,
		timings: CallTimings = CallTimings(), random: @escaping () -> Double = { Double.random(in: 0..<1) },
		clock: Clock = SystemClock(), sdk: @escaping () -> String = { "ios/\(OnjossSdk.version)" }
	) {
		self.transport = transport
		self.platform = platform
		self.credentialStore = credentialStore
		self.getSessionToken = getSessionToken
		self.authorizeCall = authorizeCall
		self.timings = timings
		self.random = random
		self.clock = clock
		self.sdk = sdk
	}
}

/**
 * A short, stable mark of what was registered or reported (cyrb53, as sdk-core): the Keychain record stays small and
 * no push token is stored twice. Not for security.
 */
public func fingerprint(_ parts: [String?]) -> String {
	let text = "[" + parts.map { $0.map { JSON.string($0).description } ?? "null" }.joined(separator: ",") + "]"
	var high: UInt32 = 0xdeadbeef
	var low: UInt32 = 0x41c6ce57
	for unit in text.utf16 {
		high = (high ^ UInt32(unit)) &* 2654435761
		low = (low ^ UInt32(unit)) &* 1597334677
	}
	high = ((high ^ (high >> 16)) &* 2246822507) ^ ((low ^ (low >> 13)) &* 3266489909)
	low = ((low ^ (low >> 16)) &* 2246822507) ^ ((high ^ (high >> 13)) &* 3266489909)
	let value = 4294967296 * (UInt64(2097151) & UInt64(low)) + UInt64(high)
	return String(value, radix: 36)
}

@MainActor private var requests = 0

/** A per-Device invite ID: retrying an invite with it returns the same Call (C06). */
@MainActor
private func newRequestId(_ clock: Clock) -> String {
	requests += 1
	return "\(String(clock.now(), radix: 36))-\(String(requests, radix: 36))-\(String(UInt64.random(in: 0..<UInt64(Int64.max)), radix: 36))"
}

/**
 * The headless Onjoss call client: one `state` and commands, all on the main actor. It holds no connection while idle
 * (ADR 0008): incoming Calls arrive through `handlePush`.
 */
@MainActor
public final class CallClient {
	private let options: CallClientOptions
	private let transport: Transport
	/** What this launch last registered, to give a Device issued later its push token at once. */
	private var registered: DeviceInfo?
	private let auth: Auth
	private let reporter: Reporter
	private var active: Running?
	private var pushing = Set<String>()
	private let registering = Shared<String, Bool>()
	private let reconciling = Shared<Bool, Bool>()
	private var listeners: [Int: (CallSnapshot) -> Void] = [:]
	private var nextListener = 0
	public private(set) var state = CallSnapshot()

	public init(_ options: CallClientOptions) {
		self.options = options
		transport = options.transport
		auth = Auth(
			transport: options.transport, store: options.credentialStore, getSessionToken: options.getSessionToken,
			log: { [platform = options.platform] level, message in platform.log(level, message) }, clock: options.clock,
			sdk: options.sdk)
		reporter = Reporter(transport: options.transport, peek: { [auth] in auth.peek() })
		auth.onNewDevice = { [weak self] in
			// A request found the kept Device revoked and signed in again: the new Device registers now.
			guard let self, let info = self.registered else { return }
			Task {
				do {
					try await self.register(info)
				} catch {
					self.reporter.report("register_failed", "\(error)")
				}
			}
		}
	}

	/** Hears every new state, until the returned cancel runs. */
	public func observe(_ listener: @escaping (CallSnapshot) -> Void) -> () -> Void {
		nextListener += 1
		let id = nextListener
		listeners[id] = listener
		return { [weak self] in self?.listeners[id] = nil }
	}

	private func emit() {
		let deviceId = auth.deviceId
		state = CallSnapshot(signedIn: deviceId != nil, deviceId: deviceId, call: active?.view)
		for listener in listeners.values { listener(state) }
	}

	/** One request with a valid Device JWT; a JWT Onjoss no longer accepts is refreshed and the request retried. */
	private func request(_ fn: SdkFunction, _ args: [String: JSON]) async throws -> JSON {
		do {
			return try await transport.request(fn, args, token: try await auth.token())
		} catch let error as OnjossError where signedOutCodes.contains(error.code) {
			if error.code == "device_revoked" { try await auth.forget() }
			return try await transport.request(fn, args, token: try await auth.token(force: true))
		}
	}

	private lazy var deps = CallDeps(
		timings: options.timings, transport: transport, auth: auth, platform: options.platform, reporter: reporter,
		request: { [weak self] fn, args in
			// A Call outliving its client (released by the app) asks nothing more.
			guard let self else { throw CancellationError() }
			return try await self.request(fn, args)
		},
		onChange: { [weak self] in self?.emit() }, random: options.random, clock: options.clock)

	/** Signs this Device in (Device credential, else a Session token); later calls reuse the Device JWT. */
	public func signIn() async throws {
		_ = try await auth.token()
		emit()
	}

	/** Platform, app version, app identifier and push tokens; sent only when they changed, or once a day. */
	public func register(_ info: DeviceInfo) async throws {
		_ = try await auth.token()
		// Set once signed in: a Device this sign-in made registers here, not twice.
		registered = info
		emit()
		let mark = fingerprint([
			auth.deviceId, options.sdk(), info.platform, info.appVersion, info.appIdentifier, info.voipToken,
			info.fcmToken,
		])
		// The same registration twice at once is one request.
		_ = try await registering.run(mark) {
			let note = try await auth.recall(registeredNote) ?? "@"
			let parts = note.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
			// A mark from the future (the phone's clock was ahead), or unreadable, proves nothing.
			let age = options.clock.now() - (Int64(parts[1]) ?? Int64.max)
			if parts[0] != mark || age < 0 || age >= registerEveryMs {
				_ = try await request(
					.register,
					args([
						"platform": .string(info.platform), "appVersion": .string(info.appVersion),
						"appIdentifier": info.appIdentifier.json, "voipToken": info.voipToken.json, "fcmToken": info.fcmToken.json,
					]))
				// Unsaved, the next launch registers again: nothing is lost.
				try? await auth.remember(registeredNote, "\(mark)@\(options.clock.now())")
			}
			return true
		}
	}

	private func adopt(_ reply: CallReply) -> ActiveCall {
		active?.dispose()
		let call = ActiveCall(reply, deps: deps)
		active = call
		emit()
		return call
	}

	/** A Connection test (C10): rings unless this Device is busy or already shows it; `stop` ends the ring. */
	private func testPush(_ payload: PushPayload) async {
		let running = active
		if payload.kind == "stop" {
			if let run = running as? ConnectionTestRun, run.callId == payload.callId { run.stop() }
			return
		}
		if let running, running.callId == payload.callId || running.state != .ended { return }
		running?.dispose()
		let run = ConnectionTestRun(payload, deps: deps)
		active = run
		await run.ring()
	}

	private func current() throws -> Running {
		guard let running = active, running.state != .ended else { throw OnjossError("not_found") }
		return running
	}

	/** Rings `endUserId` after the app's backend grants it; opens the Call link until media connects. */
	@discardableResult
	public func call(_ endUserId: String, context: String? = nil) async throws -> String {
		// Ringing from the person we are calling: a crossed invite meets in that Call (C06).
		if let running = active as? ActiveCall, running.state == .ringing, running.role == .callee,
			running.peerEndUserId == endUserId
		{
			return running.callId
		}
		if let running = active, running.state != .ended { throw OnjossError("in_call") }
		let grant = try await options.authorizeCall(endUserId, context)
		let reply = try await request(
			.invite, ["grant": .string(grant), "requestId": .string(newRequestId(options.clock))])
		let call = adopt(try reply.read())
		try await call.openLink()
		return call.callId
	}

	public func accept() async throws { try await current().accept() }

	public func decline() async throws { try await current().decline() }

	public func end() async throws { try await active?.hangup() }

	public func setMuted(_ muted: Bool) throws { try current().setMuted(muted) }

	public func setHeld(_ held: Bool) throws { try current().setHeld(held) }

	/**
	 * A push for this Device. `ring` opens the Call link for that Call; the push says who rings and until when, so the
	 * Call rings from it. Onjoss is asked first only when the push cannot be trusted alone: no caller in it, or a ring
	 * deadline that passed on this phone's clock.
	 */
	public func handlePush(_ payload: PushPayload) async throws {
		if payload.connectionTest { return await testPush(payload) }
		let running = active
		if payload.kind != "ring" || running?.callId == payload.callId { return }
		if let running, running.state != .ended { return }
		guard pushing.insert(payload.callId).inserted else { return }
		defer { pushing.remove(payload.callId) }
		let until = payload.ringsUntil
		let reply: CallReply
		let fromPush: Bool
		if let caller = payload.callerEndUserId, until.map({ $0 > options.clock.now() }) ?? true {
			// Signed in first: a phone that cannot sign in shows no Call.
			_ = try await auth.token()
			reply = CallReply(callId: payload.callId, role: .callee, state: .ringing, peerEndUserId: caller)
			fromPush = true
		} else {
			reply = try await request(.watch, ["callId": .string(payload.callId)]).read(WatchReply.self).call
			fromPush = false
		}
		let call = adopt(reply)
		// Onjoss was not asked: the ring ends by itself if the Call link never confirms it.
		if fromPush, let until { call.ringUntil(until) }
		try await call.openLink()
	}

	/** Cold start: resumes the Call this End user is in. A Call this client already runs keeps its media. */
	public func reconcile() async throws {
		_ = try await reconciling.run(true) {
			let element = try await request(.current, [:])
			if element.isNull { return true }
			let reply: CallReply = try element.read()
			// Shown again, so an answer from CallKit finds it.
			if let call = active, call.callId == reply.callId, call.state != .ended {
				emit()
			} else {
				try await adopt(reply).openLink()
			}
			return true
		}
	}

	/** An SDK error for Onjoss's Sentry; false when not sent (capped, repeated, signed out). */
	@discardableResult
	public func reportError(
		_ kind: String, _ message: String, callId: String? = nil, step: String? = nil, stack: String? = nil
	) -> Bool {
		reporter.report(kind, message, callId: callId, step: step, stack: stack)
	}

	/** Reports a lasting condition once for as long as `mark` stays the same; nil says it is gone. */
	public func reportErrorOnce(_ kind: String, _ message: String, mark: String?) async throws {
		let note = reportedNote(kind)
		if try await auth.recall(note) == mark { return }
		// Not sent (signed out): not remembered, so a later launch reports it.
		if mark != nil, !reporter.report(kind, message) { return }
		try await auth.remember(note, mark)
	}

	/** Revokes this Device and its credential (ADR 0012); never signs in just to sign out. */
	public func signOut() async throws {
		var failure: Error?
		do {
			if let token = try await auth.existing() { _ = try await transport.request(.signOut, [:], token: token) }
		} catch {
			failure = error
		}
		// Offline or refused, the phone still forgets the Device: idle-Device cleanup revokes it later.
		active?.dispose()
		active = nil
		try await auth.forget()
		emit()
		// Already signed out on Onjoss's side: done.
		if let failure, !(failure.onjossCode.map(signedOutCodes.contains) ?? false) { throw failure }
	}

	public func openConnections() -> Int { transport.openConnections() }

	public func dispose() { active?.dispose() }
}
