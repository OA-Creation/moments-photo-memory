import Foundation

/// Which photos from a chapter a slideshow plays.
public enum SlideshowScope: String, CaseIterable, Equatable, Sendable {
    case highlights
    case all
}

/// Visual transition mode between slides, respecting Reduce Motion.
public enum SlideshowTransitionStyle: String, Equatable, Sendable {
    case kenBurnsCrossfade
    case crossfadeOnly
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
    public let remoteURL: URL
    public let sha256: String
    public let sourcePageURL: URL
    public let licenseName: String
    public let localizationKey: String

    public init(track: SlideshowTrack, fileName: String, remoteURL: URL, sha256: String, sourcePageURL: URL, licenseName: String, localizationKey: String) {
        self.track = track
        self.fileName = fileName
        self.remoteURL = remoteURL
        self.sha256 = sha256
        self.sourcePageURL = sourcePageURL
        self.licenseName = licenseName
        self.localizationKey = localizationKey
    }
}

/// Single constants type for slideshow tracks, fixed GitHub Release asset URLs,
/// caching, and platform playback defaults. Audio files are never bundled into
/// the app or committed to the repo; each track downloads on first selection.
public enum SlideshowMusicCatalog {
    public static let repository = "OA-Creation/moments-photo-memory"
    public static let releaseTag = "slideshow-audio-v1"
    public static let cacheFolderName = "SlideshowAudio"
    public static let defaultTrack: SlideshowTrack = .lightPiano
    public static let macPlaysByDefault = true
    public static let iOSFollowsSilentSwitch = true
    public static let defaultVolume: Float = 0.35
    public static let fadeInDuration: TimeInterval = 0.8
    public static let fadeOutDuration: TimeInterval = 0.6
    public static let downloadTimeout: TimeInterval = 15.0
    public static let maxAssetBytes = 15 * 1024 * 1024
    public static let releaseDownloadBaseURL = "https://github.com/\(repository)/releases/download/\(releaseTag)"

    public static let assets: [SlideshowMusicAsset] = [
        SlideshowMusicAsset(
            track: .lightPiano,
            fileName: "slideshow-light-piano.m4a",
            remoteURL: URL(string: "\(releaseDownloadBaseURL)/slideshow-light-piano.m4a")!,
            sha256: "14c618cb731dec9d1c4ee30486f1558b168c2ef0bf9a5c1ce2db558fc44fde86",
            sourcePageURL: URL(string: "https://freesound.org/people/szegvari/sounds/519614/")!,
            licenseName: "CC0 1.0",
            localizationKey: "Light Piano"
        ),
        SlideshowMusicAsset(
            track: .acousticGuitar,
            fileName: "slideshow-acoustic-guitar.m4a",
            remoteURL: URL(string: "\(releaseDownloadBaseURL)/slideshow-acoustic-guitar.m4a")!,
            sha256: "e8002496503c5caaa3577f12da439c81d3fb0468548fd541980d0e654b875f13",
            sourcePageURL: URL(string: "https://freesound.org/people/Dvideoguy/sounds/246315/")!,
            licenseName: "CC0 1.0",
            localizationKey: "Acoustic Guitar"
        ),
        SlideshowMusicAsset(
            track: .gentleRain,
            fileName: "slideshow-gentle-rain.m4a",
            remoteURL: URL(string: "\(releaseDownloadBaseURL)/slideshow-gentle-rain.m4a")!,
            sha256: "e630e47f7bf1d653c8f6b98ed1a278e10f188e5e955b937c0fd2d092e558b1a1",
            sourcePageURL: URL(string: "https://freesound.org/people/nicoproson/sounds/648529/")!,
            licenseName: "CC0 1.0",
            localizationKey: "Gentle Rain"
        ),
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
        id: String, isVideo: Bool = false, isScreenshot: Bool = false,
        isCover: Bool = false, isCoverCandidate: Bool = false,
        isFavorite: Bool = false, partnerFavorite: Bool = false,
        ownCaption: String? = nil, partnerCaption: String? = nil,
        dayKey: String? = nil, stackKey: String? = nil,
        ourPeople: Int = 0, aestheticsScore: Double? = nil
    ) {
        self.id = id; self.isVideo = isVideo; self.isScreenshot = isScreenshot
        self.isCover = isCover; self.isCoverCandidate = isCoverCandidate
        self.isFavorite = isFavorite; self.partnerFavorite = partnerFavorite
        self.ownCaption = ownCaption; self.partnerCaption = partnerCaption
        self.dayKey = dayKey; self.stackKey = stackKey
        self.ourPeople = ourPeople; self.aestheticsScore = aestheticsScore
    }

