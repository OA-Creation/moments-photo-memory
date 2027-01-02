import MomentsCore
import SwiftUI
import SwiftData

/// A trip's or a day's memories, written where they happened: each memory
/// with who wrote it, then an empty ruled line to write another. Return
/// saves, Option-Return starts a new line, Escape cancels, and clicking
/// elsewhere saves. Emptying one of your memories deletes it, as with a
/// photo's memory, and Edit > Undo brings it back. Your own memories change
/// in place when clicked; your partner's are read-only. Stored as `CollectionMemory`, the same records
/// AI writes from a photo's memory (marked AI, with an Undo), so both show
/// up here and in the Library.
struct TripMemoryLines: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(PhotoNoteService.self) private var notes
    @Environment(\.undoManager) private var undoManager
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""
    let scope: NoteMemoryScope
    let key: String
    /// The chapter whose page this is. Words about a day are for whoever may
    /// see the chapter they were typed in.
    let chapterID: String?
    let memories: [CollectionMemory]
    let prompt: String
    let identifier: String
    /// When set, marks the pinned chapter epigraph and allows pinning/unpinning
    /// any authored memory line in the context menu (C-10).
    var epigraphRef: String? = nil
    var onToggleEpigraph: ((String) -> Void)? = nil
    /// Bumped by an external caller (e.g. fresh-chapter gentle prompt) to focus
    /// the new-memory field.
    var focusRequestToken: Int = 0
    @State private var draft = ""
    /// The line whose field is open, as it was then.
    @State private var opened: OpenedLine?
    @State private var editText = ""
    @State private var savedCount = 0
    @FocusState private var focus: Field?

    private enum Field: Hashable {
        case new
        case edit
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(memories, id: \.id) { memory in
                if opened?.id == memory.id {
                    ruledField(text: $editText, prompt: prompt, field: .edit)
                        .onSubmit { saveEdit() }
                        .onExitCommand {
                            opened = nil
                            focus = nil
                        }
                        // The field appears first, then takes focus.
                        .onAppear { DispatchQueue.main.async { focus = .edit } }
                        .accessibilityIdentifier("\(identifier).edit")
                } else {
                    memoryRow(memory)
                }
            }
            ruledField(text: $draft, prompt: prompt, field: .new)
                .onSubmit { saveNew() }
                .onExitCommand {
                    draft = ""
                    focus = nil
                }
                .accessibilityIdentifier(identifier)
                .overlay(alignment: .trailing) {
                    TransientCheckmark(trigger: savedCount, label: String(localized: "Saved"))
                        .allowsHitTesting(false)
                }
        }
        .onChange(of: focus) { old, new in
            if old == .new, new != .new { saveNew() }
            if old == .edit, new != .edit { saveEdit() }
        }
        .onChange(of: focusRequestToken) { _, newValue in
            guard newValue > 0 else { return }
            DispatchQueue.main.async { focus = .new }
        }
        // Switching screens can remove the field in the same update that
        // ends editing; the words are still saved.
        .onDisappear {
            saveNew()
            saveEdit()
        }
        .savesBeforeQuit(when: focus != nil || !draft.isEmpty || opened != nil) {
            saveNew()
            saveEdit()
        }
    }

    private func ruledField(text: Binding<String>, prompt: String, field: Field) -> some View {
        let focused = focus == field
        return TextField("", text: text, prompt: Text(prompt), axis: .vertical)
            .textFieldStyle(.plain)
            .font(.system(.body, design: .serif))
            .foregroundStyle(Paper.ink)
            .lineLimit(1...6)
            .focused($focus, equals: field)
            .padding(.vertical, 4)
            .overlay(alignment: .bottom) {
                // Focus deepens the ruled line instead of switching to a bright one.
                Rectangle()
                    .fill(focused ? Paper.muted.opacity(0.7) : Paper.rule)
                    .frame(height: focused ? 1.5 : 1)
                    .animation(Motion.animation(Motion.settle, reduceMotion: reduceMotion), value: focused)
            }
            .help(String(localized: "Return saves. Option-Return starts a new line."))
    }

    private func memoryRow(_ memory: CollectionMemory) -> some View {
        let isOwn = AuthorNames.isLocal(memory.authorAccountID)
        let ref = ChapterEpigraphStore.collectionRef(memory.id)
        let isEpigraph = epigraphRef == ref
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            if isEpigraph {
                Image(systemName: "quote.opening")
                    .font(.caption)
                    .foregroundStyle(isOwn ? Paper.accent : Paper.partner)
                    .accessibilityHidden(true)
            }
            if isOwn {
                Text(memory.text)
                    .font(PaperType.memory)
                    .foregroundStyle(Paper.ink)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                TranslatedTextBlock(
                    itemID: memory.id,
                    text: memory.text,
                    author: .partner,
                    glossary: TranslationGlossary.fromAuthorNames(myName: myName, partnerName: partnerName),
                    presentation: .expanded,
                    font: PaperType.memory,
                    foregroundStyle: Paper.ink,
                    textSelectionEnabled: true,
                    accessibilityIDPrefix: "trips.memory.\(memory.id)"
                )
            }
            Text(verbatim: "— \(AuthorNames.label(isOwn: isOwn, myName: myName, partnerName: partnerName))")
                .font(.caption)
                .foregroundStyle(isOwn ? Paper.accent : Paper.partner)
            // Put here by AI from what a photo's memory said about the day or trip.
            if let noteID = memory.aiNoteID, isOwn {
                AIAddedMark {
                    if opened?.id == memory.id { opened = nil }
                    notes.undo(noteID: noteID, context: modelContext)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture {
            if isOwn { beginEditing(memory) }
        }
        .help(isOwn ? String(localized: "Click to edit") : "")
        .contextMenu {
            if let onToggleEpigraph, !memory.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button {
                    onToggleEpigraph(ref)
                } label: {
                    Label(
                        isEpigraph
                            ? String(localized: "Remove Chapter Epigraph")
                            : String(localized: "Set as Chapter Epigraph"),
                        systemImage: isEpigraph ? "star.slash" : "star"
                    )
                }
            }
            if isOwn {
                if onToggleEpigraph != nil { Divider() }
                Button(String(localized: "Edit")) { beginEditing(memory) }
                Button(String(localized: "Delete"), role: .destructive) { delete(memory) }
            }
        }
        .accessibilityIdentifier("\(identifier).memory")
    }

    private func beginEditing(_ memory: CollectionMemory) {
        saveEdit()
        saveNew()
        guard opened == nil else { return }
        editText = memory.text
        opened = OpenedLine(memory, chapterID: chapterID)
    }

    private func saveNew() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let source: String? = scope == .day ? CollectionMemory.typedSource(inChapter: chapterID) : nil
        modelContext.insert(CollectionMemory(scope: scope, scopeKey: key, text: text, sourceNoteID: source))
        modelContext.saveOrReport()
        draft = ""
        if focus == .new { focus = nil }
        savedCount += 1
    }

    /// Saves what was typed over a memory. Emptied, it is deleted. With nothing
    /// typed, it stays as the library has it, perhaps newer than the field.
    private func saveEdit() {
        guard let line = opened else { return }
        do {
            let saved: OpenedLine.Saved = try line.write(editText, in: modelContext)
            opened = nil
            switch saved {
            case .nothing:
                break
            case .emptied:
                if let memory = try line.current(in: modelContext) { delete(memory) }
            case .words:
                modelContext.saveOrReport()
                savedCount += 1
            }
        } catch {
            // The library can't be read: the words stay in their field.
            MomentsLog.error(.trips, "line-not-saved", error: error)
        }
    }

    /// Deletes one of your memories; Edit > Undo puts it back as it was.
    private func delete(_ memory: CollectionMemory) {
        if opened?.id == memory.id { opened = nil }
        let saved = DeletedCollectionMemory(memory)
        let context = modelContext
        context.delete(memory)
        context.saveOrReport()
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: context) { (target: ModelContext) in
            MainActor.assumeIsolated {
                target.insert(saved.restored())
                target.saveOrReport()
            }
        }
        undoManager.setActionName(String(localized: "Delete"))
    }
}

