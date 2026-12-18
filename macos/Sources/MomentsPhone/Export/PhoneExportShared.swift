import MomentsCore
import SwiftUI
import UIKit

struct PhoneSharePayload: Identifiable { let id = UUID(); let url: URL }

/// Bridges `UIActivityViewController` and deletes the temp export file on completion/dismiss.
struct PhoneShareActivityBridge: UIViewControllerRepresentable {
    let url: URL
    let onFinish: () -> Void
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let vc = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        vc.completionWithItemsHandler = { _, _, _, _ in
            PhoneExportService.cleanupTemporaryFile(url)
            Task { @MainActor in onFinish() }
        }
        return vc
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// Shared cancellation-safe runner so Stop, dismiss, or errors never pop a late share sheet or leak temp files.
@MainActor
@Observable
final class PhoneTempExportRunner {
    var isExporting = false
    var progress: MemoryBookProgress?
    var statusText: String?
    var isError = false
    var sharePayload: PhoneSharePayload?
    private var activeShareURL: URL?
    private var exportTask: Task<Void, Never>?
    private var generation: UInt64 = 0

    func start(fileName: String, ext: String, render: @escaping @Sendable () throws -> Data?) {
        guard !isExporting else { return }
        cleanupShare(); generation &+= 1; let token = generation
        isExporting = true; progress = nil; statusText = nil; isError = false
        exportTask = Task { [weak self] in
            let outcome = await PhoneExportService.runTempFileExport(fileName: fileName, ext: ext, render: render)
            self?.finish(outcome, token: token)
        }
    }

    func startPDF(fileName: String, initialProgress: MemoryBookProgress, export: @escaping @Sendable (URL, @escaping @Sendable (MemoryBookProgress) -> Void) async throws -> URL) {
        guard !isExporting else { return }
        cleanupShare(); generation &+= 1; let token = generation
        isExporting = true; progress = initialProgress; statusText = nil; isError = false
        let report: @Sendable (MemoryBookProgress) -> Void = { [weak self] update in
            Task { @MainActor [weak self] in guard let self, self.generation == token, self.isExporting else { return }; self.progress = update }
        }
        exportTask = Task { [weak self] in
            let outcome = await PhoneExportService.runTempPDFExport(fileName: fileName) { try await export($0, report) }
            self?.finish(outcome, token: token)
        }
    }

    private func finish(_ outcome: Result<URL, Error>, token: UInt64) {
        guard !Task.isCancelled, generation == token else {
            if case let .success(url) = outcome { PhoneExportService.cleanupTemporaryFile(url) }; return
        }
        generation &+= 1; isExporting = false; progress = nil
        switch outcome {
        case let .success(url): activeShareURL = url; sharePayload = PhoneSharePayload(url: url)
        case let .failure(err): let r = PhoneExportStatus.failureMessage(for: err); statusText = r.message; isError = r.isError
        }
    }

    func stop() {
        generation &+= 1; exportTask?.cancel(); exportTask = nil
        guard isExporting else { return }
        isExporting = false; progress = nil
        let r = PhoneExportStatus.failureMessage(for: CancellationError()); statusText = r.message; isError = r.isError
    }

    func clearStatus() { statusText = nil; isError = false }
    func cleanupShare() { let url = sharePayload?.url ?? activeShareURL; sharePayload = nil; activeShareURL = nil; PhoneExportService.cleanupTemporaryFile(url) }
    func cancelAndCleanup() { generation &+= 1; exportTask?.cancel(); exportTask = nil; isExporting = false; progress = nil; cleanupShare() }
    func waitForExportForTesting() async { await exportTask?.value }
}

enum PhoneExportStatus {
    static func failureMessage(for error: Error) -> (message: String, isError: Bool) {
        error is CancellationError
            ? (String(localized: "Stopped. No half-finished file was left behind.", table: "Review"), false)
            : (String(localized: "Couldn’t prepare the file to share.", table: "Review"), true)
    }
    static var privacyNote: String { String(localized: "Generated on this iPhone. No camera EXIF or exact GPS coordinates are included.", table: "Review") }
    static func iOSPhotoCapNote(maxPhotos: Int = MemoryBookPlan.iOSMaxPhotos, omitted: Int) -> String {
        String(localized: "iPhone PDFs include up to \(maxPhotos) photos (\(omitted) more kept in your library). Export on Mac for the full book.", table: "Review")
    }
}

struct PhoneExportRow<Control: View>: View {
    let label: String
    @ViewBuilder let control: () -> Control
    var body: some View {
        HStack(spacing: 8) {
            Text(label).font(.body).foregroundStyle(Paper.ink).lineLimit(1).minimumScaleFactor(0.85)
            Spacer(minLength: 4)
            control().lineLimit(1)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }
}

struct PhoneExportRowDivider: View {
    var body: some View { Paper.line.frame(height: 0.5).padding(.horizontal, 14) }
}

/// Shared export footer pinned to the bottom of iPhone export sheets on opaque `Paper.raised`.
struct PhoneExportFooter: View {
    let isExporting: Bool
    let progressValue: Double?
    let progressLabel, statusMessage: String?
    let isError, actionDisabled: Bool
    let privacyNote, actionTitle, actionID: String
    let onAction, onStop: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            if isExporting {
                VStack(alignment: .leading, spacing: 6) {
                    if let progressValue {
                        ProgressView(value: min(max(progressValue, 0), 1), total: 1).tint(Paper.accent).accessibilityIdentifier("phone.export.progress")
                        if let progressLabel { Text(progressLabel).font(.footnote.monospacedDigit()).foregroundStyle(Paper.muted).lineLimit(1) }
                    } else { WaitingLine(text: progressLabel ?? String(localized: "Preparing PDF…", table: "Review")) }
                }
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(Paper.well, in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous))
                PhoneActionButton("Stop", kind: .plain, size: .small, action: onStop).accessibilityIdentifier("phone.export.stop")
            } else {
                if let statusMessage {
                    PaperStatus(isError ? .problem : .info, statusMessage).font(.footnote).frame(maxWidth: .infinity, alignment: .leading).accessibilityIdentifier("phone.export.status")
                }
                Text(privacyNote).font(.caption).foregroundStyle(Paper.muted).multilineTextAlignment(.center).frame(maxWidth: .infinity).fixedSize(horizontal: false, vertical: true)
                PhoneActionButton(actionTitle, kind: .prominent, size: .large, action: onAction).disabled(actionDisabled).accessibilityIdentifier(actionID)
            }
        }
        .padding(.horizontal, PhoneMetrics.screenInset).padding(.top, 8).padding(.bottom, 12)
        .background(Paper.raised)
        .overlay(alignment: .top) { Paper.line.frame(height: 0.5) }
    }
}

