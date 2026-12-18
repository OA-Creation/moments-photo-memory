import Foundation

// A memory book: one chapter's photos with what the two people wrote about
// them, laid out as a printable PDF or a Markdown folder. These types hold
// only words, dates and place names; the app fills them from its store and
// draws the pages. Nothing here knows coordinates, file names or paths.

/// A memory about a whole chapter or a whole day.
public struct MemoryBookNote: Equatable, Sendable {
    public var text: String
    /// Written by the person using this Mac (`false`: by the other person).
    public var isOwn: Bool
    /// When `false`, the layout omits the trailing `" — <author>"` byline
    /// (used for auto-generated summaries such as Year Footprints).
    public var showsAuthor: Bool

    public init(text: String, isOwn: Bool, showsAuthor: Bool = true) {
        self.text = text
        self.isOwn = isOwn
        self.showsAuthor = showsAuthor
    }
}

/// A comment under a photo's memory.
public struct MemoryBookComment: Equatable, Sendable {
    public var text: String
    public var isOwn: Bool
    /// 0 for a comment on the memory, 1 for an answer to a comment.
    public var depth: Int

    public init(text: String, isOwn: Bool, depth: Int = 0) {
        self.text = text
        self.isOwn = isOwn
        self.depth = depth
    }
}

/// One person's memory of a photo, with the comments under it.
public struct MemoryBookMemory: Equatable, Sendable {
    public var text: String
    public var isOwn: Bool
    public var comments: [MemoryBookComment]
    /// True when this entry came from a `VoiceMemory.transcript`, so PDF and
    /// Markdown render it with a light voice-quote style.
    public var isVoiceTranscript: Bool

    public init(text: String, isOwn: Bool, comments: [MemoryBookComment] = [], isVoiceTranscript: Bool = false) {
        self.text = text
        self.isOwn = isOwn
        self.comments = comments
        self.isVoiceTranscript = isVoiceTranscript
    }
}

/// A description of a place, shown on the day the chapter was there.
public struct MemoryBookPlaceNote: Equatable, Sendable {
    public var placeName: String
    public var text: String
    public var isOwn: Bool

    public init(placeName: String, text: String, isOwn: Bool) {
        self.placeName = placeName
        self.text = text
        self.isOwn = isOwn
    }
}

public struct MemoryBookPhoto: Equatable, Sendable, Identifiable {
    public var id: String
    public var date: Date?
    /// The place's name as the app shows it; never coordinates.
    public var placeName: String?
    public var memories: [MemoryBookMemory]

    public init(id: String, date: Date? = nil, placeName: String? = nil, memories: [MemoryBookMemory] = []) {
        self.id = id
        self.date = date
        self.placeName = placeName
        self.memories = memories
    }

    public var hasMemory: Bool { memories.contains { !$0.text.isBlank } }
}

/// A chapter's memory shown at the start of a day, in the archive's
/// "by date only" order, where chapters have no section of their own.
public struct MemoryBookChapterOpening: Equatable, Sendable {
    public var title: String
    public var memories: [MemoryBookNote]

    public init(title: String, memories: [MemoryBookNote]) {
        self.title = title
        self.memories = memories
    }
}

public struct MemoryBookDay: Equatable, Sendable, Identifiable {
    public var id: String
    /// `yyyy-MM-dd`, the key day memories are stored under.
    public var dayKey: String?
    public var date: Date?
    /// The day's number in the chapter on the calendar, the first day being
    /// 1, as the chapter's page numbers it (for a place visited again and
    /// again, on through its visits' days). Set by
    /// ``MemoryBookPlan/prepared(_:options:calendar:)``.
    public var number: Int?
    public var memories: [MemoryBookNote]
    public var placeNotes: [MemoryBookPlaceNote]
    public var photos: [MemoryBookPhoto]
    public var openings: [MemoryBookChapterOpening]

    public init(
        id: String,
        dayKey: String? = nil,
        date: Date? = nil,
        number: Int? = nil,
        memories: [MemoryBookNote] = [],
        placeNotes: [MemoryBookPlaceNote] = [],
        photos: [MemoryBookPhoto] = [],
        openings: [MemoryBookChapterOpening] = []
    ) {
        self.id = id
        self.dayKey = dayKey
        self.date = date
        self.number = number
        self.memories = memories
        self.placeNotes = placeNotes
        self.photos = photos
        self.openings = openings
    }

    var isEmpty: Bool { memories.isEmpty && placeNotes.isEmpty && photos.isEmpty && openings.isEmpty }
}

