import Foundation

/// Proper-noun glossary used to protect personal names, nicknames, and user's
/// private place aliases during translation.
///
/// Product rule (2026-12-15 decision D4):
/// - Person names (`Person.name`), nicknames (`AuthorNames`), private place
///   aliases, and emojis are ALWAYS protected from translation.
/// - Well-known cities, regions, and public landmarks (such as `"München"` or
///   `"Schloss Neuschwanstein"`) are NOT added here so they translate naturally
///   into the viewer's language.
public struct TranslationGlossary: Equatable, Hashable, Sendable, Codable {
    public let personNames: [String]
    public let nicknames: [String]
    public let privatePlaceAliases: [String]

    public static let empty = TranslationGlossary()

    public init(
        personNames: [String] = [],
        nicknames: [String] = [],
        privatePlaceAliases: [String] = []
    ) {
        self.personNames = Self.normalize(personNames)
        self.nicknames = Self.normalize(nicknames)
        self.privatePlaceAliases = Self.normalize(privatePlaceAliases)
    }

    public var isEmpty: Bool {
        personNames.isEmpty && nicknames.isEmpty && privatePlaceAliases.isEmpty
    }

    /// Deterministic case- and order-insensitive SHA-256 fingerprint of this
    /// glossary's canonical contents, suitable for `TranslationCacheKey.glossaryHash`.
    public var fingerprint: String {
        guard !isEmpty else { return "none" }
        let payload = [
            "p:" + personNames.map { $0.lowercased() }.sorted().joined(separator: "\u{1F}"),
            "n:" + nicknames.map { $0.lowercased() }.sorted().joined(separator: "\u{1F}"),
            "a:" + privatePlaceAliases.map { $0.lowercased() }.sorted().joined(separator: "\u{1F}"),
        ].joined(separator: "\u{1E}")
        return FilmHash.sha256Hex(Data(payload.utf8))
    }

    private enum CodingKeys: String, CodingKey {
        case personNames
        case nicknames
        case privatePlaceAliases
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let personNames = try container.decodeIfPresent([String].self, forKey: .personNames) ?? []
        let nicknames = try container.decodeIfPresent([String].self, forKey: .nicknames) ?? []
        let privatePlaceAliases = try container.decodeIfPresent([String].self, forKey: .privatePlaceAliases) ?? []
        self.init(
            personNames: personNames,
            nicknames: nicknames,
            privatePlaceAliases: privatePlaceAliases
        )
    }

    private static func normalize(_ items: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for raw in items {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let dedupeKey = trimmed.lowercased()
            if seen.insert(dedupeKey).inserted {
                result.append(trimmed)
            }
        }
        return result.sorted { lhs, rhs in
            if lhs.count != rhs.count {
                return lhs.count > rhs.count
            }
            return lhs < rhs
        }
    }
}

/// A non-overlapping substring inside a source text that must not be altered by
/// translation.
public struct ProtectedSpan: Equatable, Hashable, Sendable {
    public enum Kind: String, Equatable, Hashable, Sendable, Codable {
        case personName
        case nickname
        case privatePlaceAlias
        case emoji
        case url
        case inlineTargetLanguage
    }

    public let range: Range<String.Index>
    public let text: String
    public let kind: Kind

    public init(range: Range<String.Index>, text: String, kind: Kind) {
        self.range = range
        self.text = text
        self.kind = kind
    }
}

/// Mapping between a single temporary placeholder token and the original text
/// it stands in for (used on platforms without `AttributedString.skipsTranslation`,
/// such as macOS 15.0–26.3).
public struct PlaceholderMapping: Equatable, Hashable, Sendable {
    public let token: String
    public let originalText: String
    public let kind: ProtectedSpan.Kind

    public init(token: String, originalText: String, kind: ProtectedSpan.Kind) {
        self.token = token
        self.originalText = originalText
        self.kind = kind
    }
}

