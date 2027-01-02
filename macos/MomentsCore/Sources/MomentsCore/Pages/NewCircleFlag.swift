import Foundation

/// Whether the apps offer making a new small group. Off for now.
///
/// Groups that exist stay visible and usable either way: this only covers the
/// ways in. Pass `-MomentsNewCircle YES` as a launch argument to see them;
/// set ``defaultEnabled`` to `true` to bring them back for everyone.
public enum NewCircleFlag {
    public static let defaultsKey = "MomentsNewCircle"
    public static let defaultEnabled = false

    public static var isEnabled: Bool { isEnabled(in: .standard) }

    public static func isEnabled(in defaults: UserDefaults) -> Bool {
        guard defaults.object(forKey: defaultsKey) != nil else { return defaultEnabled }
        return defaults.bool(forKey: defaultsKey)
    }
}
