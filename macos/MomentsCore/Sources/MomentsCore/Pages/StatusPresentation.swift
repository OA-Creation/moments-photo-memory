import Foundation

/// Tracks the peak remaining count during a sync batch so a progress bar can
/// advance smoothly toward completion as `remaining` counts down.
public struct SyncProgressTracker: Equatable, Sendable {
    /// Minimum progress shown as soon as a batch is active, so the bar is
    /// visibly underway before the first count drops.
    public static let minimumVisibleFraction: Double = 0.12

    public private(set) var peak: Int = 0

    public init(peak: Int = 0) {
        self.peak = max(0, peak)
    }

    /// Updates the tracker with the current remaining item count and returns
    /// the progress fraction in `0...1`, or `nil` when nothing is syncing.
    @discardableResult
    public mutating func update(remaining: Int?) -> Double? {
        guard let remaining, remaining > 0 else {
            peak = 0
            return nil
        }
        peak = max(peak, remaining)
        return Self.fraction(remaining: remaining, peak: peak)
    }

    /// Computes the progress fraction in `0...1` for a given `remaining` count
    /// and the highest count (`peak`) seen in this batch.
    public static func fraction(remaining: Int, peak: Int) -> Double {
        if remaining <= 0 { return 1 }
        let total = max(peak, remaining)
        guard total > 0 else { return 0 }
        let completed = Double(total - remaining) / Double(total)
        return min(1, max(minimumVisibleFraction, completed))
    }
}

/// Pure presentation rules for the iPhone status overlay (`StatusLayer`) and
/// welcome states, derived strictly from `SyncStatusFacts`.
public enum StatusNoticePresentation {
    /// Notices shown in the top overlay for `facts`. While `sharing == .joining`,
    /// the Chapters page already shows `JoiningBanner`, so the duplicate
    /// `.syncing` bar is suppressed while `.updateNeeded` and `.offline` stay.
    public static func visibleNotices(for facts: SyncStatusFacts) -> [StatusNotice] {
        let notices = PhoneStatusRule.notices(facts)
        guard facts.sharing == .joining else { return notices }
        return notices.filter { (notice: StatusNotice) -> Bool in
            if case .syncing = notice { return false }
            return true
        }
    }

    /// The remaining item count if a `.syncing` notice is among `notices`.
    public static func syncingRemaining(in notices: [StatusNotice]) -> Int? {
        for notice in notices {
            if case .syncing(let remaining) = notice { return remaining }
        }
        return nil
    }

    /// The stable accessibility identifier for a notice.
    public static func identifier(for notice: StatusNotice) -> String {
        switch notice {
        case .updateNeeded: "status.updateNeeded"
        case .offline: "status.offline"
        case .syncing: "status.syncing"
        }
    }

    /// The SF Symbol name paired with a notice.
    public static func symbolName(for notice: StatusNotice) -> String {
        switch notice {
        case .updateNeeded: "arrow.up.circle"
        case .offline: "icloud.slash"
        case .syncing: "arrow.triangle.2.circlepath"
        }
    }
}

/// External destinations opened by iPhone welcome and status actions.
public enum PhoneExternalLinks {
    /// Opens the TestFlight app directly when installed.
    public static let testFlightURL = URL(string: "itms-beta://")!
    /// Fallback App Store page for TestFlight when the scheme is unavailable.
    public static let testFlightAppStoreURL = URL(string: "https://apps.apple.com/app/testflight/id899247664")!
}
