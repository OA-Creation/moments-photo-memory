import Foundation

/// Plain-value searchable document for one photo, shared across iPhone Moments
/// and any other photo-level search surface so people names, relation words,
/// country/region hierarchies, natural dates/months, chapter/day memories, and
/// comments stay aligned with Mac and Chapters search.
public struct PhotoSearchDocument: Equatable, Sendable {
    public let id: String
    public let title: String
    public let chapterName: String
    public let placeNames: [String]
    public let peopleNames: [String]
    public let relationExactWords: [String]
    public let memoryTexts: [String]
    public let commentTexts: [String]
    public let dayKey: String?
    public let date: Date?
    public let isVideo: Bool
    public let isLivePhoto: Bool
    public let isFavorite: Bool
    public let hasWrittenMemory: Bool

    public init(
        id: String,
        title: String = "",
        chapterName: String = "",
        placeNames: [String] = [],
        peopleNames: [String] = [],
        relationExactWords: [String] = [],
        memoryTexts: [String] = [],
        commentTexts: [String] = [],
        dayKey: String? = nil,
        date: Date? = nil,
        isVideo: Bool = false,
        isLivePhoto: Bool = false,
        isFavorite: Bool = false,
        hasWrittenMemory: Bool = false
    ) {
        self.id = id
        self.title = title
        self.chapterName = chapterName
        self.placeNames = placeNames
        self.peopleNames = peopleNames
        self.relationExactWords = relationExactWords
        self.memoryTexts = memoryTexts
        self.commentTexts = commentTexts
        self.dayKey = dayKey
        self.date = date
        self.isVideo = isVideo
        self.isLivePhoto = isLivePhoto
        self.isFavorite = isFavorite
        self.hasWrittenMemory = hasWrittenMemory
    }

    /// Converts this document into `(texts, meta)` for `SearchCorpus` / `SearchIndex`:
    /// structured short strings (chapter, title, places, people, relation words)
    /// receive controlled pinyin + initials expansion; memories and comments are
    /// folded directly without pinyin expansion; `dayKey` (or capture `date`)
    /// feeds structured natural-date and month filters.
    public func searchEntry(calendar: Calendar = .autoupdatingCurrent) -> (texts: [String], meta: SearchPhotoMeta) {
        var texts: [String] = []
        var exactTokens: [String] = []
        var seenStructured = Set<String>()
        var seenExact = Set<String>()

        func appendStructured(_ raw: String) {
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, seenStructured.insert(clean).inserted else { return }
            texts.append(clean)
            if let expansion = SearchPinyin.expand(clean) {
                if seenStructured.insert(expansion.full).inserted {
                    texts.append(expansion.full)
                }
                if let initials = expansion.initials, seenExact.insert(initials).inserted {
                    exactTokens.append(initials)
                }
            }
        }

        appendStructured(chapterName)
        appendStructured(title)
        for place in placeNames { appendStructured(place) }
        for person in peopleNames { appendStructured(person) }
        let primaryCount = texts.count

        for memory in memoryTexts {
            let clean = memory.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty { texts.append(clean) }
        }
        let memoryCount = texts.count - primaryCount

        for comment in commentTexts {
            let clean = comment.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty { texts.append(clean) }
        }

        for word in relationExactWords {
            let clean = word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, seenExact.insert(clean).inserted else { continue }
            exactTokens.append(clean)
        }

        let resolvedDayKey: String? = Self.resolveDayKey(explicit: dayKey, date: date, calendar: calendar)
        if let resolvedDayKey, resolvedDayKey.count >= 4 {
            let yearText = String(resolvedDayKey.prefix(4))
            texts.append(yearText)
        }

        let meta = SearchPhotoMeta(
            dayKey: resolvedDayKey,
            exactTokens: exactTokens,
            isVideo: isVideo,
            isLivePhoto: isLivePhoto,
            isFavorite: isFavorite,
            hasWrittenMemory: hasWrittenMemory,
            primaryTextCount: primaryCount,
            memoryTextCount: memoryCount
        )
        return (texts, meta)
    }

    /// Formats `"YYYY-MM-DD"` without allocating a `DateFormatter`.
    public static func resolveDayKey(explicit: String?, date: Date?, calendar: Calendar) -> String? {
        if let explicit, SearchDateFilter.pack(dayKey: explicit) > 0 {
            return explicit
        }
        guard let date else { return nil }
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        guard let y = comps.year, let m = comps.month, let d = comps.day,
              y >= 1900, y <= 2100, m >= 1, m <= 12, d >= 1, d <= 31 else {
            return nil
        }
        let mPad = m < 10 ? "0\(m)" : "\(m)"
        let dPad = d < 10 ? "0\(d)" : "\(d)"
        return "\(y)-\(mPad)-\(dPad)"
    }
}

/// Pre-folded, chunked in-memory search index over `PhotoSearchDocument`s.
///
/// Built once off the main thread when inputs change; subsequent keystrokes
/// scan flat pre-folded UTF-8 buffers with zero per-keystroke Unicode folding
/// or `Calendar.component` allocations.
public struct PhotoSearchIndex: Sendable {
    private let index: SearchIndex

    public init(
        documents: [PhotoSearchDocument],
        calendar: Calendar = .autoupdatingCurrent,
        chunkSize: Int = 256
    ) {
        var textsByID: [String: [String]] = [:]
        var metaByID: [String: SearchPhotoMeta] = [:]
        textsByID.reserveCapacity(documents.count)
        metaByID.reserveCapacity(documents.count)
        for doc in documents {
            let entry = doc.searchEntry(calendar: calendar)
            textsByID[doc.id] = entry.texts
            metaByID[doc.id] = entry.meta
        }
        self.index = SearchIndex(textsByID: textsByID, metaByID: metaByID, chunkSize: chunkSize)
    }

    public var count: Int { index.count }

    /// Returns matching photo IDs for `query`, or `nil` when `query` has no
    /// searchable words/filters (meaning do not narrow the list).
    public func matchingIDs(
        for query: String,
        calendar: Calendar = .autoupdatingCurrent,
        now: Date = Date()
    ) -> Set<String>? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let referenceDay = NaturalSearchQueryParser.CalendarDay.today(calendar: calendar, now: now)
        return index.ids(matching: trimmed, referenceDay: referenceDay)
    }

    /// Evaluates a single `PhotoSearchDocument` against `query` using the exact
    /// same parser and corpus semantics as `PhotoSearchIndex`.
    public static func matches(
        _ document: PhotoSearchDocument,
        query: String,
        calendar: Calendar = .autoupdatingCurrent,
        now: Date = Date()
    ) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let entry = document.searchEntry(calendar: calendar)
        let corpus = SearchCorpus(textsByID: [document.id: entry.texts], metaByID: [document.id: entry.meta])
        let referenceDay = NaturalSearchQueryParser.CalendarDay.today(calendar: calendar, now: now)
        guard let matched = corpus.ids(matching: trimmed, referenceDay: referenceDay) else {
            return true
        }
        return matched.contains(document.id)
    }
}