/// A deleted trip or day memory, to bring back on Undo with the same identity.
private struct DeletedCollectionMemory {
    let id: String
    let scope: NoteMemoryScope
    let scopeKey: String
    let text: String
    let authorAccountID: String
    let createdAt: Date
    let updatedAt: Date
    let sourceNoteID: String?

    init(_ memory: CollectionMemory) {
        id = memory.id
        scope = memory.scope
        scopeKey = memory.scopeKey
        text = memory.text
        authorAccountID = memory.authorAccountID
        createdAt = memory.createdAt
        updatedAt = memory.updatedAt
        sourceNoteID = memory.sourceNoteID
    }

    func restored() -> CollectionMemory {
        let memory = CollectionMemory(
            id: id,
            scope: scope,
            scopeKey: scopeKey,
            text: text,
            authorAccountID: authorAccountID,
            createdAt: createdAt,
            sourceNoteID: sourceNoteID
        )
        memory.updatedAt = updatedAt
        return memory
    }
}

// MARK: - Chapter Translation Helpers

/// Translates partner-authored chapter titles, chapter memories, and featured
/// photo memories/replies while keeping `TripsScreen.swift` lean.
@MainActor
enum ChapterTranslationSupport {
    /// Resolves the chapter cover title and optional `Original: <title>` detail
    /// prefix for received partner chapters (Q1-A). Own titles stay as written.
    static func coverTitle(
        trip: TimelineTrip,
        isReceived: Bool,
        glossary: TranslationGlossary = .empty,
        coordinator: TranslationCoordinator?
    ) -> (name: String, originalPrefix: String?) {
        let rawName = TripText.name(trip)
        guard isReceived,
              let coordinator,
              coordinator.isAutoTranslateEnabled,
              !rawName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return (rawName, nil)
        }
        let input = TranslationItemInput(
            id: "trip.title.\(trip.id)",
            text: rawName,
            author: .partner,
            glossary: glossary
        )
        if case .translated(let result) = coordinator.state(for: input),
           result.translatedText != rawName
        {
            return (result.translatedText, String(localized: "Original: \(rawName)", table: "Translation"))
        }
        return (rawName, nil)
    }

    static func coverDetail(originalPrefix: String?, summary: String?) -> String? {
        switch (originalPrefix, summary) {
        case (let prefix?, let summary?): return "\(prefix) · \(summary)"
        case (let prefix?, nil): return prefix
        case (nil, let summary?): return summary
        case (nil, nil): return nil
        }
    }

    /// Collects all partner-written strings in a chapter for L1 batch pre-warm,
    /// skipping sealed blind-box partner photo memories so they are never sent
    /// to on-device or cloud translation before both people write.
    static func prewarmItems(
        trip: TimelineTrip,
        memories: [CollectionMemory],
        isReceived: Bool,
        glossary: TranslationGlossary = .empty,
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> [TranslationItemInput] {
        var items: [TranslationItemInput] = []
        if isReceived {
            let rawName = TripText.name(trip)
            if !rawName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                items.append(TranslationItemInput(id: "trip.title.\(trip.id)", text: rawName, author: .partner, glossary: glossary))
            }
        }
        for memory in memories where !AuthorNames.isLocal(memory.authorAccountID) {
            items.append(TranslationItemInput(id: memory.id, text: memory.text, author: .partner, glossary: glossary))
        }
        for photo in trip.orderedItems {
            for memory in photo.memories where !memory.isOwn {
                guard !photo.isMasked(memory, surface: .chapterRead, enabled: ritualsEnabled) else { continue }
                let refID = memory.memoryID.isEmpty ? memory.id : memory.memoryID
                items.append(TranslationItemInput(id: refID, text: memory.text, author: .partner, glossary: glossary))
            }
        }
        return items
    }
}

