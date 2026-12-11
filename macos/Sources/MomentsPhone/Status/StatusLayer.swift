import MomentsCore
import SwiftUI

/// Floating notices laid over every page: currently offline (mock-up C6).
/// Syncing (C7) and update needed (C11) scroll with the Chapters list instead
/// (`StatusNoticeStack`). When nothing floats, nothing is drawn.
struct StatusLayer: View {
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
                .padding(.top, PhoneMetrics.control + 12)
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
                .preference(key: InlineStatusHostedKey.self, value: true)
        }
    }
}

/// Temporary host around `ChaptersPage` until U1 embeds `StatusNoticeStack()`
/// inside the Chapters scroll view. Once `ChaptersPage` mounts
/// `StatusNoticeStack()`, `InlineStatusHostedKey` disables this fallback
/// automatically so notices never appear twice.
struct ChaptersStatusHost<Content: View>: View {
    @ViewBuilder var content: Content
    @Environment(PhoneStatus.self) private var status
    @Environment(ChapterShelf.self) private var shelf
    @State private var hostsInlineStatus = false

    var body: some View {
        let isJoining: Bool = status.shelf(hasChapters: shelf.mayHoldChapters) == .joining
        let hasInlineNotices: Bool = !StatusNoticePresentation.inlineNotices(for: status.facts).isEmpty
        content
            .environment(\.inlineStatusInJoiningBanner, !hostsInlineStatus)
            .safeAreaInset(edge: .top, spacing: 0) {
                if !hostsInlineStatus && !isJoining && hasInlineNotices {
                    InlineStatusNoticeList(horizontalInset: PhoneMetrics.screenInset)
                        .padding(.vertical, 8)
                }
            }
            .onPreferenceChange(InlineStatusHostedKey.self) { (hosted: Bool) in
                hostsInlineStatus = hosted
            }
    }
}

/// Renders inline notices (`.updateNeeded`, `.syncing`) without setting
/// `InlineStatusHostedKey`, so fallback hosts never oscillate.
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

    var body: some View {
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

private struct InlineStatusHostedKey: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

extension EnvironmentValues {
    /// True while the placeholder Chapters page has not yet mounted
    /// `StatusNoticeStack()`, so `JoiningBanner` keeps inline notices ordered
    /// below it (joining above, syncing below).
    @Entry var inlineStatusInJoiningBanner: Bool = false
}

private extension StatusNotice {
    var statusIdentifier: String {
        StatusNoticePresentation.identifier(for: self)
    }
}
