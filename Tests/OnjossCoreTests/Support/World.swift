@testable import OnjossCore

/** One test's Onjoss, media and phones, on the test's virtual clock. */
@MainActor
final class World {
	let clock = TestClock()
	lazy var onjoss = FakeOnjoss(clock: clock)
	let media = FakeMedia()
	var random = 0.5
	var timings = CallTimings()

	@MainActor
	final class Phone {
		let endUserId: String
		let store: MemoryStore
		let platform: FakeMedia.FakePlatform
		var grant: (String, String?) async throws -> String
		var sessions = 0
		private(set) var client: CallClient!
		private unowned let world: World
		private var delivered = 0

		init(_ world: World, _ endUserId: String, store: MemoryStore) {
			self.world = world
			self.endUserId = endUserId
			self.store = store
			platform = world.media.platform(endUserId)
			grant = { callee, _ in "grant:\(callee)" }
			client = CallClient(
				CallClientOptions(
					transport: world.onjoss, platform: platform, credentialStore: store,
					getSessionToken: { [weak self] in
						guard let self else { throw Boom("gone") }
						sessions += 1
						return "session:\(endUserId)"
					},
					authorizeCall: { [weak self] callee, context in
						guard let self else { throw Boom("gone") }
						return try await grant(callee, context)
					},
					timings: world.timings, random: { [weak world] in world?.random ?? 0.5 }, clock: world.clock))
		}

		var call: CallView? { client.state.call }
		var deviceId: String? { client.state.deviceId }

		/** Hands this phone the pushes Onjoss sent its Device since the last delivery. */
		func deliverPushes() async {
			let fresh = world.onjoss.pushes.dropFirst(delivered)
			delivered = world.onjoss.pushes.count
			for push in fresh where push.deviceId == deviceId { try? await client.handlePush(push.payload) }
			await world.clock.advance(10)
		}
	}

	/** Every phone of the test, kept as the app keeps its client. */
	private var phones: [Phone] = []

	func phone(_ endUserId: String, store: MemoryStore? = nil) -> Phone {
		let phone = Phone(self, endUserId, store: store ?? MemoryStore())
		phones.append(phone)
		return phone
	}

	/** Lets the phones work for `ms` of virtual time. */
	func settle(_ ms: Int64 = 1_000) async { await clock.advance(ms) }

	/** Alice and Bob signed in; Alice calls Bob, Bob's push rings him. */
	func ringing() async throws -> (Phone, Phone) {
		let alice = phone("alice")
		let bob = phone("bob")
		try await alice.client.signIn()
		try await bob.client.signIn()
		try await alice.client.call("bob")
		await bob.deliverPushes()
		return (alice, bob)
	}

	/** Alice and Bob in an active Call. */
	func active() async throws -> (Phone, Phone) {
		let (alice, bob) = try await ringing()
		try await bob.client.accept()
		await settle()
		return (alice, bob)
	}
}
