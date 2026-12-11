import MomentsCore
import SwiftUI

/// Floating notices laid over every page: currently offline (mock-up C6).
/// Syncing (C7) and update needed (C11) scroll with the Chapters list instead
/// (`StatusNoticeStack`). When nothing floats, nothing is drawn.
struct StatusLayer: View {
    var topPadding: CGFloat = PhoneMetrics.control + 12
    var bottomPadding: CGFloat = 0

    @Environment(PhoneStatus.self) private var status
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let notices: [StatusNotice] = StatusNoticePresentation.floatingNotices(for: status.facts)
        Group {
            if !notices.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(notices, id: \.statusIdentifier) { (notice: StatusNotice) in
                        if case .offline(let unsent) = notice {
                            OfflineNoticeBar(unsent: unsent)
                                .accessibilityIdentifier(notice.statusIdentifier)
                                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                        }
                    }
                }
                .padding(.horizontal, PhoneMetrics.screenInset)
                .padding(.top, topPadding)
                .padding(.bottom, bottomPadding)
            }
        }
        .animation(reduceMotion ? Motion.fadeIn : Motion.quick, value: notices)
        .allowsHitTesting(false)
    }
}

/// Inline status notices meant to be embedded at the top of the Chapters list
/// (below the page title and `JoiningBanner`, above chapter cards) so they
/// scroll with the chapters: syncing progress (C7) and update needed (C11).
/// Renders nothing when there is no inline notice to show.
struct StatusNoticeStack: View {
    var horizontalInset: CGFloat = 0
    @Environment(PhoneStatus.self) private var status

    var body: some View {
        if !StatusNoticePresentation.inlineNotices(for: status.facts).isEmpty {
            InlineStatusNoticeList(horizontalInset: horizontalInset)
        }
    }
}

/// Renders inline notices (`.updateNeeded`, `.syncing`).
struct InlineStatusNoticeList: View {
    var horizontalInset: CGFloat = 0

    @Environment(PhoneStatus.self) private var status
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL
    @State private var syncProgress = SyncProgressTracker()

    var body: some View {
        let notices: [StatusNotice] = StatusNoticePresentation.inlineNotices(for: status.facts)
        let syncingRemaining: Int? = StatusNoticePresentation.syncingRemaining(in: notices)
        Group {
            if !notices.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(notices, id: \.statusIdentifier) { (notice: StatusNotice) in
                        noticeView(for: notice)
                            .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                    }
                }
                .padding(.horizontal, horizontalInset)
            }
        }
        .animation(reduceMotion ? Motion.fadeIn : Motion.quick, value: notices)
        .onAppear {
            syncProgress.update(remaining: syncingRemaining)
        }
        .onChange(of: syncingRemaining) { (_: Int?, remaining: Int?) in
            syncProgress.update(remaining: remaining)
        }
    }

    @ViewBuilder
    private func noticeView(for notice: StatusNotice) -> some View {
        switch notice {
        case .updateNeeded:
            UpdateNeededNoticeCard { openTestFlight() }
                .accessibilityIdentifier(notice.statusIdentifier)
        case .syncing(let remaining):
            let fraction: Double = SyncProgressTracker.fraction(
                remaining: remaining,
                peak: max(syncProgress.peak, remaining)
            )
            SyncingNoticeBar(remaining: remaining, progress: fraction)
                .accessibilityIdentifier(notice.statusIdentifier)
        case .offline:
            EmptyView()
        }
    }

    private func openTestFlight() {
        let open = openURL
        open(PhoneExternalLinks.testFlightURL) { (accepted: Bool) in
            guard !accepted else { return }
            Task { @MainActor in
                open(PhoneExternalLinks.testFlightAppStoreURL)
            }
        }
    }
}

/// Floating frosted-glass notice while offline (mock-up C6).
private struct OfflineNoticeBar: View {
    let unsent: Int
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let isAccessibility: Bool = dynamicTypeSize.isAccessibilitySize
        Group {
            if isAccessibility {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: StatusNoticePresentation.symbolName(for: .offline(unsent: unsent)))
                            .font(.subheadline)
                            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                            .foregroundStyle(Paper.muted)
                            .accessibilityHidden(true)
                        Text("No connection")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Paper.ink)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if unsent > 0 {
                        Text(String(localized: "\(unsent) memories are saved on this iPhone and sync once you're online."))
                            .font(.footnote)
                            .foregroundStyle(Paper.muted)
                            .monospacedDigit()
                            .lineLimit(3)
                            .minimumScaleFactor(0.85)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: StatusNoticePresentation.symbolName(for: .offline(unsent: unsent)))
                        .font(.callout)
                        .foregroundStyle(Paper.muted)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("No connection")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Paper.ink)
                        // Counts go through String(localized:), as on the Mac: written
                        // as a counted Text key, the translation export read them as
                        // "%@" and missed the catalog's "%lld" entries.
                        if unsent > 0 {
                            Text(String(localized: "\(unsent) memories are saved on this iPhone and sync once you're online."))
                                .font(.footnote)
                                .foregroundStyle(Paper.muted)
                                .monospacedDigit()
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, isAccessibility ? 14 : 16)
        .padding(.vertical, isAccessibility ? 8 : 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(
            .regular.tint(Paper.raised.opacity(0.75)),
            in: RoundedRectangle(cornerRadius: PhoneRadius.card, style: .continuous)
        )
        .accessibilityElement(children: .contain)
    }
}

/// Frosted-glass progress bar during initial sync or a large batch (mock-up C7).
/// Quiet when nothing large is coming down.
private struct SyncingNoticeBar: View {
    let remaining: Int
    let progress: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: StatusNoticePresentation.symbolName(for: .syncing(remaining: remaining)))
                    .font(.subheadline)
                    .foregroundStyle(Paper.muted)
                    .accessibilityHidden(true)
                Text(String(localized: "Syncing, \(remaining) left"))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Paper.ink)
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
            }
            ProgressView(value: progress, total: 1.0)
                .progressViewStyle(.linear)
                .tint(Paper.accent)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(
            .regular.tint(Paper.raised.opacity(0.75)),
            in: RoundedRectangle(cornerRadius: PhoneRadius.card, style: .continuous)
        )
        .accessibilityElement(children: .contain)
    }
}

/// Frosted-glass notice card when another device synced a newer format
/// (mock-up C11). Reading and writing stay untouched underneath.
private struct UpdateNeededNoticeCard: View {
    let action: () -> Void

    var body: some View {
        PhoneNotice(
            "Update Moments to keep syncing",
            symbol: StatusNoticePresentation.symbolName(for: .updateNeeded),
            message: Text("A device is using a newer version of Moments. What you wrote is still on this iPhone and syncs after the update.")
        ) {
            PhoneActionButton("Update in TestFlight", kind: .prominent, size: .small, action: action)
                .accessibilityIdentifier("status.updateNeeded.action")
        }
    }
}

/// Small muted cloud mark placed under a memory written while offline that has
/// not synced yet (mock-up C6), for reading and writing pages to reuse.
struct UnsentMemoryMark: View {
    var body: some View {
        Label("Not synced yet", systemImage: "icloud.slash")
            .font(.footnote)
            .foregroundStyle(Paper.muted)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("status.unsent")
    }
}

private extension StatusNotice {
    var statusIdentifier: String {
        StatusNoticePresentation.identifier(for: self)
    }
}
