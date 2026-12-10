import Foundation
import XCTest
@testable import MomentsCore

/// Tests for the own-zone contract primitives introduced in package 3P:
/// keyed HMAC-SHA256 record naming, space hard guards across
/// `SharingScopeResolver` / `SyncCoordinator` / `PhoneWriteRule`, and
/// `SyncStateStore` own-zone folder + cross-zone hold persistence.
final class OwnZonePrivacyGuardTests: XCTestCase {
    private let accounts = SyncAccountMap(
        currentAccountID: SyncFixtures.ownerAccount,
        partnerAccountID: SyncFixtures.partnerAccount
    )

    // MARK: - Zone names

    func testSyncSpaceDefaultZoneNames() {
        XCTAssertEqual(SyncSpace.shared.defaultZoneName, SyncStateStore.defaultZoneName)
        XCTAssertEqual(SyncSpace.own.defaultZoneName, SyncStateStore.ownZoneName)
        XCTAssertEqual(SyncSpace.ownPreviews.defaultZoneName, SyncStateStore.ownPreviewsZoneName)
        XCTAssertEqual(SyncStateStore.ownZoneName, "moments-own")
        XCTAssertEqual(SyncStateStore.ownPreviewsZoneName, "moments-own-previews")
    }

    // MARK: - HMAC-SHA256 (RFC 4231 test vectors) & OwnZoneRecordName

    func testHMACSHA256MatchesRFC4231TestVectors() {
        func hex(_ data: Data) -> String {
            data.map { String(format: "%02x", $0) }.joined()
        }
        func bytes(_ hexString: String) -> Data {
            var out = Data()
            var index = hexString.startIndex
            while index < hexString.endIndex {
                let next = hexString.index(index, offsetBy: 2)
                out.append(UInt8(hexString[index..<next], radix: 16)!)
                index = next
            }
            return out
        }

        // RFC 4231 Test Case 1
        XCTAssertEqual(
            hex(OwnZoneRecordName.hmacSHA256(key: Data(repeating: 0x0b, count: 20), message: Data("Hi There".utf8))),
            "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7"
        )
        // RFC 4231 Test Case 2
        XCTAssertEqual(
            hex(OwnZoneRecordName.hmacSHA256(key: Data("Jefe".utf8), message: Data("what do ya want for nothing?".utf8))),
            "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"
        )
        // RFC 4231 Test Case 3
        XCTAssertEqual(
            hex(OwnZoneRecordName.hmacSHA256(key: Data(repeating: 0xaa, count: 20), message: Data(repeating: 0xdd, count: 50))),
            "773ea91e36800e46854db8ebd09181a72959098b3ef8c122d9635514ced565fe"
        )
        // RFC 4231 Test Case 4
        XCTAssertEqual(
            hex(OwnZoneRecordName.hmacSHA256(
                key: bytes("0102030405060708090a0b0c0d0e0f10111213141516171819"),
                message: Data(repeating: 0xcd, count: 50)
            )),
            "82558a389a443c0ea4cc819899f2083a85f0faa3e578f8077a2e3ff46729665b"
        )
        // RFC 4231 Test Case 6 (key > 64 bytes -> hashed first)
        XCTAssertEqual(
            hex(OwnZoneRecordName.hmacSHA256(
                key: Data(repeating: 0xaa, count: 131),
                message: Data("Test Using Larger Than Block-Size Key - Hash Key First".utf8)
            )),
            "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54"
        )
        // RFC 4231 Test Case 7 (long key + multi-block message)
        XCTAssertEqual(
            hex(OwnZoneRecordName.hmacSHA256(
                key: Data(repeating: 0xaa, count: 131),
                message: Data("This is a test using a larger than block-size key and a larger than block-size data. The key needs to be hashed before being used by the HMAC algorithm.".utf8)
            )),
            "9b09ffa71b942fcb27635fbcd5b0e944bfdc63644f0713938a7f51535c3a35e2"
        )
    }

    func testOwnZoneRecordNameIsDeterministicKeyedAndOpaque() {
        let keyA = Data(repeating: 0x11, count: 32)
        let keyB = Data(repeating: 0x22, count: 32)
        let name = OwnZoneRecordName.make(type: .trip, wireID: "Kyoto-Autumn-2026", key: keyA)
        XCTAssertTrue(OwnZoneRecordName.isKeyed(name))
        XCTAssertFalse(OwnZoneRecordName.isKeyed("Trip-Kyoto"))
        XCTAssertEqual(name.count, OwnZoneRecordName.prefix.count + 32)
        XCTAssertFalse(name.contains("Kyoto"))
        XCTAssertFalse(name.contains("Trip"))
        XCTAssertEqual(name, OwnZoneRecordName.make(type: .trip, wireID: "Kyoto-Autumn-2026", key: keyA))
        XCTAssertNotEqual(name, OwnZoneRecordName.make(type: .trip, wireID: "Kyoto-Autumn-2026", key: keyB))
        XCTAssertNotEqual(name, OwnZoneRecordName.make(type: .place, wireID: "Kyoto-Autumn-2026", key: keyA))
    }