    public var hasOwnCaption: Bool { !(ownCaption?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty }
    public var hasPartnerCaption: Bool { !(partnerCaption?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty }
    public var hasAnyCaption: Bool { hasOwnCaption || hasPartnerCaption }
    public var hasDualCaptions: Bool { hasOwnCaption && hasPartnerCaption }
    public var isMarked: Bool { isCover || isCoverCandidate || isFavorite || partnerFavorite || hasAnyCaption || ourPeople > 0 }
}

/// One scheduled slide in a chapter slideshow.
public struct SlideshowSlide: Identifiable, Equatable, Sendable {
    public let id: String
    public let dwellDuration: TimeInterval
    public let hasCaption: Bool
    public let hasDualCaptions: Bool

    public init(id: String, dwellDuration: TimeInterval, hasCaption: Bool, hasDualCaptions: Bool) {
        self.id = id; self.dwellDuration = dwellDuration
        self.hasCaption = hasCaption; self.hasDualCaptions = hasDualCaptions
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
        let own = ownCaption?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let partner = partnerCaption?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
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
        guard pool.count > maxCount else { return pool }

        let markedCount = pool.filter(\.isMarked).count
        let scaled = minCount + min(maxCount - minCount, max(0, (pool.count - maxCount) / 20) + 3)
        let target = min(maxCount, max(minCount, max(markedCount, scaled)))

        typealias Entry = (order: Int, item: SlideshowCandidate, score: Double)
        let indexed: [Entry] = pool.enumerated().map { ($0.offset, $0.element, priorityScore($0.element)) }
        var picked = Set<String>()

        for entry in indexed where entry.item.isCover && picked.count < target { picked.insert(entry.item.id) }

        var dayOrder: [String] = []
        var byDay: [String: [Entry]] = [:]
        for entry in indexed {
            guard let day = entry.item.dayKey else { continue }
            if byDay[day] == nil { dayOrder.append(day) }
            byDay[day, default: []].append(entry)
        }
        if dayOrder.count >= 2 {
            for day in spread(dayOrder, count: min(dayOrder.count, target)) where picked.count < target {
                guard let bucket = byDay[day], !bucket.contains(where: { picked.contains($0.item.id) }) else { continue }
                if let best = bucket.max(by: { $0.score != $1.score ? $0.score < $1.score : $0.order > $1.order }) {
                    picked.insert(best.item.id)
                }
            }
        }

        let remainingMarked = indexed
            .filter { !picked.contains($0.item.id) && $0.item.isMarked }
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.order < $1.order }
        let softDayCap = dayOrder.count >= 3 ? max(3, (target + dayOrder.count - 1) / dayOrder.count + 1) : target
        var perDay: [String: Int] = [:]
        for entry in indexed where picked.contains(entry.item.id) {
            if let day = entry.item.dayKey { perDay[day, default: 0] += 1 }
        }
        var overflow: [Entry] = []
        for entry in remainingMarked where picked.count < target {
            if let day = entry.item.dayKey, (perDay[day] ?? 0) >= softDayCap { overflow.append(entry); continue }
            picked.insert(entry.item.id)
            if let day = entry.item.dayKey { perDay[day, default: 0] += 1 }
        }
        for entry in overflow where picked.count < target { picked.insert(entry.item.id) }

        if picked.count < target {
            let unmarked = indexed.filter { !picked.contains($0.item.id) }
            for entry in spread(unmarked, count: target - picked.count) { picked.insert(entry.item.id) }
        }
        return pool.filter { picked.contains($0.id) }
    }

    private static func priorityScore(_ c: SlideshowCandidate) -> Double {
        var score = 0.0
        if c.isCover { score += 120.0 }
        score += c.hasDualCaptions ? 100.0 : (c.hasAnyCaption ? 65.0 : 0.0)
        score += (c.isFavorite && c.partnerFavorite) ? 55.0 : ((c.isFavorite || c.partnerFavorite) ? 35.0 : 0.0)
        if c.isCoverCandidate { score += 25.0 }
        score += c.ourPeople >= 2 ? 20.0 : (c.ourPeople == 1 ? 10.0 : 0.0)
        if let aesthetics = c.aestheticsScore { score += min(1.0, max(-1.0, aesthetics)) * 10.0 }
        return score
    }

    private static func deduplicateStacks(_ items: [SlideshowCandidate]) -> [SlideshowCandidate] {
        var bestByStack: [String: (score: Double, item: SlideshowCandidate)] = [:]
        for item in items {
            guard let key = item.stackKey else { continue }
            let s = priorityScore(item)
            if bestByStack[key].map({ s > $0.score }) ?? true { bestByStack[key] = (s, item) }
        }
        guard !bestByStack.isEmpty else { return items }
        var emitted = Set<String>()
        return items.compactMap { item in
            guard let key = item.stackKey else { return item }
            return emitted.insert(key).inserted ? bestByStack[key]?.item : nil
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
            return total + (isCJK(scalar) ? 1.0 : latinWeight)
        }
    }

    private static func isCJK(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF,
             0xAC00...0xD7AF, 0xF900...0xFAFF, 0xFF00...0xFFEF: return true
        default: return false
        }
    }
}
