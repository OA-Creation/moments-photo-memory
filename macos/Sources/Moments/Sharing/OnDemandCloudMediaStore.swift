// high-risk: sharing: uploads and fetches on-demand 720p motion clips and chapter films via CloudKit
import CloudKit
import Foundation
import MomentsCore
import os

/// Abstraction over targeted CloudKit operations for on-demand binary media
/// (`CKModifyRecordsOperation` for uploads and single-record
/// `CKFetchRecordsOperation` for 100% on-demand downloads), enabling
/// deterministic headless unit tests without touching iCloud.
protocol OnDemandCloudMediaBackend: Sendable {
    func ensureZone(_ zoneID: CKRecordZone.ID) async throws
    func saveRecord(_ record: CKRecord) async throws
    func fetchRecord(with id: CKRecord.ID) async throws -> CKRecord?
    func deleteRecord(with id: CKRecord.ID) async throws
    func filmMetadata(with id: CKRecord.ID) async throws -> CKRecord?
    func repairMetadata(for ids: [CKRecord.ID]) async throws -> [CKRecord.ID: CKRecord]
}

extension OnDemandCloudMediaBackend {
    func repairMetadata(for ids: [CKRecord.ID]) async throws -> [CKRecord.ID: CKRecord] {
        var records: [CKRecord.ID: CKRecord] = [:]
        for id in ids { records[id] = try await filmMetadata(with: id) }
        return records
    }

    func filmMetadata(with id: CKRecord.ID) async throws -> CKRecord? {
        try await fetchRecord(with: id)
    }

    func deleteRecord(with id: CKRecord.ID) async throws {
        throw OnDemandCloudMediaError.backendUnavailable
    }
}

/// Live CloudKit backend using targeted `CKModifyRecordsOperation` and
/// `CKFetchRecordsOperation` so large binary media (720p clips & Chapter Films)
/// are never bulk-fetched by metadata sync.
struct CloudKitOnDemandMediaBackend: OnDemandCloudMediaBackend {
    let database: CKDatabase

    func deleteRecord(with id: CKRecord.ID) async throws {
        do {
            _ = try await database.deleteRecord(withID: id)
        } catch let error as CKError where error.code == .unknownItem {
            // The share or chapter was already removed.
        }
    }

    func ensureZone(_ zoneID: CKRecordZone.ID) async throws {
        let result = try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: zoneID)], deleting: [])
        if case .failure(let error)? = result.saveResults[zoneID] {
            throw error
        }
    }

    func saveRecord(_ record: CKRecord) async throws {
        let recordID = record.recordID
        let recordError = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let operation = CKModifyRecordsOperation(recordsToSave: [record], recordIDsToDelete: nil)
            operation.savePolicy = .allKeys
            operation.isAtomic = false
            operation.qualityOfService = .utility
            operation.perRecordSaveBlock = { id, result in
                if id == recordID, case .failure(let error) = result {
                    recordError.withLock { $0 = error }
                }
            }
            operation.modifyRecordsResultBlock = { result in
                if let itemError = recordError.withLock({ $0 }) {
                    continuation.resume(throwing: itemError)
                    return
                }
                switch result {
                case .success:
                    continuation.resume(returning: ())
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
            database.add(operation)
        }
    }

    func fetchRecord(with id: CKRecord.ID) async throws -> CKRecord? {
        try await fetchRecord(with: id, keys: nil)
    }

    func filmMetadata(with id: CKRecord.ID) async throws -> CKRecord? {
        try await fetchRecord(with: id, keys: ["updatedAt"])
    }

    /// Unlike downloads, only an explicit unknown item means a repairable
    /// absence. A lost zone, incomplete response or network error fails closed.
    func repairMetadata(for ids: [CKRecord.ID]) async throws -> [CKRecord.ID: CKRecord] {
        let results = try await database.records(for: ids, desiredKeys: [SyncSchema.idField])
        return try Self.repairRecords(ids, results: results)
    }

    static func repairRecords(_ ids: [CKRecord.ID], results: [CKRecord.ID: Result<CKRecord, Error>]) throws
        -> [CKRecord.ID: CKRecord] {
        var records: [CKRecord.ID: CKRecord] = [:]
        for id in ids {
            guard let result = results[id] else { throw OnDemandCloudMediaError.backendUnavailable }
            do { records[id] = try result.get() }
            catch let error as CKError where error.code == .unknownItem { continue }
        }
        return records
    }

    private func fetchRecord(with id: CKRecord.ID, keys: [String]?) async throws -> CKRecord? {
        struct FetchBox {
            var record: CKRecord?
            var error: (any Error)?
        }
        let box = OSAllocatedUnfairLock(initialState: FetchBox())
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CKRecord?, any Error>) in
            let operation = CKFetchRecordsOperation(recordIDs: [id])
            operation.desiredKeys = keys
            operation.qualityOfService = .userInitiated
            operation.perRecordResultBlock = { fetchedID, result in
                guard fetchedID == id else { return }
                switch result {
                case .success(let record):
                    box.withLock { $0.record = record }
                case .failure(let error):
                    box.withLock { $0.error = error }
                }
            }
            operation.fetchRecordsResultBlock = { result in
                let snapshot = box.withLock { $0 }
                if let record = snapshot.record {
                    continuation.resume(returning: record)
                    return
                }
                if let itemError = snapshot.error {
                    if Self.isNotFound(itemError) {
                        continuation.resume(returning: nil)
                    } else {
                        continuation.resume(throwing: itemError)
                    }
                    return
                }
                switch result {
                case .success:
                    continuation.resume(returning: nil)
                case .failure(let error):
                    if Self.isNotFound(error) {
                        continuation.resume(returning: nil)
                    } else {
                        continuation.resume(throwing: error)
                    }
                }
            }
            database.add(operation)
        }
    }

    private static func isNotFound(_ error: any Error) -> Bool {
        guard let ckError = error as? CKError else { return false }
        return ckError.code == .unknownItem || ckError.code == .zoneNotFound || ckError.code == .userDeletedZone
    }
}

enum OnDemandCloudMediaError: Error, Equatable, Sendable {
    case emptyKey
    case missingSourceFile
    case transcodeFailed
    case backendUnavailable
    case recordEncodingFailed
}

