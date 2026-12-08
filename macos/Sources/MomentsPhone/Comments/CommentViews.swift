import MomentsCore
import SwiftUI

/// Small terracotta dot shown beside the partner's name on the entry they
/// newly wrote when arriving from a notification (mock-up B6).
struct CommentNewDot: View {
    var body: some View {
        Circle()
            .fill(Paper.accent)
            .frame(width: 7, height: 7)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("What's new")
            .accessibilityIdentifier("comments.newDot")
    }
}

/// One comment or reply indented under a memory (mock-up A4b): colored author
/// name, date, serif body, and a "Reply" action (plus "Delete" with
/// confirmation for this person's own comments). Styled like notes in a book,
/// never chat bubbles.
struct CommentEntryRow: View {
    let comment: PhoneComment
    let isHighlighted: Bool
    let partnerRepliesStay: Bool
    let onReply: () -> Void
    let onDelete: () -> Void

    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""
    @State private var confirmsDelete = false

    private var authorLabel: String {
        AuthorNames.label(isOwn: comment.isOwn, myName: myName, partnerName: partnerName)
    }

    private var partnerLabel: String {
        AuthorNames.label(isOwn: false, myName: myName, partnerName: partnerName)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                headerRow
                VStack(alignment: .leading, spacing: 2) {
                    authorLine
                    dateText
                }
            }

            Text(comment.text)
                .font(PaperType.comment)
                .foregroundStyle(Paper.ink)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 12) {
                Button("Reply", action: onReply)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Paper.accent)
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("comments.reply.\(comment.id)")

                if comment.isOwn {
                    Button("Delete") { confirmsDelete = true }
                        .font(.footnote)
                        .foregroundStyle(Paper.muted)
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("comments.delete.\(comment.id)")
                }
            }
            .padding(.top, 2)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("comments.row.\(comment.id)")
        .confirmationDialog("Delete this reply?", isPresented: $confirmsDelete) {
            Button("Delete", role: .destructive, action: onDelete)
            Button("Cancel", role: .cancel) {}
        } message: {
            if partnerRepliesStay {
                Text("Replies from \(partnerLabel) stay.")
            }
        }
    }

    private var headerRow: some View {
        HStack(spacing: 6) {
            authorLine
            dateText
        }
    }

    private var authorLine: some View {
        HStack(spacing: 6) {
            Text(authorLabel)
                .font(.footnote.weight(.medium))
                .foregroundStyle(comment.isOwn ? Paper.accent : Paper.partner)
                .lineLimit(1)
            if isHighlighted {
                CommentNewDot()
            }
        }
    }

    private var dateText: some View {
        Text(comment.createdAt, format: .dateTime.month().day())
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(Paper.muted)
            .lineLimit(1)
    }
}

/// Reply input bar embedded under a memory (mock-up B6 and inline replies):
/// warm rounded field on the left, terracotta circular arrow-up send button on
/// the right. Draft text stays in `PhoneActions` across navigation changes.
struct CommentComposerBar: View {
    let target: CommentsComposerTarget
    @FocusState.Binding var focusedTarget: CommentsComposerTarget?
    let onSent: () -> Void

    @Environment(PhoneActions.self) private var actions

    private var draftBinding: Binding<String> {
        Binding(
            get: { actions.commentDraft(for: target.memoryID, parentCommentID: target.parentCommentID) },
            set: { (value: String) in
                actions.setCommentDraft(value, for: target.memoryID, parentCommentID: target.parentCommentID)
            }
        )
    }

