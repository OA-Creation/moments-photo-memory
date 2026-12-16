import AppKit
import MomentsCore
import SwiftData
import SwiftUI

// Comments and replies under a memory, and a memory's edit history (issue
// #28). Both people comment on any memory; each deletes only their own
// comments. A reply stays one step in, under the comment that started the
// thread, however deep the conversation goes.

/// One comment and every reply under it, in the order they were written.
struct CommentThread: Identifiable {
    let root: Comment
    let replies: [Comment]
    var id: String { root.id }
}

enum CommentThreads {
    /// Groups a memory's comments into threads. A reply whose comment was
    /// deleted (or has not arrived yet) starts a thread of its own, so it is
    /// never hidden.
    static func threads(_ comments: [Comment]) -> [CommentThread] {
        let byID = Dictionary(comments.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func rootID(of comment: Comment) -> String {
            var current = comment
            var seen: Set<String> = [comment.id]
            while let parentID = current.parentCommentID, let parent = byID[parentID], seen.insert(parentID).inserted {
                current = parent
            }
            return current.id
        }
        let ordered = comments.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        var replies: [String: [Comment]] = [:]
        var roots: [Comment] = []
        for comment in ordered {
            let root = rootID(of: comment)
            if root == comment.id {
                roots.append(comment)
            } else {
                replies[root, default: []].append(comment)
            }
        }
        return roots.map { CommentThread(root: $0, replies: replies[$0.id] ?? []) }
    }

    /// Whether this Mac's person wrote the comment, and may delete it.
    static func isOwn(_ comment: Comment) -> Bool {
        AuthorNames.isLocal(comment.authorAccountID)
    }

    /// The other person's replies that stay when `comment` is deleted.
    static func repliesThatStay(after comment: Comment, in comments: [Comment]) -> [Comment] {
        comments.filter { $0.parentCommentID == comment.id && !isOwn($0) }
    }
}

/// What is being typed in each comment field, so moving to another photo or
/// page never loses it. Kept for this run of the app only.
@MainActor
@Observable
final class CommentDrafts {
    static let shared = CommentDrafts()
    var texts: [String: String] = [:]

    static func key(memoryID: String, parentID: String?) -> String {
        "\(memoryID)|\(parentID ?? "")"
    }
}

/// The line over a memory: whose it is (when both people wrote one) and a
/// link to its edit history once it has been changed.
struct MemoryByline: View {
    let memory: Memory
    let showsName: Bool
    let name: String
    @State private var showsHistory = false

    var body: some View {
        if showsName || !memory.revisions.isEmpty {
            HStack(spacing: 8) {
                if showsName {
                    Text(name)
                        .font(.caption)
                        .foregroundStyle(memory.isOwn ? Paper.accent : Paper.partner)
                        .lineLimit(1)
                }
                if !memory.revisions.isEmpty {
                    Button(String(localized: "Earlier versions")) { showsHistory = true }
                        .buttonStyle(.link)
                        .foregroundStyle(Paper.accent)
                        .font(.caption)
                        .accessibilityIdentifier("library.memory.history.\(memory.id)")
                        .popover(isPresented: $showsHistory, arrowEdge: .bottom) {
                            MemoryHistory(memory: memory, name: name)
                        }
                }
            }
        }
    }
}

/// Every version of a memory, newest first. Supports optional 1-click restore
/// when `onRestore` is supplied.
struct MemoryHistory: View {
    let memory: Memory
    let name: String
    var onRestore: ((MemoryRevision) -> Void)? = nil

    private var older: [MemoryRevision] {
        memory.revisions.sorted { ($0.editedAt, $0.id) > ($1.editedAt, $1.id) }
    }

