import Foundation

/// Pure direction-locking rules for one-finger horizontal drag-to-select on
/// the iPhone Moments grid, matching Apple Photos:
/// - Starting horizontally (beyond `minimumActivationDistance` with
///   `|dx| > |dy| * horizontalAngleRatio`) begins continuous range selection.
/// - Starting vertically yields immediately to the grid's vertical scrolling.
public enum MomentsGridSlideSelectPolicy {
    /// Whether a one-finger pan in selection mode should begin slide-selecting,
    /// yield to scrolling, or wait for more finger travel.
    public enum DirectionDecision: Equatable, Sendable {
        case undecided
        case slideSelect
        case scroll
    }

    /// Minimum finger travel in points before deciding direction.
    public static let minimumActivationDistance: Double = 6
    /// Horizontal travel must beat vertical travel by this factor (~41° from
    /// horizontal) to lock into one-finger slide selection rather than scroll.
    public static let horizontalAngleRatio: Double = 1.15

    public static func classify(
        translationX: Double,
        translationY: Double,
        velocityX: Double = 0,
        velocityY: Double = 0
    ) -> DirectionDecision {
        guard translationX.isFinite, translationY.isFinite,
              velocityX.isFinite, velocityY.isFinite else {
            return .undecided
        }
        let absTX: Double = abs(translationX)
        let absTY: Double = abs(translationY)
        let travel: Double = hypot(absTX, absTY)
        if travel >= minimumActivationDistance {
            return absTX > absTY * horizontalAngleRatio ? .slideSelect : .scroll
        }
        let absVX: Double = abs(velocityX)
        let absVY: Double = abs(velocityY)
        if max(absVX, absVY) >= 40 {
            return absVX > absVY * horizontalAngleRatio ? .slideSelect : .scroll
        }
        return .undecided
    }

    public static func shouldBeginSlideSelect(
        translationX: Double,
        translationY: Double,
        velocityX: Double,
        velocityY: Double
    ) -> Bool {
        classify(
            translationX: translationX,
            translationY: translationY,
            velocityX: velocityX,
            velocityY: velocityY
        ) == .slideSelect
    }

    /// Direction gate for UIKit's `gestureRecognizerShouldBegin(_:)`.
    /// Uses the real displacement since `touchesBegan` (`touchDelta`) first so
    /// a fast no-pause horizontal swipe never dies as `.undecided` on UIKit's
    /// first callback.
    public static func shouldBeginSlideSelect(
        touchDeltaX: Double,
        touchDeltaY: Double,
        translationX: Double,
        translationY: Double,
        velocityX: Double,
        velocityY: Double
    ) -> Bool {
        guard touchDeltaX.isFinite, touchDeltaY.isFinite,
              translationX.isFinite, translationY.isFinite,
              velocityX.isFinite, velocityY.isFinite else {
            return false
        }
        if hypot(touchDeltaX, touchDeltaY) >= 1 {
            return abs(touchDeltaX) > abs(touchDeltaY) * horizontalAngleRatio
        }
        if hypot(translationX, translationY) >= 1 {
            return abs(translationX) > abs(translationY) * horizontalAngleRatio
        }
        if max(abs(velocityX), abs(velocityY)) >= 1 {
            return abs(velocityX) > abs(velocityY) * horizontalAngleRatio
        }
        return false
    }
}

/// One continuous drag-selection pass across the ordered photo list (spanning
/// across chapter sections).
///
/// Matches Apple Photos:
/// - The starting tile's inverse state decides whether the entire gesture
///   selects or deselects.
/// - Moving across tiles sets the inclusive range `[anchor ... current]` to
///   `targetSelected` while restoring tiles outside that range to the
///   selection snapshot captured before the gesture started (dragging back
///   reverts tiles smoothly).
public struct MomentsGridDragSelectionSession: Equatable, Sendable {
    public let orderedIDs: [String]
    public let anchorIndex: Int
    public let targetSelected: Bool
    public let baselineSelection: Set<String>

    private let indexByID: [String: Int]

    public var anchorID: String { orderedIDs[anchorIndex] }

