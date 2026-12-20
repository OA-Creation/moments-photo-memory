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
/// switches (`Moments.store-owner`), backup restores (`BackupRestoreNotice`
/// with `failure == nil`), and store replacements (`Moments.store` file inode)
/// automatically clear stale cached translations without modifying
/// `LibraryBackup.swift`.
///
/// The stable store identity (`ownerHash`, `storeFileNumber`,
/// `storeCreationTimestamp`) is tracked separately from one-shot restore
/// notices so dismissing `BackupRestoreAlert` (which clears
/// `BackupRestoreNotice` to `nil`) never falsely invalidates the cache.
struct TranslationLibraryIdentity: Equatable, Sendable {
    let ownerHash: String?
    let storeFileNumber: UInt64?
    let storeCreationTimestamp: TimeInterval?
    /// Populated ONLY when `BackupRestoreNotice` reports a successful restore
    /// (`failure == nil` and `restoredBackupDate != nil`).
    let successfulRestoreTimestamp: TimeInterval?

    init(
        ownerHash: String? = nil,
        storeFileNumber: UInt64? = nil,
        storeCreationTimestamp: TimeInterval? = nil,
        successfulRestoreTimestamp: TimeInterval? = nil
    ) {
        self.ownerHash = ownerHash
        self.storeFileNumber = storeFileNumber
        self.storeCreationTimestamp = storeCreationTimestamp
        self.successfulRestoreTimestamp = successfulRestoreTimestamp
    }

    /// Stable serialized identity of the store on disk (excludes one-shot
    /// restore alert notices).
    var stableSerialized: String {
        let owner = ownerHash ?? ""
        let inode = storeFileNumber.map(String.init) ?? ""
        let created = storeCreationTimestamp.map { String(format: "%.3f", $0) } ?? ""
        return "\(owner)|\(inode)|\(created)"
    }

    var hasStableIdentity: Bool {
        ownerHash != nil || storeFileNumber != nil || storeCreationTimestamp != nil
    }

    var restoreEventSerialized: String? {
        successfulRestoreTimestamp.map { String(format: "%.3f", $0) }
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

        let successfulRestoreTimestamp: TimeInterval?
        if let notice = BackupRestoreNotice.read(defaults),
           notice.failure == nil,
           let restoredDate = notice.restoredBackupDate
        {
            successfulRestoreTimestamp = restoredDate.timeIntervalSinceReferenceDate
        } else {
            successfulRestoreTimestamp = nil
        }

        let storeURL = storeFolder.appending(path: storeName)
        let attributes = try? FileManager.default.attributesOfItem(atPath: storeURL.path)
        let fileNumber = (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value
        let creationTimestamp = (attributes?[.creationDate] as? Date)?.timeIntervalSinceReferenceDate

        return TranslationLibraryIdentity(
            ownerHash: ownerHash,
            storeFileNumber: fileNumber,
            storeCreationTimestamp: creationTimestamp,
            successfulRestoreTimestamp: successfulRestoreTimestamp
        )
    }
}

/// Local, rebuildable translation cache stored in `<storeFolder>/TranslationCache/`.
///
/// Design invariants:
/// - **Zero SwiftData schema changes**: backed by a standalone SQLite database
///   (`translations.sqlite`) plus bounded in-memory lookup tables for both
///   exact-key and `bestEntry` 0 ms L0 rendering hits with zero main-thread
///   SQLite I/O on warm reads.
/// - **Content-addressed keys**: keyed by
///   `(source kind, SHA256(sourceText), targetLanguage, engineTier, glossaryHash)` via
///   `TranslationCacheKey`. Editing the source text changes its SHA-256 and
///   automatically triggers retranslation.
/// - **Bounded LRU retention**: entries older than `maxAge` (default 90 days)
///   are expired and oldest-accessed entries are evicted whenever total stored
///   size exceeds `maxBytes` (default 20 MB). Disk `last_accessed_at` updates
///   are throttled (default 1 hour) and flushed before byte-budget pruning.
/// - **Privacy-clean reset**: `clearAll()` closes and removes
///   `translations.sqlite`, `-wal`, and `-shm` before recreating a clean empty
///   database so previous-account plaintext never lingers in WAL or free pages.
/// - **Excluded from backups**: never copied into Moments' rolling daily
///   backups (`LibraryBackup.makeBackup`) and marked `isExcludedFromBackup`
///   for system/iCloud device backups.
final class TranslationCache: @unchecked Sendable {
    private static let sharedInitLock = NSLock()
    private static var _isSharedInitialized = false

    /// Whether `TranslationCache.shared` has already been instantiated, so
    /// test-host guards can check identity without eagerly opening a DB handle.
    static var isSharedInitialized: Bool {
        sharedInitLock.lock(); defer { sharedInitLock.unlock() }
        return _isSharedInitialized
    }

    /// Shared local translation cache across coordinator, sync pre-warm, and notifications.
    static let shared: TranslationCache = {
        sharedInitLock.lock()
        _isSharedInitialized = true
        sharedInitLock.unlock()
        return TranslationCache()
    }()

    /// Incremental cache change events emitted outside the internal lock for
    /// observers such as `TranslationSearchFeeder` (`LibrarySearchIndex`).
    /// Every event carries a monotonically increasing `version` so synchronous
    /// and asynchronous observers converge deterministically even under
    /// cross-thread reordering.
    enum ChangeEvent: Equatable, Sendable {
        case updated(translationsBySourceHash: [String: [String]], version: UInt64)
        case cleared(version: UInt64)

        var version: UInt64 {
            switch self {
            case .updated(_, let version), .cleared(let version):
                return version
            }
        }
    }

