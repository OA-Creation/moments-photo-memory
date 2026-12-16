import Foundation

/// Photo library access as the iPhone Recent page reads it (mock-ups A1, C4,
/// C5), independent of PhotoKit so the presentation rules run in `MomentsCore`.
public enum RecentPhotoAuthorization: String, Equatable, Hashable, Sendable {
    case notDetermined
    case authorized
    case limited
    case denied
    case restricted

    /// True when the page can read and group photos from the phone's library.
    public var canShowPhotos: Bool {
        self == .authorized || self == .limited
    }

    /// True only when access is `.limited` (mock-up C4). Never shown for
    /// `.authorized`.
    public var showsLimitedNotice: Bool {
        self == .limited
    }

    /// True when Photos access is blocked (`.denied` or `.restricted`,
    /// mock-up C5).
    public var showsDeniedNotice: Bool {
        self == .denied || self == .restricted
    }

    /// True when the app may ask the system for Photos access for the first
    /// time.
    public var needsRequest: Bool {
        self == .notDetermined
    }

    /// True when the Recent page should present the gentle explanation card
    /// before triggering the system Photos permission sheet.
    public var showsSoftPrompt: Bool {
        self == .notDetermined
    }
}

/// Who wrote a memory on a photo (mock-up A1): terracotta for me, plum for my
/// partner, half-and-half for both, or none when nobody has written yet.
public enum RecentPhotoWriter: String, Equatable, Hashable, Sendable {
    case none
    case me
    case partner
    case both

    public static func resolve(hasOwnMemory: Bool, hasPartnerMemory: Bool) -> RecentPhotoWriter {
        switch (hasOwnMemory, hasPartnerMemory) {
        case (true, true): return .both
        case (true, false): return .me
        case (false, true): return .partner
        case (false, false): return .none
        }
    }
}

/// One person shown in the horizontal avatar strip below the "Recent" heading
/// (mock-up A1).
public struct RecentPersonItem: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let photoCount: Int
    /// Shared library photo ID used for the person's face crop, if available.
    public let avatarPhotoID: String?
    /// Optional local PhotoKit asset ID when no shared library crop exists.
    public let avatarLocalAssetID: String?
    /// Optional on-disk synced avatar JPEG (`PersonAvatarFiles`), preferred when present.
    public let avatarFileURL: URL?

    public init(
        id: String,
        name: String,
        photoCount: Int = 0,
        avatarPhotoID: String? = nil,
        avatarLocalAssetID: String? = nil,
        avatarFileURL: URL? = nil
    ) {
        self.id = id
        self.name = name
        self.photoCount = max(0, photoCount)
        self.avatarPhotoID = avatarPhotoID
        self.avatarLocalAssetID = avatarLocalAssetID
        self.avatarFileURL = avatarFileURL
    }
}

/// Layout model for the people strip at the top of Recent (mock-up A1).
/// Hidden cleanly when there are no people so no empty container appears.
public struct RecentPeopleStripModel: Equatable, Hashable, Sendable {
    public static let defaultMaxVisible = 12

    public let visiblePeople: [RecentPersonItem]
    public let totalCount: Int

    public var isVisible: Bool { totalCount > 0 }
    public var showsAllTile: Bool { totalCount > 0 }

    public init(visiblePeople: [RecentPersonItem], totalCount: Int) {
        self.visiblePeople = visiblePeople
        self.totalCount = max(0, totalCount)
    }

    /// Deduplicates by ID, filters out blank names, orders by photo count
    /// descending (then name, then ID), and caps visible circles.
    public static func build(
        from people: [RecentPersonItem],
        maxVisible: Int = defaultMaxVisible
    ) -> RecentPeopleStripModel {
        var seen: Set<String> = []
        let cleaned: [RecentPersonItem] = people.compactMap { (person: RecentPersonItem) -> RecentPersonItem? in
            let trimmed: String = person.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(person.id).inserted else { return nil }
            return RecentPersonItem(
                id: person.id,
                name: trimmed,
                photoCount: person.photoCount,
                avatarPhotoID: person.avatarPhotoID,
                avatarLocalAssetID: person.avatarLocalAssetID,
                avatarFileURL: person.avatarFileURL
            )
        }
        let sorted: [RecentPersonItem] = cleaned.sorted { (lhs: RecentPersonItem, rhs: RecentPersonItem) -> Bool in
            if lhs.photoCount != rhs.photoCount { return lhs.photoCount > rhs.photoCount }
            if lhs.name != rhs.name { return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending }
            return lhs.id < rhs.id
        }
        let limit: Int = max(0, maxVisible)
        return RecentPeopleStripModel(
            visiblePeople: Array(sorted.prefix(limit)),
            totalCount: sorted.count
        )
    }
}

