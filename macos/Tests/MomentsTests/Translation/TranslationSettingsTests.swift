import XCTest
import MomentsCore
@testable import Moments

final class TranslationSettingsTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "com.moments.tests.translation-settings.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testAutoTranslateDefaultsToTrue() {
        XCTAssertTrue(TranslationSettings.isAutoTranslateEnabled(in: defaults))
    }

    func testAutoTranslatePersistsToggle() {
        TranslationSettings.setAutoTranslateEnabled(false, in: defaults)
        XCTAssertFalse(TranslationSettings.isAutoTranslateEnabled(in: defaults))

        TranslationSettings.setAutoTranslateEnabled(true, in: defaults)
        XCTAssertTrue(TranslationSettings.isAutoTranslateEnabled(in: defaults))
    }

    func testAutoTranslateIsDecoupledFromAISettingsEnabled() {
        // Turning AI organizing off must NOT turn off automatic translation.
        defaults.set(false, forKey: AISettings.enabledKey)
        XCTAssertTrue(TranslationSettings.isAutoTranslateEnabled(in: defaults))

        // Turning automatic translation off must NOT alter AISettings.enabled.
        defaults.set(true, forKey: AISettings.enabledKey)
        TranslationSettings.setAutoTranslateEnabled(false, in: defaults)
        XCTAssertTrue(defaults.bool(forKey: AISettings.enabledKey))
        XCTAssertFalse(TranslationSettings.isAutoTranslateEnabled(in: defaults))
    }

    @MainActor
    func testSettingsModelSyncsWithDefaults() {
        let model = TranslationSettingsModel(
            defaults: defaults,
            cloudAIConfiguredProvider: { false }
        )
        XCTAssertTrue(model.isAutoTranslateEnabled)

        model.isAutoTranslateEnabled = false
        XCTAssertFalse(TranslationSettings.isAutoTranslateEnabled(in: defaults))

        TranslationSettings.setAutoTranslateEnabled(true, in: defaults)
        model.reload()
        XCTAssertTrue(model.isAutoTranslateEnabled)
    }

    func testViewerTargetLanguagePrefersExplicitThenFourthSystemThenBundle() {
        // Explicit app language always wins.
        XCTAssertEqual(
            TranslationSettings.resolveViewerTargetLanguage(
                explicitAppLanguage: "de-DE",
                systemPreferredLanguages: ["fr-FR"],
                bundlePreferredLocalizations: ["zh-Hans"]
            ),
            .german
        )

        // Following system with a 4th supported language (French) prefers French.
        XCTAssertEqual(
            TranslationSettings.resolveViewerTargetLanguage(
                explicitAppLanguage: nil,
                systemPreferredLanguages: ["fr-FR", "en-US"],
                bundlePreferredLocalizations: ["en"]
            ),
            .french
        )

        // Unsupported 4th language falls back to bundle localization.
        XCTAssertEqual(
            TranslationSettings.resolveViewerTargetLanguage(
                explicitAppLanguage: nil,
                systemPreferredLanguages: ["sv-SE"],
                bundlePreferredLocalizations: ["zh-Hans"]
            ),
            .chineseSimplified
        )

        // Custom test UserDefaults suite reads its own AppleLanguages override.
        defaults.set(["de"], forKey: "AppleLanguages")
        XCTAssertEqual(
            TranslationSettings.resolveViewerTargetLanguage(
                defaults: defaults,
                systemPreferredLanguages: ["fr-FR"]
            ),
            .german
        )
    }
}
