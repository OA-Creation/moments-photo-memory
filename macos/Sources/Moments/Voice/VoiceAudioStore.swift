// high-risk: voice: persists user-recorded voice memory audio in VoiceMemories/Own and enforces pinned LRU cache eviction
import AVFoundation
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
            self.confirmedUploadedIDs = confirmedUploadedIDs; self.pendingUploadIDs = pendingUploadIDs
            self.ownZoneSyncEnabled = ownZoneSyncEnabled; self.extraPinnedIDs = extraPinnedIDs
        }
    }

    static var currentPlatform: VoiceCachePolicy.Platform {
        #if os(iOS)
        return .iOS
        #else
        return .macOS
        #endif
    }

    private static let allowedM4ABrands: Set<String> = ["M4A ", "M4B ", "mp42", "isom", "iso2", "mp41", "qt  "]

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

    private static func normalizedVoiceID(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func folderURL(for bucket: VoiceCachePolicy.StorageBucket) -> URL {
        rootFolder.appendingPathComponent(bucket.folderName, isDirectory: true)
    }

    func fileURL(for voiceID: String, bucket: VoiceCachePolicy.StorageBucket) -> URL {
        let normalized = Self.normalizedVoiceID(voiceID) ?? voiceID
        return folderURL(for: bucket).appendingPathComponent(VoiceCachePolicy.fileName(for: normalized), isDirectory: false)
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
        guard let trimmedID = Self.normalizedVoiceID(voiceID) else { throw VoiceAudioStoreError.invalidVoiceID }
        TestDataIsolationGuard.assertSafeFileURL(rootFolder, purpose: "VoiceAudioStore.store")
        let fm = FileManager.default
        let resolvedSource = sourceURL.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolvedSource.path, isDirectory: &isDir), !isDir.boolValue else {
            throw VoiceAudioStoreError.missingSourceFile
        }
        if let size = (try? resolvedSource.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > VoiceMemoryRules.maximumByteCount {
            throw VoiceAudioStoreError.validationFailed(.exceedsByteLimit(actual: size, limit: VoiceMemoryRules.maximumByteCount))
        }
        let data = try Data(contentsOf: resolvedSource, options: [.mappedIfSafe])
        if let error = VoiceMemoryRules.validatePayload(durationSeconds: durationSeconds, byteCount: data.count, codecRaw: codecRaw) {
            throw VoiceAudioStoreError.validationFailed(error)
        }
        guard Self.isValidM4AContainer(data),
              let audioFile = try? AVAudioFile(forReading: resolvedSource), audioFile.length > 0 else {
            throw VoiceAudioStoreError.corruptAudioHeader
        }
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

    func pin(voiceID: String) {
        guard let trimmed = Self.normalizedVoiceID(voiceID) else { return }
        activePinnedVoiceIDs.insert(trimmed)
    }

    func unpin(voiceID: String) {
        guard let trimmed = Self.normalizedVoiceID(voiceID) else { return }
        activePinnedVoiceIDs.remove(trimmed)
    }

    func enforceBudget(_ budget: MediaCacheBudget, context: EvictionContext = EvictionContext(), maxBytesOverride: Int64? = nil) -> MediaCacheBudget.EvictionPlan {
        guard isEnabled() else { return .init(evictedIDs: [], reclaimedBytes: 0, remainingBytes: 0, initialBytes: 0) }
        TestDataIsolationGuard.assertSafeFileURL(rootFolder, purpose: "VoiceAudioStore.evict")
        let confirmedFiles = Set(context.confirmedUploadedIDs.compactMap(Self.normalizedVoiceID).map(VoiceCachePolicy.fileName(for:)))
        let pendingFiles = Set(context.pendingUploadIDs.compactMap(Self.normalizedVoiceID).map(VoiceCachePolicy.fileName(for:)))
        let pinnedFiles = Set(activePinnedVoiceIDs.union(context.extraPinnedIDs).compactMap(Self.normalizedVoiceID).map(VoiceCachePolicy.fileName(for:)))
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

    /// Walks top-level ISO-BMFF boxes end-to-end: requires leading `ftyp` with an allowed
    /// audio/MP4 brand, exact EOF alignment (no truncated boxes or trailing garbage), `moov`, and non-empty `mdat`.
    static func isValidM4AContainer(_ data: Data) -> Bool {
        let start = data.startIndex, end = data.endIndex
        guard end - start >= 16 else { return false }
        var offset = start, isFirstBox = true, hasMoov = false, hasNonEmptyMdat = false
        while offset < end {
            let remaining = end - offset
            guard remaining >= 8 else { return false }
            let rawSize = readUInt32BE(data, at: offset)
            let boxType = String(decoding: data[offset + 4 ..< offset + 8], as: UTF8.self)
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
            } else if boxType == "moov" {
                guard boxSize > headerSize else { return false }
                hasMoov = true
            } else if boxType == "mdat", boxSize > headerSize {
                hasNonEmptyMdat = true
            }
            offset += boxSize
        }
        return offset == end && !isFirstBox && hasMoov && hasNonEmptyMdat
    }

    private static func readUInt32BE(_ data: Data, at i: Data.Index) -> UInt32 {
        (UInt32(data[i]) << 24) | (UInt32(data[i + 1]) << 16) | (UInt32(data[i + 2]) << 8) | UInt32(data[i + 3])
    }

    private static func readUInt64BE(_ data: Data, at i: Data.Index) -> UInt64 {
        (UInt64(readUInt32BE(data, at: i)) << 32) | UInt64(readUInt32BE(data, at: i + 4))
    }

    private func applyBackupExclusion(to url: URL, bucket: VoiceCachePolicy.StorageBucket) {
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = VoiceCachePolicy.shouldExcludeFromSystemBackup(bucket: bucket, platform: platform)
        try? mutableURL.setResourceValues(values)
    }
}