    private var canSend: Bool {
        CommentsRule.canSend(actions.commentDraft(for: target.memoryID, parentCommentID: target.parentCommentID))
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous)
        HStack(alignment: .bottom, spacing: 8) {
            TextField("", text: draftBinding, prompt: Text("Write back…"), axis: .vertical)
                .textFieldStyle(.plain)
                .font(PaperType.comment)
                .foregroundStyle(Paper.ink)
                .lineLimit(1...6)
                .focused($focusedTarget, equals: target)
                .submitLabel(.send)
                .onSubmit(send)
                .padding(.vertical, 8)
                .padding(.leading, 12)
                .frame(maxWidth: .infinity, minHeight: PhoneMetrics.control, alignment: .leading)
                .accessibilityLabel("Write back")
                .accessibilityIdentifier("comments.composer.field")

            PhoneGlassButton("Send", symbol: "arrow.up", glass: .prominent, iconOnly: true, action: send)
                .disabled(!canSend)
                .opacity(canSend ? 1 : 0.45)
                .accessibilityIdentifier("comments.composer.send")
        }
        .padding(4)
        .background(Paper.well, in: shape)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("comments.composer")
    }

    private func send() {
        let current: String = actions.commentDraft(for: target.memoryID, parentCommentID: target.parentCommentID)
        guard let text: String = CommentsRule.normalizedText(current) else { return }
        if actions.addComment(text, to: target.memoryID, replyingTo: target.parentCommentID) != nil {
            onSent()
        }
    }
}

/// All comment threads under a single memory, indented with a quiet warm rule
/// on the leading edge (mock-up A4b), plus an inline composer or "Write back"
/// trigger. Reusable by ChapterRead (U2), Writing (U3) and CommentsSection.
struct MemoryCommentsBlock: View {
    let memoryID: String
    var highlight: CommentsNewHighlight = .none
    var alwaysShowsComposer: Bool = false
    var defaultComposerTarget: CommentsComposerTarget? = nil
    @Binding var activeTarget: CommentsComposerTarget?
    @FocusState.Binding var focusedTarget: CommentsComposerTarget?

    @Environment(PhoneActions.self) private var actions
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let rawComments: [PhoneComment] = actions.comments(for: memoryID)
        let threads: [PhoneCommentThread] = PhoneCommentThread.threads(rawComments)
        let entryInfos: [CommentsEntryInfo] = rawComments.map { (comment: PhoneComment) -> CommentsEntryInfo in
            CommentsEntryInfo(
                id: comment.id,
                memoryID: comment.memoryID,
                parentCommentID: comment.parentCommentID,
                isOwn: comment.isOwn,
                createdAt: comment.createdAt
            )
        }
        let topLevelTarget = CommentsComposerTarget(memoryID: memoryID, parentCommentID: nil)
        let showsBottomComposer: Bool = alwaysShowsComposer || activeTarget == topLevelTarget
        let bottomComposerTarget: CommentsComposerTarget = {
            if let activeTarget, activeTarget.memoryID == memoryID {
                return activeTarget
            }
            return defaultComposerTarget ?? topLevelTarget
        }()

