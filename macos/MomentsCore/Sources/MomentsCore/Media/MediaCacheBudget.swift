import Foundation

/// Configurable local disk budget for on-demand synced media (720p videos,
/// Live Photo motion clips, Chapter Films) and the disk thumbnail cache.
///
/// Defaults to ``gb1`` (`1 GB`). Selecting ``unlimited`` disables LRU size
/// eviction so every video, Live Photo, preview, or Chapter Film the user
/// opened remains cached locally until removed explicitly.
public enum MediaCacheBudget: String, CaseIterable, Codable, Sendable, Identifiable {
    case mb500 = "500mb"
    case gb1 = "1gb"
    case gb5 = "5gb"
    case unlimited = "unlimited"

    /// Default budget: 1 GB (`1_073_741_824` bytes).
    public static let `default`: MediaCacheBudget = .gb1

    /// `UserDefaults` key storing the selected ``MediaCacheBudget/rawValue``.
    public static let defaultsKey = "moments.cache.mediaBudget"

    public var id: String { rawValue }

    /// Maximum total bytes kept before oldest-accessed LRU eviction trims
    /// older entries, or `nil` when ``unlimited`` ("Keep opened items").
    public var byteLimit: Int64? {
        switch self {
        case .mb500: return 500 * 1_024 * 1_024
        case .gb1: return 1_024 * 1_024 * 1_024
        case .gb5: return 5 * 1_024 * 1_024 * 1_024
        case .unlimited: return nil
        }
    }

    /// True when LRU byte-budget eviction is disabled (`.unlimited`).
    public var skipsEviction: Bool {
        byteLimit == nil
    }

    /// Reads the persisted budget from `defaults`, returning ``default`` (1 GB)
    /// when unset or unrecognized.
    public static func current(in defaults: UserDefaults = .standard) -> MediaCacheBudget {
        guard let raw = defaults.string(forKey: defaultsKey),
              let parsed = MediaCacheBudget(rawValue: raw) else {
            return .default
        }
        return parsed
    }

    /// Persists `budget` into `defaults`.
    public static func save(_ budget: MediaCacheBudget, to defaults: UserDefaults = .standard) {
        defaults.set(budget.rawValue, forKey: defaultsKey)
    }

    /// One cached file considered by pure LRU eviction planning.
    public struct Entry: Equatable, Sendable {
        public let id: String
        public let byteCount: Int64
        public let lastAccessedAt: Date

        public init(id: String, byteCount: Int64, lastAccessedAt: Date) {
            self.id = id
            self.byteCount = max(0, byteCount)
            self.lastAccessedAt = lastAccessedAt
        }
    }

    /// Deterministic outcome of ``evictionPlan(entries:budget:pinnedIDs:)``.
    public struct EvictionPlan: Equatable, Sendable {
        public let evictedIDs: [String]
        public let reclaimedBytes: Int64
        public let remainingBytes: Int64
        public let initialBytes: Int64

        public init(evictedIDs: [String], reclaimedBytes: Int64, remainingBytes: Int64, initialBytes: Int64) {
            self.evictedIDs = evictedIDs
            self.reclaimedBytes = reclaimedBytes
            self.remainingBytes = remainingBytes
            self.initialBytes = initialBytes
        }
    }

    /// Plans oldest-accessed LRU evictions to bring `entries` within `budget`.
    /// When `budget` is ``unlimited``, nothing is ever evicted.
    /// Entries listed in `pinnedIDs` (e.g. a file just opened or downloaded)
    /// are never evicted in this pass.
    public static func evictionPlan(
        entries: [Entry],
        budget: MediaCacheBudget,
        pinnedIDs: Set<String> = []
    ) -> EvictionPlan {
        let initialBytes = entries.reduce(Int64(0)) { $0 + max(0, $1.byteCount) }
        guard let limit = budget.byteLimit else {
            return EvictionPlan(
                evictedIDs: [],
                reclaimedBytes: 0,
                remainingBytes: initialBytes,
                initialBytes: initialBytes
            )
        }
        return evictionPlan(entries: entries, maxBytes: limit, pinnedIDs: pinnedIDs)
    }

