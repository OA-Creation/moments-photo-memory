// high-risk: sharing: feature flag gating 2-A sync storage and throughput optimizations
import Foundation

/// Feature flag gating 2-A sync storage, cold-shard LRU eviction, write-coalescing
/// and throughput optimizations across Mac, iPhone, and `MomentsCore` tests.
///
/// Pass `-MomentsSyncScale YES` / `-MomentsSyncScale NO` as a launch argument
/// (or set ``defaultsKey`` in `UserDefaults`) to override ``defaultEnabled``.
public enum SyncScaleFlag {
    /// `UserDefaults` key and launch-argument name (`-MomentsSyncScale NO` kill switch).
    public static let defaultsKey = "MomentsSyncScale"

    /// Default state when no explicit `UserDefaults` override is present.
    public static let defaultEnabled = true

    /// Whether 2-A sync scale optimizations are enabled in `UserDefaults.standard`.
    public static var isEnabled: Bool {
        isEnabled(in: .standard)
    }

    /// Reads the flag from `defaults`, falling back to ``defaultEnabled`` when unset.
    public static func isEnabled(in defaults: UserDefaults) -> Bool {
        guard defaults.object(forKey: defaultsKey) != nil else { return defaultEnabled }
        return defaults.bool(forKey: defaultsKey)
    }

    /// Updates the flag in `defaults`, or clears the override when `nil`.
    public static func setEnabled(_ enabled: Bool?, in defaults: UserDefaults = .standard) {
        if let enabled {
            defaults.set(enabled, forKey: defaultsKey)
        } else {
            defaults.removeObject(forKey: defaultsKey)
        }
    }
}
