import Foundation

/// Who wrote a piece of text relative to the person currently viewing it.
public enum TranslationContentAuthor: String, Equatable, Hashable, Sendable, Codable {
    /// Written by the viewer themselves.
    case own
    /// Written by the shared partner.
    case partner
    /// Written by another person (for example a circle member).
    case other
}

/// What initiated a translation check.
public enum TranslationTrigger: String, Equatable, Hashable, Sendable, Codable {
    /// Automatic display-time or background translation.
    case automatic
    /// Explicit user action (for example context menu "Translate" or AI refine).
    case manual
}

/// Raw language-identification output produced by a platform detector (such as
/// `NaturalLanguageDetector` using `NLLanguageRecognizer`) or a test double.
public struct LanguageDetectionResult: Equatable, Hashable, Sendable {
    public let dominant: TranslationLanguage?
    public let hypotheses: [TranslationLanguage: Double]

    public static let empty = LanguageDetectionResult(dominant: nil, hypotheses: [:])

    public init(
        dominant: TranslationLanguage?,
        hypotheses: [TranslationLanguage: Double] = [:]
    ) {
        self.dominant = dominant
        self.hypotheses = hypotheses
    }

    /// Highest-scoring `(language, probability)` pair from `hypotheses`, or
    /// `(dominant, 1.0)` when `hypotheses` is empty and `dominant` is present.
    public var topHypothesis: (language: TranslationLanguage, probability: Double)? {
        if let best = hypotheses.max(by: { lhs, rhs in
            if lhs.value == rhs.value {
                return lhs.key.canonicalCode > rhs.key.canonicalCode
            }
            return lhs.value < rhs.value
        }) {
            return (best.key, best.value)
        }
        if let dominant {
            return (dominant, 1.0)
        }
        return nil
    }

    /// Probability gap between the top hypothesis and the runner-up (or the top
    /// probability itself if there is only one hypothesis).
    public var topMargin: Double {
        let sorted = hypotheses.values.sorted(by: >)
        guard let first = sorted.first else {
            return dominant == nil ? 0 : 1
        }
        guard sorted.count >= 2 else { return first }
        return max(0, first - sorted[1])
    }
}

/// Abstraction for on-device language identification and sentence splitting so
/// `MomentsCore` stays free of Apple-only frameworks and fully testable on Linux.
public protocol LanguageDetecting: Sendable {
    func detectLanguage(
        in text: String,
        hints: [TranslationLanguage: Double]
    ) -> LanguageDetectionResult

    func sentenceRanges(in text: String) -> [Range<String.Index>]
}

/// Prior language distribution inferred from an author's recent memories or
/// comments, used to stabilize short-word detection (such as `"Kaffee"` or
/// `"Ja!"`) without overriding clear evidence of another language.
public struct AuthorLanguagePrior: Equatable, Hashable, Sendable, Codable {
    public let language: TranslationLanguage
    public let confidence: Double
    public let sampleCount: Int

    public init(language: TranslationLanguage, confidence: Double, sampleCount: Int) {
        self.language = language
        self.confidence = min(1.0, max(0.0, confidence))
        self.sampleCount = max(0, sampleCount)
    }

    /// Whether this prior has enough recent evidence to guide short-text
    /// disambiguation.
    public var isReliable: Bool {
        sampleCount >= 2 && confidence >= 0.60
    }

    /// Estimates an author's dominant language prior from a sequence of recent
    /// reliably detected languages. Returns `nil` when samples are too few or
    /// too evenly split.
    public static func estimate(
        from recentLanguages: [TranslationLanguage],
        minimumSamples: Int = 2,
        minimumShare: Double = 0.60
    ) -> AuthorLanguagePrior? {
        guard recentLanguages.count >= minimumSamples else { return nil }
        var counts: [TranslationLanguage: Int] = [:]
        for language in recentLanguages {
            counts[language, default: 0] += 1
        }
        guard let best = counts.max(by: { lhs, rhs in
            if lhs.value == rhs.value {
                return lhs.key.canonicalCode > rhs.key.canonicalCode
            }
            return lhs.value < rhs.value
        }) else {
            return nil
        }
        let share = Double(best.value) / Double(recentLanguages.count)
        guard share >= minimumShare else { return nil }
        return AuthorLanguagePrior(
            language: best.key,
            confidence: share,
            sampleCount: recentLanguages.count
        )
    }
}