    public init?(
        orderedIDs: [String],
        anchorID: String,
        currentSelection: Set<String>
    ) {
        self.init(
            orderedIDs: orderedIDs,
            anchorID: anchorID,
            targetSelected: !currentSelection.contains(anchorID),
            baselineSelection: currentSelection
        )
    }

    private init?(
        orderedIDs: [String],
        anchorID: String,
        targetSelected: Bool,
        baselineSelection: Set<String>
    ) {
        var map: [String: Int] = [:]
        map.reserveCapacity(orderedIDs.count)
        for (index, id) in orderedIDs.enumerated() where map[id] == nil {
            map[id] = index
        }
        guard let anchor = map[anchorID] else { return nil }
        self.orderedIDs = orderedIDs
        self.indexByID = map
        self.anchorIndex = anchor
        self.targetSelected = targetSelected
        self.baselineSelection = baselineSelection
    }

    /// Rebases an in-flight drag session onto refreshed `orderedIDs` after a
    /// background sync or filter update: newly arrived photos enter the linear
    /// order immediately, deleted IDs are pruned from `baselineSelection` so
    /// they can never resurrect, and deleting the anchor itself ends the
    /// session cleanly (`nil`).
    public func rebased(orderedIDs newOrderedIDs: [String]) -> MomentsGridDragSelectionSession? {
        let valid = Set(newOrderedIDs)
        let prunedBaseline: Set<String> = baselineSelection.intersection(valid)
        return MomentsGridDragSelectionSession(
            orderedIDs: newOrderedIDs,
            anchorID: anchorID,
            targetSelected: targetSelected,
            baselineSelection: prunedBaseline
        )
    }

    public func selection(throughIndex rawIndex: Int) -> Set<String> {
        guard !orderedIDs.isEmpty else { return baselineSelection }
        let clamped: Int = min(max(rawIndex, 0), orderedIDs.count - 1)
        let lower: Int = min(anchorIndex, clamped)
        let upper: Int = max(anchorIndex, clamped)
        var next: Set<String> = baselineSelection
        if targetSelected {
            for index in lower...upper {
                next.insert(orderedIDs[index])
            }
        } else {
            for index in lower...upper {
                next.remove(orderedIDs[index])
            }
        }
        return next
    }

    public func selection(throughID photoID: String) -> Set<String>? {
        guard let index = indexByID[photoID] else { return nil }
        return selection(throughIndex: index)
    }
}

/// Edge auto-scrolling velocity rules while one-finger slide-selecting near
/// the top or bottom of the visible grid (36 pt hot zone, 120 ms soft-start
/// ramp from 90 pt/s up to 560 pt/s per P-Scrubber spec).
public enum MomentsGridAutoScrollPolicy {
    /// Distance in points from the visible top or bottom edge where
    /// auto-scrolling activates.
    public static let triggerMargin: Double = 36
    /// Gentle scroll speed (pt/s) when first entering the trigger margin.
    public static let minSpeed: Double = 90
    /// Peak steady-state scroll speed (pt/s) at or beyond the visible edge.
    public static let maxSpeed: Double = 560
    /// Soft-start duration (seconds) over which auto-scroll ramps smoothly
    /// from `minSpeed` to the depth-based steady speed so brushing an edge
    /// never overshoots rows.
    public static let softStartDuration: Double = 0.12
    /// Cap per-frame delta time so a dropped frame never leaps past rows.
    public static let maximumStepDuration: Double = 0.05

    /// Steady-state signed vertical scroll speed in points per second: negative
    /// scrolls toward the top, positive scrolls toward the bottom, `0` outside
    /// the edge zones.
    public static func velocity(
        touchY: Double,
        visibleMinY: Double,
        visibleMaxY: Double
    ) -> Double {
        guard touchY.isFinite, visibleMinY.isFinite, visibleMaxY.isFinite else {
            return 0
        }
        let span: Double = visibleMaxY - visibleMinY
        guard span > 1 else { return 0 }
        let effectiveMargin: Double = min(triggerMargin, span / 2)
        guard effectiveMargin > 0 else { return 0 }

        let topThreshold: Double = visibleMinY + effectiveMargin
        if touchY < topThreshold {
            let depth: Double = min(max((topThreshold - touchY) / effectiveMargin, 0), 1)
            return -(minSpeed + (maxSpeed - minSpeed) * depth)
        }
        let bottomThreshold: Double = visibleMaxY - effectiveMargin
        if touchY > bottomThreshold {
            let depth: Double = min(max((touchY - bottomThreshold) / effectiveMargin, 0), 1)
            return minSpeed + (maxSpeed - minSpeed) * depth
        }
        return 0
    }

