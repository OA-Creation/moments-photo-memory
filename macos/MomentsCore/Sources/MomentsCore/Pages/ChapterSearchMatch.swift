import Foundation

/// One contiguous text run inside a matched snippet or place line (Product #18).
public struct ChapterSearchHighlightSegment: Equatable, Hashable, Sendable {
    public let text: String
    public let isHighlighted: Bool
    public init(text: String, isHighlighted: Bool) { self.text = text; self.isHighlighted = isHighlighted }
}

/// Memory or comment attached to a photo, with original and cached translated text.
public struct ChapterSearchMemoryInput: Equatable, Sendable {
    public let id: String, memoryID: String?, text: String, displayedTranslation: String?, translatedTexts: [String], isOwn: Bool, isComment: Bool
    public init(id: String, memoryID: String? = nil, text: String, displayedTranslation: String? = nil, translatedTexts: [String] = [], isOwn: Bool, isComment: Bool = false) {
        self.id = id; self.memoryID = memoryID; self.text = text; self.displayedTranslation = displayedTranslation
        self.translatedTexts = translatedTexts; self.isOwn = isOwn; self.isComment = isComment
    }
}

/// Plain-value facts about one photo in a chapter for in-chapter search.
public struct ChapterSearchPhotoInput: Equatable, Sendable {
    public let id: String, date: Date?, placeName: String?, additionalPlaces: [String], peopleNames: [String], relationExactWords: [String], dayKey: String?, memories: [ChapterSearchMemoryInput]
    public init(id: String, date: Date? = nil, placeName: String? = nil, additionalPlaces: [String] = [], peopleNames: [String] = [], relationExactWords: [String] = [], dayKey: String? = nil, memories: [ChapterSearchMemoryInput] = []) {
        self.id = id; self.date = date; self.placeName = placeName; self.additionalPlaces = additionalPlaces
        self.peopleNames = peopleNames; self.relationExactWords = relationExactWords; self.dayKey = dayKey; self.memories = memories
    }
}

/// Best matching memory or comment snippet for one hit photo.
public struct ChapterSearchMatchSnippet: Equatable, Sendable {
    public let text: String, segments: [ChapterSearchHighlightSegment], isOwn: Bool, isTranslated: Bool, memoryID: String?
    public init(text: String, segments: [ChapterSearchHighlightSegment], isOwn: Bool, isTranslated: Bool = false, memoryID: String? = nil) {
        self.text = text; self.segments = segments; self.isOwn = isOwn; self.isTranslated = isTranslated; self.memoryID = memoryID
    }
}

/// One matching photo inside an opened chapter (Product #18).
public struct ChapterSearchPhotoHit: Identifiable, Equatable, Sendable {
    public var id: String { photoID }
    public let photoID: String, date: Date?, placeName: String?, matchedPlaceSegments: [ChapterSearchHighlightSegment]?, snippet: ChapterSearchMatchSnippet?
    public init(photoID: String, date: Date? = nil, placeName: String? = nil, matchedPlaceSegments: [ChapterSearchHighlightSegment]? = nil, snippet: ChapterSearchMatchSnippet? = nil) {
        self.photoID = photoID; self.date = date; self.placeName = placeName; self.matchedPlaceSegments = matchedPlaceSegments; self.snippet = snippet
    }
}

/// Evaluated in-chapter keyword search result.
public struct ChapterSearchMatchResult: Equatable, Sendable {
    public let query: String
    public let hits: [ChapterSearchPhotoHit]
    public var count: Int { hits.count }
    public var isEmpty: Bool { hits.isEmpty }
    public var hitPhotoIDs: Set<String> { Set(hits.map(\.photoID)) }
    public init(query: String, hits: [ChapterSearchPhotoHit]) { self.query = query; self.hits = hits }
    public func filtering(by allowedPhotoIDs: Set<String>) -> ChapterSearchMatchResult {
        ChapterSearchMatchResult(query: query, hits: hits.filter { allowedPhotoIDs.contains($0.photoID) })
    }
}

/// Pure matching, snippet selection, and highlight segmentation for opening a
/// chapter from iPhone chapter search (Product #18, Batch 5 IT3).
public enum ChapterSearchMatch {
    /// Centralized show conditions and excerpt sizing.
    public enum Policy {
        public static let maxSnippetLength = 72
        public static let excerptLeadingContext = 18
        public static func normalizedQuery(_ raw: String?) -> String? {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
            return trimmed
        }
        public static func shouldShowLocateMode(query: String?, hitCount: Int) -> Bool {
            normalizedQuery(query) != nil && hitCount > 0
        }
    }

