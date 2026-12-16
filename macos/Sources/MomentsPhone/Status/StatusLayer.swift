import MomentsCore
import SwiftUI

/// Floating notices laid over every page: currently offline (mock-up C6).
/// Syncing (C7) and update needed (C11) scroll with the Chapters list instead
/// (`StatusNoticeStack`). When nothing floats, nothing is drawn.
struct StatusLayer: View {
    /// Minimum top offset when overlaid on pushed pages with a floating top bar
    /// (`ChapterReadPage`, `WritingPage`) so `OfflineNoticeBar` never overlaps
    /// navigation titles or controls.
    static let defaultOverlayTopPadding: CGFloat = PhoneMetrics.control + 20
    /// Extra top clearance under accessibility Dynamic Type sizes where
    /// collapsed navigation titles grow taller.
    static let accessibilityOverlayTopPadding: CGFloat = PhoneMetrics.control + 32

    var topPadding: CGFloat = StatusLayer.defaultOverlayTopPadding
    var bottomPadding: CGFloat = 0

    @Environment(PhoneStatus.self) private var status
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// Resolves safe top padding for `StatusLayer`:
    /// - Inset placement (root tabs inside `.safeAreaInset(edge: .top)`, where
    ///   `requested < PhoneMetrics.control`) keeps its compact padding because
    ///   SwiftUI already pushes content below the navigation title.
    /// - Overlay placement (pushed pages, where `requested >= PhoneMetrics.control`)
    ///   enforces full clearance below the top bar across standard and
    ///   accessibility Dynamic Type sizes.
    static func resolvedTopPadding(requested: CGFloat, isAccessibilitySize: Bool) -> CGFloat {
        guard requested >= PhoneMetrics.control else { return requested }
        let minimum: CGFloat = isAccessibilitySize ? accessibilityOverlayTopPadding : defaultOverlayTopPadding
        return max(requested, minimum)
    }

    var body: some View {
        let notices: [StatusNotice] = StatusNoticePresentation.floatingNotices(for: status.facts)
        let showsOtherAccount: Bool = status.isOtherAccount
        let showsJoinFailed: Bool = status.isJoinFailed
        let effectiveTopPadding: CGFloat = Self.resolvedTopPadding(
            requested: topPadding,
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
        )
        let animationKey = "\(notices)|\(showsOtherAccount)|\(showsJoinFailed)"
        Group {
            if !notices.isEmpty || showsOtherAccount || showsJoinFailed {
                VStack(alignment: .leading, spacing: 10) {
                    if showsOtherAccount {
                        OtherAccountNoticeBanner()
                            .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                            .allowsHitTesting(false)
                    }
                    if showsJoinFailed {
                        JoinFailedBanner(
                            reason: status.joinFailure,
                            isRetrying: status.isRetryingJoin,
                            onRetry: { Task { await status.retryJoining() } },
                            onDismiss: { status.dismissJoinFailure() }
                        )
                        .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                    }
                    ForEach(notices, id: \.statusIdentifier) { (notice: StatusNotice) in
                        if case .offline(let unsent) = notice {
                            OfflineNoticeBar(unsent: unsent)
                                .accessibilityIdentifier(notice.statusIdentifier)
                                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                                .allowsHitTesting(false)
                        }
                    }
                }
                .padding(.horizontal, PhoneMetrics.screenInset)
                .padding(.top, effectiveTopPadding)
                .padding(.bottom, bottomPadding)
            }
        }
        .animation(reduceMotion ? Motion.fadeIn : Motion.quick, value: animationKey)
    }
}

/// Inline status notices meant to be embedded at the top of the Chapters list
/// (below the page title and `JoiningBanner`, above chapter cards) so they
/// scroll with the chapters: syncing progress (C7) and update needed (C11).
/// Renders nothing when there is no inline notice to show.
struct StatusNoticeStack: View {
    var horizontalInset: CGFloat = 0
    var topPadding: CGFloat = 0
    @Environment(PhoneStatus.self) private var status

    var body: some View {
        let hasInlineNotices: Bool = !StatusNoticePresentation.inlineNotices(for: status.facts).isEmpty
        if hasInlineNotices || status.isInitialSyncInProgress {
            InlineStatusNoticeList(horizontalInset: horizontalInset)
                .padding(.top, topPadding)
        }
    }
}

/// Renders inline notices (`.updateNeeded`, `.syncing`, and indeterminate first-sync progress).
struct InlineStatusNoticeList: View {
    var horizontalInset: CGFloat = 0

    @Environment(PhoneStatus.self) private var status
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL
    @State private var syncProgress = SyncProgressTracker()