    var body: some View {
        MemoryRecordHistoryPopover(
            recordID: memory.id,
            authorName: name,
            isOwn: memory.isOwn,
            currentText: memory.text,
            currentUpdatedAt: memory.updatedAt,
            revisions: older,
            accessibilityID: "library.memory.historyList.\(memory.id)",
            onRestore: onRestore
        )
    }
}

/// Zero-chrome "Earlier versions" indicator & 1-click restore popover for
/// `CollectionMemory`, `PhotoNote`, or `PlaceNote` conflict revisions (`A-16`).
/// Renders nothing at all when the record has no revisions.
struct RecordConflictHistoryButton: View {
    @Environment(\.modelContext) private var modelContext
    let recordID: String
    let authorName: String
    let isOwn: Bool
    let currentText: String
    let currentUpdatedAt: Date
    let canRestore: Bool
    private let restoreAction: (MemoryRevision, ModelContext) -> Void

    @Query private var revisions: [MemoryRevision]
    @State private var showsHistory = false

    init(
        collectionMemory: CollectionMemory,
        authorName: String,
        canRestore: Bool = true
    ) {
        let id = collectionMemory.id
        self.recordID = id
        self.authorName = authorName
        self.isOwn = AuthorNames.isLocal(collectionMemory.authorAccountID)
        self.currentText = collectionMemory.text
        self.currentUpdatedAt = collectionMemory.updatedAt
        self.canRestore = canRestore && AuthorNames.isLocal(collectionMemory.authorAccountID)
        self.restoreAction = { revision, context in
            _ = ConflictRevisionStore.restore(revision, into: collectionMemory, in: context)
            context.saveOrReport()
        }
        let target: String? = id
        _revisions = Query(filter: #Predicate<MemoryRevision> { $0.memoryID == target })
    }

    init(
        photoNote: PhotoNote,
        authorName: String,
        canRestore: Bool = true
    ) {
        let id = photoNote.id
        self.recordID = id
        self.authorName = authorName
        self.isOwn = AuthorNames.isLocal(photoNote.authorAccountID)
        self.currentText = photoNote.text
        self.currentUpdatedAt = photoNote.updatedAt
        self.canRestore = canRestore && AuthorNames.isLocal(photoNote.authorAccountID)
        self.restoreAction = { revision, context in
            _ = ConflictRevisionStore.restore(revision, into: photoNote, in: context)
            context.saveOrReport()
        }
        let target: String? = id
        _revisions = Query(filter: #Predicate<MemoryRevision> { $0.memoryID == target })
    }

    init(
        placeNote: PlaceNote,
        authorName: String,
        canRestore: Bool = true
    ) {
        let id = placeNote.id
        self.recordID = id
        self.authorName = authorName
        self.isOwn = AuthorNames.isLocal(placeNote.authorAccountID)
        self.currentText = placeNote.text
        self.currentUpdatedAt = placeNote.updatedAt
        self.canRestore = canRestore && AuthorNames.isLocal(placeNote.authorAccountID)
        self.restoreAction = { revision, context in
            _ = ConflictRevisionStore.restore(revision, into: placeNote, in: context)
            context.saveOrReport()
        }
        let target: String? = id
        _revisions = Query(filter: #Predicate<MemoryRevision> { $0.memoryID == target })
    }

    private var orderedRevisions: [MemoryRevision] {
        revisions.sorted { ($0.editedAt, $0.id) > ($1.editedAt, $1.id) }
    }

    var body: some View {
        if !orderedRevisions.isEmpty {
            Button(String(localized: "Earlier versions")) { showsHistory = true }
                .buttonStyle(.link)
                .foregroundStyle(Paper.accent)
                .font(.caption)
                .accessibilityIdentifier("library.conflictHistory.\(recordID)")
                .popover(isPresented: $showsHistory, arrowEdge: .bottom) {
                    MemoryRecordHistoryPopover(
                        recordID: recordID,
                        authorName: authorName,
                        isOwn: isOwn,
                        currentText: currentText,
                        currentUpdatedAt: currentUpdatedAt,
                        revisions: orderedRevisions,
                        accessibilityID: "library.conflictHistoryList.\(recordID)",
                        onRestore: canRestore ? { revision in
                            restoreAction(revision, modelContext)
                            showsHistory = false
                        } : nil
                    )
                }
        }
    }
}

/// Shared popover showing the live version and every earlier/conflict revision,
/// with an optional 1-click "Recover" button on each earlier version.
private struct MemoryRecordHistoryPopover: View {
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""
    let recordID: String
    let authorName: String
    let isOwn: Bool
    let currentText: String
    let currentUpdatedAt: Date
    let revisions: [MemoryRevision]
    let accessibilityID: String
    var onRestore: ((MemoryRevision) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(String(localized: "\(authorName)’s memory · Earlier versions"))
                .font(.headline)
                .foregroundStyle(Paper.ink)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    version(
                        versionID: "\(recordID).current",
                        label: Text(String(localized: "Now")) + Text(verbatim: " · ") + Text(currentUpdatedAt, format: .dateTime.month().day().hour().minute()),
                        text: currentText,
                        revision: nil
                    )
                    ForEach(revisions, id: \.id) { revision in
                        Divider()
                        version(versionID: revision.id, label: label(for: revision), text: revision.text, revision: revision)
                    }
                }
            }
            .frame(maxHeight: 360)
        }
        .padding(16)
        .frame(width: 320)
        .background(Paper.raised)
        .accessibilityIdentifier(accessibilityID)
    }

