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

    /// The app's own settings; under UI tests a suite of their own, emptied
    /// at launch, so every run starts unticked and with the first-time line,
    /// and no tick stays behind on the Mac that ran it.
    ///
    /// Under unit tests a suite of this process's own, emptied at launch and
    /// removed when the process ends: a tick left by a run stopped mid-test,
    /// or set by another job's tests running at the same moment in the same
    /// account (two jobs share the owner's Mac), is never read (12-08: the
    /// launch catch-up tests found a screenshot counted on that Mac only).
    nonisolated static let store: UserDefaults = {
        let process = ProcessInfo.processInfo
        let arguments = process.arguments
        if arguments.contains("-MomentsUITestStoreDirectory") || arguments.contains("-MomentsUITesting") {
            guard let suite = UserDefaults(suiteName: uiTestSuite) else { return .standard }
            suite.removePersistentDomain(forName: uiTestSuite)
            return suite
        }
        guard process.environment["XCTestConfigurationFilePath"] != nil,
              let suite = UserDefaults(suiteName: unitTestSuite) else { return .standard }
        suite.removePersistentDomain(forName: unitTestSuite)
        atexit { UserDefaults.standard.removePersistentDomain(forName: ScreenshotImportChoice.unitTestSuite) }
        return suite
    }()

    static let uiTestSuite = "moments.uitest.screenshotChoice"
    nonisolated static let unitTestSuite = "moments.unittest.screenshotChoice.\(ProcessInfo.processInfo.processIdentifier)"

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