    /// Snapshot of cached translations paired with the cache's `mutationVersion`
    /// at read time so late async snapshots never overwrite newer mutations.
    struct TranslationSnapshot: Equatable, Sendable {
        let version: UInt64
        let translationsBySourceHash: [String: [String]]
    }

    static let folderName = "TranslationCache"
    static let databaseFileName = "translations.sqlite"

    /// Default retention window: 90 days since last access.
    static let defaultMaxAge: TimeInterval = 90 * 24 * 60 * 60
    /// Default total byte budget: 20 MB.
    static let defaultMaxBytes: Int = 20 * 1_024 * 1_024
    /// Maximum entries kept hot in the synchronous L0 memory dictionary.
    static let defaultMemoryLimit: Int = 2_000
    /// Minimum elapsed seconds between disk `last_accessed_at` UPDATE writes
    /// so hot main-thread L0 reads never incur synchronous SQLite write I/O.
    static let defaultTouchWriteInterval: TimeInterval = 3_600

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let identityMetaKey = "library_identity"
    private static let restoreMetaKey = "last_seen_restore_timestamp"

    private struct BestLookupKey: Hashable {
        let sourceHash: String
        let sourceKind: TranslationSourceKind
        let targetCode: String
        let glossaryHash: String
        let formatVersion: Int
    }

    let directoryURL: URL
    let maxAge: TimeInterval
    let maxBytes: Int
    let memoryLimit: Int
    let touchWriteInterval: TimeInterval

    private let lock = NSLock()
    /// Coordinates off-lock `SQLITE_OPEN_READONLY` snapshot readers against
    /// destructive file operations (`clearAll`, `reconcileLibraryIdentity` reset,
    /// `archiveAside`, `deinit`) so WAL `-shm`/`-wal` files are never unlinked
    /// or replaced while a read-only handle is open. Regular L0 `bestEntry`,
    /// `entry`, `store`, and `prune` never touch this condition.
    private let fileLifecycleCondition = NSCondition()
    private var activeSnapshotReaders: Int = 0
    private var pendingExclusiveFileOps: Int = 0
    private var destructiveFileOpInProgress: Bool = false
    private var database: OpaquePointer?
    private var memoryByStorageKey: [String: TranslationCacheEntry] = [:]
    private var memoryBestByKey: [BestLookupKey: TranslationCacheEntry] = [:]
    private var lastPersistedAccessByStorageKey: [String: Date] = [:]
    private var dirtyAccessByStorageKey: [String: Date] = [:]
    private var totalStoredBytes: Int = 0
    private var cachedEntryCount: Int = 0
    private var mutationVersion: UInt64 = 1
    private var lastClearVersion: UInt64 = 0
    private var changeObservers: [UUID: @Sendable (ChangeEvent) -> Void] = [:]

    /// Internal diagnostics counters verified by unit tests to ensure warm L0
    /// `bestEntry` reads perform zero SQLite reads or writes.
    private var _sqliteReadCount: Int = 0
    private var _sqliteTouchWriteCount: Int = 0

    var sqliteReadCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _sqliteReadCount
    }

