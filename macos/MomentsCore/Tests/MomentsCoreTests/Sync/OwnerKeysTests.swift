import Foundation
import XCTest
@testable import MomentsCore

/// A chapter shares the photos of the person who shares it
/// (`SharingScopeResolver.ownerKeys`).
final class OwnerKeysTests: XCTestCase {
    private typealias F = SyncFixtures
    private let other = "_other00000000000000000000000000003"
    /// Of the other person's photo, and what only it uses.
    private let theirs: Set<SyncRecordKey> = [
        SyncRecordKey(.mediaItem, "theirs"), SyncRecordKey(.previewAsset, "theirs"), SyncRecordKey(.mediaTag, "theirs:tag"),
        SyncRecordKey(.tag, "tag"), SyncRecordKey(.place, "place"), SyncRecordKey(.memory, "mine-on-theirs"),
        SyncRecordKey(.comment, "my-reply")
    ]
    private let mine: Set<SyncRecordKey> = [
        SyncRecordKey(.trip, "t1"), SyncRecordKey(.mediaItem, "mine"), SyncRecordKey(.mediaItem, "no-owner"), SyncRecordKey(.memory, "my-words")
    ]

    private func library() -> [SyncRecord] {
        var photo: SyncRecord = F.media("theirs", trip: "t1", place: "place", day: "2023-11-15")
        photo["ownerAccountID"] = .string(other)
        var preview = SyncRecord(type: .previewAsset, id: "theirs")
        preview["mediaID"] = .string("theirs")
        var own: SyncRecord = F.media("mine", trip: "t1")
        own["ownerAccountID"] = .string(SyncAccountMap.localAlias)
        var unknown: SyncRecord = F.media("no-owner", trip: "t1")
        unknown["ownerAccountID"] = nil
        return [
            F.trip("t1"), F.place("place", name: "Synthetic place"), own, unknown, photo, preview,
            F.tag("tag", name: "Synthetic tag"), F.mediaTag(media: "theirs", tag: "tag"),
            F.memory("my-words", media: "mine", text: "mine"), F.memory("mine-on-theirs", media: "theirs", text: "mine"),
            F.comment("my-reply", memory: "mine-on-theirs", text: "mine")
        ]
    }

    private func keys(_ records: [SyncRecord], inZone: Set<SyncRecordKey> = [], mayGo: Bool = false) -> Set<SyncRecordKey> {
        SharingScopeResolver.ownerKeys(
            scope: .selectedTrips(["t1"]), records: records, isInZone: inZone.contains,
            mayGo: { (photo: SyncRecord, owner: String) -> Bool in
                XCTAssertEqual(photo.id, "theirs", "only somebody else's are asked about")
                XCTAssertEqual(owner, self.other)
                return mayGo
            }
        )
    }

    func testOnlyOnesOwnPhotosGoUnlessTheOtherPersonIsIn() {
        XCTAssertEqual(keys(library()), mine)
        XCTAssertEqual(keys(library(), mayGo: true), mine.union(theirs))
    }

    func testAPhotoInTheZoneStaysWithAllThatHangsOnIt() {
        XCTAssertEqual(keys(library(), inZone: [SyncRecordKey(.mediaItem, "theirs")]), mine.union(theirs))
        // The photo's own version is not known, those of its words are.
        let known: Set<SyncRecordKey> = [SyncRecordKey(.memory, "mine-on-theirs"), SyncRecordKey(.tag, "tag")]
        XCTAssertEqual(keys(library(), inZone: known), mine.union(known))
    }

    /// What an earlier version queued, a new zone and one that holds it all.
    func testWhatIsSentAndWhatStaysInTheZone() throws {
        let server = InMemorySyncServer()
        let folder: URL = F.temporaryFolder()
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let records: [SyncRecord] = library()
        let device = try SimulatedDevice(
            account: F.ownerAccount, partner: F.partnerAccount, server: server, database: .privateDatabase, records: records, stateFolder: folder
        )
        func look(mayGo: Bool) {
            device.coordinator.updateSharedKeys(SharingScopeResolver.ownerKeys(
                scope: .selectedTrips(["t1"]), records: records,
                isInZone: { device.coordinator.state.hasBase(for: $0) }, mayGo: { _, _ in mayGo }
            ))
            device.coordinator.reconcile(localRecords: records)
        }
        func inZone() -> Set<SyncRecordKey> {
            Set(records.map(\.key).filter { server.record(type: $0.type, recordName: SyncRecordName.make(type: $0.type, id: $0.id)) != nil })
        }
        // Queued before, not sent yet.
        device.coordinator.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: records))
        XCTAssertFalse(device.coordinator.pending.isEmpty)
        look(mayGo: false)
        device.driver.send()
        XCTAssertEqual(inZone(), mine)

        look(mayGo: true)
        device.driver.send()
        XCTAssertEqual(inZone(), mine.union(theirs), "the same person is in again")

        // They left, and the zone goes on.
        look(mayGo: false)
        device.driver.send()
        XCTAssertEqual(inZone(), mine.union(theirs))
        XCTAssertNotNil(device.local.record(for: SyncRecordKey(.mediaItem, "theirs")))
    }

    /// Nothing was queued: the look through the library and an edit don't
    /// bring in what the scope left out. Both ways the app reconciles.
    func testNothingElseBringsThemIn() throws {
        for snapshot in [true, false] {
            let server = InMemorySyncServer()
            let folder: URL = F.temporaryFolder()
            addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
            let records: [SyncRecord] = library()
            let device = try SimulatedDevice(
                account: F.ownerAccount, partner: F.partnerAccount, server: server, database: .privateDatabase, records: records, stateFolder: folder
            )
            for _ in 0..<2 {
                let scope: Set<SyncRecordKey> = keys(records)
                if snapshot {
                    device.coordinator.reconcileSharedSnapshot(records, keys: scope, memoryChanges: nil)
                } else {
                    device.coordinator.updateSharedKeys(scope)
                    device.coordinator.reconcile(localRecords: records)
                }
                device.driver.send()
                for key in theirs { device.coordinator.localRecordChanged(key) }
                device.driver.send()
            }
            for record in records where theirs.contains(record.key) {
                XCTAssertNil(server.record(type: record.type, recordName: SyncRecordName.make(type: record.type, id: record.id)), "\(record.key) snapshot \(snapshot)")
            }
            XCTAssertNotNil(server.record(type: .mediaItem, recordName: SyncRecordName.make(type: .mediaItem, id: "mine")))
        }
    }

    func testAnEarlierAccountOnThisDeviceIsKnown() throws {
        let root: URL = F.temporaryFolder()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        _ = try SyncStateStore(folder: SyncStateStore.accountFolder(root: root, accountID: "_before"))
        let now: URL = SyncStateStore.accountFolder(root: root, accountID: "_now")
        let engine = try SyncStateStore(folder: SyncStateStore.engineFolder(accountFolder: now, role: .owner))
        XCTAssertTrue(engine.isOwnEarlierAccount("_before"))
        XCTAssertFalse(engine.isOwnEarlierAccount("_somebody"))
    }
}
