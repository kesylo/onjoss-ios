/** Only the latest Calls' caps are kept. */
private let maxTrackedCalls = 20

/**
 * SDK errors for Onjoss's Sentry (ADR 0011), never the Integrator's: at most 5 per Call, each kind once, redacted,
 * sent only while signed in, best effort. `report` says whether it sent: false when capped, repeated or signed out.
 */
@MainActor
final class Reporter {
	private let transport: Transport
	private let peek: () -> String?
	/** Keys in the order first seen, so the oldest is dropped. */
	private var order: [String] = []
	private var sent: [String: Set<String>] = [:]

	init(transport: Transport, peek: @escaping () -> String?) {
		self.transport = transport
		self.peek = peek
	}

	@discardableResult
	func report(_ kind: String, _ message: String, callId: String? = nil, step: String? = nil, stack: String? = nil)
		-> Bool
	{
		guard OnjossProtocol.isErrorKind(kind) else { return false }
		let key = callId ?? ""
		var kinds = sent[key] ?? []
		if kinds.contains(kind) || (callId != nil && kinds.count >= OnjossProtocol.errorReportsPerCall) { return false }
		guard let token = peek() else { return false }
		kinds.insert(kind)
		if sent[key] == nil { order.append(key) }
		sent[key] = kinds
		if order.count > maxTrackedCalls { sent[order.removeFirst()] = nil }
		let report = ErrorReport(
			kind: kind,
			message: redact(message),
			callId: callId,
			step: step.flatMap { OnjossProtocol.isErrorKind($0) ? $0 : nil },
			stack: stack.flatMap { $0.isEmpty ? nil : redact($0, max: OnjossProtocol.errorStackMaxLength) }
		)
		let transport = transport
		Task { try? await transport.reportError(report, token: token) }
		return true
	}
}