    /// Soft-started signed vertical scroll speed in points per second: eases
    /// quadratically from `minSpeed` up to the steady-state depth speed over
    /// `softStartDuration` seconds (`0.12 s`) so brushing an edge never jumps
    /// straight to peak speed.
    public static func velocity(
        touchY: Double,
        visibleMinY: Double,
        visibleMaxY: Double,
        elapsedInHotZone: Double
    ) -> Double {
        let steady: Double = velocity(touchY: touchY, visibleMinY: visibleMinY, visibleMaxY: visibleMaxY)
        guard abs(steady) > 0 else { return 0 }
        guard softStartDuration > 0 else { return steady }
        let elapsed: Double = elapsedInHotZone.isFinite ? max(elapsedInHotZone, 0) : 0
        let progress: Double = min(elapsed / softStartDuration, 1)
        let ramp: Double = progress * progress
        let magnitude: Double = minSpeed + (abs(steady) - minSpeed) * ramp
        return steady < 0 ? -magnitude : magnitude
    }

    /// Advances `currentOffsetY` by `velocity * clampedDeltaTime`, staying
    /// within `[minOffsetY, maxOffsetY]`.
    public static func nextOffsetY(
        currentOffsetY: Double,
        velocity: Double,
        deltaTime: Double,
        minOffsetY: Double,
        maxOffsetY: Double
    ) -> Double {
        guard currentOffsetY.isFinite, velocity.isFinite, deltaTime.isFinite,
              minOffsetY.isFinite, maxOffsetY.isFinite, deltaTime > 0 else {
            return currentOffsetY
        }
        let upper: Double = max(minOffsetY, maxOffsetY)
        let dt: Double = min(deltaTime, maximumStepDuration)
        let proposed: Double = currentOffsetY + velocity * dt
        return min(max(proposed, minOffsetY), upper)
    }
}

/// Pure batch-action and selection-lifecycle helpers shared by the iPhone
/// Moments selection bar and unit tests.
public enum MomentsGridSelectionBatchPolicy {
    /// Mirrors Apple Photos' favorite action on a multi-selection: if any
    /// selected photo is not yet favorited, favoriting marks them all; only
    /// when every selected photo is already favorited does the action unfavorite
    /// them all.
    public static func targetFavoriteState(
        selectedIDs: Set<String>,
        favoriteIDs: Set<String>
    ) -> Bool {
        guard !selectedIDs.isEmpty else { return true }
        return !selectedIDs.allSatisfy { favoriteIDs.contains($0) }
    }

    /// Drops IDs that are no longer present after filtering, search, or sync.
    public static func prunedSelection(
        _ selectedIDs: Set<String>,
        validIDs: Set<String>
    ) -> Set<String> {
        selectedIDs.intersection(validIDs)
    }

    /// Automatically leaves "Show Selected" view once selection becomes empty
    /// so the user is never stranded on an empty screen.
    public static func resolvedShowSelectedOnly(
        _ current: Bool,
        selectedCount: Int
    ) -> Bool {
        selectedCount > 0 ? current : false
    }

    /// Selects every visible photo unless every visible photo is already
    /// selected, in which case clears the selection.
    public static func toggledSelectAll(
        currentSelection: Set<String>,
        allVisibleIDs: [String]
    ) -> Set<String> {
        let allSet = Set(allVisibleIDs)
        guard !allSet.isEmpty else { return [] }
        if allSet.isSubset(of: currentSelection) {
            return []
        }
        return allSet
    }
}
