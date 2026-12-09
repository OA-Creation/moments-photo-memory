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

/// Pure presentation rules for iPhone status notices, derived strictly from
/// `SyncStatusFacts`.
public enum StatusNoticePresentation {
    /// Where a status notice sits: floating over every page (C6 offline), or
    /// inline below the Chapters title so it scrolls with the list (C7 syncing,
    /// C11 update needed).
    public enum NoticePlacement: Equatable, Sendable {
        case floating
        case inline
    }

    /// Every notice shown for `facts`, in `PhoneStatusRule` order. While
    /// `sharing == .joining`, `.syncing` stays visible alongside the joining
    /// banner (joining above, syncing below).
    public static func visibleNotices(for facts: SyncStatusFacts) -> [StatusNotice] {
        PhoneStatusRule.notices(facts)
    }

    /// Where `notice` is placed according to the approved mock-ups.
    public static func placement(for notice: StatusNotice) -> NoticePlacement {
        switch notice {
        case .offline: .floating
        case .updateNeeded, .syncing: .inline
        }
    }

    /// Notices that float over every page (`StatusLayer`: C6 offline).
    public static func floatingNotices(for facts: SyncStatusFacts) -> [StatusNotice] {
        visibleNotices(for: facts).filter { (notice: StatusNotice) -> Bool in
            placement(for: notice) == .floating
        }
    }

    /// Notices embedded at the top of the Chapters list (`StatusNoticeStack`:
    /// C7 syncing, C11 update needed) so they scroll with the chapter cards.
    public static func inlineNotices(for facts: SyncStatusFacts) -> [StatusNotice] {
        visibleNotices(for: facts).filter { (notice: StatusNotice) -> Bool in
            placement(for: notice) == .inline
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
