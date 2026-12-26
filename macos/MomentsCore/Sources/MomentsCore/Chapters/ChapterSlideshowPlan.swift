import Foundation

/// Which photos from a chapter a slideshow plays.
public enum SlideshowScope: String, CaseIterable, Equatable, Sendable {
    case highlights, all
}

/// Visual transition mode between slides, respecting Reduce Motion.
public enum SlideshowTransitionStyle: String, Equatable, Sendable {
    case kenBurnsCrossfade, crossfadeOnly
}

/// Light background music choices for chapter slideshows.
public enum SlideshowTrack: String, CaseIterable, Identifiable, Equatable, Sendable {
    case none, lightPiano, acousticGuitar, gentleRain

    public var id: String { rawValue }
    public var isSilent: Bool { self == .none }
    public static let musicTracks: [SlideshowTrack] = [.lightPiano, .acousticGuitar, .gentleRain]
}

/// Metadata and fixed Release download location for one downloadable CC0 track.
public struct SlideshowMusicAsset: Equatable, Sendable {
    public let track: SlideshowTrack
    public let fileName: String
    public let sha256: String
    public let localizationKey: String

    public var remoteURL: URL {
        URL(string: "\(SlideshowMusicCatalog.releaseDownloadBaseURL)/\(fileName)")!
    }

    public init(track: SlideshowTrack, fileName: String, sha256: String, localizationKey: String) {
        self.track = track
        self.fileName = fileName
        self.sha256 = sha256
        self.localizationKey = localizationKey
    }
}

/// Single constants type for slideshow tracks, fixed GitHub Release asset URLs,
/// pinned SHA-256 digests, caching, and platform playback defaults.
/// Third-party CC0 source links and legal text live in `docs/third-party-notices.md`.
public enum SlideshowMusicCatalog {
    public static let repository = "OA-Creation/moments-photo-memory"
    public static let releaseTag = "slideshow-audio-v1"
    public static let cacheFolderName = "SlideshowAudio"
    public static let defaultTrack: SlideshowTrack = .acousticGuitar
    public static let macPlaysByDefault = true
    public static let iOSFollowsSilentSwitch = true
    public static let defaultVolume: Float = 0.35
    public static let fadeInDuration: TimeInterval = 0.8
    public static let fadeOutDuration: TimeInterval = 0.6
    public static let downloadTimeout: TimeInterval = 15.0
    public static let maxAssetBytes = 15 * 1024 * 1024
    public static let releaseDownloadBaseURL = "https://github.com/\(repository)/releases/download/\(releaseTag)"

    public static let assets: [SlideshowMusicAsset] = [
        SlideshowMusicAsset(track: .lightPiano, fileName: "slideshow-light-piano.m4a", sha256: "14c618cb731dec9d1c4ee30486f1558b168c2ef0bf9a5c1ce2db558fc44fde86", localizationKey: "Light Piano"),
        SlideshowMusicAsset(track: .acousticGuitar, fileName: "slideshow-acoustic-guitar.m4a", sha256: "e8002496503c5caaa3577f12da439c81d3fb0468548fd541980d0e654b875f13", localizationKey: "Acoustic Guitar"),
        SlideshowMusicAsset(track: .gentleRain, fileName: "slideshow-gentle-rain.m4a", sha256: "e630e47f7bf1d653c8f6b98ed1a278e10f188e5e955b937c0fd2d092e558b1a1", localizationKey: "Gentle Rain"),
    ]

    public static func asset(for track: SlideshowTrack) -> SlideshowMusicAsset? {
        assets.first { $0.track == track }
    }

    public static func localizationKey(for track: SlideshowTrack) -> String {
        asset(for: track)?.localizationKey ?? "Off"
    }
}

