// high-risk: sharing: whether what a notification was about is still there and still shared
import Foundation

/// Whether the words can still go where they were meant to. An answer
/// written while the photo was being taken out of the share must not look
/// sent; one that only cannot be checked right now is written down as ever,
/// since what leaves the device is decided by the sync rules anyway.
public enum NotificationReplyReach {
    /// What this device knows about sharing at the moment.
    public enum Share: Equatable, Sendable {
        /// Not read yet, or iCloud cannot be asked.
        case unknown
        /// Nothing is shared any more.
        case ended
        /// Shared, with these chapters. `isComplete` when the list can be
        /// relied on, also when it is empty: the person can take the last
        /// chapter out and stay connected.
        case chapters(Set<String>, isComplete: Bool)
    }

    /// For a memory or a comment, by the photo it is under. A photo of the
    /// other person's is here only because it is shared; one's own photo is
    /// shared while it is in a shared chapter.
    public static func reaches(share: Share, isOwnPhoto: Bool, chapterID: String?) -> Bool {
        switch share {
        case .unknown: true
        case .ended: false
        case .chapters(let ids, let isComplete):
            !isOwnPhoto || (ids.isEmpty && !isComplete) || chapterID.map(ids.contains) == true
        }
    }

    /// Whether something missing here is really gone. A new library is empty
    /// before its first read, so only a zone read to its end since the words
    /// were written can say so; until then they wait. A daily photo may be a
    /// friend circle's, which goes on when the two people's share ends.
    public static func missingIsGone(share: Share, target: NotificationReplyTarget, hasReadZone: Bool) -> Bool {
        switch share {
        case .unknown: false
        case .ended:
            if case .dailyMoment = target { hasReadZone } else { true }
        case .chapters: hasReadZone
        }
    }

    /// For a daily photo: the two people's stream lives in the share, a
    /// friend circle in a zone of its own.
    public static func reaches(share: Share, isCouple: Bool, knowsCircle: Bool) -> Bool {
        isCouple ? share != .ended : knowsCircle
    }
}
