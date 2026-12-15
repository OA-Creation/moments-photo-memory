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
}
