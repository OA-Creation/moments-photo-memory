import MomentsCore
import SwiftUI

/// The replies under a photo's memories (mock-ups A4b and B6, built in package
/// U4), shown inside the photo page. Reads memories from `ChapterShelf`, reads
/// and writes replies through `PhoneActions`, and resolves notification links
/// from `PhoneRouter` when `openedMemoryID` is not passed directly.
struct CommentsSection: View {
    let photoID: String
    /// Optional memory ID when the parent explicitly forwards a notification
    /// link; when nil, resolved from `PhoneRouter`'s active route for this
    /// photo so `WritingPage` needs no edits in U4.
    var openedMemoryID: String? = nil

    @Environment(ChapterShelf.self) private var shelf
    @Environment(PhoneActions.self) private var actions
    @Environment(PhoneRouter.self) private var router
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""

    @State private var activeTarget: CommentsComposerTarget?
    @State private var focusedNotificationKey: String?
    @FocusState private var focusedTarget: CommentsComposerTarget?

    private var resolvedOpenedMemoryID: String? {
        if let openedMemoryID, !openedMemoryID.isEmpty { return openedMemoryID }
        let activePath: [PhoneRoute]
        switch router.tab {
        case .recent: activePath = router.recentPath
        case .chapters: activePath = router.chaptersPath
        case .moments: activePath = router.momentsPath
        }
        for route in activePath.reversed() {
            if case .photo(let routePhotoID, memoryID: let routeMemoryID) = route,
               routePhotoID == photoID {
                return routeMemoryID
            }
        }
        for path in [router.chaptersPath, router.recentPath, router.momentsPath] {
            for route in path.reversed() {
                if case .photo(let routePhotoID, memoryID: let routeMemoryID) = route,
                   routePhotoID == photoID {
                    return routeMemoryID
                }
            }
        }
        return nil
    }

    var body: some View {
        // Subscribe to ChapterShelf rebuilds (`photos` itself is @ObservationIgnored).
        let _: Bool = shelf.isBuilt
        let _: Int = shelf.cards.count
        let photo: TimelineItemSnapshot? = shelf.photo(id: photoID)
        let writtenMemories: [TimelineMemorySnippet] = (photo?.memories ?? []).filter { (snippet: TimelineMemorySnippet) -> Bool in
            CommentsRule.normalizedText(snippet.text) != nil && !snippet.memoryID.isEmpty
        }
        let arrival: CommentsNotificationArrival? = notificationArrival(for: writtenMemories)
        let otherMemories: [TimelineMemorySnippet] = writtenMemories.filter { (snippet: TimelineMemorySnippet) -> Bool in
            snippet.memoryID != arrival?.memoryID
        }

        Section {
            if let photo, let arrival,
               let openedMemory = writtenMemories.first(where: { (snippet: TimelineMemorySnippet) -> Bool in
                   snippet.memoryID == arrival.memoryID
               }) {
                NotificationReplyCard(
                    photo: photo,
                    memory: openedMemory,
                    arrival: arrival,
                    activeTarget: $activeTarget,
                    focusedTarget: $focusedTarget
                )
                .task(id: arrivalTaskKey(arrival)) {
                    await focusNotificationArrivalIfNeeded(arrival)
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
            }

            ForEach(otherMemories) { (memory: TimelineMemorySnippet) in
                memoryWithCommentsCard(memory)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
            }
        }
    }

    private func memoryWithCommentsCard(_ memory: TimelineMemorySnippet) -> some View {
        let authorLabel: String = AuthorNames.label(isOwn: memory.isOwn, myName: myName, partnerName: partnerName)
        return VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(authorLabel)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(memory.isOwn ? Paper.accent : Paper.partner)
                    .lineLimit(1)
                Text(memory.text)
                    .font(PaperType.memory)
                    .foregroundStyle(Paper.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            MemoryCommentsBlock(
                memoryID: memory.memoryID,
                activeTarget: $activeTarget,
                focusedTarget: $focusedTarget
            )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .phoneCard()
    }

    private func notificationArrival(for memories: [TimelineMemorySnippet]) -> CommentsNotificationArrival? {
        guard let memoryID = resolvedOpenedMemoryID else { return nil }
        let infos: [CommentsMemoryInfo] = memories.map { (snippet: TimelineMemorySnippet) -> CommentsMemoryInfo in
            CommentsMemoryInfo(memoryID: snippet.memoryID, isOwn: snippet.isOwn, text: snippet.text)
        }
        var commentsByMemory: [String: [CommentsEntryInfo]] = [:]
        for snippet in memories {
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

    private func arrivalTaskKey(_ arrival: CommentsNotificationArrival?) -> String {
        guard let arrival else { return "" }
        return "\(photoID)|\(arrival.memoryID)|\(arrival.composerTarget.parentCommentID ?? "")"
    }

    /// Focuses the reply field once when opening a photo from a notification
    /// link (mock-up B6). Runs a short second pass after the push settles so
    /// iOS NavigationStack transitions do not drop initial focus.
    private func focusNotificationArrivalIfNeeded(_ arrival: CommentsNotificationArrival?) async {
        guard let arrival else { return }
        let key: String = arrivalTaskKey(arrival)
        guard focusedNotificationKey != key else { return }
        focusedNotificationKey = key
        activeTarget = arrival.composerTarget
        focusedTarget = arrival.composerTarget
        try? await Task.sleep(for: .milliseconds(200))
        guard !Task.isCancelled else { return }
        if activeTarget == arrival.composerTarget, focusedTarget == nil {
            focusedTarget = arrival.composerTarget
        }
    }
}
