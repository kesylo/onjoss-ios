import Foundation

/**
 * A failure Convex reported: `data` is a `ConvexError`'s data (a refusal with its code), `message` the text of any
 * other failure. The Call link opener reports these too.
 */
public struct ConvexFailure: Error, CustomStringConvertible {
	public let message: String
	public let data: JSON?

	public init(_ message: String, data: JSON? = nil) {
		self.message = message
		self.data = data
	}

	public var description: String { message }
}

/**
 * One subscription to `calls.watch` for one Call link (ADR 0008): convex-swift on iOS. It hands over each value as
 * JSON and each failure as it came; the transport reads both.
 */
@MainActor
public protocol CallLinkOpener: AnyObject {
	func open(
		callId: String, token: String, onValue: @escaping @MainActor (JSON) -> Void,
		onError: @escaping @MainActor (Error) -> Void
	) -> CallLink
}

/** A `ConvexError`'s data, as Onjoss refuses (`fail()`, ADR 0011). */
private struct Refusal: Decodable {
	let code: String?
	let retryAfter: Double?
}

/** What both token exchanges answer (ADR 0012). */
private struct TokenReply: Decodable {
	let token: String
	let expiresAt: Double
	let deviceId: String
	let deviceCredential: String?
}

/** A refused exchange: `{ error: { code } }`. */
private struct Refused: Decodable {
	let error: Refusal?
}

/** Convex's HTTP API reply. */
private struct ConvexReply: Decodable {
	let status: String
	let value: JSON?
	let errorMessage: String?
	let errorData: JSON?
}

/**
 * Convex ran a mutation into a write conflict too many times and committed nothing: many Calls admitted at once for
 * one Company share its concurrent Calls counter (C13). Retrying the same request is safe.
 */
private let writeConflict = "OptimisticConcurrencyControlFailure"
/** Five tries in about 3 s, spread at random so the phones that collided do not collide again. */
private let conflictRetries = 4
/** Convex refused the JWT before running anything, so retrying with a fresh one is safe. */
private let rejectedToken = "Unauthenticated|InvalidAuthHeader|Could not (?:verify|decode)|token (?:has )?expired"

/** Convex refusals become `OnjossError`; a JWT Convex rejects is `not_signed_in`; anything else passes on. */
public func refusal(_ error: Error) -> Error {
	guard let failure = error as? ConvexFailure else { return error }
	if let data = failure.data {
		let refused = (try? data.read(Refusal.self)) ?? Refusal(code: nil, retryAfter: nil)
		return OnjossError(ErrorCodes.of(refused.code), retryAfter: refused.retryAfter)
	}
	if failure.message.range(of: rejectedToken, options: [.regularExpression, .caseInsensitive]) != nil {
		return OnjossError("not_signed_in")
	}
	return error
}

/**
 * The real Transport (ADR 0008): token exchange and error reports over Onjoss's HTTP actions, every function over
 * Convex's HTTP API, and one subscription per open Call link, closed with it.
 */
@MainActor
public final class HttpTransport: Transport {
	private let convexUrl: String
	private let siteUrl: String
	private let linkOpener: CallLinkOpener
	private let sdk: () -> String
	private let session: URLSession
	private let clock: Clock
	private let random: () -> Double
	private var links = 0

	/**
	 * `convexUrl`: the deployment's API address (`https://api.onjoss.app`); `siteUrl`: its HTTP actions address (token
	 * exchange, errors). `sdk`, read at each request, is `Onjoss-Sdk`: `ios/<version>`, `swift/<version>` for the
	 * conformance driver, or the SDK that wraps this one, even when it names itself after `configure` (Flutter after an
	 * update).
	 */
	public init(
		convexUrl: String, siteUrl: String, linkOpener: CallLinkOpener,
		sdk: @escaping () -> String = { "ios/\(OnjossSdk.version)" }, session: URLSession = .shared, clock: Clock = SystemClock(),
		random: @escaping () -> Double = { Double.random(in: 0..<1) }
	) {
		self.convexUrl = convexUrl
		self.siteUrl = siteUrl
		self.linkOpener = linkOpener
		self.sdk = sdk
		self.session = session
		self.clock = clock
		self.random = random
	}

	private func post(_ url: String, _ body: JSON, token: String? = nil, onjoss: Bool) -> URLRequest {
		var request = URLRequest(url: URL(string: url)!)
		request.httpMethod = "POST"
		request.setValue("application/json", forHTTPHeaderField: "Content-Type")
		request.httpBody = Data(body.description.utf8)
		if onjoss {
			request.setValue(sdk(), forHTTPHeaderField: OnjossProtocol.sdkHeader)
			request.setValue(String(OnjossProtocol.version), forHTTPHeaderField: OnjossProtocol.protocolHeader)
		}
		if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
		return request
	}

	private func send(_ request: URLRequest) async throws -> (HTTPURLResponse, String) {
		let (data, response) = try await session.data(for: request)
		return (response as! HTTPURLResponse, String(decoding: data, as: UTF8.self))
	}

