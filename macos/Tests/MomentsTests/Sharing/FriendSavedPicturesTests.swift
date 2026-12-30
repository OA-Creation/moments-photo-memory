import CloudKit
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// The list of friends' pictures saved to Apple Photos: it travels between one
/// person's devices, only grows, and leaves the partner's list alone.
@MainActor
final class FriendSavedPicturesTests: XCTestCase {
    private let accounts = SyncAccountMap(currentAccountID: "_synthetic-me", partnerAccountID: "_synthetic-partner")
    private let ownKey = Data(repeating: 0x3C, count: 32)
    private let t0 = Date(timeIntervalSince1970: 1_760_000_000)
    private var containers: [ModelContainer] = []
    private var folders: [URL] = []

    override func tearDown() async throws {
        containers.removeAll()
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders.removeAll()
    }

    private struct Device {
        let context: ModelContext
        let store: SwiftDataSyncStore
        let coordinator: SyncCoordinator
    }

    private func makeDevice() throws -> Device {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "FriendSavedPicturesTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        folders.append(folder)
        let store = SwiftDataSyncStore(context: container.mainContext, accounts: accounts, orphans: SyncOrphanLinks(file: nil))
        let coordinator = SyncCoordinator(
            accounts: accounts,
            state: try SyncStateStore(folder: folder),
            database: .privateDatabase,
            space: .own,
            local: store,
            recordNameBuilder: { OwnZoneRecordName.make(type: $0, wireID: $1, key: self.ownKey) }
        )
        return Device(context: container.mainContext, store: store, coordinator: coordinator)
    }

    /// Through real encrypted records, as CloudKit gets them.
    private func driver(_ device: Device, _ server: InMemorySyncServer) -> InMemorySyncDriver {
        let zoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let transport: (SyncRecord, String) -> SyncRecord = { record, name in
            let ck = CloudKitRecordCoding.ckRecord(
                from: record, space: .own, recordName: name, zoneID: zoneID, systemFields: nil, assetFile: { _ in nil }
            )!
            XCTAssertFalse(ck.recordID.recordName.contains("cloud-"))
            for field in ck.encryptedValues.allKeys() { XCTAssertNil(ck[field], "\(field) must not be readable") }
            return CloudKitRecordCoding.syncRecord(from: ck, expectedSpace: .own, storeAsset: { _, _, _ in nil })!
        }
        return InMemorySyncDriver(coordinator: device.coordinator, server: server, transport: transport)
    }

    private func send(_ device: Device, to server: InMemorySyncServer) throws {
        let records: [SyncRecord] = try device.store.allRecords()
        device.coordinator.updateSharedKeys(OwnZoneScope(accounts: accounts).includedKeys(records: records))
        device.coordinator.reconcile(localRecords: records)
        driver(device, server).send()
    }

    private func fetch(_ device: Device, from server: InMemorySyncServer) throws {
        driver(device, server).fetch()
        try device.store.save()
    }

    private func recordKey(_ cloudIdentifier: String) throws -> SyncRecordKey {
        let key = try XCTUnwrap(FriendSavedPictures.entryKey(cloudIdentifier: cloudIdentifier))
        return CrossDeviceSyncKeys.syncedDecisionRecordKey(forKey: key)
    }

    func testTwoDevicesKeepEachOthersMarks() throws {
        let mac = try makeDevice()
        let phone = try makeDevice()
        let server = InMemorySyncServer()
        try FriendSavedPictures.remember(cloudIdentifier: "cloud-mac", in: mac.context, at: t0)
        try FriendSavedPictures.remember(cloudIdentifier: "cloud-both", in: mac.context, at: t0)
        try FriendSavedPictures.remember(cloudIdentifier: "cloud-phone", in: phone.context, at: t0.addingTimeInterval(5))
        try FriendSavedPictures.remember(cloudIdentifier: "cloud-both", in: phone.context, at: t0.addingTimeInterval(9))
        try mac.context.save()
        try phone.context.save()

        try send(mac, to: server)
        try fetch(phone, from: server)
        try send(phone, to: server)
        try fetch(mac, from: server)

        let all: Set<String> = ["cloud-mac", "cloud-phone", "cloud-both"]
        XCTAssertEqual(try FriendSavedPictures.cloudIdentifiers(in: mac.context), all)
        XCTAssertEqual(try FriendSavedPictures.cloudIdentifiers(in: phone.context), all)
        for device in [mac, phone] {
            let records: [SyncRecord] = try device.store.allRecords()
            device.coordinator.updateSharedKeys(OwnZoneScope(accounts: accounts).includedKeys(records: records))
            device.coordinator.reconcile(localRecords: records)
            XCTAssertTrue(device.coordinator.pending.isEmpty, "the two devices agree and send nothing more")
        }
    }

