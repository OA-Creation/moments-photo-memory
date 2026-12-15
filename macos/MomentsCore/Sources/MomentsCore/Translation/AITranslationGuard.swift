import Foundation

/// Specific integrity violation detected by `AITranslationGuard`.
public enum AITranslationGuardViolation: Equatable, Hashable, Sendable {
    case emptyOutput
    case boilerplatePrefix(String)
    case paragraphCountMismatch(expected: Int, actual: Int)
    case missingProtectedTerm(String)
    case unexpectedTargetLanguage(expected: TranslationLanguage, observed: String)
    case lengthRatioOutOfRange(ratio: Double, min: Double, max: Double)

    /// Short, non-sensitive diagnostic summary (never repeats private user text).
    public var summary: String {
        switch self {
        case .emptyOutput:
            return "empty output"
        case .boilerplatePrefix:
            return "boilerplate prefix detected"
        case .paragraphCountMismatch(let expected, let actual):
            return "paragraph count mismatch (expected \(expected), got \(actual))"
        case .missingProtectedTerm:
            return "protected term missing from translation"
        case .unexpectedTargetLanguage(let expected, let observed):
            return "unexpected output language (expected \(expected.canonicalCode), observed \(observed))"
        case .lengthRatioOutOfRange(let ratio, let min, let max):
            return String(format: "length ratio %.2f outside %.2f...%.2f", ratio, min, max)
        }
    }
}

/// Outcome of `AITranslationGuard.validate(...)`.
public enum AITranslationGuardResult: Equatable, Hashable, Sendable {
    case accepted(String)
    case rejected(AITranslationGuardViolation)

    public var isAccepted: Bool {
        if case .accepted = self { return true }
        return false
    }

    public var acceptedText: String? {
        if case .accepted(let text) = self { return text }
        return nil
    }

    public var violation: AITranslationGuardViolation? {
        if case .rejected(let violation) = self { return violation }
        return nil
    }
}

