import Foundation

/// Whether imports bring screenshots in: the "Also import screenshots" box in
/// the folder picker and the Apple Photos import window. Off unless the
/// person ticks it (maple 2026-12-06): most screenshots are not memories, but
/// some, like a funny chat, are worth keeping. Remembered on this Mac; the
/// automatic adding of new Apple Photos photos follows it too.
///
/// A screenshot brought in this way is an ordinary photo: it is not marked
/// `isScreenshot`, so every page shows it, and it is noted as kept in
/// `ScreenImageRecordStore`, so the screen-image sweep never hides it. While
/// the box is ticked the sweep does not run at all. Screenshots imported
/// before and hidden stay as they are.
enum ScreenshotImportChoice {
    static let key = "moments.import.includesScreenshots"
    /// The first import's picker says once what the box is for.
    static let hintSeenKey = "moments.import.screenshotHintSeen"

    /// The app's own settings; under UI tests and unit tests a suite of
    /// their own, emptied at launch, so every run starts unticked and with
    /// the first-time line, and no tick stays behind on the Mac that ran it
    /// (a tick from one test run made another run, at the same time on the
    /// same Mac, import screenshots).
    nonisolated static let store: UserDefaults = {
        let process = ProcessInfo.processInfo
        let underTests: Bool = process.arguments.contains("-MomentsUITestStoreDirectory")
            || process.arguments.contains("-MomentsUITesting")
            || process.environment["XCTestConfigurationFilePath"] != nil
        // One per test process: two test runs at once on one Mac (the
        // parallel lane) share the app's settings, and one run's tick must
        // not reach the other.
        let name: String = "\(uiTestSuite).\(process.processIdentifier)"
        guard underTests, let suite = UserDefaults(suiteName: name) else { return .standard }
        suite.removePersistentDomain(forName: name)
        return suite
    }()

    static let uiTestSuite = "moments.uitest.screenshotChoice"

    nonisolated static func includesScreenshots(_ defaults: UserDefaults = store) -> Bool {
        defaults.bool(forKey: key)
    }

    nonisolated static func set(_ includes: Bool, _ defaults: UserDefaults = store) {
        defaults.set(includes, forKey: key)
    }

    nonisolated static func hintSeen(_ defaults: UserDefaults = store) -> Bool {
        defaults.bool(forKey: hintSeenKey)
    }

    nonisolated static func noteHintSeen(_ defaults: UserDefaults = store) {
        defaults.set(true, forKey: hintSeenKey)
    }

    /// Screenshots brought in on purpose: the sweep leaves them alone, even
    /// after the box is unticked again.
    nonisolated static func keep(_ ids: [String], decisions: any DecisionStore = TripAssignmentLocks.store) {
        guard !ids.isEmpty else { return }
        ScreenImageRecordStore.change(defaults: decisions) { $0.keep(ids) }
    }
}