/// One chapter, everything that may go into its book.
public struct MemoryBookDocument: Equatable, Sendable {
    public var title: String
    public var startDate: Date?
    public var endDate: Date?
    public var placeNames: [String]
    /// Memories about the whole chapter ("Before we begin").
    public var chapterMemories: [MemoryBookNote]
    public var days: [MemoryBookDay]
    /// For a place visited again and again, each visit's days: its days are
    /// numbered on through these, as its page numbers them. Empty for any
    /// other chapter.
    public var visits: [ChapterDays]

    public init(
        title: String,
        startDate: Date? = nil,
        endDate: Date? = nil,
        placeNames: [String] = [],
        chapterMemories: [MemoryBookNote] = [],
        days: [MemoryBookDay] = [],
        visits: [ChapterDays] = []
    ) {
        self.title = title
        self.startDate = startDate
        self.endDate = endDate
        self.placeNames = placeNames
        self.chapterMemories = chapterMemories
        self.days = days
        self.visits = visits
    }

    public var photos: [MemoryBookPhoto] { days.flatMap(\.photos) }

    /// True when any chapter memory, day memory, place note, photo memory or
    /// reply in this document was written by the partner (`isOwn == false`).
    public var hasPartnerWriting: Bool {
        if chapterMemories.contains(where: { !$0.isOwn && !$0.text.isBlank }) { return true }
        for day in days {
            if day.memories.contains(where: { !$0.isOwn && !$0.text.isBlank }) { return true }
            if day.placeNotes.contains(where: { !$0.isOwn && !$0.text.isBlank }) { return true }
            if day.openings.contains(where: { $0.memories.contains { !$0.isOwn && !$0.text.isBlank } }) { return true }
            for photo in day.photos {
                for memory in photo.memories where !memory.text.isBlank {
                    if !memory.isOwn { return true }
                    if memory.comments.contains(where: { !$0.isOwn && !$0.text.isBlank }) { return true }
                }
            }
        }
        return false
    }
}

/// What the person chose in the export sheet.
public struct MemoryBookOptions: Equatable, Sendable {
    public enum Photos: String, Equatable, Sendable, CaseIterable {
        /// Only photos someone wrote a memory about (the default).
        case withMemories
        case all
    }

    public var photos: Photos
    /// Chapter memories and day memories.
    public var includesChapterAndDayMemories: Bool
    public var includesPlaceNotes: Bool
    public var includesComments: Bool
    /// Partner-authored memories, place notes, and replies (default on for the couple).
    public var includesPartnerWriting: Bool

    public init(
        photos: Photos = .withMemories,
        includesChapterAndDayMemories: Bool = true,
        includesPlaceNotes: Bool = true,
        includesComments: Bool = true,
        includesPartnerWriting: Bool = true
    ) {
        self.photos = photos
        self.includesChapterAndDayMemories = includesChapterAndDayMemories
        self.includesPlaceNotes = includesPlaceNotes
        self.includesComments = includesComments
        self.includesPartnerWriting = includesPartnerWriting
    }
}

public enum MemoryBookPlan {
    /// A photo whose memories together are no longer than this, and that has
    /// no comments, may share a row with the next such photo.
    public static let shortMemoryLength = 60

    /// The book as it will be exported: days numbered, blank text dropped,
    /// and only what the options keep. Days left with nothing are dropped.
    /// Days are numbered on the calendar from the chapter's first day (see
    /// `ChapterDays`), as its page numbers them, so a day after one without
    /// photos keeps its place and a dropped day leaves its number unused.
    /// The book's dates become those days too, so the dates on its cover
    /// are the ones its card shows and its first day is day 1.
    public static func prepared(_ document: MemoryBookDocument, options: MemoryBookOptions, calendar: Calendar = .current) -> MemoryBookDocument {
        var result = document
        let includePartner = options.includesPartnerWriting
        result.chapterMemories = options.includesChapterAndDayMemories ? cleaned(document.chapterMemories, includePartner: includePartner) : []
        let numbered: (chapter: ChapterDays?, numbers: [String: Int]) = numbering(document, calendar: calendar)
        if let chapter = numbered.chapter {
            result.startDate = chapter.first
            result.endDate = chapter.last
        }
        result.days = document.days.compactMap { (original: MemoryBookDay) -> MemoryBookDay? in
            var day = original
            day.number = numbered.numbers[day.id]
            day.memories = options.includesChapterAndDayMemories ? cleaned(day.memories, includePartner: includePartner) : []
            day.openings = options.includesChapterAndDayMemories
                ? day.openings.compactMap { (opening: MemoryBookChapterOpening) -> MemoryBookChapterOpening? in
                    let memories = cleaned(opening.memories, includePartner: includePartner)
                    return memories.isEmpty ? nil : MemoryBookChapterOpening(title: opening.title, memories: memories)
                }
                : []
            day.placeNotes = options.includesPlaceNotes
                ? day.placeNotes.filter { !$0.text.isBlank && (includePartner || $0.isOwn) }
                : []
            day.photos = day.photos.compactMap { (photo: MemoryBookPhoto) -> MemoryBookPhoto? in
                var photo = photo
                photo.memories = photo.memories.compactMap { (memory: MemoryBookMemory) -> MemoryBookMemory? in
                    guard !memory.text.isBlank, includePartner || memory.isOwn else { return nil }
                    var memory = memory
                    memory.comments = options.includesComments ? filteredComments(memory.comments, includePartner: includePartner) : []
                    return memory
                }
                if options.photos == .withMemories, photo.memories.isEmpty { return nil }
                return photo
            }
            return day.isEmpty ? nil : day
        }
        return result
    }

