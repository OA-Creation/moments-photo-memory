import Foundation

/// Pure geometry and scroll rules for the iPhone chapter reading page,
/// matching the approved Mac and iPhone chapter-open specifications
/// (`docs/design/approved/chapter-open.md` and `iphone-chapter-read.md`).
public enum ChapterReadCoverMetrics {
    /// Share of the screen height occupied by the full-bleed cover.
    public static let screenShare: Double = 0.4
    public static let minimumHeight: Double = 200
    public static let maximumHeight: Double = 360
    /// Height before the container has been measured.
    public static let fallbackHeight: Double = 300
    /// Scrolling down, the cover image travels this much slower than the page.
    public static let parallax: Double = 0.3

    /// Cover height for a screen of `screenHeight` points.
    public static func height(forScreenHeight screenHeight: Double) -> Double {
        guard screenHeight.isFinite, screenHeight > 0 else { return fallbackHeight }
        let raw: Double = (screenHeight * screenShare).rounded()
        return min(maximumHeight, max(minimumHeight, raw))
    }

    /// Vertical parallax offset for the cover photo when scrolled upward
    /// (`minY < 0`). Returns 0 when Reduce Motion is active or at rest.
    public static func parallaxOffset(minY: Double, reduceMotion: Bool) -> Double {
        guard !reduceMotion, minY.isFinite, minY < 0 else { return 0 }
        return -minY * parallax
    }

    /// True once the cover's bottom edge has scrolled up past the floating
    /// top bar area (`safeTop + barHeight`), collapsing the chapter title into
    /// the top bar and switching floating buttons from `.onPhoto` to `.regular`.
    public static func isHeaderCollapsed(coverMaxY: Double, safeTop: Double, barHeight: Double = 52) -> Bool {
        guard coverMaxY.isFinite, safeTop.isFinite, barHeight.isFinite else { return false }
        return coverMaxY <= safeTop + barHeight
    }
}

/// Who wrote a memory on a photo, as a pure value for `MomentsCore` logic.
public enum ChapterReadWriters: Equatable, Sendable {
    case me
    case partner
    case both

    public static func from(hasOwn: Bool, hasPartner: Bool) -> ChapterReadWriters? {
        switch (hasOwn, hasPartner) {
        case (true, true): .both
        case (true, false): .me
        case (false, true): .partner
        case (false, false): nil
        }
    }
}

/// A whole-chapter or whole-day memory, as a plain value for the reading page.
public struct ChapterReadCollectionMemory: Identifiable, Equatable, Sendable {
    public enum Scope: Equatable, Sendable {
        case trip
        case day
    }

    public let id: String
    public let scope: Scope
    public let scopeKey: String
    public let text: String
    public let isOwn: Bool
    /// Where the words came from (``SourceNotes``), for an edit of them.
    public let sourceNoteID: String?

    public init(id: String, scope: Scope, scopeKey: String, text: String, isOwn: Bool, sourceNoteID: String? = nil) {
        self.id = id
        self.scope = scope
        self.scopeKey = scopeKey
        self.text = text
        self.isOwn = isOwn
        self.sourceNoteID = sourceNoteID
    }
}

/// Pure metadata of one photo in a chapter day, for filtering and layout
/// without touching SwiftData or SwiftUI.
public struct ChapterReadPhotoInput: Identifiable, Equatable, Sendable {
    public let id: String
    public let dayKey: String?
    public let placeName: String?
    public let isFavorite: Bool
    public let hasOwnMemory: Bool
    public let hasPartnerMemory: Bool
    public let personIDs: Set<String>
    public let isVideo: Bool

    public init(
        id: String,
        dayKey: String? = nil,
        placeName: String? = nil,
        isFavorite: Bool = false,
        hasOwnMemory: Bool = false,
        hasPartnerMemory: Bool = false,
        personIDs: Set<String> = [],
        isVideo: Bool = false
    ) {
        self.id = id
        self.dayKey = dayKey
        self.placeName = placeName
        self.isFavorite = isFavorite
        self.hasOwnMemory = hasOwnMemory
        self.hasPartnerMemory = hasPartnerMemory
        self.personIDs = personIDs
        self.isVideo = isVideo
    }

