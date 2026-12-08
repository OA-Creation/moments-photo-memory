import Foundation

/// What kind of partner activity appears in the Recent tab's "What's new" card.
public enum RecentActivityKind: String, Equatable, Hashable, Sendable {
    /// The other person wrote a memory on a photo.
    case memory
    /// The other person commented on this person's memory.
    case comment
    /// The other person replied to this person's comment.
    case reply
}

/// One piece of writing on a photo inside a shared chapter, passed as plain
/// values so the Recent tab's selection and grouping rules run without
/// SwiftData or Apple UI frameworks.
public struct RecentActivityInput: Equatable, Hashable, Sendable {
    /// Stable record identifier (memory ID for `.memory`, comment ID for `.comment`/`.reply`).
    public let id: String
    public let kind: RecentActivityKind
    /// True when authored by the person using this device; own writes stay out
    /// of "What's new".
    public let isOwn: Bool
    public let chapterID: String
    public let chapterName: String
    public let photoID: String
    /// The memory to jump to when opened (its own ID for `.memory`, or the
    /// memory a comment/reply sits under).
    public let memoryID: String
    public let text: String
    /// When the memory or comment was written; nil when the layer above does
    /// not carry a timestamp yet.
    public let writtenAt: Date?
    /// Fallback date used only for ordering when `writtenAt` is nil (for
    /// example the photo's capture date). Never shown as the written time.
    public let sortDate: Date?

    public init(
        id: String,
        kind: RecentActivityKind,
        isOwn: Bool,
        chapterID: String,
        chapterName: String,
        photoID: String,
        memoryID: String,
        text: String,
        writtenAt: Date? = nil,
        sortDate: Date? = nil
    ) {
        self.id = id
        self.kind = kind
        self.isOwn = isOwn
        self.chapterID = chapterID
        self.chapterName = chapterName
        self.photoID = photoID
        self.memoryID = memoryID
        self.text = text
        self.writtenAt = writtenAt
        self.sortDate = sortDate
    }

    var effectiveOrderDate: Date {
        writtenAt ?? sortDate ?? .distantPast
    }
}

/// One photo in a shared chapter, reduced to what the "Not written yet" strip
/// needs.
public struct RecentPhotoInput: Equatable, Hashable, Sendable {
    public let id: String
    /// True when the photo already has at least one non-empty memory from
    /// either person, matching the Mac app's "Not written yet" rule.
    public let hasWrittenMemory: Bool

    public init(id: String, hasWrittenMemory: Bool) {
        self.id = id
        self.hasWrittenMemory = hasWrittenMemory
    }
}

/// One shared chapter with its photos in reading order.
public struct RecentChapterInput: Equatable, Hashable, Sendable {
    public let chapterID: String
    public let chapterName: String
    public let photos: [RecentPhotoInput]

    public init(chapterID: String, chapterName: String, photos: [RecentPhotoInput]) {
        self.chapterID = chapterID
        self.chapterName = chapterName
        self.photos = photos
    }
}

/// One row inside the "What's new" card (mock-up A2): either a single partner
/// memory/comment or a folded summary of several older entries in one chapter.
public enum RecentUpdateRow: Identifiable, Equatable, Hashable, Sendable {
    public struct Single: Equatable, Hashable, Sendable {
        public let id: String
        public let kind: RecentActivityKind
        public let chapterID: String
        public let chapterName: String
        public let photoID: String
        public let memoryID: String
        /// First non-empty line of what the other person wrote.
        public let preview: String
        public let date: Date?
        public let isUnread: Bool

        public init(
            id: String,
            kind: RecentActivityKind,
            chapterID: String,
            chapterName: String,
            photoID: String,
            memoryID: String,
            preview: String,
            date: Date?,
            isUnread: Bool
        ) {
            self.id = id
            self.kind = kind
            self.chapterID = chapterID
            self.chapterName = chapterName
            self.photoID = photoID
            self.memoryID = memoryID
            self.preview = preview
            self.date = date
            self.isUnread = isUnread
        }
    }

    public struct ChapterSummary: Equatable, Hashable, Sendable {
        public let chapterID: String
        public let chapterName: String
        public let photoID: String
        public let count: Int
        public let date: Date?
        public let isUnread: Bool
        public let itemIDs: [String]

