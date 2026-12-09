import Foundation
@testable import OnjossCore

/** Ms since the epoch at a test's start: a plausible wall clock. */
let epoch: Int64 = 1_800_000_000_000

/**
 * Virtual time on the main actor: `sleep` waits until `advance` passes its deadline. Every task of the SDK runs on
 * the main actor, so yielding lets them all run before time moves on.
 */
@MainActor
final class TestClock: Clock {
	private(set) var time: Int64
	private var next = 0
	private var sleepers: [(id: Int, at: Int64, continuation: CheckedContinuation<Void, Error>)] = []
	private var cancelled = Set<Int>()

	init(time: Int64 = epoch) { self.time = time }

	func now() -> Int64 { time }

	func sleep(ms: Int64) async throws {
		try Task.checkCancellation()
		next += 1
		let id = next
		let at = time + max(0, ms)
		try await withTaskCancellationHandler {
			try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
				if cancelled.remove(id) != nil {
					continuation.resume(throwing: CancellationError())
					return
				}
				sleepers.append((id, at, continuation))
			}
		} onCancel: { [weak self] in
			Task { @MainActor in self?.cancel(id) }
		}
	}

	private func cancel(_ id: Int) {
		guard let index = sleepers.firstIndex(where: { $0.id == id }) else {
			cancelled.insert(id)
			return
		}
		sleepers.remove(at: index).continuation.resume(throwing: CancellationError())
	}

	/** Timers waiting right now. */
	var pending: Int { sleepers.count }

	/** Lets every task that can run, run. */
	func settle() async {
		for _ in 0..<200 { await Task.yield() }
	}

	/** Moves time on by `ms`, waking each sleeper at its deadline in order. */
	func advance(_ ms: Int64 = 1_000) async {
		let target = time + ms
		await settle()
		while let index = sleepers.indices.filter({ sleepers[$0].at <= target }).min(by: {
			(sleepers[$0].at, sleepers[$0].id) < (sleepers[$1].at, sleepers[$1].id)
		}) {
			let sleeper = sleepers.remove(at: index)
			time = max(time, sleeper.at)
			sleeper.continuation.resume()
			await settle()
		}
		time = target
		await settle()
	}
}
