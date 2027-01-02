import Foundation
import XCTest
@testable import MomentsCore

/// The later edit is the later one on every device, whatever its clock says.
final class EditStampTests: XCTestCase {
    private typealias F = SyncFixtures
    private let start = Date(timeIntervalSince1970: 1_750_000_000)

    func testAnEditIsNowUnlessTheVersionBeforeIsLater() {
        XCTAssertEqual(Date.edited(after: nil, now: start), start)
        XCTAssertEqual(Date.edited(after: start.addingTimeInterval(-1), now: start), start)
        XCTAssertEqual(Date.edited(after: start, now: start), start, "twice in one edit")
        for ahead: TimeInterval in [0.0002, 1, 31_536_000] {
            let previous = start.addingTimeInterval(ahead)
            let edit = SyncRecord.normalizedDate(.edited(after: previous, now: start))
            XCTAssertEqual(edit.timeIntervalSince(SyncRecord.normalizedDate(previous)), 0.001, accuracy: 0.0001)
        }
    }

    /// Edit after edit on a slow clock, each is later than the one before.
    func testEditsOnASlowClockStayInOrder() {
        var stamps = [start]
        for second in 1...50 {
            stamps.append(.edited(after: stamps[second - 1], now: start.addingTimeInterval(Double(second) - 3_600)))
        }
        let sent = stamps.map(SyncRecord.normalizedDate)
        XCTAssertTrue(zip(sent, sent.dropFirst()).allSatisfy { $0 < $1 })
    }

    func testTheAppsOwnChangeIsNeitherEarlierNorLaterOnASlowClock() {
        XCTAssertEqual(Date.touched(after: nil, now: start), start)
        XCTAssertEqual(Date.touched(after: start, now: start.addingTimeInterval(5)), start.addingTimeInterval(5))
        let touched = Date.touched(after: start, now: start.addingTimeInterval(-60))
        XCTAssertLessThan(start, touched, "the pages here see a change")
        XCTAssertEqual(SyncRecord.normalizedDate(touched), start, "sync sees the same time")
        XCTAssertLessThan(touched, .edited(after: start, now: start.addingTimeInterval(-60)), "a person's edit of it is later")
    }

    /// Two devices of one person; the second one's clock is behind.
    private func wordsAfterAnEditOnASlowClock(_ stamp: (Date?) -> Date) throws -> [String?] {
        let server = InMemorySyncServer()
        let trip = F.trip("trip"), photo = F.media("photo", trip: "trip")
        func device(_ records: [SyncRecord]) throws -> SimulatedDevice {
            try SimulatedDevice(account: F.ownerAccount, partner: F.partnerAccount, server: server,
                                database: .privateDatabase, records: records)
        }
        func sync(_ device: SimulatedDevice) {
            let rows = Array(device.local.records.values)
            device.driver.fetch()
            device.coordinator.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(["trip"]), records: rows))
            device.coordinator.reconcile(localRecords: Array(device.local.records.values))
            device.driver.sync()
        }
        let first = try device([trip, photo, F.memory("words", media: "photo", text: "first", at: 200)])
        let slow = try device([])
        sync(first); sync(slow); sync(slow)
        var edit = try XCTUnwrap(slow.local.record(for: SyncRecordKey(.memory, "words")))
        edit["text"] = .string("second")
        edit["updatedAt"] = .date(stamp(edit.stamp))
        slow.local.write(edit)
        sync(slow); sync(first); sync(slow); sync(first)
        return [first, slow].map { $0.text(of: "words") }
    }

    func testWordsWrittenLaterOnASlowClockStay() throws {
        let behind = Date(timeIntervalSince1970: 150)
        let words = try wordsAfterAnEditOnASlowClock { .edited(after: $0, now: behind) }
        XCTAssertEqual(words, ["second", "second"])
    }
}
