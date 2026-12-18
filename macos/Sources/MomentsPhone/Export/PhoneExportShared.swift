import MomentsCore
import SwiftUI
import UIKit

struct PhoneSharePayload: Identifiable { let id = UUID(); let url: URL }

/// Bridges `UIActivityViewController` and deletes the temporary export file as soon as
/// sharing completes or is dismissed.
struct PhoneShareActivityBridge: UIViewControllerRepresentable {
    let url: URL
    let onFinish: () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in
            PhoneExportService.cleanupTemporaryFile(url)
            Task { @MainActor in onFinish() }
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

enum PhoneExportStatus {
    static func failureMessage(for error: Error) -> (message: String, isError: Bool) {
        error is CancellationError
            ? (String(localized: "Stopped. No half-finished file was left behind.", table: "Review"), false)
            : (String(localized: "Couldn’t prepare the file to share.", table: "Review"), true)
    }

    static var privacyNote: String {
        String(localized: "Generated on this iPhone. No camera EXIF or exact GPS coordinates are included.", table: "Review")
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

/// Shared export footer pinned to the bottom of iPhone export sheets: progress bar + Stop
/// during off-main rendering, status/privacy note, and the single prominent Share CTA.
struct PhoneExportFooter: View {
    let isExporting: Bool
    let progressValue: Double?
    let progressLabel: String?
    let statusMessage: String?
    let isError: Bool
    let privacyNote: String
    let actionTitle: String
    let actionDisabled: Bool
    let actionID: String
    let onAction: () -> Void
    let onStop: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            if isExporting {
                VStack(alignment: .leading, spacing: 6) {
                    if let progressValue {
                        ProgressView(value: min(max(progressValue, 0), 1), total: 1)
                            .tint(Paper.accent).accessibilityIdentifier("phone.export.progress")
                        if let progressLabel {
                            Text(progressLabel).font(.footnote.monospacedDigit()).foregroundStyle(Paper.muted).lineLimit(1)
                        }
                    } else {
                        WaitingLine(text: progressLabel ?? String(localized: "Preparing PDF…", table: "Review"))
                    }
                }
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(Paper.well, in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous))
                PhoneActionButton("Stop", kind: .plain, size: .small, action: onStop).accessibilityIdentifier("phone.export.stop")
            } else {
                if let statusMessage {
                    PaperStatus(isError ? .problem : .info, statusMessage)
                        .font(.footnote).frame(maxWidth: .infinity, alignment: .leading).accessibilityIdentifier("phone.export.status")
                }
                Text(privacyNote).font(.caption).foregroundStyle(Paper.muted)
                    .multilineTextAlignment(.center).frame(maxWidth: .infinity).fixedSize(horizontal: false, vertical: true)
                PhoneActionButton(actionTitle, kind: .prominent, size: .large, action: onAction)
                    .disabled(actionDisabled).accessibilityIdentifier(actionID)
            }
        }
        .padding(.horizontal, PhoneMetrics.screenInset).padding(.top, 8).padding(.bottom, 12)
        .background(Paper.raised.opacity(0.94))
    }
}
