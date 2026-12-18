import MomentsCore
import SwiftUI

/// Pure decision rules for closing or committing a "Write about this day…"
/// sheet (Product #14): unchanged drafts dismiss right away, while unsaved
/// changes ask a light native keep/discard question.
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

    static func shouldRestoreBaselineOnDismissWithoutCommit(didBackgroundFlush: Bool, didExplicitlyFinish: Bool) -> Bool {
        didBackgroundFlush && !didExplicitlyFinish
    }
}

/// Pure session state for `RecentWriteDaySheet` (Product #14). Freezes
/// `baseline` once when the sheet opens so parent re-renders after a
/// background safety flush never overwrite the pre-edit baseline, and tracks
/// whether a prior background flush must be rolled back when discarding or
/// dismissing back at baseline.
struct RecentWriteDraftSession: Equatable {
    enum CloseTapOutcome: Equatable {
        case askConfirmation
        case dismiss(restoreText: String?)
    }

    struct CommitOutcome: Equatable {
        let savedText: String
        let playsSentFeedback: Bool
    }

    let baseline: String
    var text: String
    private(set) var didExplicitlyFinish = false
    private(set) var didBackgroundFlush = false
    private(set) var uneditedSuggestionText: String?

    init(initialText: String) {
        self.baseline = initialText
        self.text = initialText
    }

    /// Applies an optional suggestion prefill into the editable draft without
    /// ever auto-saving it (even on backgrounding) until the user edits or
    /// explicitly saves.
    mutating func applySuggestionPrefill(_ prefill: JournalingSuggestionPrefill) {
        let merged: String = JournalingSuggestionDraftBuilder.merge(prefill: prefill, into: text)
        guard merged != text else { return }
        text = merged
        uneditedSuggestionText = merged
    }

    var hasUnsavedChanges: Bool {
        RecentWriteClosePolicy.hasUnsavedChanges(draft: text, initial: baseline)
    }

    var canCommit: Bool {
        RecentWriteClosePolicy.canCommit(draft: text, initial: baseline)
    }

    var closeAction: RecentWriteClosePolicy.CloseAction {
        RecentWriteClosePolicy.closeAction(draft: text, initial: baseline)
    }

    mutating func handleBackground() -> String? {
        if let uneditedSuggestionText, text == uneditedSuggestionText {
            return nil
        }
        guard RecentWriteClosePolicy.shouldFlushOnBackground(
            draft: text,
            initial: baseline,
            didExplicitlyFinish: didExplicitlyFinish
        ) else {
            return nil
        }
        didBackgroundFlush = true
        return text
    }

    mutating func handleCloseTap() -> CloseTapOutcome {
        switch closeAction {
        case .askConfirmation:
            return .askConfirmation
        case .dismissImmediately:
            let restore: String? = RecentWriteClosePolicy.shouldRestoreBaselineOnDismissWithoutCommit(
                didBackgroundFlush: didBackgroundFlush,
                didExplicitlyFinish: didExplicitlyFinish
            ) ? baseline : nil
            didExplicitlyFinish = true
            didBackgroundFlush = false
            return .dismiss(restoreText: restore)
        }
    }

    mutating func handleDiscard() -> String? {
        guard !didExplicitlyFinish else { return nil }
        let restore: String? = RecentWriteClosePolicy.shouldRestoreBaselineOnDismissWithoutCommit(
            didBackgroundFlush: didBackgroundFlush,
            didExplicitlyFinish: didExplicitlyFinish
        ) ? baseline : nil
        didExplicitlyFinish = true
        didBackgroundFlush = false
        return restore
    }

    mutating func handleCommit() -> CommitOutcome? {
        guard !didExplicitlyFinish else { return nil }
        didExplicitlyFinish = true
        didBackgroundFlush = false
        return CommitOutcome(
            savedText: text,
            playsSentFeedback: RecentWriteClosePolicy.shouldPlaySentFeedback(draft: text, initial: baseline)
        )
    }

    mutating func handleDisappear() -> String? {
        guard !hasUnsavedChanges,
              RecentWriteClosePolicy.shouldRestoreBaselineOnDismissWithoutCommit(
                didBackgroundFlush: didBackgroundFlush,
                didExplicitlyFinish: didExplicitlyFinish
              )
        else {
            return nil
        }
        didExplicitlyFinish = true
        didBackgroundFlush = false
        return baseline
    }
}

/// Stage-2 "Write about this day…" sheet (mock-up B4): keeps this day's photos
/// visible at the top while the warm memory editor rises above the keyboard,
/// hosted inside the native `PhoneNavigationSheet` with a light keep/discard
/// confirmation when closing with unsaved words (Product #14).
struct RecentWriteDaySheet: View {
    let dayGroup: RecentDayGroup
    let dayTitle: String
    let photosController: RecentPhotosController
    var videoPhotoIDs: Set<String> = []
    let onSave: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var session: RecentWriteDraftSession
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
        self.photosController = photosController
        self.videoPhotoIDs = videoPhotoIDs
        self.onSave = onSave
        _session = State(initialValue: RecentWriteDraftSession(initialText: initialText))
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
                    .disabled(!session.canCommit)
                    .accessibilityIdentifier("recent.writeDay.done")
                }
            }
        }
        .interactiveDismissDisabled(session.hasUnsavedChanges)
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
            if phase == .background, let flushed = session.handleBackground() {
                onSave(flushed)
            }
        }
        .onDisappear {
            if let restore = session.handleDisappear() {
                onSave(restore)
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
                text: $session.text,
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

            PhoneJournalingSuggestionsEntry(dayDate: dayGroup.date) { (prefill: JournalingSuggestionPrefill) in
                session.applySuggestionPrefill(prefill)
            }
        }
    }

    private func handleCloseTap() {
        switch session.handleCloseTap() {
        case .askConfirmation:
            isEditorFocused = false
            showsCloseConfirmation = true
        case .dismiss(let restoreText):
            if let restoreText {
                onSave(restoreText)
            }
            dismiss()
        }
    }

    private func discardAndClose() {
        if let restoreText = session.handleDiscard() {
            onSave(restoreText)
        }
        dismiss()
    }

    private func saveAndClose() {
        guard let outcome = session.handleCommit() else { return }
        if outcome.playsSentFeedback {
            sentTrigger += 1
        }
        onSave(outcome.savedText)
        dismiss()
    }
}

/// Centralised display rule and warm copy for the not-imported local photo
/// footnote (Product #32), kept in one policy for easy tweaks.
enum RecentNotImportedHintPolicy {
    static let isEnabled = true

    static func shouldShow(isImportedToLibrary: Bool, isEnabled: Bool = isEnabled) -> Bool {
        isEnabled && !isImportedToLibrary
    }

    static var message: String {
        String(
            localized: "Saved here for now — once imported on Mac, it merges into a chapter automatically.",
            table: "Recent"
        )
    }
}