    public var hasAnyMemory: Bool { hasOwnMemory || hasPartnerMemory }

    public var writers: ChapterReadWriters? {
        ChapterReadWriters.from(hasOwn: hasOwnMemory, hasPartner: hasPartnerMemory)
    }
}

/// In-chapter filter criteria (mock-up A6: people, memory status, favorites,
/// day and place).
public struct ChapterReadFilter: Equatable, Sendable {
    public enum MemoryMode: String, CaseIterable, Identifiable, Sendable {
        case all
        case written
        case notWrittenYet
        case partnerWrote
        case bothWrote

        public var id: String { rawValue }

        /// Matches Mac's `LibraryMemoryFilter` author-split semantics using
        /// `ChapterReadWriters`:
        /// - `.partnerWrote`: partner wrote and you have not written yet
        /// - `.bothWrote`: both partners wrote
        public func matches(writers: ChapterReadWriters?) -> Bool {
            switch self {
            case .all:
                true
            case .written:
                writers != nil
            case .notWrittenYet:
                writers == nil
            case .partnerWrote:
                writers == .partner
            case .bothWrote:
                writers == .both
            }
        }
    }

    public var memory: MemoryMode
    public var mediaType: ChapterMediaTypeFilter
    public var favoritesOnly: Bool
    public var dayKey: String?
    public var placeName: String?
    /// Selected person IDs; a photo matches when all selected people appear in it.
    public var personIDs: Set<String>

    public static let none = ChapterReadFilter()

    public init(
        memory: MemoryMode = .all,
        mediaType: ChapterMediaTypeFilter = .all,
        favoritesOnly: Bool = false,
        dayKey: String? = nil,
        placeName: String? = nil,
        personIDs: Set<String> = []
    ) {
        self.memory = memory
        self.mediaType = mediaType
        self.favoritesOnly = favoritesOnly
        self.dayKey = dayKey
        self.placeName = placeName
        self.personIDs = personIDs
    }

    /// Number of active filter dimensions, shown on the top-right button
    /// ("Filter (2)").
    public var activeCount: Int {
        var count: Int = 0
        if !personIDs.isEmpty { count += 1 }
        if memory != .all { count += 1 }
        if mediaType != .all { count += 1 }
        if favoritesOnly { count += 1 }
        if dayKey != nil { count += 1 }
        if placeName != nil { count += 1 }
        return count
    }

    public var isEmpty: Bool { activeCount == 0 }

    public mutating func clear() {
        self = .none
    }

    /// Whether `photo` passes every active criterion.
    public func matches(_ photo: ChapterReadPhotoInput) -> Bool {
        if !memory.matches(writers: photo.writers) {
            return false
        }
        switch mediaType {
        case .all:
            break
        case .photos:
            if photo.isVideo { return false }
        case .videos:
            if !photo.isVideo { return false }
        }
        if favoritesOnly && !photo.isFavorite {
            return false
        }
        if let dayKey, photo.dayKey != dayKey {
            return false
        }
        if let placeName, photo.placeName != placeName {
            return false
        }
        if !personIDs.isEmpty && !personIDs.isSubset(of: photo.personIDs) {
            return false
        }
        return true
    }

    /// IDs of photos passing the filter.
    public func matchingIDs(in photos: [ChapterReadPhotoInput]) -> Set<String> {
        Set(photos.filter { (photo: ChapterReadPhotoInput) -> Bool in matches(photo) }.map(\.id))
    }
}

/// One visual block inside a day of the reading page: either a full-width
/// featured photo (with inline place, time, memories and replies below it) or
/// a pair of side-by-side photos without inline memories (mock-ups A4 and A4b).
public enum ChapterReadDayBlock: Identifiable, Equatable, Sendable {
    case featured(photoID: String)
    case pair(firstID: String, secondID: String?)

