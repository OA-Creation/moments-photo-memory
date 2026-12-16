import Foundation

/// Every searchable text of every photo, folded once and laid end to end, so
/// a search reads one buffer per typed word instead of every photo's fields.
///
/// Alongside the flat UTF-8 text buffer, each block can carry compact metadata
/// (`SearchPhotoMeta`: packed `YYYYMMDD` local day key, media/state flags, and
/// a whole-word exact-token inverted index for EN/DE relation words and
/// structured short-term pinyin initials).
///
/// Texts are joined by a newline. A query word never holds whitespace, so a
/// word cannot match across two texts or two photos.
public struct SearchCorpus: Sendable {
    /// All photos' folded texts, UTF-8, each photo's block ending in a newline.
    private let bytes: [UInt8]
    /// Where each photo's block starts in `bytes`, ascending.
    private let starts: [Int]
    /// End byte offset of each photo's primary fields (title/chapter/place/person/tags).
    private let primaryEnds: [Int]
    /// End byte offset of each photo's memory body fields.
    private let memoryEnds: [Int]
    /// The photo id of each block, in the same order as `starts`.
    private let ids: [String]
    /// Packed `YYYYMMDD` local day key per block (`0` when unknown).
    private let packedDays: [Int32]
    /// Compact media/state flag bitmask per block.
    private let flags: [UInt8]
    /// Exact whole-word folded token -> sorted block indices.
    private let exactTokenBlocks: [String: [Int]]

    private static let separator: UInt8 = 0x0A
    private static let flagVideo: UInt8 = 1 << 0
    private static let flagLivePhoto: UInt8 = 1 << 1
    private static let flagFavorite: UInt8 = 1 << 2
    private static let flagWrittenMemory: UInt8 = 1 << 3

    /// `textsByID`: each photo's texts. Empty and whitespace-only texts are
    /// dropped; a photo with none is still counted, and matches nothing.
    public init(textsByID: [String: [String]]) {
        self.init(textsByID: textsByID, metaByID: [:])
    }