        public init(
            chapterID: String,
            chapterName: String,
            photoID: String,
            count: Int,
            date: Date?,
            isUnread: Bool,
            itemIDs: [String]
        ) {
            self.chapterID = chapterID
            self.chapterName = chapterName
            self.photoID = photoID
            self.count = count
            self.date = date
            self.isUnread = isUnread
            self.itemIDs = itemIDs
        }
    }

    case single(Single)
    case chapterSummary(ChapterSummary)

    public var id: String {
        switch self {
        case .single(let item):
            return "single:\(item.kind.rawValue):\(item.id)"
        case .chapterSummary(let summary):
            return "summary:\(summary.chapterID)"
        }
    }

    public var photoID: String {
        switch self {
        case .single(let item): return item.photoID
        case .chapterSummary(let summary): return summary.photoID
        }
    }

    public var date: Date? {
        switch self {
        case .single(let item): return item.date
        case .chapterSummary(let summary): return summary.date
        }
    }

    public var isUnread: Bool {
        switch self {
        case .single(let item): return item.isUnread
        case .chapterSummary(let summary): return summary.isUnread
        }
    }

    public var chapterID: String {
        switch self {
        case .single(let item): return item.chapterID
        case .chapterSummary(let summary): return summary.chapterID
        }
    }

    /// Record IDs to mark read when this row is tapped.
    public var itemIDs: [String] {
        switch self {
        case .single(let item): return [item.id]
        case .chapterSummary(let summary): return summary.itemIDs
        }
    }
}

/// One card in the horizontal "Not written yet" strip (mock-up A2).
public struct RecentUnwrittenChapter: Identifiable, Equatable, Hashable, Sendable {
    public let chapterID: String
    public let chapterName: String
    /// First photo in this chapter without a written memory, shown on the card
    /// and opened when the card is tapped.
    public let photoID: String
    public let unwrittenCount: Int

    public var id: String { chapterID }

    public init(chapterID: String, chapterName: String, photoID: String, unwrittenCount: Int) {
        self.chapterID = chapterID
        self.chapterName = chapterName
        self.photoID = photoID
        self.unwrittenCount = unwrittenCount
    }
}

/// Floating glass banner shown above the tab bar when the other person writes
/// new memories while the app is open (mock-up A1/N1, motion spec 6.6).
public struct RecentPartnerArrival: Equatable, Hashable, Sendable {
    public let count: Int
    public let photoID: String
    public let memoryID: String
    public let chapterID: String

    public init(count: Int, photoID: String, memoryID: String, chapterID: String) {
        self.count = count
        self.photoID = photoID
        self.memoryID = memoryID
        self.chapterID = chapterID
    }
}

/// How a timestamp on a "What's new" row is formatted using the system's
/// locale formatters.
public enum RecentTimestampStyle: Equatable, Hashable, Sendable {
    /// Recent hours or earlier today: relative time ("2 hours ago", "Just now").
    case relative
    /// Yesterday in the person's calendar ("Yesterday").
    case yesterday
    /// Earlier this calendar year: month and day ("Nov 30").
    case monthDay
    /// Earlier calendar year: abbreviated date with year.
    case yearMonthDay
}

/// Pure rules for the iPhone Recent page in stage 1 (mock-up A2): which partner
/// updates enter "What's new", how older entries fold by chapter, which
/// chapters appear in "Not written yet", and when newly arrived partner
/// memories raise the floating banner.
public struct RecentFeed: Equatable, Sendable {
    /// Default cap on rows in the "What's new" card, matching mock-up A2 so
    /// both "What's new" and "Not written yet" sit together on one screen.
    public static let defaultMaxUpdateRows = 3
    /// When more than `maxUpdateRows` partner items exist, this many newest
    /// items stay individual rows before the rest fold by chapter.
    public static let defaultIndividualLead = 2
    /// How long the floating partner-arrival bar stays before fading out
    /// (motion spec 6.6: 4 seconds).
    public static let toastLifetime: Double = 4.0

    public let updates: [RecentUpdateRow]
    public let unwritten: [RecentUnwrittenChapter]