/// Centralized selection, pacing, and display defaults so product tweaks stay in one type.
public struct ChapterSlideshowPolicy: Equatable, Sendable {
    public var defaultScope: SlideshowScope = .highlights
    public var minimumHighlights: Int = 15
    public var maximumHighlights: Int = 25
    public var baseDwellNoCaption: TimeInterval = 4.0
    public var baseDwellWithCaption: TimeInterval = 4.5
    public var secondsPerReadingUnit: TimeInterval = 0.14
    public var latinCharacterWeight: Double = 0.35
    public var dualAuthorPause: TimeInterval = 0.8
    public var minimumDwell: TimeInterval = 4.0
    public var maximumDwell: TimeInterval = 16.0
    public var macSupportsLightsOutToggle: Bool = true
    public var macDefaultLightsOut: Bool = false
    public var iOSFollowsSystemAppearance: Bool = true

    public static let `default` = ChapterSlideshowPolicy()
    public init() {}
}

/// One photo in a chapter, passed in chronological chapter order.
public struct SlideshowCandidate: Equatable, Sendable {
    public var id: String
    public var isVideo: Bool
    public var isScreenshot: Bool
    public var isCover: Bool
    public var isCoverCandidate: Bool
    public var isFavorite: Bool
    public var partnerFavorite: Bool
    public var ownCaption: String?
    public var partnerCaption: String?
    public var dayKey: String?
    public var stackKey: String?
    public var ourPeople: Int
    public var aestheticsScore: Double?

    public init(
        id: String,
        isVideo: Bool = false,
        isScreenshot: Bool = false,
        isCover: Bool = false,
        isCoverCandidate: Bool = false,
        isFavorite: Bool = false,
        partnerFavorite: Bool = false,
        ownCaption: String? = nil,
        partnerCaption: String? = nil,
        dayKey: String? = nil,
        stackKey: String? = nil,
        ourPeople: Int = 0,
        aestheticsScore: Double? = nil
    ) {
        self.id = id
        self.isVideo = isVideo
        self.isScreenshot = isScreenshot
        self.isCover = isCover
        self.isCoverCandidate = isCoverCandidate
        self.isFavorite = isFavorite
        self.partnerFavorite = partnerFavorite
        self.ownCaption = ownCaption
        self.partnerCaption = partnerCaption
        self.dayKey = dayKey
        self.stackKey = stackKey
        self.ourPeople = ourPeople
        self.aestheticsScore = aestheticsScore
    }

    public var hasOwnCaption: Bool { !ChapterSlideshowPlan.trimmed(ownCaption).isEmpty }
    public var hasPartnerCaption: Bool { !ChapterSlideshowPlan.trimmed(partnerCaption).isEmpty }
    public var hasAnyCaption: Bool { hasOwnCaption || hasPartnerCaption }
    public var hasDualCaptions: Bool { hasOwnCaption && hasPartnerCaption }
    public var isMarked: Bool {
        isCover || isCoverCandidate || isFavorite || partnerFavorite || hasAnyCaption || ourPeople > 0
    }
}

/// One scheduled slide in a chapter slideshow.
public struct SlideshowSlide: Identifiable, Equatable, Sendable {
    public let id: String
    public let dwellDuration: TimeInterval
    public let hasCaption: Bool
    public let hasDualCaptions: Bool

    public init(id: String, dwellDuration: TimeInterval, hasCaption: Bool, hasDualCaptions: Bool) {
        self.id = id
        self.dwellDuration = dwellDuration
        self.hasCaption = hasCaption
        self.hasDualCaptions = hasDualCaptions
    }
}

/// Deterministic slideshow plan ready for Mac and iPhone playback.
public struct ChapterSlideshowPlan: Equatable, Sendable {
    public let scope: SlideshowScope
    public let slides: [SlideshowSlide]
    public let totalPhotoCount: Int
    public let transitionStyle: SlideshowTransitionStyle

    public var totalDuration: TimeInterval { slides.reduce(0) { $0 + $1.dwellDuration } }

    public static func transitionStyle(reduceMotion: Bool) -> SlideshowTransitionStyle {
        reduceMotion ? .crossfadeOnly : .kenBurnsCrossfade
    }