/// Why a piece of text should stay in its original form without translation.
public enum TranslationSkipReason: Equatable, Hashable, Sendable {
    /// Automatic translation only translates what the other person wrote;
    /// the viewer's own foreign-language text stays as written.
    case ownContentPreserved
    /// Text contains only whitespace, emoji, numbers, punctuation, or URLs.
    case noTranslatableText
    /// Detected language matches the viewer's target language.
    case sameAsTarget(TranslationLanguage)
    /// Language could not be identified with sufficient confidence.
    case lowConfidence
}

/// Decision produced by `LanguageDetectionRules.evaluate(...)`.
public enum TranslationDecision: Equatable, Hashable, Sendable {
    case translate(source: TranslationLanguage, confidence: Double, usedAuthorPrior: Bool)
    case skip(TranslationSkipReason)

    public var shouldTranslate: Bool {
        if case .translate = self { return true }
        return false
    }

    public var sourceLanguage: TranslationLanguage? {
        if case .translate(let source, _, _) = self { return source }
        return nil
    }
}

/// Dominant writing script observed in a text slice.
public enum DominantScript: Equatable, Hashable, Sendable {
    case han
    case latin
    case kana
    case hangul
    case cyrillic
    case arabic
    case mixed
    case other
}

/// Pure language-detection guards that protect against real-world pitfalls
/// observed with `NLLanguageRecognizer`:
/// 1. Only auto-translate content written by others (`own` stays original on
///    automatic triggers).
/// 2. Short-circuit empty strings, pure emoji, digits, punctuation, and URLs.
/// 3. Normalize Simplified/Traditional Chinese (preventing `"好吃到爆！"`
///    misclassified as `zh-Hant (0.53)` from triggering translation to `zh-Hans`).
/// 4. Apply script-compatible author language priors to short words (such as
///    `"Kaffee"` or `"Ja!"`) while letting high-confidence detections win.
public enum LanguageDetectionRules {
    /// Probability at or above which a raw detector hypothesis is trusted on
    /// its own without needing an author prior.
    public static let strongConfidenceThreshold: Double = 0.75

    /// Probability at or above which a clearly dominant raw hypothesis (large
    /// margin over runner-up) can still be accepted without an author prior.
    public static let mediumConfidenceThreshold: Double = 0.50

    /// Minimum gap over the runner-up needed when accepting a medium-confidence
    /// hypothesis without an author prior.
    public static let clearMarginThreshold: Double = 0.20

    /// Maximum non-whitespace character count treated as a "short text" eligible
    /// for author-prior stabilization.
    public static let shortTextCharacterLimit: Int = 24

    /// Maximum word count treated as a "short text" eligible for author-prior
    /// stabilization.
    public static let shortTextWordLimit: Int = 3

    /// Default language hints to pass to `NLLanguageRecognizer` so Moments'
    /// primary languages and the author's prior get sensible tie-breaking
    /// without suppressing Apple's other supported languages to 0.000.
    public static func defaultLanguageHints(
        targetLanguage: TranslationLanguage,
        authorPrior: AuthorLanguagePrior? = nil,
        preferredLanguages: [TranslationLanguage] = [.german, .chineseSimplified, .english]
    ) -> [TranslationLanguage: Double] {
        // `NLLanguageRecognizer.languageHints` zeroes out languages omitted from
        // the dictionary. Seed every Apple-supported language with a gentle
        // baseline first so 4th languages (French, Spanish, Japanese, etc.) are
        // never suppressed.
        var weights: [TranslationLanguage: Double] = [:]
        for language in TranslationLanguage.appleSupportedLanguages {
            let key = language == .englishUK ? .english : language
            weights[key] = 0.02
        }
        for language in preferredLanguages {
            let key = language == .englishUK ? .english : language
            weights[key, default: 0.02] += 0.10
        }
        let targetKey = targetLanguage == .englishUK ? .english : targetLanguage
        weights[targetKey, default: 0.02] += 0.15
        if let authorPrior, authorPrior.isReliable {
            let priorKey = authorPrior.language == .englishUK ? .english : authorPrior.language
            weights[priorKey, default: 0.02] += 0.25 * authorPrior.confidence
        }
        let total = weights.values.reduce(0, +)
        guard total > 0 else { return [:] }
        return weights.mapValues { $0 / total }
    }