    private func label(for revision: MemoryRevision) -> Text {
        let dateText = revision.editedAt.formatted(.dateTime.month().day().hour().minute())
        guard SyncMerger.isConflictReason(revision.reason) else {
            return Text(verbatim: dateText)
        }
        return Text(String(localized: "\(dateText) · Version from another device"))
    }

    private func version(versionID: String, label: Text, text: String, revision: MemoryRevision?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                label
                    .font(.caption)
                    .foregroundStyle(Paper.muted)
                Spacer(minLength: 4)
                if let revision, let onRestore, revision.text != currentText {
                    Button(String(localized: "Recover")) { onRestore(revision) }
                        .buttonStyle(.link)
                        .foregroundStyle(Paper.accent)
                        .font(.caption)
                        .accessibilityIdentifier("library.conflictHistory.restore.\(revision.id)")
                }
            }
            if isOwn {
                Text(text)
                    .font(PaperType.memory)
                    .foregroundStyle(Paper.ink)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                TranslatedTextBlock(
                    itemID: versionID,
                    text: text,
                    author: .partner,
                    glossary: TranslationGlossary.fromAuthorNames(myName: myName, partnerName: partnerName),
                    presentation: .expanded,
                    font: PaperType.memory,
                    foregroundStyle: Paper.ink,
                    textSelectionEnabled: true,
                    accessibilityIDPrefix: "library.memory.history.\(versionID)"
                )
            }
        }
    }
}

/// Comments under one memory. In the viewer the threads show in place; in
/// the grid, where there is little room, only "2 comments" shows, and a
/// click opens the same threads in a popover. With no comments the grid
/// shows nothing at all.
struct MemoryComments: View {
    let memory: Memory
    var isLarge = false
    var autoFocusReply = false
    var onConsumeAutoFocusReply: (() -> Void)? = nil
    var coarsePlaceName: String? = nil
    var personNames: [String] = []
    @Query private var comments: [Comment]