    /// Computes how long a slide stays on screen based on single- or dual-author caption length.
    public static func dwellDuration(
        ownCaption: String?,
        partnerCaption: String?,
        policy: ChapterSlideshowPolicy = .default
    ) -> TimeInterval {
        let own = trimmed(ownCaption)
        let partner = trimmed(partnerCaption)
        let upperDwell = max(policy.minimumDwell, policy.maximumDwell)
        guard !own.isEmpty || !partner.isEmpty else {
            return min(upperDwell, max(policy.minimumDwell, policy.baseDwellNoCaption))
        }
        let units = readingUnits(for: own, latinWeight: policy.latinCharacterWeight)
            + readingUnits(for: partner, latinWeight: policy.latinCharacterWeight)
        let dualPause = (!own.isEmpty && !partner.isEmpty) ? policy.dualAuthorPause : 0
        let raw = policy.baseDwellWithCaption + dualPause + units * policy.secondsPerReadingUnit
        return min(upperDwell, max(policy.minimumDwell, raw))
    }

    /// Builds a slideshow plan from chapter candidates given in chapter order.
    public static func build(
        from candidates: [SlideshowCandidate],
        scope: SlideshowScope = ChapterSlideshowPolicy.default.defaultScope,
        reduceMotion: Bool = false,
        policy: ChapterSlideshowPolicy = .default
    ) -> ChapterSlideshowPlan {
        let transition = transitionStyle(reduceMotion: reduceMotion)
        guard !candidates.isEmpty else {
            return ChapterSlideshowPlan(scope: scope, slides: [], totalPhotoCount: 0, transitionStyle: transition)
        }
        let eligible = filterEligible(candidates)
        let chosen = scope == .all ? eligible : selectHighlights(from: eligible, policy: policy)
        let slides = chosen.map { c in
            SlideshowSlide(
                id: c.id,
                dwellDuration: dwellDuration(ownCaption: c.ownCaption, partnerCaption: c.partnerCaption, policy: policy),
                hasCaption: c.hasAnyCaption,
                hasDualCaptions: c.hasDualCaptions
            )
        }
        return ChapterSlideshowPlan(scope: scope, slides: slides, totalPhotoCount: eligible.count, transitionStyle: transition)
    }