    public init(textsByID: [String: [String]], metaByID: [String: SearchPhotoMeta]) {
        var bytes: [UInt8] = []
        var starts: [Int] = []
        var primaryEnds: [Int] = []
        var memoryEnds: [Int] = []
        var ids: [String] = []
        var packedDays: [Int32] = []
        var flags: [UInt8] = []
        var exactTokenBlocks: [String: [Int]] = [:]

        starts.reserveCapacity(textsByID.count)
        primaryEnds.reserveCapacity(textsByID.count)
        memoryEnds.reserveCapacity(textsByID.count)
        ids.reserveCapacity(textsByID.count)
        packedDays.reserveCapacity(textsByID.count)
        flags.reserveCapacity(textsByID.count)

        // Sorted so the same texts always give the same corpus.
        for id in textsByID.keys.sorted() {
            let blockIndex = ids.count
            let blockStart = bytes.count
            starts.append(blockStart)
            ids.append(id)
            let meta = metaByID[id] ?? .empty
            let entries = textsByID[id] ?? []
            let primaryLimit = min(meta.primaryTextCount, entries.count)
            let memoryLimit = min(primaryLimit + meta.memoryTextCount, entries.count)
            var primaryEnd = blockStart
            var memoryEnd = blockStart
            for (index, text) in entries.enumerated() {
                let trimmed: String = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    bytes.append(contentsOf: SearchFolding.fold(trimmed).utf8)
                    bytes.append(Self.separator)
                }
                if index + 1 == primaryLimit {
                    primaryEnd = bytes.count
                }
                if index + 1 == memoryLimit {
                    memoryEnd = bytes.count
                }
            }
            if primaryLimit == 0 { primaryEnd = blockStart }
            if memoryLimit == primaryLimit { memoryEnd = primaryEnd }
            if bytes.last != Self.separator { bytes.append(Self.separator) }
            primaryEnds.append(primaryEnd)
            memoryEnds.append(memoryEnd)

            packedDays.append(SearchDateFilter.pack(dayKey: meta.dayKey))
            var mask: UInt8 = 0
            if meta.isVideo { mask |= Self.flagVideo }
            if meta.isLivePhoto { mask |= Self.flagLivePhoto }
            if meta.isFavorite { mask |= Self.flagFavorite }
            if meta.hasWrittenMemory { mask |= Self.flagWrittenMemory }
            flags.append(mask)
            if !meta.exactTokens.isEmpty {
                var seenTokens = Set<String>()
                for token in meta.exactTokens {
                    let folded = SearchFolding.fold(token.trimmingCharacters(in: .whitespacesAndNewlines))
                    guard !folded.isEmpty, seenTokens.insert(folded).inserted else { continue }
                    exactTokenBlocks[folded, default: []].append(blockIndex)
                }
            }
        }
        self.bytes = bytes
        self.starts = starts
        self.primaryEnds = primaryEnds
        self.memoryEnds = memoryEnds
        self.ids = ids
        self.packedDays = packedDays
        self.flags = flags
        self.exactTokenBlocks = exactTokenBlocks
    }

    /// How many photos the corpus holds.
    public var count: Int { ids.count }

    /// Folded bytes held, for measurements.
    public var byteCount: Int { bytes.count }

    /// The photos matching `query` (including natural-language dates, facets,
    /// CJK compound segmentation and whole-word exact tokens). Nil when the
    /// query has no words.
    public func ids(matching query: String) -> Set<String>? {
        ids(matching: query, referenceDay: nil)
    }

    public func ids(matching query: String, referenceDay: NaturalSearchQueryParser.CalendarDay?) -> Set<String>? {
        let parsed = NaturalSearchQueryParser.parse(query, referenceDay: referenceDay)
        guard !parsed.isEmpty else { return nil }
        return ids(matchingParsed: parsed)
    }

    /// Multi-signal integer relevance scores for matching photos.
    ///
    /// Ranking order:
    /// - Title / chapter / place / person / tag exact or prefix match (highest)
    /// - Memory body match (medium)
    /// - Comment / reply / visual scene / secondary mention (base)
    /// - Boosted by favorites and authored memories.
    public func scoredIDs(
        matching query: String,
        referenceDay: NaturalSearchQueryParser.CalendarDay? = nil
    ) -> [String: Int]? {
        let parsed = NaturalSearchQueryParser.parse(query, referenceDay: referenceDay)
        guard !parsed.isEmpty else { return nil }
        return scoredIDs(matchingParsed: parsed)
    }

    func scoredIDs(matchingParsed parsed: ParsedSearchQuery) -> [String: Int] {
        let matched = matchedBlocks(for: parsed)
        guard !matched.isEmpty else { return [:] }
        var scores: [String: Int] = [:]
        scores.reserveCapacity(matched.count)
        bytes.withUnsafeBufferPointer { (hay: UnsafeBufferPointer<UInt8>) in
            for block in matched {
                let blockStart = starts[block]
                let blockEnd = end(of: block)
                let primaryEnd = primaryEnds[block]
                let memoryEnd = memoryEnds[block]
                let hasTiers = primaryEnd > blockStart || memoryEnd > blockStart

                var score = 10
                for term in parsed.terms {
                    score += bestTermScore(
                        term,
                        in: block,
                        hay: hay,
                        blockStart: blockStart,
                        primaryEnd: primaryEnd,
                        memoryEnd: memoryEnd,
                        blockEnd: blockEnd,
                        hasTiers: hasTiers
                    )
                }
                if !parsed.dateFilters.isEmpty { score += 20 }
                if !parsed.facets.isEmpty { score += 15 }
                if (flags[block] & Self.flagFavorite) != 0 { score += 15 }
                if (flags[block] & Self.flagWrittenMemory) != 0 { score += 10 }
                scores[ids[block]] = score
            }
        }
        return scores
    }

    private func bestTermScore(
        _ term: SearchQueryTerm,
        in block: Int,
        hay: UnsafeBufferPointer<UInt8>,
        blockStart: Int,
        primaryEnd: Int,
        memoryEnd: Int,
        blockEnd: Int,
        hasTiers: Bool
    ) -> Int {
        var best = 0
        for alternative in term.alternatives {
            var altTotal = 0
            for token in alternative {
                let pin = Array(token.utf8)
                guard !pin.isEmpty else { continue }
                let tokenScore = pin.withUnsafeBufferPointer { (pinBuf: UnsafeBufferPointer<UInt8>) -> Int in
                    var score = 0
                    if hasTiers {
                        if let hit = bestLineMatch(hay, pinBuf, from: blockStart, to: primaryEnd) {
                            score = max(score, hit == .exact ? 120 : (hit == .prefix ? 95 : 75))
                        }
                        if exactTokenBlocks[token]?.contains(block) == true {
                            score = max(score, 85)
                        }
                        if score == 0, search(hay, pinBuf, from: primaryEnd, to: memoryEnd) != nil {
                            score = 45
                        }
                        if score == 0, search(hay, pinBuf, from: memoryEnd, to: blockEnd) != nil {
                            score = 20
                        }
                    } else {
                        if let hit = bestLineMatch(hay, pinBuf, from: blockStart, to: blockEnd) {
                            score = max(score, hit == .exact ? 90 : (hit == .prefix ? 70 : 50))
                        }
                        if exactTokenBlocks[token]?.contains(block) == true {
                            score = max(score, 80)
                        }
                    }
                    return score
                }
                altTotal += tokenScore
            }
            if !alternative.isEmpty {
                best = max(best, altTotal / alternative.count)
            }
        }
        return best
    }

    private enum LineMatchStrength {
        case exact
        case prefix
        case substring
    }

    /// Scans `from..<to` for the strongest match of `pin` relative to newline
    /// boundaries: full-line exact > line prefix > substring.
    private func bestLineMatch(
        _ hay: UnsafeBufferPointer<UInt8>,
        _ pin: UnsafeBufferPointer<UInt8>,
        from: Int,
        to: Int
    ) -> LineMatchStrength? {
        guard to > from, pin.count > 0, to - from >= pin.count else { return nil }
        var position = from
        var best: LineMatchStrength?
        while let hit = search(hay, pin, from: position, to: to) {
            let atStart = hit == from || hay[hit - 1] == Self.separator
            let endPos = hit + pin.count
            let atEnd = endPos == to || hay[endPos] == Self.separator
            if atStart && atEnd {
                return .exact
            }
            if atStart {
                best = .prefix
            } else if best == nil {
                best = .substring
            }
            position = hit + 1
        }
        return best
    }

    /// Folded words, rarest-looking first: the longest word usually leaves
    /// the fewest photos, and later words only check those.
    static func ordered(_ words: [String]) -> [[UInt8]] {
        words.sorted { $0.utf8.count > $1.utf8.count }.map { Array($0.utf8) }
    }

    /// The photos holding every one of `ordered`, words already folded.
    func ids(matchingOrderedWords ordered: [[UInt8]]) -> Set<String> {
        var blocks: Set<Int>? = nil
        for word in ordered {
            let found: Set<Int> = blocksContaining(word, among: blocks)
            if found.isEmpty { return [] }
            blocks = found
        }
        return Set((blocks ?? []).map { ids[$0] })
    }

    func ids(matchingParsed parsed: ParsedSearchQuery) -> Set<String> {
        let blocks = matchedBlocks(for: parsed)
        if blocks.isEmpty { return [] }
        return Set(blocks.map { ids[$0] })
    }

    private func matchedBlocks(for parsed: ParsedSearchQuery) -> Set<Int> {
        guard !ids.isEmpty else { return [] }
        var candidates: Set<Int>? = nil

        // 1. Apply structured date filters first: integer dayKey scan is O(N)
        //    over L2-resident Int32s and immediately slashes candidates.
        for filter in parsed.dateFilters {
            let found = blocksMatchingDate(filter, among: candidates)
            if found.isEmpty { return [] }
            candidates = found
        }

        // 2. Apply soft facets (metadata flag OR text substring fallback).
        for facet in parsed.facets {
            let found = blocksMatchingFacet(facet, among: candidates)
            if found.isEmpty { return [] }
            candidates = found
        }

        // 3. Apply text / exact-token terms, rarest-looking (longest) first.
        let orderedTerms = parsed.terms.sorted { $0.raw.utf8.count > $1.raw.utf8.count }
        for term in orderedTerms {
            let found = blocksMatchingTerm(term, among: candidates)
            if found.isEmpty { return [] }
            candidates = found
        }

        return candidates ?? []
    }

    private func blocksMatchingDate(_ filter: SearchDateFilter, among candidates: Set<Int>?) -> Set<Int> {
        var found = Set<Int>()
        var fallbackBlocks: Set<Int>? = nil
        func textMatchesFallback(_ block: Int) -> Bool {
            guard let fallback = filter.fallbackText, !fallback.isEmpty else { return false }
            if fallbackBlocks == nil {
                fallbackBlocks = blocksContaining(Array(fallback.utf8), among: candidates)
            }
            return fallbackBlocks?.contains(block) == true
        }
        let allowTextFallbackWhenDated: Bool
        switch filter {
        case .months, .weekends:
            allowTextFallbackWhenDated = true
        case .range:
            allowTextFallbackWhenDated = false
        }
        if let candidates {
            for block in candidates {
                let day = packedDays[block]
                if day > 0 {
                    if filter.matches(packedDay: day) || (allowTextFallbackWhenDated && textMatchesFallback(block)) {
                        found.insert(block)
                    }
                } else if textMatchesFallback(block) {
                    found.insert(block)
                }
            }
        } else {
            for block in 0..<ids.count {
                let day = packedDays[block]
                if day > 0 {
                    if filter.matches(packedDay: day) || (allowTextFallbackWhenDated && textMatchesFallback(block)) {
                        found.insert(block)
                    }
                } else if textMatchesFallback(block) {
                    found.insert(block)
                }
            }
        }
        return found
    }

    private func blocksMatchingFacet(_ facet: SearchFacet, among candidates: Set<Int>?) -> Set<Int> {
        let mask: UInt8
        switch facet {
        case .video: mask = Self.flagVideo
        case .livePhoto: mask = Self.flagLivePhoto
        case .favorite: mask = Self.flagFavorite
        case .hasWrittenMemory: mask = Self.flagWrittenMemory
        }
        var found = Set<Int>()
        if let candidates {
            for block in candidates where (flags[block] & mask) != 0 {
                found.insert(block)
            }
        } else {
            for block in 0..<ids.count where (flags[block] & mask) != 0 {
                found.insert(block)
            }
        }
        // Soft fallback: also match photos whose text literally contains the word.
        let textHits = blocksContaining(Array(facet.word.utf8), among: candidates)
        found.formUnion(textHits)
        return found
    }

    private func blocksMatchingTerm(_ term: SearchQueryTerm, among candidates: Set<Int>?) -> Set<Int> {
        var union = Set<Int>()
        for alternative in term.alternatives {
            var altBlocks = candidates
            var empty = false
            // Longest token in the alternative first.
            let sortedTokens = alternative.sorted { $0.utf8.count > $1.utf8.count }
            for token in sortedTokens {
                let tokenHits = blocksMatchingSingleToken(token, among: altBlocks)
                if tokenHits.isEmpty {
                    empty = true
                    break
                }
                altBlocks = tokenHits
            }
            if !empty, let altBlocks {
                union.formUnion(altBlocks)
            }
        }
        return union
    }

    /// Matches one folded token via either the whole-word exact-token index OR
    /// substring scan in `bytes`.
    private func blocksMatchingSingleToken(_ token: String, among candidates: Set<Int>?) -> Set<Int> {
        var found = blocksContaining(Array(token.utf8), among: candidates)
        if let exact = exactTokenBlocks[token] {
            if let candidates {
                for block in exact where candidates.contains(block) {
                    found.insert(block)
                }
            } else {
                found.formUnion(exact)
            }
        }
        return found
    }

    /// Blocks holding `needle`, all of them or only those in `candidates`.
    private func blocksContaining(_ needle: [UInt8], among candidates: Set<Int>?) -> Set<Int> {
        guard !needle.isEmpty, !bytes.isEmpty else { return [] }
        var found = Set<Int>()
        bytes.withUnsafeBufferPointer { (hay: UnsafeBufferPointer<UInt8>) in
            needle.withUnsafeBufferPointer { (pin: UnsafeBufferPointer<UInt8>) in
                if let candidates {
                    for block in candidates where search(hay, pin, from: starts[block], to: end(of: block)) != nil {
                        found.insert(block)
                    }
                    return
                }
                var position = 0
                while let hit = search(hay, pin, from: position, to: hay.count) {
                    let block = self.block(at: hit)
                    found.insert(block)
                    // The rest of this photo cannot add anything.
                    position = end(of: block)
                }
            }
        }
        return found
    }

    private func end(of block: Int) -> Int {
        block + 1 < starts.count ? starts[block + 1] : bytes.count
    }

    /// The block a byte offset falls in.
    private func block(at offset: Int) -> Int {
        var low = 0
        var high = starts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if starts[mid] <= offset { low = mid } else { high = mid - 1 }
        }
        return low
    }

    /// The first offset in `from..<to` where `pin` starts, or nil. UTF-8 is
    /// self-synchronizing, so a match of whole characters is a byte match.
    private func search(_ hay: UnsafeBufferPointer<UInt8>, _ pin: UnsafeBufferPointer<UInt8>, from: Int, to: Int) -> Int? {
        let length = pin.count
        guard length > 0, to - from >= length else { return nil }
        let first: UInt8 = pin[0]
        var index = from
        let last = to - length
        while index <= last {
            if hay[index] == first {
                var matched = 1
                while matched < length && hay[index + matched] == pin[matched] { matched += 1 }
                if matched == length { return index }
            }
            index += 1
        }
        return nil
    }
}