    init(
        memory: Memory,
        isLarge: Bool = false,
        autoFocusReply: Bool = false,
        onConsumeAutoFocusReply: (() -> Void)? = nil,
        coarsePlaceName: String? = nil,
        personNames: [String] = []
    ) {
        self.memory = memory
        self.isLarge = isLarge
        self.autoFocusReply = autoFocusReply
        self.onConsumeAutoFocusReply = onConsumeAutoFocusReply
        self.coarsePlaceName = coarsePlaceName
        self.personNames = personNames
        let memoryID = memory.id
        _comments = Query(filter: #Predicate<Comment> { $0.memoryID == memoryID }, sort: \Comment.createdAt)
    }

    var body: some View {
        if isLarge {
            CommentThreadList(
                memoryID: memory.id,
                comments: comments,
                autoFocusReply: autoFocusReply,
                onConsumeAutoFocusReply: onConsumeAutoFocusReply,
                coarsePlaceName: coarsePlaceName,
                personNames: personNames
            )
        } else if !comments.isEmpty {
            MemoryCommentsPopoverButton(memory: memory, count: comments.count, preloadedComments: comments)
        }
    }

    /// Expands the reply composer for `memoryID` when one-shot auto-focus is
    /// requested and immediately invokes `onConsume` so subsequent `⌘I` toggles
    /// do not reopen the composer.
    static func applyAutoFocusReply(
        _ autoFocusReply: Bool,
        memoryID: String,
        composingFor: inout String?,
        onConsume: (() -> Void)?
    ) {
        guard autoFocusReply else { return }
        if composingFor == nil {
            composingFor = memoryID
        }
        onConsume?()
    }
}

/// Lightweight reply-count button for grid cells. When `preloadedComments` is
/// nil (the Library grid path, fed by `LibraryRowsWatcher`'s shared count map),
/// no SwiftData `@Query<Comment>` is created until the user opens the popover.
struct MemoryCommentsPopoverButton: View {
    let memory: Memory
    let count: Int
    var preloadedComments: [Comment]? = nil
    @State private var showsPopover = false

    var body: some View {
        Button(String(localized: "\(count) replies")) { showsPopover = true }
            .buttonStyle(.link)
            .foregroundStyle(Paper.accent)
            .font(.caption)
            .accessibilityIdentifier("library.comments.count.\(memory.id)")
            .popover(isPresented: $showsPopover, arrowEdge: .bottom) {
                ScrollView {
                    if let preloadedComments {
                        CommentThreadList(memoryID: memory.id, comments: preloadedComments)
                            .padding(16)
                    } else {
                        MemoryComments(memory: memory, isLarge: true)
                            .padding(16)
                    }
                }
                .frame(width: 340)
                .frame(maxHeight: 420)
                .background(Paper.raised)
            }
    }
}

/// The threads, each reply one step in, and the Comment button under them.
private struct CommentThreadList: View {
    let memoryID: String
    let comments: [Comment]
    var autoFocusReply = false
    var onConsumeAutoFocusReply: (() -> Void)? = nil
    var coarsePlaceName: String? = nil
    var personNames: [String] = []
    /// The comment being answered, or `memoryID` for a new comment.
    @State private var composingFor: String?

    init(
        memoryID: String,
        comments: [Comment],
        autoFocusReply: Bool = false,
        onConsumeAutoFocusReply: (() -> Void)? = nil,
        coarsePlaceName: String? = nil,
        personNames: [String] = []
    ) {
        self.memoryID = memoryID
        self.comments = comments
        self.autoFocusReply = autoFocusReply
        self.onConsumeAutoFocusReply = onConsumeAutoFocusReply
        self.coarsePlaceName = coarsePlaceName
        self.personNames = personNames
        _composingFor = State(initialValue: autoFocusReply ? memoryID : nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(CommentThreads.threads(comments)) { thread in
                VStack(alignment: .leading, spacing: 6) {
                    CommentRow(comment: thread.root, comments: comments, coarsePlaceName: coarsePlaceName, personNames: personNames) { composingFor = thread.root.id }
                    ForEach(thread.replies, id: \.id) { reply in
                        CommentRow(comment: reply, comments: comments, coarsePlaceName: coarsePlaceName, personNames: personNames) { composingFor = reply.id }
                    }
                    .padding(.leading, 16)
                    if let parentID = composingFor, parentID != memoryID,
                       parentID == thread.root.id || thread.replies.contains(where: { $0.id == parentID }) {
                        CommentComposer(memoryID: memoryID, parentID: parentID) { composingFor = nil }
                            .padding(.leading, 16)
                    }
                }
            }
            if composingFor == memoryID {
                CommentComposer(memoryID: memoryID, parentID: nil) { composingFor = nil }
            } else {
                Button(String(localized: "Write back")) { composingFor = memoryID }
                    .buttonStyle(.link)
                    .foregroundStyle(Paper.accent)
                    .font(.caption)
                    .accessibilityIdentifier("library.comment.new.\(memoryID)")
            }
        }
        .accessibilityIdentifier("library.comments.\(memoryID)")
        .onAppear {
            MemoryComments.applyAutoFocusReply(
                autoFocusReply,
                memoryID: memoryID,
                composingFor: &composingFor,
                onConsume: onConsumeAutoFocusReply
            )
        }
        .onChange(of: autoFocusReply) { _, focus in
            MemoryComments.applyAutoFocusReply(
                focus,
                memoryID: memoryID,
                composingFor: &composingFor,
                onConsume: onConsumeAutoFocusReply
            )
        }
    }
}

private struct CommentRow: View {
    @Environment(\.modelContext) private var modelContext
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""
    let comment: Comment
    let comments: [Comment]
    var coarsePlaceName: String? = nil
    var personNames: [String] = []
    let reply: () -> Void
    @State private var confirmsDelete = false
    @State private var isHoveringDelete = false

