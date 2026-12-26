import AppKit
import MomentsCore
import SwiftUI
import SwiftData

/// A memory's field: the ruled line under a grid photo, or a soft box in
/// the large viewer.
struct MemoryFieldChrome: ViewModifier {
    let isLarge: Bool
    let isFocused: Bool
    let reduceMotion: Bool

    func body(content: Content) -> some View {
        if isLarge {
            content
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .background(LibraryPalette.well.opacity(isFocused ? 0.55 : 0.8), in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous)
                        .strokeBorder(isFocused ? LibraryPalette.muted.opacity(0.45) : LibraryPalette.rule.opacity(0.6))
                )
                .shadow(color: Paper.shadow.opacity(isFocused ? 0.08 : 0), radius: 6, y: 1)
                .animation(Motion.animation(Motion.settle, reduceMotion: reduceMotion), value: isFocused)
        } else {
            content
                .padding(.vertical, 4)
                .overlay(alignment: .bottom) {
                    // Focus deepens the ruled line instead of switching to a bright one.
                    Rectangle()
                        .fill(isFocused ? LibraryPalette.muted.opacity(0.7) : LibraryPalette.rule)
                        .frame(height: isFocused ? 1.5 : 1)
                        .animation(Motion.animation(Motion.settle, reduceMotion: reduceMotion), value: isFocused)
                }
        }
    }
}

extension View {
    /// Clicking anywhere that isn't a text field ends text editing, as in
    /// other Mac apps; SwiftUI otherwise keeps a field focused until the
    /// person clicks another field.
    func endsTextEditingOnOutsideClick() -> some View {
        modifier(EndTextEditingOnOutsideClick())
    }
}

private struct EndTextEditingOnOutsideClick: ViewModifier {
    @State private var monitor: Any?

    func body(content: Content) -> some View {
        content
            .onAppear {
                guard monitor == nil else { return }
                monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
                    // Local monitors run on the main thread.
                    MainActor.assumeIsolated {
                        guard let window = event.window,
                              window.firstResponder is NSTextView,
                              let frameView = window.contentView?.superview else { return }
                        let hit = frameView.hitTest(event.locationInWindow)
                        if !(hit is NSTextView || hit is NSTextField) {
                            window.makeFirstResponder(nil)
                        }
                    }
                    return event
                }
            }
            .onDisappear {
                if let monitor { NSEvent.removeMonitor(monitor) }
                monitor = nil
            }
    }
}

/// Shown at a memory field's corner while a model reads the words just written.
struct AIOrganizingMark: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Label {
            Text(String(localized: "AI is organizing…"))
        } icon: {
            // Breathes quietly while it waits; no spinner.
            if reduceMotion {
                Image(systemName: "sparkles")
            } else {
                Image(systemName: "sparkles")
                    .phaseAnimator([false, true]) { star, breathing in
                        star
                            .scaleEffect(breathing ? 1.14 : 1)
                            .opacity(breathing ? 1 : 0.75)
                    } animation: { _ in
                        Motion.breath
                    }
            }
        }
            .font(.caption2)
            .foregroundStyle(LibraryPalette.muted)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(LibraryPalette.well))
            .transition(.opacity)
    }
}

/// What AI added, marked as such, with a way to take it back.
struct AIAddedMark: View {
    var text: String?
    let undo: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "sparkles")
                .accessibilityLabel(Text(verbatim: "AI"))
            if let text {
                Text(text).lineLimit(1)
            }
            Button(String(localized: "Undo"), action: undo)
                .buttonStyle(.plain)
                .underline()
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .help(String(localized: "Take back what AI added from this memory"))
        }
        .font(.caption)
        .foregroundStyle(LibraryPalette.muted)
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
        .background(Capsule().fill(LibraryPalette.well))
    }
}

/// Anchor preference reporting the bounds of the single time button whose
/// `PhotoDateEditor` popover is open, so print cells mount zero per-cell
/// `.popover` presenters when zooming into print tiers.
struct DateEditorAnchor: PreferenceKey {
    struct Target {
        let id: String
        let bounds: Anchor<CGRect>
    }

    static let defaultValue: Target? = nil

    static func reduce(value: inout Target?, nextValue: () -> Target?) {
        value = value ?? nextValue()
    }
}

private struct DateEditorAnchorModifier: ViewModifier {
    let itemID: String
    let isActive: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isActive {
            content.anchorPreference(key: DateEditorAnchor.self, value: .bounds) { bounds in
                DateEditorAnchor.Target(id: itemID, bounds: bounds)
            }
        } else {
            content
        }
    }
}

