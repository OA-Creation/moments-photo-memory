// high-risk: sharing: uploads and fetches encrypted own-zone photo previews on demand
import CloudKit
import Foundation
import MomentsCore

/// Detailed result from modifying preview records, preserving per-record
/// CloudKit failures so `OwnPreviewTransport` can surface quota/rate-limit
/// errors instead of silently swallowing them.
struct OwnPreviewModifyOutcome: Sendable {
    var saved: Set<CKRecord.ID>
    var deleted: Set<CKRecord.ID>
    var saveErrors: [CKRecord.ID: any Error] = [:]
    var deleteErrors: [CKRecord.ID: any Error] = [:]
}

/// Abstraction over CloudKit operations used by ``OwnPreviewTransport`` so
/// unit tests can verify incremental uploads, stray cleanup, and deduplicated
/// on-demand fetches without touching iCloud.
protocol OwnPreviewCloudBackend: Sendable {
    func ensureZone(_ zoneID: CKRecordZone.ID) async throws
    func listPresentRecordNames(in zoneID: CKRecordZone.ID) async throws -> Set<String>
    func modifyRecords(saving: [CKRecord], deleting: [CKRecord.ID]) async throws -> (saved: Set<CKRecord.ID>, deleted: Set<CKRecord.ID>)
    func modifyRecordsDetailed(saving: [CKRecord], deleting: [CKRecord.ID]) async throws -> OwnPreviewModifyOutcome
    func fetchRecord(with id: CKRecord.ID) async throws -> CKRecord?
}

extension OwnPreviewCloudBackend {
    func modifyRecordsDetailed(saving: [CKRecord], deleting: [CKRecord.ID]) async throws -> OwnPreviewModifyOutcome {
        let (saved, deleted) = try await modifyRecords(saving: saving, deleting: deleting)
        return OwnPreviewModifyOutcome(saved: saved, deleted: deleted)
    }
}

private struct CloudKitOwnPreviewBackend: OwnPreviewCloudBackend {
    let database: CKDatabase

    func ensureZone(_ zoneID: CKRecordZone.ID) async throws {
        let result = try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: zoneID)], deleting: [])
        if case .failure(let error)? = result.saveResults[zoneID] {
            throw error
        }
    }

    func listPresentRecordNames(in zoneID: CKRecordZone.ID) async throws -> Set<String> {
        do {
            return try await ZoneDirectRead.listPresentRecordNames(in: database, zoneID: zoneID)
        } catch {
            if ZoneDirectRead.failure(of: error) == .zoneGone {
                return []
            }
            throw error
        }
    }

    func modifyRecords(
        saving: [CKRecord],
        deleting: [CKRecord.ID]
    ) async throws -> (saved: Set<CKRecord.ID>, deleted: Set<CKRecord.ID>) {
        let outcome = try await modifyRecordsDetailed(saving: saving, deleting: deleting)
        return (outcome.saved, outcome.deleted)
    }

    func modifyRecordsDetailed(
        saving: [CKRecord],
        deleting: [CKRecord.ID]
    ) async throws -> OwnPreviewModifyOutcome {
        // Preview records are written idempotently with `systemFields: nil`
        // (including upgraded crisp previews replacing degraded ones), so
        // `.allKeys` avoids CloudKit rejecting overwrites with
        // `serverRecordChanged`.
        let result = try await database.modifyRecords(
            saving: saving,
            deleting: deleting,
            savePolicy: .allKeys,
            atomically: false
        )
        var saved = Set<CKRecord.ID>()
        var saveErrors: [CKRecord.ID: any Error] = [:]
        for (id, outcome) in result.saveResults {
            switch outcome {
            case .success:
                saved.insert(id)
            case .failure(let error):
                saveErrors[id] = error
            }
        }
        var deleted = Set<CKRecord.ID>()
        var deleteErrors: [CKRecord.ID: any Error] = [:]
        for (id, outcome) in result.deleteResults {
            switch outcome {
            case .success:
                deleted.insert(id)
            case .failure(let error):
                if (error as? CKError)?.code == .unknownItem {
                    deleted.insert(id)
                } else {
                    deleteErrors[id] = error
                }
            }
        }
        return OwnPreviewModifyOutcome(
            saved: saved,
            deleted: deleted,
            saveErrors: saveErrors,
            deleteErrors: deleteErrors
        )
    }

    func fetchRecord(with id: CKRecord.ID) async throws -> CKRecord? {
        do {
            return try await database.record(for: id)
        } catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound || error.code == .userDeletedZone {
            return nil
        }
    }
}