/// Result of restoring placeholders after a translation engine returns text.
public struct PlaceholderRestorationResult: Equatable, Hashable, Sendable {
    public enum Status: Equatable, Hashable, Sendable {
        /// Every placeholder appeared exactly once and was restored verbatim.
        case exact
        /// Placeholders had minor engine formatting drift (case or inner spaces)
        /// and were safely recovered exactly once each.
        case recovered
        /// One or more placeholders were missing or duplicated by the engine.
        /// `text` falls back to `fallback` so raw placeholder tokens never leak
        /// to the user.
        case corrupted(missingTokens: [String], duplicateTokens: [String])
    }

    public let text: String
    public let status: Status

    public var isIntact: Bool {
        switch status {
        case .exact, .recovered: return true
        case .corrupted: return false
        }
    }

    public init(text: String, status: Status) {
        self.text = text
        self.status = status
    }
}

/// Protected representation of a source text, serving all three consumers from
/// one pass:
/// 1. `spans`: exact `Range<String.Index>` intervals for iOS/macOS 26.4+
///    `AttributedString.skipsTranslation = true`.
/// 2. `placeholderText` + `restore(translatedText:fallback:)`: safe placeholder
///    substitution with corruption detection for macOS 15.0–26.3.
/// 3. `matchedGlossaryTerms`: only the glossary entries actually hit in this
///    text (for cloud AI prompts, never sending the full library).
public struct ProtectedText: Equatable, Hashable, Sendable {
    public let originalText: String
    public let spans: [ProtectedSpan]
    public let placeholderText: String
    public let mappings: [PlaceholderMapping]

    public var hasProtectedSpans: Bool {
        !spans.isEmpty
    }

    /// Deduplicated glossary terms (person names, nicknames, private place
    /// aliases) actually present in `originalText`, preserving first-seen order.
    public var matchedGlossaryTerms: [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for span in spans {
            switch span.kind {
            case .personName, .nickname, .privatePlaceAlias:
                let key = span.text.lowercased()
                if seen.insert(key).inserted {
                    result.append(span.text)
                }
            case .emoji, .url, .inlineTargetLanguage:
                continue
            }
        }
        return result
    }

    /// Deterministic fingerprint of only the glossary terms matched in this text.
    public var matchedTermsFingerprint: String {
        let terms = matchedGlossaryTerms.map { $0.lowercased() }.sorted()
        guard !terms.isEmpty else { return "none" }
        return FilmHash.sha256Hex(Data(terms.joined(separator: "\u{1F}").utf8))
    }

    public init(
        originalText: String,
        spans: [ProtectedSpan],
        placeholderText: String,
        mappings: [PlaceholderMapping]
    ) {
        self.originalText = originalText
        self.spans = spans
        self.placeholderText = placeholderText
        self.mappings = mappings
    }

