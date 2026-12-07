import XCTest
import MomentsCore

final class ScanRetryTests: XCTestCase {
    func testAFailedPhotoIsTriedThreeTimesInAll() {
        XCTAssertEqual(ScanRetry.maximumTries, 3)
        XCTAssertEqual(ScanRetry.failuresToKeep(after: 0), 1, "the first failure: try again")
        XCTAssertEqual(ScanRetry.failuresToKeep(after: 1), 2, "the second failure: try once more")
        XCTAssertNil(ScanRetry.failuresToKeep(after: 2), "the third failure: recorded as scanned")
    }

    func testAnOddStoredCountNeverMeansMoreTries() {
        XCTAssertNil(ScanRetry.failuresToKeep(after: 7))
        XCTAssertEqual(ScanRetry.failuresToKeep(after: -4), 1)
    }
}
