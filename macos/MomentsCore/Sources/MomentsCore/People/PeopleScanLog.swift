import Foundation

/// The system-log lines of the on-device face scan and grouping, so a log
/// can tell "still scanning" from "finished". Every value is a count, a
/// number of seconds or a fixed reason: there is no field for a name, an
/// id, a path, a place or a date.
public enum PeopleScanLogEvent: Equatable, Sendable {
    /// Why the scan or the grouping waits.
    public enum PauseReason: String, Sendable {
        case lowPowerMode = "low-power-mode"
        case hotMac = "hot-mac"
        /// Waiting, though neither of the above is on any more.
        case other
    }

    case scanStarted(pending: Int)
    case scanProgress(scanned: Int, total: Int, faces: Int, skipped: Int)
    case scanPaused(reason: PauseReason, scanned: Int, total: Int)
    case scanResumed(scanned: Int, total: Int)
    case scanFinished(scanned: Int, total: Int, faces: Int, skipped: Int, seconds: Int)
    case scanStopped(scanned: Int, total: Int)
    case groupingWaits(reason: PauseReason)
    case groupingStarted(faces: Int)
    case groupingFinished(faces: Int, groups: Int, shownGroups: Int, namedPeople: Int, seconds: Int)

    /// Why a scan that waits is waiting (see `FaceClustering.powerPauses`);
    /// Low Power Mode is named first.
    public static func pauseReason(lowPowerMode: Bool, hotMac: Bool) -> PauseReason {
        if lowPowerMode { return .lowPowerMode }
        if hotMac { return .hotMac }
        return .other
    }

    /// "people scan-progress scanned=200 total=4324 faces=57 skipped=3"
    public var line: String {
        switch self {
        case let .scanStarted(pending):
            return "people scan-started pending=\(pending)"
        case let .scanProgress(scanned, total, faces, skipped):
            return "people scan-progress scanned=\(scanned) total=\(total) faces=\(faces) skipped=\(skipped)"
        case let .scanPaused(reason, scanned, total):
            return "people scan-paused reason=\(reason.rawValue) scanned=\(scanned) total=\(total)"
        case let .scanResumed(scanned, total):
            return "people scan-resumed scanned=\(scanned) total=\(total)"
        case let .scanFinished(scanned, total, faces, skipped, seconds):
            return "people scan-finished scanned=\(scanned) total=\(total) faces=\(faces) skipped=\(skipped) seconds=\(seconds)"
        case let .scanStopped(scanned, total):
            return "people scan-stopped scanned=\(scanned) total=\(total)"
        case let .groupingWaits(reason):
            return "people grouping-waits reason=\(reason.rawValue)"
        case let .groupingStarted(faces):
            return "people grouping-started faces=\(faces)"
        case let .groupingFinished(faces, groups, shownGroups, namedPeople, seconds):
            return "people grouping-finished faces=\(faces) groups=\(groups) shown-groups=\(shownGroups) named-people=\(namedPeople) seconds=\(seconds)"
        }
    }
}

/// Lets a progress line through at most once per `photos` scanned photos or
/// `interval` seconds, whichever comes first, so a 50,000 photo scan writes
/// a few hundred lines, not one per photo.
public struct PeopleScanLogThrottle: Sendable {
    public let photos: Int
    public let interval: TimeInterval
    private var lastScanned: Int
    private var lastAt: Date

    public init(photos: Int = 200, interval: TimeInterval = 30, start: Date = Date()) {
        self.photos = max(1, photos)
        self.interval = interval
        lastScanned = 0
        lastAt = start
    }

    public mutating func shouldLog(scanned: Int, now: Date = Date()) -> Bool {
        guard scanned > lastScanned else { return false }
        guard scanned - lastScanned >= photos || now.timeIntervalSince(lastAt) >= interval else { return false }
        lastScanned = scanned
        lastAt = now
        return true
    }
}

extension PeopleFaceIndex {
    /// How many unnamed groups there are, and how many of them the row of
    /// faces shows (`row`'s rule), for the grouping's log line.
    public func unnamedGroupCounts(minimumGroupFaces: Int, minimumUnnamedPhotos: Int) -> (groups: Int, shown: Int) {
        let shown: Int = clusters.values.filter { (group: Group) -> Bool in
            Self.asks(group, minimumGroupFaces: minimumGroupFaces, minimumUnnamedPhotos: minimumUnnamedPhotos)
        }.count
        return (clusters.count, shown)
    }
}
