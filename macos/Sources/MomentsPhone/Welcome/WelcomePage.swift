import MomentsCore
import SwiftUI

/// Adaptive spacing and illustration metrics for `WelcomePage` so standard
/// Dynamic Type keeps the approved 168pt hero while AX1–AX5 Accessibility
/// Dynamic Type scales the paper plane down to 84pt and tightens vertical
/// rhythm to keep the iCloud sign-in guidance card above the fold (Item 85 A-23).
enum WelcomeLayoutMetrics {
    static let standardPaperPlaneSide: CGFloat = 168
    static let accessibilityPaperPlaneSide: CGFloat = 84

    static func paperPlaneSide(isAccessibilitySize: Bool) -> CGFloat {
        isAccessibilitySize ? accessibilityPaperPlaneSide : standardPaperPlaneSide
    }

    static func sectionSpacing(isAccessibilitySize: Bool) -> CGFloat {
        isAccessibilitySize ? 12 : 24
    }

    static func spacerMinLength(isAccessibilitySize: Bool) -> CGFloat {
        isAccessibilitySize ? 8 : 24
    }

    static func heroSpacing(isAccessibilitySize: Bool) -> CGFloat {
        isAccessibilitySize ? 8 : 12
    }

    static func planeBottomPadding(isAccessibilitySize: Bool) -> CGFloat {
        isAccessibilitySize ? 2 : 8
    }

    static func bottomPadding(isAccessibilitySize: Bool) -> CGFloat {
        isAccessibilitySize ? 12 : 24
    }
}

