import XCTest
@testable import OnjossCore

/** Exchanges scripted per test; requests recorded. */
@MainActor
private final class Exchanges: Transport {
	private let clock: Clock
	var requests: [SdkFunction] = []
	var devices: [DeviceCredential] = []
	var sessions = 0
	private static var tokens = 0
	lazy var onSession: () async throws -> TokenGrant = { [unowned self] in grant("odc_1") }
	lazy var onDevice: (DeviceCredential) async throws -> TokenGrant = { [unowned self] _ in grant() }

	init(clock: Clock) { self.clock = clock }

	func grant(_ credential: String? = nil, deprecation: String? = nil) -> TokenGrant {
		Self.tokens += 1
		return TokenGrant(
			token: "jwt-\(Self.tokens)", expiresAt: clock.now() + 15 * 60_000, deviceId: "d1", deviceCredential: credential,
			deprecation: deprecation)
	}

	func exchangeSession(_ sessionToken: String) async throws -> TokenGrant {
		sessions += 1
		return try await onSession()
	}

	func exchangeDevice(_ device: DeviceCredential) async throws -> TokenGrant {
		devices.append(device)
		return try await onDevice(device)
	}

	func request(_ fn: SdkFunction, _ args: [String: JSON], token: String) async throws -> JSON {
		requests.append(fn)
		return .null
	}

	func openCallLink(
		callId: String, token: String, onUpdate: @escaping @MainActor (WatchReply) -> Void,
		onError: @escaping @MainActor (Error) -> Void
	) throws -> CallLink { fatalError("unused") }

	func reportError(_ report: ErrorReport, token: String) async throws { fatalError("unused") }

	func openConnections() -> Int { 0 }
}

@MainActor
private final class Setup {
	let clock: TestClock
	let store: MemoryStore
	let transport: Exchanges
	var logs: [String] = []
	var sessionTokens = 0
	var newDevices = 0
	private(set) var auth: Auth!

	init(_ clock: TestClock, store: MemoryStore? = nil, sdk: String? = nil) {
		self.clock = clock
		self.store = store ?? MemoryStore()
		transport = Exchanges(clock: clock)
		auth = Auth(
			transport: transport, store: self.store,
			getSessionToken: { [unowned self] in
				sessionTokens += 1
				return "session"
			},
			log: { [unowned self] _, message in logs.append(message) }, clock: clock, sdk: { sdk })
		auth.onNewDevice = { [unowned self] in newDevices += 1 }
	}
}


@MainActor
final class AuthTests: XCTestCase {
	let clock = TestClock()

	func testSignsInWithASessionTokenOnceThenRefreshesFromTheDeviceCredentialAlone() async throws {
		let s = Setup(clock)
		XCTAssertNil(s.auth.deviceId)
		let first = Task { try await s.auth.token() }
		let again = Task { try await s.auth.token() }
		let token = try await first.value
		let awaited1 = try await again.value
		XCTAssertEqual(awaited1, token)
		let awaited2 = try await s.auth.token()
		XCTAssertEqual(awaited2, token)
		XCTAssertEqual(s.sessionTokens, 1)
		XCTAssertEqual(s.store.device, StoredDevice(deviceId: "d1", credential: "odc_1", token: token, expiresAt: epoch + 15 * 60_000))
		XCTAssertEqual(s.auth.deviceId, "d1")
		XCTAssertEqual(s.newDevices, 1)
		await clock.advance(14 * 60_000 + 30_000)
		_ = try await s.auth.token()
		XCTAssertEqual(s.transport.devices.count, 1)
		XCTAssertEqual(s.sessionTokens, 1)
	}

	func testFallsBackToASessionTokenWhenTheCredentialIsRevokedWithoutTheOldNotes() async throws {
		let s = Setup(clock, store: MemoryStore(StoredDevice(deviceId: "d0", credential: "odc_old", notes: ["registered": "a"])))
		s.transport.onDevice = { _ in throw OnjossError("device_revoked") }
		_ = try await s.auth.token()
		XCTAssertEqual(s.sessionTokens, 1)
		XCTAssertEqual(s.store.device?.credential, "odc_1")
		let awaited3 = try await s.auth.recall("registered")
		XCTAssertNil(awaited3)
	}