    /// Evaluates whether `text` should be translated into `targetLanguage`,
    /// combining ownership rules, non-translatable short-circuiting, Chinese
    /// script normalization, and author language prior stabilization.
    public static func evaluate(
        text: String,
        targetLanguage: TranslationLanguage,
        author: TranslationContentAuthor,
        trigger: TranslationTrigger = .automatic,
        rawDetection: LanguageDetectionResult,
        authorPrior: AuthorLanguagePrior? = nil,
        treatChineseScriptsAsSame: Bool = true
    ) -> TranslationDecision {
        // 1. Product rule D2: only auto-translate what the other person wrote.
        if trigger == .automatic && author == .own {
            return .skip(.ownContentPreserved)
        }

        // 2. Short-circuit empty text, pure emoji, numbers, punctuation, URLs.
        guard hasTranslatableContent(text) else {
            return .skip(.noTranslatableText)
        }

        let script = dominantScript(in: text)

        // 3. Predominantly Hanzi (without Kana/Hangul) is normally Chinese even
        // when the detector returns low-confidence zh-Hant (e.g. "好吃到爆！"),
        // unless strong evidence (or a supported Japanese author prior) points
        // to pure-Kanji Japanese such as "東京旅行".
        if script == .han {
            let japaneseScore = probability(of: .japanese, in: rawDetection)
            let isStrongJapanese = (rawDetection.topHypothesis?.language == .japanese
                && (rawDetection.topHypothesis?.probability ?? 0) >= strongConfidenceThreshold)
                || (authorPrior?.isReliable == true
                    && authorPrior?.language == .japanese
                    && japaneseScore >= 0.35)
            if isStrongJapanese {
                if TranslationLanguage.japanese.isSameLanguage(
                    as: targetLanguage,
                    treatChineseScriptsAsSame: treatChineseScriptsAsSame
                ) {
                    return .skip(.sameAsTarget(.japanese))
                }
                return .translate(
                    source: .japanese,
                    confidence: max(japaneseScore, 0.75),
                    usedAuthorPrior: authorPrior?.language == .japanese && japaneseScore < strongConfidenceThreshold
                )
            }

            let rawChinese = (rawDetection.topHypothesis?.language).flatMap { $0.isChinese ? $0 : nil }
                ?? (rawDetection.dominant?.isChinese == true ? rawDetection.dominant : nil)
                ?? .chineseSimplified
            let normalized = normalizeChineseVariant(
                rawChinese,
                text: text,
                targetLanguage: targetLanguage,
                authorPrior: authorPrior
            )
            if normalized.isSameLanguage(as: targetLanguage, treatChineseScriptsAsSame: treatChineseScriptsAsSame) {
                return .skip(.sameAsTarget(normalized))
            }
            let confidence = max(rawDetection.topHypothesis?.probability ?? 0.90, 0.85)
            return .translate(source: normalized, confidence: confidence, usedAuthorPrior: false)
        }

        // Normalize raw top hypothesis (including Chinese variant normalization
        // if the text was mixed script with Chinese detected).
        let rawTop = rawDetection.topHypothesis.map { pair -> (language: TranslationLanguage, probability: Double) in
            if pair.language.isChinese {
                let normalized = normalizeChineseVariant(
                    pair.language,
                    text: text,
                    targetLanguage: targetLanguage,
                    authorPrior: authorPrior
                )
                return (normalized, pair.probability)
            }
            return pair
        }

        // 4. High-confidence raw detection wins on its own.
        if let top = rawTop,
           top.probability >= strongConfidenceThreshold,
           isScriptCompatible(top.language, with: script)
        {
            if top.language.isSameLanguage(as: targetLanguage, treatChineseScriptsAsSame: treatChineseScriptsAsSame) {
                return .skip(.sameAsTarget(top.language))
            }
            return .translate(source: top.language, confidence: top.probability, usedAuthorPrior: false)
        }

        // 5. Short-text or ambiguous detection stabilized by script-compatible
        // author prior (for example "Kaffee" -> de: 0.55, da: 0.08, sv: 0.06,
        // or "Ja!" with low/ambiguous raw confidence). Never override clear
        // evidence for a different language (e.g. "Nice!" with en: 0.62, de: 0.05)
        // and never force translation when the detector produced zero signal.
        let shortText = isShortText(text)
        if let prior = authorPrior,
           prior.isReliable,
           isScriptCompatible(prior.language, with: script),
           let top = rawTop
        {
            let priorRawScore = probability(of: prior.language, in: rawDetection)
            let clearlyDifferentLanguage: Bool = {
                if top.language.isSameLanguage(as: prior.language, treatChineseScriptsAsSame: treatChineseScriptsAsSame) {
                    return false
                }
                if top.probability >= 0.55 && (top.probability - priorRawScore) >= 0.25 {
                    return true
                }
                if top.language.isSameLanguage(as: targetLanguage, treatChineseScriptsAsSame: treatChineseScriptsAsSame),
                   top.probability >= mediumConfidenceThreshold,
                   rawDetection.topMargin >= clearMarginThreshold
                {
                    return true
                }
                return false
            }()

            if !clearlyDifferentLanguage && (shortText || priorRawScore >= 0.35) {
                if prior.language.isSameLanguage(as: targetLanguage, treatChineseScriptsAsSame: treatChineseScriptsAsSame) {
                    return .skip(.sameAsTarget(prior.language))
                }
                let blendedConfidence = min(0.95, max(priorRawScore, 0.50) + 0.30 * prior.confidence)
                return .translate(source: prior.language, confidence: blendedConfidence, usedAuthorPrior: true)
            }
        }

        // 6. Without a usable prior, accept medium-confidence detection only
        // when it is clearly ahead of the runner-up (e.g. "Kaffee" with de: 0.55
        // vs da: 0.08 -> margin 0.47).
        if let top = rawTop,
           top.probability >= mediumConfidenceThreshold,
           rawDetection.topMargin >= clearMarginThreshold,
           isScriptCompatible(top.language, with: script)
        {
            if top.language.isSameLanguage(as: targetLanguage, treatChineseScriptsAsSame: treatChineseScriptsAsSame) {
                return .skip(.sameAsTarget(top.language))
            }
            return .translate(source: top.language, confidence: top.probability, usedAuthorPrior: false)
        }

        // 7. If the text is clearly in the target language even at modest
        // confidence, skip rather than mis-translating.
        if let top = rawTop,
           top.language.isSameLanguage(as: targetLanguage, treatChineseScriptsAsSame: treatChineseScriptsAsSame),
           top.probability >= 0.45
        {
            return .skip(.sameAsTarget(top.language))
        }

        return .skip(.lowConfidence)
    }

