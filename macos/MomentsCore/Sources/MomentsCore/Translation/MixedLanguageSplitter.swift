import Foundation

/// One ordered piece of a text document produced by `MixedLanguageSplitter`.
public struct TranslationSegment: Equatable, Hashable, Sendable {
    public enum Action: Equatable, Hashable, Sendable {
        /// Keep `text` verbatim (whitespace, paragraph breaks, already in the
        /// target language, or non-translatable emoji/numbers/URLs).
        case keepOriginal
        /// Translate `text` from `sourceLanguage` into the target language.
        case translate(sourceLanguage: TranslationLanguage)
    }

    /// Stable identifier suitable for `TranslationSession.Request.clientIdentifier`.
    public let id: String
    public let text: String
    public let action: Action

    public init(id: String, text: String, action: Action) {
        self.id = id
        self.text = text
        self.action = action
    }

    public var sourceLanguage: TranslationLanguage? {
        if case .translate(let source) = action {
            return source
        }
        return nil
    }
}

/// Complete segmentation and routing plan for translating a possibly
/// multi-paragraph, mixed-language text while preserving exact formatting.
public struct TranslationPlan: Equatable, Hashable, Sendable {
    public let targetLanguage: TranslationLanguage
    public let segments: [TranslationSegment]

    public init(targetLanguage: TranslationLanguage, segments: [TranslationSegment]) {
        self.targetLanguage = targetLanguage
        self.segments = segments
    }

    /// Segments that need translation, in original document order.
    public var translatableSegments: [TranslationSegment] {
        segments.filter { $0.sourceLanguage != nil }
    }

    /// Whether any segment in this plan requires translation.
    public var needsTranslation: Bool {
        segments.contains { $0.sourceLanguage != nil }
    }

    /// Translatable segments bucketed by their detected source language so
    /// engines requiring homogeneous batches (such as Apple `TranslationSession`)
    /// can translate one batch per source language.
    public var segmentsBySourceLanguage: [TranslationLanguage: [TranslationSegment]] {
        var buckets: [TranslationLanguage: [TranslationSegment]] = [:]
        for segment in segments {
            if let source = segment.sourceLanguage {
                buckets[source, default: []].append(segment)
            }
        }
        return buckets
    }

    /// Reassembles the full document using `translations` keyed by
    /// `TranslationSegment.id`. Any missing translation safely falls back to
    /// that segment's original text.
    public func reassemble(translations: [String: String]) -> String {
        var result = ""
        for segment in segments {
            switch segment.action {
            case .keepOriginal:
                result.append(segment.text)
            case .translate:
                result.append(translations[segment.id] ?? segment.text)
            }
        }
        return result
    }
}

/// Splits multi-paragraph and mixed-language text into translation segments:
/// - Preserves exact paragraph breaks (`\n`, `\n\n`, `\r\n`).
/// - Keeps a monolingual paragraph within `maxChunkLength` as one segment so
///   cross-sentence pronouns and context stay intact.
/// - Routes mixed-language paragraphs sentence-by-sentence, keeping segments
///   that are already in the target language verbatim.
/// - Splits overly long paragraphs (> `maxChunkLength`, default 600 chars) on
///   sentence or clause boundaries for reliable on-device batch translation.
public enum MixedLanguageSplitter {
    /// Soft maximum character budget per batch request to keep on-device NMT
    /// models well within their optimal context window.
    public static let defaultMaxChunkLength: Int = 600

    /// Builds a `TranslationPlan` using a `LanguageDetecting` implementation.
    public static func split(
        text: String,
        targetLanguage: TranslationLanguage,
        author: TranslationContentAuthor,
        trigger: TranslationTrigger = .automatic,
        authorPrior: AuthorLanguagePrior? = nil,
        maxChunkLength: Int = defaultMaxChunkLength,
        treatChineseScriptsAsSame: Bool = true,
        detector: any LanguageDetecting
    ) -> TranslationPlan {
        let hints = LanguageDetectionRules.defaultLanguageHints(
            targetLanguage: targetLanguage,
            authorPrior: authorPrior
        )
        return split(
            text: text,
            targetLanguage: targetLanguage,
            author: author,
            trigger: trigger,
            authorPrior: authorPrior,
            maxChunkLength: maxChunkLength,
            treatChineseScriptsAsSame: treatChineseScriptsAsSame,
            sentenceRanges: { paragraph in
                detector.sentenceRanges(in: paragraph)
            },
            detect: { slice in
                detector.detectLanguage(in: slice, hints: hints)
            }
        )
    }

