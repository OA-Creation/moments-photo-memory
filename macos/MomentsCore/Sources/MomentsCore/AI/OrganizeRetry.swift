import Foundation

/// What becomes of words a model couldn't organize (12-05 review, item 5):
/// they are kept, tried again when that can help, and the person is told
/// once for each reason. The rules only; the app keeps the waiting words.
public enum OrganizeRetry {
    public enum Plan: Equatable, Sendable {
        /// Comes right by itself (no network, no answer in time, too many
        /// requests, the service's own trouble): tried again after a pause.
        case later
        /// Only the person can put it right (a key, a balance, a model, an
        /// address, a region): the person is told, and the waiting words go
        /// once the setup works, or when a try now and then gets through
        /// (a top-up or a proxy changes nothing in Settings).
        case hold
        /// The model declined these words: told, and asked again only once
        /// the setup changes.
        case declined
    }

    public static func plan(for failure: AIFailure) -> Plan {
        if failure.kind == .refused { return .declined }
        return failure.fixesItself ? .later : .hold
    }

    /// Tries in a row that come to nothing, for failures that come right by
    /// themselves, before the person is told; the words then wait for the
    /// network to come back, the setup to work or the next launch.
    public static let triesBeforeTelling = 5

    /// Minimum cooldown before retrying a rolling subscription-plan period quota.
    public static let periodQuotaCooldown: TimeInterval = 5 * 60

    /// Seconds before trying again after `tries` such failures in a row:
    /// the wait the service asked for (an hour at most), otherwise one
    /// minute, five, thirty, then two hours (or starting at five minutes
    /// for a rolling plan period quota).
    public static func pause(after failure: AIFailure, tries: Int) -> Double {
        if let asked = failure.retryAfter {
            let floor: Double = failure.kind == .periodQuotaExhausted ? periodQuotaCooldown : 1
            return min(max(asked, floor), 3600)
        }
        let steps: [Double]
        if failure.kind == .periodQuotaExhausted {
            steps = [periodQuotaCooldown, 900, 1800, 7200]
        } else {
            steps = [60, 300, 1800, 7200]
        }
        return steps[min(max(tries, 1), steps.count) - 1]
    }

    /// Seconds before trying again while only the person can put it right,
    /// after `probes` such tries: ten minutes, thirty, an hour, then every
    /// six hours (owner, 2026-12-06).
    public static func probeDelay(after probes: Int) -> Double {
        let steps: [Double] = [10 * 60, 30 * 60, 3600]
        return probes < steps.count ? steps[max(probes, 0)] : 6 * 3600
    }
}

/// The last time words couldn't be organized, for Settings › AI: why and
/// when. The service's own words are left out: they can quote back what it
/// was sent.
public struct LastOrganizeFailure: Codable, Equatable, Sendable {
    public var failure: AIFailure
    public var at: Date

    public init(_ failure: AIFailure, at: Date) {
        self.failure = AIFailure(
            failure.kind,
            status: failure.status,
            networkCode: failure.networkCode,
            model: failure.model,
            waited: failure.waited
        )
        self.at = at
    }

    /// As kept in user defaults.
    public var stored: String {
        let data = (try? JSONEncoder().encode(self)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// Nil for nothing kept, or for words that are not one.
    public init?(stored: String?) {
        guard let stored, !stored.isEmpty,
              let read = try? JSONDecoder().decode(LastOrganizeFailure.self, from: Data(stored.utf8)) else { return nil }
        self = read
    }
}