    /// Returns `true` when `text` contains at least one linguistic letter
    /// outside URLs, email addresses, emojis, numbers, and punctuation.
    public static func hasTranslatableContent(_ text: String) -> Bool {
        let stripped = stripNonLinguisticTokens(text)
        for character in stripped {
            if GlossaryProtector.isEmojiCharacter(character) {
                continue
            }
            for scalar in character.unicodeScalars {
                if scalar.properties.isAlphabetic {
                    return true
                }
            }
        }
        return false
    }

    /// Normalizes Simplified vs Traditional Chinese detections when Hanzi
    /// characters are ambiguous across scripts (such as `"好吃到爆！"`).
    public static func normalizeChineseVariant(
        _ detected: TranslationLanguage,
        text: String,
        targetLanguage: TranslationLanguage,
        authorPrior: AuthorLanguagePrior? = nil
    ) -> TranslationLanguage {
        guard detected.isChinese else { return detected }

        let hasSimplifiedOnly = text.unicodeScalars.contains { simplifiedOnlyCharacters.contains($0) }
        let hasTraditionalOnly = text.unicodeScalars.contains { traditionalOnlyCharacters.contains($0) }

        if hasSimplifiedOnly && !hasTraditionalOnly {
            return .chineseSimplified
        }
        if hasTraditionalOnly && !hasSimplifiedOnly {
            return .chineseTraditional
        }
        if !hasTraditionalOnly {
            if targetLanguage == .chineseSimplified || authorPrior?.language == .chineseSimplified {
                return .chineseSimplified
            }
        }
        if !hasSimplifiedOnly {
            if targetLanguage == .chineseTraditional || authorPrior?.language == .chineseTraditional {
                return .chineseTraditional
            }
        }
        return detected
    }

