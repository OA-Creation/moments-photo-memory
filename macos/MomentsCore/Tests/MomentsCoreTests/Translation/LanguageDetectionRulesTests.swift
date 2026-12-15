import XCTest
@testable import MomentsCore

final class LanguageDetectionRulesTests: XCTestCase {
    func testSimplifiedChineseMisclassifiedAsTraditionalDoesNotTranslate() {
        // Real macOS NLLanguageRecognizer pitfall: "好吃到爆！" returns zh-Hant (0.53).
        let raw = LanguageDetectionResult(
            dominant: .chineseTraditional,
            hypotheses: [.chineseTraditional: 0.53, .chineseSimplified: 0.45]
        )

        let decision = LanguageDetectionRules.evaluate(
            text: "好吃到爆！",
            targetLanguage: .chineseSimplified,
            author: .partner,
            trigger: .automatic,
            rawDetection: raw
        )
        XCTAssertEqual(decision, .skip(.sameAsTarget(.chineseSimplified)))

        // Even with strict script distinction, "好吃到爆！" has no Traditional-only
        // Hanzi so it still normalizes to zh-Hans and skips.
        let strictDecision = LanguageDetectionRules.evaluate(
            text: "好吃到爆！",
            targetLanguage: .chineseSimplified,
            author: .partner,
            trigger: .automatic,
            rawDetection: raw,
            treatChineseScriptsAsSame: false
        )
        XCTAssertEqual(strictDecision, .skip(.sameAsTarget(.chineseSimplified)))
    }

    func testPureEmojiNumbersAndURLsShortCircuit() {
        let nonTranslatableSamples = [
            "",
            "   \n\t  ",
            "🌅✨ 10/10",
            "❤️🎉👍🏽",
            "2026-12-15 18:30",
            "https://example.com/trip/munich",
            "!!! ... ???",
            "1️⃣ 2️⃣ 3️⃣",
        ]

        for sample in nonTranslatableSamples {
            let decision = LanguageDetectionRules.evaluate(
                text: sample,
                targetLanguage: .chineseSimplified,
                author: .partner,
                trigger: .automatic,
                rawDetection: .empty
            )
            XCTAssertEqual(decision, .skip(.noTranslatableText), "Expected short-circuit for \(sample.debugDescription)")
        }
    }

    func testShortGermanWordUsesAuthorPriorWithoutThrowingOrFailing() {
        // Real pitfall: "Kaffee" returns de: 0.55, da: 0.08, sv: 0.06 and
        // LanguageAvailability throws unableToIdentifyLanguage.
        let raw = LanguageDetectionResult(
            dominant: .german,
            hypotheses: [
                .german: 0.55,
                TranslationLanguage(identifier: "da")!: 0.08,
                TranslationLanguage(identifier: "sv")!: 0.06,
            ]
        )
        let germanPrior = AuthorLanguagePrior(language: .german, confidence: 0.90, sampleCount: 10)

        let withPrior = LanguageDetectionRules.evaluate(
            text: "Kaffee",
            targetLanguage: .chineseSimplified,
            author: .partner,
            trigger: .automatic,
            rawDetection: raw,
            authorPrior: germanPrior
        )
        guard case .translate(let source, let confidence, let usedPrior) = withPrior else {
            return XCTFail("Expected German translation decision, got \(withPrior)")
        }
        XCTAssertEqual(source, .german)
        XCTAssertTrue(usedPrior)
        XCTAssertGreaterThan(confidence, 0.70)

        // Even without a prior, clear margin (0.55 vs 0.08) still identifies German.
        let withoutPrior = LanguageDetectionRules.evaluate(
            text: "Kaffee",
            targetLanguage: .chineseSimplified,
            author: .partner,
            trigger: .automatic,
            rawDetection: raw,
            authorPrior: nil
        )
        guard case .translate(let noPriorSource, _, let usedNoPrior) = withoutPrior else {
            return XCTFail("Expected German translation decision without prior, got \(withoutPrior)")
        }
        XCTAssertEqual(noPriorSource, .german)
        XCTAssertFalse(usedNoPrior)
    }

    func testVeryShortAmbiguousReplyUsesCompatibleAuthorPrior() {
        let raw = LanguageDetectionResult(
            dominant: TranslationLanguage(identifier: "sv"),
            hypotheses: [
                TranslationLanguage(identifier: "sv")!: 0.34,
                .german: 0.28,
                .dutch: 0.20,
            ]
        )
        let germanPrior = AuthorLanguagePrior(language: .german, confidence: 0.85, sampleCount: 6)

        let decision = LanguageDetectionRules.evaluate(
            text: "Ja!",
            targetLanguage: .chineseSimplified,
            author: .partner,
            trigger: .automatic,
            rawDetection: raw,
            authorPrior: germanPrior
        )
        guard case .translate(let source, _, let usedPrior) = decision else {
            return XCTFail("Expected prior-assisted German decision, got \(decision)")
        }
        XCTAssertEqual(source, .german)
        XCTAssertTrue(usedPrior)
    }

