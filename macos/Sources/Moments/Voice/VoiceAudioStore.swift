// high-risk: voice: persists user-recorded voice memory audio in VoiceMemories/Own and enforces pinned LRU cache eviction
import AVFoundation
import CloudKit
import Foundation
import MomentsCore
import os

/// Targeted single-record CloudKit fetch backend for on-demand voice audio
/// re-downloads (`CKFetchRecordsOperation` with `desiredKeys = ["audio"]`),
/// enabling headless unit tests without touching iCloud.
protocol VoiceAudioCloudBackend: Sendable {
    func fetchVoiceAudioRecord(with id: CKRecord.ID, desiredKeys: [CKRecord.FieldKey]) async throws -> CKRecord?
}

/// Live CloudKit backend fetching only the `audio` `CKAsset` field of one
/// `VoiceMemory` / `OwnVoiceMemory` record on demand.
struct CloudKitVoiceAudioBackend: VoiceAudioCloudBackend {
    let database: CKDatabase

    func fetchVoiceAudioRecord(with id: CKRecord.ID, desiredKeys: [CKRecord.FieldKey]) async throws -> CKRecord? {
        struct FetchBox {
            var record: CKRecord?
            var error: (any Error)?
        }
        let box = OSAllocatedUnfairLock(initialState: FetchBox())
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CKRecord?, any Error>) in
            let operation = CKFetchRecordsOperation(recordIDs: [id])
            operation.desiredKeys = desiredKeys
            operation.qualityOfService = .userInitiated
            operation.perRecordResultBlock = { fetchedID, result in
                guard fetchedID == id else { return }
                switch result {
                case .success(let record): box.withLock { $0.record = record }
                case .failure(let error): box.withLock { $0.error = error }
                }
            }
            operation.fetchRecordsResultBlock = { result in
                let snapshot = box.withLock { $0 }
                if let record = snapshot.record {
                    continuation.resume(returning: record)
                    return
                }
                if let itemError = snapshot.error {
                    if Self.isNotFound(itemError) { continuation.resume(returning: nil) }
                    else { continuation.resume(throwing: itemError) }
                    return
                }
                switch result {
                case .success: continuation.resume(returning: nil)
                case .failure(let error):
                    if Self.isNotFound(error) { continuation.resume(returning: nil) }
                    else { continuation.resume(throwing: error) }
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

enum VoiceAudioStoreError: Error, Equatable, Sendable {
    case featureDisabled, invalidVoiceID, missingSourceFile, corruptAudioHeader
    case validationFailed(VoiceMemoryRules.PayloadValidationError)
    case sha256Mismatch(expected: String, actual: String)
}

struct StoredVoiceAudio: Equatable, Sendable {
    let voiceID: String, bucket: VoiceCachePolicy.StorageBucket, fileURL: URL, byteCount: Int, sha256: String
}

/// Two-zone local `.m4a` store (`VoiceMemories/Own/` vs `VoiceMemories/Cache/`) shared by Mac and iPhone.
actor VoiceAudioStore {
    struct EvictionContext: Sendable {
        let confirmedUploadedIDs: Set<String>, pendingUploadIDs: Set<String>, ownZoneSyncEnabled: Bool, extraPinnedIDs: Set<String>
        init(confirmedUploadedIDs: Set<String> = [], pendingUploadIDs: Set<String> = [], ownZoneSyncEnabled: Bool = false, extraPinnedIDs: Set<String> = []) {
            self.confirmedUploadedIDs = confirmedUploadedIDs; self.pendingUploadIDs = pendingUploadIDs
            self.ownZoneSyncEnabled = ownZoneSyncEnabled; self.extraPinnedIDs = extraPinnedIDs
        }
    }

    static let shared = VoiceAudioStore()

    nonisolated static let audioAssetFieldKey: CKRecord.FieldKey = "audio"

    static var currentPlatform: VoiceCachePolicy.Platform {
        #if os(iOS)
        return .iOS
        #else
        return .macOS
        #endif
    }

    nonisolated static func defaultStoreFolderURL() -> URL {
        TestDataIsolationGuard.isTestProcess
            ? TestDataIsolationGuard.testTempURL("MomentsTestVoiceMemories")
            : MomentsPersistence.defaultStoreFolder()
    }

    nonisolated static func rootFolder(in storeFolder: URL) -> URL {
        storeFolder.appendingPathComponent(VoiceCachePolicy.rootFolderName, isDirectory: true)
    }

    private static let allowedM4ABrands: Set<String> = ["M4A ", "M4B ", "mp42", "isom", "iso2", "mp41", "qt  "]
    let rootFolder: URL
    let platform: VoiceCachePolicy.Platform
    private var isEnabled: @Sendable () -> Bool
    private var activePinnedVoiceIDs: Set<String> = []
    private var voiceIDByFileName: [String: String] = [:]
    private var ownBackend: (any VoiceAudioCloudBackend)?
    private var ownZoneID: CKRecordZone.ID?
    private var ownNameKey: Data?
    private var sharedBackend: (any VoiceAudioCloudBackend)?
    private var sharedZoneID: CKRecordZone.ID?
    private var guestZones: [GuestVoiceZone] = []
    private var inFlightFetches: [String: Task<URL?, Never>] = [:]
    private var configGeneration: UInt64 = 0

    init(storeFolder: URL? = nil, platform: VoiceCachePolicy.Platform = currentPlatform, isEnabled: @escaping @Sendable () -> Bool = { VoiceMemoriesFlag.isEnabled }) {
        let base = storeFolder ?? Self.defaultStoreFolderURL()
        let voiceRoot = Self.rootFolder(in: base)
        TestDataIsolationGuard.assertSafeFileURL(voiceRoot, purpose: "VoiceAudioStore")
        self.rootFolder = voiceRoot; self.platform = platform; self.isEnabled = isEnabled
    }

    /// The zone of one more person shared with, and the database it is in.
    struct GuestVoiceZone: Sendable {
        let backend: any VoiceAudioCloudBackend, zoneID: CKRecordZone.ID
    }

    /// Configures live or test CloudKit backends for on-demand re-fetch of
    /// evicted voice audio (`moments-own` and/or `moments-shared`, and the
    /// zones of more people, which are asked last).
    func configure(
        ownBackend: (any VoiceAudioCloudBackend)? = nil,
        ownZoneID: CKRecordZone.ID? = nil,
        ownNameKey: Data? = nil,
        sharedBackend: (any VoiceAudioCloudBackend)? = nil,
        sharedZoneID: CKRecordZone.ID? = nil,
        guestZones: [GuestVoiceZone] = [],
        isEnabled: (@Sendable () -> Bool)? = nil
    ) {
        configGeneration &+= 1
        let pending = Array(inFlightFetches.values)
        inFlightFetches.removeAll(keepingCapacity: false)
        for task in pending { task.cancel() }
        self.ownBackend = ownBackend
        self.ownZoneID = ownZoneID
        self.ownNameKey = ownNameKey
        self.sharedBackend = sharedBackend
        self.sharedZoneID = sharedZoneID
        self.guestZones = guestZones
        if let isEnabled { self.isEnabled = isEnabled }
    }

    private static func normalizedVoiceID(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func folderURL(for bucket: VoiceCachePolicy.StorageBucket) -> URL { rootFolder.appendingPathComponent(bucket.folderName, isDirectory: true) }
    func fileURL(for voiceID: String, bucket: VoiceCachePolicy.StorageBucket) -> URL {
        folderURL(for: bucket).appendingPathComponent(VoiceCachePolicy.fileName(for: Self.normalizedVoiceID(voiceID) ?? voiceID), isDirectory: false)
    }

    func existingAudio(for voiceID: String) -> (url: URL, bucket: VoiceCachePolicy.StorageBucket)? {
        guard isEnabled(), let trimmed = Self.normalizedVoiceID(voiceID) else { return nil }
        let fileName = VoiceCachePolicy.fileName(for: trimmed)
        voiceIDByFileName[fileName] = trimmed
        for bucket in [VoiceCachePolicy.StorageBucket.own, .cache] {
            let candidate = folderURL(for: bucket).appendingPathComponent(fileName, isDirectory: false)
            if FileManager.default.fileExists(atPath: candidate.path) { return (candidate, bucket) }
        }
        return nil
    }

    func storeAudio(
        from sourceURL: URL, voiceID: String, bucket: VoiceCachePolicy.StorageBucket,
        durationSeconds: Double, expectedSHA256: String? = nil, codecRaw: String = VoiceMemoryRules.defaultCodecRaw
    ) throws -> StoredVoiceAudio {
        guard isEnabled() else { throw VoiceAudioStoreError.featureDisabled }
        let stored = try Self.storeSyncedAudio(
            from: sourceURL, voiceID: voiceID, bucket: bucket,
            durationSeconds: durationSeconds, expectedSHA256: expectedSHA256,
            codecRaw: codecRaw, in: rootFolder, platform: platform
        )
        voiceIDByFileName[VoiceCachePolicy.fileName(for: stored.voiceID)] = stored.voiceID
        return stored
    }

    /// Verifies size, M4A box structure, and SHA-256. Deletes corrupt `Cache/` files; never silently deletes `Own/`.
    func verifyStoredAudio(voiceID: String, expectedSHA256: String) -> URL? {
        guard isEnabled(), let trimmedID = Self.normalizedVoiceID(voiceID), let found = existingAudio(for: trimmedID) else { return nil }
        guard let data = try? Data(contentsOf: found.url, options: [.mappedIfSafe]),
              VoiceMemoryRules.isValidByteCount(data.count), Self.isValidM4AContainer(data),
              VoiceMemoryRules.sha256Hex(of: data) == expectedSHA256.lowercased() else {
            MomentsLog.error(.sharing, "voiceAudioVerifyFailed", id: trimmedID)
            if found.bucket == .cache { try? FileManager.default.removeItem(at: found.url) }
            return nil
        }
        return found.url
    }

    func touchAccessDate(for voiceID: String, now: Date = Date()) {
        guard let found = existingAudio(for: voiceID) else { return }
        try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: found.url.path)
    }

    func removeAudio(voiceID: String, bucket: VoiceCachePolicy.StorageBucket? = nil) {
        guard isEnabled(), let trimmed = Self.normalizedVoiceID(voiceID) else { return }
        TestDataIsolationGuard.assertSafeFileURL(rootFolder, purpose: "VoiceAudioStore.remove")
        for target in bucket.map({ [$0] }) ?? [VoiceCachePolicy.StorageBucket.own, .cache] {
            let url = fileURL(for: trimmed, bucket: target)
            if FileManager.default.fileExists(atPath: url.path) { try? FileManager.default.removeItem(at: url) }
        }
    }

    func pin(voiceID: String) { if let trimmed = Self.normalizedVoiceID(voiceID) { activePinnedVoiceIDs.insert(trimmed) } }
    func unpin(voiceID: String) { if let trimmed = Self.normalizedVoiceID(voiceID) { activePinnedVoiceIDs.remove(trimmed) } }

    /// Fetches an evicted `.m4a` on demand with a single targeted
    /// `CKFetchRecordsOperation(desiredKeys: ["audio"])`, verifies M4A structure,
    /// 2 MB byte limit, and `expectedSHA256`, and atomically writes to `Cache/`.
    /// Returns `nil` when the feature flag is off, offline, missing, or mismatched.
    func fetchAudioOnDemand(voiceID: String, expectedSHA256: String, isOwn: Bool) async -> URL? {
        guard isEnabled(), let trimmedID = Self.normalizedVoiceID(voiceID) else { return nil }
        let expectedLower = expectedSHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard VoiceMemoryRules.isValidSHA256Hex(expectedLower) else { return nil }
        if let localURL = verifyStoredAudio(voiceID: trimmedID, expectedSHA256: expectedLower) {
            touchAccessDate(for: trimmedID)
            return localURL
        }
        var targets: [(backend: any VoiceAudioCloudBackend, recordID: CKRecord.ID)] = []
        if isOwn, let ownBackend, let ownZoneID, let ownNameKey {
            let ownName = OwnZoneRecordName.make(type: .voiceMemory, wireID: trimmedID, key: ownNameKey)
            targets.append((ownBackend, CKRecord.ID(recordName: ownName, zoneID: ownZoneID)))
        }
        let sharedName = SyncRecordName.make(type: .voiceMemory, id: trimmedID)
        if let sharedBackend, let sharedZoneID {
            targets.append((sharedBackend, CKRecord.ID(recordName: sharedName, zoneID: sharedZoneID)))
        }
        for zone in guestZones {
            targets.append((zone.backend, CKRecord.ID(recordName: sharedName, zoneID: zone.zoneID)))
        }
        guard !targets.isEmpty else { return nil }
        if let existing = inFlightFetches[trimmedID] {
            return await existing.value
        }
        let generation = configGeneration
        let task = Task<URL?, Never> {
            for target in targets {
                if Task.isCancelled { return nil }
                do {
                    guard let record = try await target.backend.fetchVoiceAudioRecord(
                        with: target.recordID,
                        desiredKeys: [Self.audioAssetFieldKey]
                    ),
                          !Task.isCancelled,
                          let asset = record[Self.audioAssetFieldKey] as? CKAsset,
                          let assetURL = asset.fileURL else {
                        continue
                    }
                    return try await self.commitFetchedAudioIfCurrent(
                        from: assetURL,
                        voiceID: trimmedID,
                        expectedSHA256: expectedLower,
                        generation: generation
                    )
                } catch let error as VoiceAudioStoreError {
                    MomentsLog.error(.sharing, "voiceAudioOnDemandRejected", error: error)
                    return nil
                } catch {
                    MomentsLog.error(.sharing, "voiceAudioOnDemandFailed", error: error)
                }
            }
            return nil
        }
        inFlightFetches[trimmedID] = task
        let result = await task.value
        if configGeneration == generation {
            inFlightFetches.removeValue(forKey: trimmedID)
        }
        return result
    }

    private func commitFetchedAudioIfCurrent(
        from assetURL: URL,
        voiceID: String,
        expectedSHA256: String,
        generation: UInt64
    ) throws -> URL? {
        guard !Task.isCancelled, configGeneration == generation, isEnabled() else { return nil }
        let stored = try Self.storeSyncedAudio(
            from: assetURL,
            voiceID: voiceID,
            bucket: .cache,
            expectedSHA256: expectedSHA256,
            in: rootFolder,
            platform: platform
        )
        voiceIDByFileName[VoiceCachePolicy.fileName(for: voiceID)] = voiceID
        touchAccessDate(for: voiceID)
        return stored.fileURL
    }

    // MARK: - Synchronous Helpers for Sync Engine, Leave Cleanup & Ghost Eviction

    nonisolated static func existingAudioFileURL(
        for voiceID: String,
        in rootFolder: URL
    ) -> (url: URL, bucket: VoiceCachePolicy.StorageBucket)? {
        let trimmed = voiceID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let fileName = VoiceCachePolicy.fileName(for: trimmed)
        for bucket in [VoiceCachePolicy.StorageBucket.own, .cache] {
            let candidate = rootFolder
                .appendingPathComponent(bucket.folderName, isDirectory: true)
                .appendingPathComponent(fileName, isDirectory: false)
            if FileManager.default.fileExists(atPath: candidate.path) {
                return (candidate, bucket)
            }
        }
        return nil
    }

    @discardableResult
    nonisolated static func storeSyncedAudio(
        from sourceURL: URL, voiceID: String, bucket: VoiceCachePolicy.StorageBucket,
        durationSeconds: Double? = nil, expectedSHA256: String? = nil,
        codecRaw: String = VoiceMemoryRules.defaultCodecRaw,
        in rootFolder: URL, platform: VoiceCachePolicy.Platform = currentPlatform
    ) throws -> StoredVoiceAudio {
        let trimmedID = voiceID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { throw VoiceAudioStoreError.invalidVoiceID }
        TestDataIsolationGuard.assertSafeFileURL(rootFolder, purpose: "VoiceAudioStore.storeSynced")
        let fm = FileManager.default, resolvedSource = sourceURL.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolvedSource.path, isDirectory: &isDir), !isDir.boolValue else { throw VoiceAudioStoreError.missingSourceFile }
        if let size = (try? resolvedSource.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > VoiceMemoryRules.maximumByteCount {
            throw VoiceAudioStoreError.validationFailed(.exceedsByteLimit(actual: size, limit: VoiceMemoryRules.maximumByteCount))
        }
        let data = try Data(contentsOf: resolvedSource, options: [.mappedIfSafe])
        if let durationSeconds {
            if let error = VoiceMemoryRules.validatePayload(durationSeconds: durationSeconds, byteCount: data.count, codecRaw: codecRaw) {
                throw VoiceAudioStoreError.validationFailed(error)
            }
        } else if data.isEmpty {
            throw VoiceAudioStoreError.validationFailed(.emptyPayload)
        } else if data.count > VoiceMemoryRules.maximumByteCount {
            throw VoiceAudioStoreError.validationFailed(.exceedsByteLimit(actual: data.count, limit: VoiceMemoryRules.maximumByteCount))
        }
        guard isValidM4AContainer(data), let audioFile = try? AVAudioFile(forReading: resolvedSource), audioFile.length > 0 else {
            throw VoiceAudioStoreError.corruptAudioHeader
        }
        let actualSHA = VoiceMemoryRules.sha256Hex(of: data)
        if let expectedSHA256, actualSHA != expectedSHA256.lowercased() {
            throw VoiceAudioStoreError.sha256Mismatch(expected: expectedSHA256.lowercased(), actual: actualSHA)
        }
        let directory = rootFolder.appendingPathComponent(bucket.folderName, isDirectory: true)
        let destination = directory.appendingPathComponent(VoiceCachePolicy.fileName(for: trimmedID), isDirectory: false)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        applyBackupExclusion(to: directory, bucket: bucket, platform: platform)
        try data.write(to: destination, options: [.atomic])
        applyBackupExclusion(to: destination, bucket: bucket, platform: platform)
        return StoredVoiceAudio(voiceID: trimmedID, bucket: bucket, fileURL: destination, byteCount: data.count, sha256: actualSHA)
    }

    nonisolated static func removeAudioFiles(
        voiceIDs: some Sequence<String>,
        bucket: VoiceCachePolicy.StorageBucket? = nil,
        in rootFolder: URL
    ) {
        TestDataIsolationGuard.assertSafeFileURL(rootFolder, purpose: "VoiceAudioStore.removeFiles")
        let fm = FileManager.default
        let buckets = bucket.map { [$0] } ?? [VoiceCachePolicy.StorageBucket.own, .cache]
        for rawID in voiceIDs {
            let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let fileName = VoiceCachePolicy.fileName(for: trimmed)
            for target in buckets {
                let url = rootFolder
                    .appendingPathComponent(target.folderName, isDirectory: true)
                    .appendingPathComponent(fileName, isDirectory: false)
                if fm.fileExists(atPath: url.path) {
                    try? fm.removeItem(at: url)
                }
            }
        }
    }

    func enforceBudget(_ budget: MediaCacheBudget, context: EvictionContext = EvictionContext(), maxBytesOverride: Int64? = nil) -> MediaCacheBudget.EvictionPlan {
        guard isEnabled() else { return .init(evictedIDs: [], reclaimedBytes: 0, remainingBytes: 0, initialBytes: 0) }
        TestDataIsolationGuard.assertSafeFileURL(rootFolder, purpose: "VoiceAudioStore.evict")
        let confirmedFiles = Set(context.confirmedUploadedIDs.compactMap(Self.normalizedVoiceID).map(VoiceCachePolicy.fileName(for:)))
        let pendingFiles = Set(context.pendingUploadIDs.compactMap(Self.normalizedVoiceID).map(VoiceCachePolicy.fileName(for:)))
        let pinnedFiles = Set(activePinnedVoiceIDs.union(context.extraPinnedIDs).compactMap(Self.normalizedVoiceID).map(VoiceCachePolicy.fileName(for:)))
        var entries: [VoiceCachePolicy.Entry] = [], urlByEntryID: [String: URL] = [:]
        for bucket in [VoiceCachePolicy.StorageBucket.own, .cache] {
            guard let urls = try? FileManager.default.contentsOfDirectory(
                at: folderURL(for: bucket), includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey], options: [.skipsHiddenFiles]
            ) else { continue }
            for url in urls where url.pathExtension.lowercased() == VoiceMemoryRules.fileExtension {
                let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey])
                guard values?.isRegularFile == true else { continue }
                let fileName = url.lastPathComponent, entryID = "\(bucket.rawValue)/\(fileName)"
                urlByEntryID[entryID] = url
                entries.append(.init(
                    voiceID: entryID, bucket: bucket, byteCount: Int64(values?.fileSize ?? 0),
                    lastAccessedAt: values?.contentModificationDate ?? Date.distantPast,
                    isConfirmedUploaded: confirmedFiles.contains(fileName), hasPendingUpload: pendingFiles.contains(fileName), isActive: pinnedFiles.contains(fileName)
                ))
            }
        }
        let plan = maxBytesOverride.map { VoiceCachePolicy.evictionPlan(entries: entries, maxBytes: $0, platform: platform, ownZoneSyncEnabled: context.ownZoneSyncEnabled) }
            ?? VoiceCachePolicy.evictionPlan(entries: entries, budget: budget, platform: platform, ownZoneSyncEnabled: context.ownZoneSyncEnabled)
        for entryID in plan.evictedIDs { if let url = urlByEntryID[entryID] { try? FileManager.default.removeItem(at: url) } }
        let mappedIDs = plan.evictedIDs.map { voiceIDByFileName[String($0.split(separator: "/").last ?? "")] ?? String($0.split(separator: "/").last ?? "") }
        return .init(evictedIDs: mappedIDs, reclaimedBytes: plan.reclaimedBytes, remainingBytes: plan.remainingBytes, initialBytes: plan.initialBytes)
    }

