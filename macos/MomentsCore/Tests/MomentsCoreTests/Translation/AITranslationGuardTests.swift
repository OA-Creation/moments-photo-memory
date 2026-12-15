import Foundation
import XCTest
@testable import MomentsCore

private struct StubLanguageDetector: LanguageDetecting {
    let result: LanguageDetectionResult

    func detectLanguage(
        in text: String,
        hints: [TranslationLanguage: Double]
    ) -> LanguageDetectionResult {
        result
    }

    func sentenceRanges(in text: String) -> [Range<String.Index>] {
        text.isEmpty ? [] : [text.startIndex..<text.endIndex]
    }
}

final class AITranslationGuardTests: XCTestCase {
    func testAcceptsFaithfulGermanToChineseMultiParagraphTranslation() {
        let source = """
        Mit Lukas und 小满 in München — wir haben zwei Stunden gewartet, aber es hat sich gelohnt! 🌅

        Am Abend haben wir am Fluss gesessen und warmen Tee getrunken.
        """
        let candidate = """
        和 Lukas 还有小满在慕尼黑——我们等了两个小时，但真的很值得！🌅

        傍晚我们坐在河边喝了热茶。
        """

        let result = AITranslationGuard.validate(
            candidate: candidate,
            sourceText: source,
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified,
            protectedTerms: ["Lukas", "小满"]
        )
        XCTAssertEqual(result, .accepted(candidate))
    }

    func testAcceptsFaithfulChineseToGermanTranslation() {
        let source = "我们下午坐在河边喝了咖啡，微风特别舒服，连夕阳都慢了下来。"
        let candidate = "Wir saßen nachmittags am Fluss und tranken Kaffee, die Brise war wunderbar angenehm und selbst der Sonnenuntergang schien langsamer zu werden."

        let result = AITranslationGuard.validate(
            candidate: candidate,
            sourceText: source,
            sourceLanguage: .chineseSimplified,
            targetLanguage: .german
        )
        XCTAssertEqual(result, .accepted(candidate))
    }

    func testAcceptsMixedLanguageInputTranslatedToChinese() {
        let source = "今天和 Lukas 散步超开心！Der Kaffee am Fluss war wirklich großartig."
        let candidate = "今天和 Lukas 散步超开心！河边的咖啡真的太好喝了。"

        let result = AITranslationGuard.validate(
            candidate: candidate,
            sourceText: source,
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified,
            protectedTerms: ["Lukas"]
        )
        XCTAssertEqual(result, .accepted(candidate))
    }

    func testAcceptsVeryShortUtterancesWithRelaxedLengthBounds() {
        let cases: [(source: String, candidate: String, from: TranslationLanguage, to: TranslationLanguage)] = [
            ("Ja!", "对！", .german, .chineseSimplified),
            ("Kaffee", "咖啡", .german, .chineseSimplified),
            ("好吃！", "Super lecker!", .chineseSimplified, .german),
            ("好的", "Einverstanden", .chineseSimplified, .german),
        ]
        for item in cases {
            let result = AITranslationGuard.validate(
                candidate: item.candidate,
                sourceText: item.source,
                sourceLanguage: item.from,
                targetLanguage: item.to
            )
            XCTAssertTrue(result.isAccepted, "Expected short translation '\(item.source)' -> '\(item.candidate)' to pass, got \(result)")
        }
    }

    func testRejectsEmptyAndWhitespaceOnlyOutput() {
        for bad in ["", "   ", "\n\n\t  "] {
            let result = AITranslationGuard.validate(
                candidate: bad,
                sourceText: "Wir haben Kaffee getrunken.",
                sourceLanguage: .german,
                targetLanguage: .chineseSimplified
            )
            XCTAssertEqual(result, .rejected(.emptyOutput))
        }
    }

    func testRejectsBoilerplatePrefixesAndCodeFences() {
        let source = "Wir haben am Nachmittag am Fluss gesessen und Kaffee getrunken."
        let badCandidates = [
            "Here is the translation: 我们下午坐在河边喝了咖啡。",
            "Translation: 我们下午坐在河边喝了咖啡。",
            "Sure, here is the Chinese translation: 我们下午坐在河边喝了咖啡。",
            "译文：我们下午坐在河边喝了咖啡。",
            "翻译如下：我们下午坐在河边喝了咖啡。",
            "Hier ist die Übersetzung: 我们下午坐在河边喝了咖啡。",
            "I'm sorry, I cannot translate this personal text.",
            "抱歉，我无法翻译这段内容。",
            "```\n我们下午坐在河边喝了咖啡。\n```",
        ]

        for bad in badCandidates {
            let result = AITranslationGuard.validate(
                candidate: bad,
                sourceText: source,
                sourceLanguage: .german,
                targetLanguage: .chineseSimplified
            )
            guard case .rejected(.boilerplatePrefix) = result else {
                XCTFail("Expected boilerplatePrefix rejection for '\(bad)', got \(result)")
                continue
            }
        }
    }

