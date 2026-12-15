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
}