    /// Identifies the dominant writing script among linguistic letters in `text`.
    public static func dominantScript(in text: String) -> DominantScript {
        let stripped = stripNonLinguisticTokens(text)
        var han = 0
        var latin = 0
        var kana = 0
        var hangul = 0
        var cyrillic = 0
        var arabic = 0
        var other = 0

        for character in stripped {
            if GlossaryProtector.isEmojiCharacter(character) {
                continue
            }
            for scalar in character.unicodeScalars {
                let value = scalar.value
                if (0x3040...0x30FF).contains(value) || (0x31F0...0x31FF).contains(value) {
                    kana += 1
                } else if (0xAC00...0xD7AF).contains(value) || (0x1100...0x11FF).contains(value) {
                    hangul += 1
                } else if isHanScalar(scalar) {
                    han += 1
                } else if isLatinScalar(scalar) {
                    latin += 1
                } else if (0x0400...0x052F).contains(value) {
                    cyrillic += 1
                } else if (0x0600...0x06FF).contains(value) || (0x0750...0x077F).contains(value) {
                    arabic += 1
                } else if scalar.properties.isAlphabetic {
                    other += 1
                }
            }
        }

        let total = han + latin + kana + hangul + cyrillic + arabic + other
        guard total > 0 else { return .other }

        // Japanese mixes Kana and Hanzi; even a small share of Kana means Japanese.
        if kana > 0 && (kana + han) * 2 >= total {
            return .kana
        }
        if hangul * 2 >= total {
            return .hangul
        }
        if han * 2 >= total && kana == 0 && hangul == 0 {
            return .han
        }
        if latin * 2 >= total {
            return .latin
        }
        if cyrillic * 2 >= total {
            return .cyrillic
        }
        if arabic * 2 >= total {
            return .arabic
        }
        if other * 2 >= total {
            return .other
        }
        return .mixed
    }

    /// Checks whether a candidate language is plausible for the observed script
    /// so, for example, a German author prior is never forced onto Chinese text.
    public static func isScriptCompatible(
        _ language: TranslationLanguage,
        with script: DominantScript
    ) -> Bool {
        switch script {
        case .han:
            return language.isChinese || language.primaryCode == "ja"
        case .kana:
            return language.primaryCode == "ja"
        case .hangul:
            return language.primaryCode == "ko"
        case .latin:
            return language.usesLatinScript
        case .cyrillic:
            return ["ru", "uk", "bg", "sr", "be", "mk"].contains(language.primaryCode)
        case .arabic:
            return ["ar", "fa", "ur"].contains(language.primaryCode)
        case .mixed, .other:
            return true
        }
    }

    public static func isShortText(_ text: String) -> Bool {
        let stripped = stripNonLinguisticTokens(text)
        var nonWhitespaceCount = 0
        for character in stripped {
            if character.isWhitespace || GlossaryProtector.isEmojiCharacter(character) {
                continue
            }
            nonWhitespaceCount += 1
        }
        if nonWhitespaceCount <= shortTextCharacterLimit {
            return true
        }
        // Only apply the word-count heuristic within a bounded character length
        // so long unspaced scripts (Japanese, Thai, Chinese) are never treated
        // as short text.
        guard nonWhitespaceCount <= 60 else {
            return false
        }
        let words = stripped.split { $0.isWhitespace || $0.isNewline }
        return words.count <= shortTextWordLimit
    }