    /// Builds a `TranslationPlan` using injectable sentence-splitting and
    /// language-detection closures (ideal for deterministic unit tests on Linux).
    public static func split(
        text: String,
        targetLanguage: TranslationLanguage,
        author: TranslationContentAuthor,
        trigger: TranslationTrigger = .automatic,
        authorPrior: AuthorLanguagePrior? = nil,
        maxChunkLength: Int = defaultMaxChunkLength,
        treatChineseScriptsAsSame: Bool = true,
        sentenceRanges: (String) -> [Range<String.Index>] = defaultSentenceRanges(in:),
        detect: (String) -> LanguageDetectionResult
    ) -> TranslationPlan {
        guard !text.isEmpty else {
            return TranslationPlan(targetLanguage: targetLanguage, segments: [])
        }

        // Product rule D2: viewer's own foreign-language text stays untouched
        // on automatic triggers.
        if trigger == .automatic && author == .own {
            return TranslationPlan(
                targetLanguage: targetLanguage,
                segments: [TranslationSegment(id: "s0", text: text, action: .keepOriginal)]
            )
        }

        let effectiveMax = max(32, maxChunkLength)
        let paragraphPieces = splitPreservingNewlines(text)

        var rawSegments: [(text: String, action: TranslationSegment.Action)] = []

        for piece in paragraphPieces {
            if piece.isNewline || !LanguageDetectionRules.hasTranslatableContent(piece.text) {
                rawSegments.append((piece.text, .keepOriginal))
                continue
            }

            let routed = routeParagraph(
                piece.text,
                targetLanguage: targetLanguage,
                author: author,
                trigger: trigger,
                authorPrior: authorPrior,
                maxChunkLength: effectiveMax,
                treatChineseScriptsAsSame: treatChineseScriptsAsSame,
                sentenceRanges: sentenceRanges,
                detect: detect
            )
            rawSegments.append(contentsOf: routed)
        }

        // Coalesce adjacent `.keepOriginal` segments so the plan stays compact
        // while keeping every `.translate` segment cleanly addressable.
        var coalesced: [TranslationSegment] = []
        var counter = 0
        for item in rawSegments where !item.text.isEmpty {
            if case .keepOriginal = item.action,
               let last = coalesced.last,
               case .keepOriginal = last.action
            {
                coalesced[coalesced.count - 1] = TranslationSegment(
                    id: last.id,
                    text: last.text + item.text,
                    action: .keepOriginal
                )
            } else {
                coalesced.append(TranslationSegment(id: "s\(counter)", text: item.text, action: item.action))
                counter += 1
            }
        }

        return TranslationPlan(targetLanguage: targetLanguage, segments: coalesced)
    }

    // MARK: - Paragraph Routing

