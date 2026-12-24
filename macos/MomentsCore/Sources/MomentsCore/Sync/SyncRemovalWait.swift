// high-risk: sharing: when the person is told that removals from the share still wait
import Foundation

/// How long removals have been waiting to leave the zone the two people
/// share, for the Sharing page to say that the other person still has them.
/// Only watches the queue; what is sent, and when, does not depend on it.
///
/// The times are not saved. What was already queued when the app started has
/// waited since before that, so it counts as waiting long enough.
public struct SyncRemovalWait: Sendable {
    /// A removal that goes out sooner than this is not worth a word.
    public static let worthTelling: TimeInterval = 60

    private var since: [SyncRecordKey: Date] = [:]

    public init(queuedBefore pending: SyncPendingQueue = SyncPendingQueue()) {
        for key in Self.removals(in: pending) { since[key] = .distantPast }
    }

    /// Takes in the queue as it is now, and returns since when the oldest
    /// removal in it has been waiting; nil when none is. One sent or taken
    /// back (its trip shared again) is forgotten and would start over.
    public mutating func oldest(in pending: SyncPendingQueue, now: Date) -> Date? {
        var current: [SyncRecordKey: Date] = [:]
        for key in Self.removals(in: pending) { current[key] = since[key] ?? now }
        since = current
        return current.values.min()
    }

    /// Seconds until a removal waiting since `since` is worth telling, 0 once
    /// it is; nil when none waits. Never longer than the wait itself, so a
    /// clock set back does not keep it quiet for hours.
    public static func secondsLeft(since: Date?, now: Date) -> TimeInterval? {
        guard let since else { return nil }
        return min(worthTelling, max(0, worthTelling - now.timeIntervalSince(since)))
    }

    /// What a person can miss or still see on the other side: trips, photos
    /// and words. Not the tags, places and links that come and go with edits.
    private static func removals(in pending: SyncPendingQueue) -> [SyncRecordKey] {
        pending.keys(for: .delete).filter { (key: SyncRecordKey) -> Bool in
            switch key.type {
            case .trip, .mediaItem, .memory, .photoNote, .placeNote, .collectionMemory, .comment, .voiceMemory: return true
            default: return false
            }
        }
    }
}
