import XCTest
import MomentsCore
@testable import Moments

final class NaturalLanguageDetectorTests: XCTestCase {
    private let detector = NaturalLanguageDetector()

    func testSimplifiedChineseShortPhraseIsNeverMisclassifiedIntoTranslation() {
        let decision = detector.evaluate(
            text: "好吃到爆！",
            targetLanguage: .chineseSimplified,
            author: .partner,
            trigger: .automatic
        )
        XCTAssertEqual(decision, .skip(.sameAsTarget(.chineseSimplified)))
    }

    func testPureEmojiAndNumbersShortCircuit() {
        let decision = detector.evaluate(
            text: "🌅✨ 10/10",
            targetLanguage: .chineseSimplified,
            author: .partner,
            trigger: .automatic
        )
        XCTAssertEqual(decision, .skip(.noTranslatableText))
    }

    func testShortGermanWordWithAuthorPriorDetectsGerman() {
        let germanPrior = AuthorLanguagePrior(language: .german, confidence: 0.90, sampleCount: 8)
        let decision = detector.evaluate(
            text: "Kaffee",
            targetLanguage: .chineseSimplified,
            author: .partner,
            trigger: .automatic,
            authorPrior: germanPrior
        )
        XCTAssertEqual(decision.sourceLanguage, .german)
    }

    func testFullGermanMemoryDetectsGermanForChineseViewer() {
        let decision = detector.evaluate(
            text: "Mit Lukas in München — wir haben zwei Stunden gewartet, aber es hat sich gelohnt!",
            targetLanguage: .chineseSimplified,
            author: .partner,
            trigger: .automatic
        )
        XCTAssertEqual(decision.sourceLanguage, .german)
    }

    func testOwnForeignMemoryIsPreservedAutomatically() {
        let decision = detector.evaluate(
            text: "Super lecker am See!",
            targetLanguage: .chineseSimplified,
            author: .own,
            trigger: .automatic
        )
        XCTAssertEqual(decision, .skip(.ownContentPreserved))
    }

    func testMixedGermanAndChineseParagraphRoutesThroughNaturalLanguageDetector() {
        let text = "Heute waren wir am See. 今天天气超级好！"
        let plan = MixedLanguageSplitter.split(
            text: text,
            targetLanguage: .chineseSimplified,
            author: .partner,
            detector: detector
        )

        XCTAssertEqual(plan.translatableSegments.count, 1)
        XCTAssertEqual(plan.translatableSegments[0].sourceLanguage, .german)
        XCTAssertTrue(plan.translatableSegments[0].text.contains("Heute waren wir am See"))
        XCTAssertEqual(plan.reassemble(translations: [:]), text)
    }

    func testFourthLanguagesFrenchSpanishJapaneseAndTraditionalChineseAreNotSuppressed() {
        let frenchFull = detector.evaluate(
            text: "Nous avons passé une merveilleuse journée à Paris près de la Tour Eiffel.",
            targetLanguage: .chineseSimplified,
            author: .partner,
            trigger: .automatic
        )
        XCTAssertEqual(frenchFull.sourceLanguage, .french)

        let frenchShort = detector.evaluate(
            text: "Merci beaucoup!",
            targetLanguage: .chineseSimplified,
            author: .partner,
            trigger: .automatic
        )
        XCTAssertEqual(frenchShort.sourceLanguage, .french)

        let spanish = detector.evaluate(
            text: "Hemos pasado un día maravilloso en Madrid.",
            targetLanguage: .chineseSimplified,
            author: .partner,
            trigger: .automatic
        )
        XCTAssertEqual(spanish.sourceLanguage, .spanish)

        let japaneseFull = detector.evaluate(
            text: "今日は東京で美味しいラーメンを食べました。天気がとても良かったです。",
            targetLanguage: .chineseSimplified,
            author: .partner,
            trigger: .automatic
        )
        XCTAssertEqual(japaneseFull.sourceLanguage, .japanese)

        let japaneseShort = detector.evaluate(
            text: "ありがとう！",
            targetLanguage: .chineseSimplified,
            author: .partner,
            trigger: .automatic
        )
        XCTAssertEqual(japaneseShort.sourceLanguage, .japanese)

        let traditionalChinese = detector.evaluate(
            text: "這裡的風景非常漂亮，我們明天再來。",
            targetLanguage: .german,
            author: .partner,
            trigger: .automatic
        )
        XCTAssertEqual(traditionalChinese.sourceLanguage, .chineseTraditional)

        // Shared Hanzi Simplified Chinese ("雪", "窗", "街", "茶") stays zh-Hans.
        for sample in ["窗外下雪了！", "在老街喝茶"] {
            let simplifiedToGerman = detector.evaluate(
                text: sample,
                targetLanguage: .german,
                author: .partner,
                trigger: .automatic
            )
            XCTAssertEqual(simplifiedToGerman.sourceLanguage, .chineseSimplified, "Expected zh-Hans for \(sample)")
        }
    }
}
