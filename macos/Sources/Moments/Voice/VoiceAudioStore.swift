// high-risk: voice: persists user-recorded voice memory audio in VoiceMemories/Own and enforces pinned LRU cache eviction
import Foundation
import MomentsCore

enum VoiceAudioStoreError: Error, Equatable, Sendable {
    case featureDisabled, invalidVoiceID, missingSourceFile, corruptAudioHeader
    case validationFailed(VoiceMemoryRules.PayloadValidationError)
    case sha256Mismatch(expected: String, actual: String)
}

struct StoredVoiceAudio: Equatable, Sendable {
    let voiceID: String
    let bucket: VoiceCachePolicy.StorageBucket
    let fileURL: URL
    let byteCount: Int
    let sha256: String
}

/// Two-zone local `.m4a` store (`VoiceMemories/Own/` vs `VoiceMemories/Cache/`) shared by Mac and iPhone.
actor VoiceAudioStore {
    struct EvictionContext: Sendable {
        let confirmedUploadedIDs: Set<String>
        let pendingUploadIDs: Set<String>
        let ownZoneSyncEnabled: Bool
        let extraPinnedIDs: Set<String>
        init(confirmedUploadedIDs: Set<String> = [], pendingUploadIDs: Set<String> = [], ownZoneSyncEnabled: Bool = false, extraPinnedIDs: Set<String> = []) {
            self.confirmedUploadedIDs = confirmedUploadedIDs
            self.pendingUploadIDs = pendingUploadIDs
            self.ownZoneSyncEnabled = ownZoneSyncEnabled
            self.extraPinnedIDs = extraPinnedIDs
        }
    }

    static var currentPlatform: VoiceCachePolicy.Platform {
        #if os(iOS)
        return .iOS
        #else
        return .macOS
        #endif
    }

    let rootFolder: URL
    let platform: VoiceCachePolicy.Platform
    private let isEnabled: @Sendable () -> Bool
    private var activePinnedVoiceIDs: Set<String> = []
    private var voiceIDByFileName: [String: String] = [:]

    init(
        storeFolder: URL? = nil,
        platform: VoiceCachePolicy.Platform = currentPlatform,
        isEnabled: @escaping @Sendable () -> Bool = { VoiceMemoriesFlag.isEnabled }
    ) {
        let base = storeFolder
            ?? (TestDataIsolationGuard.isTestProcess ? TestDataIsolationGuard.testTempURL("MomentsTestVoiceMemories") : MomentsPersistence.defaultStoreFolder())
        let voiceRoot = base.appendingPathComponent(VoiceCachePolicy.rootFolderName, isDirectory: true)
        TestDataIsolationGuard.assertSafeFileURL(voiceRoot, purpose: "VoiceAudioStore")
        self.rootFolder = voiceRoot; self.platform = platform; self.isEnabled = isEnabled
    }

    func folderURL(for bucket: VoiceCachePolicy.StorageBucket) -> URL {
        rootFolder.appendingPathComponent(bucket.folderName, isDirectory: true)
    }

    func fileURL(for voiceID: String, bucket: VoiceCachePolicy.StorageBucket) -> URL {
        folderURL(for: bucket).appendingPathComponent(VoiceCachePolicy.fileName(for: voiceID), isDirectory: false)
    }

    func existingAudio(for voiceID: String) -> (url: URL, bucket: VoiceCachePolicy.StorageBucket)? {
        guard isEnabled() else { return nil }
        let trimmed = voiceID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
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
        let trimmedID = voiceID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { throw VoiceAudioStoreError.invalidVoiceID }
        TestDataIsolationGuard.assertSafeFileURL(rootFolder, purpose: "VoiceAudioStore.store")
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourceURL.path) else { throw VoiceAudioStoreError.missingSourceFile }
        if let size = (try? sourceURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > VoiceMemoryRules.maximumByteCount {
            throw VoiceAudioStoreError.validationFailed(.exceedsByteLimit(actual: size, limit: VoiceMemoryRules.maximumByteCount))
        }
        let data = try Data(contentsOf: sourceURL, options: [.mappedIfSafe])
        if let error = VoiceMemoryRules.validatePayload(durationSeconds: durationSeconds, byteCount: data.count, codecRaw: codecRaw) {
            throw VoiceAudioStoreError.validationFailed(error)
        }
        guard Self.isValidM4AContainer(data) else { throw VoiceAudioStoreError.corruptAudioHeader }
        let actualSHA = VoiceMemoryRules.sha256Hex(of: data)
        if let expectedSHA256, actualSHA != expectedSHA256.lowercased() {
            throw VoiceAudioStoreError.sha256Mismatch(expected: expectedSHA256.lowercased(), actual: actualSHA)
        }
        let directory = folderURL(for: bucket)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        applyBackupExclusion(to: directory, bucket: bucket)
        let fileName = VoiceCachePolicy.fileName(for: trimmedID)
        let destination = directory.appendingPathComponent(fileName, isDirectory: false)
        try data.write(to: destination, options: [.atomic])
        applyBackupExclusion(to: destination, bucket: bucket)
        voiceIDByFileName[fileName] = trimmedID
        return StoredVoiceAudio(voiceID: trimmedID, bucket: bucket, fileURL: destination, byteCount: data.count, sha256: actualSHA)
    }

    /// Verifies size, M4A header, and SHA-256. Deletes corrupt `Cache/` files; never silently deletes `Own/`.
    func verifyStoredAudio(voiceID: String, expectedSHA256: String) -> URL? {
        guard isEnabled(), let found = existingAudio(for: voiceID) else { return nil }
        guard let data = try? Data(contentsOf: found.url, options: [.mappedIfSafe]),
              VoiceMemoryRules.isValidByteCount(data.count), Self.isValidM4AContainer(data),
              VoiceMemoryRules.sha256Hex(of: data) == expectedSHA256.lowercased() else {
            MomentsLog.error(.sharing, "voiceAudioVerifyFailed", id: voiceID)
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
        TestDataIsolationGuard.assertSafeFileURL(rootFolder, purpose: "VoiceAudioStore.remove")
        for target in bucket.map({ [$0] }) ?? [VoiceCachePolicy.StorageBucket.own, .cache] {
            let url = fileURL(for: voiceID, bucket: target)
            if FileManager.default.fileExists(atPath: url.path) { try? FileManager.default.removeItem(at: url) }
        }
    }

    func pin(voiceID: String) { activePinnedVoiceIDs.insert(voiceID) }
    func unpin(voiceID: String) { activePinnedVoiceIDs.remove(voiceID) }

    func enforceBudget(_ budget: MediaCacheBudget, context: EvictionContext = EvictionContext(), maxBytesOverride: Int64? = nil) -> MediaCacheBudget.EvictionPlan {
        guard isEnabled() else { return .init(evictedIDs: [], reclaimedBytes: 0, remainingBytes: 0, initialBytes: 0) }
        TestDataIsolationGuard.assertSafeFileURL(rootFolder, purpose: "VoiceAudioStore.evict")
        let confirmedFiles = Set(context.confirmedUploadedIDs.map(VoiceCachePolicy.fileName(for:)))
        let pendingFiles = Set(context.pendingUploadIDs.map(VoiceCachePolicy.fileName(for:)))
        let pinnedFiles = Set((activePinnedVoiceIDs.union(context.extraPinnedIDs)).map(VoiceCachePolicy.fileName(for:)))
        var entries: [VoiceCachePolicy.Entry] = []
        var urlByEntryID: [String: URL] = [:]
        for bucket in [VoiceCachePolicy.StorageBucket.own, .cache] {
            guard let urls = try? FileManager.default.contentsOfDirectory(
                at: folderURL(for: bucket),
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for url in urls where url.pathExtension.lowercased() == VoiceMemoryRules.fileExtension {
                let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey])
                guard values?.isRegularFile == true else { continue }
                let fileName = url.lastPathComponent
                let entryID = "\(bucket.rawValue)/\(fileName)"
                urlByEntryID[entryID] = url
                entries.append(.init(
                    voiceID: entryID, bucket: bucket, byteCount: Int64(values?.fileSize ?? 0),
                    lastAccessedAt: values?.contentModificationDate ?? Date.distantPast,
                    isConfirmedUploaded: confirmedFiles.contains(fileName),
                    hasPendingUpload: pendingFiles.contains(fileName), isActive: pinnedFiles.contains(fileName)
                ))
            }
        }
        let plan = maxBytesOverride.map {
            VoiceCachePolicy.evictionPlan(entries: entries, maxBytes: $0, platform: platform, ownZoneSyncEnabled: context.ownZoneSyncEnabled)
        } ?? VoiceCachePolicy.evictionPlan(entries: entries, budget: budget, platform: platform, ownZoneSyncEnabled: context.ownZoneSyncEnabled)
        for entryID in plan.evictedIDs {
            if let url = urlByEntryID[entryID] { try? FileManager.default.removeItem(at: url) }
        }
        let mappedIDs = plan.evictedIDs.map { voiceIDByFileName[String($0.split(separator: "/").last ?? "")] ?? String($0.split(separator: "/").last ?? "") }
        return .init(evictedIDs: mappedIDs, reclaimedBytes: plan.reclaimedBytes, remainingBytes: plan.remainingBytes, initialBytes: plan.initialBytes)
    }

    static func isValidM4AContainer(_ data: Data) -> Bool {
        data.count >= 12 && data[data.startIndex + 4 ..< data.startIndex + 8].elementsEqual("ftyp".utf8)
    }

    private func applyBackupExclusion(to url: URL, bucket: VoiceCachePolicy.StorageBucket) {
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = VoiceCachePolicy.shouldExcludeFromSystemBackup(bucket: bucket, platform: platform)
        try? mutableURL.setResourceValues(values)
    }
}
