import XCTest
@testable import Moments

final class SharingSyncProgressTests: XCTestCase {
    func testSingleItemAndIdleStayHidden() {
        var progress = SharingSyncBatchProgress()
        XCTAssertNil(progress.fraction)
        XCTAssertEqual(progress.update(isSyncing: false, pendingCount: 5, blocked: false), .none)
        XCTAssertNil(progress.fraction)
        XCTAssertEqual(progress.update(isSyncing: true, pendingCount: 1, blocked: false), .none)
        XCTAssertNil(progress.fraction)
        XCTAssertEqual(progress.update(isSyncing: false, pendingCount: 0, blocked: false), .none)
        XCTAssertNil(progress.fraction)
    }

    func testMultiItemSyncAdvancesSmoothlyAndHoldsBeforeFadeOut() {
        var progress = SharingSyncBatchProgress()

        XCTAssertEqual(progress.update(isSyncing: true, pendingCount: 10, blocked: false), .none)
        XCTAssertEqual(progress.fraction, 0.0)

        XCTAssertEqual(progress.update(isSyncing: true, pendingCount: 4, blocked: false), .none)
        XCTAssertEqual(progress.fraction ?? -1, 0.6, accuracy: 0.0001)

        XCTAssertEqual(progress.update(isSyncing: true, pendingCount: 1, blocked: false), .none)
        XCTAssertEqual(progress.fraction ?? -1, 0.9, accuracy: 0.0001)

        XCTAssertEqual(progress.update(isSyncing: false, pendingCount: 0, blocked: false), .holdThenFadeOut)
        XCTAssertEqual(progress.fraction, 1.0)
        // Repeated idle notifications during the hold do not reschedule fade-out.
        XCTAssertEqual(progress.update(isSyncing: false, pendingCount: 0, blocked: false), .none)
        XCTAssertEqual(progress.fraction, 1.0)

        progress.finishFadeOut()
        XCTAssertNil(progress.fraction)
    }

    func testBlockedOrNewBatchInterruptsCompletionHold() {
        var progress = SharingSyncBatchProgress()
        _ = progress.update(isSyncing: true, pendingCount: 8, blocked: false)
        XCTAssertEqual(progress.update(isSyncing: false, pendingCount: 0, blocked: false), .holdThenFadeOut)
        XCTAssertEqual(progress.fraction, 1.0)

        // A new batch arriving during the 1 s hold cancels completion and keeps tracking.
        XCTAssertEqual(progress.update(isSyncing: true, pendingCount: 4, blocked: false), .none)
        XCTAssertEqual(progress.fraction ?? -1, 0.5, accuracy: 0.0001)

        // Any trouble, storage full, or update-needed clears the progress bar immediately.
        XCTAssertEqual(progress.update(isSyncing: false, pendingCount: 4, blocked: true), .none)
        XCTAssertNil(progress.fraction)
    }
}
