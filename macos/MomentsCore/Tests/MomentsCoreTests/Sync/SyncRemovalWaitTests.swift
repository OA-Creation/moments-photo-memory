import XCTest
@testable import MomentsCore

final class SyncRemovalWaitTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let trip = SyncRecordKey(.trip, "trip")
    private let photo = SyncRecordKey(.mediaItem, "photo")

    private func left(_ since: Date?, after seconds: TimeInterval) -> TimeInterval? {
        SyncRemovalWait.secondsLeft(since: since, now: t0.addingTimeInterval(seconds))
    }

    func testNothingToRemoveSaysNothing() {
        var wait = SyncRemovalWait()
        var queue = SyncPendingQueue()
        queue.enqueueSave(photo)
        // Links and places go with ordinary edits, not with leaving the share.
        queue.enqueueDelete(SyncRecordKey(.mediaTag, "link"))
        queue.enqueueDelete(SyncRecordKey(.place, "place"))
        XCTAssertNil(wait.oldest(in: queue, now: t0))
        XCTAssertNil(left(nil, after: 600))
    }

    func testItIsToldOnlyAfterAMinute() {
        var wait = SyncRemovalWait()
        var queue = SyncPendingQueue()
        queue.enqueueDelete(photo)
        let since = wait.oldest(in: queue, now: t0)
        XCTAssertEqual(left(since, after: 0), 60)
        XCTAssertEqual(left(since, after: 59), 1)
        XCTAssertEqual(left(since, after: 60), 0)
        XCTAssertEqual(left(since, after: 6000), 0)
        XCTAssertEqual(left(since, after: -9000), 60, "A clock set back keeps it quiet for a minute at most")
        // Looked at again, or queued again after a failed send: the same wait.
        queue.enqueueDelete(photo)
        XCTAssertEqual(wait.oldest(in: queue, now: t0.addingTimeInterval(30)), t0)
    }

    func testAfterSomeWentOutTheOldestOfTheRestCounts() throws {
        var wait = SyncRemovalWait()
        var queue = SyncPendingQueue()
        queue.enqueueDelete(photo)
        _ = wait.oldest(in: queue, now: t0)
        queue.enqueueDelete(trip)
        XCTAssertEqual(wait.oldest(in: queue, now: t0.addingTimeInterval(50)), t0)
        queue.markSent(try XCTUnwrap(queue.pending(photo)))
        XCTAssertEqual(wait.oldest(in: queue, now: t0.addingTimeInterval(70)), t0.addingTimeInterval(50))
        queue.markSent(try XCTUnwrap(queue.pending(trip)))
        XCTAssertNil(wait.oldest(in: queue, now: t0.addingTimeInterval(80)))
    }

    func testSharedAgainStopsTheWaitAndALaterRemovalStartsOver() {
        var wait = SyncRemovalWait()
        var queue = SyncPendingQueue()
        queue.enqueueDelete(trip)
        _ = wait.oldest(in: queue, now: t0)
        queue.enqueueSave(trip)
        XCTAssertNil(wait.oldest(in: queue, now: t0.addingTimeInterval(100)))
        queue.enqueueDelete(trip)
        XCTAssertEqual(wait.oldest(in: queue, now: t0.addingTimeInterval(200)), t0.addingTimeInterval(200))
    }

    func testWhatWasQueuedBeforeTheStartHasWaitedLongEnough() {
        var queue = SyncPendingQueue()
        queue.enqueueDelete(photo)
        var wait = SyncRemovalWait(queuedBefore: queue)
        XCTAssertEqual(left(wait.oldest(in: queue, now: t0), after: 0), 0)
        queue.discard(photo)
        queue.enqueueDelete(trip)
        XCTAssertEqual(wait.oldest(in: queue, now: t0), t0, "Taken out after the start, it waits its minute")
    }
}
