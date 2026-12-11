import Foundation

/// How the Chapters filter narrows photos by whether someone wrote a memory
/// on them (approved iPhone mock-up A6, 2026-12-04).
public enum ChapterMemoryFilter: String, CaseIterable, Equatable, Hashable, Sendable {
    case all
    case unwritten
    case written
}

/// How the iPhone filter sheets narrow photos by media type (`All`, `Photos`,
/// `Videos`), matching Mac's media-type filter parity (Item 85 A-19).
public enum ChapterMediaTypeFilter: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case all
    case photos
    case videos

    public var id: String { rawValue }
}

/// One calendar month chosen in the Chapters filter's Date row.
public struct ChapterDateScope: Equatable, Hashable, Sendable, Identifiable {
    public let year: Int
    public let month: Int

    public var id: String { "\(year)-\(month)" }

    public init(year: Int, month: Int) {
        self.year = year
        self.month = month
    }

    /// The first day of this month on `calendar`, for localized formatting.
    public func referenceDate(in calendar: Calendar) -> Date? {
        calendar.date(from: DateComponents(year: year, month: month, day: 1))
    }

    /// Whether `date` falls in this year and month on `calendar`.
    public func matches(_ date: Date?, calendar: Calendar) -> Bool {
        guard let date else { return false }
        let parts: DateComponents = calendar.dateComponents([.year, .month], from: date)
        return parts.year == year && parts.month == month
    }

    /// The year and month of `date` on `calendar`.
    public static func from(_ date: Date, calendar: Calendar) -> ChapterDateScope? {
        let parts: DateComponents = calendar.dateComponents([.year, .month], from: date)
        guard let year = parts.year, let month = parts.month else { return nil }
        return ChapterDateScope(year: year, month: month)
    }
}

/// Plain-value facts about one photo for evaluating `ChapterFilter` without
/// touching the store or UI frameworks.
public struct ChapterPhotoFilterFact: Equatable, Sendable {
    public let id: String
    public let date: Date?
    public let places: [String]
    public let hasWrittenMemory: Bool
    public let isFavorite: Bool
    public let personIDs: Set<String>
    public let isVideo: Bool

    public init(
        id: String,
        date: Date? = nil,
        places: [String] = [],
        hasWrittenMemory: Bool = false,
        isFavorite: Bool = false,
        personIDs: Set<String> = [],
        isVideo: Bool = false
    ) {
        self.id = id
        self.date = date
        self.places = places
        self.hasWrittenMemory = hasWrittenMemory
        self.isFavorite = isFavorite
        self.personIDs = personIDs
        self.isVideo = isVideo
    }
}

/// Plain-value facts about one chapter for evaluating `ChapterFilter`.
public struct ChapterFilterEntry: Equatable, Sendable {
    public let id: String
    public let startDate: Date?
    public let endDate: Date?
    public let places: [String]
    public let photos: [ChapterPhotoFilterFact]

    public init(
        id: String,
        startDate: Date? = nil,
        endDate: Date? = nil,
        places: [String] = [],
        photos: [ChapterPhotoFilterFact] = []
    ) {
        self.id = id
        self.startDate = startDate
        self.endDate = endDate
        self.places = places
        self.photos = photos
    }
}

/// Which chapters pass a `ChapterFilter` and how many photos match in total
/// (for the "Show N photos" action button in the filter sheet).
public struct ChapterFilterResult: Equatable, Sendable {
    public let matchingChapterIDs: [String]
    public let matchingPhotoCountByChapterID: [String: Int]
    public let matchingPhotoCount: Int

    public init(
        matchingChapterIDs: [String],
        matchingPhotoCountByChapterID: [String: Int],
        matchingPhotoCount: Int
    ) {
        self.matchingChapterIDs = matchingChapterIDs
        self.matchingPhotoCountByChapterID = matchingPhotoCountByChapterID
        self.matchingPhotoCount = matchingPhotoCount
    }
}

