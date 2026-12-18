import MomentsCore
import SwiftUI

/// Native half-height iPhone sheet for rendering a chapter as a warm-paper editorial
/// story card (9:16 or 4:5, EXIF/GPS-free JPEG) and sharing via the system share sheet.
struct PhoneStoryCardSheet: View {
    let chapterTitle: String
    let coverPhotoID: String?
    let coverFocus: CoverFocus?
    let input: StoryCardInput

    @Environment(PhoneExportService.self) private var exportService
    @Environment(\.dismiss) private var dismiss

    @State private var options = StoryCardOptions()
    @State private var coverImage: CGImage?
    @State private var preview: CGImage?
    @State private var previewTask: Task<Void, Never>?
    @State private var previewGeneration: UInt64 = 0
    @State private var runner = PhoneTempExportRunner()

    private var model: StoryCardModel { StoryCardPlan.build(input: input, options: options) }

    var body: some View {
        PhoneNavigationSheet {
            PhoneSheetPage { VStack(alignment: .leading, spacing: 12) { previewSection; optionsSection } }
                .safeAreaInset(edge: .bottom) {
                    PhoneExportFooter(
                        isExporting: runner.isExporting, progressValue: nil, progressLabel: String(localized: "Preparing story card…", table: "Review"),
                        statusMessage: runner.statusText, isError: runner.isError, actionDisabled: coverImage == nil && coverPhotoID != nil,
                        privacyNote: PhoneExportStatus.privacyNote, actionTitle: String(localized: "Share Story Card…", table: "Review"),
                        actionID: "phone.storyCard.share", onAction: startExport, onStop: { runner.stop() }
                    )
                }
                .navigationTitle(Text("Make Story Card", tableName: "Review"))
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button(role: .close) { dismiss() }.accessibilityIdentifier("phone.storyCard.close") } }
                .accessibilityElement(children: .contain).accessibilityIdentifier("phone.storyCard.sheet")
        }
        .sheet(item: $runner.sharePayload, onDismiss: { runner.cleanupShare() }) { payload in PhoneShareActivityBridge(url: payload.url) { runner.cleanupShare() } }
        .task { await loadCover() }
        .onChange(of: options) { _, _ in schedulePreview() }
        .onDisappear { previewTask?.cancel(); runner.cancelAndCleanup() }
    }

    private var previewSection: some View {
        VStack(spacing: 10) {
            Picker(String(localized: "Layout", table: "Review"), selection: $options.aspect) {
                Text("9:16 Story", tableName: "Review").tag(StoryCardAspect.story9x16)
                Text("4:5 Print Card", tableName: "Review").tag(StoryCardAspect.print4x5)
            }
            .pickerStyle(.segmented).labelsHidden().accessibilityIdentifier("phone.storyCard.aspect")
            ZStack {
                if let preview {
                    Image(preview, scale: 2, label: Text("Story Card Preview", tableName: "Review")).resizable().aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: PhoneRadius.thumbnail, style: .continuous))
                        .shadow(color: Paper.shadow.opacity(0.16), radius: 8, y: 3)
                        .accessibilityIdentifier("phone.storyCard.preview")
                } else { WaitingIndicator() }
            }
            .frame(maxWidth: .infinity).frame(height: 196)
        }
        .padding(12).frame(maxWidth: .infinity)
        .background(Paper.well, in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous))
    }

    private var optionsSection: some View {
        VStack(spacing: 0) {
            PhoneExportRow(label: String(localized: "Highlight memory", table: "Review")) { Toggle("", isOn: $options.includesHighlightMemory).labelsHidden().disabled(!StoryCardPlan.hasAnyQuote(in: input, includePartner: options.includesPartnerWriting)).accessibilityLabel(Text("Highlight memory", tableName: "Review")).accessibilityIdentifier("phone.storyCard.highlight") }
            PhoneExportRowDivider()
            PhoneExportRow(label: String(localized: "Include partner’s memories", table: "Review")) { Toggle("", isOn: $options.includesPartnerWriting).labelsHidden().accessibilityLabel(Text("Include partner’s memories", tableName: "Review")).accessibilityIdentifier("phone.storyCard.partner") }
        }
        .phoneGroup().disabled(runner.isExporting)
    }

    private func loadCover() async {
        if let coverPhotoID { coverImage = await exportService.loadCGImage(for: coverPhotoID, longEdgePixels: 1_800) }
        guard !Task.isCancelled else { return }
        schedulePreview()
    }

    private func schedulePreview() {
        previewTask?.cancel(); previewGeneration &+= 1
        let gen = previewGeneration, currentModel = model, img = coverImage, focus = coverFocus
        previewTask = Task {
            let work = Task.detached(priority: .userInitiated) { () -> CGImage? in
                guard !Task.isCancelled else { return nil }
                return StoryCardRenderer.renderImage(currentModel, coverImage: img, coverFocus: focus, pixelWidth: 420)
            }
            let rendered = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, previewGeneration == gen else { return }
            preview = rendered
        }
    }

    private func startExport() {
        let currentModel = model, img = coverImage, focus = coverFocus
        let name = chapterTitle.isEmpty ? String(localized: "Make Story Card", table: "Review") : chapterTitle
        runner.start(fileName: name, ext: "jpg") { StoryCardRenderer.renderJPEG(currentModel, coverImage: img, coverFocus: focus) }
    }
}