    func testRejectsParagraphCountMismatchWhenMergedOrSplit() {
        let twoParagraphs = """
        Wir haben am Nachmittag am Fluss gesessen und Kaffee getrunken.

        Später sind wir noch durch die Altstadt gelaufen.
        """
        let merged = "我们下午坐在河边喝了咖啡，后来又去老城逛了逛。"
        let mergedResult = AITranslationGuard.validate(
            candidate: merged,
            sourceText: twoParagraphs,
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified
        )
        XCTAssertEqual(mergedResult, .rejected(.paragraphCountMismatch(expected: 2, actual: 1)))

        let oneParagraph = "Wir haben am Nachmittag am Fluss gesessen und Kaffee getrunken."
        let withAppendedNote = """
        我们下午坐在河边喝了咖啡。

        注：保留了原文的自然口吻。
        """
        let splitResult = AITranslationGuard.validate(
            candidate: withAppendedNote,
            sourceText: oneParagraph,
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified
        )
        XCTAssertEqual(splitResult, .rejected(.paragraphCountMismatch(expected: 1, actual: 2)))
    }

    func testRejectsWrongTargetLanguageAndEchoedSameScriptSource() {
        // German returned when Chinese was requested.
        let germanSource = "Wir haben am Nachmittag am Fluss gesessen und Kaffee getrunken."
        let echoedGerman = AITranslationGuard.validate(
            candidate: "Wir saßen nachmittags am Fluss und tranken gemütlich Kaffee.",
            sourceText: germanSource,
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified
        )
        guard case .rejected(.unexpectedTargetLanguage(expected: .chineseSimplified, _)) = echoedGerman else {
            return XCTFail("Expected unexpectedTargetLanguage for Latin output on zh-Hans target, got \(echoedGerman)")
        }

        // Chinese returned when German was requested.
        let chineseSource = "我们下午坐在河边喝了咖啡，微风特别舒服。"
        let echoedChinese = AITranslationGuard.validate(
            candidate: "我们下午在河边坐着喝咖啡，微风真的很舒服。",
            sourceText: chineseSource,
            sourceLanguage: .chineseSimplified,
            targetLanguage: .german
        )
        guard case .rejected(.unexpectedTargetLanguage(expected: .german, _)) = echoedChinese else {
            return XCTFail("Expected unexpectedTargetLanguage for Han output on de target, got \(echoedChinese)")
        }

        // Same-script echo (German -> English returned verbatim).
        let exactEcho = AITranslationGuard.validate(
            candidate: germanSource,
            sourceText: germanSource,
            sourceLanguage: .german,
            targetLanguage: .english
        )
        guard case .rejected(.unexpectedTargetLanguage(expected: .english, _)) = exactEcho else {
            return XCTFail("Expected unexpectedTargetLanguage for verbatim echo, got \(exactEcho)")
        }

        // Detector catches high-confidence source-language paraphrase on same script.
        let detector = StubLanguageDetector(result: LanguageDetectionResult(
            dominant: .german,
            hypotheses: [.german: 0.94, .english: 0.04]
        ))
        let paraphrasedGerman = AITranslationGuard.validate(
            candidate: "Nachmittags haben wir am Fluss gesessen und Kaffee getrunken.",
            sourceText: germanSource,
            sourceLanguage: .german,
            targetLanguage: .english,
            detector: detector
        )
        guard case .rejected(.unexpectedTargetLanguage(expected: .english, _)) = paraphrasedGerman else {
            return XCTFail("Expected unexpectedTargetLanguage from detector on same-script paraphrase, got \(paraphrasedGerman)")
        }
    }

