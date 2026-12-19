import Foundation
import XCTest
@testable import MomentsCore

final class PeopleScanLogTests: XCTestCase {
    func testLinesHoldOnlyCountsAndFixedReasons() {
        XCTAssertEqual(PeopleScanLogEvent.scanStarted(pending: 4324).line, "people scan-started pending=4324")
        XCTAssertEqual(
            PeopleScanLogEvent.scanProgress(scanned: 200, total: 4324, faces: 57, skipped: 3).line,
            "people scan-progress scanned=200 total=4324 faces=57 skipped=3"
        )
        XCTAssertEqual(
            PeopleScanLogEvent.scanPaused(reason: .lowPowerMode, scanned: 400, total: 4324).line,
            "people scan-paused reason=low-power-mode scanned=400 total=4324"
        )
        XCTAssertEqual(PeopleScanLogEvent.scanResumed(scanned: 400, total: 4324).line, "people scan-resumed scanned=400 total=4324")
        XCTAssertEqual(
            PeopleScanLogEvent.scanFinished(scanned: 4324, total: 4324, faces: 1210, skipped: 18, seconds: 812).line,
            "people scan-finished scanned=4324 total=4324 faces=1210 skipped=18 seconds=812"
        )
        XCTAssertEqual(PeopleScanLogEvent.scanStopped(scanned: 12, total: 40).line, "people scan-stopped scanned=12 total=40")
        XCTAssertEqual(PeopleScanLogEvent.groupingWaits(reason: .hotMac).line, "people grouping-waits reason=hot-mac")
        XCTAssertEqual(PeopleScanLogEvent.groupingStarted(faces: 1210).line, "people grouping-started faces=1210")
        XCTAssertEqual(
            PeopleScanLogEvent.groupingFinished(faces: 1210, groups: 41, shownGroups: 9, namedPeople: 2, seconds: 4).line,
            "people grouping-finished faces=1210 groups=41 shown-groups=9 named-people=2 seconds=4"
        )
    }

    func testPauseReasonNamesLowPowerModeFirst() {
        XCTAssertEqual(PeopleScanLogEvent.pauseReason(lowPowerMode: true, hotMac: true), .lowPowerMode)
        XCTAssertEqual(PeopleScanLogEvent.pauseReason(lowPowerMode: false, hotMac: true), .hotMac)
        XCTAssertEqual(PeopleScanLogEvent.pauseReason(lowPowerMode: false, hotMac: false), .other)
    }

    func testThrottleLogsEvery200PhotosOrEvery30Seconds() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        var throttle = PeopleScanLogThrottle(start: start)
        let fast: [Int] = (1...1000).filter { throttle.shouldLog(scanned: $0, now: start.addingTimeInterval(Double($0) * 0.01)) }
        XCTAssertEqual(fast, [200, 400, 600, 800, 1000], "a fast scan logs once per 200 photos")

        var slow = PeopleScanLogThrottle(start: start)
        XCTAssertFalse(slow.shouldLog(scanned: 1, now: start.addingTimeInterval(10)))
        XCTAssertTrue(slow.shouldLog(scanned: 2, now: start.addingTimeInterval(30)), "a slow scan logs at least every 30 seconds")
        XCTAssertFalse(slow.shouldLog(scanned: 3, now: start.addingTimeInterval(45)))
        XCTAssertFalse(slow.shouldLog(scanned: 2, now: start.addingTimeInterval(90)), "no line when nothing more was scanned")
        XCTAssertTrue(slow.shouldLog(scanned: 3, now: start.addingTimeInterval(90)))
    }
}