    static func trimmed(_ value: String?) -> String {
        value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func filterEligible(_ candidates: [SlideshowCandidate]) -> [SlideshowCandidate] {
        let stills = candidates.filter { !$0.isVideo }
        let base = stills.isEmpty ? candidates : stills
        let nonScreenshots = base.filter { !$0.isScreenshot || $0.isMarked }
        return nonScreenshots.isEmpty ? base : nonScreenshots
    }

    private static func selectHighlights(from eligible: [SlideshowCandidate], policy: ChapterSlideshowPolicy) -> [SlideshowCandidate] {
        let minCount = max(1, policy.minimumHighlights)
        let maxCount = max(minCount, policy.maximumHighlights)
        let pool = deduplicateStacks(eligible)
        guard pool.count > minCount else { return pool }

        let target = min(maxCount, max(minCount, max(pool.filter(\.isMarked).count, minCount + (pool.count - minCount) / 10)))
        guard pool.count > target else { return pool }

        typealias Entry = (order: Int, item: SlideshowCandidate, score: Double)
        let indexed: [Entry] = pool.enumerated().map { ($0.offset, $0.element, priorityScore($0.element)) }
        var dayOrder: [String] = []
        var byDay: [String: [Entry]] = [:]
        for entry in indexed {
            guard let day = entry.item.dayKey else { continue }
            if byDay[day] == nil { dayOrder.append(day) }
            byDay[day, default: []].append(entry)
        }

        var picked = Set<Int>()
        var perDay: [String: Int] = [:]
        func pick(_ entry: Entry) {
            guard picked.insert(entry.order).inserted else { return }
            if let day = entry.item.dayKey { perDay[day, default: 0] += 1 }
        }
        func best(in entries: [Entry]) -> Entry? {
            entries.max { $0.score != $1.score ? $0.score < $1.score : $0.order > $1.order }
        }

        for entry in indexed where entry.item.isCover && picked.count < target { pick(entry) }

        let markedDays = dayOrder.filter { (byDay[$0] ?? []).contains { $0.item.isMarked && !picked.contains($0.order) } }
        for day in spread(markedDays, count: min(markedDays.count, max(0, target - picked.count))) {
            if let entry = best(in: (byDay[day] ?? []).filter { $0.item.isMarked && !picked.contains($0.order) }) { pick(entry) }
        }

        let remainingMarked = indexed
            .filter { !picked.contains($0.order) && $0.item.isMarked }
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.order < $1.order }
        let softDayCap = dayOrder.count >= 3 ? max(3, (target + dayOrder.count - 1) / dayOrder.count + 1) : target
        var overflow: [Entry] = []
        for entry in remainingMarked where picked.count < target {
            if let day = entry.item.dayKey, (perDay[day] ?? 0) >= softDayCap {
                overflow.append(entry)
                continue
            }
            pick(entry)
        }
        for entry in overflow where picked.count < target { pick(entry) }

        let uncoveredDays = dayOrder.filter { (perDay[$0] ?? 0) == 0 }
        for day in spread(uncoveredDays, count: min(uncoveredDays.count, max(0, target - picked.count))) {
            if let entry = best(in: (byDay[day] ?? []).filter { !picked.contains($0.order) }) { pick(entry) }
        }
        if picked.count < target {
            for entry in spread(indexed.filter { !picked.contains($0.order) }, count: target - picked.count) { pick(entry) }
        }
        return pool.enumerated().compactMap { picked.contains($0.offset) ? $0.element : nil }
    }

    private static func priorityScore(_ c: SlideshowCandidate) -> Double {
        var score = c.isCover ? 120.0 : 0.0
        score += c.hasDualCaptions ? 100.0 : (c.hasAnyCaption ? 65.0 : 0.0)
        score += (c.isFavorite && c.partnerFavorite) ? 55.0 : ((c.isFavorite || c.partnerFavorite) ? 35.0 : 0.0)
        score += c.isCoverCandidate ? 25.0 : 0.0
        score += c.ourPeople >= 2 ? 20.0 : (c.ourPeople == 1 ? 10.0 : 0.0)
        if let aesthetics = c.aestheticsScore { score += min(1.0, max(-1.0, aesthetics)) * 10.0 }
        return score
    }

    private static func deduplicateStacks(_ items: [SlideshowCandidate]) -> [SlideshowCandidate] {
        var bestByStack: [String: (index: Int, score: Double)] = [:]
        for (index, item) in items.enumerated() {
            let key = trimmed(item.stackKey)
            guard !key.isEmpty else { continue }
            let score = priorityScore(item)
            if bestByStack[key].map({ score > $0.score }) ?? true { bestByStack[key] = (index, score) }
        }
        guard !bestByStack.isEmpty else { return items }
        return items.enumerated().compactMap { index, item in
            let key = trimmed(item.stackKey)
            return (key.isEmpty || bestByStack[key]?.index == index) ? item : nil
        }
    }

    private static func spread<T>(_ items: [T], count: Int) -> [T] {
        guard count > 0 else { return [] }
        guard items.count > count else { return items }
        if count == 1 { return [items[items.count / 2]] }
        return (0..<count).map { items[$0 * (items.count - 1) / (count - 1)] }
    }

    private static func readingUnits(for text: String, latinWeight: Double) -> Double {
        text.unicodeScalars.reduce(0.0) { total, scalar in
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { return total }
            switch scalar.value {
            case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF,
                 0xAC00...0xD7AF, 0xF900...0xFAFF, 0xFF00...0xFFEF:
                return total + 1.0
            default:
                return total + latinWeight
            }
        }
    }
}