	func testPassesOtherRefreshFailuresOn() async {
		let s = Setup(clock, store: MemoryStore(StoredDevice(deviceId: "d1", credential: "odc_old")))
		s.transport.onDevice = { _ in throw OnjossError("rate_limited") }
		let failed = await codeOf { _ = try await s.auth.token() }
		XCTAssertEqual(failed, "rate_limited")
		let forced = await codeOf { _ = try await s.auth.token(force: true) }
		XCTAssertEqual(forced, "rate_limited")
	}

	func testLogsAScheduledProtocolFloorRaiseOnce() async throws {
		let s = Setup(clock)
		s.transport.onSession = { s.transport.grant("odc_1", deprecation: "2@2027-03-01") }
		s.transport.onDevice = { _ in s.transport.grant(deprecation: "2@2027-03-01") }
		_ = try await s.auth.token()
		_ = try await s.auth.token(force: true)
		XCTAssertEqual(s.logs, ["Onjoss: this SDK's Protocol stops working at 2@2027-03-01. Update the SDK."])
	}

	func testReadsAFloorRaiseHeaderOnlyWhenWellFormed() {
		XCTAssertEqual(floorRaise(" 2@2027-03-01 "), "2@2027-03-01")
		XCTAssertNil(floorRaise("0@2027-03-01"))
		XCTAssertNil(floorRaise("2@tomorrow"))
		XCTAssertNil(floorRaise(nil))
	}

	func testForgetsTheJwtAndTheCredential() async throws {
		let s = Setup(clock)
		_ = try await s.auth.token()
		try await s.auth.forget()
		XCTAssertNil(s.auth.deviceId)
		XCTAssertNil(s.store.device)
	}

	func testARefreshStartedBeforeSignOutCannotSignTheDeviceBackInAndRevokesTheDeviceItMade() async throws {
		let s = Setup(clock)
		let release = Deferred<Bool>()
		s.transport.onSession = {
			_ = try await release.value()
			return s.transport.grant("odc_late")
		}
		let signingIn = Task { await codeOf { _ = try await s.auth.token() } }
		await clock.settle()
		try await s.auth.forget()
		release.complete(true)
		let failed = await signingIn.value
		XCTAssertEqual(failed, "not_signed_in")
		XCTAssertNil(s.store.device)
		XCTAssertNil(s.auth.peek())
		XCTAssertEqual(s.transport.requests, [.signOut])
	}

	func testACredentialRefreshStartedBeforeSignOutRevokesNothingNew() async throws {
		let s = Setup(clock, store: MemoryStore(StoredDevice(deviceId: "d1", credential: "odc_1")))
		let release = Deferred<Bool>()
		s.transport.onDevice = { _ in
			_ = try await release.value()
			return s.transport.grant()
		}
		let refreshing = Task { await codeOf { _ = try await s.auth.token() } }
		await clock.settle()
		try await s.auth.forget()
		release.complete(true)
		let failed = await refreshing.value
		XCTAssertNotNil(failed)
		XCTAssertEqual(s.transport.requests, [])
	}

	func testPeeksAtTheJwtOnlyWhileItIsValid() async throws {
		let s = Setup(clock)
		let token = try await s.auth.token()
		XCTAssertEqual(s.auth.peek(), token)
		await clock.advance(16 * 60_000)
		XCTAssertNil(s.auth.peek())
	}

	func testKeepsTheJwtWithTheCredentialTheNextLaunchExchangesNothingUntilItNearsExpiry() async throws {
		let first = Setup(clock)
		let token = try await first.auth.token()
		let next = Setup(clock, store: first.store)
		let awaited4 = try await next.auth.token()
		XCTAssertEqual(awaited4, token)
		XCTAssertEqual(next.auth.deviceId, "d1")
		XCTAssertEqual(next.auth.peek(), token)
		XCTAssertEqual(next.transport.devices.count + next.sessionTokens, 0)
		await clock.advance(13 * 60_000)
		let late = Setup(clock, store: first.store)
		let refreshed = try await late.auth.token()
		XCTAssertNotEqual(refreshed, token)
		XCTAssertEqual(late.transport.devices, [DeviceCredential(deviceId: "d1", credential: "odc_1")])
		XCTAssertEqual(first.store.device?.token, refreshed)
	}

