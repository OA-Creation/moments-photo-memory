import XCTest
import MomentsCore
@testable import Moments

final class TranslationCacheTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = try SyntheticAudioFixture.makeVerifiedTempDirectory(name: "Moments-TranslationCacheTests")
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        tempRoot = nil
        try super.tearDownWithError()
    }

    func testCacheHitPersistsAcrossReopenAndMissesWhenSourceTextChanges() {
        let cacheDir = tempRoot.appendingPathComponent("TranslationCache", isDirectory: true)
        let glossary = TranslationGlossary(personNames: ["Lukas"], nicknames: ["小满"])
        let now = Date(timeIntervalSinceReferenceDate: 1_000_000)

        let originalText = "Heute waren wir am See mit Lukas."
        let key = TranslationCacheKey(
            sourceText: originalText,
            targetLanguage: .chineseSimplified,
            engineTier: .appleHighFidelity,
            glossary: glossary
        )

        do {
            let cache = TranslationCache(directoryURL: cacheDir)
            cache.store(
                key: key,
                sourceLanguage: .german,
                translatedText: "今天我们和 Lukas 去了湖边。",
                providerDisplayName: "Apple",
                now: now
            )
            XCTAssertEqual(cache.count, 1)
        }

        // Reopen from disk to prove SQLite persistence without SwiftData.
        let reopened = TranslationCache(directoryURL: cacheDir)
        let hit = reopened.entry(for: key, now: now.addingTimeInterval(30))
        XCTAssertEqual(hit?.translatedText, "今天我们和 Lukas 去了湖边。")
        XCTAssertEqual(hit?.providerDisplayName, "Apple")
        XCTAssertEqual(hit?.sourceLanguage, .german)

        // Editing even one character of source text changes SHA-256 and misses.
        let editedKey = TranslationCacheKey(
            sourceText: "Heute waren wir am See mit Lukas!",
            targetLanguage: .chineseSimplified,
            engineTier: .appleHighFidelity,
            glossary: glossary
        )
        XCTAssertNil(reopened.entry(for: editedKey, now: now.addingTimeInterval(30)))

        // Changing target language, engine tier, or glossary produces distinct misses.
        let englishKey = TranslationCacheKey(
            sourceText: originalText,
            targetLanguage: .english,
            engineTier: .appleHighFidelity,
            glossary: glossary
        )
        let lowLatencyKey = TranslationCacheKey(
            sourceText: originalText,
            targetLanguage: .chineseSimplified,
            engineTier: .appleLowLatency,
            glossary: glossary
        )
        let updatedGlossaryKey = TranslationCacheKey(
            sourceText: originalText,
            targetLanguage: .chineseSimplified,
            engineTier: .appleHighFidelity,
            glossary: TranslationGlossary(personNames: ["Lukas", "Anna"])
        )
        XCTAssertNil(reopened.entry(for: englishKey, now: now.addingTimeInterval(30)))
        XCTAssertNil(reopened.entry(for: lowLatencyKey, now: now.addingTimeInterval(30)))
        XCTAssertNil(reopened.entry(for: updatedGlossaryKey, now: now.addingTimeInterval(30)))
    }

    func testBestEntryPrefersCloudAIOverHighFidelityOverLowLatency() {
        let cache = TranslationCache(directoryURL: tempRoot.appendingPathComponent("Cache", isDirectory: true))
        let now = Date(timeIntervalSinceReferenceDate: 2_000_000)
        let source = "Das war wunderschön."

        let lowKey = TranslationCacheKey(
            sourceText: source,
            targetLanguage: .chineseSimplified,
            engineTier: .appleLowLatency
        )
        let highKey = TranslationCacheKey(
            sourceText: source,
            targetLanguage: .chineseSimplified,
            engineTier: .appleHighFidelity
        )
        let aiKey = TranslationCacheKey(
            sourceText: source,
            targetLanguage: .chineseSimplified,
            engineTier: .cloudAI(modelID: "claude-haiku")
        )

        cache.store(key: lowKey, sourceLanguage: .german, translatedText: "那很美（低延迟）。", providerDisplayName: "Apple", now: now)
        XCTAssertEqual(cache.bestEntry(sourceText: source, targetLanguage: .chineseSimplified, now: now)?.key.engineTier, .appleLowLatency)

        cache.store(key: highKey, sourceLanguage: .german, translatedText: "那真是太美了。", providerDisplayName: "Apple", now: now.addingTimeInterval(1))
        XCTAssertEqual(cache.bestEntry(sourceText: source, targetLanguage: .chineseSimplified, now: now.addingTimeInterval(2))?.key.engineTier, .appleHighFidelity)

        cache.store(key: aiKey, sourceLanguage: .german, translatedText: "当时真是美得不可思议。", providerDisplayName: "Claude Haiku", now: now.addingTimeInterval(3))
        let best = cache.bestEntry(sourceText: source, targetLanguage: .chineseSimplified, now: now.addingTimeInterval(4))
        XCTAssertEqual(best?.key.engineTier, .cloudAI(modelID: "claude-haiku"))
        XCTAssertEqual(best?.providerDisplayName, "Claude Haiku")
    }

    func testVoiceTranscriptCacheKindPersistsAndCannotCollideWithOrdinaryText() {
        let cacheDir = tempRoot.appendingPathComponent("TypedSourceKind", isDirectory: true)
        let text = "Hallo! Heute sind wir am See gewesen."
        let ordinaryText = "voice|7|voice.v|\(text)"
        let voiceKind = TranslationSourceKind.voiceTranscript(id: "voice.v")
        let now = Date(timeIntervalSinceReferenceDate: 2_100_000)

        do {
            let cache = TranslationCache(directoryURL: cacheDir)
            cache.store(
                result: TranslationResult(
                    id: "ordinary", translatedText: "ordinary result", sourceLanguage: .german,
                    targetLanguage: .chineseSimplified, engineTier: .appleHighFidelity, providerDisplayName: "Apple"
                ),
                sourceText: ordinaryText,
                sourceKind: .text,
                now: now
            )
            cache.store(
                result: TranslationResult(
                    id: "voice.v", translatedText: "voice result", sourceLanguage: .german,
                    targetLanguage: .chineseSimplified, engineTier: .cloudAI(modelID: "stub"), providerDisplayName: "Stub"
                ),
                sourceText: text,
                sourceKind: voiceKind,
                now: now
            )
            XCTAssertEqual(cache.count, 2)
        }

        let reopened = TranslationCache(directoryURL: cacheDir)
        XCTAssertEqual(
            reopened.bestEntry(sourceText: ordinaryText, targetLanguage: .chineseSimplified, now: now)?.translatedText,
            "ordinary result"
        )
        XCTAssertEqual(
            reopened.bestEntry(sourceText: text, targetLanguage: .chineseSimplified, sourceKind: voiceKind, now: now)?.translatedText,
            "voice result"
        )
        XCTAssertNil(reopened.bestEntry(sourceText: ordinaryText, targetLanguage: .chineseSimplified, sourceKind: voiceKind, now: now))
    }

    func testBestEntryHotHitsUseMemoryCacheWithZeroSQLiteIO() {
        let cacheDir = tempRoot.appendingPathComponent("HotL0", isDirectory: true)
        let start = Date(timeIntervalSinceReferenceDate: 2_500_000)
        let source = "Warm L0 read test."
        let key = TranslationCacheKey(
            sourceText: source,
            targetLanguage: .chineseSimplified,
            engineTier: .appleHighFidelity
        )

        let cache = TranslationCache(directoryURL: cacheDir)
        cache.store(
            key: key,
            sourceLanguage: .english,
            translatedText: "热路径 L0 读取测试。",
            providerDisplayName: "Apple",
            now: start
        )

        // Repeated bestEntry hits within the 1-hour throttle window perform
        // zero SQLite SELECT reads and zero SQLite UPDATE writes.
        for step in 1...10 {
            let hit = cache.bestEntry(
                sourceText: source,
                targetLanguage: .chineseSimplified,
                now: start.addingTimeInterval(Double(step * 15))
            )
            XCTAssertEqual(hit?.translatedText, "热路径 L0 读取测试。")
        }
        XCTAssertEqual(cache.sqliteReadCount, 0)
        XCTAssertEqual(cache.sqliteTouchWriteCount, 0)

        // Cold reopen performs exactly 1 SQLite SELECT to hydrate memory, then
        // subsequent reads stay pure in-memory with 0 additional SQLite I/O.
        let reopened = TranslationCache(directoryURL: cacheDir)
        XCTAssertNotNil(reopened.bestEntry(sourceText: source, targetLanguage: .chineseSimplified, now: start.addingTimeInterval(60)))
        XCTAssertEqual(reopened.sqliteReadCount, 1)
        XCTAssertEqual(reopened.sqliteTouchWriteCount, 0)

        for step in 2...6 {
            XCTAssertNotNil(reopened.bestEntry(sourceText: source, targetLanguage: .chineseSimplified, now: start.addingTimeInterval(Double(step * 60))))
        }
        XCTAssertEqual(reopened.sqliteReadCount, 1)
        XCTAssertEqual(reopened.sqliteTouchWriteCount, 0)

        // Once elapsed time reaches touchWriteInterval (1 hour), one throttled
        // UPDATE persists the refreshed last_accessed_at timestamp.
        XCTAssertNotNil(reopened.bestEntry(sourceText: source, targetLanguage: .chineseSimplified, now: start.addingTimeInterval(3_700)))
        XCTAssertEqual(reopened.sqliteReadCount, 1)
        XCTAssertEqual(reopened.sqliteTouchWriteCount, 1)
    }

    func testLRUByteBudgetEvictsLeastRecentlyAccessedEntries() {
        let cacheDir = tempRoot.appendingPathComponent("LRU", isDirectory: true)
        // Small budget allowing ~2 entries of ~420 bytes each, forcing eviction on the 3rd.
        let cache = TranslationCache(directoryURL: cacheDir, maxAge: 90 * 86_400, maxBytes: 950)
        let base = Date(timeIntervalSinceReferenceDate: 3_000_000)

        let keyA = TranslationCacheKey(sourceText: "entry-a", targetLanguage: .chineseSimplified, engineTier: .appleLowLatency)
        let keyB = TranslationCacheKey(sourceText: "entry-b", targetLanguage: .chineseSimplified, engineTier: .appleLowLatency)
        let keyC = TranslationCacheKey(sourceText: "entry-c", targetLanguage: .chineseSimplified, engineTier: .appleLowLatency)

        let payload = String(repeating: "译", count: 60) // 180 UTF-8 bytes + key overhead (~420 bytes total)
        cache.store(key: keyA, sourceLanguage: .german, translatedText: payload, providerDisplayName: "Apple", now: base)
        cache.store(key: keyB, sourceLanguage: .german, translatedText: payload, providerDisplayName: "Apple", now: base.addingTimeInterval(10))

        // Touch A (in-memory only until prune flushes dirty timestamps) so B becomes LRU.
        XCTAssertNotNil(cache.entry(for: keyA, now: base.addingTimeInterval(20)))

        // Insert C -> exceeds 950-byte cap -> prune flushes dirty timestamps and evicts B, keeping A and C.
        cache.store(key: keyC, sourceLanguage: .german, translatedText: payload, providerDisplayName: "Apple", now: base.addingTimeInterval(30))

        XCTAssertLessThanOrEqual(cache.totalBytes, 950)
        XCTAssertNil(cache.entry(for: keyB, now: base.addingTimeInterval(40)))
        XCTAssertNotNil(cache.entry(for: keyA, now: base.addingTimeInterval(40)))
        XCTAssertNotNil(cache.entry(for: keyC, now: base.addingTimeInterval(40)))
    }

    func testMaxAgeExpiresEntriesAfterNinetyDays() {
        let cache = TranslationCache(directoryURL: tempRoot.appendingPathComponent("Age", isDirectory: true))
        let start = Date(timeIntervalSinceReferenceDate: 4_000_000)
        let key = TranslationCacheKey(sourceText: "Alter Eintrag", targetLanguage: .chineseSimplified, engineTier: .appleLowLatency)

        cache.store(key: key, sourceLanguage: .german, translatedText: "旧条目", providerDisplayName: "Apple", now: start)

        // Still valid at day 89.
        let day89 = start.addingTimeInterval(89 * 86_400)
        XCTAssertNotNil(cache.entry(for: key, now: day89))

        // Touching at day 89 extends its LRU window; 91 days after day 89 it expires.
        let day180 = day89.addingTimeInterval(91 * 86_400)
        XCTAssertNil(cache.entry(for: key, now: day180))
        XCTAssertEqual(cache.count, 0)
    }

    func testCorruptSQLiteFileRebuildsCleanly() throws {
        let cacheDir = tempRoot.appendingPathComponent("Corrupt", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let dbURL = cacheDir.appendingPathComponent(TranslationCache.databaseFileName)
        try Data("not-a-valid-sqlite-database".utf8).write(to: dbURL)

        let cache = TranslationCache(directoryURL: cacheDir)
        let key = TranslationCacheKey(sourceText: "Hallo", targetLanguage: .chineseSimplified, engineTier: .appleLowLatency)
        cache.store(key: key, sourceLanguage: .german, translatedText: "你好", providerDisplayName: "Apple")
        XCTAssertEqual(cache.entry(for: key)?.translatedText, "你好")
    }

    func testDirectoryIsExcludedFromDeviceBackupsAndExcludedFromDailyLibraryBackup() throws {
        let storeFolder = tempRoot.appendingPathComponent("Library", isDirectory: true)
        try FileManager.default.createDirectory(at: storeFolder, withIntermediateDirectories: true)
        let storeURL = storeFolder.appendingPathComponent("Moments.store")
        let container = try MomentsPersistence.makeContainer(url: storeURL)
        _ = container // keeps SQLite file created

        let cacheDir = TranslationCache.directoryURL(storeFolder: storeFolder)
        let cache = TranslationCache(directoryURL: cacheDir)
        let key = TranslationCacheKey(sourceText: "Bergsee", targetLanguage: .chineseSimplified, engineTier: .appleLowLatency)
        cache.store(key: key, sourceLanguage: .german, translatedText: "高山湖", providerDisplayName: "Apple")

        // Excluded from system/iCloud device backups.
        let excluded = try cacheDir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        XCTAssertEqual(excluded, true)

        // Excluded from Moments daily LibraryBackup without modifying LibraryBackup.swift.
        let suiteName = "com.moments.tests.backup-exclude.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let location = LibraryLocation(
            storeURL: storeURL,
            correctionLogURL: storeFolder.appendingPathComponent("trip-corrections.jsonl"),
            filmsFolderURL: nil
        )
        let backupFolder = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults)
        let copiedCache = backupFolder.appendingPathComponent(TranslationCache.folderName)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copiedCache.path))
    }

    func testReconcileLibraryIdentityClearsOnAccountSwitchRestoreAndUntaggedCacheWithoutFalseClears() throws {
        let storeFolder = tempRoot.appendingPathComponent("AccountSwitch", isDirectory: true)
        try FileManager.default.createDirectory(at: storeFolder, withIntermediateDirectories: true)
        let storeURL = storeFolder.appendingPathComponent("Moments.store")
        try Data("store-v1".utf8).write(to: storeURL)
        let ownerURL = storeFolder.appendingPathComponent("Moments.store-owner")
        try Data("account-hash-A".utf8).write(to: ownerURL)

        let suiteName = "com.moments.tests.reconcile.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let cache = TranslationCache(directoryURL: TranslationCache.directoryURL(storeFolder: storeFolder))
        let key = TranslationCacheKey(sourceText: "Sonnenuntergang", targetLanguage: .chineseSimplified, engineTier: .appleHighFidelity)

        // Cold untagged cache that already contains entries must clear when first
        // bound to a known store identity so prior-account entries cannot survive.
        cache.store(key: key, sourceLanguage: .german, translatedText: "旧账号日落", providerDisplayName: "Apple")
        XCTAssertTrue(cache.reconcileLibraryIdentity(storeFolder: storeFolder, defaults: defaults))
        XCTAssertEqual(cache.count, 0)

        // Populate under account A; repeated reconcile with identical identity keeps entries.
        cache.store(key: key, sourceLanguage: .german, translatedText: "日落", providerDisplayName: "Apple")
        XCTAssertFalse(cache.reconcileLibraryIdentity(storeFolder: storeFolder, defaults: defaults))
        XCTAssertEqual(cache.count, 1)

        // Account switch (owner file changes) clears cache.
        try Data("account-hash-B".utf8).write(to: ownerURL, options: .atomic)
        XCTAssertTrue(cache.reconcileLibraryIdentity(storeFolder: storeFolder, defaults: defaults))
        XCTAssertEqual(cache.count, 0)

        // Repopulate and record a FAILED restore notice -> must NOT clear cache.
        cache.store(key: key, sourceLanguage: .german, translatedText: "日落", providerDisplayName: "Apple")
        BackupRestoreNotice.record(
            BackupRestoreNotice(restoredBackupDate: Date(timeIntervalSinceReferenceDate: 5_000_000), failure: "disk full"),
            in: defaults
        )
        XCTAssertFalse(cache.reconcileLibraryIdentity(storeFolder: storeFolder, defaults: defaults))
        XCTAssertEqual(cache.count, 1)

        // Successful restore notice clears cache ONCE.
        let restoreDate = Date(timeIntervalSinceReferenceDate: 5_100_000)
        BackupRestoreNotice.record(
            BackupRestoreNotice(restoredBackupDate: restoreDate, failure: nil),
            in: defaults
        )
        XCTAssertTrue(cache.reconcileLibraryIdentity(storeFolder: storeFolder, defaults: defaults))
        XCTAssertEqual(cache.count, 0)

        // Repopulate after restore; same notice still pending does NOT clear again.
        cache.store(key: key, sourceLanguage: .german, translatedText: "恢复后的日落", providerDisplayName: "Apple")
        XCTAssertFalse(cache.reconcileLibraryIdentity(storeFolder: storeFolder, defaults: defaults))
        XCTAssertEqual(cache.count, 1)

        // Dismissing BackupRestoreAlert (which writes empty Data() to UserDefaults)
        // must NOT falsely trigger a cache reset on the next launch.
        defaults.set(Data(), forKey: BackupRestoreNotice.defaultsKey)
        XCTAssertFalse(cache.reconcileLibraryIdentity(storeFolder: storeFolder, defaults: defaults))
        XCTAssertEqual(cache.count, 1)
    }

    func testClearAllLeavesZeroPlaintextOnDiskIncludingWAL() throws {
        let cacheDir = tempRoot.appendingPathComponent("WipeWAL", isDirectory: true)
        let cache = TranslationCache(directoryURL: cacheDir)
        let secretTranslation = "GeheimeÜbersetzung-9f8e7d6c-5b4a"
        let key = TranslationCacheKey(
            sourceText: "Private memory text",
            targetLanguage: .german,
            engineTier: .appleHighFidelity
        )
        cache.store(
            key: key,
            sourceLanguage: .english,
            translatedText: secretTranslation,
            providerDisplayName: "Apple"
        )
        XCTAssertEqual(cache.count, 1)

        cache.clearAll()
        XCTAssertEqual(cache.count, 0)

        // Inspect raw bytes of every file in TranslationCache/ (sqlite, -wal, -shm).
        let secretBytes = Data(secretTranslation.utf8)
        let fileNames = try FileManager.default.contentsOfDirectory(atPath: cacheDir.path)
        for name in fileNames {
            let fileURL = cacheDir.appendingPathComponent(name)
            if let data = try? Data(contentsOf: fileURL) {
                XCTAssertNil(
                    data.range(of: secretBytes),
                    "Plaintext translation lingered in \(name) after clearAll()"
                )
            }
        }
    }

    func testArchiveAsideMovesFolderAndReopensEmptyCache() throws {
        let storeFolder = tempRoot.appendingPathComponent("Archive", isDirectory: true)
        let backupFolder = tempRoot.appendingPathComponent("BackupDest", isDirectory: true)
        try FileManager.default.createDirectory(at: backupFolder, withIntermediateDirectories: true)

        let cache = TranslationCache(directoryURL: TranslationCache.directoryURL(storeFolder: storeFolder))
        let key = TranslationCacheKey(sourceText: "Kaffee", targetLanguage: .chineseSimplified, engineTier: .appleLowLatency)
        cache.store(key: key, sourceLanguage: .german, translatedText: "咖啡", providerDisplayName: "Apple")
        XCTAssertEqual(cache.count, 1)

        try cache.archiveAside(into: backupFolder)
        XCTAssertEqual(cache.count, 0)
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: backupFolder.appendingPathComponent(TranslationCache.folderName).path
            )
        )
    }
}
