import XCTest
@testable import OnjossCore

@MainActor
final class ReporterTests: XCTestCase {
	func testSendsEachKindOncePerCallAtMost5PerCallRedactedBestEffort() async {
		let world = World()
		let onjoss = world.onjoss
		let reporter = Reporter(transport: onjoss, peek: { "t" })
		XCTAssertFalse(reporter.report("Bad Kind", "ignored"))
		for kind in ["a", "b", "c", "d", "e", "f", "a"] { reporter.report(kind, "at 10.1.2.3", callId: "c1") }
		// It says whether the report left: a caller that remembers what it reported needs to know.
		XCTAssertTrue(reporter.report("a", "outside a Call"))
		XCTAssertFalse(reporter.report("a", "again outside"))
		await world.clock.settle()
		let sent = onjoss.reports.map(\.report)
		XCTAssertEqual(sent.count, 6)
		XCTAssertEqual(sent[0], ErrorReport(kind: "a", message: "at [ip]", callId: "c1"))
		XCTAssertEqual(sent.last, ErrorReport(kind: "a", message: "outside a Call"))
		let stack = "Error: boom\n    at signIn (index.js:10)\n" + String(repeating: "x", count: 3000)
		reporter.report("start_failed", "boom", step: "sign_in", stack: stack)
		reporter.report("bad_step", "boom", step: "Not A Step", stack: "")
		await world.clock.settle()
		let more = onjoss.reports.map(\.report)
		XCTAssertEqual(more[6].step, "sign_in")
		XCTAssertEqual(more[6].stack?.count, 2000)
		XCTAssertEqual(more[7], ErrorReport(kind: "bad_step", message: "boom"))
	}

	func testNeverSignsADeviceInRemembersOnlyTheLatestCallsAndLosesAReportItCannotSend() async {
		let world = World()
		let onjoss = world.onjoss
		XCTAssertFalse(Reporter(transport: onjoss, peek: { nil }).report("a", "signed out", callId: "c1"))
		let reporter = Reporter(transport: onjoss, peek: { "t" })
		for i in 0..<25 { reporter.report("a", "x", callId: "call-\(i)") }
		reporter.report("a", "x", callId: "call-0")
		await world.clock.settle()
		XCTAssertEqual(onjoss.reports.count, 26)
		let failing = Scripted(clock: world.clock)
		failing.reportFails = Boom("offline")
		XCTAssertTrue(Reporter(transport: failing, peek: { "t" }).report("z", "lost"))
		await world.clock.settle()
	}
}