    private static func routeParagraph(
        _ paragraph: String,
        targetLanguage: TranslationLanguage,
        author: TranslationContentAuthor,
        trigger: TranslationTrigger,
        authorPrior: AuthorLanguagePrior?,
        maxChunkLength: Int,
        treatChineseScriptsAsSame: Bool,
        sentenceRanges: (String) -> [Range<String.Index>],
        detect: (String) -> LanguageDetectionResult
    ) -> [(text: String, action: TranslationSegment.Action)] {
        let ranges = normalizedSentenceRanges(in: paragraph, provider: sentenceRanges)

        // Single sentence in paragraph: evaluate directly, keep surrounding
        // whitespace in `.keepOriginal`, and chunk only if longer than `maxChunkLength`.
        if ranges.count <= 1 {
            let decision = LanguageDetectionRules.evaluate(
                text: paragraph,
                targetLanguage: targetLanguage,
                author: author,
                trigger: trigger,
                rawDetection: detect(paragraph),
                authorPrior: authorPrior,
                treatChineseScriptsAsSame: treatChineseScriptsAsSame
            )
            switch decision {
            case .skip:
                return [(paragraph, .keepOriginal)]
            case .translate(let source, _, _):
                return chunkOversizedText(paragraph, sourceLanguage: source, maxChunkLength: maxChunkLength)
            }
        }

        // Evaluate each sentence separately to detect mixed languages within
        // the paragraph (e.g. a German sentence followed by a Chinese sentence).
        struct SentencePiece {
            let range: Range<String.Index>
            let text: String
            let decision: TranslationDecision
        }

        var sentencePieces: [SentencePiece] = []
        sentencePieces.reserveCapacity(ranges.count)

        var translatableLanguages: Set<TranslationLanguage> = []
        var hasSameAsTargetSentence = false
        var hasLowConfidenceSentence = false

        for range in ranges {
            let slice = String(paragraph[range])
            let decision = LanguageDetectionRules.evaluate(
                text: slice,
                targetLanguage: targetLanguage,
                author: author,
                trigger: trigger,
                rawDetection: detect(slice),
                authorPrior: authorPrior,
                treatChineseScriptsAsSame: treatChineseScriptsAsSame
            )
            sentencePieces.append(SentencePiece(range: range, text: slice, decision: decision))
            switch decision {
            case .translate(let source, _, _):
                translatableLanguages.insert(source)
            case .skip(.sameAsTarget):
                hasSameAsTargetSentence = true
            case .skip(.lowConfidence):
                hasLowConfidenceSentence = true
            case .skip(.noTranslatableText), .skip(.ownContentPreserved):
                break
            }
        }

        // Fast path: monolingual paragraph within the chunk budget -> translate
        // as ONE segment (with outer whitespace kept original) to preserve
        // cross-sentence pronouns and flow.
        let uniformMonolingualSource: TranslationLanguage? =
            (translatableLanguages.count == 1 && !hasSameAsTargetSentence)
            ? translatableLanguages.first
            : nil

        if let uniformSource = uniformMonolingualSource,
           paragraph.count <= maxChunkLength
        {
            return emitTrimmedTranslatable(paragraph, sourceLanguage: uniformSource)
        }

        // If every sentence had low confidence individually, fall back to a
        // paragraph-level detection (more context often stabilizes short clauses).
        if translatableLanguages.isEmpty && !hasSameAsTargetSentence && hasLowConfidenceSentence {
            let wholeDecision = LanguageDetectionRules.evaluate(
                text: paragraph,
                targetLanguage: targetLanguage,
                author: author,
                trigger: trigger,
                rawDetection: detect(paragraph),
                authorPrior: authorPrior,
                treatChineseScriptsAsSame: treatChineseScriptsAsSame
            )
            if case .translate(let source, _, _) = wholeDecision {
                return chunkOversizedText(paragraph, sourceLanguage: source, maxChunkLength: maxChunkLength)
            }
            return [(paragraph, .keepOriginal)]
        }

        // Mixed-language or long paragraph: emit sentence-level pieces,
        // preserving exact gaps and packing consecutive same-language sentences
        // up to `maxChunkLength`. In an oversized monolingual paragraph, let
        // low-confidence short exclamations (such as "Super!") inherit the
        // paragraph's uniform source language so >600-char paragraphs behave
        // consistently with <=600-char paragraphs.
        var pieces: [(text: String, action: TranslationSegment.Action)] = []
        var cursor = paragraph.startIndex

        for sentence in sentencePieces {
            if cursor < sentence.range.lowerBound {
                pieces.append((String(paragraph[cursor..<sentence.range.lowerBound]), .keepOriginal))
            }

            let trimmedSlice = trimSurroundingWhitespace(sentence.text)
            if !trimmedSlice.leading.isEmpty {
                pieces.append((trimmedSlice.leading, .keepOriginal))
            }

            switch sentence.decision {
            case .skip(.lowConfidence):
                if !trimmedSlice.core.isEmpty {
                    if let uniformSource = uniformMonolingualSource {
                        let chunked = chunkOversizedText(
                            trimmedSlice.core,
                            sourceLanguage: uniformSource,
                            maxChunkLength: maxChunkLength
                        )
                        pieces.append(contentsOf: chunked)
                    } else {
                        pieces.append((trimmedSlice.core, .keepOriginal))
                    }
                }
            case .skip:
                if !trimmedSlice.core.isEmpty {
                    pieces.append((trimmedSlice.core, .keepOriginal))
                }
            case .translate(let source, _, _):
                if !trimmedSlice.core.isEmpty {
                    let chunked = chunkOversizedText(
                        trimmedSlice.core,
                        sourceLanguage: source,
                        maxChunkLength: maxChunkLength
                    )
                    pieces.append(contentsOf: chunked)
                }
            }

            if !trimmedSlice.trailing.isEmpty {
                pieces.append((trimmedSlice.trailing, .keepOriginal))
            }
            cursor = sentence.range.upperBound
        }

        if cursor < paragraph.endIndex {
            pieces.append((String(paragraph[cursor..<paragraph.endIndex]), .keepOriginal))
        }

        return packAdjacentSameLanguagePieces(pieces, maxChunkLength: maxChunkLength)
    }

