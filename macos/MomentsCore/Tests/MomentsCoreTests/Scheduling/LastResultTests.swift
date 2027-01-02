import XCTest
@testable import MomentsCore

final class LastResultTests: XCTestCase {
    func testRunsOnlyWhenTheInputChanged() {
        let kept = LastResult<[String: Int], Int>()
        func sum(_ input: [String: Int]) -> Int { kept.value(for: input) { $0.values.reduce(0, +) } }

        XCTAssertEqual(sum(["a": 1]), 1)
        XCTAssertEqual(sum(["a": 1]), 1)
        XCTAssertEqual(kept.runCount, 1)
        XCTAssertEqual(sum(["a": 1, "b": 2]), 3)
        XCTAssertEqual(kept.runCount, 2)
        // Only the last one is kept.
        XCTAssertEqual(sum(["a": 1]), 1)
        XCTAssertEqual(kept.runCount, 3)
    }

    func testTakesOverAResultFromElsewhere() {
        let kept = LastResult<Int, String>()
        kept.keep("one", for: 1)
        XCTAssertEqual(kept.value(for: 1) { _ in "calculated" }, "one")
        XCTAssertEqual(kept.runCount, 0)
        XCTAssertEqual(kept.value(for: 2) { _ in "calculated" }, "calculated")
        XCTAssertEqual(kept.runCount, 1)
    }
}
