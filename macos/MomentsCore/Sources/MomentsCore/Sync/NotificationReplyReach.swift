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
        /// Shared, with these chapters.
        case chapters(Set<String>)
    }

    /// For a memory or a comment, by the photo it is under. A photo of the
    /// other person's is here only because it is shared; one's own photo is
    /// shared while it is in a shared chapter.
    public static func reaches(share: Share, isOwnPhoto: Bool, chapterID: String?) -> Bool {
        switch share {
        case .unknown: true
        case .ended: false
        // No chapters yet: the zone has not been read since the launch.
        case .chapters(let ids): !isOwnPhoto || ids.isEmpty || chapterID.map(ids.contains) == true
        }
    }

    /// For a daily photo: the two people's stream lives in the share, a
    /// friend circle in a zone of its own.
    public static func reaches(share: Share, isCouple: Bool, knowsCircle: Bool) -> Bool {
        isCouple ? share != .ended : knowsCircle
    }
}
