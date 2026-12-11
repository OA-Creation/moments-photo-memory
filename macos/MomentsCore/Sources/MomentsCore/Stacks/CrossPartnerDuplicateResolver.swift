import Foundation

/// Normalized media kind for cross-partner duplicate matching.
/// Still photos and Live Photos share `.photo` because one partner may hold a
/// Live Photo while the other holds an AirDrop still copy of the same moment.
public enum CrossPartnerMediaKind: String, Equatable, Hashable, Sendable {
    case photo
    case video

    public init(kindRaw: String) {
        self = kindRaw == "video" ? .video : .photo
    }
}

/// Minimal metadata needed to determine whether two `MediaItem`s owned by
/// different partners represent the exact same underlying photo or video.
public struct CrossPartnerDuplicateCandidate: Identifiable, Equatable, Sendable {
    public let id: String
    /// True when this item belongs to the current device's person.
    public let isOwn: Bool
    /// True when the full-resolution original is available locally (e.g., Apple
    /// Photos or folder import rather than a synced `shared` preview).
    public let hasLocalOriginal: Bool
    /// Optional raw owner account identifier (for diagnostics or tie-breaks).
    public let ownerAccountID: String?
    public let mediaKind: CrossPartnerMediaKind
    public let captureDate: Date?
    public let width: Int
    public let height: Int
    public let duration: Double?
    /// 64-bit difference hash as 16 lowercase/uppercase hex characters, if known.
    public let perceptualHash: String?
    public let location: GeoPoint?
    public let isFavorite: Bool
    public let isScreenshot: Bool

    public init(
        id: String,
        isOwn: Bool,
        hasLocalOriginal: Bool,
        ownerAccountID: String? = nil,
        mediaKind: CrossPartnerMediaKind,
        captureDate: Date?,
        width: Int,
        height: Int,
        duration: Double? = nil,
        perceptualHash: String? = nil,
        location: GeoPoint? = nil,
        isFavorite: Bool = false,
        isScreenshot: Bool = false
    ) {
        self.id = id
        self.isOwn = isOwn
        self.hasLocalOriginal = hasLocalOriginal
        self.ownerAccountID = ownerAccountID
        self.mediaKind = mediaKind
        self.captureDate = captureDate
        self.width = width
        self.height = height
        self.duration = duration
        self.perceptualHash = perceptualHash
        self.location = location
        self.isFavorite = isFavorite
        self.isScreenshot = isScreenshot
    }
}

/// One folded cross-partner duplicate pair (or group) in presentation space.
/// Underlying SwiftData `MediaItem` rows stay separate and sovereign.
public struct CrossPartnerDuplicateGroup: Equatable, Sendable {
    /// Preferred item displayed on this device (own / local original first).
    public let representativeID: String
    /// Folded partner duplicate `MediaItem.id`s whose memories/comments/favorites
    /// merge seamlessly into `representativeID`.
    public let counterpartIDs: [String]
    /// Merged favorite state across `representativeID` and all `counterpartIDs`.
    public let isFavorite: Bool

    public var allIDs: [String] { [representativeID] + counterpartIDs }

    public init(representativeID: String, counterpartIDs: [String], isFavorite: Bool = false) {
        self.representativeID = representativeID
        self.counterpartIDs = counterpartIDs
        self.isFavorite = isFavorite
    }
}

/// Lookup index produced by `CrossPartnerDuplicateResolver.resolve(_:)`.
public struct CrossPartnerDuplicateResolution: Equatable, Sendable {
    public let groups: [CrossPartnerDuplicateGroup]
    /// Counterpart ID -> representative ID.
    public let primaryByCounterpart: [String: String]
    /// Representative ID -> folded counterpart IDs.
    public let counterpartsByPrimary: [String: [String]]
    /// Representative ID -> merged favorite flag.
    public let mergedFavoriteByPrimary: [String: Bool]

    public static let empty = CrossPartnerDuplicateResolution(groups: [])

