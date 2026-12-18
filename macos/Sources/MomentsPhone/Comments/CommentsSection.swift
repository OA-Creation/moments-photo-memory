import MomentsCore
import SwiftUI

/// Resolves notification deep-link arrivals for a photo's memories (mock-up B6)
/// so `WritingPage` can attach `CommentNewDot` and `MemoryCommentsBlock`
/// directly beneath each memory inside its single glass panel without
/// duplicating headers or memory text.
enum CommentsArrivalResolver {
    @MainActor
    static func resolvedOpenedMemoryID(
        photoID: String,
        openedMemoryID: String?,
        router: PhoneRouter
    ) -> String? {
        if let openedMemoryID, !openedMemoryID.isEmpty { return openedMemoryID }
        let activePath: [PhoneRoute]
        switch router.tab {
        case .recent: activePath = router.recentPath
        case .chapters: activePath = router.chaptersPath
        case .moments: activePath = router.momentsPath
        }
        for route in activePath.reversed() {
            if case .photo(let routePhotoID, memoryID: let routeMemoryID, _) = route,
               routePhotoID == photoID {
                return routeMemoryID
            }
        }
        for path in [router.chaptersPath, router.recentPath, router.momentsPath] {
            for route in path.reversed() {
                if case .photo(let routePhotoID, memoryID: let routeMemoryID, _) = route,
                   routePhotoID == photoID {
                    return routeMemoryID
                }
            }
        }
        return nil
    }

    @MainActor
    static func notificationArrival(
        photo: TimelineItemSnapshot?,
        openedMemoryID: String?,
        router: PhoneRouter,
        actions: PhoneActions,
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> CommentsNotificationArrival? {
        guard let photo,
              let memoryID = resolvedOpenedMemoryID(
                  photoID: photo.id,
                  openedMemoryID: openedMemoryID,
                  router: router
              ) else {
            return nil
        }
        let writtenMemories: [TimelineMemorySnippet] = photo.unmaskedMemories(
            surface: .detail,
            enabled: ritualsEnabled
        ).filter { (snippet: TimelineMemorySnippet) -> Bool in
            CommentsRule.normalizedText(snippet.text) != nil && !snippet.memoryID.isEmpty
        }
        let infos: [CommentsMemoryInfo] = writtenMemories.map { (snippet: TimelineMemorySnippet) -> CommentsMemoryInfo in
            CommentsMemoryInfo(memoryID: snippet.memoryID, isOwn: snippet.isOwn, text: snippet.text)
        }
        var commentsByMemory: [String: [CommentsEntryInfo]] = [:]
        for snippet in writtenMemories {
            commentsByMemory[snippet.memoryID] = actions.comments(for: snippet.memoryID).map { (comment: PhoneComment) -> CommentsEntryInfo in
                CommentsEntryInfo(
                    id: comment.id,
                    memoryID: comment.memoryID,
                    parentCommentID: comment.parentCommentID,
                    isOwn: comment.isOwn,
                    createdAt: comment.createdAt
                )
            }
        }
        return CommentsRule.notificationArrival(
            openedMemoryID: memoryID,
            memories: infos,
            commentsByMemory: commentsByMemory
        )
    }

    static func taskKey(photoID: String, arrival: CommentsNotificationArrival?) -> String {
        guard let arrival else { return "" }
        return "\(photoID)|\(arrival.memoryID)|\(arrival.composerTarget.parentCommentID ?? "")"
    }
}
