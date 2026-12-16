import Foundation
import MomentsCore
import Observation

extension Notification.Name {
    /// Posted on the default `NotificationCenter` whenever the automatic
    /// translation toggle changes in the app's active `TranslationSettings.store`.
    static let translationSettingsDidChange = Notification.Name("moments.translation.settingsDidChange")
}

/// Persisted setting for automatic on-device translation in the Language
/// settings section of both the Mac and iPhone apps.
///
/// Product rules (2026-12-15 decisions):
/// - Defaults to `true` (on) when the person has not explicitly turned it off.
/// - Completely decoupled from `AISettings.enabled` (`moments.ai.enabled`):
///   turning off AI organizing never turns off on-device Apple translation,
///   and vice versa.
enum TranslationSettings {
    /// Single Language-section toggle key (`Bool`, defaults to `true`).
    static let autoTranslateEnabledKey = "moments.translation.autoTranslateEnabled"

    /// Where the setting is kept. Under UI tests this uses an isolated
    /// UserDefaults suite emptied at launch so tests never alter the real
    /// app's preference.
    static let store: UserDefaults = chosenStore()

    /// Whether automatic translation into the viewer's language is enabled.
    /// Defaults to `true` when no explicit value has been saved yet.
    static func isAutoTranslateEnabled(in defaults: UserDefaults = store) -> Bool {
        guard defaults.object(forKey: autoTranslateEnabledKey) != nil else {
            return true
        }
        return defaults.bool(forKey: autoTranslateEnabledKey)
    }

    /// Saves the automatic translation toggle and notifies active coordinators
    /// when modifying the shared `store`.
    static func setAutoTranslateEnabled(_ enabled: Bool, in defaults: UserDefaults = store) {
        defaults.set(enabled, forKey: autoTranslateEnabledKey)
        if defaults === store {
            NotificationCenter.default.post(name: .translationSettingsDidChange, object: nil)
        }
    }

    /// Resolves the viewer's target translation language for the running app.
    ///
    /// Follows `AppTargetLanguageResolver` (2026-12-15 decision D3):
    /// 1. Explicit per-app `AppleLanguages` override (Mac Settings › General ›
    ///    Language or iOS per-app Language in system Settings).
    /// 2. System preferred language when following the system and supported by
    ///    Apple Translation (including 4th languages such as French or
    ///    Traditional Chinese).
    /// 3. Active bundle localization, falling back to English.
    static func resolveViewerTargetLanguage(
        defaults: UserDefaults = .standard,
        bundle: Bundle = .main,
        systemPreferredLanguages: [String] = Locale.preferredLanguages
    ) -> TranslationLanguage {
        let explicitLanguages: [String]?
        if defaults !== UserDefaults.standard {
            explicitLanguages = defaults.stringArray(forKey: "AppleLanguages")
        } else if let bundleIdentifier = bundle.bundleIdentifier {
            explicitLanguages = defaults.persistentDomain(forName: bundleIdentifier)?["AppleLanguages"] as? [String]
        } else {
            explicitLanguages = nil
        }
        let explicit = AppTargetLanguageResolver.extractExplicitAppLanguage(fromAppleLanguages: explicitLanguages)
        return resolveViewerTargetLanguage(
            explicitAppLanguage: explicit,
            systemPreferredLanguages: systemPreferredLanguages,
            bundlePreferredLocalizations: bundle.preferredLocalizations
        )
    }

    /// Pure overload for deterministic resolution in unit tests.
    static func resolveViewerTargetLanguage(
        explicitAppLanguage: String?,
        systemPreferredLanguages: [String],
        bundlePreferredLocalizations: [String],
        supportedLanguages: Set<TranslationLanguage> = TranslationLanguage.appleSupportedLanguages
    ) -> TranslationLanguage {
        AppTargetLanguageResolver.resolveLanguage(
            explicitAppLanguage: explicitAppLanguage,
            systemPreferredLanguages: systemPreferredLanguages,
            bundlePreferredLocalizations: bundlePreferredLocalizations,
            supportedLanguages: supportedLanguages
        )
    }

    private static func chosenStore() -> UserDefaults {
        #if DEBUG
        if underUITests, let suite = UserDefaults(suiteName: testSuiteName) {
            suite.removePersistentDomain(forName: testSuiteName)
            TestDataIsolationGuard.assertSafeUserDefaults(suite, suiteName: testSuiteName, purpose: "TranslationSettings")
            return suite
        }
        #endif
        TestDataIsolationGuard.assertSafeUserDefaults(.standard, purpose: "TranslationSettings")
        return .standard
    }

    #if DEBUG
    static let underUITests = TestDataIsolationGuard.isTestProcess
    static let testSuiteName = "com.momentsphotomemory.Moments.ui-testing.translation"

    static func resetTestStore() {
        guard store !== UserDefaults.standard else { return }
        store.removePersistentDomain(forName: testSuiteName)
    }
    #endif
}

/// Observable holder around `TranslationSettings` for SwiftUI Language
/// sections on Mac and iPhone.
@MainActor
@Observable
final class TranslationSettingsModel {
    private let defaults: UserDefaults

    var isAutoTranslateEnabled: Bool {
        didSet {
            guard oldValue != isAutoTranslateEnabled else { return }
            TranslationSettings.setAutoTranslateEnabled(isAutoTranslateEnabled, in: defaults)
        }
    }

    init(defaults: UserDefaults = TranslationSettings.store) {
        self.defaults = defaults
        self.isAutoTranslateEnabled = TranslationSettings.isAutoTranslateEnabled(in: defaults)
    }

    /// Re-reads the underlying defaults in case another view or test updated it.
    func reload() {
        let stored = TranslationSettings.isAutoTranslateEnabled(in: defaults)
        if stored != isAutoTranslateEnabled {
            isAutoTranslateEnabled = stored
        }
    }
}

extension TranslationGlossary {
    /// Builds a protected-names glossary from the couple's own display names
    /// (`myName` / `partnerName`) plus any additional named people (for example
    /// `Person.name` entries known in the current photo or library context).
    static func fromAuthorNames(
        myName: String,
        partnerName: String,
        personNames: [String] = []
    ) -> TranslationGlossary {
        TranslationGlossary(
            personNames: personNames,
            nicknames: [myName, partnerName]
        )
    }
}
