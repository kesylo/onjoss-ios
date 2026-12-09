import Foundation

/**
 * The Onjoss Protocol as the Swift SDK speaks it (ADR 0048): written from the JSON export in
 * `packages/protocol/json/protocol.json` and checked against it by `ProtocolTests`.
 */
public enum OnjossProtocol {
	public static let version = 1
	public static let sdkHeader = "Onjoss-Sdk"
	public static let protocolHeader = "Onjoss-Protocol"
	public static let deprecationHeader = "Onjoss-Deprecation"
	public static let sessionPath = "/v1/session"
	public static let deviceTokenPath = "/v1/device-token"
	public static let errorsPath = "/v1/errors"
	public static let candidatesPerSignal = 64
	public static let errorReportsPerCall = 5
	public static let errorKindPattern = "^[a-z][a-z0-9_]{0,63}$"
	public static let errorMessageMaxLength = 500
	public static let errorStackMaxLength = 2000
	public static let relayCheckTimeoutMs: Int64 = 10_000
	/** The data an Onjoss push carries: `onjoss: "1"` (`push.marker`, `push.version`). */
	public static let pushMarker = "onjoss"
	public static let pushVersion = "1"

	static func isErrorKind(_ value: String) -> Bool {
		value.range(of: errorKindPattern, options: .regularExpression) != nil
	}
}

/** The Convex functions an SDK calls, by their key in the JSON export. */
public enum SdkFunction: String, CaseIterable, Sendable {
	case me, signOut, register, invite, accept, decline, cancel, end, report, heartbeat, signal, watch, current
	case testStep, testStatus, relayCheck

	public var key: String { rawValue }

	public var path: String {
		switch self {
		case .me: "v1/session:me"
		case .signOut: "v1/session:signOut"
		case .register: "v1/devices:register"
		case .invite: "v1/calls:invite"
		case .accept: "v1/calls:accept"
		case .decline: "v1/calls:decline"
		case .cancel: "v1/calls:cancel"
		case .end: "v1/calls:end"
		case .report: "v1/calls:report"
		case .heartbeat: "v1/calls:heartbeat"
		case .signal: "v1/calls:signal"
		case .watch: "v1/calls:watch"
		case .current: "v1/calls:current"
		case .testStep: "v1/connection_tests:step"
		case .testStatus: "v1/connection_tests:status"
		case .relayCheck: "v1/connection_tests:relayCheck"
		}
	}

	public var isQuery: Bool { [.me, .watch, .current, .testStatus, .relayCheck].contains(self) }
}

public enum CallState: String, Codable, CaseIterable, Sendable {
	case ringing, connecting, active, ended
}

public enum EndReason: String, Codable, CaseIterable, Sendable {
	case declined, cancelled, busy, unanswered
	case answeredElsewhere = "answered_elsewhere"
	case connectionFailed = "connection_failed"
	case remoteEnded = "remote_ended"
	case networkLost = "network_lost"
	case revoked
	case durationLimit = "duration_limit"
}

/** Messages on the data channel once media connects (ADR 0008). */
public enum ControlMessage: String, CaseIterable, Sendable {
	case hangup, mute, unmute, hold, unhold
}

public enum SignalKind: String, Codable, CaseIterable, Sendable {
	case offer, answer, candidates, endOfCandidates, restartRequest
}

/** Every refusal code (`errorCodes`): an `OnjossError` carries one of these. */
public enum ErrorCodes {
	public static let all = [
		"unknown", "invalid_argument", "not_found", "not_signed_in", "forbidden", "rate_limited",
		"confirmation_required", "sdk_unsupported", "email_unavailable", "push_unavailable",
		"webhooks_unavailable", "webhook_limit_reached", "webhook_url_taken", "signups_closed", "sole_owner",
		"owner_required", "already_member", "invitation_expired", "invitation_email_mismatch",
		"invalid_public_key", "key_limit_reached", "authorization_pending", "code_expired", "invalid_token",
		"token_expired", "grant_used", "device_revoked", "self_call", "quota_exceeded", "company_suspended",
		"in_call", "stale_negotiation", "connection_test_running", "no_devices", "payments_unavailable",
		"test_balance_full", "not_configured", "microphone_denied", "bluetooth_denied", "unreachable", "timeout",
	]

	/** A known code, else `unknown`. */
	public static func of(_ code: String?) -> String {
		guard let code, all.contains(code) else { return "unknown" }
		return code
	}
}

/** What this SDK reports (D08) and the step it was at, named as in every SDK (`errorReportKinds`, `errorReportSteps`). */
public enum ErrorReports {
	public static let kinds = [
		"audio_route_failed", "call_link_failed", "call_setup_check_failed", "call_setup_incomplete", "call_ui_failed",
		"connection_test_failed", "end_report_failed", "heartbeat_failed", "incoming_call_ui_failed",
		"native_answer_failed", "native_end_failed", "push_failed", "reconcile_failed", "register_failed",
		"relay_unreachable", "report_failed", "signal_failed", "start_failed", "stats_failed",
	]
	public static let steps = [
		"call_ui_setup", "sign_in", "register", "reconcile", "call_setup_check", "connection_test", "handle_push",
	]
}

/** A refusal from Onjoss or the SDK, with its Protocol code (`not_found`, `company_suspended`…). */
public struct OnjossError: Error, Equatable, CustomStringConvertible {
	public let code: String
	public let retryAfter: Double?

	public init(_ code: String, retryAfter: Double? = nil) {
		self.code = code
		self.retryAfter = retryAfter
	}

	public var description: String { "Onjoss refused: \(code)" }
}

extension Error {
	/** The Protocol code of an Onjoss refusal, else nil. */
	var onjossCode: String? { (self as? OnjossError)?.code }
}

private let fnvPrime: UInt64 = 0x100000001b3
private let fnvBases: [UInt64] = [0xcbf29ce484222325, 0x84222325cbf29ce4]

/**
 * The CallKit (and Telecom) UUID of a Call: two FNV-1a 64 hashes of its UTF-8 ID as an RFC 9562 version 8 UUID, the
 * same in every SDK (`callUuidVectors`).
 */
public func callUuid(_ callId: String) -> String {
	let hex = fnvBases.map { basis -> String in
		var hash = basis
		for byte in callId.utf8 { hash = (hash ^ UInt64(byte)) &* fnvPrime }
		let digits = String(hash, radix: 16)
		return String(repeating: "0", count: 16 - digits.count) + digits
	}.joined()
	let chars = Array(hex)
	func slice(_ from: Int, _ to: Int) -> String { String(chars[from..<to]) }
	let variant = String((Int(String(chars[16]), radix: 16)! & 0x3) | 0x8, radix: 16)
	return [slice(0, 8), slice(8, 12), "8" + slice(13, 16), variant + slice(17, 20), slice(20, 32)].joined(separator: "-")
}
