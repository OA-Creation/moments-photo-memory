// not-high-risk: rebuildable local translation cache next to the library store; lost entries retranslate from original text
import Foundation
import MomentsCore
import SQLite3

/// A cached translation entry stored in the local `TranslationCache/` beside
/// the Moments library store.
struct TranslationCacheEntry: Equatable, Sendable {
    let key: TranslationCacheKey
    let sourceLanguage: TranslationLanguage
    let translatedText: String
    let providerDisplayName: String
    let createdAt: Date
    let lastAccessedAt: Date
    let byteSize: Int

    func asTranslationResult(id: String) -> TranslationResult {
        TranslationResult(
            id: id,
            translatedText: translatedText,
            sourceLanguage: sourceLanguage,
            targetLanguage: key.targetLanguage,
            engineTier: key.engineTier,
            providerDisplayName: providerDisplayName
        )
    }
}

/// Snapshot of the library store's identity beside the cache so account
/// switches (`Moments.store-owner`), backup restores (`BackupRestoreNotice`),
/// and store replacements (`Moments.store` file inode) automatically clear
/// stale cached translations without modifying `LibraryBackup.swift`.
struct TranslationLibraryIdentity: Equatable, Sendable {
    let ownerHash: String?
    let restoredBackupTimestamp: TimeInterval?
    let storeFileNumber: UInt64?

    var serialized: String {
        let owner = ownerHash ?? ""
        let restored = restoredBackupTimestamp.map { String(format: "%.3f", $0) } ?? ""
        let inode = storeFileNumber.map(String.init) ?? ""
        return "\(owner)|\(restored)|\(inode)"
    }

    var isEmpty: Bool {
        ownerHash == nil && restoredBackupTimestamp == nil && storeFileNumber == nil
    }

    static func capture(
        storeFolder: URL,
        storeName: String = "Moments.store",
        defaults: UserDefaults = .standard
    ) -> TranslationLibraryIdentity {
        let ownerURL = storeFolder.appending(path: "\(storeName)-owner")
        let ownerHash: String?
        if let data = try? Data(contentsOf: ownerURL),
           let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty
        {
            ownerHash = raw
        } else {
            ownerHash = nil
        }

        let restoredTimestamp = BackupRestoreNotice.read(defaults)?.restoredBackupDate?.timeIntervalSinceReferenceDate

        let storeURL = storeFolder.appending(path: storeName)
        let attributes = try? FileManager.default.attributesOfItem(atPath: storeURL.path)
        let fileNumber = (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value

        return TranslationLibraryIdentity(
            ownerHash: ownerHash,
            restoredBackupTimestamp: restoredTimestamp,
            storeFileNumber: fileNumber
        )
    }
}

/// Local, rebuildable translation cache stored in `<storeFolder>/TranslationCache/`.
///
/// Design invariants:
/// - **Zero SwiftData schema changes**: backed by a standalone SQLite database
///   (`translations.sqlite`) plus a bounded in-memory lookup table for 0 ms L0
///   rendering hits.
/// - **Content-addressed keys**: keyed by
///   `(SHA256(sourceText), targetLanguage, engineTier, glossaryHash)` via
///   `TranslationCacheKey`. Editing the source text changes its SHA-256 and
///   automatically triggers retranslation.
/// - **Bounded LRU retention**: entries older than `maxAge` (default 90 days)
///   are expired and oldest-accessed entries are evicted whenever total stored
///   size exceeds `maxBytes` (default 20 MB).
/// - **Excluded from backups**: never copied into Moments' rolling daily
///   backups (`LibraryBackup.makeBackup`) and marked `isExcludedFromBackup`
///   for system/iCloud device backups.
final class TranslationCache: @unchecked Sendable {
    static let folderName = "TranslationCache"
    static let databaseFileName = "translations.sqlite"

    /// Default retention window: 90 days since last access.
    static let defaultMaxAge: TimeInterval = 90 * 24 * 60 * 60
    /// Default total byte budget: 20 MB.
    static let defaultMaxBytes: Int = 20 * 1_024 * 1_024
    /// Maximum entries kept hot in the synchronous L0 memory dictionary.
    static let defaultMemoryLimit: Int = 2_000

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let identityMetaKey = "library_identity"

