import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Temp directories only: these tests never touch the user's store.
@MainActor
final class StoreRecoveryTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        let temp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let candidate = temp.appending(path: "moments-recovery-\(UUID().uuidString)", directoryHint: .isDirectory)
        guard candidate.resolvingSymlinksInPath().deletingLastPathComponent().path == temp.path else {
            throw CocoaError(.fileWriteNoPermission)
        }
        folder = candidate
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    func testCorruptLibraryRestartsWithoutDeletingUnchangedOwnZone() throws {
        let url = folder.appending(path: "Moments.store")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: folder.lastPathComponent))
        defer { defaults.removePersistentDomain(forName: folder.lastPathComponent) }
        let accounts = SyncAccountMap(currentAccountID: "_owner", partnerAccountID: "_partner")
        let account = SyncStateStore.accountFolder(root: folder.appending(path: "Sync"), accountID: "_owner")
        let own = SyncStateStore.engineFolder(accountFolder: account, space: .own)
        let shared = SyncStateStore.engineFolder(accountFolder: account, role: .owner)
        let settings = SyncStateStore.Settings(scope: .selectedTrips(["one"]), partnerAccountID: "_partner", role: .owner)
        let server = ["one", "two"].map { id in
            SyncRecord(type: .trip, id: id, fields: ["name": .string(id), "updatedBy": .string("_owner")])
        }
        do {
            try SyncStateStore(folder: account).saveSettings(settings)
            try SyncStateStore(folder: shared).saveEngineState(Data([1]), for: .privateDatabase)
            let state = try SyncStateStore(folder: own)
            for record in server {
                state.setBase(record, recordName: record.id, systemFields: nil, recordChangeTag: "unchanged")
            }
            try state.flushBases()
            try state.saveEngineState(Data([1]), for: .privateDatabase)
        }
        try Data("synthetic corrupt store".utf8).write(to: url)
        XCTAssertNotNil(try MomentsPersistence.openWithRecovery(url: url, notices: defaults).recovery)
        let sharedState = try SyncStateStore(folder: shared)
        XCTAssertNil(sharedState.engineState(for: .privateDatabase))
        XCTAssertTrue(sharedState.isCatchingUpAfterRestore)

        // An unchanged zone returns no delta for the old cursor. Without one,
        // deliver the full listing in two pages with a relaunch in between.
        for page in server.indices {
            let container = try MomentsPersistence.openWithRecovery(url: url, notices: defaults).container
            let local = SwiftDataSyncStore(context: container.mainContext, accounts: accounts, orphans: SyncOrphanLinks(file: nil))
            let state = try SyncStateStore(folder: own)
            let sync = SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, space: .own, local: local)
            XCTAssertEqual(state.loadAccountSettings(), settings)
            let cursor = state.engineState(for: .privateDatabase)
            XCTAssertEqual(cursor, page == 0 ? nil : Data([2]))
            let resumed = cursor == Data([1])
            if page == 0 { XCTAssertTrue(state.allBaseKeys().isEmpty) }
            sync.zoneIsComplete = resumed || page == server.count - 1
            if !resumed {
                let record = server[page]
                sync.fetched(record, recordName: record.id, systemFields: nil, recordChangeTag: "unchanged")
                try local.save()
            }
            let records = try local.allRecords()
            let keys = Set(records.map(\.key))
            _ = try sync.finishCatchingUpAfterRestore(localRecords: records, sharedKeys: keys, saveLibrary: local.save)
            sync.updateSharedKeys(keys)
            sync.reconcile(localRecords: records)
            XCTAssertEqual(sync.outgoingBatch(deletesOnly: true), [])
            XCTAssertEqual(state.isCatchingUpAfterRestore, page == 0)
            try sync.flush(force: true)
            if !resumed { try state.saveEngineState(Data([2]), for: .privateDatabase) }
        }
        let reopened = try MomentsPersistence.openWithRecovery(url: url, notices: defaults).container
        XCTAssertEqual(try reopened.mainContext.fetch(FetchDescriptor<Trip>()).map(\.id).sorted(), ["one", "two"])
    }

    func testSyncResetFailureStopsBeforeQuarantine() throws {
        let url = folder.appending(path: "Moments.store")
        let bytes = Data("synthetic corrupt store".utf8)
        try bytes.write(to: url)
        try Data().write(to: folder.appending(path: "Sync"))
        XCTAssertThrowsError(try MomentsPersistence.openWithRecovery(url: url))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appending(path: "Backups").path))
    }

    func testRecoveryMarkPrecedesQuarantineAndBlocksQueuedDeletesUntilSaved() throws {
        let url = folder.appending(path: "Moments.store")
        let root = folder.appending(path: "Sync")
        let account = SyncStateStore.accountFolder(root: root, accountID: "_owner")
        let own = SyncStateStore.engineFolder(accountFolder: account, space: .own)
        try SyncStateStore(folder: own).saveEngineState(Data([1]), for: .privateDatabase)
        try Data("synthetic corrupt store".utf8).write(to: url)
        try Data().write(to: folder.appending(path: "Backups"))
        XCTAssertThrowsError(try MomentsPersistence.openWithRecovery(url: url))

        // Simulate a relaunch before the first store file could move.
        let state = try SyncStateStore(folder: own)
        XCTAssertTrue(state.isCatchingUpAfterRestore)
        XCTAssertNil(state.engineState(for: .privateDatabase))
        let sync = SyncCoordinator(
            accounts: SyncAccountMap(currentAccountID: "_owner", partnerAccountID: "_partner"),
            state: state, database: .privateDatabase, space: .own, local: InMemorySyncLocalStore()
        )
        let trip = SyncRecord(type: .trip, id: "one")
        state.setBase(trip, recordName: trip.id, systemFields: nil)
        sync.localRecordDeleted(trip.key)
        XCTAssertFalse(sync.pending.isEmpty)
        XCTAssertEqual(sync.pendingRecordNames(), [])
        XCTAssertEqual(sync.outgoingBatch(deletesOnly: true), [])
        sync.zoneIsComplete = true
        XCTAssertThrowsError(try sync.finishCatchingUpAfterRestore(localRecords: [], sharedKeys: []) {
            throw CocoaError(.fileWriteUnknown)
        })
        XCTAssertEqual(sync.outgoingBatch(), [])
        _ = try sync.finishCatchingUpAfterRestore(localRecords: [], sharedKeys: [])
        XCTAssertEqual(sync.pendingRecordNames(), [.delete(recordName: trip.id)])
    }

    func testUnreadableStoreIsBackedUpByteForByteAndAFreshStoreOpens() throws {
        let storeURL = folder.appending(path: "Moments.store")
        let garbage = Data("synthetic corrupt store bytes".utf8)
        let walBytes = Data("synthetic wal".utf8)
        try garbage.write(to: storeURL)
        try walBytes.write(to: folder.appending(path: "Moments.store-wal"))
        let support = folder.appending(path: ".Moments_SUPPORT/_EXTERNAL_DATA", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try Data("synthetic blob".utf8).write(to: support.appending(path: "blob"))

        let defaults = try XCTUnwrap(UserDefaults(suiteName: "moments-recovery-\(UUID().uuidString)"))
        XCTAssertTrue(MomentsPersistence.isProvablyCorrupt(storeURL))
        let opened = try MomentsPersistence.openWithRecovery(url: storeURL, now: Date(timeIntervalSince1970: 1_767_225_600), notices: defaults)
        let recovery = try XCTUnwrap(opened.recovery)
        XCTAssertEqual(defaults.string(forKey: StoreRecoveryNotice.defaultsKey), recovery.backupFolder.path)

        XCTAssertEqual(recovery.backupFolder.deletingLastPathComponent().lastPathComponent, "Backups")
        XCTAssertEqual(try Data(contentsOf: recovery.backupFolder.appending(path: "Moments.store")), garbage)
        XCTAssertEqual(try Data(contentsOf: recovery.backupFolder.appending(path: "Moments.store-wal")), walBytes)
        XCTAssertTrue(FileManager.default.fileExists(atPath: recovery.backupFolder.appending(path: ".Moments_SUPPORT/_EXTERNAL_DATA/blob").path))

        // The fresh store at the normal path works.
        let context = opened.container.mainContext
        context.insert(MediaItem(id: "synthetic-after-recovery"))
        try context.save()
        XCTAssertEqual(try context.fetch(FetchDescriptor<MediaItem>()).map(\.id), ["synthetic-after-recovery"])

    }

    func testReadableLegacyStoreWithRealDataIsNeverMoved() throws {
        let storeURL = folder.appending(path: "Moments.store")
        do {
            let legacy = try MomentsPersistence.makeV1Container(url: storeURL)
            legacy.mainContext.insert(SchemaV1.MediaItem(id: "synthetic-legacy-real", source: .file))
            try legacy.mainContext.save()
        }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "moments-recovery-\(UUID().uuidString)"))
        XCTAssertFalse(MomentsPersistence.isProvablyCorrupt(storeURL))
        XCTAssertThrowsError(try MomentsPersistence.openWithRecovery(url: storeURL, notices: defaults)) { error in
            XCTAssertEqual(error as? MomentsStoreError, .protectedLegacyStore)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: storeURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appending(path: "Backups").path))
        XCTAssertNil(defaults.string(forKey: StoreRecoveryNotice.defaultsKey))
    }

    func testNoticeKeepsEveryPendingBackup() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "moments-recovery-\(UUID().uuidString)"))
        StoreRecoveryNotice.record(StoreRecovery(backupFolder: folder.appending(path: "Backups/one")), in: defaults)
        StoreRecoveryNotice.record(StoreRecovery(backupFolder: folder.appending(path: "Backups/two")), in: defaults)
        let paths = defaults.string(forKey: StoreRecoveryNotice.defaultsKey)?.split(separator: "\n").map(String.init) ?? []
        XCTAssertEqual(paths.map { URL(fileURLWithPath: $0).lastPathComponent }, ["one", "two"])
    }

    func testReadableStoreOpensWithoutBackup() throws {
        let storeURL = folder.appending(path: "Moments.store")
        _ = try MomentsPersistence.makeContainer(url: storeURL)
        let opened = try MomentsPersistence.openWithRecovery(url: storeURL)
        XCTAssertNil(opened.recovery)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appending(path: "Backups").path))
    }

    func testFailedBackupLeavesTheStoreInPlaceAndRethrows() throws {
        let storeURL = folder.appending(path: "Moments.store")
        let garbage = Data("synthetic corrupt store bytes".utf8)
        try garbage.write(to: storeURL)
        // A file named "Backups" makes the backup folder impossible to create.
        try Data().write(to: folder.appending(path: "Backups"))

        XCTAssertThrowsError(try MomentsPersistence.openWithRecovery(url: storeURL))
        XCTAssertEqual(try Data(contentsOf: storeURL), garbage)
    }
}