    /// Plans oldest-accessed LRU evictions against an explicit byte cap.
    public static func evictionPlan(
        entries: [Entry],
        maxBytes: Int64,
        pinnedIDs: Set<String> = []
    ) -> EvictionPlan {
        let clampedLimit = max(0, maxBytes)
        let initialBytes = entries.reduce(Int64(0)) { $0 + max(0, $1.byteCount) }
        guard initialBytes > clampedLimit else {
            return EvictionPlan(
                evictedIDs: [],
                reclaimedBytes: 0,
                remainingBytes: initialBytes,
                initialBytes: initialBytes
            )
        }

        let candidates = entries
            .filter { !pinnedIDs.contains($0.id) }
            .sorted { lhs, rhs in
                if lhs.lastAccessedAt != rhs.lastAccessedAt {
                    return lhs.lastAccessedAt < rhs.lastAccessedAt
                }
                return lhs.id < rhs.id
            }

        var remaining = initialBytes
        var reclaimed: Int64 = 0
        var evicted: [String] = []
        for candidate in candidates where remaining > clampedLimit {
            evicted.append(candidate.id)
            reclaimed += candidate.byteCount
            remaining -= candidate.byteCount
        }
        return EvictionPlan(
            evictedIDs: evicted,
            reclaimedBytes: reclaimed,
            remainingBytes: remaining,
            initialBytes: initialBytes
        )
    }
}

/// Deterministic logical keys and CloudKit record names for on-demand binary
/// media assets stored in the already-deployed `PreviewAsset` (`moments-shared`)
/// and `OwnPreviewAsset` (`moments-own-previews`) record types.
public enum OnDemandCloudMediaKey {
    public static let motionPrefix = "motion-"
    public static let videoPrefix = "video-"
    public static let filmPrefix = "film-"

    /// Prefix for keyed HMAC-SHA256 record names in `moments-own-previews`,
    /// distinct from photo preview `"ok-*"` names so `OwnPreviewTransport`
    /// photo stray-cleanup never removes on-demand films or clips.
    public static let ownRecordNamePrefix = "od-"

    /// Logical key for a compressed 720p video or Live Photo motion clip.
    public static func motionKey(mediaID: String) -> String {
        motionPrefix + mediaID
    }

    /// Logical key for a generated Chapter Film `.mp4`.
    public static func filmKey(chapterID: String, version: String) -> String {
        "\(filmPrefix)\(chapterID)-v\(version)"
    }

    /// True when `mediaID` represents an on-demand binary media asset (motion
    /// clip, video, or Chapter Film) rather than a photo JPEG preview.
    public static func isOnDemandKey(_ mediaID: String) -> Bool {
        mediaID.hasPrefix(motionPrefix)
            || mediaID.hasPrefix(videoPrefix)
            || mediaID.hasPrefix(filmPrefix)
    }

    /// Deterministic keyed CloudKit record name in `moments-own-previews`
    /// (`od-<32 hex>`). Never leaks plaintext chapter or media IDs in the
    /// unencrypted `CKRecord.ID.recordName`.
    public static func ownRecordName(logicalKey: String, key: Data) -> String {
        let message = Data(("OnDemandMedia\u{1E}" + logicalKey).utf8)
        let mac = OwnZoneRecordName.hmacSHA256(key: key, message: message)
        return ownRecordNamePrefix + hex(mac.prefix(16))
    }

    /// True when a `moments-own-previews` record name belongs to on-demand
    /// media rather than regular `"ok-*"` photo previews.
    public static func isOnDemandOwnRecordName(_ recordName: String) -> Bool {
        recordName.hasPrefix(ownRecordNamePrefix)
    }

    /// Deterministic CloudKit record name in `moments-shared` (`PreviewAsset`).
    public static func sharedRecordName(logicalKey: String) -> String {
        SyncRecordName.make(type: .previewAsset, id: "preview:" + logicalKey)
    }

    /// Safe deterministic cache filename (`<sha256-prefix>.mp4`) for local
    /// storage in the on-demand media cache directory.
    public static func cacheFileName(for logicalKey: String, fileExtension: String = "mp4") -> String {
        let digest = OwnZoneRecordName.sha256(Data(logicalKey.utf8))
        let ext = fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return hex(digest.prefix(16)) + "." + (ext.isEmpty ? "mp4" : ext)
    }

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private static func hex(_ bytes: Data) -> String {
        var chars = [UInt8]()
        chars.reserveCapacity(bytes.count * 2)
        for byte in bytes {
            chars.append(hexDigits[Int(byte >> 4)])
            chars.append(hexDigits[Int(byte & 0x0f)])
        }
        return String(decoding: chars, as: UTF8.self)
    }
}