    /// Restores placeholders in `translatedText` back to their original values.
    ///
    /// If any placeholder is missing or duplicated (engine corruption), returns
    /// `.corrupted(...)` with `text` set to `fallback ?? originalText` so raw
    /// placeholder markers never leak into the UI.
    public func restore(
        translatedText: String,
        fallback: String? = nil
    ) -> PlaceholderRestorationResult {
        guard !mappings.isEmpty else {
            return PlaceholderRestorationResult(text: translatedText, status: .exact)
        }

        // First try exact literal matches.
        var exactMissing: [String] = []
        var exactDuplicates: [String] = []
        for mapping in mappings {
            let count = Self.countLiteralOccurrences(of: mapping.token, in: translatedText)
            if count == 0 {
                exactMissing.append(mapping.token)
            } else if count > 1 {
                exactDuplicates.append(mapping.token)
            }
        }

        if exactMissing.isEmpty && exactDuplicates.isEmpty {
            var restored = translatedText
            for mapping in mappings {
                restored = restored.replacingOccurrences(of: mapping.token, with: mapping.originalText)
            }
            if let stray = Self.findStrayPlaceholderTokens(in: restored, mappings: mappings) {
                return PlaceholderRestorationResult(
                    text: fallback ?? originalText,
                    status: .corrupted(missingTokens: [], duplicateTokens: stray)
                )
            }
            return PlaceholderRestorationResult(text: restored, status: .exact)
        }

        // If exact matching failed only due to minor case or whitespace inside
        // the placeholder brackets (e.g. "⟪ m0 ⟫"), attempt tolerant recovery.
        var recoveredMissing: [String] = []
        var recoveredDuplicates: [String] = []
        var recoveredMatches: [(range: Range<String.Index>, replacement: String)] = []

        for mapping in mappings {
            let ranges = Self.findTolerantRanges(for: mapping.token, in: translatedText)
            if ranges.isEmpty {
                recoveredMissing.append(mapping.token)
            } else if ranges.count > 1 {
                recoveredDuplicates.append(mapping.token)
            } else {
                recoveredMatches.append((ranges[0], mapping.originalText))
            }
        }

        if recoveredMissing.isEmpty && recoveredDuplicates.isEmpty {
            let sorted = recoveredMatches.sorted { $0.range.lowerBound < $1.range.lowerBound }
            // Ensure recovered matches do not overlap.
            var hasOverlap = false
            for idx in 1..<sorted.count {
                if sorted[idx].range.lowerBound < sorted[idx - 1].range.upperBound {
                    hasOverlap = true
                    break
                }
            }
            if !hasOverlap {
                var restored = translatedText
                for match in sorted.reversed() {
                    restored.replaceSubrange(match.range, with: match.replacement)
                }
                if let stray = Self.findStrayPlaceholderTokens(in: restored, mappings: mappings) {
                    return PlaceholderRestorationResult(
                        text: fallback ?? originalText,
                        status: .corrupted(missingTokens: [], duplicateTokens: stray)
                    )
                }
                return PlaceholderRestorationResult(text: restored, status: .recovered)
            }
        }

        return PlaceholderRestorationResult(
            text: fallback ?? originalText,
            status: .corrupted(
                missingTokens: recoveredMissing.isEmpty ? exactMissing : recoveredMissing,
                duplicateTokens: recoveredDuplicates.isEmpty ? exactDuplicates : recoveredDuplicates
            )
        )
    }

    private static func countLiteralOccurrences(of needle: String, in haystack: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var searchStart = haystack.startIndex
        while searchStart < haystack.endIndex,
              let range = haystack.range(of: needle, range: searchStart..<haystack.endIndex)
        {
            count += 1
            searchStart = range.upperBound
        }
        return count
    }

    /// Matches a token such as `"⟪MT0⟫"` allowing case changes and optional
    /// inner whitespace around the core identifier (e.g. `"⟪ mt0 ⟫"`).
    private static func findTolerantRanges(for token: String, in text: String) -> [Range<String.Index>] {
        guard token.hasPrefix("⟪"), token.hasSuffix("⟫") else {
            return literalRanges(of: token, in: text)
        }
        let inner = String(token.dropFirst().dropLast())
        let escapedInner = NSRegularExpression.escapedPattern(for: inner)
        let pattern = "⟪\\s*" + escapedInner + "\\s*⟫"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return literalRanges(of: token, in: text)
        }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: nsRange).compactMap { match in
            Range(match.range, in: text)
        }
    }

    private static func literalRanges(of needle: String, in haystack: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var searchStart = haystack.startIndex
        while searchStart < haystack.endIndex,
              let range = haystack.range(of: needle, range: searchStart..<haystack.endIndex)
        {
            ranges.append(range)
            searchStart = range.upperBound
        }
        return ranges
    }

    /// Scans `restoredText` for any hallucinated placeholder markers sharing our
    /// prefix (e.g. `"⟪MT99⟫"`) that were not part of `mappings`.
    private static func findStrayPlaceholderTokens(
        in restoredText: String,
        mappings: [PlaceholderMapping]
    ) -> [String]? {
        guard let firstToken = mappings.first?.token,
              firstToken.hasPrefix("⟪"),
              firstToken.hasSuffix("⟫")
        else {
            return nil
        }
        let inner = String(firstToken.dropFirst().dropLast())
        let prefix = String(inner.prefix { !$0.isNumber })
        guard !prefix.isEmpty else { return nil }

        let escapedPrefix = NSRegularExpression.escapedPattern(for: prefix)
        let pattern = "⟪\\s*" + escapedPrefix + "\\d+\\s*⟫"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let nsRange = NSRange(restoredText.startIndex..<restoredText.endIndex, in: restoredText)
        let stray = regex.matches(in: restoredText, range: nsRange).compactMap { match -> String? in
            Range(match.range, in: restoredText).map { String(restoredText[$0]) }
        }
        return stray.isEmpty ? nil : stray
    }
}

