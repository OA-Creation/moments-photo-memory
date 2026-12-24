/// The build number shown in Settings and written into diagnostics. A test
/// build keeps CFBundleVersion at 1, which keeps the updater off, so its
/// commit count comes from a key of its own (scripts/build_name.py).
public enum ShownBuildNumber {
    public static let testBuildKey = "MomentsTestBuildNumber"

    public static func from(_ info: [String: Any]?) -> String {
        (info?[testBuildKey] as? String) ?? (info?["CFBundleVersion"] as? String) ?? "0"
    }
}