    /// Merges adjacent `.translate(source)` pieces separated only by spaces
    /// when they share the same source language and fit within `maxChunkLength`.
    private static func packAdjacentSameLanguagePieces(
        _ pieces: [(text: String, action: TranslationSegment.Action)],
        maxChunkLength: Int
    ) -> [(text: String, action: TranslationSegment.Action)] {
        var result: [(text: String, action: TranslationSegment.Action)] = []
        var i = 0
        while i < pieces.count {
            let current = pieces[i]
            guard case .translate(let currentLang) = current.action else {
                result.append(current)
                i += 1
                continue
            }

            var combinedText = current.text
            var nextIndex = i + 1
            while nextIndex < pieces.count {
                // Case 1: directly adjacent same-language translate segment.
                if case .translate(let nextLang) = pieces[nextIndex].action,
                   nextLang == currentLang,
                   combinedText.count + pieces[nextIndex].text.count <= maxChunkLength
                {
                    combinedText += pieces[nextIndex].text
                    nextIndex += 1
                    continue
                }
                // Case 2: whitespace-only separator followed by same-language translate segment.
                if nextIndex + 1 < pieces.count,
                   case .keepOriginal = pieces[nextIndex].action,
                   pieces[nextIndex].text.allSatisfy({ $0.isWhitespace && !$0.isNewline }),
                   case .translate(let nextLang) = pieces[nextIndex + 1].action,
                   nextLang == currentLang,
                   combinedText.count + pieces[nextIndex].text.count + pieces[nextIndex + 1].text.count <= maxChunkLength
                {
                    combinedText += pieces[nextIndex].text + pieces[nextIndex + 1].text
                    nextIndex += 2
                    continue
                }
                break
            }
            result.append((combinedText, .translate(sourceLanguage: currentLang)))
            i = nextIndex
        }
        return result
    }

    // MARK: - Sentence Splitting (Pure-Swift Fallback)