/// Manages 100% on-demand CloudKit `CKAsset` storage and local LRU-budgeted
/// caching for:
/// - **C-05**: Compressed 720p shared videos and Live Photo motion clips
///   (`motion-<mediaID>` in `moments-shared`, deployed `PreviewAsset` type).
/// - **C-19**: Generated Chapter Film `.mp4` files (`film-<chapterID>-v<version>`
///   in `moments-own-previews` as encrypted `OwnPreviewAsset`, and in
///   `moments-shared` as `PreviewAsset` when the chapter is shared).
///
/// Cache folders are always marked `isExcludedFromBackup = true` and governed
/// by ``MediaCacheBudget`` (`500 MB`, `1 GB` default, `5 GB`, or `.unlimited`).
actor OnDemandCloudMediaStore {
    static let shared = OnDemandCloudMediaStore()

    /// Breakdown of local sync & media cache disk usage for Settings (`C-14`).
    struct LocalFootprint: Equatable, Sendable {
        let onDemandMediaBytes: Int64
        let sharedPreviewsBytes: Int64
        let thumbnailCacheBytes: Int64

        var totalBytes: Int64 {
            onDemandMediaBytes + sharedPreviewsBytes + thumbnailCacheBytes
        }
    }

    static var defaultCacheFolder: URL {
        #if DEBUG
        if TestDataIsolationGuard.isTestProcess { return TestDataIsolationGuard.testTempURL("MomentsTestOnDemandMedia") }
        #endif
        return MomentsPersistence.defaultStoreFolder()
            .appending(path: "OnDemandMediaCache", directoryHint: .isDirectory)
    }

    private static let uploadedFilmKeysDefaultsKey = "moments.ondemand.uploadedFilmKeys.v1"
    /// Minimum interval between automatic background budget sweeps unless
    /// cumulative writes cross `budgetCheckByteThresholdFraction` of the budget.
    nonisolated static let budgetCheckMinInterval: TimeInterval = 300
    nonisolated static let budgetCheckByteThresholdFraction: Double = 0.05

    private struct StaticBudgetThrottleState {
        var bytesWritten: Int64 = 0
        var lastCheckAt: Date = .distantPast
        var lastBudgetLimit: Int64?
        var inFlight = false
    }

    nonisolated private static let staticBudgetThrottle = OSAllocatedUnfairLock(initialState: [String: StaticBudgetThrottleState]())

    let cacheFolder: URL
    private let thumbnailCacheFolder: URL?
    private let defaults: UserDefaults
    private let now: @Sendable () -> Date

    private var ownBackend: (any OnDemandCloudMediaBackend)?
    private var ownZoneID: CKRecordZone.ID?
    private var ownNameKey: Data?
    private var ownZoneEnsured = false
    private var configurationGeneration: UInt64 = 0
    private var pendingFilms: Set<String> = []
    private var filmScope = FilmScope(id: "")
    private var filmScopeIsCurrent: @Sendable () async -> Bool = { true }
    private var filmRetry: Task<Void, Never>?
    private let initialFilmRetry: Duration
    private var filmRetryDelay: Duration

    private var sharedBackend: (any OnDemandCloudMediaBackend)?
    private var sharedZoneID: CKRecordZone.ID?

    private var inFlightFetches: [String: Task<URL?, Never>] = [:]
    private var bytesWrittenSinceBudgetCheck: Int64 = 0
    private var lastBudgetCheckAt: Date = .distantPast
    private var budgetTask: Task<Void, Never>?

    init(
        cacheFolder: URL = OnDemandCloudMediaStore.defaultCacheFolder,
        thumbnailCacheFolder: URL? = ThumbnailCache.diskCacheDirectory,
        defaults: UserDefaults = .standard,
        ownBackend: (any OnDemandCloudMediaBackend)? = nil,
        ownZoneID: CKRecordZone.ID? = nil,
        ownNameKey: Data? = nil,
        sharedBackend: (any OnDemandCloudMediaBackend)? = nil,
        sharedZoneID: CKRecordZone.ID? = nil,
        initialFilmRetry: Duration = .seconds(15),
        now: @escaping @Sendable () -> Date = { .now }
    ) {
        self.initialFilmRetry = initialFilmRetry
        filmRetryDelay = initialFilmRetry
        self.cacheFolder = cacheFolder
        self.thumbnailCacheFolder = thumbnailCacheFolder
        self.defaults = defaults
        self.ownBackend = ownBackend
        self.ownZoneID = ownZoneID
        self.ownNameKey = ownNameKey
        self.sharedBackend = sharedBackend
        self.sharedZoneID = sharedZoneID
        self.now = now
    }

    /// Configures live or test backends for `moments-own-previews` and/or
    /// `moments-shared`.
    func configure(
        ownBackend: (any OnDemandCloudMediaBackend)? = nil,
        ownZoneID: CKRecordZone.ID? = nil,
        ownNameKey: Data? = nil,
        sharedBackend: (any OnDemandCloudMediaBackend)? = nil,
        sharedZoneID: CKRecordZone.ID? = nil,
        filmScope: FilmScope = FilmScope(id: ""),
        filmScopeIsCurrent: @escaping @Sendable () async -> Bool = { true }
    ) {
        filmRetry?.cancel()
        filmRetry = nil
        filmRetryDelay = initialFilmRetry
        self.filmScope = filmScope
        self.filmScopeIsCurrent = filmScopeIsCurrent
        self.ownBackend = ownBackend
        self.ownZoneID = ownZoneID
        self.ownNameKey = ownNameKey
        configurationGeneration &+= 1
        self.ownZoneEnsured = false
        self.sharedBackend = sharedBackend
        self.sharedZoneID = sharedZoneID
    }

    /// Convenience bridge for wiring live `CKDatabase` instances.
    func configure(
        privateDatabase: CKDatabase,
        ownNameKey: Data,
        sharedDatabase: CKDatabase? = nil,
        sharedZoneID: CKRecordZone.ID? = nil
    ) {
        let ownZone = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)
        configure(
            ownBackend: CloudKitOnDemandMediaBackend(database: privateDatabase),
            ownZoneID: ownZone,
            ownNameKey: ownNameKey,
            sharedBackend: sharedDatabase.map { CloudKitOnDemandMediaBackend(database: $0) },
            sharedZoneID: sharedZoneID
        )
    }

    var isOwnBackendConfigured: Bool {
        ownBackend != nil && ownZoneID != nil && ownNameKey != nil
    }

    var isSharedBackendConfigured: Bool {
        sharedBackend != nil && sharedZoneID != nil
    }

    // MARK: - Cache Paths & Backup Exclusion

    nonisolated static func cachedFileURL(forKey logicalKey: String, in folder: URL) -> URL {
        folder.appending(path: OnDemandCloudMediaKey.cacheFileName(for: logicalKey, fileExtension: "mp4"))
    }

    nonisolated func cachedFileURL(forKey logicalKey: String) -> URL {
        Self.cachedFileURL(forKey: logicalKey, in: cacheFolder)
    }

    nonisolated static func excludeFromBackup(_ url: URL) {
        var mutable = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutable.setResourceValues(values)
    }

    /// Routes an already-downloaded on-demand media payload into `cacheFolder`
    /// without touching `SharedPreviews/*.jpg`, enforcing ``MediaCacheBudget``.
    @discardableResult
    static func storePayloadInCache(
        _ data: Data,
        logicalKey: String,
        in folder: URL = defaultCacheFolder,
        thumbnailCacheFolder: URL? = ThumbnailCache.diskCacheDirectory,
        defaults: UserDefaults = .standard,
        now: Date = .now
    ) throws -> URL {
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        excludeFromBackup(folder)
        let target = cachedFileURL(forKey: logicalKey, in: folder)
        try data.write(to: target, options: .atomic)
        excludeFromBackup(target)
        try? manager.setAttributes([.modificationDate: now], ofItemAtPath: target.path)
        let budget = MediaCacheBudget.current(in: defaults)
        if let limit = budget.byteLimit {
            let folderKey = folder.standardizedFileURL.path
            let threshold = max(1, Int64(Double(limit) * budgetCheckByteThresholdFraction))
            let shouldSweep = staticBudgetThrottle.withLock { map -> Bool in
                var state = map[folderKey] ?? StaticBudgetThrottleState()
                if let previousLimit = state.lastBudgetLimit, limit < previousLimit {
                    state.lastCheckAt = .distantPast
                }
                state.lastBudgetLimit = limit
                state.bytesWritten += Int64(data.count)
                guard !state.inFlight else {
                    map[folderKey] = state
                    return false
                }
                let elapsed = now.timeIntervalSince(state.lastCheckAt)
                guard state.bytesWritten >= threshold || elapsed >= budgetCheckMinInterval else {
                    map[folderKey] = state
                    return false
                }
                state.bytesWritten = 0
                state.lastCheckAt = now
                state.inFlight = true
                map[folderKey] = state
                return true
            }
            if shouldSweep {
                let pinnedPath = target.path
                Task.detached(priority: .background) {
                    defer {
                        staticBudgetThrottle.withLock { map in
                            map[folderKey]?.inFlight = false
                        }
                    }
                    _ = Self.enforceBudgetIfLikelyOverLimit(
                        in: folder,
                        thumbnailCacheFolder: thumbnailCacheFolder,
                        budget: budget,
                        pinnedPaths: [pinnedPath]
                    )
                }
            }
        }
        return target
    }

    /// Removes one cached on-demand media file from disk.
    nonisolated static func removeCachedPayload(forKey logicalKey: String, in folder: URL = defaultCacheFolder) {
        let target = cachedFileURL(forKey: logicalKey, in: folder)
        try? FileManager.default.removeItem(at: target)
    }

    // MARK: - C-05: Shared 720p Motion Clip Upload & On-Demand Pull

    /// Compresses `sourceFileURL` to a metadata-free 720p clip (never uploading
    /// 4K originals), caches it locally, and uploads it to `moments-shared`
    /// under the deployed `PreviewAsset` record type with logical key
    /// `motion-<mediaID>`.
    @discardableResult
    func uploadSharedMotionClip(
        mediaID: String,
        sourceFileURL: URL,
        maxByteCount: Int64 = SharedPreviewProducer.maxMotionClipByteCount
    ) async throws -> URL {
        guard !mediaID.isEmpty else { throw OnDemandCloudMediaError.emptyKey }
        guard FileManager.default.fileExists(atPath: sourceFileURL.path) else {
            throw OnDemandCloudMediaError.missingSourceFile
        }
        guard let sharedBackend, let sharedZoneID else {
            throw OnDemandCloudMediaError.backendUnavailable
        }
        let logicalKey = OnDemandCloudMediaKey.motionKey(mediaID: mediaID)
        try prepareCacheFolder()
        let destination = cachedFileURL(forKey: logicalKey)
        guard let exported = await SharedPreviewProducer.exportCompressedMotionClip(
            fromFileURL: sourceFileURL,
            to: destination,
            maxByteCount: maxByteCount
        ) else {
            throw OnDemandCloudMediaError.transcodeFailed
        }
        touchAccessTimestamp(at: exported)
        try await uploadAsset(
            at: exported,
            logicalKey: logicalKey,
            space: .shared,
            backend: sharedBackend,
            zoneID: sharedZoneID,
            recordName: OnDemandCloudMediaKey.sharedRecordName(logicalKey: logicalKey)
        )
        scheduleBudgetEnforcementIfNeeded(
            writtenBytes: Self.fileByteSize(at: exported) ?? 0,
            pinnedKeys: [logicalKey]
        )
        return exported
    }

    /// Produces a compressed 720p clip for a PhotoKit video, Live Photo paired
    /// video, or folder-imported video and uploads it to `moments-shared`.
    /// Returns `nil` when the local source is not yet available on this device.
    @discardableResult
    func uploadSharedMotionClip(source: SharedPreviewProducer.MotionSource) async throws -> URL? {
        guard !source.mediaID.isEmpty else { throw OnDemandCloudMediaError.emptyKey }
        guard let sharedBackend, let sharedZoneID else {
            throw OnDemandCloudMediaError.backendUnavailable
        }
        let logicalKey = OnDemandCloudMediaKey.motionKey(mediaID: source.mediaID)
        try prepareCacheFolder()
        let destination = cachedFileURL(forKey: logicalKey)
        guard let exported = await SharedPreviewProducer.produceMotionClip(source, to: destination) else {
            return nil
        }
        touchAccessTimestamp(at: exported)
        try await uploadAsset(
            at: exported,
            logicalKey: logicalKey,
            space: .shared,
            backend: sharedBackend,
            zoneID: sharedZoneID,
            recordName: OnDemandCloudMediaKey.sharedRecordName(logicalKey: logicalKey)
        )
        scheduleBudgetEnforcementIfNeeded(
            writtenBytes: Self.fileByteSize(at: exported) ?? 0,
            pinnedKeys: [logicalKey]
        )
        return exported
    }

    /// Fetches a shared 720p video / Live Photo motion clip 100% on demand:
    /// checks local cache first (updating LRU access time with zero network
    /// calls), deduplicates concurrent fetches, downloads only the single
    /// `CKRecord.ID` via `CKFetchRecordsOperation`, and enforces
    /// ``MediaCacheBudget``.
    func fetchMotionClipOnDemand(mediaID: String) async -> URL? {
        guard !mediaID.isEmpty else { return nil }
        let logicalKey = OnDemandCloudMediaKey.motionKey(mediaID: mediaID)
        if let hit = cachedFileIfPresent(forKey: logicalKey) {
            touchAccessTimestamp(at: hit)
            return hit
        }
        guard let sharedBackend, let sharedZoneID else { return nil }
        let recordID = CKRecord.ID(
            recordName: OnDemandCloudMediaKey.sharedRecordName(logicalKey: logicalKey),
            zoneID: sharedZoneID
        )
        return await deduplicatedFetch(logicalKey: logicalKey) { [self] in
            await self.downloadAndCache(
                logicalKey: logicalKey,
                targets: [(backend: sharedBackend, recordID: recordID, space: .shared)]
            )
        }
    }

    // MARK: - C-19: Chapter Film Cloud Persistence & On-Demand Pull

    /// Only a confirmed owner share may also recognize the fingerprint
    /// written before its invited partner was known. Never match in reverse.
    struct FilmScope: Equatable, Sendable {
        let id: String
        var acceptedInvitation: String?

        func includes(_ prior: String) -> Bool {
            prior == id || prior == acceptedInvitation
        }
    }

    enum FilmAccess { case unavailable, pending, own, shared }
    typealias FilmAuthorization = @Sendable (String) async -> FilmAccess

    /// Stored beside the film library, outside the cache and the chapter folders.
    /// The write may reach CloudKit even if the process never receives a reply.
    private struct FilmWrite: Codable {
        let chapter: String
        let version: String
        var scope: String
        let zone: String
        let owner: String
        let milliseconds: Int64

        var key: String { OnDemandCloudMediaKey.filmKey(chapterID: chapter, version: version) }
        var date: Date { Date(timeIntervalSince1970: Double(milliseconds) / 1000) }
    }

    private func journal(_ root: URL) -> URL {
        root.appendingPathComponent(".shared-film-writes", isDirectory: true)
    }

    private func journalFile(_ root: URL, key: String) -> URL {
        journal(root).appendingPathComponent(FilmHash.sha256Hex(Data(key.utf8)) + ".plist")
    }

    /// A lost acknowledgement requires a metadata lookup. On revocation read
    /// only the timestamp to spare replacements already visible at lookup.
    private func settleFilm(_ write: FilmWrite, file: URL, generation: UInt64,
                            confirmed: Bool, authorization: FilmAuthorization) async throws {
        guard let backend = sharedBackend, let zone = sharedZoneID,
              write.scope == filmScope.id, zone.zoneName == write.zone, zone.ownerName == write.owner,
              await filmScopeIsCurrent(), generation == configurationGeneration else { return }
        let id = CKRecord.ID(recordName: OnDemandCloudMediaKey.sharedRecordName(logicalKey: write.key), zoneID: zone)
        var access = await authorization(write.chapter)
        guard generation == configurationGeneration, access != .unavailable, access != .pending else { return }
        if !confirmed || access != .shared {
            let record = try await backend.filmMetadata(with: id)
            guard await filmScopeIsCurrent(), generation == configurationGeneration else { return }
            access = await authorization(write.chapter)
            guard generation == configurationGeneration, access != .unavailable, access != .pending else { return }
            if record == nil {
                try FileManager.default.removeItem(at: file)
                return
            }
            if access == .own {
                guard let stamp = record?["updatedAt"] as? Date else { return }
                if Int64((stamp.timeIntervalSince1970 * 1000).rounded()) == write.milliseconds {
                    try await backend.deleteRecord(with: id)
                }
            }
        }
        if access == .shared { markFilmUploaded(syncMarkerKey(logicalKey: write.key, shared: true)) }
        try FileManager.default.removeItem(at: file)
    }

    /// Retry without a local MP4, even if the private upload already succeeded.
    /// Only the original account, relationship and zone can settle a write.
    private func reconcileFilms(root: URL, authorization: @escaping FilmAuthorization) async {
        guard sharedBackend != nil, let zone = sharedZoneID else { return }
        let generation = configurationGeneration
        let files = (try? FileManager.default.contentsOfDirectory(at: journal(root), includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "plist" {
            guard var write = try? PropertyListDecoder().decode(FilmWrite.self, from: Data(contentsOf: file)),
                  filmScope.includes(write.scope), write.zone == zone.zoneName, write.owner == zone.ownerName,
                  generation == configurationGeneration, pendingFilms.insert(write.key).inserted else { continue }
            defer { pendingFilms.remove(write.key) }
            do {
                if write.scope != filmScope.id {
                    // Pin the first accepted partner before doing any network work.
                    // Even a second offline failure must not leave a reusable invitation.
                    guard await filmScopeIsCurrent(), generation == configurationGeneration else { continue }
                    write.scope = filmScope.id
                    try PropertyListEncoder().encode(write).write(to: file, options: .atomic)
                }
                try await settleFilm(write, file: file, generation: generation, confirmed: false, authorization: authorization)
            } catch {
                MomentsLog.error(.sharing, "film.cleanup", error: error)
            }
        }
        if generation == configurationGeneration, !files.isEmpty { scheduleFilmRetryIfNeeded(root: root, authorization: authorization) }
    }

    private func scheduleFilmRetryIfNeeded(root: URL, authorization: @escaping FilmAuthorization) {
        guard filmRetry == nil else { return }
        let files = try? FileManager.default.contentsOfDirectory(at: journal(root), includingPropertiesForKeys: nil)
        guard files?.contains(where: { $0.pathExtension == "plist" }) != false else {
            filmRetryDelay = initialFilmRetry
            return
        }
        let delay = filmRetryDelay
        filmRetryDelay = min(delay * 2, .seconds(900))
        filmRetry = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.retryFilmCleanup(root: root, authorization: authorization)
        }
    }

    private func retryFilmCleanup(root: URL, authorization: @escaping FilmAuthorization) async {
        filmRetry = nil
        await reconcileFilms(root: root, authorization: authorization)
    }

    enum FilmDestination { case own, shared }

    @discardableResult
    func uploadChapterFilm(
        destination: FilmDestination,
        chapterID: String,
        version: String,
        filmURL: URL,
        filmRoot: URL,
        authorization: @escaping FilmAuthorization
    ) async throws -> Bool {
        guard !chapterID.isEmpty, !version.isEmpty else { throw OnDemandCloudMediaError.emptyKey }
        guard Self.isNonEmptyFile(at: filmURL) else { throw OnDemandCloudMediaError.missingSourceFile }
        let key = OnDemandCloudMediaKey.filmKey(chapterID: chapterID, version: version)
        guard pendingFilms.insert(key).inserted else { return false }
        defer { pendingFilms.remove(key) }
        let generation = configurationGeneration
        guard await authorization(chapterID) != .unavailable, generation == configurationGeneration,
              !Task.isCancelled else { throw CancellationError() }

        if destination == .own {
            let ownMarker = syncMarkerKey(logicalKey: key, shared: false)
            guard let ownBackend, let ownZoneID, let ownNameKey, !wasFilmUploaded(ownMarker) else { return false }
            if !ownZoneEnsured {
                try await ownBackend.ensureZone(ownZoneID)
                guard await authorization(chapterID) != .unavailable,
                      generation == configurationGeneration, !Task.isCancelled else { throw CancellationError() }
                ownZoneEnsured = true
            }
            try await uploadAsset(
                at: filmURL, logicalKey: key, space: .ownPreviews, backend: ownBackend,
                zoneID: ownZoneID, recordName: OnDemandCloudMediaKey.ownRecordName(logicalKey: key, key: ownNameKey)
            )
            guard generation == configurationGeneration else { throw CancellationError() }
            markFilmUploaded(ownMarker)
            return true
        }

        let file = journalFile(filmRoot, key: key)
        guard let sharedBackend, let sharedZoneID,
              !FileManager.default.fileExists(atPath: file.path),
              await filmScopeIsCurrent(), await authorization(chapterID) == .shared,
              generation == configurationGeneration, !Task.isCancelled else { return false }
        let name = OnDemandCloudMediaKey.sharedRecordName(logicalKey: key)
        // The bounded marker cache can forget a previous upload. Even a
        // first upload needs a missing film and a live Trip in this zone.
        let id = CKRecord.ID(recordName: name, zoneID: sharedZoneID)
        let tripID = CKRecord.ID(recordName: SyncRecordName.make(type: .trip, id: chapterID), zoneID: sharedZoneID)
        let records = try await sharedBackend.repairMetadata(for: [id, tripID])
        guard records[id] == nil, let trip = records[tripID],
              trip.recordType == SyncRecordType.trip.rawValue, SharingController.tripID(from: trip) == chapterID,
              await filmScopeIsCurrent(), await authorization(chapterID) == .shared,
              generation == configurationGeneration, !Task.isCancelled else { return false }
        let write = FilmWrite(chapter: chapterID, version: version, scope: filmScope.id,
                              zone: sharedZoneID.zoneName, owner: sharedZoneID.ownerName,
                              milliseconds: Int64((now().timeIntervalSince1970 * 1000).rounded()))
        try FileManager.default.createDirectory(at: journal(filmRoot), withIntermediateDirectories: true)
        try PropertyListEncoder().encode(write).write(to: file, options: .atomic)
        defer { scheduleFilmRetryIfNeeded(root: filmRoot, authorization: authorization) }
        try await uploadAsset(at: filmURL, logicalKey: key, space: .shared, backend: sharedBackend,
                              zoneID: sharedZoneID, recordName: name, updatedAt: write.date)
        try await settleFilm(write, file: file, generation: generation, confirmed: true, authorization: authorization)
        return true
    }

    /// Upload missing destinations for local films, including shared copies
    /// removed since a successful upload. Count each uploaded artifact once.
    @discardableResult
    func uploadUnsyncedFilms(
        in folder: FilmFolder,
        versions: [String: FilmAuthorization] = [:],
        authorization: @escaping FilmAuthorization
    ) async -> Int {
        guard isOwnBackendConfigured || isSharedBackendConfigured else { return 0 }
        let generation = configurationGeneration
        await reconcileFilms(root: folder.root, authorization: authorization)
        let artifacts = folder.localFilmArtifacts()
        // Snapshot markers before any writes can evict one during this scan.
        let markers = Set(defaults.stringArray(forKey: Self.uploadedFilmKeysDefaultsKey) ?? [])
        typealias Candidate = (artifact: FilmFolder.LocalFilmArtifact, film: CKRecord.ID, trip: CKRecord.ID, uploadedOwn: Bool)
        var unmarked: [Candidate] = []
        var marked: [Candidate] = []
        var uploaded = 0
        func upload(_ artifact: FilmFolder.LocalFilmArtifact, to destination: FilmDestination) async throws -> Bool {
            try await uploadChapterFilm(
                destination: destination,
                chapterID: artifact.chapterID,
                version: artifact.versionID,
                filmURL: artifact.filmURL,
                filmRoot: folder.root,
                authorization: versions[artifact.versionID] ?? authorization
            )
        }
        for artifact in artifacts {
            let key = OnDemandCloudMediaKey.filmKey(chapterID: artifact.chapterID, version: artifact.versionID)
            let check = versions[artifact.versionID] ?? authorization
            var access = await check(artifact.chapterID)
            guard generation == configurationGeneration, !Task.isCancelled else { return uploaded }
            guard access != .unavailable else { continue }
            // A failed shared probe must not block private backups. Membership
            // can change while saving a private copy, including a new grant.
            var uploadedOwn = false
            if isOwnBackendConfigured && !markers.contains(syncMarkerKey(logicalKey: key, shared: false)) {
                do {
                    uploadedOwn = try await upload(artifact, to: .own)
                    if uploadedOwn { uploaded += 1 }
                } catch {
                    guard generation == configurationGeneration, !Task.isCancelled else { return uploaded }
                    MomentsLog.error(.sharing, "ondemand-film-upload-failed", error: error)
                    continue
                }
                access = await check(artifact.chapterID)
                guard generation == configurationGeneration, !Task.isCancelled else { return uploaded }
            }
            guard access == .shared, let zone = sharedZoneID else { continue }
            let name = OnDemandCloudMediaKey.sharedRecordName(logicalKey: key)
            let tripName = SyncRecordName.make(type: .trip, id: artifact.chapterID)
            let candidate: Candidate = (artifact, .init(recordName: name, zoneID: zone),
                                        .init(recordName: tripName, zoneID: zone), uploadedOwn)
            if markers.contains(syncMarkerKey(logicalKey: key, shared: true)) {
                marked.append(candidate)
            } else {
                unmarked.append(candidate)
            }
        }

        // Markers only prioritize likely new films. Probe up to 200 films
        // and their distinct Trips together, even after marker eviction.
        guard let backend = sharedBackend else { return uploaded }
        let candidates = unmarked + marked
        for start in stride(from: 0, to: candidates.count, by: 200) {
            let batch = candidates[start..<min(start + 200, candidates.count)]
            guard await filmScopeIsCurrent(), generation == configurationGeneration, !Task.isCancelled else { break }
            do {
                let ids = batch.map(\.film) + Set(batch.map(\.trip))
                let records = try await backend.repairMetadata(for: ids)
                for (artifact, filmID, tripID, uploadedOwn) in batch where records[filmID] == nil {
                    guard generation == configurationGeneration, !Task.isCancelled else { return uploaded }
                    guard let trip = records[tripID], trip.recordType == SyncRecordType.trip.rawValue,
                          SharingController.tripID(from: trip) == artifact.chapterID else { continue }
                    // Reconfirm immediately before saving. Earlier uploads in
                    // the batch may have taken time or changed remote state.
                    do {
                        let saved = try await upload(artifact, to: .shared)
                        if saved && !uploadedOwn { uploaded += 1 }
                    } catch let error as CKError where [.requestRateLimited, .serviceUnavailable, .zoneBusy].contains(error.code) {
                        throw error
                    } catch {
                        MomentsLog.error(.sharing, "ondemand-film-upload-failed", error: error)
                    }
                }
            } catch {
                MomentsLog.error(.sharing, "film.repair", error: error)
                break
            }
        }
        return uploaded
    }

    /// Fetches a Chapter Film `.mp4` on demand: returns `localFilmURL` when
    /// already present on this Mac, else checks the local LRU cache (touching
    /// access timestamp), else downloads on demand from CloudKit (`moments-own-previews`
    /// and/or `moments-shared`) and enforces ``MediaCacheBudget``.
    func fetchFilmOnDemand(
        chapterID: String,
        version: String,
        localFilmURL: URL? = nil,
        preferSharedZone: Bool = false
    ) async -> URL? {
        guard !chapterID.isEmpty, !version.isEmpty else { return nil }
        if let localFilmURL, Self.isNonEmptyFile(at: localFilmURL) {
            return localFilmURL
        }
        let logicalKey = OnDemandCloudMediaKey.filmKey(chapterID: chapterID, version: version)
        if let hit = cachedFileIfPresent(forKey: logicalKey) {
            touchAccessTimestamp(at: hit)
            return hit
        }

        var targets: [(backend: any OnDemandCloudMediaBackend, recordID: CKRecord.ID, space: SyncSpace)] = []
        if let ownBackend, let ownZoneID, let ownNameKey {
            let ownID = CKRecord.ID(
                recordName: OnDemandCloudMediaKey.ownRecordName(logicalKey: logicalKey, key: ownNameKey),
                zoneID: ownZoneID
            )
            targets.append((ownBackend, ownID, .ownPreviews))
        }
        if let sharedBackend, let sharedZoneID {
            let sharedID = CKRecord.ID(
                recordName: OnDemandCloudMediaKey.sharedRecordName(logicalKey: logicalKey),
                zoneID: sharedZoneID
            )
            targets.append((sharedBackend, sharedID, .shared))
        }
        if preferSharedZone, targets.count == 2 {
            targets.reverse()
        }
        guard !targets.isEmpty else { return nil }

        return await deduplicatedFetch(logicalKey: logicalKey) { [self] in
            await self.downloadAndCache(logicalKey: logicalKey, targets: targets)
        }
    }

    // MARK: - Partner Film Invite Auto-Sync (Zero Schema Drift)

    /// Logical key stored in the already-deployed `PreviewAsset` record type inside
    /// `moments-shared` (`film-*` prefix so `OnDemandCloudMediaKey.isOnDemandKey`
    /// keeps it isolated from JPEG photo previews and SwiftData rows).
    static let partnerFilmInviteLogicalKey = "film-partner-invite"

    /// Uploads a short-lived one-time partner film invite JSON payload into
    /// `moments-shared` using the already-deployed `PreviewAsset` record type
    /// (zero CloudKit schema changes).
    func uploadPartnerFilmInvite(_ data: Data) async throws {
        guard !data.isEmpty else { throw OnDemandCloudMediaError.missingSourceFile }
        guard let sharedBackend, let sharedZoneID else {
            throw OnDemandCloudMediaError.backendUnavailable
        }
        let tempURL = FileManager.default.temporaryDirectory
            .appending(path: "moments-partner-film-invite-\(UUID().uuidString).json")
        try data.write(to: tempURL, options: [.atomic])
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try await uploadAsset(
            at: tempURL,
            logicalKey: Self.partnerFilmInviteLogicalKey,
            space: .shared,
            backend: sharedBackend,
            zoneID: sharedZoneID,
            recordName: OnDemandCloudMediaKey.sharedRecordName(logicalKey: Self.partnerFilmInviteLogicalKey)
        )
    }

    /// Fetches the latest partner film invite JSON payload from `moments-shared`,
    /// returning `nil` when none is present or the shared backend is unavailable.
    func fetchPartnerFilmInvite() async -> Data? {
        guard let sharedBackend, let sharedZoneID else { return nil }
        let recordID = CKRecord.ID(
            recordName: OnDemandCloudMediaKey.sharedRecordName(logicalKey: Self.partnerFilmInviteLogicalKey),
            zoneID: sharedZoneID
        )
        do {
            guard let ckRecord = try await sharedBackend.fetchRecord(with: recordID) else {
                return nil
            }
            guard CloudKitRecordCoding.stringField(
                "mediaID",
                in: ckRecord,
                type: .previewAsset,
                space: .shared
            ) == Self.partnerFilmInviteLogicalKey else {
                return nil
            }
            guard let ckAsset = ckRecord["preview"] as? CKAsset,
                  let assetURL = ckAsset.fileURL,
                  let data = try? Data(contentsOf: assetURL),
                  !data.isEmpty else {
                return nil
            }
            return data
        } catch {
            MomentsLog.error(.sharing, "ondemand-film-invite-fetch-failed", error: error)
            return nil
        }
    }

    // MARK: - Budget Enforcement & Footprint Reporting

    /// Enforces the active (or specified) ``MediaCacheBudget`` across the
    /// on-demand media cache and optional `ThumbnailCache` disk directory.
    /// Skips eviction completely when budget is `.unlimited`.
    @discardableResult
    func enforceCacheBudget(
        budget: MediaCacheBudget? = nil,
        pinnedKeys: Set<String> = []
    ) -> MediaCacheBudget.EvictionPlan {
        let activeBudget = budget ?? MediaCacheBudget.current(in: defaults)
        let pinnedPaths = Set(pinnedKeys.map { cachedFileURL(forKey: $0).path })
        return Self.enforceBudget(
            in: cacheFolder,
            thumbnailCacheFolder: thumbnailCacheFolder,
            budget: activeBudget,
            pinnedPaths: pinnedPaths
        )
    }

    /// Throttled, background-priority budget check triggered after writing an
    /// on-demand clip so playback URLs return immediately without synchronously
    /// scanning 50k–100k thumbnail files.
    private func scheduleBudgetEnforcementIfNeeded(writtenBytes: Int64, pinnedKeys: Set<String>) {
        let activeBudget = MediaCacheBudget.current(in: defaults)
        guard let limit = activeBudget.byteLimit else { return }
        bytesWrittenSinceBudgetCheck += max(0, writtenBytes)
        let threshold = max(1, Int64(Double(limit) * Self.budgetCheckByteThresholdFraction))
        let currentNow = now()
        let elapsed = currentNow.timeIntervalSince(lastBudgetCheckAt)
        guard budgetTask == nil,
              bytesWrittenSinceBudgetCheck >= threshold || elapsed >= Self.budgetCheckMinInterval else {
            return
        }
        bytesWrittenSinceBudgetCheck = 0
        lastBudgetCheckAt = currentNow
        let cacheFolder = self.cacheFolder
        let thumbnailCacheFolder = self.thumbnailCacheFolder
        let pinnedPaths = Set(pinnedKeys.map { cachedFileURL(forKey: $0).path })
        budgetTask = Task.detached(priority: .background) { [weak self] in
            _ = Self.enforceBudgetIfLikelyOverLimit(
                in: cacheFolder,
                thumbnailCacheFolder: thumbnailCacheFolder,
                budget: activeBudget,
                pinnedPaths: pinnedPaths
            )
            await self?.clearBudgetTask()
        }
    }

    private func clearBudgetTask() {
        budgetTask = nil
    }

    /// Uses `ThumbnailCache`'s O(1) tracked disk-bytes ledger to skip scanning
    /// a 100k-file `Thumbnails/` directory when combined usage is safely below
    /// `budget`. Falls back to full `enforceBudget` when over limit or unknown.
    @discardableResult
    nonisolated static func enforceBudgetIfLikelyOverLimit(
        in cacheFolder: URL,
        thumbnailCacheFolder: URL?,
        budget: MediaCacheBudget,
        pinnedPaths: Set<String> = []
    ) -> MediaCacheBudget.EvictionPlan {
        guard let limit = budget.byteLimit else {
            return MediaCacheBudget.EvictionPlan(evictedIDs: [], reclaimedBytes: 0, remainingBytes: 0, initialBytes: 0)
        }
        let onDemandBytes = directoryByteSize(cacheFolder)
        if let thumbFolder = thumbnailCacheFolder,
           let thumbEstimate = ThumbnailCache.estimatedDiskBytes(in: thumbFolder),
           onDemandBytes + thumbEstimate <= limit {
            return MediaCacheBudget.EvictionPlan(
                evictedIDs: [],
                reclaimedBytes: 0,
                remainingBytes: onDemandBytes + thumbEstimate,
                initialBytes: onDemandBytes + thumbEstimate
            )
        }
        if thumbnailCacheFolder == nil, onDemandBytes <= limit {
            return MediaCacheBudget.EvictionPlan(
                evictedIDs: [],
                reclaimedBytes: 0,
                remainingBytes: onDemandBytes,
                initialBytes: onDemandBytes
            )
        }
        return enforceBudget(
            in: cacheFolder,
            thumbnailCacheFolder: thumbnailCacheFolder,
            budget: budget,
            pinnedPaths: pinnedPaths
        )
    }

    /// Pure disk-eviction runner usable from both actor methods and static
    /// cache writers. Evicts oldest-accessed files across `cacheFolder` and
    /// `thumbnailCacheFolder` when total usage exceeds `budget`.
    @discardableResult
    nonisolated static func enforceBudget(
        in cacheFolder: URL,
        thumbnailCacheFolder: URL? = nil,
        budget: MediaCacheBudget,
        pinnedPaths: Set<String> = []
    ) -> MediaCacheBudget.EvictionPlan {
        guard budget.byteLimit != nil else {
            return MediaCacheBudget.EvictionPlan(evictedIDs: [], reclaimedBytes: 0, remainingBytes: 0, initialBytes: 0)
        }
        let manager = FileManager.default
        var directories = [cacheFolder]
        let standardizedThumbPath = thumbnailCacheFolder?.standardizedFileURL.path
        if let thumb = thumbnailCacheFolder,
           thumb.standardizedFileURL != cacheFolder.standardizedFileURL {
            directories.append(thumb)
        }

        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .contentAccessDateKey]
        var entries: [MediaCacheBudget.Entry] = []
        var urlsByPath: [String: URL] = [:]
        var byteCountByPath: [String: Int64] = [:]
        var thumbBytesScanned: Int64 = 0

        for directory in directories {
            guard manager.fileExists(atPath: directory.path) else { continue }
            excludeFromBackup(directory)
            guard let urls = try? manager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles]
            ) else { continue }
            let isThumbDir = standardizedThumbPath != nil && directory.standardizedFileURL.path == standardizedThumbPath
            for url in urls {
                guard let values = try? url.resourceValues(forKeys: keys),
                      values.isRegularFile == true else { continue }
                let size = Int64(values.fileSize ?? 0)
                if isThumbDir { thumbBytesScanned += size }
                // Prefer contentModificationDate (updated on every on-demand
                // cache hit) and fall back to contentAccessDate for thumbnails.
                let lastUsed: Date
                if directory.standardizedFileURL == cacheFolder.standardizedFileURL {
                    lastUsed = values.contentModificationDate ?? values.contentAccessDate ?? .distantPast
                } else {
                    lastUsed = values.contentAccessDate ?? values.contentModificationDate ?? .distantPast
                }
                entries.append(MediaCacheBudget.Entry(id: url.path, byteCount: size, lastAccessedAt: lastUsed))
                urlsByPath[url.path] = url
                byteCountByPath[url.path] = size
            }
        }

        let plan = MediaCacheBudget.evictionPlan(entries: entries, budget: budget, pinnedIDs: pinnedPaths)
        var evictedThumbBytes: Int64 = 0
        for path in plan.evictedIDs {
            guard let url = urlsByPath[path] else { continue }
            if (try? manager.removeItem(at: url)) != nil,
               let standardizedThumbPath,
               url.deletingLastPathComponent().standardizedFileURL.path == standardizedThumbPath {
                evictedThumbBytes += byteCountByPath[path] ?? 0
            }
        }
        if let thumb = thumbnailCacheFolder {
            ThumbnailCache.recordEstimatedDiskBytes(max(0, thumbBytesScanned - evictedThumbBytes), in: thumb)
        }
        return plan
    }

    /// Fast total byte-size calculator across Moments' local sync preview and
    /// media caches (`OnDemandMediaCache`, `SharedPreviews`, and `Thumbnails`)
    /// so Settings (`C-14`) can display a single reassuring footprint summary.
    nonisolated static func localSyncAndCacheFootprintBytes(
        onDemandCacheFolder: URL? = defaultCacheFolder,
        sharedPreviewsFolder: URL? = SharedPreviewFiles.defaultFolder,
        thumbnailCacheFolder: URL? = ThumbnailCache.diskCacheDirectory
    ) -> Int64 {
        localSyncAndCacheFootprint(
            onDemandCacheFolder: onDemandCacheFolder,
            sharedPreviewsFolder: sharedPreviewsFolder,
            thumbnailCacheFolder: thumbnailCacheFolder
        ).totalBytes
    }

    /// Detailed breakdown of local sync and media cache byte usage.
    nonisolated static func localSyncAndCacheFootprint(
        onDemandCacheFolder: URL? = defaultCacheFolder,
        sharedPreviewsFolder: URL? = SharedPreviewFiles.defaultFolder,
        thumbnailCacheFolder: URL? = ThumbnailCache.diskCacheDirectory
    ) -> LocalFootprint {
        LocalFootprint(
            onDemandMediaBytes: directoryByteSize(onDemandCacheFolder),
            sharedPreviewsBytes: directoryByteSize(sharedPreviewsFolder),
            thumbnailCacheBytes: directoryByteSize(thumbnailCacheFolder)
        )
    }

    nonisolated static func directoryByteSize(_ folder: URL?) -> Int64 {
        guard let folder else { return 0 }
        let manager = FileManager.default
        guard manager.fileExists(atPath: folder.path),
              let enumerator = manager.enumerator(
                at: folder,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
              ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true else { continue }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }

    // MARK: - Private Helpers

    private func prepareCacheFolder() throws {
        try FileManager.default.createDirectory(at: cacheFolder, withIntermediateDirectories: true)
        Self.excludeFromBackup(cacheFolder)
    }

    private func cachedFileIfPresent(forKey logicalKey: String) -> URL? {
        let url = cachedFileURL(forKey: logicalKey)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        if Self.isNonEmptyFile(at: url) {
            return url
        }
        try? FileManager.default.removeItem(at: url)
        return nil
    }

    private func touchAccessTimestamp(at url: URL) {
        try? FileManager.default.setAttributes([.modificationDate: now()], ofItemAtPath: url.path)
    }

    private func uploadAsset(
        at fileURL: URL,
        logicalKey: String,
        space: SyncSpace,
        backend: any OnDemandCloudMediaBackend,
        zoneID: CKRecordZone.ID,
        recordName: String,
        updatedAt: Date? = nil
    ) async throws {
        guard let byteSize = Self.fileByteSize(at: fileURL), byteSize > 0 else {
            throw OnDemandCloudMediaError.missingSourceFile
        }
        let asset = SyncAssetRef(
            sha256: "",
            byteCount: Int(min(byteSize, Int64(Int.max))),
            pixelWidth: 0,
            pixelHeight: 0
        )
        var syncRecord = SharedPreview.record(mediaID: logicalKey, asset: asset, updatedAt: updatedAt ?? now())
        syncRecord.fields[SyncSchema.idField] = .string(syncRecord.id)
        let stamped = SyncFormat.stamped(syncRecord, format: SyncFormat.current)
        guard let ckRecord = CloudKitRecordCoding.ckRecord(
            from: stamped,
            space: space,
            recordName: recordName,
            zoneID: zoneID,
            systemFields: nil,
            assetFile: { _ in fileURL }
        ) else {
            throw OnDemandCloudMediaError.recordEncodingFailed
        }
        try await backend.saveRecord(ckRecord)
    }

    private func deduplicatedFetch(
        logicalKey: String,
        operation: @escaping @Sendable () async -> URL?
    ) async -> URL? {
        if let existing = inFlightFetches[logicalKey] {
            return await existing.value
        }
        let task = Task<URL?, Never> {
            await operation()
        }
        inFlightFetches[logicalKey] = task
        let result = await task.value
        inFlightFetches.removeValue(forKey: logicalKey)
        return result
    }

    private func downloadAndCache(
        logicalKey: String,
        targets: [(backend: any OnDemandCloudMediaBackend, recordID: CKRecord.ID, space: SyncSpace)]
    ) async -> URL? {
        for target in targets {
            do {
                guard let ckRecord = try await target.backend.fetchRecord(with: target.recordID) else {
                    continue
                }
                guard CloudKitRecordCoding.stringField("mediaID", in: ckRecord, type: .previewAsset, space: target.space) == logicalKey else {
                    MomentsLog.notice(.sharing, "ondemand-media-key-mismatch")
                    continue
                }
                guard let ckAsset = ckRecord["preview"] as? CKAsset,
                      let assetURL = ckAsset.fileURL,
                      Self.isNonEmptyFile(at: assetURL) else {
                    continue
                }
                try prepareCacheFolder()
                let destination = cachedFileURL(forKey: logicalKey)
                let tempURL = cacheFolder.appending(path: ".download-\(UUID().uuidString).mp4")
                let manager = FileManager.default
                defer { try? manager.removeItem(at: tempURL) }
                try manager.copyItem(at: assetURL, to: tempURL)
                if manager.fileExists(atPath: destination.path) {
                    _ = try manager.replaceItemAt(destination, withItemAt: tempURL)
                } else {
                    try manager.moveItem(at: tempURL, to: destination)
                }
                Self.excludeFromBackup(destination)
                touchAccessTimestamp(at: destination)
                scheduleBudgetEnforcementIfNeeded(
                    writtenBytes: Self.fileByteSize(at: destination) ?? 0,
                    pinnedKeys: [logicalKey]
                )
                return destination
            } catch {
                MomentsLog.error(.sharing, "ondemand-media-fetch-failed", error: error)
            }
        }
        return nil
    }

    private func syncMarkerKey(logicalKey: String, shared: Bool) -> String {
        (shared ? "shared:" : "own:") + logicalKey
    }

    private func wasFilmUploaded(_ marker: String) -> Bool {
        (defaults.stringArray(forKey: Self.uploadedFilmKeysDefaultsKey) ?? []).contains(marker)
    }

    private func markFilmUploaded(_ marker: String) {
        var seen = defaults.stringArray(forKey: Self.uploadedFilmKeysDefaultsKey) ?? []
        guard !seen.contains(marker) else { return }
        seen.append(marker)
        defaults.set(Array(seen.suffix(500)), forKey: Self.uploadedFilmKeysDefaultsKey)
    }

    nonisolated private static func fileByteSize(at url: URL) -> Int64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let number = attributes[.size] as? NSNumber else {
            return nil
        }
        return number.int64Value
    }

    nonisolated private static func isNonEmptyFile(at url: URL) -> Bool {
        guard let size = fileByteSize(at: url) else { return false }
        return size > 0
    }
}

extension Notification.Name {
    /// Posted on MainActor when `SharingController` updates `OnDemandCloudMediaStore.shared`
    /// or enters an active `.shared` phase.
    static let momentsSharedZoneBackendUpdated = Notification.Name("moments.sharedZoneBackendUpdated")
    /// Posted on MainActor when a partner film invite arrives via `moments-shared`
    /// (`userInfo["data"]` carries the raw JSON bytes).
    static let momentsPartnerFilmInviteArrived = Notification.Name("moments.partnerFilmInviteArrived")
}
