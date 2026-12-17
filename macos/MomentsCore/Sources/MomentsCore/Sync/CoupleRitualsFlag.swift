// high-risk: sharing: feature flag gating V13 couple rituals sync (stamps, milestones, time capsules, wishlist, blind-box)
import Foundation

/// Feature flag gating V13 couple rituals sync (`MemoryStamp`, `MilestoneDate`,
/// `TimeCapsule`, `WishlistPlace`, blind-box notifications, and
/// `moments.capsule.openedIDs`) across Mac, iPhone, and `MomentsCore` tests.
///
/// Pass `-MomentsCoupleRituals YES` / `-MomentsCoupleRituals NO` as a launch
/// argument (or set ``defaultsKey`` in `UserDefaults`) to override
/// ``defaultEnabled``.
public enum CoupleRitualsFlag {
    /// `UserDefaults` key and launch-argument name (`-MomentsCoupleRituals YES`).
    public static let defaultsKey = "MomentsCoupleRituals"

    /// Default state when no explicit `UserDefaults` override is present.
    /// Stays `false` until V13-5 lab verification completes.
    public static let defaultEnabled = false

    /// Whether V13 couple rituals sync is enabled in `UserDefaults.standard`.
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
