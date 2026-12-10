import Foundation

/**
 * Refresh this long before the Device JWT expires (15 minutes, ADR 0012): a Call link opened with it outlives the
 * ring and connect deadlines on the same token.
 */
let refreshMarginMs: Int64 = 120_000

/** A valid `Onjoss-Deprecation` value (`2@2027-03-01`), or nil. */
public func floorRaise(_ value: String?) -> String? {
	guard let raw = value?.trimmingCharacters(in: .whitespaces) else { return nil }
	return raw.range(of: "^[1-9][0-9]{0,3}@[0-9]{4}-[0-9]{2}-[0-9]{2}$", options: .regularExpression) != nil ? raw : nil
}

/** The note naming the SDK (`Onjoss-Sdk`) the kept JWT was exchanged by. */
let sdkNote = "sdk"

/**
 * Sign-in for one Device (ADR 0012): the Device credential first, so a phone woken by push signs in without the
 * Integrator's backend; a Session token only for a first sign-in or once the credential is revoked. The JWT is kept
 * with the credential, so a launch or a push wake within its 15 minutes exchanges nothing. On the main actor.
 */
@MainActor
final class Auth {
	private let transport: Transport
	private let store: CredentialStore
	private let getSessionToken: () async throws -> String
	private let log: (LogLevel, String) -> Void
	private let clock: Clock
	/**
	 * The `Onjoss-Sdk` this launch sends. Onjoss records it on the Device only at a token exchange, and Call summaries
	 * name it: a JWT kept by another SDK or version (an update, or another app under the same bundle ID, since the
	 * Keychain outlives an uninstall) is exchanged again, not reused. Nil: no check.
	 */
	private let sdk: () -> String?
	/** Onjoss issued a new Device: it has no push token yet. */
	var onNewDevice: () -> Void = {}
	private var current: TokenGrant?
	private let refreshing = Shared<Bool, String>()
	private var warned = false
	/** Bumped by `forget`: a refresh that started before it must not sign the Device back in. */
	private var epoch = 0
	/** The stored record once read: one Keychain read per launch. An empty read is not kept. */
	private var known: StoredDevice?
	/** A clear in progress: a read waits for it, so it never returns the record being cleared. */
	private var clearing: Deferred<Bool>?

	init(
		transport: Transport, store: CredentialStore, getSessionToken: @escaping () async throws -> String,
		log: @escaping (LogLevel, String) -> Void, clock: Clock, sdk: @escaping () -> String? = { nil }
	) {
		self.sdk = sdk
		self.transport = transport
		self.store = store
		self.getSessionToken = getSessionToken
		self.log = log
		self.clock = clock
	}

	private func stored() async throws -> StoredDevice? {
		if let known { return known }
		_ = try? await clearing?.value()
		let started = epoch
		let loaded = try await store.load()
		// Forgotten while the store answered: what it read is the Device just cleared.
		if started != epoch { return known }
		known = loaded
		return loaded
	}

	private func save(_ device: StoredDevice) async throws {
		known = device
		try await store.save(device)
	}

	private func adopt(_ grant: TokenGrant, started: Int) async throws -> String {
		if started != epoch {
			// Signed out meanwhile: a Device this sign-in just made is not left behind.
			if grant.deviceCredential != nil { _ = try? await transport.request(.signOut, [:], token: grant.token) }
			throw OnjossError("not_signed_in")
		}
		current = grant
		let exchangedBy = sdk()
		if let credential = grant.deviceCredential {
			// A new Device starts with no other note: it registers again.
			try await save(
				StoredDevice(
					deviceId: grant.deviceId, credential: credential, token: grant.token, expiresAt: grant.expiresAt,
					notes: exchangedBy.map { [sdkNote: $0] } ?? [:]))
			onNewDevice()
		} else if var kept = known, kept.token != grant.token {
			// From the kept credential, read by `fromCredential` in this same epoch. Best effort: unsaved, the next launch
			// exchanges again.
			kept.token = grant.token
			kept.expiresAt = grant.expiresAt
			if let exchangedBy { kept.notes[sdkNote] = exchangedBy }
			try? await save(kept)
		}
		if let deprecation = grant.deprecation, !warned {
			warned = true
			log(.warn, "Onjoss: this SDK's Protocol stops working at \(deprecation). Update the SDK.")
		}
		return grant.token
	}

	/** From the Device credential alone; nil without one, or once Onjoss revoked it. */
	private func fromCredential(started: Int, force: Bool) async throws -> String? {
		guard let device = try await stored() else { return nil }
		// Kept by an earlier launch of this same SDK and still valid: no exchange, so no write (ADR 0008).
		if !force, let token = device.token, let expiresAt = device.expiresAt, expiresAt - refreshMarginMs > clock.now(),
			device.notes[sdkNote] == sdk()
		{
			return try await adopt(TokenGrant(token: token, expiresAt: expiresAt, deviceId: device.deviceId), started: started)
		}
		do {
			let grant = try await transport.exchangeDevice(
				DeviceCredential(deviceId: device.deviceId, credential: device.credential))
			return try await adopt(grant, started: started)
		} catch let error as OnjossError where error.code == "device_revoked" {
			known = nil
			try await store.clear()
			return nil
		}
	}

	private func refresh(force: Bool) async throws -> String {
		let started = epoch
		if let token = try await fromCredential(started: started, force: force) { return token }
		let sessionToken = try await getSessionToken()
		return try await adopt(try await transport.exchangeSession(sessionToken), started: started)
	}

	private func fresh() -> String? {
		guard let current, current.expiresAt - refreshMarginMs > clock.now() else { return nil }
		return current.token
	}

	/** A valid Device JWT: cached, kept, refreshed from the credential, or from a new Session token. */
	func token(force: Bool = false) async throws -> String {
		if !force, let token = fresh() { return token }
		return try await refreshing.run(true) { try await refresh(force: force) }
	}

	/** The signed-in Device's JWT; nil when none is signed in. Never asks for a Session token. */
	func existing() async throws -> String? {
		if let token = fresh() { return token }
		return try await fromCredential(started: epoch, force: false)
	}

	var deviceId: String? { current?.deviceId }

	/** The current JWT if still valid, without signing in (error reports never sign a Device back in). */
	func peek() -> String? {
		guard let current, current.expiresAt > clock.now() else { return nil }
		return current.token
	}

	/** Forgets the JWT, the credential and its notes (after `signOut` or `device_revoked`). */
	func forget() async throws {
		epoch += 1
		current = nil
		refreshing.clear()
		known = nil
		let done = Deferred<Bool>()
		clearing = done
		defer {
			done.complete(true)
			if clearing === done { clearing = nil }
		}
		try await store.clear()
	}

	func recall(_ key: String) async throws -> String? { try await stored()?.notes[key] }

	/** Keeps a note with the Device credential until the Device is forgotten; nil removes it. */
	func remember(_ key: String, _ value: String?) async throws {
		guard var device = try await stored(), device.notes[key] != value else { return }
		device.notes[key] = value
		try await save(device)
	}
}
