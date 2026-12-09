import Foundation

/**
 * One run per key at a time: whoever asks while it runs gets its outcome (a button tapped twice, a push delivered
 * twice, two screens signing in at once). On the main actor.
 */
@MainActor
final class Shared<Key: Hashable, Value: Sendable> {
	private final class Run {
		var waiters: [CheckedContinuation<Value, Error>] = []
	}

	private var running: [Key: Run] = [:]

	func run(_ key: Key, _ block: () async throws -> Value) async throws -> Value {
		if let run = running[key] {
			return try await withCheckedThrowingContinuation { run.waiters.append($0) }
		}
		let run = Run()
		running[key] = run
		let result: Result<Value, Error>
		do {
			result = .success(try await block())
		} catch {
			result = .failure(error)
		}
		// Forgotten meanwhile (`clear`), a newer run may hold the key.
		if running[key] === run { running[key] = nil }
		for waiter in run.waiters { waiter.resume(with: result) }
		return try result.get()
	}

	/** Later callers start afresh; runs already started still finish for their callers. */
	func clear() { running.removeAll() }
}

/** A one-shot value several tasks wait for (Kotlin's `CompletableDeferred`). */
@MainActor
final class Deferred<Value: Sendable> {
	private var result: Result<Value, Error>?
	private var waiters: [CheckedContinuation<Value, Error>] = []

	func complete(_ value: Value) { settle(.success(value)) }

	func fail(_ error: Error) { settle(.failure(error)) }

	private func settle(_ outcome: Result<Value, Error>) {
		guard result == nil else { return }
		result = outcome
		let waiting = waiters
		waiters = []
		for waiter in waiting { waiter.resume(with: outcome) }
	}

	func value() async throws -> Value {
		if let result { return try result.get() }
		return try await withCheckedThrowingContinuation { waiters.append($0) }
	}
}

/**
 * Runs `body` on the main actor from whichever thread iOS or WebRTC called on, in the order they called (the main
 * queue is serial).
 */
public func onMain(_ body: @escaping @MainActor () -> Void) {
	// Handed over whole to the main queue: no other thread touches it after this.
	nonisolated(unsafe) let run = body
	DispatchQueue.main.async { MainActor.assumeIsolated { run() } }
}