/// Output integrity guard for cloud AI single-item translation refinement.
///
/// Prevents truncated summaries, chatty LLM preambles, merged/split paragraphs,
/// dropped protected names, or wrong-language / echoed replies from ever
/// overwriting the local translation cache.
public enum AITranslationGuard {
    /// Validates a candidate cloud AI translation against the original source
    /// text, language direction, and matched protected terms.
    public static func validate(
        candidate: String,
        sourceText: String,
        sourceLanguage: TranslationLanguage,
        targetLanguage: TranslationLanguage,
        protectedTerms: [String] = [],
        detector: (any LanguageDetecting)? = nil
    ) -> AITranslationGuardResult {
        let normalizedSource = normalizeLineEndings(sourceText)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCandidate = normalizeLineEndings(candidate)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. Non-empty output.
        guard !normalizedCandidate.isEmpty else {
            return .rejected(.emptyOutput)
        }

        // 2. Reject chatty preambles, refusal wrappers, and markdown code fences.
        if let prefix = detectBoilerplatePrefix(in: normalizedCandidate, source: normalizedSource) {
            return .rejected(.boilerplatePrefix(prefix))
        }

        // 3. Paragraph count must match (catches both merged paragraphs and
        // appended explanatory notes).
        let sourceParagraphs = nonEmptyLines(in: normalizedSource)
        let candidateParagraphs = nonEmptyLines(in: normalizedCandidate)
        if !sourceParagraphs.isEmpty && sourceParagraphs.count != candidateParagraphs.count {
            return .rejected(.paragraphCountMismatch(
                expected: sourceParagraphs.count,
                actual: candidateParagraphs.count
            ))
        }

        // 4. Every matched protected term from the source must survive verbatim.
        for term in protectedTerms {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if !containsProtectedTerm(trimmed, in: normalizedCandidate) {
                return .rejected(.missingProtectedTerm(trimmed))
            }
        }

        // 5. Target language & script check (after stripping protected spans so
        // long Latin person names inside a short Chinese sentence do not skew
        // dominant script).
        let candidateForLanguage = stripProtectedTerms(protectedTerms, from: normalizedCandidate)
        if LanguageDetectionRules.hasTranslatableContent(candidateForLanguage) {
            let observedScript = LanguageDetectionRules.dominantScript(in: candidateForLanguage)
            if observedScript != .mixed,
               observedScript != .other,
               !LanguageDetectionRules.isScriptCompatible(targetLanguage, with: observedScript)
            {
                return .rejected(.unexpectedTargetLanguage(
                    expected: targetLanguage,
                    observed: String(describing: observedScript)
                ))
            }

            // Catch untranslated echo on same-script language pairs (for
            // example German echoed unchanged when English was requested).
            let sourceWithoutProtected = stripProtectedTerms(protectedTerms, from: normalizedSource)
            if !sourceLanguage.isSameLanguage(as: targetLanguage),
               linguisticLength(of: sourceWithoutProtected) >= 20,
               normalizedCandidate.caseInsensitiveCompare(normalizedSource) == .orderedSame
            {
                return .rejected(.unexpectedTargetLanguage(
                    expected: targetLanguage,
                    observed: sourceLanguage.canonicalCode
                ))
            }

            // Optional detector check (used on Apple platforms via
            // `NaturalLanguageDetector` and testable with stub detectors).
            if let detector,
               !sourceLanguage.isSameLanguage(as: targetLanguage),
               linguisticLength(of: candidateForLanguage) >= 20
            {
                let hints = LanguageDetectionRules.defaultLanguageHints(targetLanguage: targetLanguage)
                let raw = detector.detectLanguage(in: candidateForLanguage, hints: hints)
                if let top = raw.topHypothesis,
                   top.probability >= 0.80,
                   top.language.isSameLanguage(as: sourceLanguage),
                   !top.language.isSameLanguage(as: targetLanguage)
                {
                    return .rejected(.unexpectedTargetLanguage(
                        expected: targetLanguage,
                        observed: top.language.canonicalCode
                    ))
                }
            }
        }

        // 6. Character length ratio guard (anti-summarization / anti-bloat).
        // Strip verbatim protected terms and clock/numeric tokens first so long
        // Latin person names or timestamps (such as "Maximilian", "18:30",
        // "7pm") preserved 1:1 do not pull cross-script length ratios toward 1.0.
        let sourceProse = stripProtectedTerms(protectedTerms, from: normalizedSource)
        let candidateProse = stripProtectedTerms(protectedTerms, from: normalizedCandidate)
        let sourceLength = effectiveLength(of: sourceProse)
        let candidateLength = effectiveLength(of: candidateProse)
        if sourceLength > 0 {
            let ratio = Double(candidateLength) / Double(sourceLength)
            let bounds = lengthRatioBounds(
                sourceText: sourceProse,
                sourceLanguage: sourceLanguage,
                targetLanguage: targetLanguage,
                sourceLength: sourceLength
            )
            if ratio < bounds.min || ratio > bounds.max {
                return .rejected(.lengthRatioOutOfRange(ratio: ratio, min: bounds.min, max: bounds.max))
            }
        } else {
            let rawSourceLength = effectiveLength(of: normalizedSource)
            let rawCandidateLength = effectiveLength(of: normalizedCandidate)
            if rawSourceLength > 0 {
                let rawRatio = Double(rawCandidateLength) / Double(rawSourceLength)
                if rawRatio < 0.10 || rawRatio > 10.0 {
                    return .rejected(.lengthRatioOutOfRange(ratio: rawRatio, min: 0.10, max: 10.0))
                }
            }
        }

        return .accepted(normalizedCandidate)
    }

    // MARK: - Helpers