/// Transfers encrypted `OwnPreviewAsset` records in `moments-own-previews`
/// outside `CKSyncEngine`.
///
/// `moments-own-previews` is explicitly excluded from `CKSyncEngine` fetches
/// so an iPhone never auto-downloads 50,000 previews. Instead:
/// - The Mac incrementally uploads missing `OwnPreviewAsset` records and
///   removes strays (`syncPreviews(desiredMediaIDs:sources:)`).
/// - The iPhone (or a Mac lacking the original file) fetches individual
///   previews on demand by deterministic keyed `CKRecord.ID` with in-flight
///   deduplication (`fetchPreview(mediaID:)`), caching them in
///   ``SharedPreviewFiles``.
actor OwnPreviewTransport {
    static let defaultUploadBatchSize = 20
    static let defaultDeleteBatchSize = 200

    let zoneID: CKRecordZone.ID
    private let nameKey: Data
    private let previews: SharedPreviewFiles
    private let backend: any OwnPreviewCloudBackend
    private let uploadBatchSize: Int
    private let deleteBatchSize: Int
    private let now: @Sendable () -> Date
    private let invalidatePreview: @Sendable (String) async -> Void

    /// Record names currently known to exist in `moments-own-previews`. Nil
    /// until the zone has been listed once.
    private var knownServerRecordNames: Set<String>?
    /// Cached `mediaID -> keyed recordName` map so routine passes over 50k
    /// photos avoid recomputing 50k HMAC-SHA256 digests every save.
    private var recordNameByMediaID: [String: String] = [:]
    /// Last desired set that completed a clean pass with zero remaining uploads,
    /// errors, or backoff so unchanged saves exit in O(1).
    private var lastCleanDesiredMediaIDs: Set<String>?
    private var lastCleanPrunedStrays = false
    private var zoneEnsured = false
    private var isSyncing = false
    private var queuedSync: (desiredMediaIDs: Set<String>, sources: [SharedPreviewProducer.Source], pruneStrays: Bool)?
    private var inFlightFetches: [String: Task<URL?, Never>] = [:]
    private var storageHold = SyncStorageHold()
    private var retryNotBefore: Date = .distantPast
    private var onQuotaExceeded: (@Sendable (any Error) -> Void)?

    var isStorageHeld: Bool {
        storageHold.holds(now: now())
    }

    var rateLimitRetryAt: Date? {
        now() < retryNotBefore ? retryNotBefore : nil
    }

    func setQuotaExceededHandler(_ handler: (@Sendable (any Error) -> Void)?) {
        onQuotaExceeded = handler
    }

    /// Releases a storage hold or rate-limit backoff when the person explicitly
    /// triggers Sync now.
    func tryNow() {
        storageHold.tryNow()
        retryNotBefore = .distantPast
        lastCleanDesiredMediaIDs = nil
        lastCleanPrunedStrays = false
    }

    init(
        database: CKDatabase,
        zoneID: CKRecordZone.ID,
        nameKey: Data,
        previews: SharedPreviewFiles,
        now: @escaping @Sendable () -> Date = { .now },
        invalidatePreview: (@Sendable (String) async -> Void)? = nil
    ) {
        self.zoneID = zoneID
        self.nameKey = nameKey
        self.previews = previews
        self.backend = CloudKitOwnPreviewBackend(database: database)
        self.uploadBatchSize = Self.defaultUploadBatchSize
        self.deleteBatchSize = Self.defaultDeleteBatchSize
        self.now = now
        self.invalidatePreview = invalidatePreview ?? { mediaID in
            await ThumbnailCache.shared.invalidatePreviews(for: [mediaID])
        }
    }

    init(
        backend: any OwnPreviewCloudBackend,
        zoneID: CKRecordZone.ID,
        nameKey: Data,
        previews: SharedPreviewFiles,
        uploadBatchSize: Int = OwnPreviewTransport.defaultUploadBatchSize,
        deleteBatchSize: Int = OwnPreviewTransport.defaultDeleteBatchSize,
        now: @escaping @Sendable () -> Date = { .now },
        invalidatePreview: (@Sendable (String) async -> Void)? = nil
    ) {
        self.zoneID = zoneID
        self.nameKey = nameKey
        self.previews = previews
        self.backend = backend
        self.uploadBatchSize = max(1, uploadBatchSize)
        self.deleteBatchSize = max(1, deleteBatchSize)
        self.now = now
        self.invalidatePreview = invalidatePreview ?? { mediaID in
            await ThumbnailCache.shared.invalidatePreviews(for: [mediaID])
        }
    }

    /// Deterministic keyed CloudKit record name for `mediaID` in
    /// `moments-own-previews`.
    nonisolated static func recordName(mediaID: String, key: Data) -> String {
        OwnZoneRecordName.make(type: .previewAsset, wireID: SharedPreview.recordID(mediaID: mediaID), key: key)
    }

    /// Clears the cached listing of server record names so the next
    /// `syncPreviews` re-reads `moments-own-previews` from CloudKit.
    func resetKnownServerState() {
        knownServerRecordNames = nil
        recordNameByMediaID.removeAll(keepingCapacity: false)
        lastCleanDesiredMediaIDs = nil
        lastCleanPrunedStrays = false
        zoneEnsured = false
    }

    /// Mac-side: uploads missing `OwnPreviewAsset` records for
    /// `desiredMediaIDs` and, when `pruneStrays` is true (the own zone has
    /// finished fetching and is up to date), removes stray records no longer in
    /// the own zone. Overlapping calls coalesce so only the latest desired set
    /// runs next.
    func syncPreviews(
        desiredMediaIDs: Set<String>,
        sources: [SharedPreviewProducer.Source],
        pruneStrays: Bool = true
    ) async {
        if isSyncing {
            queuedSync = (desiredMediaIDs, sources, pruneStrays)
            return
        }
        isSyncing = true
        defer { isSyncing = false }

        var currentDesired = desiredMediaIDs
        var currentSources = sources
        var currentPruneStrays = pruneStrays
        while true {
            await performSyncPass(
                desiredMediaIDs: currentDesired,
                sources: currentSources,
                pruneStrays: currentPruneStrays
            )
            guard let next = queuedSync else { break }
            queuedSync = nil
            currentDesired = next.desiredMediaIDs
            currentSources = next.sources
            currentPruneStrays = next.pruneStrays
        }
    }

    /// iPhone/Mac-side: fetches one preview on demand by keyed `CKRecord.ID`,
    /// deduplicating concurrent requests for the same `mediaID`, and writes it
    /// to ``SharedPreviewFiles``.
    func fetchPreview(mediaID: String) async -> URL? {
        guard !mediaID.isEmpty, !SharedPreview.isOnDemandMediaKey(mediaID) else { return nil }
        let existingURL = previews.url(mediaID: mediaID)
        if FileManager.default.fileExists(atPath: existingURL.path) {
            if SharedPreviewFiles.isNonEmptyFile(at: existingURL) {
                return existingURL
            }
            previews.remove(mediaID: mediaID)
        }
        if let existingTask = inFlightFetches[mediaID] {
            return await existingTask.value
        }

        let recordName = Self.recordName(mediaID: mediaID, key: nameKey)
        let recordID = CKRecord.ID(recordName: recordName, zoneID: zoneID)
        let backend = self.backend
        let previews = self.previews
        let invalidatePreview = self.invalidatePreview
        let task = Task<URL?, Never> {
            do {
                guard let ckRecord = try await backend.fetchRecord(with: recordID) else {
                    return nil
                }
                guard CloudKitRecordCoding.stringField("mediaID", in: ckRecord, type: .previewAsset, space: .ownPreviews) == mediaID else {
                    MomentsLog.notice(.sharing, "own-preview-media-mismatch")
                    return nil
                }
                var writtenURL: URL?
                let decoded = CloudKitRecordCoding.syncRecord(
                    from: ckRecord,
                    expectedSpace: .ownPreviews,
                    storeAsset: { assetURL, type, _ in
                        guard type == .previewAsset,
                              let data = try? Data(contentsOf: assetURL),
                              let stored = try? previews.write(data, mediaID: mediaID) else { return nil }
                        writtenURL = stored
                        return SyncAssetRef(
                            sha256: SharedPreview.sha256(data),
                            byteCount: data.count,
                            pixelWidth: 0,
                            pixelHeight: 0
                        )
                    }
                )
                guard decoded != nil, let writtenURL else { return nil }
                await invalidatePreview(mediaID)
                return writtenURL
            } catch {
                MomentsLog.error(.sharing, "own-preview-fetch-failed", error: error)
                return nil
            }
        }

        inFlightFetches[mediaID] = task
        let result = await task.value
        inFlightFetches.removeValue(forKey: mediaID)
        return result
    }

    // MARK: Private

    private func performSyncPass(
        desiredMediaIDs: Set<String>,
        sources: [SharedPreviewProducer.Source],
        pruneStrays: Bool
    ) async {
        if desiredMediaIDs.isEmpty && !pruneStrays {
            return
        }
        if now() < retryNotBefore {
            return
        }
        if knownServerRecordNames != nil,
           sources.isEmpty,
           lastCleanDesiredMediaIDs == desiredMediaIDs,
           (!pruneStrays || lastCleanPrunedStrays) {
            return
        }
        lastCleanDesiredMediaIDs = nil
        lastCleanPrunedStrays = false
        let serverNames: Set<String>
        if let cached = knownServerRecordNames {
            serverNames = cached
        } else {
            do {
                let listed = try await backend.listPresentRecordNames(in: zoneID)
                knownServerRecordNames = listed
                serverNames = listed
            } catch {
                handleCloudError(error, label: "own-preview-list-failed")
                return
            }
        }

        var desiredByRecordName: [String: String] = [:]
        desiredByRecordName.reserveCapacity(desiredMediaIDs.count)
        for mediaID in desiredMediaIDs {
            let name: String
            if let cached = recordNameByMediaID[mediaID] {
                name = cached
            } else {
                let computed = Self.recordName(mediaID: mediaID, key: nameKey)
                recordNameByMediaID[mediaID] = computed
                name = computed
            }
            desiredByRecordName[name] = mediaID
        }
        if recordNameByMediaID.count > desiredMediaIDs.count + 4_096 {
            recordNameByMediaID = recordNameByMediaID.filter { desiredMediaIDs.contains($0.key) }
        }

        var namesToUpload = desiredByRecordName.keys.filter { !serverNames.contains($0) }.sorted()
        let strayNames = serverNames.filter {
            desiredByRecordName[$0] == nil && !OnDemandCloudMediaKey.isOnDemandOwnRecordName($0)
        }.sorted()

        let degradedServerSources = sources.filter { source in
            let name = recordNameByMediaID[source.mediaID] ?? Self.recordName(mediaID: source.mediaID, key: nameKey)
            guard desiredByRecordName[name] != nil, serverNames.contains(name) else { return false }
            return SharedPreviewProducer.isDegradedPreviewFile(
                at: previews.url(mediaID: source.mediaID),
                originalWidth: source.pixelWidth,
                originalHeight: source.pixelHeight
            )
        }
        if !degradedServerSources.isEmpty {
            _ = await SharedPreviewProducer.produce(degradedServerSources, into: previews)
            for source in degradedServerSources {
                let url = previews.url(mediaID: source.mediaID)
                if !SharedPreviewProducer.isDegradedPreviewFile(
                    at: url,
                    originalWidth: source.pixelWidth,
                    originalHeight: source.pixelHeight
                ) {
                    let name = recordNameByMediaID[source.mediaID] ?? Self.recordName(mediaID: source.mediaID, key: nameKey)
                    namesToUpload.append(name)
                }
            }
            namesToUpload.sort()
        }

        var passClean = true
        if !namesToUpload.isEmpty {
            if storageHold.holds(now: now()) || now() < retryNotBefore {
                passClean = false
            } else {
                if !zoneEnsured {
                    do {
                        try await backend.ensureZone(zoneID)
                        zoneEnsured = true
                    } catch {
                        handleCloudError(error, label: "own-preview-zone-create-failed")
                        return
                    }
                }

                let uploadMediaIDs = Set(namesToUpload.compactMap { desiredByRecordName[$0] })
                let sourcesToProduce = sources.filter { source in
                    uploadMediaIDs.contains(source.mediaID)
                }
                if !sourcesToProduce.isEmpty {
                    _ = await SharedPreviewProducer.produce(sourcesToProduce, into: previews)
                }

                var recordsToUpload: [CKRecord] = []
                recordsToUpload.reserveCapacity(min(uploadBatchSize, namesToUpload.count))

                for name in namesToUpload {
                    if Task.isCancelled { return }
                    if storageHold.holds(now: now()) || now() < retryNotBefore {
                        passClean = false
                        break
                    }
                    guard let mediaID = desiredByRecordName[name] else { continue }
                    let fileURL = previews.url(mediaID: mediaID)
                    guard SharedPreviewFiles.isNonEmptyFile(at: fileURL),
                          let data = try? Data(contentsOf: fileURL) else {
                        passClean = false
                        continue
                    }
                    let asset = SyncAssetRef(
                        sha256: SharedPreview.sha256(data),
                        byteCount: data.count,
                        pixelWidth: 0,
                        pixelHeight: 0
                    )
                    var syncRecord = SharedPreview.record(mediaID: mediaID, asset: asset, updatedAt: Date(timeIntervalSince1970: 0))
                    syncRecord.fields[SyncSchema.idField] = .string(syncRecord.id)
                    let stamped = SyncFormat.stamped(syncRecord, format: SyncFormat.current)
                    guard let ckRecord = CloudKitRecordCoding.ckRecord(
                        from: stamped,
                        space: .ownPreviews,
                        recordName: name,
                        zoneID: zoneID,
                        systemFields: nil,
                        assetFile: { _ in fileURL }
                    ) else {
                        passClean = false
                        continue
                    }
                    recordsToUpload.append(ckRecord)
                    if recordsToUpload.count >= uploadBatchSize {
                        let outcome = await uploadBatch(recordsToUpload)
                        recordsToUpload.removeAll(keepingCapacity: true)
                        if outcome.hadErrors { passClean = false }
                        if !outcome.shouldContinue { break }
                    }
                }
                if !recordsToUpload.isEmpty {
                    if storageHold.holds(now: now()) || now() < retryNotBefore {
                        passClean = false
                    } else {
                        let outcome = await uploadBatch(recordsToUpload)
                        if outcome.hadErrors || !outcome.shouldContinue {
                            passClean = false
                        }
                    }
                }
            }
        }

        if pruneStrays, !strayNames.isEmpty {
            if now() < retryNotBefore {
                passClean = false
            } else {
                for start in stride(from: 0, to: strayNames.count, by: deleteBatchSize) {
                    if Task.isCancelled || queuedSync != nil || now() < retryNotBefore { return }
                    let slice = strayNames[start..<min(start + deleteBatchSize, strayNames.count)]
                    let ids = slice.map { CKRecord.ID(recordName: $0, zoneID: zoneID) }
                    do {
                        let result = try await backend.modifyRecordsDetailed(saving: [], deleting: ids)
                        for id in result.deleted {
                            knownServerRecordNames?.remove(id.recordName)
                        }
                        if !result.deleteErrors.isEmpty {
                            passClean = false
                            if handleRecordErrors(Array(result.deleteErrors.values), label: "own-preview-delete-record-failed") {
                                return
                            }
                        }
                    } catch {
                        passClean = false
                        if handleCloudError(error, label: "own-preview-delete-failed", count: ids.count) {
                            return
                        }
                    }
                }
            }
        }

        if passClean,
           let confirmedServerNames = knownServerRecordNames,
           !storageHold.holds(now: now()),
           !(now() < retryNotBefore),
           namesToUpload.allSatisfy({ confirmedServerNames.contains($0) }) {
            lastCleanDesiredMediaIDs = desiredMediaIDs
            lastCleanPrunedStrays = pruneStrays || strayNames.isEmpty
        }
    }

    private struct UploadBatchOutcome {
        let shouldContinue: Bool
        let hadErrors: Bool
    }

    private func uploadBatch(_ records: [CKRecord]) async -> UploadBatchOutcome {
        do {
            let result = try await backend.modifyRecordsDetailed(saving: records, deleting: [])
            for id in result.saved {
                knownServerRecordNames?.insert(id.recordName)
            }
            for id in result.saveErrors.keys {
                knownServerRecordNames?.remove(id.recordName)
            }
            if !result.saveErrors.isEmpty {
                let halted = handleRecordErrors(Array(result.saveErrors.values), label: "own-preview-upload-record-failed")
                return UploadBatchOutcome(shouldContinue: !halted, hadErrors: true)
            }
            if !result.saved.isEmpty {
                storageHold.saved()
            }
            let incomplete = result.saved.count < records.count
            return UploadBatchOutcome(shouldContinue: true, hadErrors: incomplete)
        } catch {
            for record in records {
                knownServerRecordNames?.remove(record.recordID.recordName)
            }
            let halted = handleCloudError(error, label: "own-preview-upload-failed", count: records.count)
            return UploadBatchOutcome(shouldContinue: !halted, hadErrors: true)
        }
    }

    /// Processes per-record failures returned inside `modifyRecords`. Returns
    /// true when the pass should stop immediately (storage full, rate-limited,
    /// or zone gone).
    @discardableResult
    private func handleRecordErrors(_ errors: [any Error], label: StaticString) -> Bool {
        var halted = false
        for error in errors {
            if handleCloudError(error, label: label, count: errors.count) {
                halted = true
                break
            }
        }
        return halted
    }

    /// Surfaces quota, rate-limit, zone-deleted, and other CloudKit errors.
    /// Returns true when remaining batches in this pass should stop.
    @discardableResult
    private func handleCloudError(_ error: any Error, label: StaticString, count: Int = 0) -> Bool {
        if let quotaError = Self.extractError(matching: { $0.code == .quotaExceeded }, from: error) {
            storageHold.refused(now: now())
            MomentsLog.error(.sharing, "own-preview-quota-exceeded", error: quotaError, count: count)
            onQuotaExceeded?(quotaError)
            return true
        }
        if let retryError = Self.extractError(
            matching: { $0.code == .requestRateLimited || $0.code == .zoneBusy || $0.code == .serviceUnavailable },
            from: error
        ) {
            let delay = min(max(retryError.retryAfterSeconds ?? 5, 1), 300)
            let until = now().addingTimeInterval(delay)
            if retryNotBefore < until { retryNotBefore = until }
            MomentsLog.error(.sharing, label, error: retryError, count: count)
            return true
        }
        if ZoneDirectRead.failure(of: error) == .zoneGone {
            resetKnownServerState()
            MomentsLog.notice(.sharing, "own-preview-zone-gone")
            return true
        }
        MomentsLog.error(.sharing, label, error: error, count: count)
        return false
    }

    private static func extractError(matching predicate: (CKError) -> Bool, from error: any Error) -> CKError? {
        guard let ckError = error as? CKError else { return nil }
        if predicate(ckError) { return ckError }
        if ckError.code == .partialFailure, let inner = ckError.partialErrorsByItemID?.values {
            for item in inner {
                if let nested = extractError(matching: predicate, from: item) {
                    return nested
                }
            }
        }
        return nil
    }
}
