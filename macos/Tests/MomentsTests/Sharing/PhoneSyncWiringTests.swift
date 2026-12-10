import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// S3 part 2 on the shared SwiftData + Sharing layer:
/// - `ownerAccountID` distinguishes own vs partner photos while `sourceRaw == "shared"`
///   still marks a photo that came from a zone (no local original);
/// - SwiftData cascade deletion of an unshared photo preserves a phone's queued
///   memory (and re-links + sends it when the photo returns);
/// - push-only phone mode never queues `saveZone`;
/// - `SyncLibrarySnapshot.resolveKeys` resolves `didSave` rows into `SyncRecordKey`s.
@MainActor
final class PhoneSyncWiringTests: XCTestCase {
    private let ownerAccount = "_synthetic-owner"
    private let partnerAccount = "_synthetic-partner"
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private var containers: [ModelContainer] = []
    private var folders: [URL] = []

    override func tearDown() {
        containers.removeAll()
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders.removeAll()
        super.tearDown()
    }

    private func makeContext() throws -> ModelContext {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        return container.mainContext
    }

    private func temporaryFolder() -> URL {
        let folder: URL = FileManager.default.temporaryDirectory
            .appending(path: "PhoneSyncWiringTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        folders.append(folder)
        return folder
    }

    // MARK: ownerAccountID vs sourceRaw == shared (Goal 4)

    func testOwnershipUsesOwnerAccountIDWhileSourceRawTracksZoneOrigin() throws {
        let context: ModelContext = try makeContext()

        // 1. Local import (no ownerAccountID yet): own photo, not from zone.
        let localLegacy = MediaItem(id: "local-legacy", source: .file)
        XCTAssertTrue(SyncModelCoding.isOwnPhoto(localLegacy))
        XCTAssertFalse(SyncModelCoding.isFromZone(localLegacy))

        // 2. Own photo received from a sync zone (e.g. his photo on his iPhone):
        // sourceRaw == "shared" (uses preview), ownerAccountID == local-me (mine).
        let ownFromZone = MediaItem(id: "own-zone", source: .file)
        ownFromZone.sourceRaw = SyncModelCoding.sharedSourceRaw
        ownFromZone.ownerAccountID = MomentsAccount.localID
        XCTAssertTrue(SyncModelCoding.isOwnPhoto(ownFromZone))
        XCTAssertTrue(SyncModelCoding.isFromZone(ownFromZone))

        // 3. Partner's photo received from a sync zone: not mine, from zone.
        let partnerFromZone = MediaItem(id: "partner-zone", source: .file)
        partnerFromZone.sourceRaw = SyncModelCoding.sharedSourceRaw
        partnerFromZone.ownerAccountID = partnerAccount
        XCTAssertFalse(SyncModelCoding.isOwnPhoto(partnerFromZone))
        XCTAssertTrue(SyncModelCoding.isFromZone(partnerFromZone))

        // 4. Local import joined to partner's trip (same file): partner owns it in
        // zone, but this device has the local original.
        let sameFile = MediaItem(id: "same-file", source: .file)
        sameFile.ownerAccountID = partnerAccount
        XCTAssertFalse(SyncModelCoding.isOwnPhoto(sameFile))
        XCTAssertFalse(SyncModelCoding.isFromZone(sameFile))

        // Deleting an own zone-only photo (no local original, as on his iPhone)
        // removes it when it leaves the zone.
        context.insert(ownFromZone)
        try context.save()
        let store = SwiftDataSyncStore(
            context: context,
            accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            orphans: SyncOrphanLinks(file: nil)
        )
        XCTAssertEqual(store.applyDeletion(SyncRecordKey(.mediaItem, "own-zone")), [SyncRecordKey(.mediaItem, "own-zone")])
        try store.save()
        XCTAssertTrue(try context.fetch(FetchDescriptor<MediaItem>()).isEmpty)
    }

    // MARK: SwiftData cascade preservation when phone fetches deletion first (Goal 2)

    func testSwiftDataCascadePreservesQueuedPhoneMemoryWhenUnsharedPhotoLeavesZone() throws {
        let server = InMemorySyncServer()
        let folder: URL = temporaryFolder()

        let macContext: ModelContext = try makeContext()
        let trip = Trip(id: "t2", name: "Second chapter", updatedAt: t0)
        let photo = MediaItem(id: "m2", captureDate: t0, width: 100, height: 100, title: "", trip: trip, updatedAt: t0)
        macContext.insert(trip)
        macContext.insert(photo)
        try macContext.save()

        let macStore = SwiftDataSyncStore(
            context: macContext,
            accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            orphans: SyncOrphanLinks(file: nil)
        )
        let macCoordinator = SyncCoordinator(
            accounts: macStore.accounts,
            state: try SyncStateStore(folder: folder.appending(path: "mac")),
            database: .privateDatabase,
            local: macStore
        )
        let macDriver = InMemorySyncDriver(coordinator: macCoordinator, server: server)

        let phoneContext: ModelContext = try makeContext()
        let phoneStore = SwiftDataSyncStore(
            context: phoneContext,
            accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            orphans: SyncOrphanLinks(file: nil)
        )
        let phoneCoordinator = SyncCoordinator(
            accounts: phoneStore.accounts,
            state: try SyncStateStore(folder: folder.appending(path: "phone")),
            database: .privateDatabase,
            local: phoneStore
        )
        let phoneWriter = PhoneSyncWriter(coordinator: phoneCoordinator, zone: .shared)
        let phoneDriver = InMemorySyncDriver(coordinator: phoneCoordinator, server: server)

        // Mac shares t2; phone fetches it.
        let macRecords: [SyncRecord] = try macStore.allRecords()
        macCoordinator.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(["t2"]), records: macRecords))
        macDriver.send()
        phoneDriver.fetch()
        try phoneStore.save()

