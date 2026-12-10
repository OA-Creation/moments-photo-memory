import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import MomentsPhone

/// iPhone S3 part 2 wiring:
/// - `PhoneActions` hands saved and hand-deleted `SyncRecordKey`s for memories,
///   revisions, comments and favorites to `PhoneSyncWriter.saved(_:deleted:)`;
/// - `SharingController` defaults to push-only phone mode on iOS, never
///   reconciling or queueing `saveZone`;
/// - `PhoneSyncWriter` + `SyncDeviceRegistry` registers the iPhone (`platform: "iOS"`)
///   and stamps `fmt` on every record sent;
/// - `PhoneLibrary` keeps the store and its sync state together out of iPhone
///   backups and moves them aside together;
/// - `PhoneStatus` surfaces `needsUpdate` and `pendingMemoryIDs`.
@MainActor
final class PhoneSyncWiringTests: XCTestCase {
    private var wasReplicaEnabled = false
    private var folders: [URL] = []

    override func setUp() async throws {
        wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
    }

    override func tearDown() async throws {
        PhotoReplica.isEnabled = wasReplicaEnabled
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders.removeAll()
    }

    private func temporaryFolder() -> URL {
        let folder: URL = FileManager.default.temporaryDirectory
            .appending(path: "PhoneSyncWiringTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        folders.append(folder)
        return folder
    }

    // MARK: PhoneActions -> PhoneSyncWriter hooks (Goal 5)

    func testPhoneActionsReportsSavedAndDeletedKeysForMemoriesCommentsAndFavorites() async throws {
        var events: [(saved: Set<SyncRecordKey>, deleted: Set<SyncRecordKey>)] = []
        let session: PhoneSession = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            autosaveDelay: .seconds(60),
            onLocalSave: { (saved: Set<SyncRecordKey>, deleted: Set<SyncRecordKey>) in
                events.append((saved, deleted))
            }
        )
        let photoID = "D0028"

        // 1. Insert a new memory.
        XCTAssertTrue(session.actions.finishWriting("New phone memory.", for: photoID))
        let insertedMemory: Memory = try XCTUnwrap(ownMemory(for: photoID, in: session))
        XCTAssertEqual(events.last?.saved, [SyncRecordKey(.memory, insertedMemory.id)])
        XCTAssertEqual(events.last?.deleted, [])

        // 2. Edit the memory -> saves both memory and edit revision.
        XCTAssertTrue(session.actions.finishWriting("Edited phone memory.", for: photoID))
        let editedMemory: Memory = try XCTUnwrap(ownMemory(for: photoID, in: session))
        let revisionID: String = try XCTUnwrap(editedMemory.revisions.first?.id)
        XCTAssertEqual(
            events.last?.saved,
            [SyncRecordKey(.memory, editedMemory.id), SyncRecordKey(.memoryRevision, revisionID)]
        )
        XCTAssertEqual(events.last?.deleted, [])

        // 3. Add a comment -> saves comment.
        let comment: PhoneComment = try XCTUnwrap(session.actions.addComment("Phone comment.", to: editedMemory.id))
        XCTAssertEqual(events.last?.saved, [SyncRecordKey(.comment, comment.id)])
        XCTAssertEqual(events.last?.deleted, [])

        // 4. Delete own comment -> deletes comment.
        XCTAssertTrue(session.actions.deleteComment(id: comment.id))
        XCTAssertEqual(events.last?.saved, [])
        XCTAssertEqual(events.last?.deleted, [SyncRecordKey(.comment, comment.id)])

        // 5. Toggle favorite -> saves favorite.
        XCTAssertEqual(session.actions.toggleFavorite(for: photoID), true)
        let favoriteID: String = Favorite.recordID(mediaID: photoID, accountID: MomentsAccount.localID)
        XCTAssertEqual(events.last?.saved, [SyncRecordKey(.favorite, favoriteID)])
        XCTAssertEqual(events.last?.deleted, [])

        // 6. Delete the memory by clearing its text -> deletes memory AND its revisions.
        XCTAssertTrue(session.actions.finishWriting("   ", for: photoID))
        XCTAssertEqual(events.last?.saved, [])
        XCTAssertEqual(
            events.last?.deleted,
            [SyncRecordKey(.memory, editedMemory.id), SyncRecordKey(.memoryRevision, revisionID)]
        )
    }

    // MARK: End-to-end PhoneActions -> PhoneSyncWriter + SyncDeviceRegistry (Goal 5 / S1)

