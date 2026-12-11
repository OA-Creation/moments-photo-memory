import Foundation

/// Pure 120Hz math for the iPhone 3-page continuous horizontal pager
/// (`Recent ↔ Chapters ↔ Moments`) and its real-time scroll-progress floating
/// Liquid-Glass bottom bar (Item 111 · Approved `4A`).
///
/// Kept in `MomentsCore` with zero UIKit/SwiftUI dependency so both Linux CI
/// and iPhone unit tests verify LTR/RTL normalization, clamping, pill offset,
/// and foreground interpolation weights deterministically.
public enum PhoneTabPagerMath: Sendable {
    /// Minimum progress delta that commits an update to the isolated progress
    /// tracker, filtering sub-pixel floating-point noise while staying smooth
    /// at 120Hz.
    public static let progressEpsilon: Double = 0.0005

    /// Normalizes a horizontal paging scroll view's `contentOffset.x` into a
    /// continuous page progress in `[0.0, Double(max(pageCount - 1, 0))]`.
    ///
    /// - In LTR (`isRightToLeft == false`): page `0` sits at `offset = 0`,
    ///   page `N - 1` sits at `(N - 1) * pageWidth`.
    /// - In RTL (`isRightToLeft == true`): UIKit/SwiftUI lays page `0` at the
    ///   rightmost content X `(N - 1) * pageWidth` and page `N - 1` at `0`,
    ///   so raw offset is inverted to preserve semantic `0 → N - 1` progress.
    /// - Rubber-band overscroll beyond either edge clamps cleanly to `[0, max]`.
    public static func normalizedProgress(
        contentOffsetX: Double,
        contentInsetLeading: Double = 0,
        pageWidth: Double,
        pageCount: Int,
        isRightToLeft: Bool
    ) -> Double {
        let maxIndex = Double(max(pageCount - 1, 0))
        guard maxIndex > 0,
              pageWidth.isFinite,
              pageWidth > 1,
              contentOffsetX.isFinite,
              contentInsetLeading.isFinite else {
            return 0
        }
        let rawProgress: Double = (contentOffsetX + contentInsetLeading) / pageWidth
        let directional: Double = isRightToLeft ? (maxIndex - rawProgress) : rawProgress
        return min(max(directional, 0), maxIndex)
    }

    /// Computes the pure-GPU horizontal offset (`CGFloat` in `ZStack(alignment: .leading)`)
    /// for the bottom Liquid-Glass selection capsule driven directly by
    /// `progress ∈ [0, pageCount - 1]`.
    ///
    /// In SwiftUI, `ZStack(alignment: .leading)` anchors at the left edge in LTR
    /// and the right edge in RTL, while `.offset(x:)` always translates along
    /// the physical left-to-right axis — hence negative X in RTL.
    public static func pillOffsetX(
        progress: Double,
        slotWidth: Double,
        pageCount: Int,
        isRightToLeft: Bool
    ) -> Double {
        let maxIndex = Double(max(pageCount - 1, 0))
        guard maxIndex > 0,
              slotWidth.isFinite,
              slotWidth > 0,
              progress.isFinite else {
            return 0
        }
        let clamped: Double = min(max(progress, 0), maxIndex)
        let magnitude: Double = clamped * slotWidth
        return isRightToLeft ? -magnitude : magnitude
    }

    /// Continuous active weight in `[0.0, 1.0]` for tab at `index` given the
    /// current `progress`: `1.0` when centered on `index`, `0.5` halfway to an
    /// adjacent tab, and `0.0` at distance `>= 1.0`.
    public static func activeWeight(forTabIndex index: Int, progress: Double) -> Double {
        guard progress.isFinite else { return 0 }
        let distance: Double = abs(progress - Double(index))
        return max(0.0, min(1.0, 1.0 - distance))
    }

    /// Nearest discrete tab index for a continuous progress value, clamped to
    /// valid bounds `0 ..< pageCount`.
    public static func nearestTabIndex(forProgress progress: Double, pageCount: Int) -> Int {
        guard pageCount > 1, progress.isFinite else { return 0 }
        let rounded = Int(progress.rounded())
        return min(max(rounded, 0), pageCount - 1)
    }

    /// Canonical progress value for a discrete tab index, clamped to
    /// `[0.0, Double(max(pageCount - 1, 0))]`.
    public static func progress(forTabIndex index: Int, pageCount: Int) -> Double {
        let maxIndex: Int = max(pageCount - 1, 0)
        return Double(min(max(index, 0), maxIndex))
    }

