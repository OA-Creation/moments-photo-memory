import Foundation

/// Tells a person tidying up in Apple Photos from Photos losing a large part
/// of the library at once, as when iCloud Photos is turned off and its photos
/// leave the Mac. The second must not send half the library to Recently
/// Deleted, where it is gone for good after 30 days.
public enum PhotosDeletionBurst {
    /// Both limits must be reached. A choice, not a measurement.
    public static let minimumCount = 50
    public static let minimumShare = 0.2
    /// Photos may report one loss in many small steps, so deletions of this
    /// long count together.
    public static let window: TimeInterval = 24 * 60 * 60

    /// - Parameters:
    ///   - removed: photos deleted in Photos within `window`, these included.
    ///   - library: the photos Moments had from Photos before them.
    public static func isUnusual(removed: Int, library: Int) -> Bool {
        guard library > 0, removed >= minimumCount else { return false }
        return Double(removed) >= Double(library) * minimumShare
    }

    /// Whether the unusual loss last seen at `lastSeen` is still going on.
    public static func continues(lastSeen: Date?, now: Date) -> Bool {
        guard let lastSeen else { return false }
        return abs(now.timeIntervalSince(lastSeen)) < window
    }
}