/// Identifies and protects person names, nicknames, private place aliases,
/// emojis, URLs, and inline target-language phrases so translators leave them
/// untouched while well-known cities and landmarks translate naturally.
public enum GlossaryProtector {
    /// Finds all non-overlapping protected spans in `text`, ordered by start
    /// index.
    public static func findProtectedSpans(
        in text: String,
        glossary: TranslationGlossary = .empty,
        sourceLanguage: TranslationLanguage? = nil,
        targetLanguage: TranslationLanguage? = nil
    ) -> [ProtectedSpan] {
        guard !text.isEmpty else { return [] }

        // 1. URLs (Tier 0 — never split URLs or match names inside them).
        let urlSpans = findURLRanges(in: text).map {
            ProtectedSpan(range: $0, text: String(text[$0]), kind: .url)
        }
        var accepted = resolveWithinTier(urlSpans.map { (0, $0) }, existing: [])

        // 2. Glossary entries (Tier 1): person names, nicknames, private place
        // aliases. Public cities and landmarks (München, Schloss Neuschwanstein)
        // are intentionally excluded unless explicitly listed as a private alias.
        var glossaryCandidates: [(priority: Int, span: ProtectedSpan)] = []
        let termGroups: [(terms: [String], kind: ProtectedSpan.Kind, priority: Int)] = [
            (glossary.personNames, .personName, 1),
            (glossary.nicknames, .nickname, 2),
            (glossary.privatePlaceAliases, .privatePlaceAlias, 3),
        ]
        for group in termGroups {
            for term in group.terms {
                for range in findGlossaryMatches(for: term, in: text) {
                    glossaryCandidates.append((
                        group.priority,
                        ProtectedSpan(range: range, text: String(text[range]), kind: group.kind)
                    ))
                }
            }
        }
        accepted.append(contentsOf: resolveWithinTier(glossaryCandidates, existing: accepted))

        // 3. Emoji runs (Tier 2).
        let emojiCandidates = findEmojiRanges(in: text).map {
            (4, ProtectedSpan(range: $0, text: String(text[$0]), kind: .emoji))
        }
        accepted.append(contentsOf: resolveWithinTier(emojiCandidates, existing: accepted))

        // 4. Inline target-language Hanzi spans inside a non-Chinese,
        // non-Japanese sentence (e.g. "糖醋排骨" inside German when target is
        // zh-Hans). Japanese source / Kana text is explicitly excluded so
        // Japanese kanji are never locked on ja -> zh translation.
        // Any portion overlapping a Tier 1 glossary span (e.g. "小满" inside
        // "小满去吃饭") is carved out so the glossary span stays intact for
        // `matchedGlossaryTerms` while surrounding Hanzi remain protected.
        let script = LanguageDetectionRules.dominantScript(in: text)
        let isExplicitNonCJKSource: Bool = {
            guard let sourceLanguage else { return false }
            return !sourceLanguage.isChinese && sourceLanguage.primaryCode != "ja"
        }()
        if let targetLanguage,
           targetLanguage.isChinese,
           sourceLanguage?.isChinese != true,
           sourceLanguage?.primaryCode != "ja",
           script != .kana,
           (isExplicitNonCJKSource || script != .han)
        {
            var inlineCandidates: [(priority: Int, span: ProtectedSpan)] = []
            for hanRange in findInlineHanRanges(in: text) {
                for carvedRange in subtractRanges(accepted.map(\.range), from: hanRange) {
                    inlineCandidates.append((
                        5,
                        ProtectedSpan(range: carvedRange, text: String(text[carvedRange]), kind: .inlineTargetLanguage)
                    ))
                }
            }
            accepted.append(contentsOf: resolveWithinTier(inlineCandidates, existing: accepted))
        }

        return accepted.sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    /// Produces a `ProtectedText` containing both exact `spans` (for
    /// `AttributedString.skipsTranslation`) and collision-free `placeholderText`
    /// + `mappings` (for engines without native skip attributes).
    public static func protect(
        _ text: String,
        glossary: TranslationGlossary = .empty,
        sourceLanguage: TranslationLanguage? = nil,
        targetLanguage: TranslationLanguage? = nil
    ) -> ProtectedText {
        let spans = findProtectedSpans(
            in: text,
            glossary: glossary,
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage
        )
        guard !spans.isEmpty else {
            return ProtectedText(
                originalText: text,
                spans: [],
                placeholderText: text,
                mappings: []
            )
        }

        // Choose a prefix that never collides (case-insensitively) with anything
        // already in `text` so tolerant restoration cannot false-match literal text.
        var prefix = "MT"
        while text.range(of: "⟪\(prefix)", options: [.caseInsensitive]) != nil {
            prefix += "X"
        }

        var output = ""
        output.reserveCapacity(text.count + spans.count * 8)
        var mappings: [PlaceholderMapping] = []
        mappings.reserveCapacity(spans.count)

        var cursor = text.startIndex
        for (index, span) in spans.enumerated() {
            output.append(contentsOf: text[cursor..<span.range.lowerBound])
            let token = "⟪\(prefix)\(index)⟫"
            output.append(token)
            mappings.append(PlaceholderMapping(token: token, originalText: span.text, kind: span.kind))
            cursor = span.range.upperBound
        }
        output.append(contentsOf: text[cursor..<text.endIndex])

        return ProtectedText(
            originalText: text,
            spans: spans,
            placeholderText: output,
            mappings: mappings
        )
    }

    /// Returns `true` when `character` is an emoji extended grapheme cluster,
    /// accurately excluding plain ASCII digits (`"0"`–`"9"`), `"#"`, and `"*"`
    /// unless they carry an emoji variation selector (`U+FE0F`) or keycap
    /// combiner (`U+20E3`).
    public static func isEmojiCharacter(_ character: Character) -> Bool {
        let scalars = character.unicodeScalars
        if scalars.contains(where: { $0.properties.isEmojiPresentation }) {
            return true
        }
        let hasEmojiScalar = scalars.contains(where: { $0.properties.isEmoji })
        guard hasEmojiScalar else { return false }
        return scalars.contains(where: { $0.value == 0xFE0F || $0.value == 0x20E3 })
    }

    // MARK: - Matchers

    private static func findGlossaryMatches(for term: String, in text: String) -> [Range<String.Index>] {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let requiresWordBoundaries = trimmed.unicodeScalars.contains { isWordBoundaryScalar($0) }

        // Avoid 1-character alphabetic/digit noise (such as "a" or "I") matching
        // across sentences.
        if requiresWordBoundaries && trimmed.count < 2 {
            return []
        }

        let compareOptions: String.CompareOptions = requiresWordBoundaries ? [.caseInsensitive] : []
        var matches: [Range<String.Index>] = []
        var searchStart = text.startIndex

        while searchStart < text.endIndex,
              let range = text.range(of: trimmed, options: compareOptions, range: searchStart..<text.endIndex)
        {
            if !requiresWordBoundaries || hasWordBoundaries(range, in: text) {
                matches.append(range)
                searchStart = range.upperBound
            } else {
                searchStart = text.index(after: range.lowerBound)
            }
        }
        return matches
    }

    private static func hasWordBoundaries(_ range: Range<String.Index>, in text: String) -> Bool {
        if range.lowerBound > text.startIndex {
            let beforeIndex = text.index(before: range.lowerBound)
            if isWordCharacter(text[beforeIndex]) {
                return false
            }
        }
        if range.upperBound < text.endIndex {
            if isWordCharacter(text[range.upperBound]) {
                return false
            }
        }
        return true
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character.unicodeScalars.contains { isWordBoundaryScalar($0) }
    }

    /// True for alphabetic scripts with word boundaries (Latin, Cyrillic,
    /// Greek, etc.) and digits; false for unspaced CJK/Kana/Hangul/Thai scripts.
    private static func isWordBoundaryScalar(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.numericType != nil {
            return true
        }
        guard scalar.properties.isAlphabetic else { return false }
        let v = scalar.value
        let isUnspacedScript = LanguageDetectionRules.isHanScalar(scalar)
            || (0x3040...0x30FF).contains(v)
            || (0x31F0...0x31FF).contains(v)
            || (0xAC00...0xD7AF).contains(v)
            || (0x1100...0x11FF).contains(v)
            || (0x0E00...0x0E7F).contains(v)
        return !isUnspacedScript
    }

    private static func findEmojiRanges(in text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var runStart: String.Index?
        var index = text.startIndex

        while index < text.endIndex {
            let next = text.index(after: index)
            if isEmojiCharacter(text[index]) {
                if runStart == nil {
                    runStart = index
                }
            } else if let start = runStart {
                ranges.append(start..<index)
                runStart = nil
            }
            index = next
        }
        if let start = runStart {
            ranges.append(start..<text.endIndex)
        }
        return ranges
    }

    static func findURLRanges(in text: String) -> [Range<String.Index>] {
        let pattern = #"(?:https?://|www\.)[^\s<>()\[\]\"'，。！？；：（）“”‘’「」『』【】《》]+"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: nsRange).compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            // Trim trailing sentence punctuation such as "." or ",".
            var end = range.upperBound
            while end > range.lowerBound {
                let prev = text.index(before: end)
                let ch = text[prev]
                if ".,!?;:".contains(ch) {
                    end = prev
                } else {
                    break
                }
            }
            return end > range.lowerBound ? range.lowerBound..<end : nil
        }
    }

