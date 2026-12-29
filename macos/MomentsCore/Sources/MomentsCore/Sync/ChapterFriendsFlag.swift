// high-risk: sharing: off-by-default switch for chapters shared with friends
import Foundation

public enum ChapterFriendsFlag {
    public static let defaultsKey = "MomentsChapterFriends"
    public static let launchArgumentKey = "-\(defaultsKey)"
    public static let defaultEnabled = false

    #if DEBUG
    @TaskLocal public static var testOverride: Bool?
    #endif

    public static var isEnabled: Bool {
        #if DEBUG
        if let testOverride { return testOverride }
        #endif
        return isEnabled(in: .standard, launchArguments: ProcessInfo.processInfo.arguments)
    }

    public static func isEnabled(in defaults: UserDefaults) -> Bool {
        guard let raw = defaults.object(forKey: defaultsKey) else { return defaultEnabled }
        if let string = raw as? String, let parsed = parseBooleanLiteral(string) { return parsed }
        return defaults.bool(forKey: defaultsKey)
    }

    public static func isEnabled(in defaults: UserDefaults, launchArguments: [String]) -> Bool {
        launchArgumentOverride(in: launchArguments) ?? isEnabled(in: defaults)
    }

    public static func launchArgumentOverride(in launchArguments: [String]) -> Bool? {
        for index in launchArguments.indices.dropLast().reversed() where launchArguments[index] == launchArgumentKey {
            if let parsed = parseBooleanLiteral(launchArguments[index + 1]) { return parsed }
        }
        return nil
    }

    public static func setEnabled(_ enabled: Bool?, in defaults: UserDefaults = .standard) {
        if let enabled {
            defaults.set(enabled, forKey: defaultsKey)
        } else {
            defaults.removeObject(forKey: defaultsKey)
        }
    }

    private static func parseBooleanLiteral(_ raw: String) -> Bool? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "yes", "true", "1", "on": return true
        case "no", "false", "0", "off": return false
        default: return nil
        }
    }
}