    /// Pure-Swift sentence boundary finder used on Linux and as a default when
    /// no platform `NLTokenizer` is supplied. Preserves common abbreviations
    /// (`Dr.`, `Mr.`, `z.B.`, decimals like `10.5`) and URLs.
    public static func defaultSentenceRanges(in text: String) -> [Range<String.Index>] {
        guard !text.isEmpty else { return [] }

        let urlRanges = GlossaryProtector.findProtectedSpans(in: text)
            .filter { $0.kind == .url }
            .map(\.range)

        var ranges: [Range<String.Index>] = []
        var start = text.startIndex
        var index = text.startIndex

        while index < text.endIndex {
            let ch = text[index]
            let next = text.index(after: index)

            let insideURL = urlRanges.contains { index >= $0.lowerBound && index < $0.upperBound }
            if !insideURL && isSentenceTerminator(ch) {
                // Consume repeated terminators (e.g. "?!", "...", "！！") and
                // closing quotes/parentheses immediately following them.
                var end = next
                while end < text.endIndex && isSentenceTerminator(text[end]) {
                    end = text.index(after: end)
                }
                while end < text.endIndex && isClosingWrapper(text[end]) {
                    end = text.index(after: end)
                }

                let isPeriod = ch == "."
                let shouldBreak: Bool
                if isPeriod {
                    shouldBreak = !isDecimalDot(at: index, in: text)
                        && !isAbbreviationDot(at: index, sentenceStart: start, in: text)
                        && !isGermanOrdinalDot(at: index, sentenceStart: start, end: end, in: text)
                        && (end == text.endIndex || text[end].isWhitespace || isCJKBoundary(after: end, in: text))
                } else {
                    // CJK terminators (`。`, `！`, `？`) and `!`, `?`, `…` break
                    // whenever followed by end-of-string, whitespace, or CJK.
                    shouldBreak = end == text.endIndex
                        || text[end].isWhitespace
                        || isCJKTerminator(ch)
                        || isCJKBoundary(after: end, in: text)
                }

                if shouldBreak {
                    let sliceRange = start..<end
                    if !text[sliceRange].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        ranges.append(sliceRange)
                    }
                    // Advance past horizontal whitespace to the next sentence start.
                    var nextStart = end
                    while nextStart < text.endIndex && text[nextStart].isWhitespace {
                        nextStart = text.index(after: nextStart)
                    }
                    start = nextStart
                    index = nextStart
                    continue
                }
                index = end
                continue
            }
            index = next
        }

