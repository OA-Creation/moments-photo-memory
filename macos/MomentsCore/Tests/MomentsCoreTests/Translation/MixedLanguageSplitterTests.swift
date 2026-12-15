import XCTest
@testable import MomentsCore

final class MixedLanguageSplitterTests: XCTestCase {
    private func fakeDetect(_ slice: String) -> LanguageDetectionResult {
        if slice.unicodeScalars.contains(where: { (0x4E00...0x9FFF).contains($0.value) }) {
            return LanguageDetectionResult(dominant: .chineseSimplified, hypotheses: [.chineseSimplified: 0.95])
        }
        let lower = slice.lowercased()
        let germanMarkers = ["wir", "heute", "und", "sehr", "war", "am", "see", "münchen", "schön", "aber", "es", "hat", "sich", "gelohnt"]
        let englishMarkers = ["today", "very", "nice", "sunset", "walk", "coffee", "with", "great", "morning"]
        let deHits = germanMarkers.filter { lower.contains($0) }.count
        let enHits = englishMarkers.filter { lower.contains($0) }.count
        if deHits > enHits {
            return LanguageDetectionResult(dominant: .german, hypotheses: [.german: 0.92])
        }
        if enHits > deHits {
            return LanguageDetectionResult(dominant: .english, hypotheses: [.english: 0.92])
        }
        return .empty
    }

    func testMonolingualMultiSentenceParagraphStaysSingleSegmentToPreserveContext() {
        let text = "Heute waren wir am See. Es war sehr schön und ruhig. Wir kommen bald wieder!"
        let plan = MixedLanguageSplitter.split(
            text: text,
            targetLanguage: .chineseSimplified,
            author: .partner,
            detect: fakeDetect
        )

        XCTAssertTrue(plan.needsTranslation)
        XCTAssertEqual(plan.translatableSegments.count, 1)
        XCTAssertEqual(plan.translatableSegments[0].text, text)
        XCTAssertEqual(plan.translatableSegments[0].sourceLanguage, .german)
        XCTAssertEqual(plan.reassemble(translations: [:]), text)
    }

    func testMixedParagraphRoutesBySentenceAndPreservesTargetLanguageSentence() {
        let text = "Heute waren wir am See. 今天天气超级好！"
        let plan = MixedLanguageSplitter.split(
            text: text,
            targetLanguage: .chineseSimplified,
            author: .partner,
            detect: fakeDetect
        )

        XCTAssertEqual(plan.translatableSegments.count, 1)
        XCTAssertEqual(plan.translatableSegments[0].text, "Heute waren wir am See.")
        XCTAssertEqual(plan.translatableSegments[0].sourceLanguage, .german)

        let id = plan.translatableSegments[0].id
        let reassembled = plan.reassemble(translations: [id: "今天我们去了湖边。"])
        XCTAssertEqual(reassembled, "今天我们去了湖边。 今天天气超级好！")
    }

    func testMultiParagraphMixedLanguagesBucketedBySourceAndPreserveNewlines() {
        let text = """
        Heute waren wir am See.

        🌅✨ 10/10

        今天玩得很开心！

        Great coffee walk in the morning.
        """
        let plan = MixedLanguageSplitter.split(
            text: text,
            targetLanguage: .chineseSimplified,
            author: .partner,
            detect: fakeDetect
        )

        let buckets = plan.segmentsBySourceLanguage
        XCTAssertEqual(buckets[.german]?.map(\.text), ["Heute waren wir am See."])
        XCTAssertEqual(buckets[.english]?.map(\.text), ["Great coffee walk in the morning."])
        XCTAssertNil(buckets[.chineseSimplified])

        var translations: [String: String] = [:]
        for seg in buckets[.german] ?? [] { translations[seg.id] = "今天我们去了湖边。" }
        for seg in buckets[.english] ?? [] { translations[seg.id] = "早上散步喝了很棒的咖啡。" }

        let expected = """
        今天我们去了湖边。

        🌅✨ 10/10

        今天玩得很开心！

        早上散步喝了很棒的咖啡。
        """
        XCTAssertEqual(plan.reassemble(translations: translations), expected)
    }

    func testOversizedParagraphChunksWithinBudgetAndRoundTripsExactly() {
        let sentence = "Heute waren wir am See und es war sehr schön."
        let paragraph = Array(repeating: sentence, count: 8).joined(separator: " ")
        XCTAssertGreaterThan(paragraph.count, 120)

        let plan = MixedLanguageSplitter.split(
            text: paragraph,
            targetLanguage: .chineseSimplified,
            author: .partner,
            maxChunkLength: 120,
            detect: fakeDetect
        )

        XCTAssertGreaterThan(plan.translatableSegments.count, 1)
        for seg in plan.translatableSegments {
            XCTAssertLessThanOrEqual(seg.text.count, 120)
            XCTAssertEqual(seg.sourceLanguage, .german)
        }
        XCTAssertEqual(plan.reassemble(translations: [:]), paragraph)
    }