    func testOwnForeignContentIsNotAutoTranslatedButAllowsManualTranslate() {
        let raw = LanguageDetectionResult(dominant: .german, hypotheses: [.german: 0.96])

        // Decision D2: own foreign-language writing stays original automatically.
        let autoDecision = LanguageDetectionRules.evaluate(
            text: "Guten Morgen aus München!",
            targetLanguage: .chineseSimplified,
            author: .own,
            trigger: .automatic,
            rawDetection: raw
        )
        XCTAssertEqual(autoDecision, .skip(.ownContentPreserved))

        // Explicit manual request still translates.
        let manualDecision = LanguageDetectionRules.evaluate(
            text: "Guten Morgen aus München!",
            targetLanguage: .chineseSimplified,
            author: .own,
            trigger: .manual,
            rawDetection: raw
        )
        XCTAssertEqual(manualDecision.sourceLanguage, .german)

        // Partner's writing translates automatically.
        let partnerDecision = LanguageDetectionRules.evaluate(
            text: "Guten Morgen aus München!",
            targetLanguage: .chineseSimplified,
            author: .partner,
            trigger: .automatic,
            rawDetection: raw
        )
        XCTAssertEqual(partnerDecision.sourceLanguage, .german)
    }

    func testSymmetryChineseToGermanForPartner() {
        let raw = LanguageDetectionResult(dominant: .chineseSimplified, hypotheses: [.chineseSimplified: 0.98])
        let decision = LanguageDetectionRules.evaluate(
            text: "今天在湖边散步，风很舒服。",
            targetLanguage: .german,
            author: .partner,
            trigger: .automatic,
            rawDetection: raw
        )
        XCTAssertEqual(decision.sourceLanguage, .chineseSimplified)
    }

    func testLatinPriorNeverOverridesHanziText() {
        let germanPrior = AuthorLanguagePrior(language: .german, confidence: 0.95, sampleCount: 12)
        let decision = LanguageDetectionRules.evaluate(
            text: "好的！",
            targetLanguage: .chineseSimplified,
            author: .partner,
            trigger: .automatic,
            rawDetection: .empty,
            authorPrior: germanPrior
        )
        XCTAssertEqual(decision, .skip(.sameAsTarget(.chineseSimplified)))
    }

    func testStrongDetectionOverridesAuthorPrior() {
        let germanPrior = AuthorLanguagePrior(language: .german, confidence: 0.90, sampleCount: 10)
        let raw = LanguageDetectionResult(dominant: .english, hypotheses: [.english: 0.91, .german: 0.05])

        let decision = LanguageDetectionRules.evaluate(
            text: "Thank you so much for today!",
            targetLanguage: .english,
            author: .partner,
            trigger: .automatic,
            rawDetection: raw,
            authorPrior: germanPrior
        )
        XCTAssertEqual(decision, .skip(.sameAsTarget(.english)))
    }

    func testAmbiguousNoiseWithoutPriorSkipsAsLowConfidence() {
        let raw = LanguageDetectionResult(
            dominant: TranslationLanguage(identifier: "da"),
            hypotheses: [
                TranslationLanguage(identifier: "da")!: 0.28,
                TranslationLanguage(identifier: "sv")!: 0.25,
                .dutch: 0.22,
            ]
        )
        let decision = LanguageDetectionRules.evaluate(
            text: "hmm",
            targetLanguage: .chineseSimplified,
            author: .partner,
            trigger: .automatic,
            rawDetection: raw,
            authorPrior: nil
        )
        XCTAssertEqual(decision, .skip(.lowConfidence))
    }

    func testAuthorPriorEstimationRequiresMinimumSamplesAndDominance() {
        XCTAssertNil(AuthorLanguagePrior.estimate(from: [.german]))
        XCTAssertNil(AuthorLanguagePrior.estimate(from: [.german, .english]))

        let estimated = AuthorLanguagePrior.estimate(from: [.german, .german, .german, .english])
        XCTAssertEqual(estimated?.language, .german)
        XCTAssertEqual(estimated?.sampleCount, 4)
        XCTAssertEqual(estimated?.confidence ?? 0, 0.75, accuracy: 0.0001)
        XCTAssertTrue(estimated?.isReliable == true)
    }

    func testDefaultLanguageHintsNormalizeToOne() {
        let prior = AuthorLanguagePrior(language: .german, confidence: 0.90, sampleCount: 5)
        let hints = LanguageDetectionRules.defaultLanguageHints(
            targetLanguage: .chineseSimplified,
            authorPrior: prior
        )
        let total = hints.values.reduce(0, +)
        XCTAssertEqual(total, 1.0, accuracy: 0.0001)
        XCTAssertGreaterThan(hints[.german] ?? 0, hints[.english] ?? 0)
        XCTAssertGreaterThan(hints[.chineseSimplified] ?? 0, hints[.english] ?? 0)
    }
}