    private static func normalizeLineEndings(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    private static func nonEmptyLines(in text: String) -> [String] {
        text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private static func detectBoilerplatePrefix(in candidate: String, source: String) -> String? {
        if candidate.hasPrefix("```") {
            return "```"
        }
        let firstLine = candidate.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? candidate
        let lowered = firstLine.trimmingCharacters(in: .whitespaces).lowercased()
        let loweredSource = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        for prefix in boilerplatePrefixes {
            if lowered.hasPrefix(prefix), !loweredSource.hasPrefix(prefix) {
                return prefix
            }
        }
        return nil
    }

    private static let boilerplatePrefixes: [String] = [
        // English preambles and refusals
        "here is the translation",
        "here's the translation",
        "here’s the translation",
        "translation:",
        "translated text:",
        "the translation is",
        "below is the translation",
        "sure, here",
        "sure! here",
        "certainly, here",
        "certainly! here",
        "of course, here",
        "note:",
        "i'm sorry, i cannot",
        "i'm sorry, i can't",
        "i’m sorry, i cannot",
        "i’m sorry, i can’t",
        "i cannot translate",
        "i can't translate",
        "i can’t translate",
        "as an ai",
        // Chinese preambles and refusals
        "译文：",
        "译文:",
        "翻译：",
        "翻译:",
        "翻译如下",
        "译文如下",
        "以下是翻译",
        "以下是译文",
        "好的，以下是",
        "当然，以下是",
        "这是翻译",
        "抱歉，我无法",
        "对不起，我无法",
        "作为一个 ai",
        "作为一个ai",
        "作为人工智能",
        // German preambles and refusals
        "hier ist die übersetzung",
        "übersetzung:",
        "die übersetzung lautet",
        "gerne, hier ist",
        "es tut mir leid, ich kann",
        "als ki",
    ]

    private static func containsProtectedTerm(_ term: String, in text: String) -> Bool {
        let glossary = TranslationGlossary(personNames: [term])
        return GlossaryProtector.findProtectedSpans(in: text, glossary: glossary)
            .contains { $0.kind == .personName }
    }

    private static func stripProtectedTerms(_ terms: [String], from text: String) -> String {
        guard !terms.isEmpty else { return text }
        let glossary = TranslationGlossary(personNames: terms)
        let spans = GlossaryProtector.findProtectedSpans(in: text, glossary: glossary)
            .filter { span in
                switch span.kind {
                case .personName, .nickname, .privatePlaceAlias:
                    return true
                case .emoji, .url, .inlineTargetLanguage:
                    return false
                }
            }
        guard !spans.isEmpty else { return text }
        var output = text
        for span in spans.reversed() {
            output.replaceSubrange(span.range, with: " ")
        }
        return output
    }

    private static func linguisticLength(of text: String) -> Int {
        var count = 0
        for character in text {
            if GlossaryProtector.isEmojiCharacter(character) { continue }
            if character.unicodeScalars.contains(where: { $0.properties.isAlphabetic }) {
                count += 1
            }
        }
        return count
    }

    /// Trimmed character length excluding URLs, emojis, and standalone clock
    /// timestamps / digits (such as `"18:30"` or `"7pm"`) so links, emojis, or
    /// preserved numbers do not distort cross-script length ratios.
    private static func effectiveLength(of text: String) -> Int {
        var stripped = text
        let urlRanges = GlossaryProtector.findURLRanges(in: stripped)
        for range in urlRanges.reversed() {
            stripped.replaceSubrange(range, with: "")
        }
        stripped = stripped.replacingOccurrences(
            of: #"(?i)\b\d{1,2}(?::\d{2})?\s*(?:am|pm)\b|\b\d{1,2}:\d{2}\b"#,
            with: "",
            options: .regularExpression
        )
        var count = 0
        for character in stripped {
            if character.isWhitespace || character.isNewline || GlossaryProtector.isEmojiCharacter(character) {
                continue
            }
            if character.isNumber {
                continue
            }
            count += 1
        }
        return count
    }

    private static func isCJK(_ language: TranslationLanguage) -> Bool {
        language.isChinese || language.primaryCode == "ja" || language.primaryCode == "ko"
    }

    private static func lengthRatioBounds(
        sourceText: String,
        sourceLanguage: TranslationLanguage,
        targetLanguage: TranslationLanguage,
        sourceLength: Int
    ) -> (min: Double, max: Double) {
        let sourceScript = LanguageDetectionRules.dominantScript(in: sourceText)
        let sourceIsCJK = isCJK(sourceLanguage) || sourceScript == .han || sourceScript == .kana || sourceScript == .hangul
        let targetIsCJK = isCJK(targetLanguage)

        // Relax bounds for very short texts (e.g. "Kaffee", "Ja!", "好吃！"),
        // where a single word can expand or compress sharply.
        let isShort = sourceIsCJK ? (sourceLength < 10) : (sourceLength < 20)
        if isShort {
            if sourceIsCJK != targetIsCJK {
                return (min: 0.10, max: 10.0)
            }
            return (min: 0.25, max: 5.0)
        }

        // Mixed-script inputs (e.g. half Chinese, half German) sit between
        // same-script and cross-script ratios.
        if sourceScript == .mixed {
            if targetIsCJK {
                return (min: 0.15, max: 2.0)
            }
            return (min: 0.45, max: 5.5)
        }

        // Latin/non-CJK -> CJK (e.g. de -> zh-Hans).
        if !sourceIsCJK && targetIsCJK {
            return (min: 0.15, max: 0.90)
        }

        // CJK -> Latin/non-CJK (e.g. zh-Hans -> de).
        if sourceIsCJK && !targetIsCJK {
            return (min: 1.15, max: 6.0)
        }

        // Same script family (e.g. de <-> en, fr <-> de, ja <-> zh).
        return (min: 0.45, max: 2.40)
    }
}
