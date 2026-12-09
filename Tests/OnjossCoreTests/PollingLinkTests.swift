import XCTest
@testable import OnjossCore

@MainActor
final class PollingLinkTests: XCTestCase {
	func testHandsOnEachChangeOfTheCallUntilClosed() async throws {
		let world = World()
		let (alice, _) = try await world.ringing()
		let token = world.onjoss.sentOf(.invite)[0].token
		var values: [JSON] = []
		let callId = alice.call!.callId
		let link = PollingLink(intervalMs: 100, clock: world.clock) { world.onjoss }
			.open(callId: callId, token: token, onValue: { values.append($0) }, onError: { XCTFail("\($0)") })
		await world.settle(350)
		XCTAssertEqual(values.count, 1)
		world.onjoss.call(callId).signals.append((from: "x", signal: ["generation": .number(Double(world.onjoss.call(callId).negotiation))]))
		await world.settle(100)
		XCTAssertEqual(values.count, 2)
		world.onjoss.call(callId).signals.append((from: "x", signal: ["generation": .number(Double(world.onjoss.call(callId).negotiation))]))
		link.close()
		await world.settle(500)
		XCTAssertEqual(values.count, 2)
	}

	func testReportsAFailedReadOnceAndStops() async {
		let world = World()
		var errors: [Error] = []
		_ = PollingLink(intervalMs: 100, clock: world.clock) { world.onjoss }
			.open(callId: "nope", token: "bad-token", onValue: { XCTFail("\($0)") }, onError: { errors.append($0) })
		await world.settle(1_000)
		XCTAssertEqual(errors.map(\.onjossCode), ["not_signed_in"])
	}

	func testStopsWhenClosedWhileAReadIsOnItsWay() async throws {
		let world = World()
		let (alice, _) = try await world.ringing()
		let token = world.onjoss.sentOf(.invite)[0].token
		var seen = 0
		world.onjoss.onRequest[.watch] = { [clock = world.clock] _ in
			try await clock.sleep(ms: 50)
			return nil
		}
		let link = PollingLink(intervalMs: 100, clock: world.clock) { world.onjoss }
			.open(callId: alice.call!.callId, token: token, onValue: { _ in seen += 1 }, onError: { _ in seen += 1 })
		await world.settle(10)
		link.close()
		await world.settle(500)
		XCTAssertEqual(seen, 0)
	}
}
