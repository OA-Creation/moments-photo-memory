import Foundation
import XCTest
@testable import MomentsCore

/// The phone's write rule on a zone of 50,000 records (25,000 photos, each
/// with a memory): a pass reads the zone's days and places once, however
/// many notes it checks, and catching up over the whole library sends
/// nothing that is already there. Synthetic records only.
final class PhoneWriteRuleScaleTests: XCTestCase {
    private static let photos = 25_000

    func testAPassOverAWholeLibraryAtFiftyThousandRecords() throws {
        let folder: URL = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let state: SyncStateStore = try SyncStateStore(folder: folder)
        let accounts = SyncAccountMap(currentAccountID: SyncFixtures.ownerAccount, partnerAccountID: SyncFixtures.partnerAccount)
        var records: [SyncRecord] = [SyncFixtures.trip("t1")]
        for index in 0..<Self.photos {
            let day: String = "2023-" + String(format: "%02d", index % 12 + 1) + "-" + String(format: "%02d", index % 28 + 1)
            records.append(SyncFixtures.media("m\(index)", trip: "t1", day: day))
            records.append(SyncFixtures.memory("mem\(index)", media: "m\(index)", text: "synthetic words \(index)"))
        }
        for record in records {
            state.setBase(record, recordName: SyncRecordName.make(type: record.type, id: record.id), systemFields: nil)
        }
        let local = InMemorySyncLocalStore(records)
        let coordinator = SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, local: local)
        let writer = PhoneSyncWriter(coordinator: coordinator, zone: .shared)

        // 200 notes about days the zone does not hold, in one save.
        let notes: [SyncRecord] = (0..<200).map { PhoneRuleFixtures.dayNote("dn\($0)", day: "2030-01-\($0)") }
        for note in notes { local.write(note) }
        var started = Date()
        writer.saved(Set(notes.map(\.key)), deleted: [])
        let saveSeconds: Double = Date().timeIntervalSince(started)
        XCTAssertTrue(coordinator.pending.isEmpty, "no day the zone holds")

        // Catching up over the whole library: everything is there already.
        started = Date()
        writer.catchUp(localRecords: Array(local.records.values))
        let catchUpSeconds: Double = Date().timeIntervalSince(started)
        XCTAssertTrue(coordinator.pending.isEmpty)

        // One more note about a day the zone holds goes.
        let held: SyncRecord = PhoneRuleFixtures.dayNote("held", day: "2023-01-01")
        local.write(held)
        writer.saved([held.key], deleted: [])
        XCTAssertTrue(coordinator.pending.hasPendingSave(held.key))

        print("phone-rule-scale: 200 day notes over 50,000 zone records \(String(format: "%.2f", saveSeconds)) s; catch-up over 50,201 local records \(String(format: "%.2f", catchUpSeconds)) s")
        // Generous bounds for a debug build on a shared CI machine; the
        // numbers above are what to compare.
        XCTAssertLessThan(saveSeconds, 10)
        XCTAssertLessThan(catchUpSeconds, 30)
    }
}