    func testOwnContentAutoTriggerProducesSingleKeepOriginalSegment() {
        let text = "Heute waren wir am See.\n\nGreat morning walk."
        let plan = MixedLanguageSplitter.split(
            text: text,
            targetLanguage: .chineseSimplified,
            author: .own,
            trigger: .automatic,
            detect: fakeDetect
        )

        XCTAssertFalse(plan.needsTranslation)
        XCTAssertTrue(plan.translatableSegments.isEmpty)
        XCTAssertEqual(plan.reassemble(translations: [:]), text)
    }

    func testDefaultSentenceSplitterHandlesAbbreviationsDecimalsAndURLs() {
        let text = "Dr. Müller war z.B. um 10.5 Uhr auf https://example.com/a.b da. Danach gingen wir essen!"
        let ranges = MixedLanguageSplitter.defaultSentenceRanges(in: text)
        let sentences = ranges.map { String(text[$0]) }

        XCTAssertEqual(sentences.count, 2)
        XCTAssertEqual(sentences[0], "Dr. Müller war z.B. um 10.5 Uhr auf https://example.com/a.b da.")
        XCTAssertEqual(sentences[1], "Danach gingen wir essen!")
    }

    func testOversizedSingleClauseChunkingPreservesSpacesWhenEngineTrimsWhitespace() {
        // Single long run-on sentence forced to split on whitespace boundaries.
        let text = "Heute waren wir am See und es war sehr schön und wir haben lange über alles gesprochen und gelacht"
        let plan = MixedLanguageSplitter.split(
            text: text,
            targetLanguage: .chineseSimplified,
            author: .partner,
            maxChunkLength: 40,
            detect: fakeDetect
        )

        XCTAssertGreaterThan(plan.translatableSegments.count, 1)
        // Every translatable chunk must have no leading or trailing whitespace
        // so an engine that strips outer spaces never glues adjacent chunks together.
        for seg in plan.translatableSegments {
            XCTAssertEqual(seg.text, seg.text.trimmingCharacters(in: .whitespaces))
        }

        // Simulate a real NMT/LLM engine that trims outer whitespace from outputs.
        var translations: [String: String] = [:]
        for (index, seg) in plan.translatableSegments.enumerated() {
            translations[seg.id] = "CHUNK\(index)".trimmingCharacters(in: .whitespaces)
        }
        let reassembled = plan.reassemble(translations: translations)
        XCTAssertEqual(reassembled, (0..<plan.translatableSegments.count).map { "CHUNK\($0)" }.joined(separator: " "))
        XCTAssertEqual(plan.reassemble(translations: [:]), text)
    }

    func testGermanOrdinalDatesDoNotSplitSentenceInDefaultSplitter() {
        let text = "Am 15. Dezember waren wir in München. Im 3. Stock hatten wir eine tolle Aussicht!"
        let ranges = MixedLanguageSplitter.defaultSentenceRanges(in: text)
        let sentences = ranges.map { String(text[$0]) }

        XCTAssertEqual(sentences.count, 2)
        XCTAssertEqual(sentences[0], "Am 15. Dezember waren wir in München.")
        XCTAssertEqual(sentences[1], "Im 3. Stock hatten wir eine tolle Aussicht!")
    }

    func testOversizedMonolingualParagraphInheritsSourceForLowConfidenceShortSentence() {
        let baseSentence = "Heute waren wir am See und es war sehr schön."
        let longText = baseSentence + " " + baseSentence + " Super! " + baseSentence
        XCTAssertGreaterThan(longText.count, 100)

        let plan = MixedLanguageSplitter.split(
            text: longText,
            targetLanguage: .chineseSimplified,
            author: .partner,
            maxChunkLength: 100,
            detect: fakeDetect
        )

        // "Super!" produces .empty in fakeDetect (low confidence), yet in a
        // monolingual German paragraph > maxChunkLength it inherits .german
        // just as it does in <= maxChunkLength paragraphs.
        let translatedJoined = plan.translatableSegments.map(\.text).joined(separator: " ")
        XCTAssertTrue(translatedJoined.contains("Super!"))
        XCTAssertEqual(plan.reassemble(translations: [:]), longText)
    }
}
