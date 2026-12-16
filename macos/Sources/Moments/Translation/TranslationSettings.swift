import Foundation
import MomentsCore
import Observation

extension Notification.Name {
    /// Posted on the default `NotificationCenter` whenever the automatic
    /// translation toggle changes in the app's active `TranslationSettings.store`.
    static let translationSettingsDidChange = Notification.Name("moments.translation.settingsDidChange")
}

/// Which engine handles automatic cross-language translation when
/// `TranslationSettings.isAutoTranslateEnabled` is on.
///
/// Persisted under `TranslationSettings.defaultEngineKey`
/// (`"moments.translation.defaultEngine"`) with raw values `"apple"` (default)
/// and `"cloudAI"`. Whenever cloud AI is not configured, effective routing
/// always falls back safely to `.apple`.
enum TranslationDefaultEngine: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case apple = "apple"
    case cloudAI = "cloudAI"

    var id: String { rawValue }
}

/// Persisted setting for automatic on-device translation in the Language
/// settings section of both the Mac and iPhone apps.
///
/// Product rules (2026-12-15 / 12-16 decisions):
/// - Defaults to `true` (on) when the person has not explicitly turned it off.
/// - Default engine defaults to `.apple` (`"apple"`); `.cloudAI` (`"cloudAI"`)
///   uses the configured cloud AI service and falls back to `.apple` when AI
///   is not configured.
/// - Completely decoupled from `AISettings.enabled` (`moments.ai.enabled`):
///   turning off AI organizing never turns off on-device Apple translation,
///   and vice versa.
enum TranslationSettings {
    /// Single Language-section toggle key (`Bool`, defaults to `true`).
    static let autoTranslateEnabledKey = "moments.translation.autoTranslateEnabled"

    /// Default translation engine key (`String`, `"apple"` or `"cloudAI"`,
    /// defaults to `"apple"`).
    static let defaultEngineKey = "moments.translation.defaultEngine"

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

    /// Stored default translation engine (`"apple"` or `"cloudAI"`).
    /// Defaults to `.apple` when unset or unrecognized.
    static func defaultEngine(in defaults: UserDefaults = store) -> TranslationDefaultEngine {
        guard let raw = defaults.string(forKey: defaultEngineKey),
              let parsed = TranslationDefaultEngine(rawValue: raw)
        else {
            return .apple
        }
        return parsed
    }

    /// Persists the default translation engine and notifies active coordinators
    /// when modifying the shared `store`.
    static func setDefaultEngine(_ engine: TranslationDefaultEngine, in defaults: UserDefaults = store) {
        defaults.set(engine.rawValue, forKey: defaultEngineKey)
        if defaults === store {
            NotificationCenter.default.post(name: .translationSettingsDidChange, object: nil)
        }
    }

    /// Whether a cloud AI model is currently configured and enabled for
    /// translation. Reuses `CloudAITranslationEngine.resolveEndpoint` so there
    /// is one source of truth across Mac and iPhone.
    static func isCloudAIConfigured(
        settings: AISettings = .loadSynced(),
        apiKey: (CloudProvider) -> String? = AIKeychain.key(for:)
    ) -> Bool {
        if case .success = CloudAITranslationEngine.resolveEndpoint(settings: settings, apiKey: apiKey) {
            return true
        }
        return false
    }

    /// Effective default engine after checking whether cloud AI is configured.
    /// Always falls back to `.apple` when cloud AI is not configured.
    static func effectiveDefaultEngine(
        stored: TranslationDefaultEngine,
        isCloudAIConfigured: Bool
    ) -> TranslationDefaultEngine {
        if stored == .cloudAI && isCloudAIConfigured {
            return .cloudAI
        }
        return .apple
    }

    /// Effective default engine read from `defaults` after checking whether
    /// cloud AI is configured. Always falls back to `.apple` when cloud AI is
    /// not configured.
    static func effectiveDefaultEngine(
        in defaults: UserDefaults = store,
        isCloudAIConfigured: Bool
    ) -> TranslationDefaultEngine {
        effectiveDefaultEngine(
            stored: defaultEngine(in: defaults),
            isCloudAIConfigured: isCloudAIConfigured
        )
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
    @ObservationIgnored private let cloudAIConfiguredProvider: () -> Bool
    @ObservationIgnored private var isReloading = false

    var isAutoTranslateEnabled: Bool {
        didSet {
            guard !isReloading, oldValue != isAutoTranslateEnabled else { return }
            TranslationSettings.setAutoTranslateEnabled(isAutoTranslateEnabled, in: defaults)
        }
    }

    /// Persisted preference read from `defaults` (`"apple"` or `"cloudAI"`).
    /// `reload()` updates only this display mirror and never writes back to
    /// `defaults`, so a temporarily unconfigured AI state never overwrites a
    /// user's saved `"cloudAI"` choice.
    private(set) var storedDefaultEngine: TranslationDefaultEngine

    /// Whether a cloud AI model is currently configured and available for
    /// selection as the default engine.
    private(set) var isCloudAIConfigured: Bool

    /// Effective engine shown as selected in Settings (`.apple` whenever cloud
    /// AI is not configured; automatically recovers to `.cloudAI` once AI is
    /// configured again if `"cloudAI"` remained stored).
    var effectiveDefaultEngine: TranslationDefaultEngine {
        TranslationSettings.effectiveDefaultEngine(
            stored: storedDefaultEngine,
            isCloudAIConfigured: isCloudAIConfigured
        )
    }

    /// Selected default translation engine for Settings controls.
    /// Setting this persists ONLY explicit user changes and ignores attempts
    /// to pick `.cloudAI` while cloud AI is unconfigured (without overwriting
    /// a previously stored `"cloudAI"` preference).
    var defaultEngine: TranslationDefaultEngine {
        get { effectiveDefaultEngine }
        set {
            guard !(newValue == .cloudAI && !isCloudAIConfigured) else { return }
            guard newValue != storedDefaultEngine else { return }
            storedDefaultEngine = newValue
            TranslationSettings.setDefaultEngine(newValue, in: defaults)
        }
    }

    init(
        defaults: UserDefaults = TranslationSettings.store,
        cloudAIConfiguredProvider: @escaping () -> Bool = { TranslationSettings.isCloudAIConfigured() }
    ) {
        self.defaults = defaults
        self.cloudAIConfiguredProvider = cloudAIConfiguredProvider
        self.isCloudAIConfigured = cloudAIConfiguredProvider()
        self.isAutoTranslateEnabled = TranslationSettings.isAutoTranslateEnabled(in: defaults)
        self.storedDefaultEngine = TranslationSettings.defaultEngine(in: defaults)
    }

    /// Re-reads the underlying defaults and AI configuration state in case
    /// another view, Settings tab, or test updated them. Never writes back to
    /// `defaults`.
    func reload() {
        isReloading = true
        defer { isReloading = false }

        let configured = cloudAIConfiguredProvider()
        if configured != isCloudAIConfigured {
            isCloudAIConfigured = configured
        }
        let storedEnabled = TranslationSettings.isAutoTranslateEnabled(in: defaults)
        if storedEnabled != isAutoTranslateEnabled {
            isAutoTranslateEnabled = storedEnabled
        }
        let storedEngine = TranslationSettings.defaultEngine(in: defaults)
        if storedEngine != storedDefaultEngine {
            storedDefaultEngine = storedEngine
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