    let directoryURL: URL
    let maxAge: TimeInterval
    let maxBytes: Int
    let memoryLimit: Int

    private let lock = NSLock()
    private var database: OpaquePointer?
    private var memoryByStorageKey: [String: TranslationCacheEntry] = [:]
    private var totalStoredBytes: Int = 0
    private var cachedEntryCount: Int = 0

    /// Returns `<storeFolder>/TranslationCache/`.
    static func directoryURL(storeFolder: URL = MomentsPersistence.defaultStoreFolder()) -> URL {
        storeFolder.appending(path: folderName, directoryHint: .isDirectory)
    }

    /// Returns the live cache folder, automatically isolating DEBUG unit and
    /// UI tests away from the owner's real Application Support directory.
    static func liveDirectoryURL() -> URL {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let flagIndex = args.firstIndex(of: "-MomentsUITestStoreDirectory"),
           args.indices.contains(flagIndex + 1)
        {
            let testFolder = URL(fileURLWithPath: args[flagIndex + 1], isDirectory: true)
            return directoryURL(storeFolder: testFolder)
        }
        if args.contains("-MomentsUITesting")
            || args.contains("-MomentsPhoneScenario")
            || UnitTestHostDelegate.isUnitTestHost
        {
            return FileManager.default.temporaryDirectory
                .appending(path: "Moments-TestTranslationCache-\(ProcessInfo.processInfo.processIdentifier)", directoryHint: .isDirectory)
        }
        #endif
        return directoryURL(storeFolder: MomentsPersistence.defaultStoreFolder())
    }

    init(
        directoryURL: URL = TranslationCache.liveDirectoryURL(),
        maxAge: TimeInterval = TranslationCache.defaultMaxAge,
        maxBytes: Int = TranslationCache.defaultMaxBytes,
        memoryLimit: Int = TranslationCache.defaultMemoryLimit
    ) {
        self.directoryURL = directoryURL
        self.maxAge = max(1, maxAge)
        self.maxBytes = max(256, maxBytes)
        self.memoryLimit = max(16, memoryLimit)
        openDatabaseLocked()
    }

    deinit {
        lock.lock()
        if let database {
            sqlite3_close(database)
            self.database = nil
        }
        lock.unlock()
    }

    /// URL of the SQLite file inside `directoryURL`.
    var databaseURL: URL {
        directoryURL.appending(path: Self.databaseFileName)
    }

    // MARK: - L0 Lookup

    /// Exact-key lookup for `(sourceTextSHA256, targetLanguage, engineTier, glossaryHash)`.
    /// Hits the in-memory table first (0 ms) and falls through to SQLite on cold start.
    func entry(for key: TranslationCacheKey, now: Date = .now) -> TranslationCacheEntry? {
        lock.lock()
        defer { lock.unlock() }

        let storageKey = key.storageKey
        if let cached = memoryByStorageKey[storageKey] {
            if isExpired(cached, now: now) {
                deleteLocked(storageKey: storageKey)
                return nil
            }
            let touched = touchLocked(cached, now: now)
            return touched
        }

        guard let loaded = loadEntryLocked(storageKey: storageKey) else {
            return nil
        }
        if isExpired(loaded, now: now) {
            deleteLocked(storageKey: storageKey)
            return nil
        }
        let touched = touchLocked(loaded, now: now)
        insertMemoryLocked(touched)
        return touched
    }

    /// Returns the best non-expired cached entry for `(sourceText, targetLanguage, glossary)`
    /// across engine tiers, preferring cloud AI refinements over Apple
    /// high-fidelity over Apple low-latency.
    func bestEntry(
        sourceText: String,
        targetLanguage: TranslationLanguage,
        glossary: TranslationGlossary = .empty,
        now: Date = .now
    ) -> TranslationCacheEntry? {
        bestEntry(
            sourceTextSHA256: TranslationCacheKey.hashText(sourceText),
            targetLanguage: targetLanguage,
            glossaryHash: glossary.fingerprint,
            now: now
        )
    }