extension View {
    /// Hosts the single `PhotoDateEditor` popover for the Library grid over
    /// whichever time button was clicked (`state.dateEditorItemID`).
    func libraryDateEditorPopover(state: LibraryViewState, itemByID: [String: MediaItem]) -> some View {
        overlayPreferenceValue(DateEditorAnchor.self) { anchor in
            GeometryReader { proxy in
                let rect = anchor.map { proxy[$0.bounds] } ?? .zero
                let activeItem = state.dateEditorItemID.flatMap { itemByID[$0] }
                Color.clear
                    .frame(width: max(rect.width, 1), height: max(rect.height, 1))
                    .offset(x: rect.minX, y: rect.minY)
                    .allowsHitTesting(false)
                    .popover(
                        isPresented: Binding(
                            get: { anchor != nil && activeItem != nil },
                            set: { if !$0 { state.dateEditorItemID = nil } }
                        ),
                        arrowEdge: .bottom
                    ) {
                        if let activeItem {
                            PhotoDateEditor(items: [activeItem]) { state.dateEditorItemID = nil }
                        }
                    }
            }
        }
    }
}

/// Place and time under a photo, with the place's description when one was written.
/// Flat leaf-free layout for the common case (no per-cell `@Environment`, `@State`,
/// or `.popover` presenter); rare badges and descriptions mount lazily.
struct PhotoPlaceLine: View {
    let item: MediaItem
    let state: LibraryViewState
    let placeNotesByKey: [String: [PlaceNote]]
    let onPlaceClick: (String) -> Void

    init(
        item: MediaItem,
        state: LibraryViewState,
        placeNotesByKey: [String: [PlaceNote]],
        onPlaceClick: @escaping (String) -> Void
    ) {
        self.item = item
        self.state = state
        self.placeNotesByKey = placeNotesByKey
        self.onPlaceClick = onPlaceClick
    }