/// The filter criteria for the Chapters and Moments pages: people
/// (multi-select), memory state, media type, favorites only, month and place.
public struct ChapterFilter: Equatable, Hashable, Sendable {
    public var memory: ChapterMemoryFilter
    public var mediaType: ChapterMediaTypeFilter
    public var favoritesOnly: Bool
    public var date: ChapterDateScope?
    public var place: String?
    /// Selected person IDs; a photo matches when all selected people appear in it.
    public var personIDs: Set<String>

    public static let none = ChapterFilter()

    public init(
        memory: ChapterMemoryFilter = .all,
        mediaType: ChapterMediaTypeFilter = .all,
        favoritesOnly: Bool = false,
        date: ChapterDateScope? = nil,
        place: String? = nil,
        personIDs: Set<String> = []
    ) {
        self.memory = memory
        self.mediaType = mediaType
        self.favoritesOnly = favoritesOnly
        self.date = date
        self.place = place
        self.personIDs = personIDs
    }

    /// How many filter criteria are turned on, for the "Filter (N)" badge.
    public var activeCount: Int {
        var count = 0
        if !personIDs.isEmpty { count += 1 }
        if memory != .all { count += 1 }
        if mediaType != .all { count += 1 }
        if favoritesOnly { count += 1 }
        if date != nil { count += 1 }
        if normalizedPlace != nil { count += 1 }
        return count
    }

    public var isActive: Bool { activeCount > 0 }

    public mutating func clear() {
        self = .none
    }

    private var normalizedPlace: String? {
        guard let place else { return nil }
        let trimmed: String = place.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Whether one photo satisfies every active criterion.
    public func matches(photo: ChapterPhotoFilterFact, calendar: Calendar = .autoupdatingCurrent) -> Bool {
        switch memory {
        case .all:
            break
        case .unwritten:
            if photo.hasWrittenMemory { return false }
        case .written:
            if !photo.hasWrittenMemory { return false }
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

        if let date, !date.matches(photo.date, calendar: calendar) {
            return false
        }

        if let target = normalizedPlace {
            let found: Bool = photo.places.contains { (candidate: String) -> Bool in
                candidate.trimmingCharacters(in: .whitespacesAndNewlines) == target
            }
            if !found { return false }
        }

        if !personIDs.isEmpty && !personIDs.isSubset(of: photo.personIDs) {
            return false
        }

        return true
    }

    /// Evaluates this filter against `entries`, keeping input order and
    /// counting matching photos per chapter and overall.
    public func evaluate(
        entries: [ChapterFilterEntry],
        calendar: Calendar = .autoupdatingCurrent
    ) -> ChapterFilterResult {
        guard isActive else {
            var counts: [String: Int] = [:]
            var total = 0
            for entry in entries {
                let count: Int = entry.photos.count
                counts[entry.id] = count
                total += count
            }
            return ChapterFilterResult(
                matchingChapterIDs: entries.map(\.id),
                matchingPhotoCountByChapterID: counts,
                matchingPhotoCount: total
            )
        }

        var chapterIDs: [String] = []
        var counts: [String: Int] = [:]
        var total = 0
        for entry in entries {
            let count: Int = entry.photos.reduce(0) { (sum: Int, photo: ChapterPhotoFilterFact) -> Int in
                matches(photo: photo, calendar: calendar) ? sum + 1 : sum
            }
            if count > 0 {
                chapterIDs.append(entry.id)
                counts[entry.id] = count
                total += count
            }
        }
        return ChapterFilterResult(
            matchingChapterIDs: chapterIDs,
            matchingPhotoCountByChapterID: counts,
            matchingPhotoCount: total
        )
    }

    /// Distinct calendar months present across `entries`, newest first.
    public static func availableDates(
        in entries: [ChapterFilterEntry],
        calendar: Calendar = .autoupdatingCurrent
    ) -> [ChapterDateScope] {
        var seen: Set<ChapterDateScope> = []
        for entry in entries {
            var entryHadPhotoDate = false
            for photo in entry.photos {
                if let date = photo.date, let scope = ChapterDateScope.from(date, calendar: calendar) {
                    seen.insert(scope)
                    entryHadPhotoDate = true
                }
            }
            if !entryHadPhotoDate, let start = entry.startDate, let scope = ChapterDateScope.from(start, calendar: calendar) {
                seen.insert(scope)
            }
        }
        return seen.sorted { (lhs: ChapterDateScope, rhs: ChapterDateScope) -> Bool in
            if lhs.year != rhs.year { return lhs.year > rhs.year }
            return lhs.month > rhs.month
        }
    }

    /// Distinct place names present across `entries`, in first-seen chapter order.
    public static func availablePlaces(in entries: [ChapterFilterEntry]) -> [String] {
        var seen: Set<String> = []
        var ordered: [String] = []
        func record(_ raw: String) {
            let trimmed: String = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return }
            ordered.append(trimmed)
        }
        for entry in entries {
            for place in entry.places {
                record(place)
            }
            for photo in entry.photos {
                for place in photo.places {
                    record(place)
                }
            }
        }
        return ordered
    }
}

/// Pure formatting and geometry helpers for the Chapters card layout, shared
/// across tests without UI dependencies.
public enum ChapterCardPresentation {
    /// One print in the stacked three-photo cover on a chapter card, drawn in
    /// back-to-front order (last entry is the front cover).
    public struct PrintPlacement: Equatable, Sendable {
        /// Index into `coverPhotoIDs` (0 is the primary front cover).
        public let coverIndex: Int
        public let offsetX: Double
        public let offsetY: Double
        public let rotationDegrees: Double
        public let widthScale: Double
        public let heightScale: Double

