import ConvexMobile
import Foundation
import OnjossCore

/**
 * Hands each value and the failure of one subscription to the main actor, in the order they came (the main queue is
 * serial), and nothing once the link is closed.
 */
private final class Subscriber: QuerySubscriber, @unchecked Sendable {
	private let onValue: @MainActor (JSON) -> Void
	private let onError: @MainActor (Error) -> Void
	/** Read and written on the main queue only. */
	private var closed = false

	init(onValue: @escaping @MainActor (JSON) -> Void, onError: @escaping @MainActor (Error) -> Void) {
		self.onValue = onValue
		self.onError = onError
	}

	private func deliver(_ body: @escaping @MainActor () -> Void) {
		onMain { if !self.closed { body() } }
	}

	@MainActor func close() { closed = true }

	func onUpdate(value: String) {
		let parsed = Result { try JSON(parsing: value) }
		deliver { [onValue, onError] in
			switch parsed {
			case .success(let json): onValue(json)
			case .failure(let error): onError(error)
			}
		}
	}

	func failed(_ error: Error) {
		deliver { [onError] in onError(error) }
	}

	func onError(message: String, value: String?) {
		let failure = ConvexFailure(message, data: value.flatMap { try? JSON(parsing: $0) })
		deliver { [onError] in onError(failure) }
	}
}

/**
 * The Call link over convex-swift (ADR 0008): one Convex client and one `calls.watch` subscription per link, opened
 * for a Call's setup and ICE restart only, closed with it. Values and failures reach the transport as they came.
 */
@MainActor
public final class ConvexCallLink: CallLinkOpener {
	private let convexUrl: String

	public init(convexUrl: String) { self.convexUrl = convexUrl }

	public func open(
		callId: String, token: String, onValue: @escaping @MainActor (JSON) -> Void,
		onError: @escaping @MainActor (Error) -> Void
	) -> CallLink {
		let convexUrl = convexUrl
		// The subscriber hops to the main actor before calling either.
		let subscriber = Subscriber(onValue: onValue, onError: onError)
		let task = Task.detached {
			// Released when this task ends: the client closes its WebSocket.
			let client = MobileConvexClient(deploymentUrl: convexUrl, clientId: "onjoss-ios", webSocketStateSubscriber: nil)
			do {
				try await client.setAuth(token: token)
				let subscription = try await client.subscribe(
					name: SdkFunction.watch.path, args: ["callId": JSON.string(callId).description],
					subscriber: subscriber)
				defer { subscription.cancel() }
				// Open until closed: `close` cancels this task.
				while !Task.isCancelled { try await Task.sleep(nanoseconds: 3_600_000_000_000) }
			} catch is CancellationError {
				return
			} catch {
				if Task.isCancelled { return }
				subscriber.failed(error)
			}
		}
		return CallLink {
			subscriber.close()
			task.cancel()
		}
	}
}
