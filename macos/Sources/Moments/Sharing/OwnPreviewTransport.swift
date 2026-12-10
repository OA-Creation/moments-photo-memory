// high-risk: sharing: uploads and fetches encrypted own-zone photo previews on demand
import CloudKit
import Foundation
import MomentsCore

/// Abstraction over CloudKit operations used by ``OwnPreviewTransport`` so
/// unit tests can verify incremental uploads, stray cleanup, and deduplicated
/// on-demand fetches without touching iCloud.
protocol OwnPreviewCloudBackend: Sendable {
    func ensureZone(_ zoneID: CKRecordZone.ID) async throws
    func listPresentRecordNames(in zoneID: CKRecordZone.ID) async throws -> Set<String>
    func modifyRecords(saving: [CKRecord], deleting: [CKRecord.ID]) async throws -> (saved: Set<CKRecord.ID>, deleted: Set<CKRecord.ID>)
    func fetchRecord(with id: CKRecord.ID) async throws -> CKRecord?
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
        let result = try await database.modifyRecords(
            saving: saving,
            deleting: deleting,
            savePolicy: .changedKeys,
            atomically: false
        )
        var saved = Set<CKRecord.ID>()
        for (id, outcome) in result.saveResults {
            if case .success = outcome {
                saved.insert(id)
            }
        }
        var deleted = Set<CKRecord.ID>()
        for (id, outcome) in result.deleteResults {
            switch outcome {
            case .success:
                deleted.insert(id)
            case .failure(let error):
                if (error as? CKError)?.code == .unknownItem {
                    deleted.insert(id)
                }
            }
        }
        return (saved, deleted)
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

    /// Record names currently known to exist in `moments-own-previews`. Nil
    /// until the zone has been listed once.
    private var knownServerRecordNames: Set<String>?
    private var zoneEnsured = false
    private var isSyncing = false
    private var queuedSync: (desiredMediaIDs: Set<String>, sources: [SharedPreviewProducer.Source], pruneStrays: Bool)?
    private var inFlightFetches: [String: Task<URL?, Never>] = [:]

    init(database: CKDatabase, zoneID: CKRecordZone.ID, nameKey: Data, previews: SharedPreviewFiles) {
        self.zoneID = zoneID
        self.nameKey = nameKey
        self.previews = previews
        self.backend = CloudKitOwnPreviewBackend(database: database)
        self.uploadBatchSize = Self.defaultUploadBatchSize
        self.deleteBatchSize = Self.defaultDeleteBatchSize
    }

    init(
        backend: any OwnPreviewCloudBackend,
        zoneID: CKRecordZone.ID,
        nameKey: Data,
        previews: SharedPreviewFiles,
        uploadBatchSize: Int = OwnPreviewTransport.defaultUploadBatchSize,
        deleteBatchSize: Int = OwnPreviewTransport.defaultDeleteBatchSize
    ) {
        self.zoneID = zoneID
        self.nameKey = nameKey
        self.previews = previews
        self.backend = backend
        self.uploadBatchSize = max(1, uploadBatchSize)
        self.deleteBatchSize = max(1, deleteBatchSize)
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
        guard !mediaID.isEmpty else { return nil }
        let existingURL = previews.url(mediaID: mediaID)
        if FileManager.default.fileExists(atPath: existingURL.path) {
            return existingURL
        }
        if let existingTask = inFlightFetches[mediaID] {
            return await existingTask.value
        }

        let recordName = Self.recordName(mediaID: mediaID, key: nameKey)
        let recordID = CKRecord.ID(recordName: recordName, zoneID: zoneID)
        let backend = self.backend
        let previews = self.previews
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
                guard decoded != nil else { return nil }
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
        let serverNames: Set<String>
        if let cached = knownServerRecordNames {
            serverNames = cached
        } else {
            do {
                let listed = try await backend.listPresentRecordNames(in: zoneID)
                knownServerRecordNames = listed
                serverNames = listed
            } catch {
                MomentsLog.error(.sharing, "own-preview-list-failed", error: error)
                return
            }
        }

        var desiredByRecordName: [String: String] = [:]
        desiredByRecordName.reserveCapacity(desiredMediaIDs.count)
        for mediaID in desiredMediaIDs {
            desiredByRecordName[Self.recordName(mediaID: mediaID, key: nameKey)] = mediaID
        }

        var namesToUpload = desiredByRecordName.keys.filter { !serverNames.contains($0) }.sorted()
        let strayNames = serverNames.filter { desiredByRecordName[$0] == nil }.sorted()

        let degradedServerSources = sources.filter { source in
            let name = Self.recordName(mediaID: source.mediaID, key: nameKey)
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
                    namesToUpload.append(Self.recordName(mediaID: source.mediaID, key: nameKey))
                }
            }
            namesToUpload.sort()
        }

        if !namesToUpload.isEmpty {
            if !zoneEnsured {
                do {
                    try await backend.ensureZone(zoneID)
                    zoneEnsured = true
                } catch {
                    MomentsLog.error(.sharing, "own-preview-zone-create-failed", error: error)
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
                guard let mediaID = desiredByRecordName[name] else { continue }
                let fileURL = previews.url(mediaID: mediaID)
                guard FileManager.default.fileExists(atPath: fileURL.path),
                      let data = try? Data(contentsOf: fileURL) else { continue }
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
                ) else { continue }
                recordsToUpload.append(ckRecord)
                if recordsToUpload.count >= uploadBatchSize {
                    await uploadBatch(recordsToUpload)
                    recordsToUpload.removeAll(keepingCapacity: true)
                }
            }
            if !recordsToUpload.isEmpty {
                await uploadBatch(recordsToUpload)
            }
        }

        if pruneStrays, !strayNames.isEmpty {
            for start in stride(from: 0, to: strayNames.count, by: deleteBatchSize) {
                if Task.isCancelled { return }
                let slice = strayNames[start..<min(start + deleteBatchSize, strayNames.count)]
                let ids = slice.map { CKRecord.ID(recordName: $0, zoneID: zoneID) }
                do {
                    let result = try await backend.modifyRecords(saving: [], deleting: ids)
                    for id in result.deleted {
                        knownServerRecordNames?.remove(id.recordName)
                    }
                } catch {
                    MomentsLog.error(.sharing, "own-preview-delete-failed", error: error, count: ids.count)
                }
            }
        }
    }

    private func uploadBatch(_ records: [CKRecord]) async {
        do {
            let result = try await backend.modifyRecords(saving: records, deleting: [])
            for id in result.saved {
                knownServerRecordNames?.insert(id.recordName)
            }
        } catch {
            MomentsLog.error(.sharing, "own-preview-upload-failed", error: error, count: records.count)
        }
    }
}