    func testPhoneActionsPushesThroughPhoneSyncWriterWithFormatStampAndIOSDeviceEntry() async throws {
        let server = InMemorySyncServer()
        let folder: URL = temporaryFolder()
        let ownerAccount = "_synthetic-owner"
        let partnerAccount = "_synthetic-partner"
        let now = Date(timeIntervalSince1970: 1_700_000_500)

        // Seed the shared zone with a trip and photo from his Mac.
        let trip = SyncRecord(type: .trip, id: "t1", fields: ["name": .string("Shared"), "updatedAt": .date(now)])
        let photo = SyncRecord(type: .mediaItem, id: "m1", fields: [
            "kindRaw": .string("photo"),
            "tripID": .reference("t1"),
            "ownerAccountID": .string(ownerAccount),
            "updatedAt": .date(now)
        ])
        let wireAccounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        for rec in [trip, photo] {
            var wire = wireAccounts.toWire(rec)
            wire.fields[SyncSchema.idField] = .string(wire.id)
            wire = SyncFormat.stamped(wire, format: SyncFormat.current)
            _ = server.save(wire, recordName: SyncRecordName.make(type: wire.type, id: wire.id), systemFields: nil)
        }

        // Open an iPhone session backed by SwiftData + PhoneSyncWriter + SyncDeviceRegistry.
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let syncStore = SwiftDataSyncStore(
            context: container.mainContext,
            accounts: wireAccounts,
            orphans: SyncOrphanLinks(file: nil)
        )
        let syncState = try SyncStateStore(folder: folder.appending(path: "phone-sync"))
        let coordinator = SyncCoordinator(accounts: wireAccounts, state: syncState, database: .privateDatabase, local: syncStore)
        let registry = SyncDeviceRegistry(
            file: syncState.deviceListFile,
            deviceID: "ios-test-device",
            appVersion: "0.11.0 (1)"
        )
        XCTAssertEqual(registry.platform, "iOS")
        coordinator.formats = registry
        let writer = PhoneSyncWriter(coordinator: coordinator, zone: .shared)
        let driver = InMemorySyncDriver(coordinator: coordinator, server: server)

        // Initial fetch brings the shared photo and completes device-list discovery.
        driver.fetch()
        try syncStore.save()
        writer.catchUp(localRecords: try syncStore.allRecordsWithoutPreviews())

        let store = LibraryStore()
        let notes = PhotoNoteService(makeOrganizers: { [] })
        let actions = PhoneActions(
            store: store,
            context: container.mainContext,
            notes: notes,
            autosaveDelay: .seconds(60),
            onLocalSave: { (saved: Set<SyncRecordKey>, deleted: Set<SyncRecordKey>) in
                writer.saved(saved, deleted: deleted)
            }
        )

        // Write a memory, comment and favorite through PhoneActions.
        XCTAssertTrue(actions.finishWriting("Hello from iPhone", for: "m1"))
        let memory: Memory = try XCTUnwrap(try container.mainContext.fetch(FetchDescriptor<Memory>()).first)
        let comment: PhoneComment = try XCTUnwrap(actions.addComment("Phone reply", to: memory.id))
        XCTAssertEqual(actions.toggleFavorite(for: "m1"), true)

        driver.send(now: now)
        XCTAssertTrue(coordinator.pending.isEmpty)
        XCTAssertTrue(server.deviceRecordNames.contains("device-ios-test-device"))

        let memWire = try XCTUnwrap(server.record(type: .memory, recordName: SyncRecordName.make(type: .memory, id: memory.id)))
        let comWire = try XCTUnwrap(server.record(type: .comment, recordName: SyncRecordName.make(type: .comment, id: comment.id)))
        let favWireID = wireAccounts.wireID(Favorite.recordID(mediaID: "m1", accountID: MomentsAccount.localID), type: .favorite)
        let favWire = try XCTUnwrap(server.record(type: .favorite, recordName: SyncRecordName.make(type: .favorite, id: favWireID)))

        let expectedFormat = try XCTUnwrap(registry.writeFormat(now: now))
        XCTAssertEqual(SyncFormat.format(of: memWire), expectedFormat)
        XCTAssertEqual(SyncFormat.format(of: comWire), expectedFormat)
        XCTAssertEqual(SyncFormat.format(of: favWire), expectedFormat)
    }

    // MARK: iOS push-only defaults and PhoneStatus (Goal 5)

    func testSharingControllerDefaultsToPhonePushOnlyOnIOSAndNeverSavesZone() {
        let controller = SharingController()
        XCTAssertTrue(controller.phonePushOnly)
        XCTAssertFalse(
            CloudSyncEngine.shouldQueueZoneSave(
                scope: .privateDatabase,
                hasSavedEngineState: false,
                zonePendingDeletion: false,
                phonePushOnly: controller.phonePushOnly
            )
        )
        let facts = PhoneStatus.facts(
            connection: .connected,
            accountHint: .signedIn,
            phase: .shared(isOwner: true),
            joining: nil,
            sync: CloudSyncEngine.Status(pendingCount: 2, needsUpdate: true, pendingMemoryIDs: ["mem-1"]),
            isOnline: true
        )
        XCTAssertTrue(facts.needsUpdate)
        XCTAssertEqual(facts.unsent, 2)
    }

    // MARK: Library and sync state stay out of backups together (Goal 6)

    func testPhoneLibraryAndSyncStateShareOneBackupExcludedFolder() throws {
        let library = PhoneLibrary(folder: temporaryFolder())
        try library.prepare()
        XCTAssertTrue(library.isExcludedFromBackup)
        XCTAssertEqual(
            library.storeURL.deletingLastPathComponent().standardizedFileURL,
            library.syncStateURL.deletingLastPathComponent().standardizedFileURL,
            "the store and its Sync folder live under the same backup-excluded folder"
        )
        XCTAssertEqual(
            SharingController.stateRoot(storeFolder: library.folder).standardizedFileURL,
            library.syncStateURL.standardizedFileURL
        )

        let deviceID: String = SharingController.loadDeviceID(root: library.syncStateURL)
        XCTAssertNotNil(UUID(uuidString: deviceID))
        let deviceFile: URL = SyncStateStore.deviceIdentityFile(root: library.syncStateURL)
        let values: URLResourceValues = try deviceFile.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    // MARK: Helpers

    private func ownMemory(for photoID: String, in session: PhoneSession) throws -> Memory? {
        let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == photoID })
        return try session.container.mainContext.fetch(descriptor).first?.ownMemory
    }
}