	private func exchange(_ path: String, _ body: JSON) async throws -> TokenGrant {
		let (response, text) = try await send(post("\(siteUrl)\(path)", body, onjoss: true))
		let reply = try? JSONDecoder().decode(TokenReply.self, from: Data(text.utf8))
		guard (200..<300).contains(response.statusCode), let reply else {
			let refused = try? JSONDecoder().decode(Refused.self, from: Data(text.utf8))
			throw OnjossError(ErrorCodes.of(refused?.error?.code))
		}
		return TokenGrant(
			token: reply.token,
			expiresAt: Int64(reply.expiresAt),
			deviceId: reply.deviceId,
			deviceCredential: reply.deviceCredential,
			deprecation: floorRaise(response.value(forHTTPHeaderField: OnjossProtocol.deprecationHeader))
		)
	}

	public func exchangeSession(_ sessionToken: String) async throws -> TokenGrant {
		try await exchange(OnjossProtocol.sessionPath, ["sessionToken": .string(sessionToken)])
	}

	public func exchangeDevice(_ device: DeviceCredential) async throws -> TokenGrant {
		try await exchange(
			OnjossProtocol.deviceTokenPath,
			["deviceId": .string(device.deviceId), "credential": .string(device.credential)])
	}

	/** One Convex call: its value, or a `ConvexFailure` (a refusal carries its data). */
	private func call(_ fn: SdkFunction, _ args: [String: JSON], token: String) async throws -> JSON {
		let body: JSON = ["path": .string(fn.path), "args": .object(args), "format": "json"]
		let kind = fn.isQuery ? "query" : "mutation"
		let (_, text) = try await send(post("\(convexUrl)/api/\(kind)", body, token: token, onjoss: false))
		guard let reply = try? JSONDecoder().decode(ConvexReply.self, from: Data(text.utf8)) else {
			throw ConvexFailure(text)
		}
		if reply.status == "success" { return reply.value ?? .null }
		throw ConvexFailure(reply.errorMessage ?? text, data: reply.errorData)
	}

	public func request(_ fn: SdkFunction, _ args: [String: JSON], token: String) async throws -> JSON {
		do {
			for attempt in 0..<conflictRetries {
				do {
					return try await call(fn, args, token: token)
				} catch let failure as ConvexFailure where failure.message.contains(writeConflict) {
					try await clock.sleep(ms: Int64(100 * pow(2, Double(attempt)) * (0.5 + random())))
				}
			}
			return try await call(fn, args, token: token)
		} catch {
			throw refusal(error)
		}
	}

	public func openCallLink(
		callId: String, token: String, onUpdate: @escaping @MainActor (WatchReply) -> Void,
		onError: @escaping @MainActor (Error) -> Void
	) throws -> CallLink {
		let link = linkOpener.open(
			callId: callId, token: token,
			onValue: { value in
				do {
					onUpdate(try value.read(WatchReply.self))
				} catch {
					onError(error)
				}
			},
			onError: { error in onError(refusal(error)) })
		links += 1
		var open = true
		return CallLink { [weak self] in
			guard open else { return }
			open = false
			self?.links -= 1
			link.close()
		}
	}

	public func reportError(_ report: ErrorReport, token: String) async throws {
		_ = try await send(
			post("\(siteUrl)\(OnjossProtocol.errorsPath)", try JSON(encoding: report), token: token, onjoss: true))
	}

	public func openConnections() -> Int { links }
}

/**
 * A Call link that reads `calls.watch` over HTTP every `intervalMs` until closed, each change handed on: for an app
 * built with CocoaPods, where convex-swift is not published (ADR 0052). Elsewhere the link is a convex-swift
 * subscription. Either way it lives only for a Call's setup and ICE restart (ADR 0008).
 */
@MainActor
public final class PollingLink: CallLinkOpener {
	private let intervalMs: Int64
	private let clock: Clock
	/** The transport, read when a link opens: it is built after its link opener. */
	private let reader: () -> Transport

	public init(intervalMs: Int64, clock: Clock = SystemClock(), reader: @escaping () -> Transport) {
		self.intervalMs = intervalMs
		self.clock = clock
		self.reader = reader
	}

	public func open(
		callId: String, token: String, onValue: @escaping @MainActor (JSON) -> Void,
		onError: @escaping @MainActor (Error) -> Void
	) -> CallLink {
		let task = Task { @MainActor [intervalMs, clock, reader] in
			var last: JSON?
			// Closing cancels the task: the next suspension ends the loop.
			repeat {
				let value: JSON
				do {
					value = try await reader().request(.watch, ["callId": .string(callId)], token: token)
				} catch {
					if Task.isCancelled { return }
					// A subscription that fails is over: the Call decides whether to reopen it.
					return onError(error)
				}
				if Task.isCancelled { return }
				if value != last { onValue(value) }
				last = value
			} while (try? await clock.sleep(ms: intervalMs)) != nil
		}
		return CallLink { task.cancel() }
	}
}