    public var isEmpty: Bool {
        updates.isEmpty && unwritten.isEmpty
    }

    public init(updates: [RecentUpdateRow], unwritten: [RecentUnwrittenChapter]) {
        self.updates = updates
        self.unwritten = unwritten
    }

    /// Builds the stage-1 Recent feed from plain inputs.
    ///
    /// Selection and ordering rules for "What's new":
    /// 1. Only partner-authored entries (`!isOwn`) with non-empty text qualify.
    /// 2. Duplicate `(kind, id)` entries are dropped, keeping the first seen.
    /// 3. Entries are sorted newest-first by `writtenAt` (falling back to
    ///    `sortDate` when `writtenAt` is unavailable), with stable ID ties.
    /// 4. If total entries are within `maxUpdateRows`, every entry stays an
    ///    individual row. Otherwise, the newest `individualLead` entries stay
    ///    individual rows and the remaining entries group by chapter (newest
    ///    chapter first): a chapter with 2+ remaining entries folds into a
    ///    summary row, while a chapter with 1 stays an individual row, up to
    ///    `maxUpdateRows` total rows.
    public static func build(
        activities: [RecentActivityInput],
        chapters: [RecentChapterInput],
        readIDs: Set<String> = [],
        readBefore: Date? = nil,
        maxUpdateRows: Int = defaultMaxUpdateRows,
        individualLead: Int = defaultIndividualLead
    ) -> RecentFeed {
        let updates: [RecentUpdateRow] = buildUpdates(
            activities: activities,
            readIDs: readIDs,
            readBefore: readBefore,
            maxRows: max(0, maxUpdateRows),
            individualLead: max(0, individualLead)
        )
        let unwritten: [RecentUnwrittenChapter] = buildUnwritten(chapters: chapters)
        return RecentFeed(updates: updates, unwritten: unwritten)
    }

    /// Returns the first non-empty line of `text`, trimmed of surrounding
    /// whitespace, for the single-line preview under a "What's new" row.
    public static func previewLine(_ text: String) -> String {
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed: String = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return ""
    }

    /// Every non-empty partner memory ID currently in `activities`, used as the
    /// baseline for detecting newly arrived partner memories.
    public static func partnerMemoryIDs(in activities: [RecentActivityInput]) -> Set<String> {
        var ids: Set<String> = []
        for item in activities where item.kind == .memory && !item.isOwn {
            if !previewLine(item.text).isEmpty {
                ids.insert(item.id)
            }
        }
        return ids
    }

    /// Detects partner memories that arrived after `previousIDs` was recorded.
    /// Returns nil on the initial build (`previousIDs == nil`) so existing
    /// memories at launch never flash the floating banner.
    public static func detectNewPartnerMemories(
        previousIDs: Set<String>?,
        current activities: [RecentActivityInput]
    ) -> RecentPartnerArrival? {
        guard let previousIDs else { return nil }
        var seen: Set<String> = []
        let fresh: [RecentActivityInput] = activities.filter { (item: RecentActivityInput) -> Bool in
            guard item.kind == .memory,
                  !item.isOwn,
                  !previousIDs.contains(item.id),
                  !previewLine(item.text).isEmpty else { return false }
            return seen.insert(item.id).inserted
        }
        guard !fresh.isEmpty else { return nil }
        let ordered: [RecentActivityInput] = sortNewestFirst(fresh)
        guard let newest = ordered.first else { return nil }
        return RecentPartnerArrival(
            count: ordered.count,
            photoID: newest.photoID,
            memoryID: newest.memoryID,
            chapterID: newest.chapterID
        )
    }

