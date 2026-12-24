import MomentsCore
import SwiftUI

/// Preserves a compact visual height (24–28pt) in layout so inline links and
/// pill actions never bloat cards or cover photos, while keeping the
/// interactive control's hit target and accessibility frame at least
/// `PhoneMetrics.control` (44pt). At accessibility Dynamic Type sizes the
/// layout height grows naturally with the label.
struct CompactInlineHitArea<Visual: View, Control: View>: View {
    var visualMinWidth: CGFloat? = nil
    var visualMinHeight: CGFloat = 24
    var alignment: Alignment = .leading
    @ViewBuilder var visual: () -> Visual
    @ViewBuilder var control: () -> Control

    var body: some View {
        visual()
            .frame(minWidth: visualMinWidth, minHeight: visualMinHeight, alignment: alignment)
            .hidden()
            .accessibilityHidden(true)
            .overlay(alignment: alignment) {
                control()
            }
    }
}

/// Small terracotta dot shown beside the partner's name on the entry they
/// newly wrote when arriving from a notification (mock-up B6).
struct CommentNewDot: View {
    var body: some View {
        Circle()
            .fill(Paper.accent)
            .frame(width: 7, height: 7)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isImage)
            .accessibilityLabel("What's new")
            .accessibilityIdentifier("comments.newDot")
    }
}

/// iPhone-specific copy for the unconfigured-AI guidance inside shared
/// `TranslatedTextBlock`, pointing directly to iPhone Settings › Organize with AI
/// instead of the Mac Settings › AI & Films tab.
enum PhoneTranslationGuidance {
    static var aiNotConfiguredMessage: String {
        String(
            localized: "Set up a cloud model in Settings to refine translations with AI.",
            table: "Translation"
        )
    }

    static var aiNotConfiguredActionTitle: String {
        let aiSectionTitle = String(localized: "Organize with AI")
        return String(
            localized: "Open Settings › \(aiSectionTitle)",
            table: "Translation"
        )
    }
}

/// Small round inline avatar shown before an author's name on `WritingPage`
/// memories and replies (mock-up `01-writing-footnote-and-ai-refine`): uses
/// `PhoneAvatar(size: .inline)` with the synced face image from `PhonePeople`,
/// falling back to a tinted initial circle when no face photo exists.
struct PhoneAuthorInlineAvatar: View {
    let face: Image?
    let name: String
    let isOwn: Bool

    static func initial(for name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return "" }
        return String(first).uppercased()
    }

    @MainActor
    static func faceImage(isOwn: Bool, people: PhonePeople?) -> Image? {
        guard let people else { return nil }
        if isOwn {
            return people.people
                .first(where: { $0.relation?.role == .me })
                .flatMap { people.avatarSwiftUIImage(for: $0.id) }
        }
        return people.partnerAvatarImage()
    }

    var body: some View {
        let tint: Color = isOwn ? Paper.accent : Paper.partner
        let initialText: String = Self.initial(for: name)
        PhoneAvatar(face: face, size: .inline)
            .overlay {
                if face == nil {
                    ZStack {
                        Circle()
                            .fill(tint.opacity(0.16))
                        if !initialText.isEmpty {
                            Text(verbatim: initialText)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(tint)
                                .minimumScaleFactor(0.75)
                                .lineLimit(1)
                        } else {
                            Image(systemName: "person.fill")
                                .font(.caption2)
                                .foregroundStyle(tint)
                        }
                    }
                    .clipShape(Circle())
                }
            }
            .accessibilityHidden(true)
    }
}

/// "Not synced yet" under this person's comment until it is out (approved
/// mock-up A6). A view of its own, so a sync step redraws only the mark.
private struct UnsentCommentMark: View {
    let commentID: String
    @Environment(PhoneStatus.self) private var status: PhoneStatus?