    var body: some View {
        let name = item.namedPlace
        let captureDate = item.effectiveCaptureDate
        if name != nil || captureDate != nil {
            let overrideName = item.placeOverrideName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasOverride = overrideName.map { !$0.isEmpty } ?? false
            let describing: [PlaceNote] = if let name, !placeNotesByKey.isEmpty {
                placeNotesByKey[PlaceNote.key(for: name)] ?? []
            } else {
                []
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let name {
                    Button { onPlaceClick(name) } label: {
                        if hasOverride {
                            PhotoPlaceCorrectedText(item: item, name: name)
                                .foregroundStyle(LibraryPalette.ink)
                                .lineLimit(1)
                        } else {
                            Text(name)
                                .foregroundStyle(LibraryPalette.ink)
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Photos taken here"))
                    .accessibilityIdentifier("library.place.\(item.id)")
                }
                if let captureDate {
                    let isEditingDate = state.dateEditorItemID == item.id
                    Button {
                        state.dateEditorItemID = item.id
                    } label: {
                        Text(PhotoDateEditor.timeText(captureDate, in: item.captureTimeZone))
                            .foregroundStyle(LibraryPalette.muted)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Adjust date and time"))
                    .accessibilityIdentifier("library.time.\(item.id)")
                    .modifier(DateEditorAnchorModifier(itemID: item.id, isActive: isEditingDate))
                }
                if hasOverride, let overrideName {
                    PhotoPlaceCorrectionBadge(item: item, overrideName: overrideName)
                }
                if !describing.isEmpty {
                    PhotoPlaceDescriptionButton(describing: describing)
                }
            }
            .font(.caption)
        }
    }
}

private struct PhotoPlaceCorrectedText: View {
    @Environment(SelectionModel.self) private var selection
    @Environment(PhotoNoteService.self) private var notes
    let item: MediaItem
    let name: String

    var body: some View {
        // Just corrected by AI: the new name comes in like ink.
        // Not while the photo viewer covers the grid, or the
        // ink would dry where nobody sees it. Check `placeFix` first so grid
        // cells without an active AI fix do not observe `selection.viewerRequest`.
        if let original = item.place.flatMap(PlaceDisplayName.resolvedName(of:)),
           original != name,
           let fix = notes.placeFix(for: item),
           selection.viewerRequest == nil {
            let key = PhotoNoteService.PlaceFix.revealKey(noteID: fix.noteID, mediaID: item.id)
            // A new correction is a new view, so it plays.
            InkRevealText(text: name, once: key).id(key)
        } else {
            Text(name)
        }
    }
}

private struct PhotoPlaceCorrectionBadge: View {
    @Environment(PhotoNoteService.self) private var notes
    @Environment(\.modelContext) private var modelContext
    let item: MediaItem
    let overrideName: String

    var body: some View {
        if let original = item.place.flatMap(PlaceDisplayName.resolvedName(of:)), original != overrideName {
            if let fix = notes.placeFix(for: item) {
                AIAddedMark(text: String(localized: "AI · was \(original)")) {
                    notes.undo(noteID: fix.noteID, context: modelContext)
                }
                .accessibilityIdentifier("library.place.ai.\(item.id)")
            } else {
                Text(String(localized: "Corrected, was \(original)"))
                    .foregroundStyle(LibraryPalette.muted)
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(LibraryPalette.well))
            }
        }
    }
}

private struct PhotoPlaceDescriptionButton: View {
    @Environment(PhotoNoteService.self) private var notes
    @Environment(\.modelContext) private var modelContext
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""
    let describing: [PlaceNote]
    @State private var showingDescription = false

    private var describedByNoteID: String? {
        describing.filter { AuthorNames.isLocal($0.authorAccountID) }.sorted { $0.updatedAt < $1.updatedAt }.compactMap(\.aiNoteID).last
    }

    var body: some View {
        Button {
            showingDescription.toggle()
        } label: {
            Image(systemName: "text.quote")
        }
        .buttonStyle(.plain)
        .foregroundStyle(LibraryPalette.accent)
        .accessibilityLabel(String(localized: "About this place"))
        .popover(isPresented: $showingDescription) {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(describing, id: \.id) { note in
                    if AuthorNames.isLocal(note.authorAccountID) {
                        Text(note.text)
                            .font(PaperType.memory)
                            .foregroundStyle(Paper.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        TranslatedTextBlock(
                            itemID: note.id,
                            text: note.text,
                            author: .partner,
                            glossary: TranslationGlossary.fromAuthorNames(myName: myName, partnerName: partnerName),
                            presentation: .expanded,
                            font: PaperType.memory,
                            foregroundStyle: Paper.ink,
                            textSelectionEnabled: true,
                            accessibilityIDPrefix: "library.placeNote.\(note.id)"
                        )
                    }
                }
                if let noteID = describedByNoteID {
                    AIAddedMark {
                        showingDescription = false
                        notes.undo(noteID: noteID, context: modelContext)
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: 320, alignment: .leading)
        }
    }
}

/// Day and trip memories, shown under a Library section's title: written
/// by hand, or by AI from what a photo's memory said about the day or trip.
struct CollectionMemoryLines: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(PhotoNoteService.self) private var notes
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""
    let memories: [CollectionMemory]

    var body: some View {
        if !memories.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(memories, id: \.id) { memory in
                    let isOwn = AuthorNames.isLocal(memory.authorAccountID)
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        if isOwn {
                            Text(memory.text)
                                .font(PaperType.memory)
                                .foregroundStyle(LibraryPalette.ink)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            TranslatedTextBlock(
                                itemID: memory.id,
                                text: memory.text,
                                author: .partner,
                                glossary: TranslationGlossary.fromAuthorNames(myName: myName, partnerName: partnerName),
                                presentation: .expanded,
                                font: PaperType.memory,
                                foregroundStyle: LibraryPalette.ink,
                                accessibilityIDPrefix: "library.collectionMemory.\(memory.id)"
                            )
                        }
                        Text(verbatim: "— \(label(for: memory))")
                            .font(.caption)
                            .foregroundStyle(isOwn ? Paper.accent : Paper.partner)
                        // Put here by AI from a photo's memory.
                        if let noteID = memory.aiNoteID, isOwn {
                            AIAddedMark {
                                notes.undo(noteID: noteID, context: modelContext)
                            }
                        }
                    }
                    .contextMenu {
                        if AuthorNames.isLocal(memory.authorAccountID) {
                            Button(String(localized: "Delete"), role: .destructive) {
                                modelContext.delete(memory)
                                modelContext.saveOrReport()
                            }
                        }
                    }
                }
            }
        }
    }

    private func label(for memory: CollectionMemory) -> String {
        let author = AuthorNames.label(isOwn: AuthorNames.isLocal(memory.authorAccountID), myName: myName, partnerName: partnerName)
        switch memory.scope {
        case .trip:
            return "\(author) · \(String(localized: "Whole trip"))"
        case .day, .photo:
            return "\(author) · \(memory.scopeKey)"
        }
    }
}
