import SwiftUI

/// Visual loading phase for an iPhone photo tile whose target pixels are not
/// yet on screen.
///
/// - ``loading(isFromCloud:)``: an async thumbnail load is in flight. Fast
///   local disk hits complete in a few milliseconds and never flash a spinner;
///   slower fetches reveal a quiet warm-paper breathing shimmer and, after
///   ``PhoneTileLoadingView/cloudIndicatorDelay`` (350 ms), a compact bottom-
///   trailing iCloud loading capsule pill.
/// - ``failed``: the async load finished without pixels (for example an offline
///   hotspot timeout or a Mac preview not uploaded yet). Renders a quiet
///   centered status glyph and optional retry affordance instead of a dead gray
///   slab.
enum PhoneTileLoadPhase: Equatable, Sendable {
    case loading(isFromCloud: Bool)
    case failed
}

/// Reusable 120Hz-friendly placeholder overlay for iPhone photo tiles.
///
/// Uses a single GPU-composited opacity breath over `Paper.well` (never a
/// per-frame `TimelineView`), respects `accessibilityReduceMotion`, delays the
/// iCloud capsule pill by 350 ms so local disk hits never flicker, and exposes
/// an optional lightweight retry pill for transient failures.
struct PhoneTileLoadingView: View {
    /// Delay before revealing the iCloud / loading capsule pill so fast local
    /// disk hits (~5 ms) never flash a spinner.
    static let cloudIndicatorDelay: Duration = .milliseconds(350)
    /// Duration of one half-cycle of the warm-paper breathing shimmer.
    static let shimmerDuration: Double = 1.15

    let phase: PhoneTileLoadPhase
    /// Set to `false` when the tile sits inside a `NavigationLink` and the
    /// parent places ``PhoneTileRetryButton`` as a sibling in a `ZStack` so
    /// tapping Retry never triggers navigation while tapping the tile still
    /// opens `WritingPage`.
    var showsRetryButton: Bool = true
    var onRetry: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPulsing = false
    @State private var showsDelayedIndicator = false

    var body: some View {
        ZStack {
            Paper.well

            switch phase {
            case .loading(let isFromCloud):
                if !reduceMotion {
                    Paper.raised
                        .opacity(isPulsing ? 0.36 : 0.04)
                        .allowsHitTesting(false)
                        .onAppear {
                            startPulse()
                        }
                } else if showsDelayedIndicator {
                    Image(systemName: isFromCloud ? "icloud.and.arrow.down" : "photo")
                        .font(.body)
                        .imageScale(.medium)
                        .foregroundStyle(Paper.muted.opacity(0.55))
                        .transition(.opacity)
                        .accessibilityHidden(true)
                }

            case .failed:
                VStack(spacing: 6) {
                    Image(systemName: onRetry != nil ? "arrow.clockwise.icloud" : "icloud.slash")
                        .font(.body)
                        .imageScale(.large)
                        .foregroundStyle(Paper.muted)
                        .accessibilityHidden(true)

                    if showsRetryButton, let onRetry {
                        PhoneTileRetryButton(action: onRetry)
                    } else {
                        Text("Not synced yet")
                            .font(.caption2)
                            .foregroundStyle(Paper.muted)
                            .lineLimit(2)
                            .minimumScaleFactor(0.85)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 10)
                    }
                }
                .accessibilityIdentifier("phone.tile.failed")
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if case .loading(let isFromCloud) = phase, showsDelayedIndicator {
                PhoneTileCloudPill(isFromCloud: isFromCloud, onPhoto: false)
                    .padding(8)
                    .transition(.opacity)
            }
        }
        .task(id: phase) {
            showsDelayedIndicator = false
            guard case .loading = phase else {
                isPulsing = false
                return
            }
            if !reduceMotion {
                startPulse()
            }
            try? await Task.sleep(for: Self.cloudIndicatorDelay)
            guard !Task.isCancelled else { return }
            withAnimation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)) {
                showsDelayedIndicator = true
            }
        }
        .accessibilityElement(children: showsRetryButton && onRetry != nil ? .contain : .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityIdentifier(phase == .failed ? "phone.tile.failed" : "phone.tile.loading")
    }

    private var accessibilityText: Text {
        switch phase {
        case .loading(let isFromCloud):
            Text(isFromCloud ? "Getting the original from iCloud" : "Loading")
        case .failed:
            Text("Not synced yet")
        }
    }

    private func startPulse() {
        isPulsing = false
        withAnimation(.easeInOut(duration: Self.shimmerDuration).repeatForever(autoreverses: true)) {
            isPulsing = true
        }
    }
}

/// Compact bottom-trailing capsule pill shown while a tile is pulling pixels
/// from iCloud (either over `Paper.well` or while sharpening an opportunistic
/// local micro-preview).
struct PhoneTileCloudPill: View {
    let isFromCloud: Bool
    var onPhoto: Bool = true

    var body: some View {
        HStack(spacing: 4) {
            if isFromCloud {
                Image(systemName: "icloud.and.arrow.down")
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
            ProgressView()
                .controlSize(.mini)
                .tint(onPhoto ? .white : Paper.muted)
        }
        .foregroundStyle(onPhoto ? .white : Paper.muted)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .modifier(PhoneTileCloudPillSurface(onPhoto: onPhoto))
        .allowsHitTesting(false)
        .accessibilityIdentifier("phone.tile.cloudPill")
    }
}

/// Delayed wrapper around ``PhoneTileCloudPill`` for tiles that already show
/// an opportunistic local micro-preview while upgrading to sharp pixels from
/// iCloud. Appears only if the upgrade takes longer than
/// ``PhoneTileLoadingView/cloudIndicatorDelay`` (350 ms).
struct PhoneTileUpgradingOverlay: View {
    let isUpgrading: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isVisible = false

    var body: some View {
        Group {
            if isUpgrading, isVisible {
                PhoneTileCloudPill(isFromCloud: true, onPhoto: true)
                    .padding(8)
                    .transition(.opacity)
            }
        }
        .task(id: isUpgrading) {
            isVisible = false
            guard isUpgrading else { return }
            try? await Task.sleep(for: PhoneTileLoadingView.cloudIndicatorDelay)
            guard !Task.isCancelled else { return }
            withAnimation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)) {
                isVisible = true
            }
        }
    }
}

/// Lightweight pill button that triggers an explicit tile retry without
/// interfering with tapping the tile itself to open `WritingPage`.
/// Keeps a compact visual capsule while expanding its invisible hit area to
/// the 44×44 pt HIG minimum (`PhoneMetrics.control`).
struct PhoneTileRetryButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Retry", systemImage: "arrow.clockwise")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Paper.ink)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Paper.raised, in: Capsule())
                .frame(minWidth: PhoneMetrics.control, minHeight: PhoneMetrics.control)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("phone.tile.retry")
    }
}

private struct PhoneTileCloudPillSurface: ViewModifier {
    let onPhoto: Bool

    func body(content: Content) -> some View {
        if onPhoto {
            content.glassEffect(PhoneGlass.onPhoto.glass(interactive: false), in: Capsule())
        } else {
            content.background(Paper.raised.opacity(0.92), in: Capsule())
        }
    }
}
