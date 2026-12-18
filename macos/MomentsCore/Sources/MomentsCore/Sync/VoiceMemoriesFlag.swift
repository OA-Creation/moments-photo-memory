// high-risk: sharing: feature flag gating V14 voice memories sync and audio asset transport
import Foundation

/// Feature flag gating V14 voice memories (`VoiceMemory` / `OwnVoiceMemory`
/// sync, on-demand audio fetch, and voice UI) across Mac, iPhone, and `MomentsCore`.
/// Pass `-MomentsVoiceMemories YES` / `-MomentsVoiceMemories NO` as a launch argument
/// (or set ``defaultsKey`` in `UserDefaults`) to override ``defaultEnabled``.
public enum VoiceMemoriesFlag {
    /// `UserDefaults` key and launch-argument name (`-MomentsVoiceMemories YES`).
    public static let defaultsKey = "MomentsVoiceMemories"
    public static let launchArgumentKey = "-\(defaultsKey)"
    public static let defaultEnabled = false

    public static var isEnabled: Bool {
        #if canImport(Darwin)
        return isEnabled(in: .standard)
        #else
        return isEnabled(in: .standard, launchArguments: ProcessInfo.processInfo.arguments)
        #endif
    }

    /// Reads the flag from `defaults`, falling back to ``defaultEnabled`` when unset.
    public static func isEnabled(in defaults: UserDefaults) -> Bool {
        guard let raw = defaults.object(forKey: defaultsKey) else { return defaultEnabled }
        if let string = raw as? String, let parsed = parseBooleanLiteral(string) {
            return parsed
        }
        return defaults.bool(forKey: defaultsKey)
    }

    /// Reads the flag with `launchArguments` taking precedence over `defaults`.
    public static func isEnabled(in defaults: UserDefaults, launchArguments: [String]) -> Bool {
        if let argOverride = launchArgumentOverride(in: launchArguments) {
            return argOverride
        }
        return isEnabled(in: defaults)
    }

    /// Parses `-MomentsVoiceMemories <YES|NO|1|0|true|false>` (last valid value wins).
    public static func launchArgumentOverride(in launchArguments: [String]) -> Bool? {
        var resolved: Bool?
        var index = 0
        while index < launchArguments.count {
            if launchArguments[index] == launchArgumentKey,
               index + 1 < launchArguments.count,
               let parsed = parseBooleanLiteral(launchArguments[index + 1]) {
                resolved = parsed
                index += 2
                continue
            }
            index += 1
        }
        return resolved
    }

    /// Updates the flag in `defaults`, or clears the override when `nil`.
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