/// Inline reply row under a featured chapter photo, rendering partner replies
/// through shared `TranslatedTextBlock` so tapping "Show original" toggles in
/// place without navigating away.
struct ChapterInlineCommentRow: View {
    let comment: ChapterCommentSnapshot
    let photoID: String
    let partnerFace: FaceObservation?
    let myName: String
    let partnerName: String
    let onOpen: (String) -> Void

    var body: some View {
        let authorLabel = AuthorNames.label(isOwn: comment.isOwn, myName: myName, partnerName: partnerName)
        let accent = comment.isOwn ? Paper.accent : Paper.partner
        VStack(alignment: .leading, spacing: 2) {
            Button {
                onOpen(photoID)
            } label: {
                HStack(spacing: 5) {
                    if !comment.isOwn {
                        PartnerAvatarView(face: partnerFace, name: authorLabel, size: 14)
                    }
                    Text(authorLabel)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(accent)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if comment.isOwn {
                Button {
                    onOpen(photoID)
                } label: {
                    Text(comment.text)
                        .font(PaperType.comment)
                        .foregroundStyle(Paper.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                TranslatedTextBlock(
                    itemID: comment.id,
                    text: comment.text,
                    author: .partner,
                    glossary: TranslationGlossary.fromAuthorNames(myName: myName, partnerName: partnerName),
                    presentation: .expanded,
                    font: PaperType.comment,
                    foregroundStyle: Paper.ink,
                    accessibilityIDPrefix: "trips.comment.\(comment.id)"
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("trips.comment.\(comment.id)")
    }
}

/// Isolates `@Environment(\.translationCoordinator)` observation for the
/// chapter cover title so scrolling never triggers `TripDetailView.body`
/// re-evaluation whenever individual memories or replies finish translating.
struct TranslatedChapterCover<DateLine: View>: View {
    @Environment(\.translationCoordinator) private var translationCoordinator
    let trip: TimelineTrip
    var displayTitle: String? = nil
    var ownerGreyLine: String? = nil
    var onRenameForMe: (() -> Void)? = nil
    let isPartnerNamedTitle: Bool
    let summary: String?
    let glossary: TranslationGlossary
    let item: MediaItem
    let shared: Bool
    let ownFace: FaceObservation?
    let partnerFace: FaceObservation?
    let myName: String
    let partnerName: String
    let canChangeCover: Bool
    let canPickCover: Bool
    let isPickingCover: Binding<Bool>
    let coverPickerContent: () -> AnyView
    let manualFocus: CoverFocus?
    let onSaveFocus: (CoverFocus) -> Void
    let onRepositioningChange: (Bool) -> Void
    @ViewBuilder let dateLine: () -> DateLine

    var body: some View {
        let hasPrivateAlias = ownerGreyLine != nil
        let coverTitle: (name: String, originalPrefix: String?) = hasPrivateAlias
            ? (name: displayTitle ?? TripText.name(trip), originalPrefix: nil)
            : ChapterTranslationSupport.coverTitle(
                trip: trip,
                isReceived: isPartnerNamedTitle,
                glossary: glossary,
                coordinator: translationCoordinator
            )
        ChapterCover(
            tripID: trip.id,
            item: item,
            name: coverTitle.name,
            ownerGreyLine: ownerGreyLine,
            onRenameForMe: onRenameForMe,
            detail: ChapterTranslationSupport.coverDetail(
                originalPrefix: coverTitle.originalPrefix,
                summary: summary
            ),
            shared: shared,
            ownFace: ownFace,
            partnerFace: partnerFace,
            myName: myName,
            partnerName: partnerName,
            canChangeCover: canChangeCover,
            canPickCover: canPickCover,
            isPickingCover: isPickingCover,
            coverPickerContent: coverPickerContent,
            manualFocus: manualFocus,
            onSaveFocus: onSaveFocus,
            onRepositioningChange: onRepositioningChange,
            dateLine: dateLine
        )
    }
}
