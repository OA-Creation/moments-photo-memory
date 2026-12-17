import Foundation
import MomentsCore

extension Notification.Name {
    /// Posted on the default `NotificationCenter` whenever the historical weather
    /// feature flag changes in `WeatherSettings.store`.
    static let weatherSettingsDidChange = Notification.Name("moments.weather.settingsDidChange")
}

/// Per-device preference for historical weather lookups (never synced).
///
/// Defaults to `true` (ON) now that Mac and iPhone Settings show the privacy
/// note and off switch. Pass `-MomentsWeather NO` as a launch argument in
/// tests to disable lookups deterministically. When off, the app makes zero
/// WeatherKit network calls and hides the weather badge while keeping any
/// already-cached entries strictly on this device.
enum WeatherSettings {
    /// Shared per-device preference key (`Bool`).
    static let enabledKey = "moments.weather.enabled"

    /// Launch-argument kill switch for deterministic tests (e.g. `-MomentsWeather NO`).
    static let launchArgumentKey = "-MomentsWeather"

    /// On by default (maple 2026-12-15); can be turned off in Settings at any time.
    static let defaultEnabled = true

    /// Isolated defaults suite under tests so tests never touch real preferences.
    static let store: UserDefaults = chosenStore()

    /// Parses an explicit `-MomentsWeather YES|NO` launch override if present.
    static func launchOverride(
        in arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> Bool? {
        guard let index = arguments.lastIndex(of: launchArgumentKey),
              arguments.indices.contains(index + 1) else {
            return nil
        }
        switch arguments[index + 1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "no", "false", "0", "off":
            return false
        case "yes", "true", "1", "on":
            return true
        default:
            return nil
        }
    }

    static func isEnabled(
        in defaults: UserDefaults = store,
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> Bool {
        if let override = launchOverride(in: arguments), !override {
            return false
        }
        guard defaults.object(forKey: enabledKey) != nil else {
            return launchOverride(in: arguments) ?? defaultEnabled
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