/// One photo shown in the stage-2 day-grouped Recent feed, backed either by a
/// local iPhone Photos asset, a shared chapter photo, or both.
public struct RecentLocalPhoto: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    /// Local PhotoKit `localIdentifier` when read from Apple Photos on this iPhone.
    public let localAssetID: String?
    /// Matching photo ID in `ChapterShelf` / SwiftData when part of a chapter.
    public let libraryPhotoID: String?
    public let date: Date?
    public let chapterID: String?
    public let chapterName: String?
    public let writers: RecentPhotoWriter
    /// Optional person IDs appearing in this photo, for people-strip filtering.
    public let personIDs: Set<String>

    public init(
        id: String,
        localAssetID: String? = nil,
        libraryPhotoID: String? = nil,
        date: Date?,
        chapterID: String? = nil,
        chapterName: String? = nil,
        writers: RecentPhotoWriter = .none,
        personIDs: Set<String> = []
    ) {
        self.id = id
        self.localAssetID = localAssetID
        self.libraryPhotoID = libraryPhotoID
        self.date = date
        self.chapterID = chapterID
        self.chapterName = chapterName
        self.writers = writers
        self.personIDs = personIDs
    }
}

/// One big photo on the left and up to two smaller photos stacked on the right
/// (mock-up A1), with `overflowCount` (`+N`) rendered on the bottom-right tile
/// whenever a day has more than 3 photos.
public struct RecentDayCollage: Equatable, Hashable, Sendable {
    public let lead: RecentLocalPhoto
    public let secondaryTop: RecentLocalPhoto?
    public let secondaryBottom: RecentLocalPhoto?
    public let overflowCount: Int

    public init(photos: [RecentLocalPhoto]) {
        precondition(!photos.isEmpty, "RecentDayCollage requires at least one photo")
        self.lead = photos[0]
        self.secondaryTop = photos.count > 1 ? photos[1] : nil
        self.secondaryBottom = photos.count > 2 ? photos[2] : nil
        self.overflowCount = max(0, photos.count - 3)
    }
}

/// One calendar day in the stage-2 Recent feed (mock-up A1).
public struct RecentDayGroup: Identifiable, Equatable, Hashable, Sendable {
    /// Stable `yyyy-MM-dd` day key matching `PhotoNoteDay`.
    public let dayKey: String
    /// Start of the calendar day.
    public let date: Date
    public let photos: [RecentLocalPhoto]
    public let collage: RecentDayCollage
    /// Chapter this day belongs to (when any photo in the day belongs to one).
    public let chapterID: String?
    public let chapterName: String?
    /// Saved single-day memory text for this day, trimmed; nil when unwritten.
    public let dayMemory: String?

    public var id: String { dayKey }
    public var totalCount: Int { photos.count }

    public init(
        dayKey: String,
        date: Date,
        photos: [RecentLocalPhoto],
        chapterID: String? = nil,
        chapterName: String? = nil,
        dayMemory: String? = nil
    ) {
        self.dayKey = dayKey
        self.date = date
        self.photos = photos
        self.collage = RecentDayCollage(photos: photos)
        self.chapterID = chapterID
        self.chapterName = chapterName
        self.dayMemory = dayMemory
    }
}

/// How a day group's date title is formatted relative to `now` (mock-up A1:
/// "Today, Dec 3 Thu · 6 photos", "Yesterday…", or month/day/weekday).
public enum RecentDayHeadingKind: Equatable, Hashable, Sendable {
    case today
    case yesterday
    case sameYear
    case otherYear
}

/// Pure grouping, collage, day-key, and heading rules for stage 2 of the
/// iPhone Recent page (mock-ups A1, B4, C4, C5).
public enum RecentStage2Feed {
    public static let defaultMaxDays = 60
    /// Tolerance beyond `now` (24 hours) before a calendar day is treated as
    /// a clock-corrupted future date and demoted below normal recent days.
    public static let futureDateToleranceSeconds: TimeInterval = 86_400

