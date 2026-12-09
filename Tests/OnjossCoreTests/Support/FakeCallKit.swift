@testable import OnjossCore

/** CallKit and the audio session as a log of what the SDK asked; tests answer `reportIncoming` by hand or at once. */
@MainActor
final class FakeCallKit: CallKit {
	var actions: [String] = []
	var events: CallKitEvents?
	var routeOptions = [
		AudioRouteOption(route: .earpiece, name: "iPhone", selected: true),
		AudioRouteOption(route: .speaker, name: "Speaker", selected: false),
	]
	var setupFails: Error?
	var routesFail: Error?
	var routesGate: Deferred<Bool>?
	/** CallKit's answer to each `reportIncoming`: nil accepts it. */
	var refuseIncoming: Error?
	/** Holds each `reportIncoming` completion until the test calls it. */
	var holdCompletions = false
	var completions: [@MainActor () -> Void] = []

	func setup(_ events: CallKitEvents) async throws {
		self.events = events
		actions.append("setup")
		if let setupFails { throw setupFails }
	}

	func reportIncoming(_ uuid: String, handle: String, name: String, completion: @escaping @MainActor (Error?) -> Void) {
		actions.append("incoming \(handle) \(name)")
		let refusal = refuseIncoming
		if holdCompletions {
			completions.append { completion(refusal) }
		} else {
			completion(refusal)
		}
	}

	func startOutgoing(_ uuid: String, handle: String, name: String) { actions.append("outgoing \(handle) \(name)") }

	func reportConnected(_ uuid: String) { actions.append("connected") }

	func answer(_ uuid: String) { actions.append("answer") }

	func setMuted(_ uuid: String, _ muted: Bool) { actions.append("muted \(muted)") }

	func setHeld(_ uuid: String, _ held: Bool) { actions.append("held \(held)") }

	func end(_ uuid: String) { actions.append("end") }

	func reportEnded(_ uuid: String, _ reason: CallKitEnd) { actions.append("ended \(reason)") }

	func routes() async throws -> [AudioRouteOption] {
		if let routesGate { _ = try await routesGate.value() }
		if let routesFail { throw routesFail }
		return routeOptions
	}

	func setRoute(_ option: AudioRouteOption) async throws {
		actions.append("route \(option.route)")
		routeOptions = routeOptions.map {
			AudioRouteOption(route: $0.route, name: $0.name, selected: $0.route == option.route)
		}
	}

	func take() -> [String] {
		defer { actions.removeAll() }
		return actions
	}
}
