import Foundation

public enum Role: String, Codable, Sendable {
	case caller, callee
}

public struct IceServer: Codable, Equatable, Sendable {
	public let urls: [String]
	public let username: String?
	public let credential: String?

	public init(urls: [String], username: String? = nil, credential: String? = nil) {
		self.urls = urls
		self.username = username
		self.credential = credential
	}
}

/** TURN and STUN for one Call (`ice`), given to bound participants once the Call is accepted. */
public struct IceConfiguration: Codable, Equatable, Sendable {
	public let iceTransportPolicy: String
	public let iceServers: [IceServer]
	public let expiresAt: Double

	public init(iceTransportPolicy: String, iceServers: [IceServer], expiresAt: Double) {
		self.iceTransportPolicy = iceTransportPolicy
		self.iceServers = iceServers
		self.expiresAt = expiresAt
	}
}

/** What `invite`, `accept`, `decline`, `cancel`, `end`, `report` and `current` answer. */
public struct CallReply: Codable, Equatable, Sendable {
	public let callId: String
	public let role: Role
	public let state: CallState
	public let endReason: EndReason?
	public let peerEndUserId: String
	public let ice: IceConfiguration?

	public init(
		callId: String, role: Role, state: CallState, endReason: EndReason? = nil, peerEndUserId: String,
		ice: IceConfiguration? = nil
	) {
		self.callId = callId
		self.role = role
		self.state = state
		self.endReason = endReason
		self.peerEndUserId = peerEndUserId
		self.ice = ice
	}
}

/** One signal of a negotiation. `generation` is a whole number: Convex writes it as a float (`2.0`). */
public struct Signal: Codable, Equatable, Sendable {
	public let id: String
	public let kind: SignalKind
	public let generation: Int
	public let sdp: String?
	public let candidates: [String]?

	public init(id: String, kind: SignalKind, generation: Int, sdp: String? = nil, candidates: [String]? = nil) {
		self.id = id
		self.kind = kind
		self.generation = generation
		self.sdp = sdp
		self.candidates = candidates
	}
}

/** What the Call link (`watch`) shows: the Call, and the signals of its current negotiation. */
public struct WatchReply: Codable, Equatable, Sendable {
	public let callId: String
	public let role: Role
	public let state: CallState
	public let endReason: EndReason?
	public let peerEndUserId: String
	public let ice: IceConfiguration?
	public let negotiation: Int
	public let signals: [Signal]

	public init(
		callId: String, role: Role, state: CallState, endReason: EndReason? = nil, peerEndUserId: String,
		ice: IceConfiguration? = nil, negotiation: Int, signals: [Signal]
	) {
		self.callId = callId
		self.role = role
		self.state = state
		self.endReason = endReason
		self.peerEndUserId = peerEndUserId
		self.ice = ice
		self.negotiation = negotiation
		self.signals = signals
	}

	public var call: CallReply {
		CallReply(callId: callId, role: role, state: state, endReason: endReason, peerEndUserId: peerEndUserId, ice: ice)
	}
}

/** A heartbeat's answer: go on, or end the Call with `reason`. */
struct HeartbeatReply: Decodable {
	let action: String
	let reason: EndReason?
}

public struct Quality: Codable, Equatable, Sendable {
	public let avg: Double
	public let p95: Double
}

/** Selected-pair metrics sent with each heartbeat and the end report (C08). */
public struct CallMetrics: Codable, Equatable, Sendable {
	public let directSeconds: Int64
	public let relaySeconds: Int64
	public let relayBytes: Int64
	public let rttMs: Quality?
	public let packetLoss: Quality?
	public let jitterMs: Quality?
}

/** A Connection test step's answer (C10). */
struct TestStepReply: Decodable {
	let proceed: Bool
	let ended: String?
}

struct TestStatusReply: Decodable {
	let ringing: Bool
	let answeredElsewhere: Bool
}

/** An Onjoss push (APNs VoIP or FCM data, `push.payload`). */
public struct PushPayload: Equatable, Sendable {
	public let callId: String
	public let kind: String
	public let callerEndUserId: String?
	public let callerName: String?
	public let callerAvatar: String?
	public let ringsUntil: Int64?
	public let connectionTest: Bool

	public init(
		callId: String, kind: String, callerEndUserId: String? = nil, callerName: String? = nil,
		callerAvatar: String? = nil, ringsUntil: Int64? = nil, connectionTest: Bool = false
	) {
		self.callId = callId
		self.kind = kind
		self.callerEndUserId = callerEndUserId
		self.callerName = callerName
		self.callerAvatar = callerAvatar
		self.ringsUntil = ringsUntil
		self.connectionTest = connectionTest
	}

	/** The flat string map a push carries. */
	public func encode() -> [String: String] {
		var data = [OnjossProtocol.pushMarker: OnjossProtocol.pushVersion, "callId": callId, "kind": kind]
		data["callerEndUserId"] = callerEndUserId
		data["callerName"] = callerName
		data["callerAvatar"] = callerAvatar
		data["ringsUntil"] = ringsUntil.map(String.init)
		if connectionTest { data["connectionTest"] = "1" }
		return data
	}

	/** The payload of an Onjoss push, or nil for another sender's message or a newer format. */
	public static func decode(_ data: [String: String]) -> PushPayload? {
		guard data[OnjossProtocol.pushMarker] == OnjossProtocol.pushVersion,
			let callId = data["callId"], !callId.isEmpty,
			let kind = data["kind"], kind == "ring" || kind == "stop"
		else { return nil }
		let until = data["ringsUntil"].flatMap(Double.init).flatMap { $0.isFinite ? Int64($0) : nil }
		return PushPayload(
			callId: callId,
			kind: kind,
			callerEndUserId: data["callerEndUserId"],
			callerName: data["callerName"],
			callerAvatar: data["callerAvatar"],
			ringsUntil: until,
			connectionTest: data["connectionTest"] == "1"
		)
	}
}

private func replacing(_ text: String, _ pattern: String, with template: String, caseInsensitive: Bool = false) -> String {
	let regex = try! NSRegularExpression(pattern: pattern, options: caseInsensitive ? [.caseInsensitive] : [])
	return regex.stringByReplacingMatches(
		in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
}

/** What an error report must never carry (ADR 0011): SDP, IP addresses, tokens. The backend redacts again. */
public func redact(_ message: String, max: Int = OnjossProtocol.errorMessageMaxLength) -> String {
	var text = replacing(message, "v=0[\\s\\S]*", with: "[sdp]")
	text = replacing(text, "\\b(?:\\d{1,3}\\.){3}\\d{1,3}\\b", with: "[ip]")
	text = replacing(
		text,
		"(?:[0-9a-f]{1,4}:){7}[0-9a-f]{1,4}|(?:[0-9a-f]{1,4}:)*[0-9a-f]{0,4}::(?:[0-9a-f]{1,4}(?::[0-9a-f]{1,4})*)?",
		with: "[ip]", caseInsensitive: true)
	text = replacing(
		text, "\\b(?:eyJ[\\w-]+\\.[\\w-]+\\.[\\w-]+|odc_[\\w-]+|onjoss_sk\\.[\\w.-]+|Bearer\\s+[\\w.~+/=-]+)",
		with: "[secret]")
	return prefix(text, utf16: max)
}

/** At most `max` UTF-16 units, as the backend counts them, never splitting a character. */
func prefix(_ text: String, utf16 max: Int) -> String {
	var count = 0
	var end = text.startIndex
	for index in text.indices {
		count += text[index].utf16.count
		if count > max { break }
		end = text.index(after: index)
	}
	return String(text[..<end])
}
