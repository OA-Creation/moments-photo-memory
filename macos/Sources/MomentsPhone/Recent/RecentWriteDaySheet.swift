import MomentsCore
import SwiftUI

/// Pure decision rules for closing or committing a "Write about this day…" or
/// local-photo writing sheet (Product #14): unchanged drafts dismiss right
/// away, while unsaved changes ask a light native keep/discard question.
enum RecentWriteClosePolicy {
    enum CloseAction: Equatable {
        case dismissImmediately
        case askConfirmation
    }

    static func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func hasUnsavedChanges(draft: String, initial: String) -> Bool {
        normalized(draft) != normalized(initial)
    }

    static func canCommit(draft: String, initial: String) -> Bool {
        hasUnsavedChanges(draft: draft, initial: initial)
    }

    static func closeAction(draft: String, initial: String) -> CloseAction {
        hasUnsavedChanges(draft: draft, initial: initial) ? .askConfirmation : .dismissImmediately
    }

    static func shouldFlushOnBackground(draft: String, initial: String, didExplicitlyFinish: Bool) -> Bool {
        !didExplicitlyFinish && hasUnsavedChanges(draft: draft, initial: initial) && !normalized(draft).isEmpty
    }

    static func shouldPlaySentFeedback(draft: String, initial: String) -> Bool {
        let trimmed: String = normalized(draft)
        return !trimmed.isEmpty && trimmed != normalized(initial)
    }
}

