// high-risk: sharing: feature flag gating daily circles invitation routing and multi-zone sync
import Foundation

/// Feature flag gating multi-person daily circles (`moments-circle-*` zones,
/// invitation routing, multi-zone sync slots, and send queue).
///
/// On by default (`defaultEnabled == true`). Pass `-MomentsDailyCircles NO` /
/// `-MomentsDailyCircles YES` as a launch argument (or set ``defaultsKey`` in
/// `UserDefaults`) to override ``defaultEnabled`` in either direction.
enum DailyCirclesFlag {
    /// `UserDefaults` key and launch-argument name (`-MomentsDailyCircles NO` kill switch).
    static let defaultsKey = "MomentsDailyCircles"

    /// Default state when no explicit `UserDefaults` override is present.
    static let defaultEnabled = true

    /// Whether daily circles are enabled in `UserDefaults.standard`.
    static var isEnabled: Bool {
        isEnabled(in: .standard)
    }

    /// Reads the flag from `defaults`, falling back to ``defaultEnabled`` when unset.
    static func isEnabled(in defaults: UserDefaults) -> Bool {
        guard defaults.object(forKey: defaultsKey) != nil else { return defaultEnabled }
        return defaults.bool(forKey: defaultsKey)
    }

    /// Updates the flag in `defaults`, or clears the override when `nil`.
    static func setEnabled(_ enabled: Bool?, in defaults: UserDefaults = .standard) {
        if let enabled {
            defaults.set(enabled, forKey: defaultsKey)
        } else {
            defaults.removeObject(forKey: defaultsKey)
        }
    }
}