    /// Returns true when `candidate` differs from `current` by at least
    /// `epsilon`, preventing redundant observable writes on idle sub-pixel
    /// jitter.
    public static func shouldCommitProgressUpdate(
        current: Double,
        candidate: Double,
        epsilon: Double = progressEpsilon
    ) -> Bool {
        guard current.isFinite, candidate.isFinite else { return false }
        return abs(current - candidate) >= epsilon
    }
}

/// Pure directional scroll-hysteresis state machine for the unified iOS 26
/// floating Liquid-Glass bottom tab bar across all 3 root pages
/// (`Recent`, `Chapters`, `Moments` — Item 111 Approved Scheme 1):
/// - Always expanded at or near the top (`scrollOffsetY <= 12pt`).
/// - Collapses into the bottom-left Liquid-Glass circle orb when scrolling
///   down past the top by more than `20pt`.
/// - Immediately re-expands anywhere mid-list on an upward scroll delta
///   exceeding `16pt` (no need to return to top), on reaching top, on tapping
///   the orb, or on swiping horizontally between tabs.
public struct PhoneTabBarScrollState: Equatable, Sendable {
    public static let topExpandedThreshold: Double = 12
    public static let collapseDeltaThreshold: Double = 20
    public static let expandDeltaThreshold: Double = 16
    public static let jitterEpsilon: Double = 0.5

    public private(set) var isCollapsed: Bool
    private var lastOffsetY: Double?
    private var anchorOffsetY: Double?
    private var lastDirection: Int = 0

    public init(isCollapsed: Bool = false) {
        self.isCollapsed = isCollapsed
    }

    /// Processes a vertical scroll offset (`0` at resting top; positive as
    /// older content scrolls up). Returns true when `isCollapsed` changed.
    @discardableResult
    public mutating func update(scrollOffsetY rawOffset: Double) -> Bool {
        guard rawOffset.isFinite else { return false }
        let offsetY: Double = max(0, rawOffset)
        let previousCollapsed: Bool = isCollapsed

        if offsetY <= Self.topExpandedThreshold {
            isCollapsed = false
            lastOffsetY = offsetY
            anchorOffsetY = offsetY
            lastDirection = 0
            return isCollapsed != previousCollapsed
        }

        guard let previous = lastOffsetY else {
            lastOffsetY = offsetY
            anchorOffsetY = offsetY
            lastDirection = 0
            return false
        }

        let step: Double = offsetY - previous
        guard abs(step) >= Self.jitterEpsilon else { return false }

        let direction: Int = step > 0 ? 1 : -1
        if direction != lastDirection {
            anchorOffsetY = previous
            lastDirection = direction
        }

        let anchor: Double = anchorOffsetY ?? previous
        let cumulativeDelta: Double = offsetY - anchor

        if !isCollapsed, direction > 0, cumulativeDelta > Self.collapseDeltaThreshold {
            isCollapsed = true
            anchorOffsetY = offsetY
        } else if isCollapsed, direction < 0, -cumulativeDelta > Self.expandDeltaThreshold {
            isCollapsed = false
            anchorOffsetY = offsetY
        }

        lastOffsetY = offsetY
        return isCollapsed != previousCollapsed
    }

    /// Immediately expands the tab bar (orb tap, horizontal tab drag, or tab
    /// change) and anchors hysteresis at the current scroll offset.
    @discardableResult
    public mutating func expand(atOffsetY rawOffset: Double? = nil) -> Bool {
        let previousCollapsed: Bool = isCollapsed
        isCollapsed = false
        if let rawOffset, rawOffset.isFinite {
            let clamped: Double = max(0, rawOffset)
            lastOffsetY = clamped
            anchorOffsetY = clamped
        } else {
            anchorOffsetY = lastOffsetY
        }
        lastDirection = 0
        return isCollapsed != previousCollapsed
    }

    /// Resets scroll tracking when switching active tabs while keeping the
    /// full 3-tab bar visible on entry.
    public mutating func resetForTabSwitch(initialOffsetY: Double? = nil) {
        isCollapsed = false
        if let initialOffsetY, initialOffsetY.isFinite {
            let clamped: Double = max(0, initialOffsetY)
            lastOffsetY = clamped
            anchorOffsetY = clamped
        } else {
            lastOffsetY = nil
            anchorOffsetY = nil
        }
        lastDirection = 0
    }
}