        if start < text.endIndex {
            let tailRange = start..<text.endIndex
            if !text[tailRange].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ranges.append(tailRange)
            }
        }

        return ranges.isEmpty ? [text.startIndex..<text.endIndex] : ranges
    }

    // MARK: - Helpers

    private struct ParagraphPiece {
        let text: String
        let isNewline: Bool
    }

    private static func splitPreservingNewlines(_ text: String) -> [ParagraphPiece] {
        var result: [ParagraphPiece] = []
        var cursor = text.startIndex
        var index = text.startIndex

        while index < text.endIndex {
            let ch = text[index]
            if ch.isNewline {
                if cursor < index {
                    result.append(ParagraphPiece(text: String(text[cursor..<index]), isNewline: false))
                }
                var nlEnd = text.index(after: index)
                while nlEnd < text.endIndex && text[nlEnd].isNewline {
                    nlEnd = text.index(after: nlEnd)
                }
                result.append(ParagraphPiece(text: String(text[index..<nlEnd]), isNewline: true))
                cursor = nlEnd
                index = nlEnd
            } else {
                index = text.index(after: index)
            }
        }

        if cursor < text.endIndex {
            result.append(ParagraphPiece(text: String(text[cursor..<text.endIndex]), isNewline: false))
        }
        return result
    }

    private static func normalizedSentenceRanges(
        in paragraph: String,
        provider: (String) -> [Range<String.Index>]
    ) -> [Range<String.Index>] {
        let raw = provider(paragraph)
            .filter { $0.lowerBound < $0.upperBound && $0.lowerBound >= paragraph.startIndex && $0.upperBound <= paragraph.endIndex }
            .sorted { $0.lowerBound < $1.lowerBound }
        guard !raw.isEmpty else {
            return [paragraph.startIndex..<paragraph.endIndex]
        }
        var nonOverlapping: [Range<String.Index>] = []
        for range in raw {
            if let last = nonOverlapping.last, range.lowerBound < last.upperBound {
                continue
            }
            nonOverlapping.append(range)
        }
        return nonOverlapping
    }

    private static func emitTrimmedTranslatable(
        _ text: String,
        sourceLanguage: TranslationLanguage
    ) -> [(text: String, action: TranslationSegment.Action)] {
        let trimmed = trimSurroundingWhitespace(text)
        var pieces: [(text: String, action: TranslationSegment.Action)] = []
        if !trimmed.leading.isEmpty {
            pieces.append((trimmed.leading, .keepOriginal))
        }
        if !trimmed.core.isEmpty {
            pieces.append((trimmed.core, .translate(sourceLanguage: sourceLanguage)))
        }
        if !trimmed.trailing.isEmpty {
            pieces.append((trimmed.trailing, .keepOriginal))
        }
        return pieces
    }

    private static func chunkOversizedText(
        _ text: String,
        sourceLanguage: TranslationLanguage,
        maxChunkLength: Int
    ) -> [(text: String, action: TranslationSegment.Action)] {
        guard text.count > maxChunkLength else {
            return emitTrimmedTranslatable(text, sourceLanguage: sourceLanguage)
        }

        var result: [(text: String, action: TranslationSegment.Action)] = []
        var remainingStart = text.startIndex

        while remainingStart < text.endIndex {
            let remainingCount = text.distance(from: remainingStart, to: text.endIndex)
            if remainingCount <= maxChunkLength {
                let tail = String(text[remainingStart..<text.endIndex])
                result.append(contentsOf: emitTrimmedTranslatable(tail, sourceLanguage: sourceLanguage))
                break
            }

            let hardLimit = text.index(remainingStart, offsetBy: maxChunkLength)
            let splitPoint = findPreferredSplitPoint(in: text, from: remainingStart, limit: hardLimit)
            let chunk = String(text[remainingStart..<splitPoint])
            if !chunk.isEmpty {
                result.append(contentsOf: emitTrimmedTranslatable(chunk, sourceLanguage: sourceLanguage))
            }
            remainingStart = splitPoint
        }
        return result
    }

    private static func findPreferredSplitPoint(
        in text: String,
        from start: String.Index,
        limit: String.Index
    ) -> String.Index {
        let clauseBreaks: Set<Character> = [";", "；", ",", "，", "—", "–", ":", "：", "、"]
        let minOffset = max(1, text.distance(from: start, to: limit) / 2)
        let minIndex = text.index(start, offsetBy: minOffset)

        // First prefer clause punctuation near the limit.
        var cursor = limit
        while cursor > minIndex {
            let prev = text.index(before: cursor)
            if clauseBreaks.contains(text[prev]) {
                return cursor
            }
            cursor = prev
        }

        // Next prefer horizontal whitespace so words are not cut in half.
        cursor = limit
        while cursor > minIndex {
            let prev = text.index(before: cursor)
            if text[prev].isWhitespace {
                return cursor
            }
            cursor = prev
        }

        return limit
    }

    private static func trimSurroundingWhitespace(_ text: String) -> (leading: String, core: String, trailing: String) {
        var coreStart = text.startIndex
        while coreStart < text.endIndex && text[coreStart].isWhitespace {
            coreStart = text.index(after: coreStart)
        }
        var coreEnd = text.endIndex
        while coreEnd > coreStart {
            let prev = text.index(before: coreEnd)
            if text[prev].isWhitespace {
                coreEnd = prev
            } else {
                break
            }
        }
        return (
            String(text[text.startIndex..<coreStart]),
            String(text[coreStart..<coreEnd]),
            String(text[coreEnd..<text.endIndex])
        )
    }

    private static func isSentenceTerminator(_ ch: Character) -> Bool {
        ch == "." || ch == "!" || ch == "?" || ch == "。" || ch == "！" || ch == "？" || ch == "…"
    }

    private static func isCJKTerminator(_ ch: Character) -> Bool {
        ch == "。" || ch == "！" || ch == "？"
    }

    private static func isClosingWrapper(_ ch: Character) -> Bool {
        ch == "\"" || ch == "'" || ch == ")" || ch == "]" || ch == "”" || ch == "’" || ch == "」" || ch == "』" || ch == "）" || ch == "》"
    }

    private static func isCJKBoundary(after index: String.Index, in text: String) -> Bool {
        guard index < text.endIndex else { return false }
        return text[index].unicodeScalars.contains { LanguageDetectionRules.isHanScalar($0) }
    }

    private static func isDecimalDot(at dotIndex: String.Index, in text: String) -> Bool {
        guard dotIndex > text.startIndex else { return false }
        let afterDot = text.index(after: dotIndex)
        guard afterDot < text.endIndex else { return false }
        let beforeDot = text.index(before: dotIndex)
        return text[beforeDot].isNumber && text[afterDot].isNumber
    }

    private static func isAbbreviationDot(
        at dotIndex: String.Index,
        sentenceStart: String.Index,
        in text: String
    ) -> Bool {
        // Walk back to the start of the current word.
        var wordStart = dotIndex
        while wordStart > sentenceStart {
            let prev = text.index(before: wordStart)
            let ch = text[prev]
            if ch.isWhitespace || ch == "(" || ch == "\"" || ch == "“" {
                break
            }
            wordStart = prev
        }
        let word = text[wordStart..<dotIndex].lowercased()
        if commonAbbreviations.contains(word) {
            return true
        }
        // Single-letter initial / abbreviation like "z." in "z.B." or "u." in "u.a."
        if word.count == 1 && word.unicodeScalars.allSatisfy({ LanguageDetectionRules.isLatinScalar($0) }) {
            return true
        }
        return false
    }

    /// Detects German ordinal numbers (such as `"Am 15. Dezember"` or
    /// `"im 3. Stock"` or `"der 1. mai"`) so the period after digits does not
    /// split a sentence in half.
    private static func isGermanOrdinalDot(
        at dotIndex: String.Index,
        sentenceStart: String.Index,
        end: String.Index,
        in text: String
    ) -> Bool {
        guard dotIndex > sentenceStart, end < text.endIndex, text[end].isWhitespace else {
            return false
        }
        // Check that the token immediately before `.` is 1–2 ASCII digits
        // (day of month 1–31 or small ordinal), not a 4-digit year ending a sentence.
        var tokenStart = dotIndex
        while tokenStart > sentenceStart {
            let prev = text.index(before: tokenStart)
            if text[prev].isWhitespace || text[prev] == "(" {
                break
            }
            tokenStart = prev
        }
        let token = text[tokenStart..<dotIndex]
        guard (1...2).contains(token.count),
              token.unicodeScalars.allSatisfy({ (0x30...0x39).contains($0.value) })
        else {
            return false
        }

        // Inspect the first word after whitespace.
        var nextWordStart = end
        while nextWordStart < text.endIndex && text[nextWordStart].isWhitespace {
            nextWordStart = text.index(after: nextWordStart)
        }
        guard nextWordStart < text.endIndex else { return false }

        var nextWordEnd = nextWordStart
        while nextWordEnd < text.endIndex && text[nextWordEnd].isLetter {
            nextWordEnd = text.index(after: nextWordEnd)
        }
        guard nextWordEnd > nextWordStart else { return false }

        let nextWord = String(text[nextWordStart..<nextWordEnd])
        if germanMonths.contains(nextWord.lowercased()) {
            return true
        }
        // Lowercase continuation word (e.g. "am 15. war es schön").
        if let firstChar = nextWord.first, firstChar.isLowercase {
            return true
        }
        // Common German ordinal nouns/periods (e.g. "1. Tag", "2. Mal", "3. Stock").
        if germanOrdinalFollowers.contains(nextWord.lowercased()) {
            return true
        }
        return false
    }

    private static let germanMonths: Set<String> = [
        "januar", "jänner", "februar", "märz", "april", "mai", "juni",
        "juli", "august", "september", "oktober", "november", "dezember",
    ]

    private static let germanOrdinalFollowers: Set<String> = [
        "tag", "mal", "stock", "etage", "platz", "reihe", "besuch", "abend", "morgen", "nacht",
    ]

    private static let commonAbbreviations: Set<String> = [
        "dr", "mr", "mrs", "ms", "prof", "st", "vs", "etc", "eg", "ie",
        "ca", "nr", "str", "bzw", "usw", "z.b", "u.a", "d.h", "v.a",
    ]
}