    /// Walks top-level ISO-BMFF boxes end-to-end: requires leading `ftyp` with an allowed audio/MP4 brand,
    /// exact EOF alignment (rejects truncated boxes & trailing garbage), `moov`, and non-empty `mdat`.
    static func isValidM4AContainer(_ data: Data) -> Bool {
        let start = data.startIndex, end = data.endIndex
        guard end - start >= 16 else { return false }
        var offset = start, isFirstBox = true, hasMoov = false, hasNonEmptyMdat = false
        while offset < end {
            let remaining = end - offset
            guard remaining >= 8 else { return false }
            let rawSize = readUInt32BE(data, at: offset), boxType = String(decoding: data[offset + 4 ..< offset + 8], as: UTF8.self)
            let boxSize: Int, headerSize: Int
            if rawSize == 1 {
                guard remaining >= 16 else { return false }
                let extSize = readUInt64BE(data, at: offset + 8)
                guard extSize >= 16, extSize <= UInt64(remaining) else { return false }
                boxSize = Int(extSize); headerSize = 16
            } else {
                guard rawSize >= 8, Int(rawSize) <= remaining else { return false }
                boxSize = Int(rawSize); headerSize = 8
            }
            if isFirstBox {
                guard boxType == "ftyp", boxSize >= headerSize + 8 else { return false }
                let brand = String(decoding: data[offset + headerSize ..< offset + headerSize + 4], as: UTF8.self)
                guard allowedM4ABrands.contains(brand) else { return false }
                isFirstBox = false
            } else if boxType == "moov" { guard boxSize > headerSize else { return false }; hasMoov = true }
            else if boxType == "mdat", boxSize > headerSize { hasNonEmptyMdat = true }
            offset += boxSize
        }
        return offset == end && !isFirstBox && hasMoov && hasNonEmptyMdat
    }

    private static func readUInt32BE(_ d: Data, at i: Data.Index) -> UInt32 {
        (UInt32(d[i]) << 24) | (UInt32(d[i + 1]) << 16) | (UInt32(d[i + 2]) << 8) | UInt32(d[i + 3])
    }
    private static func readUInt64BE(_ d: Data, at i: Data.Index) -> UInt64 {
        (UInt64(readUInt32BE(d, at: i)) << 32) | UInt64(readUInt32BE(d, at: i + 4))
    }
    private func applyBackupExclusion(to url: URL, bucket: VoiceCachePolicy.StorageBucket) {
        Self.applyBackupExclusion(to: url, bucket: bucket, platform: platform)
    }

    private nonisolated static func applyBackupExclusion(
        to url: URL,
        bucket: VoiceCachePolicy.StorageBucket,
        platform: VoiceCachePolicy.Platform
    ) {
        var mutableURL = url, values = URLResourceValues()
        values.isExcludedFromBackup = VoiceCachePolicy.shouldExcludeFromSystemBackup(bucket: bucket, platform: platform)
        try? mutableURL.setResourceValues(values)
    }
}
