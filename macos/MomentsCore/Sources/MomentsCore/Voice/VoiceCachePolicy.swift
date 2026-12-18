import Foundation

/// Storage layout, backup protection, and LRU cache eviction policy for local
/// voice memory `.m4a` files (`VoiceMemories/Own/` vs `VoiceMemories/Cache/`).
///
/// Own recordings have no external copy outside Moments and are permanently pinned
/// whenever not confirmed uploaded to CloudKit, still pending upload, on macOS,
/// or currently active (playing or transcribing).
public enum VoiceCachePolicy {
    public static let rootFolderName = "VoiceMemories"
    public static let ownFolderName = "Own"
    public static let cacheFolderName = "Cache"

    public enum StorageBucket: String, Equatable, Sendable {
        case own
        case cache

        public var folderName: String {
            self == .own ? VoiceCachePolicy.ownFolderName : VoiceCachePolicy.cacheFolderName
        }
    }

    public enum Platform: Equatable, Sendable {
        case macOS
        case iOS
    }

    public struct Entry: Equatable, Sendable {
        public let voiceID: String
        public let bucket: StorageBucket
        public let byteCount: Int64
        public let lastAccessedAt: Date
        public let isConfirmedUploaded: Bool
        public let hasPendingUpload: Bool
        public let isActive: Bool

        public init(
            voiceID: String,
            bucket: StorageBucket,
            byteCount: Int64,
            lastAccessedAt: Date,
            isConfirmedUploaded: Bool,
            hasPendingUpload: Bool = false,
            isActive: Bool = false
        ) {
            self.voiceID = voiceID
            self.bucket = bucket
            self.byteCount = max(0, byteCount)
            self.lastAccessedAt = lastAccessedAt
            self.isConfirmedUploaded = isConfirmedUploaded
            self.hasPendingUpload = hasPendingUpload
            self.isActive = isActive
        }
    }

    /// Deterministic local filename `<sha256-16hex(voiceID)>.m4a`.
    public static func fileName(for voiceID: String) -> String {
        let digest = FilmHash.sha256(Data(voiceID.utf8))
        return VoiceMemoryRules.hexString(digest.prefix(8)) + "." + VoiceMemoryRules.fileExtension
    }

    /// Relative path under `MomentsPersistence.defaultStoreFolder()`.
    public static func relativePath(for voiceID: String, bucket: StorageBucket) -> String {
        "\(rootFolderName)/\(bucket.folderName)/\(fileName(for: voiceID))"
    }

    /// Mac `Own/` stays in system/library backups (`false`); iPhone `Own/` and all `Cache/`
    /// exclude (`true`) per V14 plan §1.4 (3) so voice files do not bloat iCloud device
    /// backups. On iPhone, `moments-own` is the cloud copy (`isPinned` blocks local LRU
    /// eviction until confirmed uploaded), and `PhoneLibrary.prepare()` already marks the
    /// parent store folder `isExcludedFromBackup = true` recursively (so pre-upload
    /// recordings share the same unsynced window as offline `Moments.store` edits).
    public static func shouldExcludeFromSystemBackup(bucket: StorageBucket, platform: Platform) -> Bool {
        !(bucket == .own && platform == .macOS)
    }

    /// Whether Mac `LibraryBackup` APFS snapshots should clone this bucket.
    public static func shouldIncludeInLibraryBackup(bucket: StorageBucket) -> Bool {
        bucket == .own
    }

    /// True when `entry` must NOT be evicted from local storage.
    public static func isPinned(
        _ entry: Entry,
        platform: Platform,
        ownZoneSyncEnabled: Bool
    ) -> Bool {
        if entry.isActive { return true }
        guard entry.bucket == .own else { return false }
        return !(platform == .iOS && ownZoneSyncEnabled && entry.isConfirmedUploaded && !entry.hasPendingUpload)
    }

    public static func pinnedVoiceIDs(
        in entries: [Entry],
        platform: Platform,
        ownZoneSyncEnabled: Bool,
        extraPinnedIDs: Set<String> = []
    ) -> Set<String> {
        var pinned = extraPinnedIDs
        for entry in entries where isPinned(entry, platform: platform, ownZoneSyncEnabled: ownZoneSyncEnabled) {
            pinned.insert(entry.voiceID)
        }
        return pinned
    }

    public static func evictionPlan(
        entries: [Entry],
        budget: MediaCacheBudget,
        platform: Platform,
        ownZoneSyncEnabled: Bool,
        extraPinnedIDs: Set<String> = []
    ) -> MediaCacheBudget.EvictionPlan {
        let pinned = pinnedVoiceIDs(
            in: entries, platform: platform, ownZoneSyncEnabled: ownZoneSyncEnabled, extraPinnedIDs: extraPinnedIDs
        )
        let mediaEntries = entries.map {
            MediaCacheBudget.Entry(id: $0.voiceID, byteCount: $0.byteCount, lastAccessedAt: $0.lastAccessedAt)
        }
        return MediaCacheBudget.evictionPlan(entries: mediaEntries, budget: budget, pinnedIDs: pinned)
    }

    public static func evictionPlan(
        entries: [Entry],
        maxBytes: Int64,
        platform: Platform,
        ownZoneSyncEnabled: Bool,
        extraPinnedIDs: Set<String> = []
    ) -> MediaCacheBudget.EvictionPlan {
        let pinned = pinnedVoiceIDs(
            in: entries, platform: platform, ownZoneSyncEnabled: ownZoneSyncEnabled, extraPinnedIDs: extraPinnedIDs
        )
        let mediaEntries = entries.map {
            MediaCacheBudget.Entry(id: $0.voiceID, byteCount: $0.byteCount, lastAccessedAt: $0.lastAccessedAt)
        }
        return MediaCacheBudget.evictionPlan(entries: mediaEntries, maxBytes: maxBytes, pinnedIDs: pinned)
    }
}