        let phonePhoto: MediaItem = try XCTUnwrap(phoneContext.fetch(FetchDescriptor<MediaItem>()).first)
        XCTAssertTrue(SyncModelCoding.isOwnPhoto(phonePhoto))
        XCTAssertTrue(SyncModelCoding.isFromZone(phonePhoto))

        // Phone writes a memory offline on m2 and queues it through PhoneSyncWriter.
        let lateMemory = Memory(
            id: "late-mem",
            text: "Written on iPhone before unshare",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            createdAt: t0.addingTimeInterval(60),
            updatedAt: t0.addingTimeInterval(60),
            updatedBy: MomentsAccount.localID,
            mediaItem: phonePhoto
        )
        phoneContext.insert(lateMemory)
        try phoneContext.save()
        phoneWriter.saved([SyncRecordKey(.memory, "late-mem")], deleted: [])
        XCTAssertEqual(phoneCoordinator.pending.count, 1)

        // Mac unshares t2 -> m2 leaves the zone. Phone fetches before sending.
        macCoordinator.updateSharedKeys([])
        macDriver.send()
        phoneDriver.fetch()
        try phoneStore.save()

        // m2 is gone from the phone, but the queued memory survived SwiftData's cascade.
        XCTAssertTrue(try phoneContext.fetch(FetchDescriptor<MediaItem>()).isEmpty)
        let keptMemories: [Memory] = try phoneContext.fetch(FetchDescriptor<Memory>())
        XCTAssertEqual(keptMemories.map(\.id), ["late-mem"])
        XCTAssertEqual(keptMemories.first?.text, "Written on iPhone before unshare")
        XCTAssertEqual(keptMemories.first?.mediaID, "m2")

        // Batch-time re-check drops the pending save so it never enters the unshared zone.
        phoneDriver.send()
        XCTAssertTrue(phoneCoordinator.pending.isEmpty)
        XCTAssertNil(server.record(type: .memory, recordName: SyncRecordName.make(type: .memory, id: "late-mem")))

        // When Mac shares t2 again, m2 returns, re-links to late-mem, and catchUp sends it.
        macCoordinator.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(["t2"]), records: try macStore.allRecords()))
        macDriver.send()
        phoneDriver.fetch()
        try phoneStore.save()
        phoneWriter.catchUp(localRecords: try phoneStore.allRecordsWithoutPreviews())
        phoneDriver.send()
        macDriver.fetch()
        try macStore.save()

        let linkedPhoneMemory: Memory? = try phoneContext.fetch(FetchDescriptor<Memory>()).first
        XCTAssertEqual(linkedPhoneMemory?.mediaItem?.id, "m2")
        let onMac: Memory? = try macContext.fetch(FetchDescriptor<Memory>(predicate: #Predicate { $0.id == "late-mem" })).first
        XCTAssertEqual(onMac?.text, "Written on iPhone before unshare")
    }

    // MARK: Push-only phone never queues saveZone (Goal 5)

    func testPhonePushOnlyNeverQueuesZoneSave() {
        XCTAssertFalse(
            CloudSyncEngine.shouldQueueZoneSave(
                scope: .privateDatabase,
                hasSavedEngineState: false,
                zonePendingDeletion: false,
                phonePushOnly: true
            )
        )
        XCTAssertFalse(
            CloudSyncEngine.shouldQueueZoneSave(
                scope: .sharedDatabase,
                hasSavedEngineState: false,
                zonePendingDeletion: false,
                phonePushOnly: true
            )
        )
    }

    // MARK: SyncLibrarySnapshot.resolveKeys (Goal 5)

    func testResolveLocalChangesMapsSavedAndDeletedRowsToSyncRecordKeys() throws {
        let context: ModelContext = try makeContext()
        let item = MediaItem(id: "m1", captureDate: t0, updatedAt: t0)
        let memory = Memory(id: "mem1", text: "Hello", author: .me, authorAccountID: MomentsAccount.localID, createdAt: t0, updatedAt: t0, mediaItem: item)
        context.insert(item)
        context.insert(memory)
        try context.save()

        let store = SwiftDataSyncStore(
            context: context,
            accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            orphans: SyncOrphanLinks(file: nil)
        )
        _ = try store.allRecordsWithoutPreviews()

        let comment = Comment(id: "c1", memoryID: "mem1", text: "Reply", authorAccountID: MomentsAccount.localID, createdAt: t0, updatedAt: t0)
        context.insert(comment)
        let deletedID: PersistentIdentifier = memory.persistentModelID
        context.delete(memory)
        try context.save()

        let changes = SyncLocalChanges(saved: [comment.persistentModelID], deleted: [deletedID], isKnown: true)
        let resolved = try store.resolveLocalChanges(changes)
        XCTAssertEqual(resolved.saved, [SyncRecordKey(.comment, "c1")])
        XCTAssertEqual(resolved.deleted, [SyncRecordKey(.memory, "mem1")])
        XCTAssertFalse(resolved.unknownRows)
    }
}
