import BackgroundTasks
import Foundation

/// The background refresh the iPhone books with the system: a fallback for
/// iCloud's pushes, which the system may hold back (low power, many
/// pushes), so what the other person wrote still comes in and is notified
/// while the app is not open. The system decides when it runs; this only
/// says "not before".
enum PhoneBackground {
    /// Listed in `BGTaskSchedulerPermittedIdentifiers` (`MomentsPhone-Info.plist`).
    static var refreshIdentifier: String {
        (Bundle.main.bundleIdentifier ?? "com.momentsphotomemory.Moments") + ".refresh"
    }

    /// The earliest the next refresh may run.
    static let refreshEvery: TimeInterval = 15 * 60

    /// What one refresh may take: the system allows about 30 seconds.
    static let refreshBudget: Duration = .seconds(25)

    /// Books the next refresh, replacing one already booked.
    static func bookRefresh(now: Date = .now) {
        let request = BGAppRefreshTaskRequest(identifier: refreshIdentifier)
        request.earliestBeginDate = now.addingTimeInterval(refreshEvery)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            // The simulator never runs them; a device with Background App
            // Refresh turned off refuses too.
            MomentsLog.notice(.sharing, "phone-refresh-not-booked")
        }
    }
}