/// Compact warm-paper 2-page print spread preview shared by Chapter PDF and Year Recap PDF sheets.
struct PhoneSpreadPreview: View {
    let kicker, coverTitle, coverMeta, sampleHeading, pageBadge, summaryLine: String
    let coverPhotoID, sampleCaption, samplePhotoID: String?
    let sampleLines: [YearRecapPDFPreviewLine]
    let aspectRatio: CGFloat
    @Environment(PhoneThumbnails.self) private var thumbnails

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                miniPage {
                    VStack(spacing: 4) {
                        Text(verbatim: kicker).font(.caption2.monospacedDigit()).foregroundStyle(Paper.muted).lineLimit(1)
                        thumb(id: coverPhotoID); Spacer(minLength: 2)
                        Text(coverTitle).font(PaperType.heading).foregroundStyle(Paper.ink).lineLimit(1)
                        if !coverMeta.isEmpty { Text(coverMeta).font(.caption2).foregroundStyle(Paper.muted).lineLimit(1) }
                        Spacer(minLength: 0)
                    }
                }
                miniPage {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(sampleHeading).font(.caption.weight(.semibold)).foregroundStyle(Paper.ink).lineLimit(1)
                        if let sampleCaption, !sampleCaption.isEmpty { Text(sampleCaption).font(.caption2).foregroundStyle(Paper.muted).lineLimit(1) }
                        thumb(id: samplePhotoID)
                        ForEach(Array(sampleLines.prefix(2).enumerated()), id: \.offset) { _, line in
                            let sep = line.author.unicodeScalars.contains { (0x3040...0x9FFF).contains($0.value) } ? "：" : ": "
                            (Text(line.author + sep).foregroundStyle(line.isOwn ? Paper.accent : Paper.partner) + Text(line.text).foregroundStyle(Paper.ink)).font(.caption2).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        Text(verbatim: pageBadge).font(.caption2.monospacedDigit()).foregroundStyle(Paper.muted).frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
            }
            if !summaryLine.isEmpty { Text(summaryLine).font(.caption.monospacedDigit()).foregroundStyle(Paper.muted).lineLimit(1) }
        }
        .padding(10).frame(maxWidth: .infinity)
        .background(Paper.well, in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous))
    }

    private func miniPage<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content().padding(8).frame(maxWidth: .infinity).aspectRatio(aspectRatio, contentMode: .fit)
            .background(Paper.printPaper, in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
            .shadow(color: Paper.shadow.opacity(0.08), radius: 5, y: 2).environment(\.colorScheme, .light)
    }

    private func thumb(id: String?) -> some View {
        Color.clear.aspectRatio(4 / 3, contentMode: .fit)
            .overlay { if let id { PhoneSpreadThumb(photoID: id, thumbnails: thumbnails) } else { Rectangle().fill(Paper.well) } }
            .clipped().clipShape(RoundedRectangle(cornerRadius: PaperRadius.mark, style: .continuous))
    }
}

private struct PhoneSpreadThumb: View {
    let photoID: String
    let thumbnails: PhoneThumbnails
    @State private var image: ThumbnailImage?
    var body: some View {
        Group {
            if let image = image ?? thumbnails.bestCachedImage(for: photoID) { Image(uiImage: image).resizable().scaledToFill() }
            else { Rectangle().fill(Paper.well) }
        }
        .task(id: photoID) { image = await thumbnails.image(for: photoID, longEdgePixels: 320) }
    }
}