    /// Chooses how a row's timestamp should be formatted relative to `now`.
    /// Uses `TimeInterval` and `Calendar` (never `Date >= Date` / `Date <= Date`).
    public static func timestampStyle(
        for date: Date,
        relativeTo now: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> RecentTimestampStyle {
        let elapsed: TimeInterval = now.timeIntervalSince(date)
        if elapsed >= 0 && elapsed < 6 * 3600 {
            return .relative
        }
        if calendar.isDate(date, inSameDayAs: now) {
            return .relative
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return .yesterday
        }
        if calendar.component(.year, from: date) == calendar.component(.year, from: now) {
            return .monthDay
        }
        return .yearMonthDay
    }

    // MARK: - Private helpers

    private static func buildUpdates(
        activities: [RecentActivityInput],
        readIDs: Set<String>,
        readBefore: Date?,
        maxRows: Int,
        individualLead: Int
    ) -> [RecentUpdateRow] {
        guard maxRows > 0 else { return [] }
        var seen: Set<String> = []
        let partnerItems: [RecentActivityInput] = activities.filter { (item: RecentActivityInput) -> Bool in
            guard !item.isOwn, !previewLine(item.text).isEmpty else { return false }
            return seen.insert("\(item.kind.rawValue)|\(item.id)").inserted
        }
        guard !partnerItems.isEmpty else { return [] }
        let ordered: [RecentActivityInput] = sortNewestFirst(partnerItems)

        func isUnread(_ item: RecentActivityInput) -> Bool {
            if readIDs.contains(item.id) { return false }
            if let readBefore, let writtenAt = item.writtenAt, writtenAt < readBefore {
                return false
            }
            return true
        }

        func makeSingle(_ item: RecentActivityInput) -> RecentUpdateRow {
            .single(RecentUpdateRow.Single(
                id: item.id,
                kind: item.kind,
                chapterID: item.chapterID,
                chapterName: item.chapterName,
                photoID: item.photoID,
                memoryID: item.memoryID,
                preview: previewLine(item.text),
                date: item.writtenAt,
                isUnread: isUnread(item)
            ))
        }

        if ordered.count <= maxRows {
            return ordered.map(makeSingle)
        }

        let leadCount: Int = min(individualLead, maxRows)
        var rows: [RecentUpdateRow] = ordered.prefix(leadCount).map(makeSingle)
        let remainingSlots: Int = maxRows - rows.count
        guard remainingSlots > 0 else { return rows }

        let tail = ordered.dropFirst(leadCount)
        var chapterOrder: [String] = []
        var grouped: [String: [RecentActivityInput]] = [:]
        for item in tail {
            if grouped[item.chapterID] == nil {
                chapterOrder.append(item.chapterID)
            }
            grouped[item.chapterID, default: []].append(item)
        }

        for chapterID in chapterOrder.prefix(remainingSlots) {
            guard let items = grouped[chapterID], let newest = items.first else { continue }
            if items.count == 1 {
                rows.append(makeSingle(newest))
            } else {
                let newestDate: Date? = items.compactMap(\.writtenAt).max { (lhs: Date, rhs: Date) -> Bool in
                    lhs < rhs
                }
                rows.append(.chapterSummary(RecentUpdateRow.ChapterSummary(
                    chapterID: chapterID,
                    chapterName: newest.chapterName,
                    photoID: newest.photoID,
                    count: items.count,
                    date: newestDate,
                    isUnread: items.contains(where: isUnread),
                    itemIDs: items.map(\.id)
                )))
            }
        }
        return rows
    }

    private static func buildUnwritten(chapters: [RecentChapterInput]) -> [RecentUnwrittenChapter] {
        chapters.compactMap { (chapter: RecentChapterInput) -> RecentUnwrittenChapter? in
            let unwrittenPhotos: [RecentPhotoInput] = chapter.photos.filter { (photo: RecentPhotoInput) -> Bool in
                !photo.hasWrittenMemory
            }
            guard let first = unwrittenPhotos.first else { return nil }
            return RecentUnwrittenChapter(
                chapterID: chapter.chapterID,
                chapterName: chapter.chapterName,
                photoID: first.id,
                unwrittenCount: unwrittenPhotos.count
            )
        }
    }

    private static func sortNewestFirst(_ items: [RecentActivityInput]) -> [RecentActivityInput] {
        items.sorted { (lhs: RecentActivityInput, rhs: RecentActivityInput) -> Bool in
            let leftDate: Date = lhs.effectiveOrderDate
            let rightDate: Date = rhs.effectiveOrderDate
            if leftDate != rightDate {
                return rightDate < leftDate
            }
            if lhs.id != rhs.id {
                return lhs.id > rhs.id
            }
            return lhs.kind.rawValue < rhs.kind.rawValue
        }
    }
}
