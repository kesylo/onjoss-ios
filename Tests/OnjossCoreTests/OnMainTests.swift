import XCTest
@testable import OnjossCore

final class OnMainTests: XCTestCase {
	func testRunsOnTheMainActorInTheOrderOtherThreadsCalled() {
		let done = expectation(description: "both ran")
		nonisolated(unsafe) var order: [Int] = []
		DispatchQueue.global().async {
			onMain { order.append(1) }
			onMain {
				order.append(2)
				done.fulfill()
			}
		}
		wait(for: [done], timeout: 5)
		XCTAssertEqual(order, [1, 2])
	}
}
