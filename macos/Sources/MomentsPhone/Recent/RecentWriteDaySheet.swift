import MomentsCore
import SwiftUI

/// Stage-2 "Write about this day…" sheet (mock-up B4): keeps this day's photos
/// visible at the top while the warm memory editor rises above the keyboard,
/// with the prominent "Done" glass button in the top-right corner.
struct RecentWriteDaySheet: View {
    let dayGroup: RecentDayGroup
    let dayTitle: String
    let initialText: String
    let photosController: RecentPhotosController
    var videoPhotoIDs: Set<String> = []
    let onSave: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var text: String
    @State private var lastPersistedText: String
    @State private var hasEdited = false
    @State private var didExplicitlyFinish = false
    @State private var autosaveTask: Task<Void, Never>?
    @State private var sentTrigger = 0
    @FocusState private var isEditorFocused: Bool

    private static let previewTileSize = CGSize(width: 96, height: 96)

    init(
        dayGroup: RecentDayGroup,
        dayTitle: String,
        initialText: String,
        photosController: RecentPhotosController,
        videoPhotoIDs: Set<String> = [],
        onSave: @escaping (String) -> Void
    ) {
        self.dayGroup = dayGroup
        self.dayTitle = dayTitle
        self.initialText = initialText
        self.photosController = photosController
        self.videoPhotoIDs = videoPhotoIDs
        self.onSave = onSave
        _text = State(initialValue: initialText)
        _lastPersistedText = State(initialValue: initialText)
    }

    private var hasUnsavedEdits: Bool {
        hasEdited && text.trimmingCharacters(in: .whitespacesAndNewlines) != lastPersistedText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        PhoneSheet(dayTitle) {
            VStack(alignment: .leading, spacing: 16) {
                dayPhotosStrip
                editorCard
            }
        } leading: {
            PhoneGlassButton("Close", symbol: "xmark", iconOnly: true) {
                flushDraftIfNonEmpty()
                dismiss()
            }
            .accessibilityIdentifier("recent.writeDay.close")
        } trailing: {
            PhoneGlassButton("Done", glass: .prominent) {
                saveAndClose()
            }
            .accessibilityIdentifier("recent.writeDay.done")
        }
        .interactiveDismissDisabled(hasUnsavedEdits)
        .phoneFeedback(.memorySent, trigger: sentTrigger)
        .onAppear {
            isEditorFocused = true
        }
        .onChange(of: text) { (_: String, updated: String) in
            guard updated != lastPersistedText else { return }
            hasEdited = true
            scheduleAutosave()
        }
        .onChange(of: scenePhase) { (_: ScenePhase, phase: ScenePhase) in
            if phase != .active {
                flushDraftIfNonEmpty()
            }
        }
        .onDisappear {
            autosaveTask?.cancel()
            autosaveTask = nil
            if !didExplicitlyFinish {
                flushDraftIfNonEmpty()
            }
        }
    }

    private var dayPhotosStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(dayGroup.photos.prefix(12)) { (photo: RecentLocalPhoto) in
                    RecentPhotoTileView(
                        photo: photo,
                        size: Self.previewTileSize,
                        cornerRadius: PhoneRadius.thumbnail,
                        photosController: photosController,
                        isVideo: videoPhotoIDs.contains(photo.id)
                    )
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "count.photos", defaultValue: "\(dayGroup.totalCount) photos"))
        .accessibilityIdentifier("recent.writeDay.photos")
    }

    private var editorCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField(
                String(localized: "Write about this day…"),
                text: $text,
                axis: .vertical
            )
            .font(PaperType.memory)
            .foregroundStyle(Paper.ink)
            .lineLimit(5...12)
            .focused($isEditorFocused)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(
                Paper.well,
                in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous)
            )
            .accessibilityIdentifier("recent.writeDay.editor")
        }
    }

    private func scheduleAutosave() {
        autosaveTask?.cancel()
        autosaveTask = Task { @MainActor in
            try? await Task.sleep(for: PhoneActions.defaultAutosaveDelay)
            guard !Task.isCancelled else { return }
            flushDraftIfNonEmpty()
        }
    }

    private func flushDraftIfNonEmpty() {
        autosaveTask?.cancel()
        autosaveTask = nil
        let trimmed: String = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hasEdited, !trimmed.isEmpty, trimmed != lastPersistedText.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return
        }
        lastPersistedText = text
        onSave(text)
    }

    private func saveAndClose() {
        guard !didExplicitlyFinish else { return }
        autosaveTask?.cancel()
        autosaveTask = nil
        didExplicitlyFinish = true
        let trimmed: String = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let before: String = initialText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed != before, !trimmed.isEmpty {
            sentTrigger += 1
        }
        lastPersistedText = text
        onSave(text)
        dismiss()
    }
}