    private var isOwn: Bool { CommentThreads.isOwn(comment) }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(AuthorNames.label(isOwn: isOwn, myName: myName, partnerName: partnerName))
                    .foregroundStyle(isOwn ? Paper.accent : Paper.partner)
                Text(comment.createdAt, format: .dateTime.month().day())
                    .foregroundStyle(Paper.muted)
            }
            .font(.caption)
            .lineLimit(1)
            if isOwn {
                Text(comment.text)
                    .font(PaperType.comment)
                    .foregroundStyle(Paper.ink)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                TranslatedTextBlock(
                    itemID: comment.id,
                    text: comment.text,
                    author: .partner,
                    glossary: TranslationGlossary.fromAuthorNames(
                        myName: myName,
                        partnerName: partnerName,
                        personNames: personNames
                    ),
                    presentation: .expanded,
                    font: PaperType.comment,
                    foregroundStyle: Paper.ink,
                    textSelectionEnabled: true,
                    translationContext: {
                        CloudAITranslationEngine.makePhotoContext(
                            forPhotoID: comment.memoryID,
                            excludingReplyID: comment.id,
                            replies: comments.map {
                                CloudAITranslationEngine.SamePhotoReply(
                                    id: $0.id,
                                    mediaID: comment.memoryID,
                                    text: $0.text,
                                    createdAt: $0.createdAt
                                )
                            },
                            authorRoleDescription: "partner reply",
                            coarsePlaceName: coarsePlaceName
                        )
                    },
                    accessibilityIDPrefix: "library.comment.\(comment.id)"
                )
            }
            HStack(spacing: 12) {
                Button(String(localized: "Reply"), action: reply)
                    .foregroundStyle(Paper.accent)
                    .accessibilityIdentifier("library.comment.reply.\(comment.id)")
                if isOwn {
                    Button(String(localized: "Delete")) { confirmsDelete = true }
                        .foregroundStyle(isHoveringDelete ? Paper.accent : Paper.muted)
                        .onHover { isHoveringDelete = $0 }
                        .accessibilityIdentifier("library.comment.delete.\(comment.id)")
                }
            }
            .buttonStyle(.link)
            .font(.caption)
        }
        .contextMenu {
            Button(action: reply) {
                Label(String(localized: "Reply"), systemImage: "arrowshape.turn.up.left")
            }
            if isOwn {
                Button(role: .destructive) {
                    confirmsDelete = true
                } label: {
                    Label(String(localized: "Delete"), systemImage: "trash")
                }
            }
        }
        .accessibilityIdentifier("library.comment.\(comment.id)")
        .confirmationDialog(String(localized: "Delete this reply?"), isPresented: $confirmsDelete) {
            Button(String(localized: "Delete"), role: .destructive) { delete() }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            if !CommentThreads.repliesThatStay(after: comment, in: comments).isEmpty {
                Text(String(localized: "Replies from \(AuthorNames.label(isOwn: false, myName: myName, partnerName: partnerName)) stay."))
            }
        }
    }

    /// Deletes this person's own comment; Edit > Undo puts it back.
    private func delete() {
        guard isOwn else { return }
        let saved = CommentSnapshot(comment)
        let context = modelContext
        context.delete(comment)
        context.saveOrReport()
        guard let undoManager = NSApp.mainWindow?.undoManager else { return }
        undoManager.registerUndo(withTarget: CommentDrafts.shared) { _ in
            MainActor.assumeIsolated {
                context.insert(saved.restored())
                context.saveOrReport()
            }
        }
        undoManager.setActionName(String(localized: "Delete Reply"))
    }
}