    // MARK: - SyncStateStore own-zone folders, keyed names, restore & holds

    func testSyncStateStoreOwnFolderKeyedNamesAndHolds() throws {
        let root = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let accountFolder = SyncStateStore.accountFolder(root: root, accountID: SyncFixtures.ownerAccount)
        let accountStore = try SyncStateStore(folder: accountFolder)
        let settings = SyncStateStore.Settings(scope: .selectedTrips(["t1"]), partnerAccountID: SyncFixtures.partnerAccount, role: .owner)
        try accountStore.saveSettings(settings)

        let ownFolder = SyncStateStore.engineFolder(accountFolder: accountFolder, space: .own)
        XCTAssertEqual(ownFolder.lastPathComponent, "own")
        XCTAssertEqual(SyncStateStore.engineFolder(accountFolder: accountFolder, space: .ownPreviews).lastPathComponent, "own-previews")
        XCTAssertEqual(SyncStateStore.engineFolder(accountFolder: accountFolder, space: .shared, role: .owner).lastPathComponent, "owner")

        let ownStore = try SyncStateStore(folder: ownFolder)
        XCTAssertEqual(ownStore.loadAccountSettings(), settings)

        let key = Data(repeating: 0x42, count: 32)
        let trip = SyncFixtures.trip("t1")
        let recordName = OwnZoneRecordName.make(type: .trip, wireID: "t1", key: key)
        ownStore.setBase(trip, recordName: recordName, systemFields: nil)
        try ownStore.flushBases()

        let reopened = try SyncStateStore(folder: ownFolder)
        XCTAssertEqual(reopened.key(type: .trip, hashedRecordName: recordName), trip.key)

        let held: Set<SyncRecordKey> = [SyncRecordKey(.memory, "m1"), SyncRecordKey(.trip, "t1")]
        try reopened.saveHeldBackKeys(held)
        XCTAssertEqual(reopened.loadHeldBackKeys(), held)
        try reopened.saveHeldBackKeys([])
        XCTAssertEqual(reopened.loadHeldBackKeys(), [])

        // Backup restore must clean and mark the own-zone engine folder too.
        try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: SyncFixtures.t0.addingTimeInterval(60))
        let afterRestore = try SyncStateStore(folder: ownFolder)
        XCTAssertTrue(afterRestore.isCatchingUpAfterRestore)
        XCTAssertNil(afterRestore.base(for: trip.key))
    }

    // MARK: - SyncCoordinator space hard guards

    func testOwnZoneCoordinatorRefusesPreviewAssetsAtEveryEntry() throws {
        let folder = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let state = try SyncStateStore(folder: folder)
        let preview = SyncRecord(type: .previewAsset, id: "preview:m1", fields: [
            "mediaID": .reference("m1"),
            "updatedAt": .date(SyncFixtures.t0)
        ])
        let photo = SyncFixtures.media("m1", trip: "t1")
        let local = InMemorySyncLocalStore([photo, preview])
        let coordinator = SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, space: .own, local: local)

        // 1. localRecordChanged refuses previewAsset in .own
        coordinator.localRecordChanged(preview.key)
        XCTAssertNil(coordinator.pending.pending(preview.key))

        // 2. reconcile filters out previewAsset
        coordinator.reconcile(localRecords: [photo, preview])
        XCTAssertNotNil(coordinator.pending.pending(photo.key))
        XCTAssertNil(coordinator.pending.pending(preview.key))

        // 3. updateSharedKeys refuses previewAsset
        coordinator.updateSharedKeys([photo.key, preview.key])
        XCTAssertFalse(coordinator.sharedKeys?.contains(preview.key) ?? false)
        XCTAssertNil(coordinator.pending.pending(preview.key))

        // 4. fetched / arrival / fetchedDeletion refuse previewAsset
        XCTAssertNil(coordinator.arrival(of: preview))
        XCTAssertNil(coordinator.fetched(preview, recordName: "PreviewAsset-preview:m1", systemFields: nil))
        XCTAssertFalse(coordinator.isInZone(preview.key))
        coordinator.fetchedDeletion(type: .previewAsset, recordName: "PreviewAsset-preview:m1")

        // 5. outgoingBatch discards any illegal pending entry loaded from disk
        var dirtyQueue = coordinator.pending
        dirtyQueue.enqueueSave(preview.key)
        try state.savePending(dirtyQueue)
        let reloaded = SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, space: .own, local: local)
        let batch = reloaded.outgoingBatch()
        XCTAssertFalse(batch.contains(where: { $0.change.key == preview.key }))
        XCTAssertNil(reloaded.pending.pending(preview.key))
    }

    func testOwnPreviewsCoordinatorAdmitsOnlyPreviewAssets() throws {
        let folder = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let state = try SyncStateStore(folder: folder)
        let preview = SyncRecord(type: .previewAsset, id: "preview:m1", fields: [
            "mediaID": .reference("m1"),
            "updatedAt": .date(SyncFixtures.t0)
        ])
        let photo = SyncFixtures.media("m1", trip: "t1")
        let local = InMemorySyncLocalStore([photo, preview])
        let key = Data(repeating: 0x77, count: 32)
        let coordinator = SyncCoordinator(
            accounts: accounts,
            state: state,
            database: .privateDatabase,
            space: .ownPreviews,
            local: local,
            recordNameBuilder: { OwnZoneRecordName.make(type: $0, wireID: $1, key: key) }
        )

        coordinator.reconcile(localRecords: [photo, preview])
        let batch = coordinator.outgoingBatch()
        XCTAssertEqual(batch.map(\.change.key), [preview.key])
        guard case .save(_, let recordName, _, let change) = batch[0] else {
            return XCTFail("expected save")
        }
        XCTAssertTrue(OwnZoneRecordName.isKeyed(recordName))
        coordinator.didSave(change, serverRecord: preview, recordName: recordName, systemFields: nil)
        XCTAssertTrue(coordinator.isInZone(preview.key))

        // Keyed deletion resolves via names.json.
        coordinator.fetchedDeletion(type: .previewAsset, recordName: recordName)
        XCTAssertFalse(coordinator.isInZone(preview.key))
    }

    func testCrossZoneHoldPersistsAcrossRelaunchAndReleasesOnScopeChange() throws {
        let folder = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let state = try SyncStateStore(folder: folder)
        let memory = SyncFixtures.memory("mem1", media: "m1", text: "kept")
        let local = InMemorySyncLocalStore([memory])
        let coordinator = SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, space: .shared, local: local)
        coordinator.otherZonesHold = { $0 == memory.key }

        let wireName = SyncRecordName.make(type: .memory, id: "mem1")
        coordinator.fetched(memory, recordName: wireName, systemFields: nil)
        XCTAssertTrue(coordinator.isInZone(memory.key))

        // Dropped by shared zone while own zone still holds it: local copy stays and becomes held back.
        coordinator.fetchedDeletion(type: .memory, recordName: wireName)
        XCTAssertNotNil(local.record(for: memory.key))
        coordinator.settleDroppedAfterFetch(wasDeleted: { _ in false })
        XCTAssertTrue(coordinator.heldBackKeys.contains(memory.key))
        try coordinator.flush()

        // Reload from disk: hold persists and blocks re-upload.
        let reloadedState = try SyncStateStore(folder: folder)
        let reloaded = SyncCoordinator(accounts: accounts, state: reloadedState, database: .privateDatabase, space: .shared, local: local)
        XCTAssertTrue(reloaded.heldBackKeys.contains(memory.key))
        reloaded.reconcile(localRecords: [memory])
        reloaded.updateSharedKeys([memory.key])
        XCTAssertTrue(reloaded.outgoingBatch().isEmpty)

        // Leaving scope releases the hold.
        reloaded.releaseHolds(outside: [])
        XCTAssertFalse(reloaded.heldBackKeys.contains(memory.key))
    }

    // MARK: - PhoneWriteRule & SharingScopeResolver space guards

    func testPhoneWriteRuleEnforcesZoneSpace() throws {
        let folder = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let state = try SyncStateStore(folder: folder)
        let local = InMemorySyncLocalStore()
        let coordinator = SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, space: .own, local: local)

        let ownRule = PhoneWriteRule(accounts: accounts, zone: .own(belongs: { _ in true }))
        XCTAssertEqual(ownRule.zone.syncSpace, .own)
        XCTAssertEqual(PhoneWriteRule(accounts: accounts, zone: .shared).zone.syncSpace, .shared)

        let preview = SyncRecord(type: .previewAsset, id: "preview:m1", fields: ["mediaID": .reference("m1")])
        XCTAssertFalse(ownRule.maySend(preview, in: coordinator))
    }

    func testSharingScopeWholeLibraryOnlyEmitsSharedSpaceTypes() {
        let records = SyncRecordType.allCases.map { SyncRecord(type: $0, id: "id-\($0.rawValue)") }
        let keys = SharingScopeResolver.includedKeys(scope: .wholeLibrary, records: records)
        XCTAssertTrue(keys.allSatisfy { $0.type.spaces.contains(.shared) })
    }
}