        public init(
            coverIndex: Int,
            offsetX: Double,
            offsetY: Double,
            rotationDegrees: Double,
            widthScale: Double = 1,
            heightScale: Double = 1
        ) {
            self.coverIndex = coverIndex
            self.offsetX = offsetX
            self.offsetY = offsetY
            self.rotationDegrees = rotationDegrees
            self.widthScale = widthScale
            self.heightScale = heightScale
        }
    }

    /// Joins distinct non-empty cities with an arrow ("Kyoto → Osaka"), or
    /// returns nil when there are none.
    public static func citiesLine(_ cityNames: [String]) -> String? {
        var seen: Set<String> = []
        let cleaned: [String] = cityNames.compactMap { (name: String) -> String? in
            let trimmed: String = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return nil }
            return trimmed
        }
        guard !cleaned.isEmpty else { return nil }
        return cleaned.joined(separator: " → ")
    }

    /// Back-to-front placements for 1 to 3 stacked prints, matching the
    /// staggered paper stack in mock-up A3 / N2.
    public static func printPlacements(count: Int) -> [PrintPlacement] {
        switch count {
        case ...0:
            return []
        case 1:
            return [
                PrintPlacement(coverIndex: 0, offsetX: 0, offsetY: 0, rotationDegrees: -1.5),
            ]
        case 2:
            return [
                PrintPlacement(coverIndex: 1, offsetX: -5, offsetY: -3, rotationDegrees: -4.5, widthScale: 0.94, heightScale: 0.94),
                PrintPlacement(coverIndex: 0, offsetX: 4, offsetY: 3, rotationDegrees: 1.5),
            ]
        default:
            return [
                PrintPlacement(coverIndex: 1, offsetX: -7, offsetY: -4, rotationDegrees: -5.0, widthScale: 0.92, heightScale: 0.92),
                PrintPlacement(coverIndex: 2, offsetX: 7, offsetY: 6, rotationDegrees: 4.0, widthScale: 0.92, heightScale: 0.92),
                PrintPlacement(coverIndex: 0, offsetX: 0, offsetY: 0, rotationDegrees: -0.8),
            ]
        }
    }
}