	func testExchangesAJwtKeptByAnotherSdkOrVersionSoOnjossRecordsTheOneRunning() async throws {
		// A Flutter app signed in, then a native app with the same bundle ID found its Keychain item.
		let flutter = Setup(clock, sdk: "flutter/0.1.3")
		let kept = try await flutter.auth.token()
		XCTAssertEqual(flutter.store.device?.notes, ["sdk": "flutter/0.1.3"])
		let native = Setup(clock, store: flutter.store, sdk: "ios/0.1.2")
		let exchanged = try await native.auth.token()
		XCTAssertNotEqual(exchanged, kept)
		XCTAssertEqual(native.transport.devices, [DeviceCredential(deviceId: "d1", credential: "odc_1")])
		XCTAssertEqual(native.sessionTokens, 0)
		XCTAssertEqual(flutter.store.device?.token, exchanged)
		XCTAssertEqual(flutter.store.device?.notes, ["sdk": "ios/0.1.2"])
		// The same SDK's next launch reuses it; an update exchanges again, and so does a JWT kept without the note.
		let relaunch = Setup(clock, store: flutter.store, sdk: "ios/0.1.2")
		let reused = try await relaunch.auth.token()
		XCTAssertEqual(reused, exchanged)
		XCTAssertEqual(relaunch.transport.devices.count, 0)
		let updated = Setup(clock, store: flutter.store, sdk: "ios/0.1.3")
		_ = try await updated.auth.existing()
		XCTAssertEqual(updated.transport.devices.count, 1)
		let older = Setup(
			clock,
			store: MemoryStore(StoredDevice(deviceId: "d1", credential: "odc_1", token: "old", expiresAt: epoch + 15 * 60_000)),
			sdk: "ios/0.1.2")
		let awaited = try await older.auth.token()
		XCTAssertNotEqual(awaited, "old")
		XCTAssertEqual(older.store.device?.notes, ["sdk": "ios/0.1.2"])
	}

	func testExchangesAgainWhenOnjossRefusedTheKeptJwt() async throws {
		let first = Setup(clock)
		let kept = try await first.auth.token()
		let next = Setup(clock, store: first.store)
		let awaited5 = try await next.auth.token()
		XCTAssertEqual(awaited5, kept)
		let awaited6 = try await next.auth.token(force: true)
		XCTAssertNotEqual(awaited6, kept)
		XCTAssertEqual(next.transport.devices.count, 1)
		let cold = Setup(clock, store: first.store)
		_ = try await cold.auth.token(force: true)
		XCTAssertEqual(cold.transport.devices.count, 1)
	}

	func testSignsOutWithTheKeptJwtWithoutAnExchange() async throws {
		let first = Setup(clock)
		let kept = try await first.auth.token()
		let next = Setup(clock, store: first.store)
		let awaited7 = try await next.auth.existing()
		XCTAssertEqual(awaited7, kept)
		let awaited8 = try await next.auth.existing()
		XCTAssertEqual(awaited8, kept)
		XCTAssertEqual(next.transport.devices.count, 0)
	}

	func testExchangesAKeptJwtWhoseExpiryWasNotKeptAndForcesOneRefreshForTwoCallers() async throws {
		let s = Setup(clock, store: MemoryStore(StoredDevice(deviceId: "d1", credential: "odc_1", token: "old")))
		s.transport.onDevice = { _ in
			await Task.yield()
			return s.transport.grant()
		}
		let a = Task { try await s.auth.token(force: true) }
		let b = Task { try await s.auth.token(force: true) }
		let first = try await a.value
		let awaited9 = try await b.value
		XCTAssertEqual(awaited9, first)
		XCTAssertNotEqual(first, "old")
		XCTAssertEqual(s.transport.devices.count, 1)
		// Not forced either: a JWT without its expiry is not trusted.
		let next = Setup(clock, store: MemoryStore(StoredDevice(deviceId: "d1", credential: "odc_1", token: "old")))
		let awaited10 = try await next.auth.token()
		XCTAssertNotEqual(awaited10, "old")
	}

	func testForgetsOnceWhenAskedTwiceAtOnce() async throws {
		let s = Setup(clock)
		_ = try await s.auth.token()
		let cleared = Deferred<Bool>()
		s.store.beforeClear = { _ = try? await cleared.value() }
		let first = Task { try await s.auth.forget() }
		let second = Task { try await s.auth.forget() }
		await clock.settle()
		cleared.complete(true)
		try await first.value
		try await second.value
		XCTAssertNil(s.store.device)
		// A new sign-in after both is a new Device.
		s.store.beforeClear = nil
		_ = try await s.auth.token()
		XCTAssertEqual(s.sessionTokens, 2)
	}

