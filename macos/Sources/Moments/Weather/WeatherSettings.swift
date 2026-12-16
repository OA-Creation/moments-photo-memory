import Foundation
import MomentsCore

extension Notification.Name {
    /// Posted on the default `NotificationCenter` whenever the historical weather
    /// feature flag changes in `WeatherSettings.store`.
    static let weatherSettingsDidChange = Notification.Name("moments.weather.settingsDidChange")
}

/// Feature flag and persisted preference for historical weather lookups.
///
/// W1 rollout condition: defaults to `false` (OFF) until the follow-up PR adds
/// the Settings privacy explanation and user-facing off switch. When off, the
/// app makes zero WeatherKit network calls and hides the weather badge.
enum WeatherSettings {
    /// Shared preference key (`Bool`).
    static let enabledKey = "moments.weather.enabled"

    /// Off by default in W1 until Settings exposes the privacy note and toggle.
    static let defaultEnabled = false

    /// Isolated defaults suite under tests so tests never touch real preferences.
    static let store: UserDefaults = chosenStore()

    static func isEnabled(in defaults: UserDefaults = store) -> Bool {
        guard defaults.object(forKey: enabledKey) != nil else {
            return defaultEnabled
        }
        return defaults.bool(forKey: enabledKey)
    }

    static func setEnabled(_ enabled: Bool, in defaults: UserDefaults = store) {
        defaults.set(enabled, forKey: enabledKey)
        if defaults === store {
            NotificationCenter.default.post(name: .weatherSettingsDidChange, object: nil)
        }
    }

    private static func chosenStore() -> UserDefaults {
        #if DEBUG
        if TestDataIsolationGuard.isTestProcess, let suite = UserDefaults(suiteName: testSuiteName) {
            suite.removePersistentDomain(forName: testSuiteName)
            TestDataIsolationGuard.assertSafeUserDefaults(suite, suiteName: testSuiteName, purpose: "WeatherSettings")
            return suite
        }
        #endif
        TestDataIsolationGuard.assertSafeUserDefaults(.standard, purpose: "WeatherSettings")
        return .standard
    }

    #if DEBUG
    static let testSuiteName = "com.momentsphotomemory.Moments.ui-testing.weather"

    static func resetTestStore() {
        guard store !== UserDefaults.standard else { return }
        store.removePersistentDomain(forName: testSuiteName)
    }
    #endif
}