    /// Upper photo limit for iPhone PDF exports so huge chapters/years stay within iOS memory limits.
    public static let iOSMaxPhotos = 120

    /// Caps a prepared book to at most `maxPhotos` photos (prioritising photos with memories, then chronologically).
    public static func bounded(_ document: MemoryBookDocument, maxPhotos: Int) -> (document: MemoryBookDocument, omittedPhotos: Int) {
        let all = document.photos
        guard maxPhotos > 0, all.count > maxPhotos else { return (document, 0) }
        var keptIDs: Set<String> = []; keptIDs.reserveCapacity(maxPhotos)
        for photo in all where photo.hasMemory && keptIDs.count < maxPhotos { keptIDs.insert(photo.id) }
        for photo in all where !photo.hasMemory && keptIDs.count < maxPhotos { keptIDs.insert(photo.id) }
        var result = document
        result.days = document.days.compactMap { original in
            var day = original; day.photos = original.photos.filter { keptIDs.contains($0.id) }; return day.isEmpty ? nil : day
        }
        return (result, max(0, all.count - result.photos.count))
    }

    /// How many photos have a memory (respecting `includePartner`), and how many there are in all.
    public static func photoCounts(_ document: MemoryBookDocument, includePartner: Bool = true) -> (withMemories: Int, all: Int) {
        let photos = document.photos
        let withMemories = includePartner ? photos.filter(\.hasMemory).count : photos.filter { $0.memories.contains { !$0.text.isBlank && $0.isOwn } }.count
        return (withMemories, photos.count)
    }

    /// True when nobody has written anything in the chapter at all.
    public static func hasNoWriting(_ document: MemoryBookDocument) -> Bool {
        document.chapterMemories.allSatisfy { $0.text.isBlank }
            && document.days.allSatisfy { day in
                day.memories.allSatisfy { $0.text.isBlank }
                    && day.placeNotes.allSatisfy { $0.text.isBlank }
                    && !day.photos.contains(where: \.hasMemory)
            }
    }

    /// A day's photos in rows: a photo with a long memory or with comments
    /// gets a row of its own; two short ones in a row share it.
    public static func rows(_ photos: [MemoryBookPhoto]) -> [[MemoryBookPhoto]] {
        var rows: [[MemoryBookPhoto]] = []
        var waiting: MemoryBookPhoto?
        for photo in photos {
            if isShort(photo) {
                if let first = waiting {
                    rows.append([first, photo])
                    waiting = nil
                } else {
                    waiting = photo
                }
            } else {
                if let first = waiting {
                    rows.append([first])
                    waiting = nil
                }
                rows.append([photo])
            }
        }
        if let waiting { rows.append([waiting]) }
        return rows
    }

    static func isShort(_ photo: MemoryBookPhoto) -> Bool {
        let length = photo.memories.reduce(0) { $0 + $1.text.count }
        let hasComments = photo.memories.contains { !$0.comments.isEmpty }
        return !hasComments && length <= shortMemoryLength
    }

    private static func cleaned(_ notes: [MemoryBookNote], includePartner: Bool) -> [MemoryBookNote] {
        notes.filter { !$0.text.isBlank && (includePartner || $0.isOwn) }
    }

    private static func filteredComments(_ comments: [MemoryBookComment], includePartner: Bool) -> [MemoryBookComment] {
        var kept: [MemoryBookComment] = []
        var parentKept = false
        for comment in comments where !comment.text.isBlank {
            let allow = includePartner || comment.isOwn
            if comment.depth == 0 {
                parentKept = allow
                if allow { kept.append(comment) }
            } else if allow {
                var reply = comment
                if !parentKept { reply.depth = 0 }
                kept.append(reply)
            }
        }
        return kept
    }