/// Writing sheet for a local iPhone Photos asset that is not yet part of a
/// shared chapter in `ChapterShelf`, so tapping any phone photo lets the person
/// write a memory immediately instead of hitting an empty shared-shelf lookup.
struct RecentLocalPhotoSheet: View {
    let photo: RecentLocalPhoto
    let initialText: String
    let photosController: RecentPhotosController
    var isVideo: Bool = false
    let onSave: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var text: String
    @State private var lastPersistedText: String
    @State private var hasEdited = false
    @State private var didExplicitlyFinish = false
    @State private var autosaveTask: Task<Void, Never>?
    @State private var sentTrigger = 0
    @FocusState private var isEditorFocused: Bool

    init(
        photo: RecentLocalPhoto,
        initialText: String,
        photosController: RecentPhotosController,
        isVideo: Bool = false,
        onSave: @escaping (String) -> Void
    ) {
        self.photo = photo
        self.initialText = initialText
        self.photosController = photosController
        self.isVideo = isVideo
        self.onSave = onSave
        _text = State(initialValue: initialText)
        _lastPersistedText = State(initialValue: initialText)
    }

    private var hasUnsavedEdits: Bool {
        hasEdited && text.trimmingCharacters(in: .whitespacesAndNewlines) != lastPersistedText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        let title: String = photo.date?.formatted(.dateTime.month(.abbreviated).day().hour().minute())
            ?? String(localized: "Recent")
        let previewHeight: CGFloat = isEditorFocused ? 132 : 220
        PhoneSheet(title) {
            VStack(alignment: .leading, spacing: 16) {
                GeometryReader { (proxy: GeometryProxy) in
                    RecentPhotoTileView(
                        photo: photo,
                        size: CGSize(width: max(120, proxy.size.width), height: previewHeight),
                        cornerRadius: PhoneRadius.photo,
                        photosController: photosController,
                        isVideo: isVideo
                    )
                }
                .frame(height: previewHeight)
                .animation(Motion.animation(Motion.quick, reduceMotion: reduceMotion), value: isEditorFocused)

                TextField(
                    String(localized: "Write a memory…"),
                    text: $text,
                    axis: .vertical
                )
                .font(PaperType.memory)
                .foregroundStyle(Paper.ink)
                .lineLimit(4...10)
                .focused($isEditorFocused)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .background(
                    Paper.well,
                    in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous)
                )
                .accessibilityIdentifier("recent.localPhoto.editor")
            }
        } leading: {
            PhoneGlassButton("Close", symbol: "xmark", iconOnly: true) {
                flushDraftIfNonEmpty()
                dismiss()
            }
            .accessibilityIdentifier("recent.localPhoto.close")
        } trailing: {
            PhoneGlassButton("Done", glass: .prominent) {
                saveAndClose()
            }
            .accessibilityIdentifier("recent.localPhoto.done")
        }
        .interactiveDismissDisabled(hasUnsavedEdits)
        .phoneFeedback(.memorySent, trigger: sentTrigger)
        .onAppear {
            if initialText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                isEditorFocused = true
            }
        }
        .onChange(of: text) { (_: String, updated: String) in
            guard updated != lastPersistedText else { return }
            hasEdited = true
            scheduleAutosave()
        }
        .onChange(of: scenePhase) { (_: ScenePhase, phase: ScenePhase) in
            if phase != .active {
                flushDraftIfNonEmpty()
            }
        }
        .onDisappear {
            autosaveTask?.cancel()
            autosaveTask = nil
            if !didExplicitlyFinish {
                flushDraftIfNonEmpty()
            }
        }
    }

    private func scheduleAutosave() {
        autosaveTask?.cancel()
        autosaveTask = Task { @MainActor in
            try? await Task.sleep(for: PhoneActions.defaultAutosaveDelay)
            guard !Task.isCancelled else { return }
            flushDraftIfNonEmpty()
        }
    }

    private func flushDraftIfNonEmpty() {
        autosaveTask?.cancel()
        autosaveTask = nil
        let trimmed: String = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hasEdited, !trimmed.isEmpty, trimmed != lastPersistedText.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return
        }
        lastPersistedText = text
        onSave(text)
    }

    private func saveAndClose() {
        guard !didExplicitlyFinish else { return }
        autosaveTask?.cancel()
        autosaveTask = nil
        didExplicitlyFinish = true
        let trimmed: String = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let before: String = initialText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed != before, !trimmed.isEmpty {
            sentTrigger += 1
        }
        lastPersistedText = text
        onSave(text)
        dismiss()
    }
}
