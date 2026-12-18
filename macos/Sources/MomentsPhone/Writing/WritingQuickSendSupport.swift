import MomentsCore
import SwiftUI
import UIKit

/// Lock-protected boolean shared between `@MainActor` `WritingPage` and the background
/// `OnDemandFaceMatcher` actor so async face matches never overwrite manual recipient picks.
final class QuickSendManualFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var manual = false

    var isManual: Bool {
        lock.lock()
        defer { lock.unlock() }
        return manual
    }

    func setManual(_ value: Bool) {
        lock.lock()
        manual = value
        lock.unlock()
    }
}

/// Compact quick-send footer inside `WritingPage`'s typing capsule (behind `DailyCirclesFlag`):
/// displays on-device face-match preselect notice, group-photo degrade badge, and calm
/// 5-second undo / chapter-isolation reminder.
struct WritingQuickSendHintBar: View {
    let state: DailyQuickSendState

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if state.isAutoPreselected, !state.matchedPersonNames.isEmpty {
                let names = ListFormatter.localizedString(byJoining: state.matchedPersonNames)
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Paper.accent)
                        .accessibilityHidden(true)
                    Text("Matched \(names) on this device · Tap × to remove", tableName: "Recent")
                        .font(.caption)
                        .foregroundStyle(Paper.muted)
                        .lineLimit(2)
                }
                .accessibilityIdentifier("writing.quickSend.autoMatchHint")
            }

            HStack(spacing: 8) {
                if state.isDegradedGroupPhoto {
                    Text("Includes others · Tap Send", tableName: "Recent")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Paper.accent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Paper.accent.opacity(0.10), in: Capsule())
                        .accessibilityIdentifier("writing.quickSend.degradedBadge")
                } else if !state.showsCheckmark {
                    Text("5 s undo", tableName: "Recent")
                        .font(.caption)
                        .foregroundStyle(Paper.muted)
                }
                Spacer(minLength: 4)
                if !state.showsCheckmark {
                    Text("Not added to chapters", tableName: "Recent")
                        .font(.caption)
                        .foregroundStyle(Paper.muted)
                }
            }
        }
        .padding(.top, 2)
    }
}

/// Presents iOS's native `UIActivityViewController` for scrubbed 0-EXIF warm-paper
/// external share cards (WeChat / Messages / AirDrop) or iCloud circle invite links.
struct WritingExternalShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    let onComplete: () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in onComplete() }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// Identifies active circle sheet modal on `WritingPage`.
struct WritingCircleSheetPresentation: Identifiable, Equatable {
    let id = UUID()
    let mode: CircleManageSheet.Mode
}