    /// Each dated day's number by its id, as the chapter's page numbers
    /// it: on the calendar from the chapter's first day, or on through a
    /// place's visits (see `prepared`). A day without a date has none.
    /// Everything that says "Day 3" about a chapter's book reads it, the
    /// chapter film too.
    public static func dayNumbers(_ document: MemoryBookDocument, calendar: Calendar = .current) -> [String: Int] {
        numbering(document, calendar: calendar).numbers
    }

    private static func numbering(_ document: MemoryBookDocument, calendar: Calendar) -> (chapter: ChapterDays?, numbers: [String: Int]) {
        let dayStarts: [String: Date] = document.days.reduce(into: [:]) { (starts: inout [String: Date], day: MemoryBookDay) in
            if let start = dayStart(day, calendar: calendar) { starts[day.id] = start }
        }
        let chapter = ChapterDays(start: document.startDate, end: document.endDate, photoDays: Array(dayStarts.values), calendar: calendar)
        let visits: VisitDays? = document.visits.isEmpty ? nil : VisitDays(document.visits)
        var numbers: [String: Int] = [:]
        for (id, start) in dayStarts {
            if let visits {
                numbers[id] = visits.number(of: start)
            } else if let chapter {
                numbers[id] = chapter.number(of: start)
            }
        }
        return (chapter, numbers)
    }

    /// The start of a day: its key (`yyyy-MM-dd`, the photos' own day) read
    /// in `calendar`, as the chapter's page reads it, else its date's day.
    static func dayStart(_ day: MemoryBookDay, calendar: Calendar) -> Date? {
        if let key = day.dayKey {
            let parts: [Int] = key.split(separator: "-").compactMap { (part: Substring) -> Int? in Int(part) }
            if parts.count == 3, let start = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) {
                return start
            }
        }
        return day.date.map { (date: Date) -> Date in calendar.startOfDay(for: date) }
    }
}

/// Splits a book's blocks over pages.
public enum MemoryBookPagination {
    public struct Block: Equatable, Sendable {
        public var height: Double
        /// A day's heading stays on the same page as what follows it.
        public var keepsWithNext: Bool
        /// A new day starts on a new page.
        public var startsPage: Bool
        /// For a light day that can share a page with the preceding day: the
        /// minimum fraction of `pageHeight` that must remain on the current
        /// page before sharing is allowed. `nil` disables soft page sharing.
        public var sharedDayMinimumRemainingShare: Double?
        /// Extra vertical breathing room (e.g. a centered divider) inserted
        /// only when this block shares a page with earlier blocks.
        public var sharedPageLeadingSpace: Double

        public init(
            height: Double,
            keepsWithNext: Bool = false,
            startsPage: Bool = false,
            sharedDayMinimumRemainingShare: Double? = nil,
            sharedPageLeadingSpace: Double = 0
        ) {
            self.height = height
            self.keepsWithNext = keepsWithNext
            self.startsPage = startsPage
            self.sharedDayMinimumRemainingShare = sharedDayMinimumRemainingShare
            self.sharedPageLeadingSpace = sharedPageLeadingSpace
        }
    }

    /// The blocks on each page, by index. A block taller than a page gets a
    /// page of its own (the renderer shrinks its photo to fit).
    public static func pages(_ blocks: [Block], pageHeight: Double, spacing: Double) -> [[Int]] {
        var pages: [[Int]] = []
        var current: [Int] = []
        var used = 0.0
        for (index, block) in blocks.enumerated() {
            var needed = block.height
            var cursor = index
            while blocks[cursor].keepsWithNext, cursor + 1 < blocks.count {
                cursor += 1
                needed += spacing + blocks[cursor].height
            }
            let gap = current.isEmpty ? 0 : spacing
            let lead = current.isEmpty ? 0 : block.sharedPageLeadingSpace
            let remainingShare = pageHeight > 0 ? (pageHeight - used) / pageHeight : 0
            let allowsShare = block.sharedDayMinimumRemainingShare.map { remainingShare >= $0 } ?? true
            let breaks = !current.isEmpty
                && (block.startsPage || !allowsShare || used + gap + lead + min(needed, pageHeight) > pageHeight)
            if breaks {
                pages.append(current)
                current = []
                used = 0
            }
            let appliedLead = current.isEmpty ? 0 : block.sharedPageLeadingSpace
            used += (current.isEmpty ? 0 : spacing) + appliedLead + block.height
            current.append(index)
        }
        if !current.isEmpty { pages.append(current) }
        return pages
    }
}

extension String {
    var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}
