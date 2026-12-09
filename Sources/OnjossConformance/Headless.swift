import Foundation
import OnjossCore

/** No CallKit on a Mac: every Call is reported as accepted, nothing shows. The conformance driver only. */
@MainActor
final class HeadlessCallKit: CallKit {
	func setup(_ events: CallKitEvents) async throws {}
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
	func routes() async throws -> [AudioRouteOption] { [] }
	func setRoute(_ option: AudioRouteOption) async throws {}
}

@MainActor
final class Granted: Permissions {
	func microphone() async -> Bool { true }
}

@MainActor
final class MemoryStore: CredentialStore {
	private var device: StoredDevice?
	func load() async throws -> StoredDevice? { device }
	func save(_ device: StoredDevice) async throws { self.device = device }
	func clear() async throws { device = nil }
}

struct Silenced: Error, CustomStringConvertible {
	var description: String { "silenced by the conformance runner" }
}

/** Heartbeats of a silenced Device fail as if Onjoss were unreachable; everything else goes through. */
@MainActor
final class Silenceable: Transport {
	private let inner: Transport
	var silenced = false

	init(_ inner: Transport) { self.inner = inner }

	func exchangeSession(_ sessionToken: String) async throws -> TokenGrant {
		try await inner.exchangeSession(sessionToken)
	}

	func exchangeDevice(_ device: DeviceCredential) async throws -> TokenGrant { try await inner.exchangeDevice(device) }

	func request(_ fn: SdkFunction, _ args: [String: JSON], token: String) async throws -> JSON {
		if fn == .heartbeat, silenced { throw Silenced() }
		return try await inner.request(fn, args, token: token)
	}

	/** Link errors show in the run's output. */
	func openCallLink(
		callId: String, token: String, onUpdate: @escaping @MainActor (WatchReply) -> Void,
		onError: @escaping @MainActor (Error) -> Void
	) throws -> CallLink {
		try inner.openCallLink(callId: callId, token: token, onUpdate: onUpdate) { error in
			FileHandle.standardError.write(Data("Call link \(callId): \(error)\n".utf8))
			onError(error)
		}
	}

	func reportError(_ report: ErrorReport, token: String) async throws { try await inner.reportError(report, token: token) }

	func openConnections() -> Int { inner.openConnections() }
}

/** The app's backend, played by the runner: the Session token it gave, and each invite's grant. */
@MainActor
final class RunnerHandlers: OnjossHandlers {
	let sessionToken: String
	var grant: String?

	init(sessionToken: String) { self.sessionToken = sessionToken }

	func getSessionToken() async throws -> String { sessionToken }

	func authorizeCall(callee: String, context: String?) async throws -> String {
		guard let grant else { throw DriverError("invite without a grant") }
		return grant
	}
}

struct DriverError: Error, CustomStringConvertible {
	let description: String
	init(_ description: String) { self.description = description }
}