        VStack(alignment: .leading, spacing: 10) {
            if !threads.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(threads) { (thread: PhoneCommentThread) in
                        threadView(thread, entries: entryInfos)
                    }
                }
                .padding(.leading, 12)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(Paper.rule)
                        .frame(width: 2)
                        .accessibilityHidden(true)
                }
                .accessibilityIdentifier("comments.threads.\(memoryID)")
            }

            if showsBottomComposer {
                CommentComposerBar(target: bottomComposerTarget, focusedTarget: $focusedTarget) {
                    finishSending()
                }
                .transition(.opacity)
            } else {
                Button("Write back") {
                    openComposer(topLevelTarget)
                }
                .font(.footnote.weight(.medium))
                .foregroundStyle(Paper.accent)
                .buttonStyle(.borderless)
                .accessibilityIdentifier("comments.writeBack.\(memoryID)")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("comments.memory.\(memoryID)")
    }

    @ViewBuilder
    private func threadView(_ thread: PhoneCommentThread, entries: [CommentsEntryInfo]) -> some View {
        let replyIDs: [String] = thread.replies.map(\.id)
        let showsThreadComposer: Bool = !alwaysShowsComposer && CommentsRule.targetBelongsToThread(
            activeTarget,
            memoryID: memoryID,
            rootID: thread.root.id,
            replyIDs: replyIDs
        )

        VStack(alignment: .leading, spacing: 8) {
            CommentEntryRow(
                comment: thread.root,
                isHighlighted: highlight == .comment(thread.root.id),
                partnerRepliesStay: CommentsRule.partnerRepliesStayAfterDeleting(commentID: thread.root.id, in: entries),
                onReply: { openComposer(CommentsComposerTarget(memoryID: memoryID, parentCommentID: thread.root.id)) },
                onDelete: { deleteComment(id: thread.root.id) }
            )

            if !thread.replies.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(thread.replies) { (reply: PhoneComment) in
                        CommentEntryRow(
                            comment: reply,
                            isHighlighted: highlight == .comment(reply.id),
                            partnerRepliesStay: CommentsRule.partnerRepliesStayAfterDeleting(commentID: reply.id, in: entries),
                            onReply: { openComposer(CommentsComposerTarget(memoryID: memoryID, parentCommentID: reply.id)) },
                            onDelete: { deleteComment(id: reply.id) }
                        )
                    }
                }
                .padding(.leading, 12)
            }

            if showsThreadComposer, let target = activeTarget {
                CommentComposerBar(target: target, focusedTarget: $focusedTarget) {
                    finishSending()
                }
                .padding(.leading, 12)
                .transition(.opacity)
            }
        }
        .accessibilityIdentifier("comments.thread.\(thread.id)")
    }

    private func openComposer(_ target: CommentsComposerTarget) {
        withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
            activeTarget = target
        }
        focusedTarget = target
    }

    private func finishSending() {
        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
            if !alwaysShowsComposer {
                activeTarget = nil
            }
        }
        focusedTarget = nil
    }

    private func deleteComment(id: String) {
        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
            _ = actions.deleteComment(id: id)
            if activeTarget?.parentCommentID == id {
                activeTarget = nil
                focusedTarget = nil
            }
        }
    }
}

/// The warm frosted glass card shown when arriving from a notification about a
/// memory or reply (mock-up B6): place and time, author name with the small
/// terracotta dot on the partner's new entry, the memory itself, any replies
/// underneath, and the reply field ready for typing.
struct NotificationReplyCard: View {
    let photo: TimelineItemSnapshot
    let memory: TimelineMemorySnippet
    let arrival: CommentsNotificationArrival
    @Binding var activeTarget: CommentsComposerTarget?
    @FocusState.Binding var focusedTarget: CommentsComposerTarget?

    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""

    private var authorLabel: String {
        AuthorNames.label(isOwn: memory.isOwn, myName: myName, partnerName: partnerName)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if photo.placeHint != nil || photo.date != nil {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        placeText
                        dateText
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        placeText
                        dateText
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(authorLabel)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(memory.isOwn ? Paper.accent : Paper.partner)
                        .lineLimit(1)
                    if arrival.highlight == .memory(memory.memoryID) {
                        CommentNewDot()
                    }
                }

                Text(memory.text)
                    .font(PaperType.memory)
                    .foregroundStyle(Paper.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            MemoryCommentsBlock(
                memoryID: memory.memoryID,
                highlight: arrival.highlight,
                alwaysShowsComposer: true,
                defaultComposerTarget: arrival.composerTarget,
                activeTarget: $activeTarget,
                focusedTarget: $focusedTarget
            )
        }
        .phoneGlassPanel(solid: true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("comments.notificationCard")
    }

    @ViewBuilder
    private var placeText: some View {
        if let place = photo.placeHint, !place.isEmpty {
            Text(place)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Paper.ink)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private var dateText: some View {
        if let date = photo.date {
            Text(date, format: .dateTime.month().day().hour().minute())
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(Paper.muted)
                .lineLimit(1)
        }
    }
}
