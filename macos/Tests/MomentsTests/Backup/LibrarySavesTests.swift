import Foundation
import MomentsCore
import SQLite3
import SwiftData
import XCTest
@testable import Moments

/// A library file put back by hand beside newer sync progress is noticed
/// before it opens, and nothing else is. Temporary folders and synthetic
/// data only. The library under test is always a closed copy, as a file a
/// person puts back; the saves are made in a store of their own.
@MainActor
final class LibrarySavesTests: XCTestCase {
    private var folder: URL!
    private var location: LibraryLocation!
    private var defaults: UserDefaults!
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "moments-saves-\(UUID().uuidString)", directoryHint: .isDirectory)
        let library: URL = folder.appending(path: "library", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        location = LibraryLocation(storeURL: library.appending(path: "Moments.store"), correctionLogURL: library.appending(path: "trip-corrections.jsonl"))
        defaults = try XCTUnwrap(temporaryDefaults(folder.lastPathComponent))
    }

    override func tearDownWithError() throws {
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    private func open(_ name: String) throws -> ModelContainer {
        let place: URL = folder.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        return try MomentsPersistence.makeContainer(url: place.appending(path: "Moments.store"))
    }

    private func save(_ id: String, in container: ModelContainer) throws {
        container.mainContext.insert(MediaItem(id: id))
        try container.mainContext.save()
    }

    /// A copy made by hand, as one file.
    private func copy(_ container: ModelContainer, as name: String) throws -> URL {
        let copy: URL = folder.appending(path: name)
        try LibraryBackup.copyDatabase(from: try XCTUnwrap(container.configurations.first?.url), to: copy)
        return copy
    }

    private func putInPlace(_ copy: URL?) throws {
        for suffix in ["", "-wal", "-shm"] {
            let old = URL(fileURLWithPath: location.storeURL.path + suffix)
            if FileManager.default.fileExists(atPath: old.path) { try FileManager.default.removeItem(at: old) }
        }
        if let copy { try FileManager.default.copyItem(at: copy, to: location.storeURL) }
    }

    /// The owner's engine with one server version.
    private func makeProgress() throws -> URL {
        let account: URL = SyncStateStore.accountFolder(root: location.syncStateFolder, accountID: "_synthetic-owner")
        try SyncStateStore(folder: account).saveSettings(SyncStateStore.Settings(scope: .selectedTrips(["synthetic-trip"]), role: .owner))
        let engine: URL = SyncStateStore.engineFolder(accountFolder: account, role: .owner)
        let state = try SyncStateStore(folder: engine)
        state.setBase(SyncRecord(type: .trip, id: "synthetic-trip", fields: [:]), recordName: "synthetic-trip", systemFields: nil)
        try state.flushBases()
        return engine
    }

    private func startsOver() throws -> Bool {
        try LibrarySaves.startOverIfReplaced(location: location, defaults: defaults, now: now)
    }

    func testAnOlderLibraryStartsOverAndTheRightOneDoesNot() throws {
        let store: ModelContainer = try open("store")
        try save("a", in: store)
        let older: URL = try copy(store, as: "older.store")
        try save("b", in: store)
        let newer: URL = try copy(store, as: "newer.store")
        try save("c", in: store)
        let newest: URL = try copy(store, as: "newest.store")
        let engine: URL = try makeProgress()

        try putInPlace(newer)
        XCTAssertFalse(try startsOver(), "no note yet")
        try LibrarySaves.note(storeURL: location.storeURL)
        XCTAssertFalse(try startsOver())
        try putInPlace(newest)
        XCTAssertFalse(try startsOver(), "saves after the note are no other library")
        XCTAssertEqual(try SyncStateStore(folder: engine).allBaseKeys().count, 1)
        XCTAssertNil(RecentlyDeleted.libraryRestoredAt(defaults))

        try putInPlace(older)
        XCTAssertTrue(try startsOver())
        let state = try SyncStateStore(folder: engine)
        XCTAssertEqual(state.allBaseKeys(), [])
        XCTAssertTrue(state.isCatchingUpAfterRestore)
        XCTAssertFalse(state.isRebuildingEmptyLibrary)
        XCTAssertEqual(RecentlyDeleted.libraryRestoredAt(defaults), now)

        try LibrarySaves.note(storeURL: location.storeURL)
        XCTAssertFalse(try startsOver(), "once")
    }

    /// The number alone would match.
    func testAnOlderLibraryThatWasUsedSinceStartsOver() throws {
        let store: ModelContainer = try open("store")
        try save("a", in: store)
        let older: URL = try copy(store, as: "older.store")
        try save("b", in: store)
        let noted: LibrarySave = try XCTUnwrap(LibrarySaves.newest(in: copy(store, as: "newer.store")))
        _ = try makeProgress()
        try LibraryNote(newest: noted).write(root: location.syncStateFolder)

        let used: URL = folder.appending(path: "used", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: used, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: older, to: used.appending(path: "Moments.store"))
        let again: ModelContainer = try open("used")
        for id in ["x", "y", "z"] { try save(id, in: again) }
        try putInPlace(copy(again, as: "older-used.store"))
        XCTAssertGreaterThan(try XCTUnwrap(LibrarySaves.newest(in: location.storeURL)).number, noted.number)
        XCTAssertTrue(try startsOver())
    }

    func testAMissingLibraryStartsOverAsAnEmptyOne() throws {
        let store: ModelContainer = try open("store")
        try save("a", in: store)
        try putInPlace(copy(store, as: "copy.store"))
        let engine: URL = try makeProgress()
        try LibrarySaves.note(storeURL: location.storeURL)
        try putInPlace(nil)
        XCTAssertTrue(try startsOver())
        XCTAssertTrue(try SyncStateStore(folder: engine).isRebuildingEmptyLibrary)
    }

    /// An upgrade may keep the history or start it again: no alarm either way,
    /// at that launch or the next.
    func testAnUpgradeIsNoOtherLibrary() throws {
        let place: URL = folder.appending(path: "v13", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        let schema = Schema(versionedSchema: SchemaV13.self)
        let before = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, url: place.appending(path: "Moments.store"), cloudKitDatabase: .none)
        )
        for id in ["a", "b"] { try save(id, in: before) }
        try putInPlace(copy(before, as: "before.store"))
        let engine: URL = try makeProgress()
        try LibrarySaves.note(storeURL: location.storeURL)

        XCTAssertFalse(try startsOver())
        let after: ModelContainer = try MomentsPersistence.makeContainer(url: location.storeURL)
        XCTAssertEqual(try after.mainContext.fetchCount(FetchDescriptor<MediaItem>()), 2)
        try LibrarySaves.note(storeURL: location.storeURL)
        XCTAssertFalse(try startsOver())
        try save("c", in: after)
        try LibrarySaves.note(storeURL: location.storeURL)
        XCTAssertFalse(try startsOver())
        XCTAssertEqual(try SyncStateStore(folder: engine).allBaseKeys().count, 1)
        withExtendedLifetime(after) {}
    }

    func testTrimmedHistoryIsNoOtherLibrary() throws {
        let store: ModelContainer = try open("store")
        try save("a", in: store)
        let noted: LibrarySave = try XCTUnwrap(LibrarySaves.newest(in: copy(store, as: "first.store")))
        for id in ["b", "c"] { try save(id, in: store) }
        let context: ModelContext = store.mainContext
        let transactions: [DefaultHistoryTransaction] = try context.fetchHistory(HistoryDescriptor<DefaultHistoryTransaction>())
        let last: DefaultHistoryToken = try XCTUnwrap(transactions.last).token
        var earlier = HistoryDescriptor<DefaultHistoryTransaction>()
        earlier.predicate = #Predicate<DefaultHistoryTransaction> { (transaction: DefaultHistoryTransaction) -> Bool in
            transaction.token < last
        }
        try context.deleteHistory(earlier)
        let trimmed: URL = try copy(store, as: "trimmed.store")
        XCTAssertGreaterThan(transactions.count, try context.fetchHistory(HistoryDescriptor<DefaultHistoryTransaction>()).count)
        XCTAssertTrue(try LibrarySaves.holds(noted, in: trimmed))
    }

    /// The sync layer's own flush makes the note, with the store in use.
    func testTheFlushNotesTheNewestSave() throws {
        try FileManager.default.createDirectory(at: location.syncStateFolder, withIntermediateDirectories: true)
        let container: ModelContainer = try MomentsPersistence.makeContainer(url: location.storeURL)
        try save("a", in: container)
        let accounts = SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: nil)
        let local = SwiftDataSyncStore(context: container.mainContext, accounts: accounts, orphans: SyncOrphanLinks(file: nil))
        let state = try SyncStateStore(folder: location.syncStateFolder.appending(path: "engine", directoryHint: .isDirectory))
        let sync = SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, space: .own, local: local)
        func flush(_ id: String) throws -> LibraryNote? {
            state.setBase(SyncRecord(type: .trip, id: id, fields: [:]), recordName: id, systemFields: nil)
            try sync.flush(force: true)
            return try LibraryNote.read(root: location.syncStateFolder)
        }
        let first: LibrarySave = try XCTUnwrap(flush("one")).newest
        try save("b", in: container)
        let second: LibrarySave = try XCTUnwrap(flush("two")).newest
        XCTAssertGreaterThan(second.number, first.number)
        XCTAssertEqual(second, try LibrarySaves.newest(in: location.storeURL))
        XCTAssertFalse(try startsOver())
    }

    /// The store may open all the same, so its progress goes too. The small
    /// groups' list stays, as when the app sets a damaged store aside.
    func testADamagedStoreStartsOverAsAnEmptyOne() throws {
        let engine: URL = try makeProgress()
        try LibraryNote(newest: LibrarySave(number: 1, time: 1)).write(root: location.syncStateFolder)
        try Data("synthetic damaged store, not a database at all".utf8).write(to: location.storeURL)
        XCTAssertTrue(try startsOver())
        XCTAssertTrue(try SyncStateStore(folder: engine).isRebuildingEmptyLibrary)
    }

    private func checkpoint(_ store: URL) throws {
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        XCTAssertEqual(sqlite3_open_v2(store.path, &database, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(database, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil), SQLITE_OK)
    }

    /// Only the main file is put back, and the later log is still beside it.
    func testAnOlderMainFileBesideTheLaterLogStartsOver() throws {
        let store: ModelContainer = try open("store")
        let live: URL = try XCTUnwrap(store.configurations.first?.url)
        try save("a", in: store)
        try checkpoint(live)
        let older: URL = folder.appending(path: "older-main.store")
        try FileManager.default.copyItem(at: live, to: older)
        try save("b", in: store)
        try checkpoint(live)
        try save("c", in: store)
        for suffix in ["", "-wal", "-shm"] {
            try FileManager.default.copyItem(at: URL(fileURLWithPath: live.path + suffix), to: URL(fileURLWithPath: location.storeURL.path + suffix))
        }
        _ = try makeProgress()
        try LibrarySaves.note(storeURL: location.storeURL)
        let note: LibraryNote = try XCTUnwrap(LibraryNote.read(root: location.syncStateFolder))
        XCTAssertLessThan(try XCTUnwrap(note.inMainFile).number, note.newest.number)
        XCTAssertFalse(try startsOver(), "a store with its own log")

        try FileManager.default.removeItem(at: location.storeURL)
        try FileManager.default.copyItem(at: older, to: location.storeURL)
        XCTAssertTrue(try startsOver())
        withExtendedLifetime(store) {}
    }

    private func run(_ sql: String, in database: OpaquePointer?) {
        XCTAssertEqual(sqlite3_exec(database, sql, nil, nil, nil), SQLITE_OK, sql)
    }

    /// A store reduced to its history, in WAL mode and never folded by itself.
    private func openHistory(_ url: URL) throws -> OpaquePointer? {
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &database), SQLITE_OK)
        run("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE ATRANSACTION(Z_PK INTEGER PRIMARY KEY, ZTIMESTAMP TIMESTAMP)", in: database)
        return database
    }

    /// Power lost while the log was being folded in: page 1 already names a
    /// size the main file has not reached. With its log the store is whole.
    func testAStoreCutOffWhileFoldingItsLogIsNoOtherLibrary() throws {
        let live: URL = folder.appending(path: "live.store")
        let database: OpaquePointer? = try openHistory(live)
        defer { sqlite3_close(database) }
        run("INSERT INTO ATRANSACTION VALUES(1, 10); PRAGMA wal_checkpoint(TRUNCATE)", in: database)
        let size: UInt64 = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: live.path)[.size] as? NSNumber).uint64Value
        let engine: URL = try makeProgress()
        try FileManager.default.copyItem(at: live, to: location.storeURL)
        try LibrarySaves.note(storeURL: location.storeURL)
        XCTAssertNotNil(try LibraryNote.read(root: location.syncStateFolder)?.inMainFile)

        run("INSERT INTO ATRANSACTION VALUES(2, 20); CREATE TABLE MORE(A); INSERT INTO MORE VALUES(zeroblob(200000))", in: database)
        let log = URL(fileURLWithPath: location.storeURL.path + "-wal")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: live.path + "-wal"), to: log)
        run("PRAGMA wal_checkpoint(PASSIVE)", in: database)
        try FileManager.default.removeItem(at: location.storeURL)
        try FileManager.default.copyItem(at: live, to: location.storeURL)
        let file = try FileHandle(forWritingTo: location.storeURL)
        try file.truncate(atOffset: size)
        try file.close()
        XCTAssertThrowsError(try LibrarySaves.newest(in: location.storeURL, mainFileAlone: true))

        XCTAssertFalse(try startsOver())
        XCTAssertEqual(try SyncStateStore(folder: engine).allBaseKeys().count, 1)
    }

    /// The new history is still in the log: the main file holds none of it.
    func testHistoryBegunAfreshIsNoOtherLibrary() throws {
        _ = try makeProgress()
        let database: OpaquePointer? = try openHistory(location.storeURL)
        defer { sqlite3_close(database) }
        run("INSERT INTO ATRANSACTION VALUES(500, 10); PRAGMA wal_checkpoint(TRUNCATE)", in: database)
        try LibrarySaves.note(storeURL: location.storeURL)
        XCTAssertEqual(try LibraryNote.read(root: location.syncStateFolder)?.inMainFile?.number, 500)
        run("DELETE FROM ATRANSACTION; PRAGMA wal_checkpoint(TRUNCATE); INSERT INTO ATRANSACTION VALUES(1, 20)", in: database)
        try LibrarySaves.note(storeURL: location.storeURL)
        XCTAssertFalse(try startsOver())
    }

    /// Closed last by another program, or copied as one file: still in WAL
    /// mode, with no log and no index beside it. And a log without its index.
    func testAStoreWithoutItsCompanionsIsNoOtherLibrary() throws {
        let store: ModelContainer = try open("store")
        let live: URL = try XCTUnwrap(store.configurations.first?.url)
        try save("a", in: store)
        try checkpoint(live)
        try FileManager.default.copyItem(at: live, to: location.storeURL)
        let engine: URL = try makeProgress()
        try LibrarySaves.note(storeURL: location.storeURL)
        XCTAssertFalse(try startsOver())
        XCTAssertFalse(FileManager.default.fileExists(atPath: location.storeURL.path + "-wal"))

        try save("b", in: store)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: live.path + "-wal"), to: URL(fileURLWithPath: location.storeURL.path + "-wal"))
        XCTAssertFalse(try startsOver())
        XCTAssertEqual(try SyncStateStore(folder: engine).allBaseKeys().count, 1)
        withExtendedLifetime(store) {}
    }

    /// A question without an answer forgets nothing.
    func testAStoreThatCannotBeReadStopsTheLaunch() throws {
        let store: ModelContainer = try open("store")
        try save("a", in: store)
        try putInPlace(copy(store, as: "copy.store"))
        let engine: URL = try makeProgress()
        try LibrarySaves.note(storeURL: location.storeURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: location.storeURL.path)
        XCTAssertThrowsError(try startsOver())
        XCTAssertEqual(try SyncStateStore(folder: engine).allBaseKeys().count, 1)
    }
}