    static func isHanScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (0x4E00...0x9FFF).contains(v)
            || (0x3400...0x4DBF).contains(v)
            || (0x20000...0x2A6DF).contains(v)
            || (0x2A700...0x2B73F).contains(v)
            || (0x2B740...0x2B81F).contains(v)
            || (0xF900...0xFAFF).contains(v)
    }

    static func isLatinScalar(_ scalar: Unicode.Scalar) -> Bool {
        guard scalar.properties.isAlphabetic else { return false }
        let v = scalar.value
        return (0x0041...0x007A).contains(v)
            || (0x00C0...0x024F).contains(v)
            || (0x1E00...0x1EFF).contains(v)
    }

    private static func probability(
        of language: TranslationLanguage,
        in detection: LanguageDetectionResult
    ) -> Double {
        if let exact = detection.hypotheses[language] {
            return exact
        }
        var best = 0.0
        for (candidate, score) in detection.hypotheses where candidate.isSameLanguage(as: language) {
            best = max(best, score)
        }
        return best
    }

    /// Removes URL and email tokens so links do not count as translatable text
    /// or skew script counts (including URLs wrapped in full-width Chinese
    /// brackets or attached directly to Chinese text without spaces).
    private static func stripNonLinguisticTokens(_ text: String) -> String {
        var withoutURLs = text
        let urlRanges = GlossaryProtector.findURLRanges(in: withoutURLs)
        for range in urlRanges.reversed() {
            withoutURLs.replaceSubrange(range, with: " ")
        }

        let trimCharacters = CharacterSet(charactersIn: "()[]<>\"'.,!?;:，。！？；：（）“”‘’「」『』【】《》")
        let tokens = withoutURLs.split(omittingEmptySubsequences: false) { $0.isWhitespace || $0.isNewline }
        var kept: [Substring] = []
        kept.reserveCapacity(tokens.count)
        for token in tokens {
            let trimmed = token.trimmingCharacters(in: trimCharacters)
            if trimmed.contains("@") && trimmed.contains(".") && !trimmed.hasPrefix("@") && !trimmed.hasSuffix(".") {
                continue
            }
            kept.append(token)
        }
        return kept.joined(separator: " ")
    }

    /// High-frequency strictly Simplified-only Hanzi (never identical in
    /// Traditional Chinese), used to disambiguate `zh-Hans` vs `zh-Hant`.
    static let simplifiedOnlyCharacters: Set<Unicode.Scalar> = Set(
        "这说们国来时为学点电车书听欢乐饭馆热气觉买卖机场桥树谢爱亲宝从对会还让进过没开关头边远风鱼鸟马龙门问间见现视语话读写画张纸笔灯楼层飞铁钱币银贵轻长宽湿汤饺锅盘壶苹樱柠萝葱盐酱体发万与给个经实当动无样种将应并处"
            .unicodeScalars
    )

    /// High-frequency strictly Traditional-only Hanzi (zero overlap with
    /// `simplifiedOnlyCharacters` and excluding Simplified/Traditional-identical
    /// characters such as `雪、窗、街、站、票、酸、茶、蒜、油`).
    static let traditionalOnlyCharacters: Set<Unicode.Scalar> = Set(
        "這說們國來時裡麼為學點電車書聽歡樂飯館熱氣覺買賣機場橋樹謝愛親寶從對會還讓進過沒開關頭邊遠風雲魚鳥馬龍門問間見現視語話讀寫畫張紙筆燈樓層飛鐵錢幣銀貴輕長寬濕鹹湯麵餃鍋盤壺蘋櫻檸蘿蔥薑鹽醬體發後臺萬與給個經實當動無樣種將應並於處"
            .unicodeScalars
    )
}