    /// Returns the best non-expired cached entry for precomputed hashes across
    /// engine tiers (cloud AI > Apple high-fidelity > Apple low-latency).
    func bestEntry(
        sourceTextSHA256: String,
        targetLanguage: TranslationLanguage,
        glossaryHash: String = "none",
        formatVersion: Int = TranslationCacheKey.currentFormatVersion,
        now: Date = .now
    ) -> TranslationCacheEntry? {
        lock.lock()
        defer { lock.unlock() }

        let normalizedSource = sourceTextSHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedGlossary = glossaryHash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let effectiveGlossary = normalizedGlossary.isEmpty ? "none" : normalizedGlossary

        let candidates = loadEntriesLocked(
            sourceHash: normalizedSource,
            targetLanguage: targetLanguage,
            glossaryHash: effectiveGlossary,
            formatVersion: formatVersion
        )

        var valid: [TranslationCacheEntry] = []
        for candidate in candidates {
            if isExpired(candidate, now: now) {
                deleteLocked(storageKey: candidate.key.storageKey)
            } else {
                valid.append(candidate)
            }
        }

        guard let chosen = valid.max(by: { lhs, rhs in
            let leftRank = Self.tierPriority(lhs.key.engineTier)
            let rightRank = Self.tierPriority(rhs.key.engineTier)
            if leftRank != rightRank {
                return leftRank < rightRank
            }
            return lhs.createdAt.timeIntervalSinceReferenceDate < rhs.createdAt.timeIntervalSinceReferenceDate
        }) else {
            return nil
        }

        let touched = touchLocked(chosen, now: now)
        insertMemoryLocked(touched)
        return touched
    }

    // MARK: - Store & Eviction

    /// Inserts or updates a translation entry and enforces LRU byte/age limits.
    @discardableResult
    func store(
        key: TranslationCacheKey,
        sourceLanguage: TranslationLanguage,
        translatedText: String,
        providerDisplayName: String,
        now: Date = .now
    ) -> TranslationCacheEntry {
        lock.lock()
        defer { lock.unlock() }

        let byteSize = Self.estimatedByteSize(
            key: key,
            sourceLanguage: sourceLanguage,
            translatedText: translatedText,
            providerDisplayName: providerDisplayName
        )
        let entry = TranslationCacheEntry(
            key: key,
            sourceLanguage: sourceLanguage,
            translatedText: translatedText,
            providerDisplayName: providerDisplayName,
            createdAt: now,
            lastAccessedAt: now,
            byteSize: byteSize
        )

        upsertLocked(entry)
        insertMemoryLocked(entry)

        if totalStoredBytes > maxBytes {
            pruneLocked(now: now)
        }
        return entry
    }

    /// Convenience helper storing a `TranslationResult` for `sourceText` and `glossary`.
    @discardableResult
    func store(
        result: TranslationResult,
        sourceText: String,
        glossary: TranslationGlossary = .empty,
        now: Date = .now
    ) -> TranslationCacheEntry {
        let key = TranslationCacheKey(
            sourceText: sourceText,
            targetLanguage: result.targetLanguage,
            engineTier: result.engineTier,
            glossary: glossary
        )
        return store(
            key: key,
            sourceLanguage: result.sourceLanguage,
            translatedText: result.translatedText,
            providerDisplayName: result.providerDisplayName,
            now: now
        )
    }

    /// Removes entries older than `maxAge` and evicts least-recently-used
    /// entries until total stored bytes are at or below `maxBytes`.
    func prune(now: Date = .now) {
        lock.lock()
        defer { lock.unlock() }
        pruneLocked(now: now)
    }

    /// Removes all cached entries from memory and disk.
    func clearAll() {
        lock.lock()
        defer { lock.unlock() }
        clearAllLocked()
    }

    /// Current number of entries in the cache.
    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return cachedEntryCount
    }