    private static func findInlineHanRanges(in text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var runStart: String.Index?
        var index = text.startIndex

        while index < text.endIndex {
            let next = text.index(after: index)
            let isHanChar = text[index].unicodeScalars.contains { LanguageDetectionRules.isHanScalar($0) }
            if isHanChar {
                if runStart == nil {
                    runStart = index
                }
            } else if let start = runStart {
                ranges.append(start..<index)
                runStart = nil
            }
            index = next
        }
        if let start = runStart {
            ranges.append(start..<text.endIndex)
        }
        return ranges
    }

    private static func resolveWithinTier(
        _ candidates: [(priority: Int, span: ProtectedSpan)],
        existing: [ProtectedSpan]
    ) -> [ProtectedSpan] {
        // Within a tier, prefer longer spans first (e.g. "Anna Maria" over
        // "Anna"), then higher priority, then earlier position.
        let ordered = candidates.sorted { lhs, rhs in
            if lhs.span.text.count != rhs.span.text.count {
                return lhs.span.text.count > rhs.span.text.count
            }
            if lhs.priority != rhs.priority {
                return lhs.priority < rhs.priority
            }
            return lhs.span.range.lowerBound < rhs.span.range.lowerBound
        }

        var accepted: [ProtectedSpan] = []
        for candidate in ordered {
            let overlapsExisting = existing.contains { span in
                candidate.span.range.lowerBound < span.range.upperBound
                    && span.range.lowerBound < candidate.span.range.upperBound
            }
            if overlapsExisting {
                continue
            }
            let overlapsAccepted = accepted.contains { span in
                candidate.span.range.lowerBound < span.range.upperBound
                    && span.range.lowerBound < candidate.span.range.upperBound
            }
            if !overlapsAccepted {
                accepted.append(candidate.span)
            }
        }
        return accepted
    }

    /// Subtracts already-accepted ranges from `range`, returning any remaining
    /// non-empty subranges in ascending order.
    private static func subtractRanges(
        _ excluded: [Range<String.Index>],
        from range: Range<String.Index>
    ) -> [Range<String.Index>] {
        let overlapping = excluded
            .filter { $0.lowerBound < range.upperBound && range.lowerBound < $0.upperBound }
            .sorted { $0.lowerBound < $1.lowerBound }
        guard !overlapping.isEmpty else { return [range] }

        var pieces: [Range<String.Index>] = []
        var cursor = range.lowerBound
        for cut in overlapping {
            if cursor < cut.lowerBound {
                pieces.append(cursor..<cut.lowerBound)
            }
            if cut.upperBound > cursor {
                cursor = cut.upperBound
            }
        }
        if cursor < range.upperBound {
            pieces.append(cursor..<range.upperBound)
        }
        return pieces
    }
}