/// The first screen while this phone is signed out of iCloud (mock-up C1).
/// `PhoneStatus.entry` decides when it shows.
struct WelcomePage: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var isAccessibilitySize: Bool {
        dynamicTypeSize.isAccessibilitySize
    }

    var body: some View {
        let accessibility: Bool = isAccessibilitySize
        let spacerMin: CGFloat = WelcomeLayoutMetrics.spacerMinLength(isAccessibilitySize: accessibility)
        GeometryReader { (proxy: GeometryProxy) in
            ScrollView {
                VStack(spacing: WelcomeLayoutMetrics.sectionSpacing(isAccessibilitySize: accessibility)) {
                    Spacer(minLength: spacerMin)
                    hero
                    Spacer(minLength: spacerMin)
                    signInCard
                }
                .padding(.horizontal, PhoneMetrics.screenInset)
                .padding(.bottom, WelcomeLayoutMetrics.bottomPadding(isAccessibilitySize: accessibility))
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background { WelcomeWarmGlow() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("welcome.signIn")
    }

    private var hero: some View {
        let accessibility: Bool = isAccessibilitySize
        return VStack(spacing: WelcomeLayoutMetrics.heroSpacing(isAccessibilitySize: accessibility)) {
            WelcomePaperPlane(
                animated: true,
                side: WelcomeLayoutMetrics.paperPlaneSide(isAccessibilitySize: accessibility)
            )
            .padding(.bottom, WelcomeLayoutMetrics.planeBottomPadding(isAccessibilitySize: accessibility))
            Text("Moments")
                .font(PaperType.hero)
                .foregroundStyle(Paper.ink)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Text("Write down the stories behind your photos, together")
                .font(.callout)
                .foregroundStyle(Paper.muted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, PhoneMetrics.textInset - PhoneMetrics.screenInset)
        }
    }

    private var signInCard: some View {
        PhoneNotice(
            "Sign in to iCloud first",
            symbol: "icloud.slash",
            message: Text(
                "Open Settings, tap the top row to sign in to your Apple Account, then come back to Moments and your memories will appear automatically.",
                tableName: "Settings"
            )
        )
        .accessibilityIdentifier("welcome.signIn.guide")
    }
}

/// The Chapters page when this account shares nothing yet and the library
/// holds no chapter (mock-up C2). When own-zone sync is active, explains that
/// personal chapters sync automatically from the Mac on the same iCloud
/// account alongside partner invite links.
struct NoSharedChaptersView: View {
    /// On the Chapters page: whoever has no chapter yet can still join a
    /// friend's.
    var showsFriends = false
    @Environment(PhoneStatus.self) private var status: PhoneStatus?
    @Environment(PhoneRouter.self) private var router: PhoneRouter?

    private var showsOwnZoneGuidance: Bool {
        status?.ownZoneActive == true
    }

    private var canOpenSharingSettings: Bool {
        router != nil && status?.canStartSharing == true
    }

    var body: some View {
        VStack(spacing: 0) {
            if status != nil {
                StatusNoticeStack(horizontalInset: PhoneMetrics.screenInset, topPadding: 8)
            }
            GeometryReader { (proxy: GeometryProxy) in
                ScrollView {
                    VStack(spacing: 16) {
                        Spacer(minLength: 24)
                        WelcomePaperPlane(animated: false, side: 108)
                        VStack(spacing: 10) {
                            Text(showsOwnZoneGuidance ? "No chapters yet" : "No shared chapters yet")
                                .font(PaperType.title)
                                .foregroundStyle(Paper.ink)
                                .multilineTextAlignment(.center)
                                .accessibilityAddTraits(.isHeader)
                            Text(
                                showsOwnZoneGuidance
                                    ? String(localized: "Open Moments on your Mac with the same iCloud account to sync your library automatically, or start sharing here to invite your partner.", table: "Settings")
                                    : String(localized: "Choose chapters and invite your partner on your Mac or this iPhone to view photos and write memories together.", table: "Settings")
                            )
                                .font(.callout)
                                .foregroundStyle(Paper.muted)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                            if canOpenSharingSettings {
                                PhoneActionButton(
                                    String(localized: "Go to sharing settings", table: "Settings"),
                                    kind: showsOwnZoneGuidance ? .plain : .prominent,
                                    size: .small
                                ) {
                                    router?.showSharingSettings()
                                }
                                .padding(.top, 4)
                                .accessibilityIdentifier("chapters.noShared.openSharingSettings")
                            }
                        }
                        Rectangle()
                            .fill(Paper.line)
                            .frame(height: 1)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .accessibilityHidden(true)
                        Text("Did your partner invite you? Open the link they sent on this iPhone to join.")
                            .font(.callout)
                            .foregroundStyle(Paper.muted)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 24)
                        if showsFriends, FriendChaptersHost.shared.isShown {
                            FriendChaptersSection()
                                .padding(.bottom, 32)
                        }
                    }
                    .padding(.horizontal, PhoneMetrics.textInset)
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .background(Paper.canvas.ignoresSafeArea())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chapters.noShared")
    }
}

/// Over the Chapters page while an accepted invitation brings the shared
/// chapters in for the first time (mock-up C3).
struct JoiningBanner: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.subheadline)
                .foregroundStyle(Paper.muted)
                .symbolEffect(.rotate, options: .repeating, isActive: !reduceMotion)
                .accessibilityHidden(true)
            Text("Joining the shared chapters. The photos appear here in a moment.")
                .font(.subheadline)
                .foregroundStyle(Paper.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(
            .regular.tint(Paper.raised.opacity(0.75)),
            in: RoundedRectangle(cornerRadius: PhoneRadius.card, style: .continuous)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chapters.joining")
        .padding(.horizontal, PhoneMetrics.screenInset)
        .padding(.vertical, 8)
    }
}

/// Shown when accepting a share invitation failed, with a plain-language reason,
/// a one-tap retry action, and a dismiss action for expired links.
struct JoinFailedBanner: View {
    let reason: String?
    var isRetrying: Bool = false
    let onRetry: () -> Void
    let onDismiss: () -> Void

    private var messageText: Text {
        if let reason, !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return Text(verbatim: reason)
        }
        return Text("Check your connection and try again.", tableName: "Settings")
    }

    var body: some View {
        PhoneNotice(
            String(localized: "Couldn't join the shared chapters", table: "Settings"),
            symbol: "exclamationmark.triangle",
            message: messageText
        ) {
            PhoneActionButton("Try Again", kind: .prominent, size: .small, action: onRetry)
                .disabled(isRetrying)
                .opacity(isRetrying ? 0.6 : 1)
                .accessibilityIdentifier("chapters.joinFailed.retry")
            PhoneActionButton("Close", kind: .plain, size: .small, action: onDismiss)
                .disabled(isRetrying)
                .accessibilityIdentifier("chapters.joinFailed.dismiss")
        }
        .accessibilityIdentifier("chapters.joinFailed")
    }
}

/// A quiet static placeholder card for chapters still arriving while joining
/// a share (mock-up C3). Ready for the Chapters page to place below cards
/// already loaded; no shimmer animation (motion spec section 6.5).
struct JoiningPlaceholderCard: View {
    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            ZStack {
                placeholderPrint
                    .rotationEffect(.degrees(-5))
                    .offset(x: -4, y: -2)
                placeholderPrint
                    .rotationEffect(.degrees(4))
                    .offset(x: 4, y: 2)
                placeholderPrint
            }
            .frame(width: 96, height: 76)

            VStack(alignment: .leading, spacing: 10) {
                Capsule()
                    .fill(Paper.well)
                    .frame(width: 72, height: 12)
                Capsule()
                    .fill(Paper.well)
                    .frame(maxWidth: 132)
                    .frame(height: 20)
                Capsule()
                    .fill(Paper.well)
                    .frame(width: 64, height: 12)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .phoneCard()
        .accessibilityHidden(true)
    }

    private var placeholderPrint: some View {
        let shape = RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous)
        return RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous)
            .fill(Paper.well)
            .padding(4)
            .background(Paper.printPaper, in: shape)
            .shadow(color: Paper.shadow.opacity(0.08), radius: 3, y: 2)
    }
}