    var body: some View {
        let notices: [StatusNotice] = StatusNoticePresentation.inlineNotices(for: status.facts)
        let syncingRemaining: Int? = StatusNoticePresentation.syncingRemaining(in: notices)
        let showsIndeterminateSync: Bool = syncingRemaining == nil && status.isInitialSyncInProgress
        let animationKey = "\(notices)|\(showsIndeterminateSync)"
        Group {
            if !notices.isEmpty || showsIndeterminateSync {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(notices, id: \.statusIdentifier) { (notice: StatusNotice) in
                        noticeView(for: notice)
                            .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                    }
                    if showsIndeterminateSync {
                        SyncingNoticeBar(remaining: nil, progress: nil)
                            .accessibilityIdentifier("status.syncing")
                            .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                    }
                }
                .padding(.horizontal, horizontalInset)
            }
        }
        .animation(reduceMotion ? Motion.fadeIn : Motion.quick, value: animationKey)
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
            let channel: PhoneUpdateChannel = .current()
            UpdateNeededNoticeCard(buttonTitle: channel.buttonTitle) { openUpdate(channel) }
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

    private func openUpdate(_ channel: PhoneUpdateChannel) {
        let open = openURL
        open(channel.primaryURL) { (accepted: Bool) in
            guard !accepted else { return }
            Task { @MainActor in
                open(channel.fallbackURL)
            }
        }
    }
}

/// Distribution channel used by `UpdateNeededNoticeCard` so production App Store
/// builds open the App Store with accurate copy instead of hardcoded TestFlight
/// wording, while TestFlight release builds continue to open TestFlight.
enum PhoneUpdateChannel: Equatable {
    case appStore
    case testFlight

    static let appStoreUpdatesURL = URL(string: "itms-apps://apps.apple.com/updates")!
    static let appStoreWebURL = URL(string: "https://apps.apple.com")!

    static func current(
        receiptLastPathComponent: String? = Bundle.main.appStoreReceiptURL?.lastPathComponent,
        isDebugBuild: Bool = defaultIsDebugBuild
    ) -> PhoneUpdateChannel {
        if !isDebugBuild && receiptLastPathComponent == "sandboxReceipt" {
            return .testFlight
        }
        return .appStore
    }

    private static var defaultIsDebugBuild: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    var buttonTitle: String {
        switch self {
        case .appStore: String(localized: "Update in App Store")
        case .testFlight: String(localized: "Update in TestFlight")
        }
    }

    var primaryURL: URL {
        switch self {
        case .appStore: Self.appStoreUpdatesURL
        case .testFlight: PhoneExternalLinks.testFlightURL
        }
    }

    var fallbackURL: URL {
        switch self {
        case .appStore: Self.appStoreWebURL
        case .testFlight: PhoneExternalLinks.testFlightAppStoreURL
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

/// Frosted-glass banner shown when the phone switched to another Apple Account
/// mid-session so the user knows to close and reopen Moments.
private struct OtherAccountNoticeBanner: View {
    var body: some View {
        PhoneNotice(
            String(localized: "Apple Account changed", table: "Settings"),
            symbol: "person.crop.circle.badge.exclamationmark",
            message: Text(
                "Close and reopen Moments to switch libraries. Your previous local copy is kept safe.",
                tableName: "Settings"
            )
        ) {
            EmptyView()
        }
        .accessibilityIdentifier("status.otherAccount")
    }
}

/// Frosted-glass progress bar during initial sync or a large batch (mock-up C7).
/// Quiet when nothing large is coming down.
struct SyncingNoticeBar: View {
    let remaining: Int?
    let progress: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Leading sync symbol rotates only when Reduce Motion is off.
    static func rotatesLeadingSymbol(reduceMotion: Bool) -> Bool {
        !reduceMotion
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: StatusNoticePresentation.symbolName(for: .syncing(remaining: remaining ?? 0)))
                    .font(.subheadline)
                    .foregroundStyle(Paper.muted)
                    .symbolEffect(.rotate, options: .repeating, isActive: Self.rotatesLeadingSymbol(reduceMotion: reduceMotion))
                    .accessibilityHidden(true)
                if let remaining {
                    Text(String(localized: "Syncing, \(remaining) left"))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Paper.ink)
                        .monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Syncing your memories…", tableName: "Settings")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Paper.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let progress {
                ProgressView(value: progress, total: 1.0)
                    .progressViewStyle(.linear)
                    .tint(Paper.accent)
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

/// Frosted-glass notice card when another device synced a newer format
/// (mock-up C11). Reading and writing stay untouched underneath.
private struct UpdateNeededNoticeCard: View {
    let buttonTitle: String
    let action: () -> Void

    var body: some View {
        PhoneNotice(
            "Update Moments to keep syncing",
            symbol: StatusNoticePresentation.symbolName(for: .updateNeeded),
            message: Text("A device is using a newer version of Moments. What you wrote is still on this iPhone and syncs after the update.")
        ) {
            PhoneActionButton(buttonTitle, kind: .prominent, size: .small, action: action)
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