    func testMarksGoOnlyIntoTheOwnZoneAndThePhoneMaySendThem() throws {
        let device = try makeDevice()
        try FriendSavedPictures.remember(cloudIdentifier: "cloud-1", in: device.context, at: t0)
        try device.context.save()
        let records: [SyncRecord] = try device.store.allRecords()
        let wanted = try recordKey("cloud-1")
        let mark = try XCTUnwrap(records.first { $0.key == wanted })
        XCTAssertEqual(mark.type.spaces, [.own])
        XCTAssertEqual(SyncSchema.unknownFields(in: mark), [], "no schema change")
        let rule = PhoneWriteRule(accounts: accounts, zone: .own(belongs: { $0.type.spaces.contains(.own) }))
        XCTAssertTrue(rule.maySend(mark, in: NoZoneCopy()))
    }

    func testNothingTakesAMarkAway() async throws {
        let device = try makeDevice()
        try FriendSavedPictures.remember(cloudIdentifier: "cloud-1", in: device.context, at: t0)
        try device.context.save()
        let key = try recordKey("cloud-1")

        XCTAssertEqual(device.store.applyDeletion(key), [], "the app keeps it")
        var empty = try XCTUnwrap(device.store.record(for: key))
        empty.set("memberPersonIDs", "")
        empty.set("updatedAt", t0.addingTimeInterval(60))
        device.store.apply(empty)
        try device.store.save()
        XCTAssertEqual(try FriendSavedPictures.cloudIdentifiers(in: device.context), ["cloud-1"])

        _ = try await OwnZoneGhostEviction.evictUnbackedGhosts(
            in: device.context, ownZoneBaseKeys: [key], otherZonesHold: { _ in false },
            previews: nil, avatars: nil, photosSource: nil
        )
        try device.context.save()
        XCTAssertEqual(try FriendSavedPictures.cloudIdentifiers(in: device.context), ["cloud-1"])
    }

    func testADamagedValueStillCountsAndIsStillSent() throws {
        let device = try makeDevice()
        let key = try XCTUnwrap(FriendSavedPictures.entryKey(cloudIdentifier: "cloud-1"))
        device.context.insert(LocalDecision(key: key, value: Data([0xFF, 0x00]), updatedAt: t0))
        try device.context.save()
        XCTAssertEqual(try FriendSavedPictures.cloudIdentifiers(in: device.context), ["cloud-1"])
        let wanted = try recordKey("cloud-1")
        XCTAssertTrue(try device.store.allRecords().contains { $0.key == wanted })
    }

    func testThePartnersListAndGuardStayAsTheyWere() throws {
        let device = try makeDevice()
        let binding = PartnerAssetBinding(
            mediaID: "partner-1", cloudIdentifier: "cloud-partner", origin: .savedByMoments, mediaKindRaw: "photo", updatedAt: t0
        )
        try PartnerAssetBindingStore.upsertSyncedBinding(binding, in: device.context)
        try FriendSavedPictures.remember(cloudIdentifier: "cloud-friend", in: device.context, at: t0)
        try device.context.save()

        let partners = PartnerAssetBindingStore(localCacheURL: nil)
        partners.hydrate(from: device.context)
        XCTAssertEqual(partners.allBindings(), ["partner-1": binding])
        XCTAssertFalse(partners.isSavedByMoments(cloudIdentifier: "cloud-friend"))
        XCTAssertEqual(try FriendSavedPictures.cloudIdentifiers(in: device.context), ["cloud-friend"])
        XCTAssertFalse(FriendSavedPictures.writtenHere === PartnerPhotosWriteGuard.shared)
    }

    func testRememberingTwiceOrNothingAddsNothing() throws {
        let device = try makeDevice()
        XCTAssertEqual(try FriendSavedPictures.cloudIdentifiers(in: device.context), [])
        try FriendSavedPictures.remember(cloudIdentifier: "  ", in: device.context)
        try FriendSavedPictures.remember(cloudIdentifier: "cloud-1", in: device.context, at: t0)
        try FriendSavedPictures.remember(cloudIdentifier: " cloud-1\n", in: device.context, at: t0.addingTimeInterval(1))
        try device.context.save()
        let rows: [LocalDecision] = try device.context.fetch(FetchDescriptor<LocalDecision>())
        XCTAssertEqual(rows.map(\.updatedAt), [t0])
    }

    func testAPictureWrittenHereIsKnownAtOnceAndAfterARestart() throws {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "FriendSavedPicturesTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        folders.append(folder)
        let file = folder.appending(path: "guard.json")
        PartnerPhotosWriteGuard(storageURL: file).register("local-1")
        let restarted = PartnerPhotosWriteGuard(storageURL: file)

        func answer(_ localIdentifier: String) -> FriendSavedPicture.Answer {
            FriendSavedPictures.answer(
                localIdentifier: localIdentifier, fileNames: .notAskedYet, cloudIdentifier: .notAskedYet,
                markedCloudIdentifiers: nil, writtenHere: restarted
            )
        }
        XCTAssertEqual(answer("local-1"), .yes)
        XCTAssertEqual(answer("local-2"), .notKnownYet)
    }
}

private final class NoZoneCopy: SyncZoneCopy {
    func zoneRecord(for key: SyncRecordKey) -> SyncRecord? { nil }
    func isInZone(_ key: SyncRecordKey) -> Bool { false }
    func isQueuedToSave(_ key: SyncRecordKey) -> Bool { false }
    func zoneDayKeys() -> Set<String> { [] }
    func zonePlaceNoteKeys() -> Set<String> { [] }
}