    var sqliteTouchWriteCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _sqliteTouchWriteCount
    }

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
        if TestDataIsolationGuard.isTestProcess {
            return TestDataIsolationGuard.testTempURL("Moments-TestTranslationCache")
        }
        #endif
        return directoryURL(storeFolder: MomentsPersistence.defaultStoreFolder())
    }

    init(
        directoryURL: URL = TranslationCache.liveDirectoryURL(),
        maxAge: TimeInterval = TranslationCache.defaultMaxAge,
        maxBytes: Int = TranslationCache.defaultMaxBytes,
        memoryLimit: Int = TranslationCache.defaultMemoryLimit,
        touchWriteInterval: TimeInterval = TranslationCache.defaultTouchWriteInterval
    ) {
        self.directoryURL = directoryURL
        self.maxAge = max(1, maxAge)
        self.maxBytes = max(256, maxBytes)
        self.memoryLimit = max(16, memoryLimit)
        self.touchWriteInterval = max(1, touchWriteInterval)
        openDatabaseLocked()
    }

    deinit {
        withExclusiveFileLifecycle {
            lock.lock()
            if let database {
                sqlite3_close(database)
                self.database = nil
            }
            lock.unlock()
        }
    }

    /// URL of the SQLite file inside `directoryURL`.
    var databaseURL: URL {
        directoryURL.appending(path: Self.databaseFileName)
    }

    // MARK: - Change Observation & Search Snapshots

    @discardableResult
    func addChangeObserver(_ observer: @escaping @Sendable (ChangeEvent) -> Void) -> UUID {
        let id = UUID()
        lock.lock(); changeObservers[id] = observer; lock.unlock()
        return id
    }

    func removeChangeObserver(_ id: UUID) {
        lock.lock(); changeObservers.removeValue(forKey: id); lock.unlock()
    }

    #if DEBUG
    var changeObserverCount: Int {
        lock.lock(); defer { lock.unlock() }
        return changeObservers.count
    }

    var currentMutationVersion: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return mutationVersion
    }
    #endif

    /// Returns all non-expired cached translations grouped by `sourceTextSHA256`
    /// together with the cache's monotonic `mutationVersion` at snapshot time.
    /// Scans SQLite on a short-lived `SQLITE_OPEN_READONLY` connection OUTSIDE
    /// `lock` (WAL concurrent read) while holding the file-lifecycle reader gate
    /// so destructive file resets wait for `sqlite3_close(readHandle)`, and
    /// regular L0 `bestEntry` reads remain 0 ms lock-free.
    func translationSnapshotBySourceHash(now: Date = .now) -> TranslationSnapshot {
        for attempt in 0..<2 {
            let outcome: (snapshot: TranslationSnapshot, completed: Bool) = withSnapshotReaderGate {
                lock.lock()
                guard database != nil else {
                    let version = mutationVersion
                    lock.unlock()
                    return (TranslationSnapshot(version: version, translationsBySourceHash: [:]), true)
                }
                let startVersion = mutationVersion
                let startClearVersion = lastClearVersion
                let dbPath = databaseURL.path
                let dirtySnapshot = dirtyAccessByStorageKey
                let retention = maxAge
                lock.unlock()

                var readHandle: OpaquePointer?
                let openFlags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
                guard sqlite3_open_v2(dbPath, &readHandle, openFlags, nil) == SQLITE_OK, let handle = readHandle else {
                    if let readHandle { sqlite3_close(readHandle) }
                    return (TranslationSnapshot(version: 0, translationsBySourceHash: [:]), false)
                }
                sqlite3_busy_timeout(handle, 1_000)

                let scan = Self.readBestTranslations(
                    from: handle,
                    sourceHashes: nil,
                    dirtyAccess: dirtySnapshot,
                    maxAge: retention,
                    now: now
                )
                // Always close the read-only handle BEFORE leaving the reader
                // gate so destructive file ops cannot observe an open `-shm` fd.
                sqlite3_close(handle)

                guard scan.completed else {
                    return (TranslationSnapshot(version: 0, translationsBySourceHash: [:]), false)
                }

                lock.lock()
                let clearedDuringScan = lastClearVersion > startClearVersion
                lock.unlock()

                if clearedDuringScan {
                    return (TranslationSnapshot(version: startVersion, translationsBySourceHash: [:]), true)
                }
                return (TranslationSnapshot(version: startVersion, translationsBySourceHash: scan.translations), true)
            }
            if outcome.completed || attempt == 1 {
                return outcome.snapshot
            }
        }
        return TranslationSnapshot(version: 0, translationsBySourceHash: [:])
    }

    private func withSnapshotReaderGate<T>(_ body: () -> T) -> T {
        fileLifecycleCondition.lock()
        while destructiveFileOpInProgress || pendingExclusiveFileOps > 0 {
            fileLifecycleCondition.wait()
        }
        activeSnapshotReaders += 1
        fileLifecycleCondition.unlock()
        defer {
            fileLifecycleCondition.lock()
            activeSnapshotReaders -= 1
            if activeSnapshotReaders == 0 {
                fileLifecycleCondition.broadcast()
            }
            fileLifecycleCondition.unlock()
        }
        return body()
    }

    private func withExclusiveFileLifecycle<T>(_ body: () throws -> T) rethrows -> T {
        fileLifecycleCondition.lock()
        pendingExclusiveFileOps += 1
        while destructiveFileOpInProgress || activeSnapshotReaders > 0 {
            fileLifecycleCondition.wait()
        }
        pendingExclusiveFileOps -= 1
        destructiveFileOpInProgress = true
        fileLifecycleCondition.unlock()
        defer {
            fileLifecycleCondition.lock()
            destructiveFileOpInProgress = false
            fileLifecycleCondition.broadcast()
            fileLifecycleCondition.unlock()
        }
        return try body()
    }

    /// Returns all non-expired cached translations grouped by `sourceTextSHA256`,
    /// keeping the highest-priority engine tier per `(source_hash, target_lang)`.
    func allTranslationsBySourceHash(now: Date = .now) -> [String: [String]] {
        translationSnapshotBySourceHash(now: now).translationsBySourceHash
    }

    func translations(forSourceTextSHA256 sourceHash: String, now: Date = .now) -> [String] {
        let normalized = sourceHash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return [] }
        lock.lock(); defer { lock.unlock() }
        guard let database else { return [] }
        return Self.readBestTranslations(
            from: database,
            sourceHashes: [normalized],
            dirtyAccess: dirtyAccessByStorageKey,
            maxAge: maxAge,
            now: now
        ).translations[normalized] ?? []
    }

    // MARK: - L0 Lookup

    /// Exact-key lookup for `(sourceTextSHA256, targetLanguage, engineTier, glossaryHash)`.
    /// Hits the in-memory table first (0 ms) and falls through to SQLite on cold start.
    func entry(for key: TranslationCacheKey, now: Date = .now) -> TranslationCacheEntry? {
        lock.lock()

        let storageKey = key.storageKey
        if let cached = memoryByStorageKey[storageKey] {
            if isExpired(cached, now: now) {
                deleteLocked(storageKey: storageKey)
                let version = nextMutationVersionLocked()
                let observers = Array(changeObservers.values)
                let event: ChangeEvent? = observers.isEmpty
                    ? nil
                    : makeUpdateEventLocked(for: [key.sourceTextSHA256], version: version, now: now)
                lock.unlock()
                if let event { Self.notify(event, to: observers) }
                return nil
            }
            let touched = touchLocked(cached, now: now)
            lock.unlock()
            return touched
        }

        guard let loaded = loadEntryLocked(storageKey: storageKey) else {
            lock.unlock()
            return nil
        }
        if isExpired(loaded, now: now) {
            deleteLocked(storageKey: storageKey)
            let version = nextMutationVersionLocked()
            let observers = Array(changeObservers.values)
            let event: ChangeEvent? = observers.isEmpty
                ? nil
                : makeUpdateEventLocked(for: [key.sourceTextSHA256], version: version, now: now)
            lock.unlock()
            if let event { Self.notify(event, to: observers) }
            return nil
        }
        lastPersistedAccessByStorageKey[storageKey] = loaded.lastAccessedAt
        let touched = touchLocked(loaded, now: now)
        insertMemoryLocked(touched)
        lock.unlock()
        return touched
    }

    /// Returns the best non-expired cached entry for `(sourceText, targetLanguage, glossary)`
    /// across engine tiers, preferring cloud AI refinements over Apple
    /// high-fidelity over Apple low-latency.
    ///
    /// Serves warm hits directly from `memoryBestByKey` with zero SQLite reads
    /// or writes on the calling thread.
    func bestEntry(
        sourceText: String,
        targetLanguage: TranslationLanguage,
        glossary: TranslationGlossary = .empty,
        sourceKind: TranslationSourceKind = .text,
        now: Date = .now
    ) -> TranslationCacheEntry? {
        bestEntry(
            sourceTextSHA256: TranslationCacheKey.hashText(sourceText, sourceKind: sourceKind),
            targetLanguage: targetLanguage,
            glossaryHash: glossary.fingerprint,
            sourceKind: sourceKind,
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
        sourceKind: TranslationSourceKind = .text,
        now: Date = .now
    ) -> TranslationCacheEntry? {
        lock.lock()

        let normalizedSource = sourceTextSHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedGlossary = glossaryHash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let effectiveGlossary = normalizedGlossary.isEmpty ? "none" : normalizedGlossary

        let bestKey = BestLookupKey(
            sourceHash: normalizedSource,
            sourceKind: sourceKind,
            targetCode: targetLanguage.canonicalCode,
            glossaryHash: effectiveGlossary,
            formatVersion: formatVersion
        )

        var deletedExpired = false

        // L0 fast path: serve directly from memory without touching SQLite.
        if let hot = memoryBestByKey[bestKey] {
            if isExpired(hot, now: now) {
                deleteLocked(storageKey: hot.key.storageKey)
                deletedExpired = true
            } else {
                let touched = touchLocked(hot, now: now)
                memoryBestByKey[bestKey] = touched
                lock.unlock()
                return touched
            }
        }

        // Cold path: query SQLite and populate memory indexes.
        let candidates = loadEntriesLocked(
            sourceHash: normalizedSource,
            targetLanguage: targetLanguage,
            glossaryHash: effectiveGlossary,
            formatVersion: formatVersion,
            sourceKind: sourceKind
        )

        var valid: [TranslationCacheEntry] = []
        for candidate in candidates {
            if isExpired(candidate, now: now) {
                deleteLocked(storageKey: candidate.key.storageKey)
                deletedExpired = true
            } else {
                valid.append(candidate)
            }
        }

        var result: TranslationCacheEntry?
        if let chosen = valid.max(by: Self.isLowerPriority) {
            lastPersistedAccessByStorageKey[chosen.key.storageKey] = chosen.lastAccessedAt
            let touched = touchLocked(chosen, now: now)
            insertMemoryLocked(touched)
            result = touched
        }

        var expiryEvent: ChangeEvent?
        var observers: [@Sendable (ChangeEvent) -> Void] = []
        if deletedExpired {
            let version = nextMutationVersionLocked()
            observers = Array(changeObservers.values)
            if !observers.isEmpty {
                expiryEvent = makeUpdateEventLocked(for: [normalizedSource], version: version, now: now)
            }
        }
        lock.unlock()
        if let expiryEvent { Self.notify(expiryEvent, to: observers) }
        return result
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
        lastPersistedAccessByStorageKey[key.storageKey] = now
        dirtyAccessByStorageKey.removeValue(forKey: key.storageKey)
        insertMemoryLocked(entry)

        var affectedHashes: Set<String> = [key.sourceTextSHA256]
        if totalStoredBytes > maxBytes {
            affectedHashes.formUnion(pruneLocked(now: now))
        }
        let version = nextMutationVersionLocked()
        let observers = Array(changeObservers.values)
        let event: ChangeEvent? = observers.isEmpty
            ? nil
            : makeUpdateEventLocked(for: affectedHashes, version: version, now: now)
        lock.unlock()

        if let event { Self.notify(event, to: observers) }
        return entry
    }

    /// Convenience helper storing a `TranslationResult` for `sourceText` and `glossary`.
    @discardableResult
    func store(
        result: TranslationResult,
        sourceText: String,
        glossary: TranslationGlossary = .empty,
        sourceKind: TranslationSourceKind = .text,
        now: Date = .now
    ) -> TranslationCacheEntry {
        let key = TranslationCacheKey(
            sourceText: sourceText,
            targetLanguage: result.targetLanguage,
            engineTier: result.engineTier,
            glossary: glossary,
            sourceKind: sourceKind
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
        let evictedHashes = pruneLocked(now: now)
        let version = evictedHashes.isEmpty ? mutationVersion : nextMutationVersionLocked()
        let observers = Array(changeObservers.values)
        let event: ChangeEvent? = (observers.isEmpty || evictedHashes.isEmpty)
            ? nil
            : makeUpdateEventLocked(for: evictedHashes, version: version, now: now)
        lock.unlock()
        if let event { Self.notify(event, to: observers) }
    }

    /// Removes all cached entries from memory and completely wipes/recreates
    /// the on-disk SQLite files (`translations.sqlite`, `-wal`, `-shm`) so no
    /// plaintext remains in free pages or WAL logs.
    func clearAll() {
        let (version, observers): (UInt64, [@Sendable (ChangeEvent) -> Void]) = withExclusiveFileLifecycle {
            lock.lock()
            clearAllLocked(preservingMeta: false)
            let version = nextMutationVersionLocked()
            lastClearVersion = version
            let observers = Array(changeObservers.values)
            lock.unlock()
            return (version, observers)
        }
        Self.notify(.cleared(version: version), to: observers)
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
    /// store file inode/creation date, and any new successful backup restore
    /// notice) against the metadata recorded when this cache was last used.
    ///
    /// - Account switch (`Moments.store-owner` changed) → wipes cache files.
    /// - Backup restore (`Moments.store` replaced or new `BackupRestoreNotice`
    ///   with `failure == nil`) → wipes cache files once.
    /// - Dismissing `BackupRestoreAlert` (which clears `BackupRestoreNotice`
    ///   to `nil`) or a failed restore (`failure != nil`) → NEVER clears cache.
    /// - Cold/untagged cache that already contains entries when first bound to
    ///   a known store identity → wipes untagged entries before recording the
    ///   new identity.
    ///
    /// Returns `true` if the cache was cleared.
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
        func needsResetLocked() -> (reset: Bool, previousStable: String?, previousRestore: String?) {
            let previousStable = readMetaLocked(key: Self.identityMetaKey)
            let previousRestore = readMetaLocked(key: Self.restoreMetaKey)
            let stableChanged = previousStable != nil
                && !(previousStable ?? "").isEmpty
                && current.hasStableIdentity
                && previousStable != current.stableSerialized
            let newSuccessfulRestore = current.restoreEventSerialized != nil
                && current.restoreEventSerialized != previousRestore
            let untaggedPopulatedCache = previousStable == nil
                && cachedEntryCount > 0
                && (current.hasStableIdentity || current.restoreEventSerialized != nil)
            return (stableChanged || newSuccessfulRestore || untaggedPopulatedCache, previousStable, previousRestore)
        }

        lock.lock()
        let initial = needsResetLocked()
        if !initial.reset {
            if initial.previousStable == nil && current.hasStableIdentity {
                writeMetaLocked(key: Self.identityMetaKey, value: current.stableSerialized)
            }
            lock.unlock()
            return false
        }
        lock.unlock()

        let resetOutcome: (version: UInt64, observers: [@Sendable (ChangeEvent) -> Void])? = withExclusiveFileLifecycle {
            lock.lock()
            let rechecked = needsResetLocked()
            guard rechecked.reset else {
                if rechecked.previousStable == nil && current.hasStableIdentity {
                    writeMetaLocked(key: Self.identityMetaKey, value: current.stableSerialized)
                }
                lock.unlock()
                return nil
            }
            clearAllLocked(preservingMeta: false)
            if current.hasStableIdentity {
                writeMetaLocked(key: Self.identityMetaKey, value: current.stableSerialized)
            }
            if let restoreStamp = current.restoreEventSerialized ?? rechecked.previousRestore {
                writeMetaLocked(key: Self.restoreMetaKey, value: restoreStamp)
            }
            let version = nextMutationVersionLocked()
            lastClearVersion = version
            let observers = Array(changeObservers.values)
            lock.unlock()
            return (version, observers)
        }
        guard let resetOutcome else { return false }
        MomentsLog.notice(.app, "translation-cache-reset-library-change")
        Self.notify(.cleared(version: resetOutcome.version), to: resetOutcome.observers)
        return true
    }

    /// Moves the entire `TranslationCache/` folder into `backupFolder` and
    /// reopens a fresh empty cache.
    func archiveAside(into backupFolder: URL) throws {
        let (version, observers): (UInt64, [@Sendable (ChangeEvent) -> Void]) = try withExclusiveFileLifecycle {
            lock.lock()

            closeDatabaseLocked()
            clearMemoryStateLocked()
            totalStoredBytes = 0
            cachedEntryCount = 0

            let fileManager = FileManager.default
            do {
                if fileManager.fileExists(atPath: directoryURL.path) {
                    let destination = backupFolder.appending(path: directoryURL.lastPathComponent, directoryHint: .isDirectory)
                    if fileManager.fileExists(atPath: destination.path) {
                        try fileManager.removeItem(at: destination)
                    }
                    try fileManager.moveItem(at: directoryURL, to: destination)
                }
            } catch {
                openDatabaseLocked()
                lock.unlock()
                throw error
            }
            openDatabaseLocked()
            let version = nextMutationVersionLocked()
            lastClearVersion = version
            let observers = Array(changeObservers.values)
            lock.unlock()
            return (version, observers)
        }
        Self.notify(.cleared(version: version), to: observers)
    }

    // MARK: - Private SQLite Implementation

    private func openDatabaseLocked() {
        TestDataIsolationGuard.assertSafeFileURL(directoryURL, purpose: "TranslationCache")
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
        PRAGMA secure_delete=ON;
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
            last_accessed_at REAL NOT NULL,
            source_kind TEXT NOT NULL DEFAULT 'text'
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
        if !hasColumn("source_kind", in: "translation_entries", database: handle) {
            let migration = "ALTER TABLE translation_entries ADD COLUMN source_kind TEXT NOT NULL DEFAULT 'text';"
            if sqlite3_exec(handle, migration, nil, nil, nil) != SQLITE_OK {
                sqlite3_close(handle)
                return false
            }
        }
        let sourceKindIndex = "CREATE INDEX IF NOT EXISTS idx_translation_source_kind ON translation_entries(source_hash, source_kind, target_lang, glossary_hash, format_version);"
        if sqlite3_exec(handle, sourceKindIndex, nil, nil, nil) != SQLITE_OK {
            sqlite3_close(handle)
            return false
        }
        self.database = handle
        return true
    }

    private func hasColumn(_ column: String, in table: String, database handle: OpaquePointer) -> Bool {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA table_info(\(table));", -1, &statement, nil) == SQLITE_OK else {
            return false
        }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            if readText(statement, 1) == column { return true }
        }
        return false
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
            byte_size, created_at, last_accessed_at, source_kind
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(storage_key) DO UPDATE SET
            source_lang = excluded.source_lang,
            translated_text = excluded.translated_text,
            provider_name = excluded.provider_name,
            byte_size = excluded.byte_size,
            created_at = excluded.created_at,
            last_accessed_at = excluded.last_accessed_at,
            source_kind = excluded.source_kind;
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
        bindText(statement, 13, entry.key.sourceKind.cacheIdentifier)

        if sqlite3_step(statement) == SQLITE_DONE {
            refreshStatsLocked()
        }
    }

    private func loadEntryLocked(storageKey: String) -> TranslationCacheEntry? {
        guard let database else { return nil }
        _sqliteReadCount += 1
        let sql = """
        SELECT source_hash, target_lang, engine_tier, glossary_hash, format_version,
               source_lang, translated_text, provider_name, byte_size, created_at, last_accessed_at, source_kind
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
        formatVersion: Int,
        sourceKind: TranslationSourceKind
    ) -> [TranslationCacheEntry] {
        guard let database else { return [] }
        _sqliteReadCount += 1
        let sql = """
        SELECT source_hash, target_lang, engine_tier, glossary_hash, format_version,
               source_lang, translated_text, provider_name, byte_size, created_at, last_accessed_at, source_kind
        FROM translation_entries
        WHERE source_hash = ? AND target_lang = ? AND glossary_hash = ? AND format_version = ? AND source_kind = ?;
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }

        bindText(statement, 1, sourceHash)
        bindText(statement, 2, targetLanguage.canonicalCode)
        bindText(statement, 3, glossaryHash)
        sqlite3_bind_int64(statement, 4, Int64(formatVersion))
        bindText(statement, 5, sourceKind.cacheIdentifier)

        var results: [TranslationCacheEntry] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let entry = decodeRow(statement) {
                results.append(entry)
            }
        }
        return results
    }

    private func touchLocked(_ entry: TranslationCacheEntry, now: Date) -> TranslationCacheEntry {
        let storageKey = entry.key.storageKey
        let updated = TranslationCacheEntry(
            key: entry.key,
            sourceLanguage: entry.sourceLanguage,
            translatedText: entry.translatedText,
            providerDisplayName: entry.providerDisplayName,
            createdAt: entry.createdAt,
            lastAccessedAt: now,
            byteSize: entry.byteSize
        )
        memoryByStorageKey[storageKey] = updated
        let bestKey = Self.bestLookupKey(for: entry.key)
        if memoryBestByKey[bestKey]?.key.storageKey == storageKey {
            memoryBestByKey[bestKey] = updated
        }

        // Throttle SQLite UPDATE writes so hot L0 reads stay purely in memory
        // on the main thread; dirty timestamps are flushed before LRU pruning.
        let lastPersisted = lastPersistedAccessByStorageKey[storageKey] ?? entry.lastAccessedAt
        let sincePersisted = abs(now.timeIntervalSince(lastPersisted))
        if sincePersisted >= touchWriteInterval {
            persistTouchLocked(storageKey: storageKey, accessedAt: now)
        } else if abs(now.timeIntervalSince(entry.lastAccessedAt)) > 0.001 {
            dirtyAccessByStorageKey[storageKey] = now
        }
        return updated
    }

    private func persistTouchLocked(storageKey: String, accessedAt: Date) {
        guard let database else { return }
        let sql = "UPDATE translation_entries SET last_accessed_at = ? WHERE storage_key = ?;"
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK {
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_double(statement, 1, accessedAt.timeIntervalSinceReferenceDate)
            bindText(statement, 2, storageKey)
            if sqlite3_step(statement) == SQLITE_DONE {
                _sqliteTouchWriteCount += 1
                lastPersistedAccessByStorageKey[storageKey] = accessedAt
                dirtyAccessByStorageKey.removeValue(forKey: storageKey)
            }
        }
    }

    private func flushDirtyAccessTimestampsLocked() {
        guard let database, !dirtyAccessByStorageKey.isEmpty else { return }
        let pending = dirtyAccessByStorageKey
        dirtyAccessByStorageKey.removeAll()
        _ = sqlite3_exec(database, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil)
        let sql = "UPDATE translation_entries SET last_accessed_at = ? WHERE storage_key = ?;"
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK {
            defer { sqlite3_finalize(statement) }
            for (storageKey, accessedAt) in pending {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
                sqlite3_bind_double(statement, 1, accessedAt.timeIntervalSinceReferenceDate)
                bindText(statement, 2, storageKey)
                if sqlite3_step(statement) == SQLITE_DONE {
                    _sqliteTouchWriteCount += 1
                    lastPersistedAccessByStorageKey[storageKey] = accessedAt
                }
            }
        }
        _ = sqlite3_exec(database, "COMMIT;", nil, nil, nil)
    }

    private func deleteLocked(storageKey: String) {
        if let existing = memoryByStorageKey.removeValue(forKey: storageKey) {
            let bestKey = Self.bestLookupKey(for: existing.key)
            if memoryBestByKey[bestKey]?.key.storageKey == storageKey {
                memoryBestByKey.removeValue(forKey: bestKey)
            }
        }
        lastPersistedAccessByStorageKey.removeValue(forKey: storageKey)
        dirtyAccessByStorageKey.removeValue(forKey: storageKey)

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

    @discardableResult
    private func pruneLocked(now: Date) -> Set<String> {
        guard let database else { return [] }

        // Flush throttled in-memory access timestamps before ordering by LRU.
        flushDirtyAccessTimestampsLocked()

        var evictedHashes: Set<String> = []

        // 1. Age-based expiry (default 90 days since last access).
        let cutoff = now.timeIntervalSinceReferenceDate - maxAge
        var expiredKeys: [String] = []
        let selectExpiredSQL = "SELECT storage_key, source_hash FROM translation_entries WHERE last_accessed_at < ?;"
        var selectExpired: OpaquePointer?
        if sqlite3_prepare_v2(database, selectExpiredSQL, -1, &selectExpired, nil) == SQLITE_OK {
            defer { sqlite3_finalize(selectExpired) }
            sqlite3_bind_double(selectExpired, 1, cutoff)
            while sqlite3_step(selectExpired) == SQLITE_ROW {
                if let key = readText(selectExpired, 0) { expiredKeys.append(key) }
                if let hash = readText(selectExpired, 1) { evictedHashes.insert(hash) }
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
            for key in expiredKeys { evictMemoryKeyLocked(storageKey: key) }
        }

        refreshStatsLocked()

        // 2. Byte-budget LRU eviction (default 20 MB cap).
        guard totalStoredBytes > maxBytes else { return evictedHashes }

        let selectOrderSQL = "SELECT storage_key, byte_size, source_hash FROM translation_entries ORDER BY last_accessed_at ASC, created_at ASC;"
        var selectOrder: OpaquePointer?
        guard sqlite3_prepare_v2(database, selectOrderSQL, -1, &selectOrder, nil) == SQLITE_OK else { return evictedHashes }
        defer { sqlite3_finalize(selectOrder) }

        var keysToEvict: [String] = []
        var remainingBytes = totalStoredBytes
        while remainingBytes > maxBytes, sqlite3_step(selectOrder) == SQLITE_ROW {
            if let key = readText(selectOrder, 0) {
                keysToEvict.append(key)
                if let hash = readText(selectOrder, 2) { evictedHashes.insert(hash) }
                remainingBytes -= Int(sqlite3_column_int64(selectOrder, 1))
            }
        }

        guard !keysToEvict.isEmpty else { return evictedHashes }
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
                evictMemoryKeyLocked(storageKey: key)
            }
        }
        _ = sqlite3_exec(database, "COMMIT;", nil, nil, nil)
        refreshStatsLocked()
        return evictedHashes
    }

    private func nextMutationVersionLocked() -> UInt64 {
        mutationVersion &+= 1
        return mutationVersion
    }

    private func makeUpdateEventLocked(for hashes: Set<String>, version: UInt64, now: Date) -> ChangeEvent {
        let queried: [String: [String]] = database.map {
            Self.readBestTranslations(
                from: $0,
                sourceHashes: hashes,
                dirtyAccess: dirtyAccessByStorageKey,
                maxAge: maxAge,
                now: now
            ).translations
        } ?? [:]
        var updates: [String: [String]] = [:]
        updates.reserveCapacity(hashes.count)
        for hash in hashes {
            updates[hash] = queried[hash] ?? []
        }
        return .updated(translationsBySourceHash: updates, version: version)
    }

    private static func readBestTranslations(
        from db: OpaquePointer,
        sourceHashes: Set<String>?,
        dirtyAccess: [String: Date],
        maxAge: TimeInterval,
        now: Date
    ) -> (translations: [String: [String]], completed: Bool) {
        let cutoff = now.timeIntervalSinceReferenceDate - maxAge
        let formatVersion = Int64(TranslationCacheKey.currentFormatVersion)

        struct Key: Hashable { let hash: String; let target: String }
        struct Ranked { let rank: Int; let createdAt: TimeInterval; let storageKey: String; let text: String }
        var bestByKey: [Key: Ranked] = [:]

        func consumeStatement(_ statement: OpaquePointer) -> Bool {
            while true {
                let stepCode = sqlite3_step(statement)
                if stepCode == SQLITE_ROW {
                    guard let hash = readColumnText(statement, 0),
                          let target = readColumnText(statement, 1),
                          let tier = readColumnText(statement, 2).flatMap(Self.decodeEngineTier),
                          let rawText = readColumnText(statement, 3),
                          let storageKey = readColumnText(statement, 5)
                    else { continue }
                    let dbLastAccessed = sqlite3_column_double(statement, 6)
                    let dirtyTimestamp = dirtyAccess[storageKey]?.timeIntervalSinceReferenceDate ?? -.infinity
                    guard max(dbLastAccessed, dirtyTimestamp) >= cutoff else { continue }
                    let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    let candidate = Ranked(
                        rank: Self.tierPriority(tier),
                        createdAt: sqlite3_column_double(statement, 4),
                        storageKey: storageKey,
                        text: text
                    )
                    let key = Key(hash: hash, target: target)
                    if let existing = bestByKey[key] {
                        let isBetter = candidate.rank > existing.rank
                            || (candidate.rank == existing.rank && candidate.createdAt > existing.createdAt)
                            || (candidate.rank == existing.rank && candidate.createdAt == existing.createdAt && candidate.storageKey < existing.storageKey)
                        if isBetter { bestByKey[key] = candidate }
                    } else {
                        bestByKey[key] = candidate
                    }
                } else {
                    return stepCode == SQLITE_DONE
                }
            }
        }

        if let sourceHashes {
            let ordered = Array(sourceHashes)
            for start in stride(from: 0, to: ordered.count, by: 200) {
                let chunk = Array(ordered[start..<min(start + 200, ordered.count)])
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                let sql = """
                SELECT source_hash, target_lang, engine_tier, translated_text, created_at, storage_key, last_accessed_at
                FROM translation_entries
                WHERE format_version = ? AND source_hash IN (\(placeholders));
                """
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                    return ([:], false)
                }
                defer { sqlite3_finalize(statement) }
                sqlite3_bind_int64(statement, 1, formatVersion)
                for (offset, hash) in chunk.enumerated() {
                    sqlite3_bind_text(statement, Int32(offset + 2), hash, -1, Self.sqliteTransient)
                }
                guard consumeStatement(statement) else { return ([:], false) }
            }
        } else {
            let sql = """
            SELECT source_hash, target_lang, engine_tier, translated_text, created_at, storage_key, last_accessed_at
            FROM translation_entries
            WHERE format_version = ?;
            """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                return ([:], false)
            }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_int64(statement, 1, formatVersion)
            guard consumeStatement(statement) else { return ([:], false) }
        }

        var grouped: [String: Set<String>] = [:]
        for (key, ranked) in bestByKey { grouped[key.hash, default: []].insert(ranked.text) }
        return (grouped.mapValues { $0.sorted() }, true)
    }

    private static func readColumnText(_ statement: OpaquePointer?, _ column: Int32) -> String? {
        guard let pointer = sqlite3_column_text(statement, column) else { return nil }
        return String(cString: pointer)
    }

    private static func notify(_ event: ChangeEvent, to observers: [@Sendable (ChangeEvent) -> Void]) {
        guard !observers.isEmpty else { return }
        for observer in observers { observer(event) }
    }

    /// Completely removes `translations.sqlite`, `-wal`, and `-shm` and
    /// recreates a clean empty database so previous-account plaintext cannot
    /// linger in WAL frames or SQLite free pages.
    private func clearAllLocked(preservingMeta: Bool) {
        let savedMeta: [(String, String)] = preservingMeta ? readAllMetaLocked() : []

        clearMemoryStateLocked()
        totalStoredBytes = 0
        cachedEntryCount = 0

        closeDatabaseLocked()
        removeDatabaseFilesLocked()
        openDatabaseLocked()

        for (key, value) in savedMeta {
            writeMetaLocked(key: key, value: value)
        }
    }

    private func clearMemoryStateLocked() {
        memoryByStorageKey.removeAll()
        memoryBestByKey.removeAll()
        lastPersistedAccessByStorageKey.removeAll()
        dirtyAccessByStorageKey.removeAll()
    }

    private func evictMemoryKeyLocked(storageKey: String) {
        if let existing = memoryByStorageKey.removeValue(forKey: storageKey) {
            let bestKey = Self.bestLookupKey(for: existing.key)
            if memoryBestByKey[bestKey]?.key.storageKey == storageKey {
                memoryBestByKey.removeValue(forKey: bestKey)
            }
        }
        lastPersistedAccessByStorageKey.removeValue(forKey: storageKey)
        dirtyAccessByStorageKey.removeValue(forKey: storageKey)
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

    private func readAllMetaLocked() -> [(String, String)] {
        guard let database else { return [] }
        let sql = "SELECT meta_key, meta_value FROM cache_meta;"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        var rows: [(String, String)] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let key = readText(statement, 0), let value = readText(statement, 1) {
                rows.append((key, value))
            }
        }
        return rows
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
        let bestKey = Self.bestLookupKey(for: entry.key)
        if let existingBest = memoryBestByKey[bestKey] {
            if existingBest.key.storageKey == entry.key.storageKey
                || !Self.isLowerPriority(entry, existingBest)
            {
                memoryBestByKey[bestKey] = entry
            }
        } else {
            memoryBestByKey[bestKey] = entry
        }

        if memoryByStorageKey.count > memoryLimit {
            let overflow = memoryByStorageKey.count - memoryLimit
            let oldestKeys = memoryByStorageKey
                .sorted { $0.value.lastAccessedAt.timeIntervalSinceReferenceDate < $1.value.lastAccessedAt.timeIntervalSinceReferenceDate }
                .prefix(overflow)
                .map(\.key)
            for key in oldestKeys {
                if let removed = memoryByStorageKey.removeValue(forKey: key) {
                    let removedBestKey = Self.bestLookupKey(for: removed.key)
                    if memoryBestByKey[removedBestKey]?.key.storageKey == key {
                        memoryBestByKey.removeValue(forKey: removedBestKey)
                    }
                }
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
              let providerDisplayName = readText(statement, 7),
              let sourceKindRaw = readText(statement, 11),
              let sourceKind = TranslationSourceKind(cacheIdentifier: sourceKindRaw)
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
            sourceKind: sourceKind,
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

    private static func bestLookupKey(for key: TranslationCacheKey) -> BestLookupKey {
        BestLookupKey(
            sourceHash: key.sourceTextSHA256,
            sourceKind: key.sourceKind,
            targetCode: key.targetLanguage.canonicalCode,
            glossaryHash: key.glossaryHash,
            formatVersion: key.formatVersion
        )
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

    private static func isLowerPriority(_ lhs: TranslationCacheEntry, _ rhs: TranslationCacheEntry) -> Bool {
        let leftRank = tierPriority(lhs.key.engineTier)
        let rightRank = tierPriority(rhs.key.engineTier)
        if leftRank != rightRank {
            return leftRank < rightRank
        }
        return lhs.createdAt.timeIntervalSinceReferenceDate < rhs.createdAt.timeIntervalSinceReferenceDate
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