    /// Stable `yyyy-MM-dd` day key in `calendar`.
    public static func dayKey(for date: Date, calendar: Calendar = .autoupdatingCurrent) -> String {
        let parts: DateComponents = calendar.dateComponents([.year, .month, .day], from: date)
        let year: Int = parts.year ?? 0
        let month: Int = parts.month ?? 1
        let day: Int = parts.day ?? 1
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    /// Classifies a day's date relative to `now` using `Calendar` (never
    /// `Date >= Date` or `Date <= Date`).
    public static func headingKind(
        for date: Date,
        relativeTo now: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> RecentDayHeadingKind {
        if calendar.isDate(date, inSameDayAs: now) {
            return .today
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return .yesterday
        }
        if calendar.component(.year, from: date) == calendar.component(.year, from: now) {
            return .sameYear
        }
        return .otherYear
    }

    /// Groups dated photos into day cards, newest day first, with 1-big +
    /// 2-small collage slots, overflow count `+N`, chapter ownership, and any
    /// saved day memories. Undated photos are omitted from day groups.
    /// Anomalous future-dated groups (`dayStart > now + 24h`, such as broken
    /// camera clock / 2038 EXIF timestamps) are demoted below normal recent
    /// days so they never hijack the top of Recent.
    public static func groupByDay(
        photos: [RecentLocalPhoto],
        dayMemories: [String: String] = [:],
        filterPersonID: String? = nil,
        calendar: Calendar = .autoupdatingCurrent,
        maxDays: Int = defaultMaxDays,
        now: Date = .now
    ) -> [RecentDayGroup] {
        guard maxDays > 0 else { return [] }
        var seenIDs: Set<String> = []
        var grouped: [String: (dayStart: Date, photos: [RecentLocalPhoto])] = [:]

        for photo in photos {
            guard let date = photo.date else { continue }
            if let filterPersonID, !photo.personIDs.contains(filterPersonID) { continue }
            guard seenIDs.insert(photo.id).inserted else { continue }
            let key: String = dayKey(for: date, calendar: calendar)
            let dayStart: Date = calendar.startOfDay(for: date)
            if var entry = grouped[key] {
                entry.photos.append(photo)
                grouped[key] = entry
            } else {
                grouped[key] = (dayStart: dayStart, photos: [photo])
            }
        }

        let futureCutoff: Date = now.addingTimeInterval(futureDateToleranceSeconds)
        let orderedKeys: [String] = grouped.keys.sorted { (lhs: String, rhs: String) -> Bool in
            let leftDate: Date = grouped[lhs]?.dayStart ?? .distantPast
            let rightDate: Date = grouped[rhs]?.dayStart ?? .distantPast
            let leftIsFuture: Bool = futureCutoff < leftDate
            let rightIsFuture: Bool = futureCutoff < rightDate
            if leftIsFuture != rightIsFuture {
                return !leftIsFuture
            }
            if leftDate != rightDate {
                return rightDate < leftDate
            }
            return lhs > rhs
        }

        return orderedKeys.prefix(maxDays).compactMap { (key: String) -> RecentDayGroup? in
            guard let entry = grouped[key], !entry.photos.isEmpty else { return nil }
            let sortedPhotos: [RecentLocalPhoto] = entry.photos.sorted { (lhs: RecentLocalPhoto, rhs: RecentLocalPhoto) -> Bool in
                let leftDate: Date = lhs.date ?? .distantPast
                let rightDate: Date = rhs.date ?? .distantPast
                if leftDate != rightDate {
                    return rightDate < leftDate
                }
                return lhs.id < rhs.id
            }
            let chapter: (id: String, name: String)? = dominantChapter(in: sortedPhotos)
            let trimmedMemory: String? = dayMemories[key]?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let memory: String? = (trimmedMemory?.isEmpty == false) ? trimmedMemory : nil
            return RecentDayGroup(
                dayKey: key,
                date: entry.dayStart,
                photos: sortedPhotos,
                chapterID: chapter?.id,
                chapterName: chapter?.name,
                dayMemory: memory
            )
        }
    }

    /// Resolves which chapter a day belongs to: the chapter with the most
    /// photos on that day, breaking ties by the newest photo's chapter.
    private static func dominantChapter(in photos: [RecentLocalPhoto]) -> (id: String, name: String)? {
        var counts: [String: Int] = [:]
        var names: [String: String] = [:]
        var order: [String] = []
        for photo in photos {
            guard let chapterID = photo.chapterID,
                  let chapterName = photo.chapterName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !chapterID.isEmpty, !chapterName.isEmpty else { continue }
            if counts[chapterID] == nil {
                order.append(chapterID)
                names[chapterID] = chapterName
            }
            counts[chapterID, default: 0] += 1
        }
        guard let bestID = order.max(by: { (lhs: String, rhs: String) -> Bool in
            let leftCount: Int = counts[lhs] ?? 0
            let rightCount: Int = counts[rhs] ?? 0
            if leftCount != rightCount { return leftCount < rightCount }
            // Earlier in `order` wins ties (so rhs is NOT strictly greater).
            return false
        }), let bestName = names[bestID] else {
            return nil
        }
        return (id: bestID, name: bestName)
    }
}
