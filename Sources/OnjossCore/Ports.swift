import Foundation

/** What both token exchanges return (ADR 0012), plus the reply's `Onjoss-Deprecation` (`2@2027-03-01`). */
public struct TokenGrant: Equatable, Sendable {
	public let token: String
	public let expiresAt: Int64
	public let deviceId: String
	public let deviceCredential: String?
	public let deprecation: String?

	public init(
		token: String, expiresAt: Int64, deviceId: String, deviceCredential: String? = nil, deprecation: String? = nil
	) {
		self.token = token
		self.expiresAt = expiresAt
		self.deviceId = deviceId
		self.deviceCredential = deviceCredential
		self.deprecation = deprecation
	}
}

public struct DeviceCredential: Equatable, Sendable {
	public let deviceId: String
	public let credential: String

	public init(deviceId: String, credential: String) {
		self.deviceId = deviceId
		self.credential = credential
	}
}

/**
 * What the SDK keeps in the Keychain: the Device credential, the Device JWT until it expires, and short notes on what
 * this Device already told Onjoss, so a launch or a push wake costs Onjoss nothing it already has (ADR 0008).
 */
public struct StoredDevice: Codable, Equatable, Sendable {
	public var deviceId: String
	public var credential: String
	public var token: String?
	public var expiresAt: Int64?
	public var notes: [String: String]

	public init(
		deviceId: String, credential: String, token: String? = nil, expiresAt: Int64? = nil, notes: [String: String] = [:]
	) {
		self.deviceId = deviceId
		self.credential = credential
		self.token = token
		self.expiresAt = expiresAt
		self.notes = notes
	}
}

/** An open Call link: one subscription to `calls.watch` (ADR 0008). */
public struct CallLink {
	public let close: () -> Void

	public init(close: @escaping () -> Void) { self.close = close }
}

/** An SDK error for Onjoss's Sentry (`POST /v1/errors`, ADR 0011). */
public struct ErrorReport: Codable, Equatable, Sendable {
	public let kind: String
	public let message: String
	public let callId: String?
	public let step: String?
	public let stack: String?

	public init(kind: String, message: String, callId: String? = nil, step: String? = nil, stack: String? = nil) {
		self.kind = kind
		self.message = message
		self.callId = callId
		self.step = step
		self.stack = stack
	}
}

/** How the SDK reaches Onjoss (ADR 0008): HTTP for everything, one Convex subscription per open Call link. */
@MainActor
public protocol Transport: AnyObject {
	func exchangeSession(_ sessionToken: String) async throws -> TokenGrant

	func exchangeDevice(_ device: DeviceCredential) async throws -> TokenGrant

	/** A Convex function with the Device JWT; its result as JSON. Refusals throw `OnjossError`. */
	func request(_ fn: SdkFunction, _ args: [String: JSON], token: String) async throws -> JSON

	/** `onUpdate` and `onError` run on the main actor. */
	func openCallLink(
		callId: String, token: String, onUpdate: @escaping @MainActor (WatchReply) -> Void,
		onError: @escaping @MainActor (Error) -> Void
	) throws -> CallLink

	func reportError(_ report: ErrorReport, token: String) async throws

	/** Convex connections open right now (CONN Flows). */
	func openConnections() -> Int
}

/** The Keychain (or a test's memory) for the Device credential. */
@MainActor
public protocol CredentialStore: AnyObject {
	func load() async throws -> StoredDevice?

	func save(_ device: StoredDevice) async throws

	func clear() async throws
}

public enum ConnectionState: Sendable {
	case connecting, connected, disconnected, failed, closed
}

public enum MediaPath: String, Sendable {
	case direct, relay
}

/** One reading of the selected candidate pair: relayed if either side is a relay (docs/calls-plan.md). */
public struct MediaSample: Equatable, Sendable {
	public let path: MediaPath?
	public let relayBytes: Int64
	public let rttMs: Double?
	/** Fraction of packets lost, 0 to 1. */
	public let packetLoss: Double?
	public let jitterMs: Double?

	public init(
		path: MediaPath?, relayBytes: Int64 = 0, rttMs: Double? = nil, packetLoss: Double? = nil, jitterMs: Double? = nil
	) {
		self.path = path
		self.relayBytes = relayBytes
		self.rttMs = rttMs
		self.packetLoss = packetLoss
		self.jitterMs = jitterMs
	}
}

/**
 * One WebRTC peer connection with the microphone attached and the negotiated `control` data channel (id 0). Candidates
 * travel as the JSON of `RTCIceCandidate.toJSON()`. Listeners run on the main actor.
 */
@MainActor
public protocol PeerConnection: AnyObject {
	func createOffer() async throws -> String

	/** Sets the remote offer, creates and sets the answer; returns its SDP. */
	func acceptOffer(_ sdp: String) async throws -> String

	func acceptAnswer(_ sdp: String) async throws

	func addCandidate(_ candidate: String) async throws

	/** Each local candidate, then nil once gathering ends. */
	func onCandidate(_ listener: @escaping @MainActor (String?) -> Void)

	func onStateChange(_ listener: @escaping @MainActor (ConnectionState) -> Void)

	func sendControl(_ message: ControlMessage)

	func onControl(_ listener: @escaping @MainActor (ControlMessage) -> Void)

	func sample() async throws -> MediaSample

	func setMuted(_ muted: Bool)

	func close()
}

public enum LogLevel: String, Sendable {
	case warn, error
}

/** The media side: webrtc-sdk on iOS and in the conformance driver, a fake in tests. */
@MainActor
public protocol Platform: AnyObject {
	/** `audio: false`: no microphone, the data channel only (a Connection test's Relay check). */
	func createPeerConnection(_ ice: IceConfiguration, audio: Bool) throws -> PeerConnection

	/** Warnings for the app's developer (a Protocol raise): the unified log on iOS. */
	func log(_ level: LogLevel, _ message: String)
}

/** Time for the SDK: the wall clock in ms and waiting. Tests pass a virtual one. */
@MainActor
public protocol Clock: AnyObject {
	func now() -> Int64

	/** Throws `CancellationError` when its task is cancelled. */
	func sleep(ms: Int64) async throws
}

/** The real clock. */
@MainActor
public final class SystemClock: Clock {
	/** Built anywhere, as a default argument of nonisolated initializers. */
	nonisolated public init() {}

	public func now() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

	public func sleep(ms: Int64) async throws { try await Task.sleep(nanoseconds: UInt64(max(0, ms)) * 1_000_000) }
}
