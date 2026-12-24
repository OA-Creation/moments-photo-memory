import CryptoKit
import MomentsCore
import SQLite3
import SwiftData
import XCTest
@testable import Moments

/// Backups and restores on temporary folders with synthetic data only: these
/// tests never touch the user's store, defaults or Application Support.
@MainActor
final class LibraryBackupTests: XCTestCase {
    private var folder: URL!
    private var location: LibraryLocation!
    private var defaults: UserDefaults!
    private var suiteName: String!
    private let origin = Date(timeIntervalSince1970: 1_790_000_000)

    override func setUpWithError() throws {
        let temp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let candidate = temp.appending(path: "moments-backup-\(UUID().uuidString)", directoryHint: .isDirectory)
        guard candidate.resolvingSymlinksInPath().deletingLastPathComponent().path == temp.path else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: false)
        folder = candidate
        location = LibraryLocation(storeURL: folder.appending(path: "Moments.store"), correctionLogURL: folder.appending(path: "trip-corrections.jsonl"))
        suiteName = "moments-backup-\(UUID().uuidString)"
        defaults = try XCTUnwrap(temporaryDefaults(suiteName))
    }

    override func tearDownWithError() throws {
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    /// Writes synthetic photos and memories into the on-disk test store and
    /// closes it again.
    private func addItems(_ ids: [String], memory: String? = nil) throws {
        let container: ModelContainer = try MomentsPersistence.makeContainer(url: location.storeURL)
        let context = container.mainContext
        for id in ids {
            let item = MediaItem(id: id)
            context.insert(item)
            if let memory {
                context.insert(Memory(text: memory, mediaItem: item))
            }
        }
        try context.save()
    }

    /// Puts a library holding synthetic photos at the test store with no
    /// container attached to it: the photos are written into a scratch
    /// store, which is copied into place the way a backup copies one. A
    /// container closes its SQLite connection when the system gets to it,
    /// and that close folds the log into the store at the real time, so the
    /// store's modification time would not stay as a test sets it.
    private func placeDetachedStore(_ ids: [String]) throws {
        let scratch = folder.appending(path: "scratch", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let scratchStore = scratch.appending(path: "Moments.store")
        let container: ModelContainer = try MomentsPersistence.makeContainer(url: scratchStore)
        for id in ids {
            container.mainContext.insert(MediaItem(id: id))
        }
        try container.mainContext.save()
        try LibraryBackup.copyDatabase(from: scratchStore, to: location.storeURL)
    }

    private func storedIDs(at url: URL) throws -> [String] {
        let container: ModelContainer = try MomentsPersistence.makeContainer(url: url)
        let items: [MediaItem] = try container.mainContext.fetch(FetchDescriptor<MediaItem>())
        return items.map(\.id).sorted()
    }

    func testBackupIsACompleteOpenableCopyWithCounts() throws {
        try addItems(["synthetic-a", "synthetic-b"], memory: "synthetic memory")
        try Data("{\"synthetic\":1}\n".utf8).write(to: location.correctionLogURL)
        defaults.set(["synthetic-a"], forKey: TripAssignmentLocks.defaultsKey)

        let backup = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults, now: origin)

        let manifest = try XCTUnwrap(LibraryBackup.readManifest(in: backup))
        XCTAssertEqual(manifest.kind, .daily)
        XCTAssertEqual(manifest.schemaVersion, LibraryBackup.currentSchemaVersion)
        XCTAssertEqual(manifest.photoCount, 2)
        XCTAssertEqual(manifest.memoryCount, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.appending(path: "trip-corrections.jsonl").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.appending(path: "Moments.store-wal").path), "a backup is one self-contained file")
        let shm = backup.appending(path: "Moments.store-shm")
        XCTAssertFalse(FileManager.default.fileExists(atPath: shm.path))
        XCTAssertEqual(try storedIDs(at: backup.appending(path: "Moments.store")), ["synthetic-a", "synthetic-b"])
        XCTAssertEqual(LibraryBackup.list(location: location).map(\.folderName), [backup.lastPathComponent])
    }

    func testDrawnFilmsTravelWithABackupAndNewerOnesStay() throws {
        try addItems(["synthetic-a"])
        let shelf = DrawnFilmShelf(library: location.folder)
        func draw(_ started: Double) throws -> DrawnFilmShelf.Making {
            let making = DrawnFilmShelf.Making(chapterID: "synthetic-trip", filmID: UUID(), startedAt: Date(timeIntervalSince1970: started), photoIDs: ["p1": "synthetic-a"], model: "test-film-model")
            try shelf.save(making)
            try Data("{}".utf8).write(to: shelf.folder(chapterID: making.chapterID, filmID: making.filmID).appending(path: "film.json"))
            return making
        }
        let old = try draw(1)
        let backup = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults, now: origin)
        shelf.remove(old)
        let new = try draw(2)

        try LibraryBackup.scheduleRestore(from: backup, location: location)
        let notice = try XCTUnwrap(LibraryBackup.performPendingRestore(location: location, defaults: defaults))
        XCTAssertNil(notice.failure)
        XCTAssertEqual(shelf.films(of: "synthetic-trip"), [new, old])
        let list: URL = shelf.folder(chapterID: "synthetic-trip", filmID: old.filmID).appending(path: "film.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: list.path))
    }

    func testBackupWhileTheStoreIsOpenSeesSavedChanges() throws {
        let container: ModelContainer = try MomentsPersistence.makeContainer(url: location.storeURL)
        container.mainContext.insert(MediaItem(id: "synthetic-open"))
        try container.mainContext.save()

        let backup = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults, now: origin)
        XCTAssertEqual(LibraryBackup.readManifest(in: backup)?.photoCount, 1)
        // The live store keeps working after the copy.
        container.mainContext.insert(MediaItem(id: "synthetic-after"))
        XCTAssertNoThrow(try container.mainContext.save())
    }

    func testDailyBackupRunsOncePerDayAndOnlyWhenChanged() throws {
        // The test sets the store's times itself, so nothing else may write
        // the store meanwhile: no container stays attached to it.
        try placeDetachedStore(["synthetic-a"])
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        // Noon on a day a year from now keeps every time below apart from
        // the real time, and the 10 minutes on the same day.
        let origin = calendar.startOfDay(for: Date.now.addingTimeInterval(365 * 86_400)).addingTimeInterval(12 * 3_600)
        // The store files were last written just before the first backup.
        try setStoreModified(origin.addingTimeInterval(-60))

        let first = try LibraryBackup.backUpDailyIfDue(location: location, defaults: defaults, now: origin, calendar: calendar)
        XCTAssertNotNil(first)
        let sameDay = try LibraryBackup.backUpDailyIfDue(location: location, defaults: defaults, now: origin.addingTimeInterval(600), calendar: calendar)
        XCTAssertNil(sameDay)
        let nextDay = origin.addingTimeInterval(86_400 * 2)
        // Opening the store for the copy may touch its log; the times say
        // what the library's own writes would.
        try setStoreModified(origin.addingTimeInterval(-60.4))
        let unchanged = try LibraryBackup.backUpDailyIfDue(location: location, defaults: defaults, now: nextDay, calendar: calendar)
        XCTAssertNil(unchanged, "an unchanged library is not copied again")
        try setStoreModified(nextDay.addingTimeInterval(-5))
        let changed = try LibraryBackup.backUpDailyIfDue(location: location, defaults: defaults, now: nextDay, calendar: calendar)
        XCTAssertNotNil(changed)
        XCTAssertEqual(LibraryBackup.list(location: location).count, 2)
    }

    private func setStoreModified(_ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: location.storeURL.path)
        let walPath = location.storeURL.path + "-wal"
        if FileManager.default.fileExists(atPath: walPath) {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: walPath)
        }
    }

    func testOldDailyBackupsArePrunedButOthersStay() throws {
        try addItems(["synthetic-a"])
        try LibraryBackup.makeBackup(.beforeRestore, location: location, defaults: defaults, now: origin)
        for day in 0..<(BackupPolicy.dailyKeep + 2) {
            let date: Date = origin.addingTimeInterval(Double(day + 1) * 86_400)
            try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults, now: date)
        }
        let entries: [BackupEntry] = LibraryBackup.list(location: location)
        XCTAssertEqual(entries.filter { $0.manifest.kind == .daily }.count, BackupPolicy.dailyKeep)
        XCTAssertEqual(entries.filter { $0.manifest.kind == .beforeRestore }.count, 1)
        let oldestDaily: Date? = entries.filter { $0.manifest.kind == .daily }.map(\.manifest.createdAt).min()
        XCTAssertEqual(oldestDaily, origin.addingTimeInterval(3 * 86_400))
    }

    func testReplicaFullyReadsTheRestoredLibrary() async throws {
        try addItems(["restored-photo"])
        let backup = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults, now: origin)
        try addItems(["newer-photo"])
        try LibraryBackup.scheduleRestore(from: backup, location: location)
        let notice = try XCTUnwrap(LibraryBackup.performPendingRestore(location: location, defaults: defaults))
        XCTAssertNil(notice.failure)

        let enabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
        defer { PhotoReplica.isEnabled = enabled }
        let container = try MomentsPersistence.makeContainer(url: location.storeURL)
        let replica = PhotoReplica()
        replica.start(container: container)
        let deadline = Date().addingTimeInterval(5)
        while !replica.isCurrent && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(replica.isCurrent)
        XCTAssertGreaterThan(replica.fullReads, 0)
        XCTAssertNotNil(replica.record(for: "restored-photo"))
        XCTAssertNil(replica.record(for: "newer-photo"))
    }

    func testRestoreRejectsNewerSnapshotWithSamePhotoIDAndCount() async throws {
        let enabled = PhotoReplica.isEnabled
        let snapshots = PhotoReplica.usesSnapshot
        let settle = PhotoReplica.snapshotSettleSeconds
        PhotoReplica.isEnabled = true
        PhotoReplica.usesSnapshot = true
        PhotoReplica.snapshotSettleSeconds = 0
        defer {
            PhotoReplica.isEnabled = enabled
            PhotoReplica.usesSnapshot = snapshots
            PhotoReplica.snapshotSettleSeconds = settle
        }

        let id = "same-photo"
        func openReplica() async throws -> PhotoReplica {
            let container = try MomentsPersistence.makeContainer(url: location.storeURL)
            let replica = PhotoReplica()
            replica.start(container: container)
            let deadline = Date().addingTimeInterval(5)
            while !replica.isCurrent && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(replica.isCurrent)
            return replica
        }
        func saveTitle(_ title: String) throws {
            let container = try MomentsPersistence.makeContainer(url: location.storeURL)
            let context = container.mainContext
            let photo = try XCTUnwrap(context.fetch(FetchDescriptor<MediaItem>()).first)
            photo.title = title
            try context.save()
        }

        try addItems([id])
        try saveTitle("Original")
        let backup = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults, now: origin)
        try saveTitle("Newer")
        do {
            let newer = try await openReplica()
            XCTAssertEqual(newer.record(for: id)?.title, "Newer")
            let written = await newer.writeSnapshotNow()
            XCTAssertTrue(written, newer.lastSnapshotWriteFailure ?? "")
        }

        try LibraryBackup.scheduleRestore(from: backup, location: location)
        let notice = try XCTUnwrap(LibraryBackup.performPendingRestore(location: location, defaults: defaults))
        XCTAssertNil(notice.failure)
        let restored = try await openReplica()
        XCTAssertEqual(restored.snapshotsDropped, 1)
        XCTAssertEqual(restored.snapshotsRead, 0)
        // SwiftData can reject a newer token or return no matching transaction.
        let reason = try XCTUnwrap(restored.lastSnapshotDropReason)
        XCTAssertTrue(["its history position is gone", "its history position cannot be read"].contains(reason), reason)
        XCTAssertEqual(restored.fullReads, 1)
        XCTAssertEqual(restored.record(for: id)?.title, "Original")
    }

    /// Restoring the oldest of the kept "before restore" copies: saving the
    /// current library first must not prune the very backup being restored.
    func testRestoringTheOldestBeforeRestoreCopyKeepsIt() throws {
        try addItems(["synthetic-a"])
        let oldest = try LibraryBackup.makeBackup(.beforeRestore, location: location, defaults: defaults, now: origin)
        try addItems(["synthetic-b"])
        for index in 1..<BackupPolicy.beforeRestoreKeep {
            let date: Date = origin.addingTimeInterval(Double(index) * 86_400)
            try LibraryBackup.makeBackup(.beforeRestore, location: location, defaults: defaults, now: date)
        }
        try LibraryBackup.scheduleRestore(from: oldest, location: location)
        let later: Date = origin.addingTimeInterval(30 * 86_400)
        let notice = try XCTUnwrap(LibraryBackup.performPendingRestore(location: location, defaults: defaults, now: later))
        XCTAssertNil(notice.failure)
        XCTAssertEqual(try storedIDs(at: location.storeURL), ["synthetic-a"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldest.path), "the restored backup is still there")
    }

    /// External-storage blobs (face crops) travel with the backup and come
    /// back with a restore.
    func testExternalStorageIsBackedUpAndRestored() throws {
        let crop = Data((0..<400_000).map { (index: Int) -> UInt8 in UInt8(index % 251) })
        do {
            let container: ModelContainer = try MomentsPersistence.makeContainer(url: location.storeURL)
            let face = FaceObservation(id: "synthetic-face", mediaID: "synthetic-a", rect: (x: 0.1, y: 0.1, w: 0.2, h: 0.2), embedding: Data(repeating: 7, count: 300_000), cropData: crop, quality: 0.9)
            container.mainContext.insert(MediaItem(id: "synthetic-a"))
            container.mainContext.insert(face)
            try container.mainContext.save()
        }
        let backup = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults, now: origin)
        // The live library loses its faces; the restore brings them back.
        do {
            let container: ModelContainer = try MomentsPersistence.makeContainer(url: location.storeURL)
            for face in try container.mainContext.fetch(FetchDescriptor<FaceObservation>()) { container.mainContext.delete(face) }
            try container.mainContext.save()
        }
        try LibraryBackup.scheduleRestore(from: backup, location: location)
        XCTAssertNil(LibraryBackup.performPendingRestore(location: location, defaults: defaults)?.failure)
        let container: ModelContainer = try MomentsPersistence.makeContainer(url: location.storeURL)
        let faces: [FaceObservation] = try container.mainContext.fetch(FetchDescriptor<FaceObservation>())
        XCTAssertEqual(faces.map(\.id), ["synthetic-face"])
        XCTAssertEqual(faces.first?.cropData, crop)
    }

    private func currentWALSnapshot(_ id: String, in directory: URL, checkpoint: String? = nil) throws {
        let fm = FileManager.default
        let source = folder.appending(path: UUID().uuidString).appending(path: "Moments.store")
        let container = try MomentsPersistence.makeContainer(url: source)
        let item = MediaItem(id: checkpoint ?? id)
        if checkpoint != nil {
            container.mainContext.insert(item)
            try container.mainContext.save()
        }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(source.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil), SQLITE_OK)
        if checkpoint == nil { container.mainContext.insert(item) }
        item.id = id
        try container.mainContext.save()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        for suffix in ["", "-wal"] {
            let target = directory.appending(path: "Moments.store" + suffix)
            if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
            try fm.copyItem(at: URL(fileURLWithPath: source.path + suffix), to: target)
        }
    }

    func testIncomingWALCannotStandInForLostOriginalDuringRollback() throws {
        let fm = FileManager.default
        let staging = folder.appending(path: ".restore-staging-new")
        try currentWALSnapshot("old", in: folder)
        try currentWALSnapshot("new", in: staging)
        try fm.createDirectory(at: location.ownVoiceMemoriesFolder, withIntermediateDirectories: true)
        try fm.createDirectory(at: staging.appending(path: LibraryBackup.restoreOwnVoiceEntryName), withIntermediateDirectories: false)
        let parked = folder.appending(path: "parked")
        var originalWAL: URL?
        XCTAssertThrowsError(try LibraryBackup.swapIn(staging: staging, location: location) { from, to in
            if to.path == location.storeURL.path {
                try fm.moveItem(at: XCTUnwrap(originalWAL), to: parked)
                throw CocoaError(.fileWriteUnknown)
            }
            try fm.moveItem(at: from, to: to)
            if from.path == location.storeURL.path + "-wal" { originalWAL = to }
        })
        XCTAssertTrue(fm.fileExists(atPath: parked.path))
        for _ in 0..<2 {
            XCTAssertThrowsError(try LibraryBackup.cleanUpLeftovers(location: location))
            XCTAssertFalse(fm.fileExists(atPath: location.storeURL.path))
        }
        let wal = try XCTUnwrap(originalWAL)
        try fm.moveItem(at: parked, to: wal)
        // Interrupt again after the original WAL returns but before the
        // database does. The next launch must keep that WAL this time.
        let voice = wal.deletingLastPathComponent().appending(path: LibraryBackup.restoreOwnVoiceEntryName)
        try fm.moveItem(at: voice, to: parked)
        try fm.createSymbolicLink(at: voice, withDestinationURL: parked)
        XCTAssertThrowsError(try LibraryBackup.cleanUpLeftovers(location: location))
        XCTAssertFalse(fm.fileExists(atPath: wal.path))
        XCTAssertTrue(fm.fileExists(atPath: location.storeURL.path + "-wal"))
        XCTAssertFalse(fm.fileExists(atPath: location.storeURL.path))
        try fm.removeItem(at: voice)
        try fm.moveItem(at: parked, to: voice)
        try LibraryBackup.cleanUpLeftovers(location: location)
        XCTAssertEqual(try storedIDs(at: location.storeURL), ["old"])
    }

    private func assertRestoreRejected(_ backup: URL) throws {
        let original = try Data(contentsOf: location.storeURL)
        let (_, engine, _) = try makeSharingState(accountID: "synthetic")
        defaults.set("live", forKey: TripCorrectionLog.editorKey)
        try LibraryBackup.scheduleRestore(from: backup, location: location)
        let notice = try XCTUnwrap(LibraryBackup.performPendingRestore(location: location, defaults: defaults))
        XCTAssertNotNil(notice.failure)
        XCTAssertEqual(try Data(contentsOf: location.storeURL), original)
        XCTAssertEqual(defaults.string(forKey: TripCorrectionLog.editorKey), "live")
        XCTAssertEqual(try SyncStateStore(folder: engine).engineState(for: .privateDatabase), Data("synthetic engine state".utf8))
        XCTAssertEqual(LibraryBackup.list(location: location).count, 1)
    }

    private func fingerprint(_ file: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: file)
        return ["size": data.count, "sha256": SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()]
    }

    private func setInventory(_ backup: URL, names: [String]?) throws {
        let url = backup.appending(path: BackupManifest.fileName)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        json["storeFiles"] = try names.map { names in
            try Dictionary(uniqueKeysWithValues: names.map { ($0, try fingerprint(backup.appending(path: $0))) })
        }
        try JSONSerialization.data(withJSONObject: json).write(to: url)
    }

    private func verifiedPair() throws -> URL {
        try placeDetachedStore(["live"])
        let backup = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults)
        try currentWALSnapshot("wal-wanted", in: backup, checkpoint: "wanted")
        try setInventory(backup, names: ["Moments.store", "Moments.store-wal"])
        return backup
    }

    func testBackupRecordsOnlyCheckpointedDatabaseAndDigest() throws {
        try addItems(["wanted"])
        let backup = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults)
        let data = try Data(contentsOf: backup.appending(path: BackupManifest.fileName))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let expected = ["Moments.store": try fingerprint(backup.appending(path: "Moments.store"))]
        XCTAssertEqual(json["storeFiles"] as? NSDictionary, expected as NSDictionary)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.appending(path: "Moments.store-wal").path))
    }

    func testInventoryRejectsWrongSizeOrDigestIndependently() throws {
        let backup = try verifiedPair()
        let original = try XCTUnwrap(LibraryBackup.readManifest(in: backup))
        for name in ["Moments.store", "Moments.store-wal"] {
            let entry = try XCTUnwrap(original.storeFiles?[name])
            for invalid in [
                BackupManifest.StoreFile(size: entry.size + 1, sha256: entry.sha256),
                BackupManifest.StoreFile(size: entry.size, sha256: String(repeating: "0", count: 64))
            ] {
                var changed = original
                changed.storeFiles?[name] = invalid
                try changed.encoded().write(to: backup.appending(path: BackupManifest.fileName))
                try assertRestoreRejected(backup)
            }
        }
    }

    func testForeignWALWithEmptyJournalCannotReplaceVerifiedPair() throws {
        try checkForeignWAL(emptyJournal: true)
    }

    func testForeignWALCannotReplaceVerifiedPair() throws {
        try checkForeignWAL(emptyJournal: false)
    }

    private func checkForeignWAL(emptyJournal: Bool) throws {
        let backup = try verifiedPair()
        let other = folder.appending(path: "foreign")
        try currentWALSnapshot("foreign", in: other, checkpoint: "wanted")
        let wal = backup.appending(path: "Moments.store-wal")
        let foreign = try Data(contentsOf: other.appending(path: "Moments.store-wal"))
        XCTAssertEqual(try Data(contentsOf: wal).count, foreign.count)
        try foreign.write(to: wal)
        if emptyJournal { try Data().write(to: backup.appending(path: "Moments.store-journal")) }
        try assertRestoreRejected(backup)
        XCTAssertEqual(try storedIDs(at: location.storeURL), ["live"])
    }

    private func assertCheckpointRestored(_ backup: URL) throws {
        try LibraryBackup.scheduleRestore(from: backup, location: location)
        let notice = try XCTUnwrap(LibraryBackup.performPendingRestore(location: location, defaults: defaults))
        XCTAssertNil(notice.failure)
        for suffix in ["-wal", "-shm", "-journal"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: location.storeURL.path + suffix))
        }
        XCTAssertEqual(try storedIDs(at: location.storeURL), ["wanted"])
    }

    func testLegacyManifestRestoresCheckpointIgnoringWAL() throws {
        let backup = try verifiedPair()
        try setInventory(backup, names: nil)
        try assertCheckpointRestored(backup)
    }

    func testUnlistedWALIsIgnoredEvenForWALModeCheckpoint() throws {
        let backup = try verifiedPair()
        try setInventory(backup, names: ["Moments.store"])
        try assertCheckpointRestored(backup)
    }

    func testMissingBackupWALCannotRestoreEmptyCheckpoint() throws {
        try placeDetachedStore(["live"])
        let backup = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults)
        try currentWALSnapshot("new", in: backup)
        try setInventory(backup, names: ["Moments.store", "Moments.store-wal"])
        try FileManager.default.removeItem(at: backup.appending(path: "Moments.store-wal"))
        try assertRestoreRejected(backup)
    }

    func testMatchingInventoriedHotJournalCannotReplaceLiveLibrary() throws {
        try checkHotJournalRejection(matchingInventory: true)
    }

    func testDeleteModeBackupRejectsUnlistedForeignHotJournal() throws {
        try checkHotJournalRejection(matchingInventory: false)
    }

    private func checkHotJournalRejection(matchingInventory: Bool) throws {
        try placeDetachedStore(["wanted"])
        let backup = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults)
        XCTAssertEqual(LibraryBackup.readManifest(in: backup)?.photoCount, 1)
        let header = try Data(contentsOf: backup.appending(path: "Moments.store")).prefix(20)
        XCTAssertEqual(header.suffix(2), Data([1, 1]))

        let source = folder.appending(path: "other/Moments.store")
        let container = try MomentsPersistence.makeContainer(url: source)
        container.mainContext.insert(MediaItem(id: "stray"))
        try container.mainContext.save()
        let foreign = folder.appending(path: "foreign.sqlite")
        try LibraryBackup.copyDatabase(from: source, to: foreign)
        XCTAssertEqual(LibraryBackup.countRows(in: foreign).photos, 1)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(foreign.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "BEGIN IMMEDIATE; UPDATE ZMEDIAITEM SET ZID = 'pending'", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_changes(db), 1)
        XCTAssertEqual(sqlite3_db_cacheflush(db), SQLITE_OK)
        let journal = backup.appending(path: "Moments.store-journal")
        try FileManager.default.copyItem(at: folder.appending(path: "foreign.sqlite-journal"), to: journal)
        if matchingInventory {
            try Data(contentsOf: foreign).write(to: backup.appending(path: "Moments.store"))
            try setInventory(backup, names: ["Moments.store", "Moments.store-journal"])
        }
        XCTAssertEqual(sqlite3_exec(db, "ROLLBACK", nil, nil, nil), SQLITE_OK)
        let bytes = try Data(contentsOf: journal)
        XCTAssertEqual(bytes.prefix(8), Data([0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7]))

        try assertRestoreRejected(backup)
        XCTAssertFalse(FileManager.default.fileExists(atPath: location.storeURL.path + "-journal"))
        let opened = try MomentsPersistence.openWithRecovery(url: location.storeURL, notices: defaults)
        XCTAssertNil(opened.recovery)
        let items = try opened.container.mainContext.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(items.map(\.id), ["wanted"])
        XCTAssertEqual(try Data(contentsOf: journal), bytes)
    }

    func testEmptyRollbackJournalIsDiscardedOnlyFromStaging() throws {
        try restoreWithEmptyRollbackJournal(walMode: false)
    }

    func testWALSnapshotIgnoresEmptyRollbackJournal() throws {
        try restoreWithEmptyRollbackJournal(walMode: true)
    }

    private func restoreWithEmptyRollbackJournal(walMode: Bool) throws {
        try placeDetachedStore(["wanted"])
        let backup = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults)
        if walMode {
            try currentWALSnapshot("wanted", in: backup)
            try setInventory(backup, names: ["Moments.store", "Moments.store-wal"])
        }
        let journal = backup.appending(path: "Moments.store-journal")
        try Data().write(to: journal)
        if !walMode { try setInventory(backup, names: ["Moments.store", "Moments.store-journal"]) }
        try LibraryBackup.scheduleRestore(from: backup, location: location)
        let notice = try XCTUnwrap(LibraryBackup.performPendingRestore(location: location, defaults: defaults))
        XCTAssertNil(notice.failure)
        XCTAssertFalse(FileManager.default.fileExists(atPath: location.storeURL.path + "-journal"))
        XCTAssertEqual(try storedIDs(at: location.storeURL), ["wanted"])
        XCTAssertEqual(try Data(contentsOf: journal), Data())
    }

    func testDeleteModeBackupIgnoresUnrelatedWALWithMatchingPhotoCount() throws {
        try placeDetachedStore(["wanted"])
        let backup = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults)
        let header = try Data(contentsOf: backup.appending(path: "Moments.store")).prefix(20)
        XCTAssertEqual(header.suffix(2), Data([1, 1]))
        XCTAssertEqual(LibraryBackup.readManifest(in: backup)?.photoCount, 1)
        let other = folder.appending(path: "unrelated")
        try currentWALSnapshot("stray", in: other)
        try FileManager.default.copyItem(at: other.appending(path: "Moments.store-wal"),
                                         to: backup.appending(path: "Moments.store-wal"))
        try assertCheckpointRestored(backup)
    }

    func testDeleteModeBackupIgnoresLegacySHMWithoutWAL() throws {
        try restoreLegacyBackup(emptyWAL: false)
    }

    func testDeleteModeBackupIgnoresLegacySHMWithEmptyWAL() throws {
        try restoreLegacyBackup(emptyWAL: true)
    }

    private func restoreLegacyBackup(emptyWAL: Bool) throws {
        try placeDetachedStore(["wanted"])
        let backup = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults)
        let header = try Data(contentsOf: backup.appending(path: "Moments.store")).prefix(20)
        XCTAssertEqual(header.suffix(2), Data([1, 1]))
        let index = Data(repeating: 7, count: 32_768)
        let shm = backup.appending(path: "Moments.store-shm")
        let wal = backup.appending(path: "Moments.store-wal")
        try index.write(to: shm)
        if emptyWAL { try Data().write(to: wal) }
        let destination = LibraryLocation(storeURL: folder.appending(path: "target/Moments.store"),
                                          correctionLogURL: folder.appending(path: "target/log"))
        try LibraryBackup.scheduleRestore(from: backup, location: destination)
        let notice = try XCTUnwrap(LibraryBackup.performPendingRestore(location: destination, defaults: defaults))
        XCTAssertNil(notice.failure)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.storeURL.path + "-shm"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.storeURL.path + "-wal"))
        XCTAssertEqual(try storedIDs(at: destination.storeURL), ["wanted"])
        XCTAssertEqual(try Data(contentsOf: shm), index)
        XCTAssertEqual(FileManager.default.fileExists(atPath: wal.path), emptyWAL)
        if emptyWAL { XCTAssertEqual(try Data(contentsOf: wal), Data()) }
    }

    func testBackupWithItsWALRestoresCommittedPhoto() throws {
        let backup = try verifiedPair()
        try LibraryBackup.scheduleRestore(from: backup, location: location)
        let notice = try XCTUnwrap(LibraryBackup.performPendingRestore(location: location, defaults: defaults))
        XCTAssertNil(notice.failure)
        XCTAssertEqual(try storedIDs(at: location.storeURL), ["wal-wanted"])
    }

    func testMismatchInEitherManifestCountRejectsValidDatabase() throws {
        try placeDetachedStore(["live"])
        let backup = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults)
        let manifest = try XCTUnwrap(LibraryBackup.readManifest(in: backup))
        for key in [\BackupManifest.photoCount, \BackupManifest.memoryCount] {
            var changed = manifest
            changed[keyPath: key] = 2
            try changed.encoded().write(to: backup.appending(path: BackupManifest.fileName))
            try assertRestoreRejected(backup)
        }
    }

    private func faceBackup(inline: Bool = false) throws -> URL {
        let source = folder.appending(path: "faces/Moments.store")
        let container = try MomentsPersistence.makeContainer(url: source)
        container.mainContext.insert(MediaItem(id: "new"))
        container.mainContext.insert(FaceObservation(
            id: "face", mediaID: "new", rect: (0.1, 0.1, 0.2, 0.2),
            embedding: Data(repeating: 2, count: inline ? 10 : 300_000),
            cropData: Data(repeating: 8, count: inline ? 20 : 400_000), quality: 0.9
        ))
        try container.mainContext.save()
        let backup = try LibraryBackup.makeBackup(.daily, location: LibraryLocation(
            storeURL: source, correctionLogURL: location.correctionLogURL
        ), defaults: defaults)
        try placeDetachedStore(["live"])
        let target = location.backupsFolder.appending(path: backup.lastPathComponent)
        try FileManager.default.createDirectory(at: location.backupsFolder, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: backup, to: target)
        return target
    }

    func testInlineFaceValuesDoNotRequireExternalFiles() throws {
        let backup = try faceBackup(inline: true)
        let support = backup.appending(path: location.supportName)
        if FileManager.default.fileExists(atPath: support.path) { try FileManager.default.removeItem(at: support) }
        try LibraryBackup.scheduleRestore(from: backup, location: location)
        let notice = try XCTUnwrap(LibraryBackup.performPendingRestore(location: location, defaults: defaults))
        XCTAssertNil(notice.failure)
        let container = try MomentsPersistence.makeContainer(url: location.storeURL)
        let face = try XCTUnwrap(container.mainContext.fetch(FetchDescriptor<FaceObservation>()).first)
        XCTAssertEqual(face.embedding, Data(repeating: 2, count: 10))
    }

    func testMissingExternalStorageFolderRejectsRestore() throws {
        let backup = try faceBackup()
        try FileManager.default.removeItem(at: backup.appending(path: location.supportName))
        try assertRestoreRejected(backup)
    }

    func testMissingSingleExternalBlobRejectsRestore() throws {
        let backup = try faceBackup()
        let data = backup.appending(path: ".Moments_SUPPORT/_EXTERNAL_DATA")
        let files = try FileManager.default.contentsOfDirectory(at: data, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 2)
        try FileManager.default.removeItem(at: XCTUnwrap(files.first))
        try assertRestoreRejected(backup)
    }

    private func seedUncheckpointedRow(in root: URL) throws {
        let fm = FileManager.default
        let source = folder.appending(path: UUID().uuidString)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(source.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, """
            PRAGMA journal_mode=WAL;
            CREATE TABLE ZMEDIAITEM (ZDELETEDAT REAL);
            PRAGMA wal_checkpoint(TRUNCATE);
            INSERT INTO ZMEDIAITEM VALUES (NULL);
            """, nil, nil, nil), SQLITE_OK)
        for suffix in ["", "-wal", "-shm"] {
            try fm.copyItem(at: URL(fileURLWithPath: source.path + suffix), to: root.appending(path: "Moments.store" + suffix))
        }
    }

    func testInterruptedRestoreBeforeDatabaseMoveRecoversWALAndBlobs() throws {
        let fm = FileManager.default
        let aside = folder.appending(path: ".restore-old-legacy")
        try fm.createDirectory(at: aside, withIntermediateDirectories: false)
        try seedUncheckpointedRow(in: folder)
        try fm.moveItem(at: folder.appending(path: "Moments.store-wal"), to: aside.appending(path: "Moments.store-wal"))
        let blob = ".Moments_SUPPORT/_EXTERNAL_DATA/blob"
        try fm.createDirectory(at: aside.appending(path: blob).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([7]).write(to: aside.appending(path: blob))

        try LibraryBackup.cleanUpLeftovers(location: location)
        XCTAssertEqual(LibraryBackup.countRows(in: location.storeURL).photos, 1)
        XCTAssertEqual(try Data(contentsOf: folder.appending(path: blob)), Data([7]))
    }

    func testRestartAfterEveryMoveRestoresExactlyOneCompleteSet() throws {
        let fm = FileManager.default
        let root = folder.appending(path: "live")
        let staging = root.appending(path: ".restore-staging-test")
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        func library(_ directory: URL) -> LibraryLocation {
            LibraryLocation(storeURL: directory.appending(path: "Moments.store"),
                            correctionLogURL: directory.appending(path: "log"))
        }
        try seedUncheckpointedRow(in: root)
        let blob = ".Moments_SUPPORT/_EXTERNAL_DATA/blob"
        for (directory, byte) in [(root, UInt8(1)), (staging, UInt8(2))] {
            try fm.createDirectory(at: directory.appending(path: blob).deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([byte]).write(to: directory.appending(path: blob))
        }
        let own = staging.appending(path: LibraryBackup.restoreOwnVoiceEntryName)
        try fm.createDirectory(at: own, withIntermediateDirectories: false)
        try Data([3]).write(to: own.appending(path: "recording"))
        try placeDetachedStore(["incoming"])
        try fm.copyItem(at: location.storeURL, to: staging.appending(path: "Moments.store"))
        var moves: [String] = []
        try LibraryBackup.swapIn(staging: staging, location: library(root)) { from, to in
            try fm.moveItem(at: from, to: to)
            moves.append(from.lastPathComponent)
            let snapshot = folder.appending(path: "restart-\(moves.count)")
            try fm.copyItem(at: root, to: snapshot)
            let restarted = library(snapshot)
            try LibraryBackup.cleanUpLeftovers(location: restarted)
            try LibraryBackup.cleanUpLeftovers(location: restarted)
            let committed = to.path == library(root).storeURL.path
            XCTAssertEqual(try Data(contentsOf: snapshot.appending(path: blob)), Data([committed ? 2 : 1]))
            XCTAssertEqual(fm.fileExists(atPath: restarted.ownVoiceMemoriesFolder.path), committed)
            if committed {
                XCTAssertEqual(try storedIDs(at: restarted.storeURL), ["incoming"])
            } else {
                XCTAssertEqual(LibraryBackup.countRows(in: restarted.storeURL).photos, 1)
            }
        }
        XCTAssertEqual(moves.count, 7)
        XCTAssertEqual(moves.first, "Moments.store")
        XCTAssertEqual(moves.last, "Moments.store")
    }

    func testRestoreMigratesOnlyTheDisposableCopyDuringValidation() throws {
        let old = try MomentsPersistence.makeV13Container(url: folder.appending(path: "v13.store"))
        old.mainContext.insert(MediaItem(id: "older"))
        try old.mainContext.save()
        try LibraryBackup.copyDatabase(from: folder.appending(path: "v13.store"), to: location.storeURL)
        let backup = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults, schemaVersion: "13.0.0")
        let candidate = backup.appending(path: "Moments.store")
        let before = try Data(contentsOf: candidate)
        try LibraryBackup.scheduleRestore(from: backup, location: location)
        let notice = try XCTUnwrap(LibraryBackup.performPendingRestore(location: location, defaults: defaults))
        XCTAssertNil(notice.failure)
        XCTAssertEqual(try Data(contentsOf: candidate), before)
        XCTAssertEqual(try Data(contentsOf: location.storeURL), before)
        XCTAssertEqual(try storedIDs(at: location.storeURL), ["older"])
    }

    func testMissingOriginalWALBlocksRollbackUntilItCanFinish() throws {
        let fm = FileManager.default
        try seedUncheckpointedRow(in: folder)
        let staging = folder.appending(path: ".restore-staging-test")
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        try Data([1]).write(to: staging.appending(path: "Moments.store"))
        let parked = folder.appending(path: "parked")
        XCTAssertThrowsError(try LibraryBackup.swapIn(staging: staging, location: location) { from, to in
            if from.lastPathComponent == "Moments.store-wal" {
                try fm.moveItem(at: from, to: parked)
                throw CocoaError(.fileWriteUnknown)
            }
            try fm.moveItem(at: from, to: to)
        })
        XCTAssertThrowsError(try LibraryBackup.cleanUpLeftovers(location: location))
        XCTAssertFalse(fm.fileExists(atPath: location.storeURL.path))
        try fm.moveItem(at: parked, to: folder.appending(path: "Moments.store-wal"))
        try LibraryBackup.cleanUpLeftovers(location: location)
        XCTAssertEqual(LibraryBackup.countRows(in: location.storeURL).photos, 1)
    }

    func testUnrelatedSQLiteWithLookalikeTablesCannotReplaceLibrary() throws {
        try placeDetachedStore(["live"])
        let backup = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults)
        let candidate = backup.appending(path: "Moments.store")
        try FileManager.default.removeItem(at: candidate)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(candidate.path, &db), SQLITE_OK)
        for table in ["ZMEDIAITEM", "ZFAVORITE", "ZMEMORY", "ZTRIP"] {
            XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE \(table) (id INTEGER)", nil, nil, nil), SQLITE_OK)
        }
        XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
        try setInventory(backup, names: nil)
        try LibraryBackup.scheduleRestore(from: backup, location: location)
        XCTAssertNotNil(LibraryBackup.performPendingRestore(location: location, defaults: defaults)?.failure)
        XCTAssertEqual(try storedIDs(at: location.storeURL), ["live"])
    }

    func testTruncatedBackupCannotReplaceLibraryOrResetSync() throws {
        try placeDetachedStore(["live"])
        let backup = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults, now: origin)
        let candidate = backup.appending(path: "Moments.store")
        try Data(contentsOf: candidate).prefix(128).write(to: candidate)
        try setInventory(backup, names: nil)
        try assertRestoreRejected(backup)
    }

    func testAnUnreadableRestoreRequestIsReported() throws {
        try Data("not json".utf8).write(to: location.pendingRestoreURL)
        let notice = try XCTUnwrap(LibraryBackup.performPendingRestore(location: location, defaults: defaults))
        XCTAssertNotNil(notice.failure)
        XCTAssertFalse(LibraryBackup.hasPendingRestore(location: location))
    }

    /// A crash in the middle of a restore: the store was moved aside but the
    /// backup's copy never arrived. The next launch moves the store back.
    func testAnInterruptedRestoreGetsTheLibraryBack() throws {
        try addItems(["synthetic-a"])
        let aside = folder.appending(path: ".restore-old-synthetic", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: aside, withIntermediateDirectories: true)
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) where name.hasPrefix("Moments.store") {
            try FileManager.default.moveItem(at: folder.appending(path: name), to: aside.appending(path: name))
        }
        // The backup's blob folder had already arrived when the crash came.
        let partial = folder.appending(path: ".Moments_SUPPORT/_EXTERNAL_DATA", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: partial, withIntermediateDirectories: true)
        try Data("synthetic backup blob".utf8).write(to: partial.appending(path: "from-backup"))
        let asideSupport = aside.appending(path: ".Moments_SUPPORT/_EXTERNAL_DATA", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: asideSupport, withIntermediateDirectories: true)
        try Data("synthetic old blob".utf8).write(to: asideSupport.appending(path: "old"))
        let incoming = location.backupsFolder.appending(path: ".incoming-synthetic", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)

        try LibraryBackup.cleanUpLeftovers(location: location)
        XCTAssertEqual(try storedIDs(at: location.storeURL), ["synthetic-a"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: aside.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: incoming.path))
        let blobs = folder.appending(path: ".Moments_SUPPORT/_EXTERNAL_DATA", directoryHint: .isDirectory)
        XCTAssertTrue(FileManager.default.fileExists(atPath: blobs.appending(path: "old").path), "the old library's blobs came back with it")
        XCTAssertFalse(FileManager.default.fileExists(atPath: blobs.appending(path: "from-backup").path))
    }

    func testTheScheduleNeverStartsWithoutALibrary() {
        let controller = BackupController()
        controller.configure(location: nil)
        controller.startSchedule()
        XCTAssertFalse(controller.isScheduled)
        XCTAssertTrue(controller.entries.isEmpty)
    }

    func testRecoveryCopiesWithoutManifestAreNeverListedOrPruned() throws {
        let recovery = location.backupsFolder.appending(path: "2026-01-01T00-00-00Z", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: recovery, withIntermediateDirectories: true)
        try Data("synthetic".utf8).write(to: recovery.appending(path: "Moments.store"))
        LibraryBackup.prune(location: location)
        XCTAssertTrue(LibraryBackup.list(location: location).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: recovery.path))
    }

    func testRestoreBringsBackTheLibraryAndItsChoicesAndKeepsTheCurrentOne() throws {
        try addItems(["synthetic-a"])
        defaults.set(["synthetic-a"], forKey: TripAssignmentLocks.defaultsKey)
        // Labelled V8: before V9 these choices lived in user defaults, and a
        // restore puts the backup's copy of them back there.
        let backup = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults, now: origin, schemaVersion: "8.0.0")

        // Later work that the restore undoes.
        try addItems(["synthetic-b"])
        defaults.set(["synthetic-a", "synthetic-b"], forKey: TripAssignmentLocks.defaultsKey)
        defaults.set(["pair-x"], forKey: PeopleStoreActions.declinedPairsKey)

        try LibraryBackup.scheduleRestore(from: backup, location: location)
        XCTAssertTrue(LibraryBackup.hasPendingRestore(location: location))
        let notice = try XCTUnwrap(LibraryBackup.performPendingRestore(location: location, defaults: defaults, now: origin.addingTimeInterval(3_600)))

        XCTAssertNil(notice.failure)
        XCTAssertEqual(notice.restoredBackupDate, origin)
        XCTAssertFalse(LibraryBackup.hasPendingRestore(location: location))
        XCTAssertEqual(try storedIDs(at: location.storeURL), ["synthetic-a"])
        XCTAssertEqual(defaults.stringArray(forKey: TripAssignmentLocks.defaultsKey), ["synthetic-a"])
        XCTAssertNil(defaults.object(forKey: PeopleStoreActions.declinedPairsKey), "answers made after the backup go too")
        XCTAssertEqual(BackupRestoreNotice.read(defaults), notice)

        let before = try XCTUnwrap(LibraryBackup.list(location: location).first { $0.manifest.kind == .beforeRestore })
        let beforeStore = location.backupsFolder.appending(path: before.folderName).appending(path: "Moments.store")
        XCTAssertEqual(try storedIDs(at: beforeStore), ["synthetic-a", "synthetic-b"], "the library from before the restore can be restored again")
        let leftovers: [String] = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(".restore-") }
        XCTAssertEqual(leftovers, [])
    }

    /// A backup older than 30 days: its Recently Deleted photos are still
    /// there when it opens, and get their 30 days from the restore.
    func testRestoringAnOldBackupKeepsItsRecentlyDeletedPhotosFor30Days() throws {
        let day: TimeInterval = 86_400
        try addItems(["synthetic-kept", "synthetic-deleted"])
        try withStore { context in
            let deleted = try context.fetch(FetchDescriptor<MediaItem>()).filter { $0.id == "synthetic-deleted" }
            XCTAssertEqual(RecentlyDeleted.moveToTrash(deleted, now: origin, context: context), ["synthetic-deleted"])
        }
        let backup = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults, now: origin)
        let restoredAt = origin.addingTimeInterval(40 * day)
        try LibraryBackup.scheduleRestore(from: backup, location: location)
        let notice = try XCTUnwrap(LibraryBackup.performPendingRestore(location: location, defaults: defaults, now: restoredAt))
        XCTAssertNil(notice.failure)

        let noted = RecentlyDeleted.libraryRestoredAt(defaults)
        XCTAssertEqual(noted, restoredAt)
        try withStore { context in
            let photo = try XCTUnwrap(RecentlyDeleted.trashedItems(context: context).first)
            // What happened before: without the restore's date it is long expired.
            XCTAssertTrue(RecentlyDeleted.isExpired(photo, now: restoredAt, restoredAt: nil))
            XCTAssertEqual(RecentlyDeleted.daysLeft(photo, now: restoredAt, restoredAt: noted), 30)
            XCTAssertEqual(RecentlyDeleted.purgeExpired(now: restoredAt, context: context, previewFiles: nil, restoredAt: noted), 0)
            XCTAssertEqual(RecentlyDeleted.purgeExpired(now: restoredAt.addingTimeInterval(29 * day), context: context, previewFiles: nil, restoredAt: noted), 0)
            XCTAssertEqual(photo.deletedAt, origin, "the date that syncs is not touched")
            // A photo deleted after the restore counts from its own deletion.
            let kept = try context.fetch(FetchDescriptor<MediaItem>()).filter { $0.id == "synthetic-kept" }
            RecentlyDeleted.moveToTrash(kept, now: restoredAt.addingTimeInterval(10 * day), context: context)
            XCTAssertEqual(RecentlyDeleted.purgeExpired(now: restoredAt.addingTimeInterval(30 * day), context: context, previewFiles: nil, restoredAt: noted), 1)
            XCTAssertEqual(RecentlyDeleted.trashedItems(context: context).map(\.id), ["synthetic-kept"])
        }
    }

    /// A restore that fails leaves the library in place, and its 30 days as they were.
    func testAFailedRestoreDoesNotRestartTheRecentlyDeletedDays() throws {
        try addItems(["synthetic-a"])
        defaults.set(origin, forKey: RecentlyDeleted.libraryRestoredAtKey)
        try Data("{\"backupPath\":\"\(folder.path)/missing\"}".utf8).write(to: location.pendingRestoreURL)
        let notice = LibraryBackup.performPendingRestore(location: location, defaults: defaults, now: origin.addingTimeInterval(86_400))
        XCTAssertNotNil(notice?.failure)
        XCTAssertEqual(RecentlyDeleted.libraryRestoredAt(defaults), origin)
    }

    private func withStore(_ body: (ModelContext) throws -> Void) throws {
        let container: ModelContainer = try MomentsPersistence.makeContainer(url: location.storeURL)
        try withExtendedLifetime(container) { try body(container.mainContext) }
    }

    /// Sharing's sync state, laid out as `SharingController` keeps it: the
    /// account's settings, and the owner's engine with its state, a change
    /// waiting to be sent and a server version.
    private func makeSharingState(accountID: String) throws -> (account: URL, engine: URL, settings: SyncStateStore.Settings) {
        let account = SyncStateStore.accountFolder(root: location.syncStateFolder, accountID: accountID)
        let settings = SyncStateStore.Settings(scope: .selectedTrips(["synthetic-trip"]), partnerAccountID: "_synthetic-partner", role: .owner)
        try SyncStateStore(folder: account).saveSettings(settings)
        let engine = SyncStateStore.engineFolder(accountFolder: account, role: .owner)
        let state = try SyncStateStore(folder: engine)
        try state.saveEngineState(Data("synthetic engine state".utf8), for: .privateDatabase)
        var queue = SyncPendingQueue()
        queue.enqueueSave(SyncRecordKey(.memory, "synthetic-memory"))
        try state.savePending(queue)
        let trip = SyncRecord(type: .trip, id: "synthetic-trip", fields: ["name": .string("Synthetic trip")])
        state.setBase(trip, recordName: "synthetic-trip", systemFields: Data([1]))
        try state.flushBases()
        return (account, engine, settings)
    }

    /// A restore keeps sharing on: the settings stay, and only how far
    /// syncing had got (which describes the library being replaced) is
    /// forgotten, so the next sync fetches everything again and merges
    /// instead of reading records made after the backup as deleted. The
    /// engine is marked as catching up. A backup never carries sync state.
    func testRestoreKeepsSharingAndForgetsHowFarSyncingHadGot() throws {
        try addItems(["synthetic-a"])
        let (account, engine, settings) = try makeSharingState(accountID: "_synthetic-owner")
        let previews = folder.appending(path: "SharedPreviews", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: previews, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: previews.appending(path: "synthetic.jpg"))

        let backup = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults, now: origin)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.appending(path: "Sync").path))

        try LibraryBackup.scheduleRestore(from: backup, location: location)
        XCTAssertNil(LibraryBackup.performPendingRestore(location: location, defaults: defaults, now: origin.addingTimeInterval(3_600))?.failure)

        let accountFiles: [String] = try FileManager.default.contentsOfDirectory(atPath: account.path).sorted()
        XCTAssertEqual(accountFiles, ["owner", "settings.json"])
        let engineFiles: [String] = try FileManager.default.contentsOfDirectory(atPath: engine.path).sorted()
        XCTAssertEqual(engineFiles, ["restored-from-backup.json"], "engine state, queue and server versions are gone")
        XCTAssertEqual(try SyncStateStore(folder: account).loadSettings(), settings)
        let state = try SyncStateStore(folder: engine)
        XCTAssertNil(state.engineState(for: .privateDatabase))
        XCTAssertTrue(state.loadPending().isEmpty)
        XCTAssertEqual(state.allBaseKeys(), [])
        XCTAssertTrue(state.isCatchingUpAfterRestore)
        XCTAssertEqual(SyncStateStore.sharingOnThisMac(root: location.syncStateFolder).ownerTripIDs, ["synthetic-trip"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: previews.appending(path: "synthetic.jpg").path), "shared previews stay")
        XCTAssertEqual(try storedIDs(at: location.storeURL), ["synthetic-a"])
    }

    /// A `Sync` folder that is there but cannot be read stops the restore
    /// before anything changes: the old sync state must never stay beside
    /// the restored library, and the backup's choices are not applied.
    func testASyncFolderThatCannotBeReadStopsTheRestoreBeforeAnythingChanges() throws {
        try addItems(["synthetic-a"])
        defaults.set(["synthetic-a"], forKey: TripAssignmentLocks.defaultsKey)
        let backup = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults, now: origin, schemaVersion: "8.0.0")
        try addItems(["synthetic-b"])
        defaults.set(["synthetic-a", "synthetic-b"], forKey: TripAssignmentLocks.defaultsKey)
        let (_, engine, _) = try makeSharingState(accountID: "_synthetic-owner")
        try LibraryBackup.scheduleRestore(from: backup, location: location)
        let syncFolder: String = location.syncStateFolder.path
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: syncFolder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: syncFolder) }
        XCTAssertFalse(FileManager.default.isReadableFile(atPath: syncFolder), "needs a user that a folder can lock out (not root)")

        let notice = try XCTUnwrap(LibraryBackup.performPendingRestore(location: location, defaults: defaults, now: origin.addingTimeInterval(3_600)))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: syncFolder)

        XCTAssertNotNil(notice.failure)
        XCTAssertEqual(try storedIDs(at: location.storeURL), ["synthetic-a", "synthetic-b"])
        XCTAssertEqual(defaults.stringArray(forKey: TripAssignmentLocks.defaultsKey), ["synthetic-a", "synthetic-b"], "the backup's choices are not applied")
        let state = try SyncStateStore(folder: engine)
        XCTAssertNotNil(state.engineState(for: .privateDatabase), "the sync state is as it was")
        XCTAssertFalse(state.isCatchingUpAfterRestore)
    }

    /// A library that never shared gets no sync state from a restore.
    func testARestoreWithoutSharingCreatesNoSyncState() throws {
        try addItems(["synthetic-a"])
        let backup = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults, now: origin)
        try LibraryBackup.scheduleRestore(from: backup, location: location)
        XCTAssertNil(LibraryBackup.performPendingRestore(location: location, defaults: defaults, now: origin.addingTimeInterval(3_600))?.failure)
        XCTAssertFalse(FileManager.default.fileExists(atPath: location.syncStateFolder.path))
    }

    func testRestoreOntoANewMacWithoutALibrary() throws {
        try addItems(["synthetic-a"])
        try Data("{\"synthetic\":1}\n".utf8).write(to: location.correctionLogURL)
        let backup = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults, now: origin)

        // A second Mac: an empty folder of its own, the backup copied over.
        let otherFolder = folder.appending(path: "other-mac", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: otherFolder, withIntermediateDirectories: true)
        let copied = otherFolder.appending(path: "copied-backup", directoryHint: .isDirectory)
        try FileManager.default.copyItem(at: backup, to: copied)
        let newMac = LibraryLocation(storeURL: otherFolder.appending(path: "Library/Moments.store"), correctionLogURL: otherFolder.appending(path: "Library/trip-corrections.jsonl"))

        try LibraryBackup.scheduleRestore(from: copied, location: newMac)
        let notice = LibraryBackup.performPendingRestore(location: newMac, defaults: defaults)
        XCTAssertNil(notice?.failure)
        XCTAssertEqual(try storedIDs(at: newMac.storeURL), ["synthetic-a"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: newMac.correctionLogURL.path))
    }

    func testABackupFromANewerSchemaIsRefused() throws {
        try addItems(["synthetic-a"])
        let backup = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults, now: origin, schemaVersion: "99.0.0")
        XCTAssertThrowsError(try LibraryBackup.scheduleRestore(from: backup, location: location)) { error in
            XCTAssertEqual(error as? LibraryBackupError, .tooNew)
        }
        XCTAssertFalse(LibraryBackup.hasPendingRestore(location: location))
    }

    func testAFolderThatIsNotABackupIsRefused() throws {
        let stray = folder.appending(path: "stray", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: stray, withIntermediateDirectories: true)
        XCTAssertThrowsError(try LibraryBackup.validate(stray)) { error in
            XCTAssertEqual(error as? LibraryBackupError, .notABackup)
        }
    }

    func testAFailedRestoreLeavesTheLibraryAsItWas() throws {
        try addItems(["synthetic-a"])
        let backup = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults, now: origin)
        try LibraryBackup.scheduleRestore(from: backup, location: location)
        // The backup disappears before the next launch (a drive unplugged).
        try FileManager.default.removeItem(at: backup)

        let notice = try XCTUnwrap(LibraryBackup.performPendingRestore(location: location, defaults: defaults))
        XCTAssertNotNil(notice.failure)
        XCTAssertEqual(try storedIDs(at: location.storeURL), ["synthetic-a"])
        XCTAssertFalse(LibraryBackup.hasPendingRestore(location: location), "a failed restore is not retried at every launch")
    }

    func testUpgradeBackupHappensOncePerSchema() throws {
        XCTAssertNil(LibraryBackup.backUpBeforeUpgradeIfNeeded(location: location, defaults: defaults, now: origin), "nothing to save before the first launch")
        try addItems(["synthetic-a"])
        let first = LibraryBackup.backUpBeforeUpgradeIfNeeded(location: location, defaults: defaults, now: origin)
        XCTAssertNotNil(first)
        XCTAssertEqual(first.flatMap { LibraryBackup.readManifest(in: $0) }?.kind, .beforeUpgrade)
        LibraryBackup.recordOpened(location: location)
        XCTAssertNil(LibraryBackup.backUpBeforeUpgradeIfNeeded(location: location, defaults: defaults, now: origin))
        // A newer build with another schema backs up again.
        let next = LibraryBackup.backUpBeforeUpgradeIfNeeded(location: location, defaults: defaults, now: origin.addingTimeInterval(60), schemaVersion: "99.0.0")
        XCTAssertEqual(next.flatMap { LibraryBackup.readManifest(in: $0) }?.schemaVersion, LibraryBackup.currentSchemaVersion, "the copy is labelled with the schema it really has")
    }

    /// An older version that can't open a library a newer one upgraded makes
    /// no backup at its launches: three of them would push the backup from
    /// before the real upgrade (the one it could restore) out of the three kept.
    func testAnOlderVersionMakesNoUpgradeBackupOfANewerLibrary() throws {
        try addItems(["synthetic-a"])
        XCTAssertNotNil(LibraryBackup.backUpBeforeUpgradeIfNeeded(location: location, defaults: defaults, now: origin, schemaVersion: "98.0.0"))
        LibraryBackup.recordOpened(location: location, schemaVersion: "99.0.0")
        for launch in 1...4 {
            let made = LibraryBackup.backUpBeforeUpgradeIfNeeded(location: location, defaults: defaults, now: origin.addingTimeInterval(Double(launch) * 60), schemaVersion: "98.0.0")
            XCTAssertNil(made, "launch \(launch) of the older version backed up the newer library")
        }
        let upgrades: [BackupEntry] = LibraryBackup.list(location: location).filter { $0.manifest.kind == .beforeUpgrade }
        XCTAssertEqual(upgrades.count, 1, "the backup from before the upgrade is still there")
    }

    func testNoStoreMeansNoBackup() {
        XCTAssertThrowsError(try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults, now: origin)) { error in
            XCTAssertEqual(error as? LibraryBackupError, .noStore)
        }
        XCTAssertTrue(LibraryBackup.list(location: location).isEmpty)
    }

    func testRestoreConfirmationMessageIncludesICloudNoteOnlyWhenSyncIsActive() {
        let off = RestoreBackupSheet.confirmationMessage(iCloudSyncActive: false)
        let on = RestoreBackupSheet.confirmationMessage(iCloudSyncActive: true)
        let note = String(localized: "Memories and changes in iCloud sync back after reopening; unsynced ones revert.")

        XCTAssertFalse(off.contains(note))
        XCTAssertTrue(on.contains(note))
        XCTAssertEqual(on, off + "\n\n" + note)
    }

    func testRestoreConfirmationDetectsICloudSyncFromOwnZoneOrSharing() throws {
        let emptyStatus = CloudSyncEngine.Status()
        let activeOwnStatus = CloudSyncEngine.Status(lastSync: origin)

        XCTAssertFalse(RestoreBackupSheet.isICloudSyncActive(sharing: nil))
        XCTAssertFalse(RestoreBackupSheet.isICloudSyncActive(phase: .unavailable, isOwnZoneActive: false, ownSync: emptyStatus))
        XCTAssertFalse(RestoreBackupSheet.isICloudSyncActive(phase: .checking, isOwnZoneActive: false, ownSync: emptyStatus))
        XCTAssertFalse(RestoreBackupSheet.isICloudSyncActive(phase: .signedOut, isOwnZoneActive: false, ownSync: emptyStatus))
        XCTAssertFalse(RestoreBackupSheet.isICloudSyncActive(phase: .notShared, isOwnZoneActive: false, ownSync: emptyStatus))

        XCTAssertTrue(RestoreBackupSheet.isICloudSyncActive(phase: .notShared, isOwnZoneActive: true, ownSync: emptyStatus))
        XCTAssertTrue(RestoreBackupSheet.isICloudSyncActive(phase: .notShared, isOwnZoneActive: false, ownSync: activeOwnStatus))
        XCTAssertTrue(RestoreBackupSheet.isICloudSyncActive(phase: .invited, isOwnZoneActive: false, ownSync: emptyStatus))
        XCTAssertTrue(RestoreBackupSheet.isICloudSyncActive(phase: .shared(isOwner: true), isOwnZoneActive: false, ownSync: emptyStatus))
        XCTAssertTrue(RestoreBackupSheet.isICloudSyncActive(phase: .shared(isOwner: false), isOwnZoneActive: false, ownSync: emptyStatus))

        let container: ModelContainer = try MomentsPersistence.makeContainer(url: location.storeURL)
        let store = try SyncStateStore(folder: folder.appending(path: "sync-confirm-test", directoryHint: .isDirectory))
        let sharing = SharingController()
        sharing.testConfigureLifecycleState(container: container, settingsStore: store, settings: .init(), phase: .signedOut)
        XCTAssertFalse(RestoreBackupSheet.isICloudSyncActive(sharing: sharing))
        sharing.testConfigureLifecycleState(container: container, settingsStore: store, settings: .init(), phase: .shared(isOwner: true))
        XCTAssertTrue(RestoreBackupSheet.isICloudSyncActive(sharing: sharing))
    }
}
