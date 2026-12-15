import XCTest
@testable import MomentsCore

final class TargetLanguageResolverTests: XCTestCase {
    func testExplicitAppLanguageOverridesSystemPreferredLanguage() {
        let resolution = AppTargetLanguageResolver.resolve(
            explicitAppLanguage: "de",
            systemPreferredLanguages: ["zh-Hans-CN", "en-US"],
            bundlePreferredLocalizations: ["zh-Hans"]
        )

        XCTAssertEqual(resolution.language, .german)
        XCTAssertEqual(resolution.source, .explicitAppLanguage)
    }

    func testExplicitRegionalVariantNormalizesCleanly() {
        let de = AppTargetLanguageResolver.resolve(
            explicitAppLanguage: "de-AT",
            systemPreferredLanguages: ["en-US"],
            bundlePreferredLocalizations: ["en"]
        )
        XCTAssertEqual(de.language, .german)
        XCTAssertEqual(de.source, .explicitAppLanguage)

        let zh = AppTargetLanguageResolver.resolve(
            explicitAppLanguage: "zh-Hans-CN",
            systemPreferredLanguages: ["en-US"],
            bundlePreferredLocalizations: ["en"]
        )
        XCTAssertEqual(zh.language, .chineseSimplified)
        XCTAssertEqual(zh.source, .explicitAppLanguage)
    }

    func testSystemFollowPrefersSupportedFourthLanguageOverEnglishBundle() {
        // Decision D3: when app follows system and system is a 4th language
        // supported by Apple Translation (e.g. French or Traditional Chinese),
        // prefer the system preferred language instead of the bundle fallback.
        let french = AppTargetLanguageResolver.resolve(
            explicitAppLanguage: "system",
            systemPreferredLanguages: ["fr-FR", "en-US"],
            bundlePreferredLocalizations: ["en"]
        )
        XCTAssertEqual(french.language, .french)
        XCTAssertEqual(french.source, .systemPreferredLanguage)

        let traditionalChinese = AppTargetLanguageResolver.resolve(
            explicitAppLanguage: nil,
            systemPreferredLanguages: ["zh-Hant-TW", "en-US"],
            bundlePreferredLocalizations: ["en"]
        )
        XCTAssertEqual(traditionalChinese.language, .chineseTraditional)
        XCTAssertEqual(traditionalChinese.source, .systemPreferredLanguage)

        let japanese = AppTargetLanguageResolver.resolve(
            explicitAppLanguage: nil,
            systemPreferredLanguages: ["ja-JP", "en-US"],
            bundlePreferredLocalizations: ["en"]
        )
        XCTAssertEqual(japanese.language, .japanese)
        XCTAssertEqual(japanese.source, .systemPreferredLanguage)
    }

    func testSystemFollowFallsBackToBundleWhenFirstSystemLanguageIsUnsupported() {
        // Swedish ("sv") is not among Apple Translation's 21 supported languages.
        let resolution = AppTargetLanguageResolver.resolve(
            explicitAppLanguage: nil,
            systemPreferredLanguages: ["sv-SE", "de-DE"],
            bundlePreferredLocalizations: ["Base", "de"]
        )

        XCTAssertEqual(resolution.language, .german)
        XCTAssertEqual(resolution.source, .bundleLocalization)
    }

    func testEmptyInputsFallBackToEnglish() {
        let resolution = AppTargetLanguageResolver.resolve(
            explicitAppLanguage: "   ",
            systemPreferredLanguages: ["", "und"],
            bundlePreferredLocalizations: ["Base"]
        )

        XCTAssertEqual(resolution.language, .english)
        XCTAssertEqual(resolution.source, .fallbackDefault)
    }

    func testAppleSupportedLanguageCatalogMatchesMeasuredTwentyOneLanguages() {
        XCTAssertEqual(TranslationLanguage.appleSupportedLanguages.count, 21)
        let expectedIdentifiers = [
            "ar-AE", "de", "en", "en-GB", "es", "fr", "hi", "id", "it", "ja",
            "ko", "nl", "pl", "pt", "ru", "th", "tr", "uk", "vi", "zh", "zh-TW",
        ]
        for identifier in expectedIdentifiers {
            let parsed = TranslationLanguage(identifier: identifier)
            XCTAssertNotNil(parsed, "Failed to parse \(identifier)")
            XCTAssertTrue(
                parsed?.isSupportedByAppleTranslation == true,
                "Expected \(identifier) to be supported by Apple Translation"
            )
        }
        XCTAssertFalse(TranslationLanguage(identifier: "sv-SE")!.isSupportedByAppleTranslation)
    }

    func testChineseAndEnglishSameLanguageComparison() {
        XCTAssertTrue(TranslationLanguage.chineseSimplified.isSameLanguage(as: .chineseTraditional))
        XCTAssertFalse(
            TranslationLanguage.chineseSimplified.isSameLanguage(
                as: .chineseTraditional,
                treatChineseScriptsAsSame: false
            )
        )
        XCTAssertTrue(TranslationLanguage.english.isSameLanguage(as: .englishUK))
        XCTAssertFalse(TranslationLanguage.german.isSameLanguage(as: .english))
    }

    func testExtractExplicitAppLanguageSkipsBlankAndPlaceholders() {
        XCTAssertNil(AppTargetLanguageResolver.extractExplicitAppLanguage(fromAppleLanguages: nil))
        XCTAssertNil(AppTargetLanguageResolver.extractExplicitAppLanguage(fromAppleLanguages: ["", "system", "Base"]))
        XCTAssertEqual(
            AppTargetLanguageResolver.extractExplicitAppLanguage(fromAppleLanguages: ["zh-Hans-CN", "en"]),
            "zh-Hans-CN"
        )
    }

    func testExplicitChineseScriptSubtagWinsOverRegionCodeAndStripsLocaleExtensions() {
        // BCP-47: explicit Hans script must not be overridden by TW/HK/MO region.
        XCTAssertEqual(TranslationLanguage(identifier: "zh-Hans-TW"), .chineseSimplified)
        XCTAssertEqual(TranslationLanguage(identifier: "zh-Hans-HK"), .chineseSimplified)
        XCTAssertEqual(TranslationLanguage(identifier: "zh-Hans-MO"), .chineseSimplified)
        XCTAssertEqual(TranslationLanguage(identifier: "zh-Hans-TW@calendar=roc"), .chineseSimplified)

        // Explicit Hant script must not be overridden by CN/SG region.
        XCTAssertEqual(TranslationLanguage(identifier: "zh-Hant-CN"), .chineseTraditional)
        XCTAssertEqual(TranslationLanguage(identifier: "zh-Hant-SG"), .chineseTraditional)
        XCTAssertEqual(TranslationLanguage(identifier: "zh-TW"), .chineseTraditional)

        // Locale extensions on non-Chinese tags are stripped cleanly.
        XCTAssertEqual(TranslationLanguage(identifier: "en@calendar=gregorian"), .english)
        XCTAssertEqual(TranslationLanguage(identifier: "en-GB@currency=GBP"), .englishUK)

        let resolved = AppTargetLanguageResolver.resolve(
            explicitAppLanguage: nil,
            systemPreferredLanguages: ["zh-Hans-TW", "en-US"],
            bundlePreferredLocalizations: ["en"]
        )
        XCTAssertEqual(resolved.language, .chineseSimplified)
        XCTAssertEqual(resolved.source, .systemPreferredLanguage)
    }
}
