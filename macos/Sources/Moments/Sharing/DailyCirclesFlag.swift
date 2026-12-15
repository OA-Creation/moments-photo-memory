// high-risk: sharing: feature flag gating daily circles invitation routing and multi-zone sync
import Foundation

/// Feature flag gating multi-person daily circles (`moments-circle-*` zones,
/// invitation routing, multi-zone sync slots, and send queue).
///
/// Off by default in both Debug and Release builds until the full daily
/// circles pipeline and sharing-lab checks land. Pass `-MomentsDailyCircles YES`
/// as a launch argument (or set ``defaultsKey`` in `UserDefaults`) to turn it on.
enum DailyCirclesFlag {
    /// `UserDefaults` key and launch-argument name (`-MomentsDailyCircles YES`).
    static let defaultsKey = "MomentsDailyCircles"

    /// Whether daily circles are enabled in `UserDefaults.standard`.
    /// Defaults to `false`.
    static var isEnabled: Bool {
        isEnabled(in: .standard)
    }

    /// Reads the flag from `defaults`, returning `false` when unset.
    static func isEnabled(in defaults: UserDefaults) -> Bool {
        guard defaults.object(forKey: defaultsKey) != nil else { return false }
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