/// The paper plane artwork drawn straight on paper (no icon tile), matching
/// mock-ups C1 and C2. Plays the shared 1-second `PaperPlaneIntro` arrival
/// once when `animated` is true and Reduce Motion is off.
private struct WelcomePaperPlane: View {
    let animated: Bool
    let side: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var startedAt: Date?
    @State private var finished = false

    private var artwork: PaperPlaneArtwork {
        colorScheme == .dark ? .dark : .light
    }

    private var isStill: Bool {
        !animated || reduceMotion || finished
    }

    var body: some View {
        let art: PaperPlaneArtwork = artwork
        TimelineView(.animation(paused: isStill)) { timeline in
            let frame: PaperPlaneIntro.Frame = PaperPlaneIntro.frame(at: elapsed(at: timeline.date))
            Canvas { context, size in
                art.draw(frame, in: &context, size: size)
            }
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
        .task {
            guard animated, !reduceMotion else { return }
            startedAt = .now
            try? await Task.sleep(for: .seconds(PaperPlaneIntro.duration))
            guard !Task.isCancelled else { return }
            finished = true
        }
    }

    private func elapsed(at date: Date) -> Double {
        if isStill { return PaperPlaneIntro.duration }
        guard let startedAt else { return 0 }
        return date.timeIntervalSince(startedAt)
    }
}

/// Soft warm glow behind the first-launch paper plane (mock-up C1), drawn
/// strictly from the `Paper` palette so both light and dark appearances stay
/// in tune with the paper canvas.
private struct WelcomeWarmGlow: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let night: Bool = colorScheme == .dark
        ZStack {
            Paper.canvas
            RadialGradient(
                colors: [
                    Paper.rule.opacity(night ? 0.22 : 0.45),
                    Color.clear,
                ],
                center: UnitPoint(x: 0.25, y: 0.16),
                startRadius: 16,
                endRadius: 280
            )
            RadialGradient(
                colors: [
                    Paper.accent.opacity(night ? 0.16 : 0.15),
                    Color.clear,
                ],
                center: UnitPoint(x: 0.78, y: 0.26),
                startRadius: 20,
                endRadius: 300
            )
        }
        .ignoresSafeArea()
    }
}