    public static func match(photos: [ChapterSearchPhotoInput], query: String, calendar: Calendar = .autoupdatingCurrent, now: Date = .now) -> ChapterSearchMatchResult {
        guard let trimmed = Policy.normalizedQuery(query) else { return ChapterSearchMatchResult(query: "", hits: []) }
        let parsed = NaturalSearchQueryParser.parse(trimmed, referenceDay: .today(calendar: calendar, now: now))
        let terms = highlightTerms(query: trimmed, parsed: parsed)
        let hits: [ChapterSearchPhotoHit] = photos.compactMap { photo in
            guard matches(photo: photo, trimmedQuery: trimmed, parsed: parsed, calendar: calendar) else { return nil }
            let placeSegs = photo.placeName.flatMap { name -> [ChapterSearchHighlightSegment]? in
                let segs = highlightSegments(in: name, foldedTerms: terms)
                return segs.contains(where: \.isHighlighted) ? segs : nil
            }
            return ChapterSearchPhotoHit(photoID: photo.id, date: photo.date, placeName: photo.placeName, matchedPlaceSegments: placeSegs, snippet: bestSnippet(for: photo, highlightTerms: terms))
        }
        return ChapterSearchMatchResult(query: trimmed, hits: hits)
    }

    public static func highlightSegments(in text: String, query: String) -> [ChapterSearchHighlightSegment] {
        guard let trimmed = Policy.normalizedQuery(query) else { return text.isEmpty ? [] : [.init(text: text, isHighlighted: false)] }
        let parsed = NaturalSearchQueryParser.parse(trimmed)
        return highlightSegments(in: text, foldedTerms: highlightTerms(query: trimmed, parsed: parsed))
    }

    public static func highlightSegments(in text: String, foldedTerms: [String]) -> [ChapterSearchHighlightSegment] {
        guard !text.isEmpty else { return [] }
        let terms = deduplicatedTerms(foldedTerms)
        guard !terms.isEmpty else { return [.init(text: text, isHighlighted: false)] }
        let ranges = matchedOriginalRanges(in: text, foldedTerms: terms)
        guard !ranges.isEmpty else { return [.init(text: text, isHighlighted: false)] }
        var segments: [ChapterSearchHighlightSegment] = []
        var cursor = text.startIndex
        for range in ranges {
            if cursor < range.lowerBound { segments.append(.init(text: String(text[cursor..<range.lowerBound]), isHighlighted: false)) }
            segments.append(.init(text: String(text[range]), isHighlighted: true))
            cursor = range.upperBound
        }
        if cursor < text.endIndex { segments.append(.init(text: String(text[cursor..<text.endIndex]), isHighlighted: false)) }
        return segments
    }

