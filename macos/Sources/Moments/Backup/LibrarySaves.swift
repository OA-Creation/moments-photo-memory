// high-risk: sharing, backups: whether the library is the one the sync progress was written for
import Foundation
import MomentsCore
import SQLite3

/// The library's saves, as its store's own history lists them (the one
/// SwiftData's `fetchHistory` reads). Asked with SQL: the question comes
/// before the store opens and may be upgraded, and while the app uses it.
enum LibrarySaves {
    struct Problem: Error {
        let code: Int32
        /// SQLite says the file itself is broken.
        var isDamage: Bool { code == SQLITE_CORRUPT || code == SQLITE_NOTADB }
    }

    private static let writing = NSLock()

    /// Notes the newest save beside the sync progress (``LibraryNote``).
    /// Without it no server versions may be written, so a failure is thrown.
    static func note(storeURL: URL) throws {
        let root: URL = storeURL.deletingLastPathComponent().appending(path: "Sync", directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: root.path) else { return }
        // Two engines may ask at once: the later answer is written last.
        writing.lock()
        defer { writing.unlock() }
        // The main file first: it never holds more than the whole store.
        let inMainFile: LibrarySave? = newestInMainFile(of: storeURL, notedIn: root)
        guard let newest = try newest(in: storeURL) else { return try LibraryNote.remove(root: root) }
        try LibraryNote(newest: newest, inMainFile: inMainFile).write(root: root)
    }

    /// The store may be folding its log into the main file just now; what was
    /// read then is not used. The earlier note of it still holds, unless an
    /// upgrade began the history afresh.
    private static func newestInMainFile(of storeURL: URL, notedIn root: URL) -> LibrarySave? {
        let before: Date? = modified(storeURL)
        if let read = try? Optional.some(newest(in: storeURL, mainFileAlone: true)), before != nil, before == modified(storeURL) { return read }
        guard let earlier = (try? LibraryNote.read(root: root))?.inMainFile, (try? holds(earlier, in: storeURL)) == true else { return nil }
        return earlier
    }

    /// At launch, before the store opens: a store that was put back by hand,
    /// or is gone, does not hold the save the sync progress was written for.
    /// Then it is treated as after the app's own restore: sharing reads all
    /// of iCloud again and merges, nothing is read as deleted here, and the
    /// photos in Recently Deleted get their 30 days again. A damaged store
    /// counts as gone, whether or not it still opens. What can't be asked or
    /// forgotten is thrown: the library must not open beside progress that
    /// may not be its own.
    @discardableResult
    static func startOverIfReplaced(location: LibraryLocation, defaults: UserDefaults, now: Date = .now) throws -> Bool {
        let store: URL = location.storeURL
        var isUsable: Bool = FileManager.default.fileExists(atPath: store.path)
        do {
            guard try LibraryNote.isOfAnotherLibrary(root: location.syncStateFolder, holds: { (note: LibraryNote) throws -> Bool in
                guard isUsable else { return false }
                if let inMainFile = note.inMainFile, try !mainFileHolds(inMainFile, in: store) { return false }
                return try holds(note.newest, in: store)
            }) else { return false }
        } catch let problem as Problem where problem.isDamage {
            isUsable = false
        }
        MomentsLog.notice(.sharing, "library-was-replaced")
        defaults.set(now, forKey: RecentlyDeleted.libraryRestoredAtKey)
        try SyncStateStore.forgetProgressAfterRestore(
            root: location.syncStateFolder, restoredAt: now, rebuildingEmptyLibrary: !isUsable,
            indexedCircleIDs: { Array(CircleAccountIndex.load(accountFolder: $0).entries.keys) }
        )
        return true
    }

    /// Nil when the store has no history.
    static func newest(in storeURL: URL, mainFileAlone: Bool = false) throws -> LibrarySave? {
        try row("SELECT Z_PK, ZTIMESTAMP FROM ATRANSACTION ORDER BY Z_PK DESC LIMIT 1", in: storeURL, mainFileAlone: mainFileAlone) {
            LibrarySave(number: sqlite3_column_int64($0, 0), time: sqlite3_column_double($0, 1))
        }
    }

    /// Whether the store holds this save, or has forgotten it: history may be
    /// trimmed from its start, and then all that is left is later.
    static func holds(_ save: LibrarySave, in storeURL: URL, mainFileAlone: Bool = false) throws -> Bool {
        let found: Bool? = try row(
            "SELECT (SELECT COUNT(*) FROM ATRANSACTION WHERE Z_PK = ?1 AND ZTIMESTAMP = ?2) > 0 OR (SELECT MIN(Z_PK) FROM ATRANSACTION) > ?1",
            in: storeURL, mainFileAlone: mainFileAlone,
            binding: {
                sqlite3_bind_int64($0, 1, save.number)
                sqlite3_bind_double($0, 2, save.time)
            },
            read: { sqlite3_column_int($0, 0) == 1 }
        )
        return found == true
    }

    /// Cut off while the log was being folded in, the main file is whole only
    /// together with its log: damage here is no answer, and the whole store
    /// is asked next.
    private static func mainFileHolds(_ save: LibrarySave, in storeURL: URL) throws -> Bool {
        do {
            return try holds(save, in: storeURL, mainFileAlone: true)
        } catch let problem as Problem where problem.isDamage {
            return true
        }
    }

    private static func modified(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// The first row, or nil when there is none or no such table.
    private static func row<Value>(
        _ sql: String, in storeURL: URL, mainFileAlone: Bool,
        binding: (OpaquePointer?) -> Void = { _ in }, read: (OpaquePointer?) -> Value
    ) throws -> Value? {
        func ask(_ name: String, _ flags: Int32) throws -> Value? {
            var database: OpaquePointer?
            let opened: Int32 = sqlite3_open_v2(name, &database, flags, nil)
            defer { sqlite3_close(database) }
            guard opened == SQLITE_OK else { throw Problem(code: opened) }
            sqlite3_busy_timeout(database, 5_000)
            var statement: OpaquePointer?
            let prepared: Int32 = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
            defer { sqlite3_finalize(statement) }
            if prepared == SQLITE_ERROR { return nil }
            guard prepared == SQLITE_OK else { throw Problem(code: prepared) }
            binding(statement)
            switch sqlite3_step(statement) {
            case SQLITE_ROW: return read(statement)
            case SQLITE_DONE: return nil
            case let code: throw Problem(code: code)
            }
        }
        // A read-only connection can't read a store in WAL mode without its
        // companions (`MomentsPersistence.inspectLegacyStore`). Without a log
        // the main file holds everything.
        let hasLog: Bool = ["-wal", "-journal"].contains { FileManager.default.fileExists(atPath: storeURL.path + $0) }
        if mainFileAlone || !hasLog {
            var file = URLComponents()
            file.scheme = "file"
            file.path = storeURL.path
            file.queryItems = [URLQueryItem(name: "immutable", value: "1")]
            return try ask(file.string ?? "", SQLITE_OPEN_READONLY | SQLITE_OPEN_URI)
        }
        do {
            return try ask(storeURL.path, SQLITE_OPEN_READONLY)
        } catch let problem as Problem where problem.code == SQLITE_CANTOPEN {
            // Only the log's index is missing: reading makes it again, as
            // opening the library is about to.
            return try ask(storeURL.path, SQLITE_OPEN_READWRITE)
        }
    }
}