/// A deleted comment, to bring back on Undo with the same identity.
private struct CommentSnapshot {
    let id: String
    let memoryID: String
    let parentCommentID: String?
    let text: String
    let authorAccountID: String
    let createdAt: Date
    let updatedAt: Date

    init(_ comment: Comment) {
        id = comment.id
        memoryID = comment.memoryID
        parentCommentID = comment.parentCommentID
        text = comment.text
        authorAccountID = comment.authorAccountID
        createdAt = comment.createdAt
        updatedAt = comment.updatedAt
    }

    func restored() -> Comment {
        Comment(id: id, memoryID: memoryID, parentCommentID: parentCommentID, text: text,
                authorAccountID: authorAccountID, createdAt: createdAt, updatedAt: .now)
    }
}

/// One line for a new comment or reply. Return sends, Option-Return starts a
/// new line, Escape cancels. Leaving it empty leaves nothing behind.
private struct CommentComposer: View {
    @Environment(\.modelContext) private var modelContext
    let memoryID: String
    let parentID: String?
    let done: () -> Void
    @FocusState private var isFocused: Bool

    private var key: String { CommentDrafts.key(memoryID: memoryID, parentID: parentID) }

    private var text: Binding<String> {
        Binding(
            get: { CommentDrafts.shared.texts[key] ?? "" },
            set: { CommentDrafts.shared.texts[key] = $0 }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            TextField("", text: text, prompt: Text(String(localized: "Write back…")), axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(.callout, design: .serif))
                .foregroundStyle(Paper.ink)
                .lineLimit(1...6)
                .focused($isFocused)
                .padding(.vertical, 3)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(Paper.rule).frame(height: 1)
                }
                .onSubmit(send)
                .onExitCommand(perform: cancel)
                .onAppear { DispatchQueue.main.async { isFocused = true } }
                .accessibilityIdentifier("library.comment.field.\(parentID ?? memoryID)")
            HStack(spacing: 8) {
                Text(String(localized: "Return to send · Esc to cancel"))
                    .font(.caption2)
                    .foregroundStyle(Paper.muted)
                Spacer(minLength: 4)
                Button(String(localized: "Cancel"), action: cancel)
                    .buttonStyle(.link)
                    .foregroundStyle(Paper.muted)
                    .font(.caption)
                    .accessibilityIdentifier("library.comment.cancel.\(parentID ?? memoryID)")
                Button(String(localized: "Send"), action: send)
                    .buttonStyle(.link)
                    .foregroundStyle(canSend ? Paper.accent : Paper.muted)
                    .font(.caption.weight(.medium))
                    .disabled(!canSend)
                    .accessibilityIdentifier("library.comment.send.\(parentID ?? memoryID)")
            }
        }
    }

    private var canSend: Bool {
        !(CommentDrafts.shared.texts[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func send() {
        let value = (CommentDrafts.shared.texts[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        CommentDrafts.shared.texts[key] = nil
        defer { done() }
        guard !value.isEmpty else { return }
        modelContext.insert(Comment(memoryID: memoryID, parentCommentID: parentID, text: value))
        modelContext.saveOrReport()
    }

    private func cancel() {
        CommentDrafts.shared.texts[key] = nil
        done()
    }
}