    public static func excerptedHighlightSegments(in text: String, foldedTerms: [String], maxLength: Int = Policy.maxSnippetLength) -> [ChapterSearchHighlightSegment] {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return [] }
        let terms = deduplicatedTerms(foldedTerms)
        guard cleaned.count > maxLength, let first = matchedOriginalRanges(in: cleaned, foldedTerms: terms).first else {
            return highlightSegments(in: cleaned, foldedTerms: terms)
        }
        let offset = cleaned.distance(from: cleaned.startIndex, to: first.lowerBound)
        guard offset > Policy.excerptLeadingContext + 12 else { return highlightSegments(in: cleaned, foldedTerms: terms) }
        let start = cleaned.index(cleaned.startIndex, offsetBy: max(0, offset - Policy.excerptLeadingContext))
        return highlightSegments(in: "…" + String(cleaned[start...]), foldedTerms: terms)
    }

    private static func matches(photo: ChapterSearchPhotoInput, trimmedQuery: String, parsed: ParsedSearchQuery, calendar: Calendar) -> Bool {
        var foldedStrings: [String] = [], exactTokens = Set<String>()
        func addStructured(_ raw: String) {
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return }
            foldedStrings.append(SearchFolding.fold(clean))
            if let exp = SearchPinyin.expand(clean) {
                foldedStrings.append(exp.full)
                if let initials = exp.initials { exactTokens.insert(initials) }
            }
        }
        func addText(_ raw: String?) {
            guard let clean = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty else { return }
            foldedStrings.append(SearchFolding.fold(clean))
        }
        if let place = photo.placeName { addStructured(place) }
        photo.additionalPlaces.forEach(addStructured); photo.peopleNames.forEach(addStructured)
        for word in photo.relationExactWords { let f = SearchFolding.fold(word); if !f.isEmpty { exactTokens.insert(f) } }
        for memory in photo.memories {
            addText(memory.text); addText(memory.displayedTranslation); memory.translatedTexts.forEach { addText($0) }
        }
        if let key = photo.dayKey, !key.isEmpty { foldedStrings.append(key) }
        if let date = photo.date { foldedStrings.append(String(calendar.component(.year, from: date))) }
        let packedDay: Int32 = {
            if let key = photo.dayKey, case let p = SearchDateFilter.pack(dayKey: key), p > 0 { return p }
            if let date = photo.date {
                let c = calendar.dateComponents([.year, .month, .day], from: date)
                if let y = c.year, let m = c.month, let d = c.day { return Int32(y * 10_000 + m * 100 + d) }
            }
            return 0
        }()
        func tokenMatches(_ t: String) -> Bool { exactTokens.contains(t) || foldedStrings.contains { $0.contains(t) } }
        for df in parsed.dateFilters where !df.matches(packedDay: packedDay) {
            if let fb = df.fallbackText, tokenMatches(SearchFolding.fold(fb)) { continue }
            return false
        }
        for term in parsed.terms where !term.alternatives.contains(where: { !$0.isEmpty && $0.allSatisfy(tokenMatches) }) { return false }
        if parsed.terms.isEmpty && parsed.dateFilters.isEmpty {
            let words = SearchFolding.words(of: trimmedQuery)
            return !words.isEmpty && words.allSatisfy(tokenMatches)
        }
        return true
    }

    private static func bestSnippet(for photo: ChapterSearchPhotoInput, highlightTerms: [String]) -> ChapterSearchMatchSnippet? {
        func candidate(_ raw: String?, _ m: ChapterSearchMemoryInput, translated: Bool) -> ChapterSearchMatchSnippet? {
            guard let clean = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty else { return nil }
            let segs = excerptedHighlightSegments(in: clean, foldedTerms: highlightTerms)
            guard segs.contains(where: \.isHighlighted) else { return nil }
            return ChapterSearchMatchSnippet(text: clean, segments: segs, isOwn: m.isOwn, isTranslated: translated, memoryID: m.memoryID)
        }
        for m in photo.memories { if let s = candidate(m.displayedTranslation, m, translated: true) { return s } }
        for m in photo.memories { if let s = candidate(m.text, m, translated: false) { return s } }
        for m in photo.memories { for t in m.translatedTexts { if let s = candidate(t, m, translated: true) { return s } } }
        guard let first = photo.memories.first(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return nil }
        let trimmedTranslation = first.displayedTranslation?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveTranslation = (trimmedTranslation?.isEmpty == false) ? trimmedTranslation : nil
        let text = effectiveTranslation ?? first.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return ChapterSearchMatchSnippet(text: text, segments: [.init(text: text, isHighlighted: false)], isOwn: first.isOwn, isTranslated: effectiveTranslation != nil, memoryID: first.memoryID)
    }

    private static func highlightTerms(query: String, parsed: ParsedSearchQuery) -> [String] {
        let parsedTerms = parsed.terms.flatMap { $0.alternatives.flatMap { $0 } }
        return deduplicatedTerms(parsedTerms.isEmpty ? SearchFolding.words(of: query) : parsedTerms)
    }

    private static func deduplicatedTerms(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        return raw.compactMap { let f = SearchFolding.fold($0); return (!f.isEmpty && seen.insert(f).inserted) ? f : nil }.sorted { $0.count > $1.count }
    }

    private static func matchedOriginalRanges(in text: String, foldedTerms: [String]) -> [Range<String.Index>] {
        var foldedChars: [Character] = [], origRanges: [Range<String.Index>] = []
        var idx = text.startIndex
        while idx < text.endIndex {
            let nextIdx = text.index(after: idx)
            for ch in SearchFolding.fold(String(text[idx])) { foldedChars.append(ch); origRanges.append(idx..<nextIdx) }
            idx = nextIdx
        }
        guard !foldedChars.isEmpty else { return [] }
        var rawRanges: [Range<String.Index>] = []
        for term in foldedTerms {
            let needle = Array(term); let n = needle.count
            guard n > 0, n <= foldedChars.count else { continue }
            var i = 0
            while i + n <= foldedChars.count {
                if (0..<n).allSatisfy({ foldedChars[i + $0] == needle[$0] }) {
                    rawRanges.append(origRanges[i].lowerBound..<origRanges[i + n - 1].upperBound); i += n
                } else { i += 1 }
            }
        }
        guard !rawRanges.isEmpty else { return [] }
        rawRanges.sort { $0.lowerBound != $1.lowerBound ? $0.lowerBound < $1.lowerBound : $0.upperBound < $1.upperBound }
        var merged: [Range<String.Index>] = []
        for range in rawRanges {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else { merged.append(range) }
        }
        return merged
    }
}