    var body: some View {
        if status?.unsentCommentIDs.contains(commentID) == true {
            UnsentMemoryMark()
        }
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
    var showsAuthorAvatar: Bool = false
    var showsLanguagePackPrompt: Bool = true
    var glossary: TranslationGlossary = .empty
    var onDownloadLanguagePack: (@MainActor (TranslationLanguage, TranslationLanguage) async throws -> Void)? = nil
    var translationContext: (() -> TranslationContext)? = nil
    var aiNotConfiguredMessage: String? = PhoneTranslationGuidance.aiNotConfiguredMessage
    var aiNotConfiguredActionTitle: String? = PhoneTranslationGuidance.aiNotConfiguredActionTitle
    var onOpenAISettings: (@MainActor () -> Void)? = nil

    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""
    @Environment(PhonePeople.self) private var people: PhonePeople?
    @Environment(\.locale) private var locale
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

            if comment.isOwn {
                Text(comment.text)
                    .font(PaperType.comment)
                    .foregroundStyle(Paper.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("comments.row.\(comment.id)")
                UnsentCommentMark(commentID: comment.id)
            } else {
                TranslatedTextBlock(
                    itemID: comment.id,
                    text: comment.text,
                    author: .partner,
                    glossary: glossary,
                    presentation: .expanded,
                    font: PaperType.comment,
                    foregroundStyle: Paper.ink,
                    translationContext: translationContext,
                    onDownloadLanguagePack: onDownloadLanguagePack,
                    onOpenAISettings: onOpenAISettings,
                    accessibilityIDPrefix: "comments.row.\(comment.id)",
                    showsLanguagePackPrompt: showsLanguagePackPrompt,
                    aiNotConfiguredMessage: aiNotConfiguredMessage,
                    aiNotConfiguredActionTitle: aiNotConfiguredActionTitle
                )
            }

            HStack(spacing: 12) {
                CompactInlineHitArea(visualMinWidth: PhoneMetrics.control, visualMinHeight: 24, alignment: .leading) {
                    Text("Reply")
                        .font(.footnote.weight(.medium))
                } control: {
                    Button(action: onReply) {
                        Text("Reply")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(Paper.accent)
                            .frame(minWidth: PhoneMetrics.control, minHeight: PhoneMetrics.control, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("comments.reply.\(comment.id)")
                }

                if comment.isOwn {
                    CompactInlineHitArea(visualMinWidth: PhoneMetrics.control, visualMinHeight: 24, alignment: .leading) {
                        Text("Delete")
                            .font(.footnote)
                    } control: {
                        Button {
                            confirmsDelete = true
                        } label: {
                            Text("Delete")
                                .font(.footnote)
                                .foregroundStyle(Paper.muted)
                                .frame(minWidth: PhoneMetrics.control, minHeight: PhoneMetrics.control, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("comments.delete.\(comment.id)")
                    }
                }
            }
        }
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
        HStack(alignment: .center, spacing: 6) {
            if showsAuthorAvatar {
                PhoneAuthorInlineAvatar(
                    face: PhoneAuthorInlineAvatar.faceImage(isOwn: comment.isOwn, people: people),
                    name: authorLabel,
                    isOwn: comment.isOwn
                )
            }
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
        Text(comment.createdAt, format: .dateTime.month().day().locale(locale))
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
    var onCancel: (() -> Void)? = nil
    let onSent: () -> Void

    /// One tap on Send may arrive twice, from the button and from the tap
    /// beside it; the second within this time is the same one.
    private static let sameTap: Duration = .milliseconds(500)

    @Environment(PhoneActions.self) private var actions
    @State private var lastSend: ContinuousClock.Instant?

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
        HStack(alignment: .bottom, spacing: onCancel == nil ? 8 : 4) {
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

            if let onCancel {
                Button(action: onCancel) {
                    Image(systemName: "xmark")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Paper.muted)
                        .frame(minWidth: PhoneMetrics.control, minHeight: PhoneMetrics.control)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
                .accessibilityIdentifier("comments.composer.cancel")
            }

            PhoneGlassButton(
                "Send",
                symbol: "arrow.up",
                glass: .prominent,
                iconOnly: true,
                isInteractiveGlass: canSend,
                action: send
            )
            // On an iPhone with a third-party keyboard, the button dropped most
            // taps within half a second after typing. This one arrived each time.
            .simultaneousGesture(TapGesture().onEnded { send() })
            .disabled(!canSend)
            .opacity(canSend ? 1 : 0.45)
            .accessibilityIdentifier("comments.composer.send")
        }
        .padding(4)
        .background(Paper.well, in: shape)
    }

    private func send() {
        let current: String = actions.commentDraft(for: target.memoryID, parentCommentID: target.parentCommentID)
        guard let text: String = CommentsRule.normalizedText(current) else { return }
        // Also when the keyboard has put the words back into the draft since.
        if let lastSend, lastSend.duration(to: .now) < Self.sameTap { return }
        lastSend = .now
        if actions.addComment(text, to: target.memoryID, replyingTo: target.parentCommentID) != nil {
            onSent()
        }
    }
}

/// Pure presentation rules for `MemoryCommentsBlock` and `CommentComposerBar`:
/// on-demand inline composers expose a close/cancel button (unlike always-open
/// notification arrivals in mock-up B6), and "Open photo" stays reachable
/// whenever a route and thread exist even while the top-level composer is open.
enum MemoryCommentsPresentation {
    static func showsCancelButton(alwaysShowsComposer: Bool) -> Bool {
        !alwaysShowsComposer
    }

    static func showsOpenPhotoLink(hasOpenPhotoRoute: Bool, hasThreads: Bool) -> Bool {
        hasOpenPhotoRoute && hasThreads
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
    var entryContainerIdentifier: String? = nil
    var openPhotoRoute: PhoneRoute? = nil
    var showsAuthorAvatar: Bool = false
    var coarsePlaceName: String? = nil
    var glossary: TranslationGlossary = .empty
    var showsLanguagePackPrompt: ((String) -> Bool)? = nil
    var onDownloadLanguagePack: (@MainActor (TranslationLanguage, TranslationLanguage) async throws -> Void)? = nil
    var aiNotConfiguredMessage: String? = PhoneTranslationGuidance.aiNotConfiguredMessage
    var aiNotConfiguredActionTitle: String? = PhoneTranslationGuidance.aiNotConfiguredActionTitle
    var onOpenAISettings: (@MainActor () -> Void)? = nil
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
                        threadView(thread, entries: entryInfos, allComments: rawComments)
                    }
                }
                .padding(.leading, 12)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(Paper.rule)
                        .frame(width: 2)
                        .accessibilityHidden(true)
                }
            }

            let cancelAction: (() -> Void)? = MemoryCommentsPresentation.showsCancelButton(
                alwaysShowsComposer: alwaysShowsComposer
            ) ? cancelComposer : nil
            let showsOpenPhoto: Bool = MemoryCommentsPresentation.showsOpenPhotoLink(
                hasOpenPhotoRoute: openPhotoRoute != nil,
                hasThreads: !threads.isEmpty
            )

            if showsBottomComposer {
                CommentComposerBar(
                    target: bottomComposerTarget,
                    focusedTarget: $focusedTarget,
                    onCancel: cancelAction
                ) {
                    finishSending()
                }
                .transition(.opacity)

                if showsOpenPhoto, let openPhotoRoute {
                    openPhotoLink(openPhotoRoute)
                }
            } else {
                HStack(spacing: 12) {
                    CompactInlineHitArea(visualMinWidth: PhoneMetrics.control, visualMinHeight: 26, alignment: .leading) {
                        Text("Write back")
                            .font(.footnote.weight(.medium))
                    } control: {
                        Button {
                            openComposer(topLevelTarget)
                        } label: {
                            Text("Write back")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(Paper.accent)
                                .frame(minWidth: PhoneMetrics.control, minHeight: PhoneMetrics.control, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("comments.writeBack.\(memoryID)")
                    }

                    if showsOpenPhoto, let openPhotoRoute {
                        openPhotoLink(openPhotoRoute)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func threadView(
        _ thread: PhoneCommentThread,
        entries: [CommentsEntryInfo],
        allComments: [PhoneComment]
    ) -> some View {
        let replyIDs: [String] = thread.replies.map(\.id)
        let showsThreadComposer: Bool = !alwaysShowsComposer && CommentsRule.targetBelongsToThread(
            activeTarget,
            memoryID: memoryID,
            rootID: thread.root.id,
            replyIDs: replyIDs
        )

        VStack(alignment: .leading, spacing: 8) {
            commentEntryView(
                comment: thread.root,
                entries: entries,
                allComments: allComments,
                onReply: { openComposer(CommentsComposerTarget(memoryID: memoryID, parentCommentID: thread.root.id)) }
            )

            if !thread.replies.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(thread.replies) { (reply: PhoneComment) in
                        commentEntryView(
                            comment: reply,
                            entries: entries,
                            allComments: allComments,
                            onReply: { openComposer(CommentsComposerTarget(memoryID: memoryID, parentCommentID: reply.id)) }
                        )
                    }
                }
                .padding(.leading, 12)
            }

            if showsThreadComposer, let target = activeTarget {
                CommentComposerBar(
                    target: target,
                    focusedTarget: $focusedTarget,
                    onCancel: cancelComposer
                ) {
                    finishSending()
                }
                .padding(.leading, 12)
                .transition(.opacity)
            }
        }
    }

    @ViewBuilder
    private func commentEntryView(
        comment: PhoneComment,
        entries: [CommentsEntryInfo],
        allComments: [PhoneComment],
        onReply: @escaping () -> Void
    ) -> some View {
        let promptAllowed: Bool = showsLanguagePackPrompt?(comment.id) ?? true
        let row = CommentEntryRow(
            comment: comment,
            isHighlighted: highlight == .comment(comment.id),
            partnerRepliesStay: CommentsRule.partnerRepliesStayAfterDeleting(commentID: comment.id, in: entries),
            onReply: onReply,
            onDelete: { deleteComment(id: comment.id) },
            showsAuthorAvatar: showsAuthorAvatar,
            showsLanguagePackPrompt: promptAllowed,
            glossary: glossary,
            onDownloadLanguagePack: onDownloadLanguagePack,
            translationContext: {
                CloudAITranslationEngine.makePhotoContext(
                    forPhotoID: memoryID,
                    excludingReplyID: comment.id,
                    replies: allComments.map { (reply: PhoneComment) in
                        CloudAITranslationEngine.SamePhotoReply(
                            id: reply.id,
                            mediaID: memoryID,
                            text: reply.text,
                            createdAt: reply.createdAt
                        )
                    },
                    authorRoleDescription: "partner reply",
                    coarsePlaceName: coarsePlaceName
                )
            },
            aiNotConfiguredMessage: aiNotConfiguredMessage,
            aiNotConfiguredActionTitle: aiNotConfiguredActionTitle,
            onOpenAISettings: onOpenAISettings
        )
        if let entryContainerIdentifier {
            row
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(entryContainerIdentifier)
        } else {
            row
        }
    }

    private func openPhotoLink(_ route: PhoneRoute) -> some View {
        CompactInlineHitArea(visualMinWidth: PhoneMetrics.control, visualMinHeight: 26, alignment: .leading) {
            Text("Open photo")
                .font(.footnote)
        } control: {
            NavigationLink(value: route) {
                Text("Open photo")
                    .font(.footnote)
                    .foregroundStyle(Paper.muted)
                    .frame(minWidth: PhoneMetrics.control, minHeight: PhoneMetrics.control, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("chapter.comment.reply")
        }
    }

    private func openComposer(_ target: CommentsComposerTarget) {
        withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
            activeTarget = target
        }
        focusedTarget = target
    }

    private func cancelComposer() {
        focusedTarget = nil
        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
            activeTarget = nil
        }
    }

    private func finishSending() {
        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
            activeTarget = nil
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