    public init(groups: [CrossPartnerDuplicateGroup]) {
        self.groups = groups
        var primaryMap: [String: String] = [:]
        var counterpartMap: [String: [String]] = [:]
        var favoriteMap: [String: Bool] = [:]
        for group in groups {
            guard !group.counterpartIDs.isEmpty else { continue }
            counterpartMap[group.representativeID] = group.counterpartIDs
            favoriteMap[group.representativeID] = group.isFavorite
            for counterpart in group.counterpartIDs {
                primaryMap[counterpart] = group.representativeID
            }
        }
        self.primaryByCounterpart = primaryMap
        self.counterpartsByPrimary = counterpartMap
        self.mergedFavoriteByPrimary = favoriteMap
    }

    public var isEmpty: Bool { counterpartsByPrimary.isEmpty }

    /// Canonical display ID for `id`: its representative if folded, else `id`.
    public func primaryID(for id: String) -> String {
        primaryByCounterpart[id] ?? id
    }

    /// Folded counterpart IDs paired with `id` (regardless of whether `id` is
    /// the representative or a counterpart).
    public func counterpartIDs(for id: String) -> [String] {
        counterpartsByPrimary[primaryID(for: id)] ?? []
    }

    /// All IDs in the folded group containing `id`, representative first.
    public func allIDs(for id: String) -> [String] {
        let primary = primaryID(for: id)
        if let counterparts = counterpartsByPrimary[primary], !counterparts.isEmpty {
            return [primary] + counterparts
        }
        return [id]
    }

    /// True when `id` is a folded duplicate counterpart (not the representative).
    public func isCounterpart(_ id: String) -> Bool {
        primaryByCounterpart[id] != nil
    }

    /// Folds cross-partner duplicate counterparts out of `orderedIDs` without
    /// altering burst stacks. When both primary and counterpart appear in
    /// `orderedIDs`, only the primary is emitted (at the group's earliest slot).
    /// When a filtered subset contains ONLY a counterpart, it is preserved.
    public func foldOrderedIDs(_ orderedIDs: [String]) -> [String] {
        guard !isEmpty, orderedIDs.count > 1 else { return orderedIDs }
        let present = Set(orderedIDs)
        var emittedPrimaries = Set<String>()
        var result: [String] = []
        result.reserveCapacity(orderedIDs.count)

        for id in orderedIDs {
            if let primary = primaryByCounterpart[id] {
                if present.contains(primary) {
                    if emittedPrimaries.insert(primary).inserted {
                        result.append(primary)
                    }
                } else {
                    result.append(id)
                }
            } else if counterpartsByPrimary[id] != nil {
                if emittedPrimaries.insert(id).inserted {
                    result.append(id)
                }
            } else {
                result.append(id)
            }
        }
        return result
    }

    /// Merges multiple per-chapter resolutions into one shelf-wide index.
    public static func combining(_ resolutions: [CrossPartnerDuplicateResolution]) -> CrossPartnerDuplicateResolution {
        let allGroups = resolutions.flatMap(\.groups)
        guard !allGroups.isEmpty else { return .empty }
        return CrossPartnerDuplicateResolution(groups: allGroups)
    }
}

/// Plain-value memory record used for chronological dual-author merging across
/// folded cross-partner duplicate `MediaItem`s.
public struct CrossPartnerMemoryEntry: Identifiable, Equatable, Sendable {
    public let id: String
    public let mediaItemID: String
    public let authorAccountID: String
    public let isOwn: Bool
    public let text: String
    public let createdAt: Date
    public let updatedAt: Date

