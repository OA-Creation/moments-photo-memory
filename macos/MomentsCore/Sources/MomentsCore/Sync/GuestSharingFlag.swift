// high-risk: sharing: turns sharing with more people on or off
import Foundation

/// Whether the person may start sharing with more people than the one in
/// `moments-shared`. Off, nothing new is started; a guest zone that exists is
/// still listed, still syncs and can still be stopped.
public enum GuestSharingFlag {
    public static let defaultsKey = "MomentsGuestSharing"
    public static let defaultEnabled = false

    /// Parts without which a guest's things could reach somebody else. Each
    /// PR takes its own out; while one is left, the flag cannot go on.
    /// `aiAndExports`: books, films and requests to an AI read the library
    /// itself, where a guest's voice memories and place names now are.
    public enum Part: Sendable { case phoneWriter, aiAndExports }
    public static let unfinished: [Part] = [.phoneWriter, .aiAndExports]

    /// A development build may turn it on early (`-MomentsGuestSharing YES`);
    /// a released app never can.
    public static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        #if DEBUG
        return isEnabled(in: defaults, unfinished: [])
        #else
        return isEnabled(in: defaults, unfinished: unfinished)
        #endif
    }

    static func isEnabled(in defaults: UserDefaults, unfinished: [Part]) -> Bool {
        guard unfinished.isEmpty else { return false }
        return defaults.object(forKey: defaultsKey) == nil ? defaultEnabled : defaults.bool(forKey: defaultsKey)
    }
}