    public var id: String {
        switch self {
        case .featured(let photoID):
            return "featured.\(photoID)"
        case .pair(let firstID, let secondID):
            return "pair.\(firstID).\(secondID ?? "none")"
        }
    }

    /// Lays out a day's ordered photos:
    /// - Every photo with at least one written memory is shown large
    ///   (`.featured`) so its memories and replies sit directly below it.
    /// - When no photo in the day has memories, the first photo leads large
    ///   (`.featured`) for visual rhythm.
    /// - Consecutive photos without memories are paired 2-up (`.pair`).
    public static func arrange(_ photos: [ChapterReadPhotoInput]) -> [ChapterReadDayBlock] {
        guard !photos.isEmpty else { return [] }
        let anyHasMemory: Bool = photos.contains(where: \.hasAnyMemory)
        var blocks: [ChapterReadDayBlock] = []
        var pendingPlain: [String] = []

        func flushPlain() {
            var index: Int = 0
            while index < pendingPlain.count {
                let first: String = pendingPlain[index]
                let second: String? = (index + 1 < pendingPlain.count) ? pendingPlain[index + 1] : nil
                blocks.append(.pair(firstID: first, secondID: second))
                index += 2
            }
            pendingPlain.removeAll(keepingCapacity: true)
        }

        for (index, photo) in photos.enumerated() {
            let isFeatured: Bool = photo.hasAnyMemory || (!anyHasMemory && index == 0)
            if isFeatured {
                flushPlain()
                blocks.append(.featured(photoID: photo.id))
            } else {
                pendingPlain.append(photo.id)
            }
        }
        flushPlain()
        return blocks
    }
}

/// Tracks which day the reader is currently looking at while scrolling, so the
/// bottom "Write about <date>…" bar always names the day on screen (mock-up A4b).
public struct ChapterReadDayPosition: Equatable, Sendable {
    public let dayID: String
    public let dayKey: String?
    public let date: Date?
    public let minY: Double

    public init(dayID: String, dayKey: String?, date: Date?, minY: Double) {
        self.dayID = dayID
        self.dayKey = dayKey
        self.date = date
        self.minY = minY
    }

    /// Picks the last day whose top has scrolled above `thresholdY` (the
    /// reading anchor near the top of the viewport). Before the first day
    /// reaches `thresholdY`, returns the first day in order.
    public static func activeDay(
        in positions: [ChapterReadDayPosition],
        thresholdY: Double
    ) -> ChapterReadDayPosition? {
        guard !positions.isEmpty else { return nil }
        let passed: [ChapterReadDayPosition] = positions.filter { (pos: ChapterReadDayPosition) -> Bool in
            pos.minY.isFinite && pos.minY <= thresholdY
        }
        if let current = passed.max(by: { (lhs: ChapterReadDayPosition, rhs: ChapterReadDayPosition) -> Bool in
            lhs.minY < rhs.minY
        }) {
            return current
        }
        return positions.first
    }
}

/// Pure helpers for building concise metadata lines on the chapter reading page.
public enum ChapterReadFormatting {
    /// Joins non-empty parts with the middle dot separator used across the app.
    public static func dotJoin(_ parts: [String]) -> String {
        parts
            .map { (part: String) -> String in part.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { (part: String) -> Bool in !part.isEmpty }
            .joined(separator: " · ")
    }

    /// Distinct non-empty place names in first-visited order, capped at `limit`
    /// so a day header ("Arashiyama · 18 photos") stays readable on a phone.
    public static func dayPlaceSummary(from names: [String?], limit: Int = 2) -> String? {
        guard limit > 0 else { return nil }
        var seen: Set<String> = []
        var kept: [String] = []
        for raw in names {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { continue }
            if seen.insert(trimmed).inserted {
                kept.append(trimmed)
                if kept.count == limit { break }
            }
        }
        guard !kept.isEmpty else { return nil }
        return kept.joined(separator: " · ")
    }
}
