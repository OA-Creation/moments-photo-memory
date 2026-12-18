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
    @State private var preview: CGImage?
    @State private var dragStart: CGPoint?
    @State private var isExporting = false
    @State private var statusText: String?
    @State private var isError = false
    @State private var sharePayload: PhoneSharePayload?
    @State private var exportTask: Task<Void, Never>?

    var body: some View {
        PhoneNavigationSheet {
            PhoneSheetPage { VStack(alignment: .leading, spacing: 12) { previewSection; optionsSection } }
                .safeAreaInset(edge: .bottom) { footerSection }
                .navigationTitle(Text("Make Postcard"))
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(role: .close) { dismiss() }.accessibilityIdentifier("phone.postcard.close")
                    }
                }
                .accessibilityElement(children: .contain).accessibilityIdentifier("phone.postcard.sheet")
        }
        .sheet(item: $sharePayload) { payload in PhoneShareActivityBridge(url: payload.url) { sharePayload = nil } }
        .task { await loadInitial() }
        .onChange(of: content) { _, _ in renderPreview() }
        .onChange(of: side) { _, _ in renderPreview() }
        .onChange(of: showDate) { _, _ in applyCaptions() }
        .onChange(of: showPlace) { _, _ in applyCaptions() }
        .onDisappear { exportTask?.cancel(); PhoneExportService.cleanupTemporaryFile(sharePayload?.url) }
    }

    private var previewSection: some View {
        VStack(spacing: 10) {
            Picker(String(localized: "Side"), selection: $side) {
                Text("Picture Side").tag(PostcardSide.front)
                Text("Message Side").tag(PostcardSide.back)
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

    private var optionsSection: some View {
        VStack(spacing: 0) {
            PhoneExportRow(label: String(localized: "Style")) {
                Picker(String(localized: "Style"), selection: $content.template) {
                    Text("Full Bleed").tag(PostcardTemplate.fullBleed)
                    Text("White Border").tag(PostcardTemplate.border)
                    Text("Note Strip").tag(PostcardTemplate.note)
                }
                .pickerStyle(.menu).labelsHidden().accessibilityIdentifier("phone.postcard.style")
            }
            PhoneExportRowDivider()
            PhoneExportRow(label: String(localized: "Date")) {
                Toggle("", isOn: $showDate).labelsHidden().disabled(date == nil)
                    .accessibilityLabel(Text("Date")).accessibilityIdentifier("phone.postcard.showDate")
            }
            PhoneExportRowDivider()
            PhoneExportRow(label: String(localized: "Place")) {
                Toggle("", isOn: $showPlace).labelsHidden().disabled(placeName == nil)
                    .accessibilityLabel(Text("Place")).accessibilityIdentifier("phone.postcard.showPlace")
            }
            PhoneExportRowDivider()
            VStack(alignment: .leading, spacing: 6) {
                Text("Message on the Back").font(.footnote).foregroundStyle(Paper.muted)
                TextField(String(localized: "This photo has no memories yet. Write a few lines, or leave it empty to write by hand."), text: $content.message, axis: .vertical)
                    .lineLimit(2...4).font(PaperType.memory).accessibilityIdentifier("phone.postcard.message")
                if !PostcardRenderer.messageFit(content.message).fitsCompletely {
                    Text("Too long to fit: the end will be cut off.").font(.caption).foregroundStyle(Paper.accent)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
        }
        .phoneGroup().disabled(isExporting)
    }

    private var footerSection: some View {
        PhoneExportFooter(
            isExporting: isExporting, progressValue: nil, progressLabel: String(localized: "Preparing postcard…", table: "Review"),
            statusMessage: statusText, isError: isError,
            privacyNote: String(localized: "148 × 105 mm · 3 mm bleed · 300 dpi · 2-page PDF", table: "Review") + "\n" + PhoneExportStatus.privacyNote,
            actionTitle: String(localized: "Share Postcard…", table: "Review"), actionDisabled: photo == nil, actionID: "phone.postcard.share",
            onAction: startExport, onStop: { exportTask?.cancel() }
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
        content.message = initialMessage; showDate = date != nil; showPlace = placeName != nil; applyCaptions()
        let loaded = await exportService.loadCGImage(for: photoID, longEdgePixels: 2_000)
        guard !Task.isCancelled else { return }
        photo = loaded
        if let loaded, loaded.height > loaded.width { content.orientation = .portrait }
        renderPreview()
    }

    private func applyCaptions() {
        content.dateText = showDate ? date?.formatted(.dateTime.year().month(.wide).day().locale(locale)) : nil
        content.placeText = showPlace ? placeName : nil
    }

    private func renderPreview() { preview = PostcardRenderer.previewImage(side, content, image: photo, pixelWidth: 520) }

    private func startExport() {
        guard let photo, !isExporting else { return }
        isExporting = true; statusText = nil; isError = false
        let snapshot = content
        exportTask = Task {
            let outcome = await PhoneExportService.runTempFileExport(fileName: String(localized: "Postcard"), ext: "pdf") {
                PostcardRenderer.pdfData(snapshot, image: photo)
            }
            isExporting = false
            switch outcome {
            case let .success(url): sharePayload = PhoneSharePayload(url: url)
            case let .failure(err): let r = PhoneExportStatus.failureMessage(for: err); statusText = r.message; isError = r.isError
            }
        }
    }
}
