import Foundation
import MomentsCore
import NaturalLanguage

/// On-device language detector and sentence tokenizer backed by Apple's
/// `NaturalLanguage` framework. Shared between the Mac and iPhone apps.
///
/// Each call constructs a fresh `NLLanguageRecognizer` / `NLTokenizer` so the
/// detector is completely stateless and safe to call concurrently from any task.
struct NaturalLanguageDetector: LanguageDetecting, Sendable {
    let maximumHypotheses: Int

    init(maximumHypotheses: Int = 5) {
        self.maximumHypotheses = max(1, maximumHypotheses)
    }

    func detectLanguage(
        in text: String,
        hints: [TranslationLanguage: Double] = [:]
    ) -> LanguageDetectionResult {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .empty
        }

        let recognizer = NLLanguageRecognizer()
        if !hints.isEmpty {
            var nlHints: [NLLanguage: Double] = [:]
            for (language, weight) in hints {
                guard weight > 0, let nlLanguage = Self.nlLanguage(for: language) else { continue }
                nlHints[nlLanguage, default: 0] += weight
            }
            if !nlHints.isEmpty {
                recognizer.languageHints = nlHints
            }
        }

        recognizer.processString(text)

        let dominant = recognizer.dominantLanguage.flatMap(Self.translationLanguage(from:))
        let rawHypotheses = recognizer.languageHypotheses(withMaximum: maximumHypotheses)

        var mergedHypotheses: [TranslationLanguage: Double] = [:]
        for (nlLanguage, probability) in rawHypotheses {
            guard let mapped = Self.translationLanguage(from: nlLanguage) else { continue }
            mergedHypotheses[mapped, default: 0] += probability
        }

        return LanguageDetectionResult(dominant: dominant, hypotheses: mergedHypotheses)
    }

    func sentenceRanges(in text: String) -> [Range<String.Index>] {
        guard !text.isEmpty else { return [] }
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text

        var ranges: [Range<String.Index>] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { tokenRange, _ in
            if !text[tokenRange].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ranges.append(tokenRange)
            }
            return true
        }
        return ranges.isEmpty ? [text.startIndex..<text.endIndex] : ranges
    }

    /// Evaluates `text` end-to-end by running `NLLanguageRecognizer` with
    /// Moments' default hints and feeding the raw output through
    /// `LanguageDetectionRules.evaluate(...)`.
    func evaluate(
        text: String,
        targetLanguage: TranslationLanguage,
        author: TranslationContentAuthor,
        trigger: TranslationTrigger = .automatic,
        authorPrior: AuthorLanguagePrior? = nil,
        treatChineseScriptsAsSame: Bool = true
    ) -> TranslationDecision {
        // Short-circuit before invoking NLLanguageRecognizer on own automatic
        // memories or non-translatable emoji/number/URL-only strings.
        if trigger == .automatic && author == .own {
            return .skip(.ownContentPreserved)
        }
        guard LanguageDetectionRules.hasTranslatableContent(text) else {
            return .skip(.noTranslatableText)
        }

        let hints = LanguageDetectionRules.defaultLanguageHints(
            targetLanguage: targetLanguage,
            authorPrior: authorPrior
        )
        let raw = detectLanguage(in: text, hints: hints)
        return LanguageDetectionRules.evaluate(
            text: text,
            targetLanguage: targetLanguage,
            author: author,
            trigger: trigger,
            rawDetection: raw,
            authorPrior: authorPrior,
            treatChineseScriptsAsSame: treatChineseScriptsAsSame
        )
    }

    static func translationLanguage(from nlLanguage: NLLanguage) -> TranslationLanguage? {
        if nlLanguage == .undetermined {
            return nil
        }
        if nlLanguage == .simplifiedChinese {
            return .chineseSimplified
        }
        if nlLanguage == .traditionalChinese {
            return .chineseTraditional
        }
        return TranslationLanguage(identifier: nlLanguage.rawValue)
    }

    static func nlLanguage(for language: TranslationLanguage) -> NLLanguage? {
        if language == .chineseSimplified {
            return .simplifiedChinese
        }
        if language == .chineseTraditional {
            return .traditionalChinese
        }
        return NLLanguage(rawValue: language.primaryCode)
    }
}