    /// Current estimated byte usage of all entries in the cache.
    var totalBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return totalStoredBytes
    }

    // MARK: - Library Identity Reconciliation (Account Switch & Backup Restore)

    /// Compares the library store's current identity (owner hash on iPhone,
    /// last backup restore notice, and store file inode) against the stamp
    /// stored when this cache was last used.
    ///
    /// When the account switched or a backup was restored, all cached entries
    /// are cleared immediately so translations from a previous account or
    /// replaced library are never left behind. Returns `true` if the cache was
    /// cleared.
    @discardableResult
    func reconcileLibraryIdentity(
        storeFolder: URL,
        storeName: String = "Moments.store",
        defaults: UserDefaults = .standard
    ) -> Bool {
        let current = TranslationLibraryIdentity.capture(
            storeFolder: storeFolder,
            storeName: storeName,
            defaults: defaults
        )
        return reconcileLibraryIdentity(current)
    }

    /// Pure-identity overload for deterministic unit tests.
    @discardableResult
    func reconcileLibraryIdentity(_ current: TranslationLibraryIdentity) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        let previous = readMetaLocked(key: Self.identityMetaKey)
        if let previous, !previous.isEmpty, previous != current.serialized {
            clearAllLocked()
            writeMetaLocked(key: Self.identityMetaKey, value: current.serialized)
            MomentsLog.notice(.app, "translation-cache-reset-library-change")
            return true
        }
        if previous == nil && !current.isEmpty {
            writeMetaLocked(key: Self.identityMetaKey, value: current.serialized)
        }
        return false
    }

    /// Moves the entire `TranslationCache/` folder into `backupFolder` (or
    /// removes it if empty) and reopens a fresh empty cache.
    func archiveAside(into backupFolder: URL) throws {
        lock.lock()
        defer { lock.unlock() }

        closeDatabaseLocked()
        memoryByStorageKey.removeAll()
        totalStoredBytes = 0
        cachedEntryCount = 0

        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: directoryURL.path) {
            let destination = backupFolder.appending(path: directoryURL.lastPathComponent, directoryHint: .isDirectory)
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: destination)
            }
            try fileManager.moveItem(at: directoryURL, to: destination)
        }
        openDatabaseLocked()
    }

    // MARK: - Private SQLite Implementation

    private func openDatabaseLocked() {
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutableDir = directoryURL
            try? mutableDir.setResourceValues(values)
        } catch {
            MomentsLog.error(.app, "translation-cache-dir-create-failed", error: error)
            return
        }

        if !openAndInitializeSQLiteLocked() {
            // Rebuildable cache: drop corrupt files and recreate cleanly.
            closeDatabaseLocked()
            removeDatabaseFilesLocked()
            _ = openAndInitializeSQLiteLocked()
        }
        refreshStatsLocked()
    }

    private func openAndInitializeSQLiteLocked() -> Bool {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(databaseURL.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            return false
        }
        sqlite3_busy_timeout(handle, 2_000)

        let schemaSQL = """
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=NORMAL;
        CREATE TABLE IF NOT EXISTS translation_entries (
            storage_key TEXT PRIMARY KEY NOT NULL,
            source_hash TEXT NOT NULL,
            target_lang TEXT NOT NULL,
            engine_tier TEXT NOT NULL,
            glossary_hash TEXT NOT NULL,
            format_version INTEGER NOT NULL,
            source_lang TEXT NOT NULL,
            translated_text TEXT NOT NULL,
            provider_name TEXT NOT NULL,
            byte_size INTEGER NOT NULL,
            created_at REAL NOT NULL,
            last_accessed_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_translation_lru
            ON translation_entries(last_accessed_at ASC);
        CREATE INDEX IF NOT EXISTS idx_translation_source_target
            ON translation_entries(source_hash, target_lang, glossary_hash, format_version);
        CREATE TABLE IF NOT EXISTS cache_meta (
            meta_key TEXT PRIMARY KEY NOT NULL,
            meta_value TEXT NOT NULL
        );
        """

        guard sqlite3_exec(handle, schemaSQL, nil, nil, nil) == SQLITE_OK else {
            sqlite3_close(handle)
            return false
        }
        self.database = handle
        return true
    }

    private func closeDatabaseLocked() {
        if let database {
            sqlite3_close(database)
            self.database = nil
        }
    }

    private func removeDatabaseFilesLocked() {
        let fileManager = FileManager.default
        let base = databaseURL.path
        for suffix in ["", "-wal", "-shm"] {
            let path = base + suffix
            if fileManager.fileExists(atPath: path) {
                try? fileManager.removeItem(atPath: path)
            }
        }
    }

    private func refreshStatsLocked() {
        guard let database else {
            totalStoredBytes = 0
            cachedEntryCount = 0
            return
        }
        var statement: OpaquePointer?
        let sql = "SELECT COUNT(*), COALESCE(SUM(byte_size), 0) FROM translation_entries;"
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(statement) }
        if sqlite3_step(statement) == SQLITE_ROW {
            cachedEntryCount = Int(sqlite3_column_int64(statement, 0))
            totalStoredBytes = Int(sqlite3_column_int64(statement, 1))
        }
    }

    private func upsertLocked(_ entry: TranslationCacheEntry) {
        guard let database else { return }
        let sql = """
        INSERT INTO translation_entries (
            storage_key, source_hash, target_lang, engine_tier, glossary_hash,
            format_version, source_lang, translated_text, provider_name,
            byte_size, created_at, last_accessed_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(storage_key) DO UPDATE SET
            source_lang = excluded.source_lang,
            translated_text = excluded.translated_text,
            provider_name = excluded.provider_name,
            byte_size = excluded.byte_size,
            created_at = excluded.created_at,
            last_accessed_at = excluded.last_accessed_at;
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(statement) }

        bindText(statement, 1, entry.key.storageKey)
        bindText(statement, 2, entry.key.sourceTextSHA256)
        bindText(statement, 3, entry.key.targetLanguage.canonicalCode)
        bindText(statement, 4, entry.key.engineTier.cacheIdentifier)
        bindText(statement, 5, entry.key.glossaryHash)
        sqlite3_bind_int64(statement, 6, Int64(entry.key.formatVersion))
        bindText(statement, 7, entry.sourceLanguage.canonicalCode)
        bindText(statement, 8, entry.translatedText)
        bindText(statement, 9, entry.providerDisplayName)
        sqlite3_bind_int64(statement, 10, Int64(entry.byteSize))
        sqlite3_bind_double(statement, 11, entry.createdAt.timeIntervalSinceReferenceDate)
        sqlite3_bind_double(statement, 12, entry.lastAccessedAt.timeIntervalSinceReferenceDate)

        if sqlite3_step(statement) == SQLITE_DONE {
            refreshStatsLocked()
        }
    }

    private func loadEntryLocked(storageKey: String) -> TranslationCacheEntry? {
        guard let database else { return nil }
        let sql = """
        SELECT source_hash, target_lang, engine_tier, glossary_hash, format_version,
               source_lang, translated_text, provider_name, byte_size, created_at, last_accessed_at
        FROM translation_entries
        WHERE storage_key = ?
        LIMIT 1;
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }

        bindText(statement, 1, storageKey)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return decodeRow(statement)
    }

    private func loadEntriesLocked(
        sourceHash: String,
        targetLanguage: TranslationLanguage,
        glossaryHash: String,
        formatVersion: Int
    ) -> [TranslationCacheEntry] {
        guard let database else { return [] }
        let sql = """
        SELECT source_hash, target_lang, engine_tier, glossary_hash, format_version,
               source_lang, translated_text, provider_name, byte_size, created_at, last_accessed_at
        FROM translation_entries
        WHERE source_hash = ? AND target_lang = ? AND glossary_hash = ? AND format_version = ?;
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }

        bindText(statement, 1, sourceHash)
        bindText(statement, 2, targetLanguage.canonicalCode)
        bindText(statement, 3, glossaryHash)
        sqlite3_bind_int64(statement, 4, Int64(formatVersion))

        var results: [TranslationCacheEntry] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let entry = decodeRow(statement) {
                results.append(entry)
            }
        }
        return results
    }

    private func touchLocked(_ entry: TranslationCacheEntry, now: Date) -> TranslationCacheEntry {
        let elapsed = abs(now.timeIntervalSince(entry.lastAccessedAt))
        guard elapsed > 0.001 else { return entry }

        let updated = TranslationCacheEntry(
            key: entry.key,
            sourceLanguage: entry.sourceLanguage,
            translatedText: entry.translatedText,
            providerDisplayName: entry.providerDisplayName,
            createdAt: entry.createdAt,
            lastAccessedAt: now,
            byteSize: entry.byteSize
        )
        memoryByStorageKey[entry.key.storageKey] = updated

        if let database {
            let sql = "UPDATE translation_entries SET last_accessed_at = ? WHERE storage_key = ?;"
            var statement: OpaquePointer?
            if sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK {
                defer { sqlite3_finalize(statement) }
                sqlite3_bind_double(statement, 1, now.timeIntervalSinceReferenceDate)
                bindText(statement, 2, entry.key.storageKey)
                _ = sqlite3_step(statement)
            }
        }
        return updated
    }

    private func deleteLocked(storageKey: String) {
        memoryByStorageKey.removeValue(forKey: storageKey)
        guard let database else { return }
        let sql = "DELETE FROM translation_entries WHERE storage_key = ?;"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(statement) }
        bindText(statement, 1, storageKey)
        if sqlite3_step(statement) == SQLITE_DONE {
            refreshStatsLocked()
        }
    }

    private func pruneLocked(now: Date) {
        guard let database else { return }

        // 1. Age-based expiry (default 90 days since last access).
        let cutoff = now.timeIntervalSinceReferenceDate - maxAge
        var expiredKeys: [String] = []
        let selectExpiredSQL = "SELECT storage_key FROM translation_entries WHERE last_accessed_at < ?;"
        var selectExpired: OpaquePointer?
        if sqlite3_prepare_v2(database, selectExpiredSQL, -1, &selectExpired, nil) == SQLITE_OK {
            defer { sqlite3_finalize(selectExpired) }
            sqlite3_bind_double(selectExpired, 1, cutoff)
            while sqlite3_step(selectExpired) == SQLITE_ROW {
                if let key = readText(selectExpired, 0) {
                    expiredKeys.append(key)
                }
            }
        }
        if !expiredKeys.isEmpty {
            let deleteExpiredSQL = "DELETE FROM translation_entries WHERE last_accessed_at < ?;"
            var deleteExpired: OpaquePointer?
            if sqlite3_prepare_v2(database, deleteExpiredSQL, -1, &deleteExpired, nil) == SQLITE_OK {
                defer { sqlite3_finalize(deleteExpired) }
                sqlite3_bind_double(deleteExpired, 1, cutoff)
                _ = sqlite3_step(deleteExpired)
            }
            for key in expiredKeys {
                memoryByStorageKey.removeValue(forKey: key)
            }
        }

        refreshStatsLocked()

        // 2. Byte-budget LRU eviction (default 20 MB cap).
        guard totalStoredBytes > maxBytes else { return }

        let selectOrderSQL = "SELECT storage_key, byte_size FROM translation_entries ORDER BY last_accessed_at ASC, created_at ASC;"
        var selectOrder: OpaquePointer?
        guard sqlite3_prepare_v2(database, selectOrderSQL, -1, &selectOrder, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(selectOrder) }

        var keysToEvict: [String] = []
        var remainingBytes = totalStoredBytes
        while remainingBytes > maxBytes, sqlite3_step(selectOrder) == SQLITE_ROW {
            if let key = readText(selectOrder, 0) {
                let size = Int(sqlite3_column_int64(selectOrder, 1))
                keysToEvict.append(key)
                remainingBytes -= size
            }
        }

        guard !keysToEvict.isEmpty else { return }
        _ = sqlite3_exec(database, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil)
        let deleteOneSQL = "DELETE FROM translation_entries WHERE storage_key = ?;"
        var deleteOne: OpaquePointer?
        if sqlite3_prepare_v2(database, deleteOneSQL, -1, &deleteOne, nil) == SQLITE_OK {
            defer { sqlite3_finalize(deleteOne) }
            for key in keysToEvict {
                sqlite3_reset(deleteOne)
                sqlite3_clear_bindings(deleteOne)
                bindText(deleteOne, 1, key)
                _ = sqlite3_step(deleteOne)
                memoryByStorageKey.removeValue(forKey: key)
            }
        }
        _ = sqlite3_exec(database, "COMMIT;", nil, nil, nil)
        refreshStatsLocked()
    }

    private func clearAllLocked() {
        memoryByStorageKey.removeAll()
        totalStoredBytes = 0
        cachedEntryCount = 0
        guard let database else { return }
        _ = sqlite3_exec(database, "DELETE FROM translation_entries;", nil, nil, nil)
        refreshStatsLocked()
    }

    private func readMetaLocked(key: String) -> String? {
        guard let database else { return nil }
        let sql = "SELECT meta_value FROM cache_meta WHERE meta_key = ? LIMIT 1;"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        bindText(statement, 1, key)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return readText(statement, 0)
    }

    private func writeMetaLocked(key: String, value: String) {
        guard let database else { return }
        let sql = """
        INSERT INTO cache_meta (meta_key, meta_value) VALUES (?, ?)
        ON CONFLICT(meta_key) DO UPDATE SET meta_value = excluded.meta_value;
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(statement) }
        bindText(statement, 1, key)
        bindText(statement, 2, value)
        _ = sqlite3_step(statement)
    }

    private func insertMemoryLocked(_ entry: TranslationCacheEntry) {
        memoryByStorageKey[entry.key.storageKey] = entry
        if memoryByStorageKey.count > memoryLimit {
            let overflow = memoryByStorageKey.count - memoryLimit
            let oldestKeys = memoryByStorageKey
                .sorted { $0.value.lastAccessedAt.timeIntervalSinceReferenceDate < $1.value.lastAccessedAt.timeIntervalSinceReferenceDate }
                .prefix(overflow)
                .map(\.key)
            for key in oldestKeys {
                memoryByStorageKey.removeValue(forKey: key)
            }
        }
    }

    private func isExpired(_ entry: TranslationCacheEntry, now: Date) -> Bool {
        now.timeIntervalSince(entry.lastAccessedAt) > maxAge
    }

    private func decodeRow(_ statement: OpaquePointer?) -> TranslationCacheEntry? {
        guard let sourceHash = readText(statement, 0),
              let targetRaw = readText(statement, 1),
              let targetLanguage = TranslationLanguage(identifier: targetRaw),
              let tierRaw = readText(statement, 2),
              let engineTier = Self.decodeEngineTier(tierRaw),
              let glossaryHash = readText(statement, 3),
              let sourceRaw = readText(statement, 5),
              let sourceLanguage = TranslationLanguage(identifier: sourceRaw),
              let translatedText = readText(statement, 6),
              let providerDisplayName = readText(statement, 7)
        else {
            return nil
        }
        let formatVersion = Int(sqlite3_column_int64(statement, 4))
        let byteSize = Int(sqlite3_column_int64(statement, 8))
        let createdAt = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(statement, 9))
        let lastAccessedAt = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(statement, 10))
        let key = TranslationCacheKey(
            sourceTextSHA256: sourceHash,
            targetLanguage: targetLanguage,
            engineTier: engineTier,
            glossaryHash: glossaryHash,
            formatVersion: formatVersion
        )
        return TranslationCacheEntry(
            key: key,
            sourceLanguage: sourceLanguage,
            translatedText: translatedText,
            providerDisplayName: providerDisplayName,
            createdAt: createdAt,
            lastAccessedAt: lastAccessedAt,
            byteSize: byteSize
        )
    }

    private func bindText(_ statement: OpaquePointer?, _ index: Int32, _ value: String) {
        sqlite3_bind_text(statement, index, value, -1, Self.sqliteTransient)
    }

    private func readText(_ statement: OpaquePointer?, _ column: Int32) -> String? {
        guard let pointer = sqlite3_column_text(statement, column) else { return nil }
        return String(cString: pointer)
    }

    private static func decodeEngineTier(_ identifier: String) -> TranslationEngineTier? {
        switch identifier {
        case "apple-low-latency":
            return .appleLowLatency
        case "apple-high-fidelity":
            return .appleHighFidelity
        case "cloud-ai":
            return .cloudAI(modelID: "")
        default:
            if identifier.hasPrefix("cloud-ai:") {
                let modelID = String(identifier.dropFirst("cloud-ai:".count))
                return .cloudAI(modelID: modelID)
            }
            return nil
        }
    }

    private static func tierPriority(_ tier: TranslationEngineTier) -> Int {
        switch tier {
        case .appleLowLatency: return 1
        case .appleHighFidelity: return 2
        case .cloudAI: return 3
        }
    }

    private static func estimatedByteSize(
        key: TranslationCacheKey,
        sourceLanguage: TranslationLanguage,
        translatedText: String,
        providerDisplayName: String
    ) -> Int {
        let variableBytes = key.storageKey.utf8.count
            + key.sourceTextSHA256.utf8.count
            + key.targetLanguage.canonicalCode.utf8.count
            + key.engineTier.cacheIdentifier.utf8.count
            + key.glossaryHash.utf8.count
            + sourceLanguage.canonicalCode.utf8.count
            + translatedText.utf8.count
            + providerDisplayName.utf8.count
        // Fixed SQLite row metadata overhead (~64 bytes).
        return variableBytes + 64
    }
}