/// Stage-2 "Write about this day…" sheet (mock-up B4): keeps this day's photos
/// visible at the top while the warm memory editor rises above the keyboard,
/// hosted inside the native `PhoneNavigationSheet` with a light keep/discard
/// confirmation when closing with unsaved words (Product #14).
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
    @State private var didExplicitlyFinish = false
    @State private var didBackgroundFlush = false
    @State private var showsCloseConfirmation = false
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
    }

    private var hasUnsavedChanges: Bool {
        RecentWriteClosePolicy.hasUnsavedChanges(draft: text, initial: initialText)
    }

    private var canCommit: Bool {
        RecentWriteClosePolicy.canCommit(draft: text, initial: initialText)
    }

    var body: some View {
        PhoneNavigationSheet {
            PhoneSheetPage {
                VStack(alignment: .leading, spacing: 16) {
                    dayPhotosStrip
                    editorCard
                }
            }
            .navigationTitle(dayTitle)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(role: .close) {
                        handleCloseTap()
                    }
                    .accessibilityIdentifier("recent.writeDay.close")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        saveAndClose()
                    }
                    .fontWeight(.semibold)
                    .disabled(!canCommit)
                    .accessibilityIdentifier("recent.writeDay.done")
                }
            }
        }
        .interactiveDismissDisabled(hasUnsavedChanges)
        .confirmationDialog(
            String(localized: "Keep what you wrote?", table: "Recent"),
            isPresented: $showsCloseConfirmation,
            titleVisibility: .visible
        ) {
            Button(String(localized: "Save Draft", table: "Recent")) {
                saveAndClose()
            }
            .accessibilityIdentifier("recent.writeDay.confirmSave")

            Button(String(localized: "Discard", table: "Recent"), role: .destructive) {
                discardAndClose()
            }
            .accessibilityIdentifier("recent.writeDay.confirmDiscard")

            Button(String(localized: "Keep Writing", table: "Recent"), role: .cancel) {}
                .accessibilityIdentifier("recent.writeDay.confirmKeepWriting")
        }
        .phoneFeedback(.memorySent, trigger: sentTrigger)
        .onAppear {
            isEditorFocused = true
        }
        .onChange(of: scenePhase) { (_: ScenePhase, phase: ScenePhase) in
            if phase == .background,
               RecentWriteClosePolicy.shouldFlushOnBackground(
                draft: text,
                initial: initialText,
                didExplicitlyFinish: didExplicitlyFinish
               )
            {
                didBackgroundFlush = true
                onSave(text)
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

    private func handleCloseTap() {
        switch RecentWriteClosePolicy.closeAction(draft: text, initial: initialText) {
        case .dismissImmediately:
            didExplicitlyFinish = true
            dismiss()
        case .askConfirmation:
            isEditorFocused = false
            showsCloseConfirmation = true
        }
    }

    private func discardAndClose() {
        guard !didExplicitlyFinish else { return }
        didExplicitlyFinish = true
        if didBackgroundFlush {
            onSave(initialText)
        }
        dismiss()
    }

    private func saveAndClose() {
        guard !didExplicitlyFinish else { return }
        didExplicitlyFinish = true
        if RecentWriteClosePolicy.shouldPlaySentFeedback(draft: text, initial: initialText) {
            sentTrigger += 1
        }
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
    @State private var didExplicitlyFinish = false
    @State private var didBackgroundFlush = false
    @State private var showsCloseConfirmation = false
    @State private var sentTrigger = 0
    @FocusState private var isEditorFocused: Bool

    /// Stable maximum decode height so keyboard focus transitions resize the
    /// preview smoothly without triggering a redundant thumbnail reload.
    private static let expandedPreviewHeight: CGFloat = 220
    private static let focusedPreviewHeight: CGFloat = 132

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
    }

    private var hasUnsavedChanges: Bool {
        RecentWriteClosePolicy.hasUnsavedChanges(draft: text, initial: initialText)
    }

    private var canCommit: Bool {
        RecentWriteClosePolicy.canCommit(draft: text, initial: initialText)
    }

    var body: some View {
        let title: String = photo.date?.formatted(.dateTime.month(.abbreviated).day().hour().minute())
            ?? String(localized: "Recent")
        let previewHeight: CGFloat = isEditorFocused ? Self.focusedPreviewHeight : Self.expandedPreviewHeight
        PhoneNavigationSheet {
            PhoneSheetPage {
                VStack(alignment: .leading, spacing: 16) {
                    GeometryReader { (proxy: GeometryProxy) in
                        RecentPhotoTileView(
                            photo: photo,
                            size: CGSize(width: max(120, proxy.size.width), height: Self.expandedPreviewHeight),
                            cornerRadius: PhoneRadius.photo,
                            photosController: photosController,
                            isVideo: isVideo
                        )
                        .frame(width: proxy.size.width, height: previewHeight)
                        .clipShape(RoundedRectangle(cornerRadius: PhoneRadius.photo, style: .continuous))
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
            }
            .navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(role: .close) {
                        handleCloseTap()
                    }
                    .accessibilityIdentifier("recent.localPhoto.close")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        saveAndClose()
                    }
                    .fontWeight(.semibold)
                    .disabled(!canCommit)
                    .accessibilityIdentifier("recent.localPhoto.done")
                }
            }
        }
        .interactiveDismissDisabled(hasUnsavedChanges)
        .confirmationDialog(
            String(localized: "Keep what you wrote?", table: "Recent"),
            isPresented: $showsCloseConfirmation,
            titleVisibility: .visible
        ) {
            Button(String(localized: "Save Draft", table: "Recent")) {
                saveAndClose()
            }
            .accessibilityIdentifier("recent.localPhoto.confirmSave")

            Button(String(localized: "Discard", table: "Recent"), role: .destructive) {
                discardAndClose()
            }
            .accessibilityIdentifier("recent.localPhoto.confirmDiscard")

            Button(String(localized: "Keep Writing", table: "Recent"), role: .cancel) {}
                .accessibilityIdentifier("recent.localPhoto.confirmKeepWriting")
        }
        .phoneFeedback(.memorySent, trigger: sentTrigger)
        .onAppear {
            if initialText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                isEditorFocused = true
            }
        }
        .onChange(of: scenePhase) { (_: ScenePhase, phase: ScenePhase) in
            if phase == .background,
               RecentWriteClosePolicy.shouldFlushOnBackground(
                draft: text,
                initial: initialText,
                didExplicitlyFinish: didExplicitlyFinish
               )
            {
                didBackgroundFlush = true
                onSave(text)
            }
        }
    }

    private func handleCloseTap() {
        switch RecentWriteClosePolicy.closeAction(draft: text, initial: initialText) {
        case .dismissImmediately:
            didExplicitlyFinish = true
            dismiss()
        case .askConfirmation:
            isEditorFocused = false
            showsCloseConfirmation = true
        }
    }

    private func discardAndClose() {
        guard !didExplicitlyFinish else { return }
        didExplicitlyFinish = true
        if didBackgroundFlush {
            onSave(initialText)
        }
        dismiss()
    }

    private func saveAndClose() {
        guard !didExplicitlyFinish else { return }
        didExplicitlyFinish = true
        if RecentWriteClosePolicy.shouldPlaySentFeedback(draft: text, initial: initialText) {
            sentTrigger += 1
        }
        onSave(text)
        dismiss()
    }
}
