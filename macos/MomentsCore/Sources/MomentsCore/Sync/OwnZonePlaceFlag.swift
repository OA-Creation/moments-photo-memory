// high-risk: sharing: turns the own zone's say over where a photo is on or off
import Foundation

/// Whether the person's own zone decides where their photo is
/// (``SyncCoordinator/join(shared:own:enabled:)``). Off, the shared zone and
/// the own zone each go by themselves again; nothing stored differs.
///
/// Pass `-MomentsOwnZonePlace YES` / `-MomentsOwnZonePlace NO` as a launch
/// argument (or set ``defaultsKey`` in `UserDefaults`) to override
/// ``defaultEnabled``, the one place to turn it off for everyone.
public enum OwnZonePlaceFlag {
    public static let defaultsKey = "MomentsOwnZonePlace"
    public static let defaultEnabled = true

    public static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: defaultsKey) == nil ? defaultEnabled : defaults.bool(forKey: defaultsKey)
    }
}
