import MomentsCore
import SwiftUI

/// Native half-height iPhone sheet for making a print-ready 2-page postcard PDF
/// from one photo, reusing Mac's `PostcardRenderer` and ending in the system share sheet.
struct PhonePostcardSheet: View {
    let photoID: String
    let date: Date?
    let placeName: String?
    let initialMessage: String

    @Environment(PhoneExportService.self) private var exportService
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale

    @State private var content = PostcardContent()
    @State private var showDate = true
    @State private var showPlace = true
    @State private var side = PostcardSide.front
    @State private var photo: CGImage?
    @State private var previewPhoto: CGImage?
    @State private var preview: CGImage?
    @State private var dragStart: CGPoint?
    @State private var messageFits = true
    @State private var previewTask: Task<Void, Never>?
    @State private var previewGeneration: UInt64 = 0
    @State private var runner = PhoneTempExportRunner()

    static func specLine(for orientation: PostcardOrientation, locale: Locale = .autoupdatingCurrent) -> String {
        let trim = PostcardRenderer.spec.trimSize(orientation)
        return String(localized: LocalizedStringResource("\(Int(trim.width)) × \(Int(trim.height)) mm · 3 mm bleed · 300 dpi · 2-page PDF", table: "Review", locale: locale))
    }

    var body: some View {
        PhoneNavigationSheet {
            PhoneSheetPage { VStack(alignment: .leading, spacing: 12) { previewSection; optionsSection } }
                .safeAreaInset(edge: .bottom) { footerSection }
                .navigationTitle(Text("Make Postcard"))
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button(role: .close) { dismiss() }.accessibilityIdentifier("phone.postcard.close") } }
                .accessibilityElement(children: .contain).accessibilityIdentifier("phone.postcard.sheet")
        }
        .sheet(item: $runner.sharePayload, onDismiss: { runner.cleanupShare() }) { payload in PhoneShareActivityBridge(url: payload.url) { runner.cleanupShare() } }
        .task { await loadInitial() }
        .onChange(of: content) { old, updated in
            if old.message != updated.message { messageFits = PostcardRenderer.messageFit(updated.message).fitsCompletely }
            schedulePreview(debounceMs: old.message != updated.message ? 60 : 16)
        }
        .onChange(of: side) { _, _ in schedulePreview(debounceMs: 0) }
        .onChange(of: showDate) { _, _ in applyCaptions() }
        .onChange(of: showPlace) { _, _ in applyCaptions() }
        .onDisappear { previewTask?.cancel(); runner.cancelAndCleanup() }
    }

    private var previewSection: some View {
        VStack(spacing: 10) {
            Picker(String(localized: "Side"), selection: $side) {
                Text("Picture Side").tag(PostcardSide.front); Text("Message Side").tag(PostcardSide.back)
            }
            .pickerStyle(.segmented).labelsHidden().accessibilityIdentifier("phone.postcard.side")
            ZStack {
                if let preview {
                    Image(preview, scale: 2, label: Text("Postcard Preview")).resizable().aspectRatio(contentMode: .fit)
                        .shadow(color: Paper.shadow.opacity(0.16), radius: 8, y: 3)
                        .gesture(dragToCrop, including: side == .front ? .all : .none)
                        .accessibilityIdentifier("phone.postcard.preview")
                } else { WaitingIndicator() }
            }
            .frame(maxWidth: .infinity).frame(height: 152)
            Text(side == .front ? String(localized: "Drag the photo to change the crop.")
                 : (content.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? String(localized: "An empty message prints as blank lines for handwriting.")
                    : String(localized: "Long messages are set in a smaller size.")))
                .font(.caption).foregroundStyle(Paper.muted).multilineTextAlignment(.center)
        }
        .padding(12).frame(maxWidth: .infinity)
        .background(Paper.well, in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous))
    }

    private var chosenStyle: String {
        switch content.template {
        case .fullBleed: String(localized: "Full Bleed")
        case .border: String(localized: "White Border")
        case .note: String(localized: "Note Strip")
        }
    }

    private var optionsSection: some View {
        VStack(spacing: 0) {
            PhoneExportRow(label: String(localized: "Style")) {
                PhoneExportMenu(label: String(localized: "Style"), chosen: chosenStyle, selection: $content.template, identifier: "phone.postcard.style") {
                    Text("Full Bleed").tag(PostcardTemplate.fullBleed); Text("White Border").tag(PostcardTemplate.border); Text("Note Strip").tag(PostcardTemplate.note)
                }
            }
            PhoneExportRowDivider()
            PhoneExportRow(label: String(localized: "Date")) { Toggle("", isOn: $showDate).labelsHidden().disabled(date == nil).accessibilityLabel(Text("Date")).accessibilityIdentifier("phone.postcard.showDate") }
            PhoneExportRowDivider()
            PhoneExportRow(label: String(localized: "Place")) { Toggle("", isOn: $showPlace).labelsHidden().disabled(placeName == nil).accessibilityLabel(Text("Place")).accessibilityIdentifier("phone.postcard.showPlace") }
            PhoneExportRowDivider()
            VStack(alignment: .leading, spacing: 6) {
                Text("Message on the Back").font(.footnote).foregroundStyle(Paper.muted)
                TextField(String(localized: "This photo has no memories yet. Write a few lines, or leave it empty to write by hand."), text: $content.message, axis: .vertical)
                    .lineLimit(2...4).font(PaperType.memory).accessibilityIdentifier("phone.postcard.message")
                if !messageFits { Text("Too long to fit: the end will be cut off.").font(.caption).foregroundStyle(Paper.accent) }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
        }
        .phoneGroup().disabled(runner.isExporting)
    }

    private var footerSection: some View {
        PhoneExportFooter(
            isExporting: runner.isExporting, progressValue: nil, progressLabel: String(localized: "Preparing postcard…", table: "Review"),
            statusMessage: runner.statusText, isError: runner.isError, actionDisabled: photo == nil,
            privacyNote: Self.specLine(for: content.orientation, locale: locale) + "\n" + PhoneExportStatus.privacyNote,
            actionTitle: String(localized: "Share Postcard…", table: "Review"), actionID: "phone.postcard.share",
            onAction: startExport, onStop: { runner.stop() }
        )
    }

    private var dragToCrop: some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { value in
                guard let photo else { return }
                let start = dragStart ?? content.focus; if dragStart == nil { dragStart = start }
                let mmPerPt = PostcardRenderer.spec.pageSize(content.orientation).width / 240
                let frame = PostcardFrontLayout(template: content.template, orientation: content.orientation).photo
                content.focus = PostcardCrop.focus(afterDragging: CGSize(width: value.translation.width * mmPerPt, height: value.translation.height * mmPerPt), from: start, imageSize: CGSize(width: photo.width, height: photo.height), frame: frame.size)
            }
            .onEnded { _ in dragStart = nil }
    }

    private func loadInitial() async {
        content.stampLabel = String(localized: "STAMP", table: "Review")
        content.message = initialMessage; messageFits = PostcardRenderer.messageFit(initialMessage).fitsCompletely
        showDate = date != nil; showPlace = placeName != nil; applyCaptions()
        guard let loaded = await exportService.loadCGImage(for: photoID, longEdgePixels: 2_000), !Task.isCancelled else { return }
        let small = await Task.detached(priority: .userInitiated) { PhoneExportService.downscaledPreview(loaded) }.value
        guard !Task.isCancelled else { return }
        photo = loaded; previewPhoto = small
        if loaded.height > loaded.width { content.orientation = .portrait }
        schedulePreview(debounceMs: 0)
    }

    private func applyCaptions() {
        content.dateText = showDate ? date?.formatted(.dateTime.year().month(.wide).day().locale(locale)) : nil
        content.placeText = showPlace ? placeName : nil
    }

    private func schedulePreview(debounceMs: UInt64) {
        previewTask?.cancel(); previewGeneration &+= 1
        let gen = previewGeneration, snapSide = side, snapContent = content, img = previewPhoto
        previewTask = Task {
            if debounceMs > 0 { try? await Task.sleep(for: .milliseconds(debounceMs)) }
            guard !Task.isCancelled else { return }
            let work = Task.detached(priority: .userInitiated) { () -> CGImage? in
                guard !Task.isCancelled else { return nil }
                return PostcardRenderer.previewImage(snapSide, snapContent, image: img, pixelWidth: 520)
            }
            let rendered = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, previewGeneration == gen else { return }
            preview = rendered
        }
    }

    private func startExport() {
        guard let photo else { return }
        let snapshot = content
        runner.start(fileName: String(localized: "Postcard"), ext: "pdf") { PostcardRenderer.pdfData(snapshot, image: photo) }
    }
}