    public init(
        id: String,
        mediaItemID: String,
        authorAccountID: String,
        isOwn: Bool,
        text: String,
        createdAt: Date,
        updatedAt: Date = .distantPast
    ) {
        self.id = id
        self.mediaItemID = mediaItemID
        self.authorAccountID = authorAccountID
        self.isOwn = isOwn
        self.text = text
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// Plain-value comment/reply record used for merging comment threads across
/// folded cross-partner duplicate `MediaItem`s.
public struct CrossPartnerCommentEntry: Identifiable, Equatable, Sendable {
    public let id: String
    /// Parent `Memory.id` when attached to a memory; `nil` for standalone photo comments.
    public let memoryID: String?
    public let parentCommentID: String?
    public let authorAccountID: String
    public let isOwn: Bool
    public let text: String
    public let createdAt: Date
    public let updatedAt: Date

    public init(
        id: String,
        memoryID: String?,
        parentCommentID: String? = nil,
        authorAccountID: String,
        isOwn: Bool,
        text: String,
        createdAt: Date,
        updatedAt: Date = .distantPast
    ) {
        self.id = id
        self.memoryID = memoryID
        self.parentCommentID = parentCommentID
        self.authorAccountID = authorAccountID
        self.isOwn = isOwn
        self.text = text
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// Identifies and non-destructively folds cross-partner duplicate photos and
/// videos (e.g., identical files previously shared via AirDrop and imported by
/// both partners into the same shared chapter or day) while strictly preserving
/// single-owner burst frames and sovereign SwiftData records.
public enum CrossPartnerDuplicateResolver {
    /// Threshold below which fractional seconds are considered whole-second `.000`.
    public static let subsecondEpsilon: TimeInterval = 0.001
    /// Maximum timestamp delta when both items carry non-zero sub-second precision
    /// (50 ms eliminates 0.1 s burst false positives).
    public static let subsecondTimeTolerance: TimeInterval = 0.05
    /// Maximum timestamp delta when either item has whole-second `.000` precision.
    public static let wholeSecondTimeTolerance: TimeInterval = 1.0
    /// Maximum relative aspect-ratio difference for standard matches (`0.5%`).
    public static let standardAspectRatioTolerance: Double = 0.005
    /// Stricter aspect-ratio tolerance (`0.2%`) required when perceptual hash is
    /// unavailable or when matching whole-second videos by duration.
    public static let exactAspectRatioTolerance: Double = 0.002
    /// Maximum video duration difference for standard matches.
    public static let standardVideoDurationTolerance: Double = 0.25
    /// Stricter video duration tolerance for whole-second timestamp fallback.
    public static let wholeSecondVideoDurationTolerance: Double = 0.15
    /// Maximum dHash Hamming distance on sub-second matched items.
    public static let subsecondHashDistance: Int = 4
    /// Stricter dHash Hamming distance on whole-second timestamp fallback.
    public static let wholeSecondHashDistance: Int = 2
    /// Maximum GPS separation (meters) when both items carry valid coordinates.
    public static let maximumLocationDistanceMeters: Double = 50.0

    /// Returns true when `date` carries non-zero sub-second precision (`> 1 ms`).
    public static func hasSubsecondPrecision(_ date: Date) -> Bool {
        let seconds = date.timeIntervalSince1970
        return abs(seconds - seconds.rounded()) > subsecondEpsilon
    }

    /// 64-bit Hamming distance between two 16-character hexadecimal dHashes.
    public static func hammingDistance(_ lhs: String, _ rhs: String) -> Int? {
        guard lhs.count == 16, rhs.count == 16,
              let left = UInt64(lhs, radix: 16),
              let right = UInt64(rhs, radix: 16) else { return nil }
        return (left ^ right).nonzeroBitCount
    }

    /// Relative aspect-ratio difference (`|rA - rB| / max(rA, rB)`), allowing a
    /// 90-degree orientation swap only when dimensions are transposed.
    public static func aspectRatioRelativeDifference(
        widthA: Int,
        heightA: Int,
        widthB: Int,
        heightB: Int
    ) -> Double? {
        guard widthA > 0, heightA > 0, widthB > 0, heightB > 0 else { return nil }
        let ratioA = Double(widthA) / Double(heightA)
        let ratioB = Double(widthB) / Double(heightB)
        let direct = abs(ratioA - ratioB) / max(ratioA, ratioB)
        let transposed = (widthA > heightA && heightB > widthB) || (heightA > widthA && widthB > heightB)
        if transposed {
            let swappedB = Double(heightB) / Double(widthB)
            let swapped = abs(ratioA - swappedB) / max(ratioA, swappedB)
            return min(direct, swapped)
        }
        return direct
    }

    /// Strict anti-burst cross-partner duplicate predicate.
    ///
    /// Guarantees:
    /// - Never matches two items owned by the same person (`lhs.isOwn == rhs.isOwn`).
    /// - Never matches across `.photo` and `.video`.
    /// - Rejects 0.1 s burst neighbours when sub-second timestamps are present.
    /// - Supports partner items lacking `perceptualHash` (and videos) ONLY when
    ///   sub-second timestamps (`<= 50 ms`), exact aspect ratio (`<= 0.2%`), and
    ///   GPS proximity (`<= 50 m`, when both present) all lock.
    public static func isMatch(
        _ lhs: CrossPartnerDuplicateCandidate,
        _ rhs: CrossPartnerDuplicateCandidate
    ) -> Bool {
        guard lhs.id != rhs.id else { return false }
        // Strict anti-burst guard: NEVER collapse two items owned by the same person.
        guard lhs.isOwn != rhs.isOwn else { return false }
        // Same media kind (.photo with .photo / Live Photo, .video with .video).
        guard lhs.mediaKind == rhs.mediaKind else { return false }
        guard lhs.isScreenshot == rhs.isScreenshot else { return false }
        guard let dateA = lhs.captureDate, let dateB = rhs.captureDate else { return false }

        // GPS proximity lock when both items carry coordinates.
        if let locA = lhs.location, let locB = rhs.location {
            guard locA.distance(to: locB) <= maximumLocationDistanceMeters else { return false }
        }

        // Geometry lock.
        guard let aspectDiff = aspectRatioRelativeDifference(
            widthA: lhs.width,
            heightA: lhs.height,
            widthB: rhs.width,
            heightB: rhs.height
        ), aspectDiff <= standardAspectRatioTolerance else {
            return false
        }

        // Video duration lock when both videos carry positive duration.
        let bothHavePositiveVideoDuration: Bool
        let videoDurationDiff: Double?
        if lhs.mediaKind == .video,
           let durA = lhs.duration, let durB = rhs.duration,
           durA.isFinite, durB.isFinite, durA > 0, durB > 0 {
            let diff = abs(durA - durB)
            guard diff <= standardVideoDurationTolerance else { return false }
            bothHavePositiveVideoDuration = true
            videoDurationDiff = diff
        } else {
            bothHavePositiveVideoDuration = false
            videoDurationDiff = nil
        }

        let deltaT = abs(dateA.timeIntervalSince(dateB))
        let bothSubsecond = hasSubsecondPrecision(dateA) && hasSubsecondPrecision(dateB)
        let hashDist: Int? = {
            guard let hA = lhs.perceptualHash, let hB = rhs.perceptualHash else { return nil }
            return hammingDistance(hA, hB)
        }()

        if bothSubsecond {
            guard deltaT <= subsecondTimeTolerance else { return false }
            if let hashDist {
                return hashDist <= subsecondHashDistance
            }
            // No perceptual hash on at least one side (synced partner item or video):
            // require exact aspect ratio (<= 0.2%) in addition to sub-second lock & GPS <= 50 m.
            return aspectDiff <= exactAspectRatioTolerance
        } else {
            // Whole-second timestamp fallback (e.g., folder EXIF import `.000`):
            guard deltaT <= wholeSecondTimeTolerance else { return false }
            if let hashDist, hashDist <= wholeSecondHashDistance {
                return true
            }
            if lhs.mediaKind == .video,
               bothHavePositiveVideoDuration,
               let videoDurationDiff,
               videoDurationDiff <= wholeSecondVideoDurationTolerance,
               aspectDiff <= exactAspectRatioTolerance {
                return true
            }
            return false
        }
    }

    /// Resolves all cross-partner duplicate pairs among `candidates` in O(n)
    /// time using 1-second timestamp buckets and greedy closest-pair 1-to-1
    /// matching (so burst frames are never transitively merged).
    public static func resolve(_ candidates: [CrossPartnerDuplicateCandidate]) -> CrossPartnerDuplicateResolution {
        guard candidates.count > 1 else { return .empty }

        var ownItems: [CrossPartnerDuplicateCandidate] = []
        var partnerItems: [CrossPartnerDuplicateCandidate] = []
        for item in candidates where item.captureDate != nil {
            if item.isOwn {
                ownItems.append(item)
            } else {
                partnerItems.append(item)
            }
        }
        guard !ownItems.isEmpty, !partnerItems.isEmpty else { return .empty }

        var partnerBuckets: [Int: [CrossPartnerDuplicateCandidate]] = [:]
        partnerBuckets.reserveCapacity(partnerItems.count)
        for partner in partnerItems {
            guard let date = partner.captureDate else { continue }
            let slot = bucket(for: date)
            partnerBuckets[slot, default: []].append(partner)
        }

        struct ScoredPair {
            let hashScore: Int
            let deltaT: TimeInterval
            let aspectDiff: Double
            let own: CrossPartnerDuplicateCandidate
            let partner: CrossPartnerDuplicateCandidate
        }

        var scoredPairs: [ScoredPair] = []
        for own in ownItems {
            guard let ownDate = own.captureDate else { continue }
            let slot = bucket(for: ownDate)
            for neighbour in (slot - 1)...(slot + 1) {
                guard let bucketItems = partnerBuckets[neighbour] else { continue }
                for partner in bucketItems {
                    guard isMatch(own, partner) else { continue }
                    let hashScore: Int
                    if let hA = own.perceptualHash, let hB = partner.perceptualHash,
                       let dist = hammingDistance(hA, hB) {
                        hashScore = dist
                    } else {
                        // Prefer verified hash matches over hashless matches on ties.
                        hashScore = subsecondHashDistance + 1
                    }
                    let deltaT = abs(ownDate.timeIntervalSince(partner.captureDate ?? ownDate))
                    let aspectDiff = aspectRatioRelativeDifference(
                        widthA: own.width,
                        heightA: own.height,
                        widthB: partner.width,
                        heightB: partner.height
                    ) ?? standardAspectRatioTolerance
                    scoredPairs.append(ScoredPair(
                        hashScore: hashScore,
                        deltaT: deltaT,
                        aspectDiff: aspectDiff,
                        own: own,
                        partner: partner
                    ))
                }
            }
        }

        guard !scoredPairs.isEmpty else { return .empty }

        scoredPairs.sort { lhs, rhs in
            if lhs.hashScore != rhs.hashScore { return lhs.hashScore < rhs.hashScore }
            if lhs.deltaT != rhs.deltaT { return lhs.deltaT < rhs.deltaT }
            if lhs.aspectDiff != rhs.aspectDiff { return lhs.aspectDiff < rhs.aspectDiff }
            if lhs.own.id != rhs.own.id { return lhs.own.id < rhs.own.id }
            return lhs.partner.id < rhs.partner.id
        }

        var matchedOwn = Set<String>()
        var matchedPartner = Set<String>()
        var groups: [CrossPartnerDuplicateGroup] = []

        for pair in scoredPairs {
            guard !matchedOwn.contains(pair.own.id), !matchedPartner.contains(pair.partner.id) else {
                continue
            }
            matchedOwn.insert(pair.own.id)
            matchedPartner.insert(pair.partner.id)

            let (primary, counterpart) = selectPrimary(pair.own, pair.partner)
            groups.append(CrossPartnerDuplicateGroup(
                representativeID: primary.id,
                counterpartIDs: [counterpart.id],
                isFavorite: mergeFavorite(
                    primaryIsFavorite: primary.isFavorite,
                    counterpartFavorites: [counterpart.isFavorite]
                )
            ))
        }

        return CrossPartnerDuplicateResolution(groups: groups)
    }

    /// Chooses the primary display item on the current device:
    /// 1. Local original (`hasLocalOriginal == true`) for full-res PhotoKit rendering.
    /// 2. Own item (`isOwn == true`).
    /// 3. Higher pixel area (`width * height`).
    /// 4. Deterministic `id` tie-breaker.
    public static func selectPrimary(
        _ lhs: CrossPartnerDuplicateCandidate,
        _ rhs: CrossPartnerDuplicateCandidate
    ) -> (primary: CrossPartnerDuplicateCandidate, counterpart: CrossPartnerDuplicateCandidate) {
        if lhs.hasLocalOriginal != rhs.hasLocalOriginal {
            return lhs.hasLocalOriginal ? (lhs, rhs) : (rhs, lhs)
        }
        if lhs.isOwn != rhs.isOwn {
            return lhs.isOwn ? (lhs, rhs) : (rhs, lhs)
        }
        let areaL = Int64(lhs.width) * Int64(lhs.height)
        let areaR = Int64(rhs.width) * Int64(rhs.height)
        if areaL != areaR {
            return areaL > areaR ? (lhs, rhs) : (rhs, lhs)
        }
        return lhs.id < rhs.id ? (lhs, rhs) : (rhs, lhs)
    }

    /// Merges favorite state across primary and folded counterparts.
    public static func mergeFavorite(primaryIsFavorite: Bool, counterpartFavorites: [Bool]) -> Bool {
        primaryIsFavorite || counterpartFavorites.contains(true)
    }

    /// Merges memories from primary and folded counterparts chronologically by
    /// `(createdAt, id)`, dropping empty entries and deduplicating only exact
    /// identical `(authorAccountID, trimmedText)` pairs.
    public static func mergeMemories(
        _ entries: [CrossPartnerMemoryEntry],
        primaryID: String? = nil
    ) -> [CrossPartnerMemoryEntry] {
        let nonEmpty = entries.filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !nonEmpty.isEmpty else { return [] }

        let sorted = nonEmpty.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            if let primaryID {
                let lhsPrimary = lhs.mediaItemID == primaryID
                let rhsPrimary = rhs.mediaItemID == primaryID
                if lhsPrimary != rhsPrimary { return lhsPrimary }
            }
            return lhs.id < rhs.id
        }

        struct DedupKey: Hashable {
            let authorAccountID: String
            let trimmedText: String
        }

        var seenIDs = Set<String>()
        var seenAuthorText = Set<DedupKey>()
        var merged: [CrossPartnerMemoryEntry] = []
        merged.reserveCapacity(sorted.count)

        for entry in sorted {
            guard seenIDs.insert(entry.id).inserted else { continue }
            let key = DedupKey(
                authorAccountID: entry.authorAccountID,
                trimmedText: entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            guard seenAuthorText.insert(key).inserted else { continue }
            merged.append(entry)
        }
        return merged
    }

    /// Merges comments and replies across primary and folded counterparts.
    /// Replies attached to a `memoryID` remain attached to their true parent
    /// `memoryID` (deduplicated by comment `id`). Standalone photo comments
    /// (`memoryID == nil`) merge chronologically, deduplicating exact identical
    /// `(authorAccountID, trimmedText)` pairs.
    public static func mergeComments(_ entries: [CrossPartnerCommentEntry]) -> [CrossPartnerCommentEntry] {
        let nonEmpty = entries.filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !nonEmpty.isEmpty else { return [] }

        let sorted = nonEmpty.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            return lhs.id < rhs.id
        }

        struct StandaloneKey: Hashable {
            let authorAccountID: String
            let trimmedText: String
        }

        var seenIDs = Set<String>()
        var seenStandalone = Set<StandaloneKey>()
        var merged: [CrossPartnerCommentEntry] = []
        merged.reserveCapacity(sorted.count)

        for entry in sorted {
            guard seenIDs.insert(entry.id).inserted else { continue }
            if let memoryID = entry.memoryID, !memoryID.isEmpty {
                merged.append(entry)
            } else {
                let key = StandaloneKey(
                    authorAccountID: entry.authorAccountID,
                    trimmedText: entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
                )
                guard seenStandalone.insert(key).inserted else { continue }
                merged.append(entry)
            }
        }
        return merged
    }

    /// Determines which `MediaItem.id` should receive edits or new own memories:
    /// - If `primaryID` already holds an own memory -> `primaryID`.
    /// - Else if a counterpart already holds an own memory -> that counterpart's
    ///   true `mediaItemID` so editing updates the existing `Memory` record.
    /// - Else (brand-new own memory) -> `primaryID`.
    public static func ownWritingTargetID(
        primaryID: String,
        memories: [CrossPartnerMemoryEntry]
    ) -> String {
        let ownNonEmpty = memories.filter {
            $0.isOwn && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if ownNonEmpty.contains(where: { $0.mediaItemID == primaryID }) {
            return primaryID
        }
        if let existingCounterpartOwn = ownNonEmpty.first {
            return existingCounterpartOwn.mediaItemID
        }
        return primaryID
    }

    private static func bucket(for date: Date) -> Int {
        Int(date.timeIntervalSinceReferenceDate.rounded(.down))
    }
}
