import Foundation

/// A lightweight description of one memory on a photo, for working out which
/// memory or reply a notification points at without touching SwiftData.
public struct CommentsMemoryInfo: Equatable, Sendable {
    public let memoryID: String
    public let isOwn: Bool
    public let text: String

    public init(memoryID: String, isOwn: Bool, text: String) {
        self.memoryID = memoryID
        self.isOwn = isOwn
        self.text = text
    }
}

/// A lightweight description of one comment under a memory, for pure thread,
/// arrival and delete rules that run on Linux as well as iPhone.
public struct CommentsEntryInfo: Equatable, Sendable {
    public let id: String
    public let memoryID: String
    public let parentCommentID: String?
    public let isOwn: Bool
    public let createdAt: Date

    public init(
        id: String,
        memoryID: String,
        parentCommentID: String?,
        isOwn: Bool,
        createdAt: Date
    ) {
        self.id = id
        self.memoryID = memoryID
        self.parentCommentID = parentCommentID
        self.isOwn = isOwn
        self.createdAt = createdAt
    }
}

/// Which memory or comment a reply composer is writing under.
public struct CommentsComposerTarget: Equatable, Hashable, Sendable {
    public let memoryID: String
    /// Nil for a top-level comment under the memory; a comment ID when
    /// replying to a comment in a thread.
    public let parentCommentID: String?

    public init(memoryID: String, parentCommentID: String? = nil) {
        self.memoryID = memoryID
        self.parentCommentID = parentCommentID
    }
}

/// Which item carries the small dot showing what the partner newly wrote when
/// the person arrives from a notification (mock-up B6).
public enum CommentsNewHighlight: Equatable, Hashable, Sendable {
    case none
    case memory(String)
    case comment(String)
}

/// What a notification link to a memory asks the comments UI to show and focus
/// when the photo opens (mock-up B6).
public struct CommentsNotificationArrival: Equatable, Sendable {
    /// The memory the notification points to.
    public let memoryID: String
    /// The entry the partner newly wrote, marked with the small dot beside
    /// their name.
    public let highlight: CommentsNewHighlight
    /// The composer opened and focused right away so the person can type
    /// without an extra tap.
    public let composerTarget: CommentsComposerTarget

    public init(
        memoryID: String,
        highlight: CommentsNewHighlight,
        composerTarget: CommentsComposerTarget
    ) {
        self.memoryID = memoryID
        self.highlight = highlight
        self.composerTarget = composerTarget
    }
}

/// Pure rules for comments under a photo's memories: arrival from a
/// notification, composer target matching, sending validation, and delete
/// warnings.
public enum CommentsRule {
    /// Works out what to highlight and focus when a photo opens from a
    /// notification about `openedMemoryID`. Returns nil when the photo was not
    /// opened from a memory link or the memory is not on this photo.
    public static func notificationArrival(
        openedMemoryID: String?,
        memories: [CommentsMemoryInfo],
        commentsByMemory: [String: [CommentsEntryInfo]]
    ) -> CommentsNotificationArrival? {
        guard let openedMemoryID, !openedMemoryID.isEmpty,
              let memory = memories.first(where: { (entry: CommentsMemoryInfo) -> Bool in
                  entry.memoryID == openedMemoryID
              }) else {
            return nil
        }

        let entries: [CommentsEntryInfo] = commentsByMemory[openedMemoryID] ?? []
        let latestPartnerComment: CommentsEntryInfo? = entries
            .filter { (entry: CommentsEntryInfo) -> Bool in !entry.isOwn }
            .max { (lhs: CommentsEntryInfo, rhs: CommentsEntryInfo) -> Bool in
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
                return lhs.id < rhs.id
            }

        if memory.isOwn {
            // Arriving on this person's own memory from a partner notification
            // means the partner commented or replied under it.
            if let partnerComment = latestPartnerComment {
                return CommentsNotificationArrival(
                    memoryID: openedMemoryID,
                    highlight: .comment(partnerComment.id),
                    composerTarget: CommentsComposerTarget(
                        memoryID: openedMemoryID,
                        parentCommentID: partnerComment.id
                    )
                )
            }
            return CommentsNotificationArrival(
                memoryID: openedMemoryID,
                highlight: .none,
                composerTarget: CommentsComposerTarget(memoryID: openedMemoryID, parentCommentID: nil)
            )
        }

        // Arriving on the partner's memory: if the partner also left a newer
        // reply under it, highlight that reply; otherwise highlight the memory
        // itself (mock-up B6) and focus a reply directly under the memory.
        if let partnerComment = latestPartnerComment {
            return CommentsNotificationArrival(
                memoryID: openedMemoryID,
                highlight: .comment(partnerComment.id),
                composerTarget: CommentsComposerTarget(
                    memoryID: openedMemoryID,
                    parentCommentID: partnerComment.id
                )
            )
        }
        return CommentsNotificationArrival(
            memoryID: openedMemoryID,
            highlight: .memory(openedMemoryID),
            composerTarget: CommentsComposerTarget(memoryID: openedMemoryID, parentCommentID: nil)
        )
    }

    /// Trims surrounding whitespace and newlines; returns nil when nothing
    /// readable was typed.
    public static func normalizedText(_ raw: String) -> String? {
        let trimmed: String = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Whether the send button should be enabled for `raw`.
    public static func canSend(_ raw: String) -> Bool {
        normalizedText(raw) != nil
    }

    /// Whether `target` belongs to a thread whose root is `rootID` and whose
    /// replies have IDs `replyIDs`. Used to keep an inline reply composer
    /// directly under the thread being answered.
    public static func targetBelongsToThread(
        _ target: CommentsComposerTarget?,
        memoryID: String,
        rootID: String,
        replyIDs: [String]
    ) -> Bool {
        guard let target, target.memoryID == memoryID, let parentID = target.parentCommentID else {
            return false
        }
        return parentID == rootID || replyIDs.contains(parentID)
    }

    /// Whether deleting `commentID` leaves at least one reply from the partner
    /// behind, so the confirmation explains that their replies stay.
    public static func partnerRepliesStayAfterDeleting(
        commentID: String,
        in entries: [CommentsEntryInfo]
    ) -> Bool {
        entries.contains { (entry: CommentsEntryInfo) -> Bool in
            entry.parentCommentID == commentID && !entry.isOwn
        }
    }

    /// Memories that carry visible words, in their existing order.
    public static func writtenMemories(_ memories: [CommentsMemoryInfo]) -> [CommentsMemoryInfo] {
        memories.filter { (memory: CommentsMemoryInfo) -> Bool in
            normalizedText(memory.text) != nil
        }
    }
}