    func testRejectsSeverelyShortenedOrBloatedTranslations() {
        // German -> Chinese summarized down to 3 characters (ratio ~0.03).
        let longGerman = "Wir haben den ganzen Nachmittag im kleinen Café am Fluss gesessen, warmen Apfelstrudel gegessen und dabei den Booten zugeschaut."
        let summarizedChinese = AITranslationGuard.validate(
            candidate: "很开心。",
            sourceText: longGerman,
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified
        )
        guard case .rejected(.lengthRatioOutOfRange) = summarizedChinese else {
            return XCTFail("Expected lengthRatioOutOfRange for summarized German->Chinese, got \(summarizedChinese)")
        }

        // Chinese -> German summarized down to two words (ratio < 1.15).
        let longChinese = "我们整个下午都坐在河边的小咖啡馆里，吃了刚烤好的苹果卷，还看了很久窗外慢慢划过的小船。"
        let summarizedGerman = AITranslationGuard.validate(
            candidate: "Schöner Tag.",
            sourceText: longChinese,
            sourceLanguage: .chineseSimplified,
            targetLanguage: .german
        )
        guard case .rejected(.lengthRatioOutOfRange) = summarizedGerman else {
            return XCTFail("Expected lengthRatioOutOfRange for truncated Chinese->German, got \(summarizedGerman)")
        }

        // Bloated hallucinated output on German -> Chinese (ratio > 0.90).
        let mediumGerman = "Wir haben heute Morgen kurz Kaffee getrunken."
        let bloatedChinese = AITranslationGuard.validate(
            candidate: "今天早上我们一起喝了一杯非常香醇的热咖啡，当时阳光正好洒在木头桌子上，我们聊了很多关于接下来旅行计划的事情，觉得这个早晨实在太美好太难忘了。",
            sourceText: mediumGerman,
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified
        )
        guard case .rejected(.lengthRatioOutOfRange) = bloatedChinese else {
            return XCTFail("Expected lengthRatioOutOfRange for bloated German->Chinese, got \(bloatedChinese)")
        }
    }

    func testRejectsMissingProtectedTermsAndAllowsLongLatinNamesInChineseOutput() {
        let source = "Mit Lukas Maximilian und 小满 war der Abend wunderbar."

        // Dropping "Lukas Maximilian" (e.g. transliterating to 卢卡斯) must fail.
        let dropped = AITranslationGuard.validate(
            candidate: "和卢卡斯还有小满度过的夜晚太美好了。",
            sourceText: source,
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified,
            protectedTerms: ["Lukas Maximilian", "小满"]
        )
        XCTAssertEqual(dropped, .rejected(.missingProtectedTerm("Lukas Maximilian")))

        // Keeping the long Latin protected name inside a concise Chinese sentence
        // must pass script validation after stripping protected spans.
        let preserved = AITranslationGuard.validate(
            candidate: "和 Lukas Maximilian 还有小满在一起的晚上真美好。",
            sourceText: source,
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified,
            protectedTerms: ["Lukas Maximilian", "小满"]
        )
        XCTAssertTrue(preserved.isAccepted, "Expected protected Latin name in Chinese translation to pass, got \(preserved)")
    }

    /// Regression for review #616 Blocking 1:
    /// `GlossaryProtector.findProtectedSpans` also returns `.emoji` and `.url`
    /// spans, so checking `!spans.isEmpty` allowed any emoji or URL in the
    /// translation to bypass protected-term validation completely.
    func testRejectsMissingProtectedTermEvenWhenOutputContainsEmojiOrURL() {
        let emojiSource = "Mit Lukas in München — der Kaffee war großartig! ☕️"
        let emojiMissingLukas = "和卢卡斯在慕尼黑——咖啡太好喝了！☕️"
        let emojiResult = AITranslationGuard.validate(
            candidate: emojiMissingLukas,
            sourceText: emojiSource,
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified,
            protectedTerms: ["Lukas"]
        )
        XCTAssertEqual(emojiResult, .rejected(.missingProtectedTerm("Lukas")))

        let urlSource = "Mit Lukas haben wir https://example.com angeschaut."
        let urlMissingLukas = "我们和卢卡斯一起看了 https://example.com。"
        let urlResult = AITranslationGuard.validate(
            candidate: urlMissingLukas,
            sourceText: urlSource,
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified,
            protectedTerms: ["Lukas"]
        )
        XCTAssertEqual(urlResult, .rejected(.missingProtectedTerm("Lukas")))
    }

    /// Regression for review #616 Suggestion 2:
    /// Faithful translations carrying long Latin protected names and clock
    /// timestamps must not be falsely rejected by cross-script length ratios.
    func testAcceptsFaithfulTranslationsWithLongProtectedNamesAndTimestamps() {
        let enToZh = AITranslationGuard.validate(
            candidate: "晚上七点见到了 Maximilian 和 Sophie。",
            sourceText: "Met Maximilian & Sophie at 7pm.",
            sourceLanguage: .english,
            targetLanguage: .chineseSimplified,
            protectedTerms: ["Maximilian", "Sophie"]
        )
        XCTAssertTrue(enToZh.isAccepted, "Expected faithful EN->ZH with long names & timestamp to pass, got \(enToZh)")

        let zhToEn = AITranslationGuard.validate(
            candidate: "Met Lukas Maximilian at Gate 2 at 18:30.",
            sourceText: "今天 18:30 和 Lukas Maximilian 在 2 号门见面。",
            sourceLanguage: .chineseSimplified,
            targetLanguage: .english,
            protectedTerms: ["Lukas Maximilian"]
        )
        XCTAssertTrue(zhToEn.isAccepted, "Expected faithful ZH->EN with long name & timestamp to pass, got \(zhToEn)")
    }
}
