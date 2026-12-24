import XCTest
@testable import MomentsCore

final class WholeReadDatesTests: XCTestCase {
    private func at(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: seconds) }

    func testEverySpaceCountsFromItsFirstWholeRead() {
        var dates = WholeReadDates<String, String>()
        XCTAssertNil(dates.readAt(running: ["private"]), "not heard from yet")
        dates.note("private", wanted: ["shared", "circle"], read: ["shared"], now: at(10))
        XCTAssertNil(dates.readAt(running: ["private"]))
        dates.note("private", wanted: ["shared", "circle"], read: ["shared", "circle"], now: at(20))
        XCTAssertEqual(dates.readAt(running: ["private"]), at(10))
        dates.note("private", wanted: ["shared", "circle"], read: ["shared", "circle"], now: at(30))
        XCTAssertEqual(dates.readAt(running: ["private"]), at(10), "told again, not read again")

        dates.note("private", wanted: ["shared", "circle", "new"], read: ["shared", "circle"], now: at(40))
        XCTAssertNil(dates.readAt(running: ["private"]), "a circle joined since")
        dates.note("private", wanted: ["shared", "circle", "new"], read: ["shared", "circle", "new"], now: at(50))
        XCTAssertEqual(dates.readAt(running: ["private"]), at(10))
    }

    func testAnEngineThatStartedOverReadsAgain() {
        var dates = WholeReadDates<String, String>()
        dates.note("private", wanted: ["shared"], read: ["shared"], now: at(10))
        dates.note("private", wanted: ["shared"], read: [], now: at(20))
        XCTAssertNil(dates.readAt(running: ["private"]))
        dates.note("private", wanted: ["shared"], read: ["shared"], now: at(30))
        XCTAssertEqual(dates.readAt(running: ["private"]), at(30))
        dates.keep([])
        XCTAssertNil(dates.readAt(running: ["private"]))
    }

    /// The last circle was left: nothing can still bring what is missing.
    func testAnEngineWithNothingSharedHasNothingToRead() {
        var dates = WholeReadDates<String, String>()
        dates.note("private", wanted: [], read: [], now: at(10))
        dates.note("private", wanted: [], read: [], now: at(20))
        XCTAssertEqual(dates.readAt(running: ["private"]), at(10))
        XCTAssertNil(dates.readAt(running: ["private", "shared"]))
        dates.note("shared", wanted: ["circle"], read: ["circle"], now: at(30))
        XCTAssertEqual(dates.readAt(running: ["private", "shared"]), at(10))
        XCTAssertNil(dates.readAt(running: []))
    }
}