	func testStillSignsInWhenTheRefreshedJwtCannotBeKept() async throws {
		let s = Setup(clock, store: MemoryStore(StoredDevice(deviceId: "d1", credential: "odc_1")))
		s.store.failSave = Boom("Keychain locked")
		_ = try await s.auth.token()
		XCTAssertEqual(s.store.saves, 1)
		XCTAssertEqual(s.transport.devices.count, 1)
	}

	func testReadsTheKeychainAgainAfterAnEmptyRead() async throws {
		let s = Setup(clock)
		let awaited11 = try await s.auth.existing()
		XCTAssertNil(awaited11)
		s.store.device = StoredDevice(deviceId: "d1", credential: "odc_1")
		let awaited12 = try await s.auth.existing()
		XCTAssertNotNil(awaited12)
		_ = try await s.auth.recall("registered")
		XCTAssertEqual(s.store.loads, 2)
	}

	func testNeverBringsBackADeviceThatIsBeingForgotten() async throws {
		let s = Setup(clock)
		_ = try await s.auth.token()
		let cleared = Deferred<Bool>()
		s.store.beforeClear = { _ = try? await cleared.value() }
		let forgetting = Task { try await s.auth.forget() }
		let noting = Task { try await s.auth.remember("registered", "a") }
		await clock.settle()
		s.store.beforeClear = nil
		cleared.complete(true)
		try await forgetting.value
		try await noting.value
		XCTAssertNil(s.store.device)
		let awaited13 = try await s.auth.recall("registered")
		XCTAssertNil(awaited13)
	}

	func testDoesNotTakeBackADeviceForgottenWhileTheStoreWasStillReadingIt() async throws {
		let first = Setup(clock)
		_ = try await first.auth.token()
		try await first.auth.remember("registered", "a")
		let next = Setup(clock, store: first.store)
		let answer = Deferred<Bool>()
		first.store.beforeLoad = { _ = try? await answer.value() }
		let recalling = Task { try await next.auth.recall("registered") }
		await clock.settle()
		first.store.beforeLoad = nil
		try await next.auth.forget()
		first.store.device = StoredDevice(deviceId: "d1", credential: "odc_1", notes: ["registered": "a"])
		answer.complete(true)
		let awaited14 = try await recalling.value
		XCTAssertNil(awaited14)
	}

	func testKeepsNotesWithTheDeviceAcrossLaunchesUntilItIsForgotten() async throws {
		let first = Setup(clock)
		let awaited15 = try await first.auth.recall("registered")
		XCTAssertNil(awaited15)
		try await first.auth.remember("registered", "a")
		XCTAssertNil(first.store.device)
		let token = try await first.auth.token()
		try await first.auth.remember("registered", "a")
		try await first.auth.remember("reported.x", "b")
		XCTAssertEqual(
			first.store.device,
			StoredDevice(
				deviceId: "d1", credential: "odc_1", token: token, expiresAt: epoch + 15 * 60_000,
				notes: ["registered": "a", "reported.x": "b"]))
		let saves = first.store.saves
		try await first.auth.remember("registered", "a")
		try await first.auth.remember("missing", nil)
		XCTAssertEqual(first.store.saves, saves)
		let next = Setup(clock, store: first.store)
		let awaited16 = try await next.auth.recall("registered")
		XCTAssertEqual(awaited16, "a")
		_ = try await next.auth.token(force: true)
		XCTAssertEqual(first.store.device?.notes, ["registered": "a", "reported.x": "b"])
		try await next.auth.remember("reported.x", nil)
		XCTAssertEqual(first.store.device?.notes, ["registered": "a"])
		try await next.auth.forget()
		XCTAssertNil(first.store.device)
		let awaited17 = try await next.auth.recall("registered")
		XCTAssertNil(awaited17)
	}

	func testAFailedClearStillForgetsTheDeviceInMemory() async throws {
		let s = Setup(clock)
		_ = try await s.auth.token()
		s.store.failClear = Boom("Keychain locked")
		let failed = await codeOf { try await s.auth.forget() }
		XCTAssertEqual(failed, "Error: Keychain locked")
		XCTAssertNil(s.auth.peek())
	}
}
