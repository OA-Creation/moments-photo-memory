import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Action taken when a user taps a photo tile in the iPhone Moments grid.
///
/// Mirrors Apple Photos' native tap behaviour:
/// - In the dense 9-column mosaic (`9 列`), tapping a tile steps one tier down
///   to 5 columns (`9 → 5`) and scroll-anchors to that exact photo.
/// - In 5-, 3-, and 1-column views, tapping a tile opens `WritingPage` directly.
public enum MomentsGridTileTapAction: Equatable, Sendable {
    /// Step down from 9 columns to 5 columns and anchor the scroll view to `anchorPhotoID`.
    case stepDownToFiveColumns(anchorPhotoID: String)
    /// Open `WritingPage` directly for `photoID`.
    case openPhoto(photoID: String)
}

/// The four Apple-Photos-native column density tiers for the iPhone Moments tab
/// grid (`1 ↔ 3 ↔ 5 ↔ 9` columns).
public enum MomentsGridZoomTier: Int, CaseIterable, Equatable, Hashable, Codable, Sendable {
    /// Featured hero single-column cards (`1 列`).
    case oneColumn = 1
    /// Default everyday 3-column square grid (`3 列`).
    case threeColumns = 3
    /// Compact month-overview 5-column square grid (`5 列`).
    case fiveColumns = 5
    /// Dense Apple-Photos mosaic 9-column square grid (`9 列`).
    case nineColumns = 9

    /// Default tier on first launch and during UI tests.
    public static let defaultTier: MomentsGridZoomTier = .threeColumns

    /// `UserDefaults` key storing the chosen grid density tier on iPhone.
    public static let storageKey: String = "moments.phone.momentsGridZoomTier"

    /// Launch argument used by UI tests to guarantee a clean default start.
    public static let uiTestingLaunchArgument: String = "-MomentsUITesting"

    /// Number of square columns rendered in this tier.
    public var columnCount: Int { rawValue }

    /// Next more zoomed-in tier (pinch OUT → fewer, larger columns: `9 → 5 → 3 → 1`),
    /// or `nil` when already at `.oneColumn`.
    public var zoomedIn: MomentsGridZoomTier? {
        switch self {
        case .oneColumn: nil
        case .threeColumns: .oneColumn
        case .fiveColumns: .threeColumns
        case .nineColumns: .fiveColumns
        }
    }

    /// Next more zoomed-out tier (pinch IN → more, denser columns: `1 → 3 → 5 → 9`),
    /// or `nil` when already at `.nineColumns`.
    public var zoomedOut: MomentsGridZoomTier? {
        switch self {
        case .oneColumn: .threeColumns
        case .threeColumns: .fiveColumns
        case .fiveColumns: .nineColumns
        case .nineColumns: nil
        }
    }

    /// Steps one tier toward larger tiles (`zoomingIn == true`) or denser tiles
    /// (`zoomingIn == false`), clamping cleanly at `.oneColumn` and `.nineColumns`.
    public func stepped(zoomingIn: Bool) -> MomentsGridZoomTier {
        if zoomingIn {
            return zoomedIn ?? self
        }
        return zoomedOut ?? self
    }

    /// Resolves the strict Apple-Photos tap behaviour for `photoID` in this tier:
    /// `9 列` steps down to `5 列` anchored on `photoID`; `5`, `3`, and `1 列`
    /// open `photoID` directly.
    public func tapAction(for photoID: String) -> MomentsGridTileTapAction {
        switch self {
        case .nineColumns:
            return .stepDownToFiveColumns(anchorPhotoID: photoID)
        case .fiveColumns, .threeColumns, .oneColumn:
            return .openPhoto(photoID: photoID)
        }
    }

    /// Inter-item horizontal and vertical grid spacing in points.
    public var gridSpacing: Double {
        switch self {
        case .oneColumn: 12
        case .threeColumns: 4
        case .fiveColumns: 2
        case .nineColumns: 1.5
        }
    }

    /// Leading and trailing margin around the photo grid in points.
    public var horizontalInset: Double {
        switch self {
        case .oneColumn: 16
        case .threeColumns: 16
        case .fiveColumns: 2
        case .nineColumns: 0
        }
    }

    /// Vertical spacing between chapter sections in points (`PaperMetrics.steps`).
    public var sectionSpacing: Double {
        switch self {
        case .oneColumn, .threeColumns, .fiveColumns: 24
        case .nineColumns: 16
        }
    }

    /// Continuous corner radius in points (`PhoneRadius.photo` / `thumbnail` / `PaperRadius.mark` / `0`).
    public var cornerRadius: Double {
        switch self {
        case .oneColumn: 22
        case .threeColumns: 12
        case .fiveColumns: 4
        case .nineColumns: 0
        }
    }

    /// Target point side length for off-main-thread thumbnail decoding.
    /// At 3× display scale this yields:
    /// - `1 列`: `1080 × 1080 px`
    /// - `3 列`: `480 × 480 px`
    /// - `5 列`: `240 × 240 px`
    /// - `9 列`: `132 × 132 px`
    public var thumbnailTargetSidePoints: Double {
        switch self {
        case .oneColumn: 360
        case .threeColumns: 160
        case .fiveColumns: 80
        case .nineColumns: 44
        }
    }

    /// Whether the memory writer dot is shown on tiles in this tier.
    public var showsWriterDot: Bool {
        self != .nineColumns
    }

    /// Whether the top-trailing favorite heart is shown on tiles in this tier.
    public var showsFavoriteHeart: Bool {
        self != .nineColumns
    }

    /// Whether the bottom-trailing video/Live Photo badge is shown on tiles in this tier.
    public var showsMediaBadge: Bool {
        self != .nineColumns
    }

    /// Whether textual video durations are rendered inside the media badge.
    public var showsMediaDurationText: Bool {
        switch self {
        case .oneColumn, .threeColumns: true
        case .fiveColumns, .nineColumns: false
        }
    }

    /// Resolves the initial tier on launch from persisted storage while resetting
    /// cleanly to `.threeColumns` under `-MomentsUITesting`.
    public static func resolveInitialTier(
        storedRawValue: Int?,
        launchArguments: [String]
    ) -> MomentsGridZoomTier {
        if launchArguments.contains(uiTestingLaunchArgument) {
            return .defaultTier
        }
        guard let storedRawValue, let restored = MomentsGridZoomTier(rawValue: storedRawValue) else {
            return .defaultTier
        }
        return restored
    }
}


extension MomentsGridZoomTier {
    /// The side of one square tile, in points, on a grid `gridWidth` points
    /// wide: the width less the two insets and the gaps, shared by the
    /// columns.
    public func tileSide(gridWidth: Double) -> Double {
        let columns: Double = Double(columnCount)
        let usable: Double = gridWidth - 2 * horizontalInset - (columns - 1) * gridSpacing
        return max(usable / columns, 1)
    }
}

/// The numbers and rules of pinching the iPhone Moments grid (maple
/// 2026-12-12, as in Apple's Photos): the grid follows the fingers, and when
/// they lift it settles on the nearest of the four tiers.
public enum MomentsGridPinchPolicy {
    /// How far past the largest (one column) and smallest (nine columns)
    /// tile the fingers can still stretch the grid, as a share of that tile.
    public static let overshoot: Double = 0.15
    /// How far (a share of the tile) the fingers may close before the grid
    /// is laid out in a denser tier: until then the layout it has is drawn
    /// a little smaller, so a pinch that barely closes, or wavers about a
    /// tier, never lays the grid out again.
    public static let denserLayoutDamping: Double = 0.03
    /// A pinch still moving at least this fast (scale per second) when the
    /// fingers lift goes on to the next tier in its direction.
    public static let flickVelocity: Double = 0.6
    /// How far ahead (seconds) a moving pinch is projected when it settles.
    public static let flickProjection: Double = 0.3
    /// After a pinch, taps are ignored for this long (seconds) once the
    /// grid has settled, so lifting the second finger never opens a photo.
    public static let postPinchTapSuppressionInterval: TimeInterval = 0.14

    /// A soft limit: `excess` past a bound (as a share of the bound) gives
    /// way less and less, and never more than `limit`.
    public static func rubberBand(_ excess: Double, limit: Double = overshoot) -> Double {
        guard excess.isFinite, excess > 0, limit > 0 else { return 0 }
        return limit * (1 - 1 / (excess / limit + 1))
    }

    /// The tier whose tile is nearest `tileSide` (by ratio, so 1.5 times
    /// bigger and 1.5 times smaller are as far).
    public static func nearestTier(toTileSide tileSide: Double, gridWidth: Double) -> MomentsGridZoomTier {
        guard tileSide.isFinite, tileSide > 0 else { return .defaultTier }
        return MomentsGridZoomTier.allCases.min { (lhs: MomentsGridZoomTier, rhs: MomentsGridZoomTier) -> Bool in
            abs(log(tileSide / lhs.tileSide(gridWidth: gridWidth)))
                < abs(log(tileSide / rhs.tileSide(gridWidth: gridWidth)))
        } ?? .defaultTier
    }
}

/// One pinch on the iPhone Moments grid, from the fingers' scale to what the
/// grid shows.
///
/// The photo under the fingers grows and shrinks one to one with them. The
/// grid is laid out in the denser of the two tiers around that size and
/// scaled up to it, so it never shrinks below the screen and shows no empty
/// edges while the fingers move; past the one- and nine-column tiers it only
/// gives a little (`MomentsGridPinchPolicy.overshoot`). When the fingers
/// lift, `settledTier(velocity:)` says which tier to settle on.
public struct MomentsGridPinch: Equatable, Sendable {
    /// The tier when the pinch began.
    public let startTier: MomentsGridZoomTier
    /// The grid's width in points.
    public let gridWidth: Double
    /// The side, in points, the tile under the fingers has on screen now.
    public private(set) var tileSide: Double
    /// The tier the grid is laid out in while the fingers move.
    public private(set) var displayedTier: MomentsGridZoomTier

    public init(tier: MomentsGridZoomTier, gridWidth: Double) {
        startTier = tier
        self.gridWidth = gridWidth.isFinite && gridWidth > 0 ? gridWidth : 390
        tileSide = tier.tileSide(gridWidth: self.gridWidth)
        displayedTier = tier
    }

    /// How much `tier`'s layout is scaled to show the tile at `tileSide`.
    public func scale(for tier: MomentsGridZoomTier) -> Double {
        tileSide / tier.tileSide(gridWidth: gridWidth)
    }

    /// The scale of the displayed tier's layout: 1 or more, a little less
    /// only when stretched past the nine-column tier.
    public var displayScale: Double {
        scale(for: displayedTier)
    }

    /// Follows the fingers: `pinchScale` is the recognizer's scale, 1 when
    /// the pinch began. Returns whether the displayed tier changed.
    @discardableResult
    public mutating func update(pinchScale: Double) -> Bool {
        guard pinchScale.isFinite, pinchScale > 0 else { return false }
        let largest: Double = MomentsGridZoomTier.oneColumn.tileSide(gridWidth: gridWidth)
        let smallest: Double = MomentsGridZoomTier.nineColumns.tileSide(gridWidth: gridWidth)
        let raw: Double = startTier.tileSide(gridWidth: gridWidth) * pinchScale
        if raw > largest {
            tileSide = largest * (1 + MomentsGridPinchPolicy.rubberBand(raw / largest - 1))
        } else if raw < smallest {
            tileSide = smallest / (1 + MomentsGridPinchPolicy.rubberBand(smallest / raw - 1))
        } else {
            tileSide = raw
        }
        let next: MomentsGridZoomTier = Self.denserTier(around: tileSide, gridWidth: gridWidth)
        guard next != displayedTier else { return false }
        if next.columnCount > displayedTier.columnCount,
           tileSide >= displayedTier.tileSide(gridWidth: gridWidth) * (1 - MomentsGridPinchPolicy.denserLayoutDamping) {
            return false
        }
        displayedTier = next
        return true
    }

    /// The tier the grid settles on when the fingers lift, moving at
    /// `velocity` (scale per second, more than 0 when spreading): the
    /// nearest one, or, when the pinch is still moving quickly, the next
    /// one in its direction (never two tiers on).
    public func settledTier(velocity: Double) -> MomentsGridZoomTier {
        let resting: MomentsGridZoomTier = MomentsGridPinchPolicy.nearestTier(toTileSide: tileSide, gridWidth: gridWidth)
        guard velocity.isFinite, abs(velocity) >= MomentsGridPinchPolicy.flickVelocity else { return resting }
        let clamped: Double = min(max(velocity, -3), 3)
        let projected: Double = tileSide * exp(clamped * MomentsGridPinchPolicy.flickProjection)
        let flicked: MomentsGridZoomTier = MomentsGridPinchPolicy.nearestTier(toTileSide: projected, gridWidth: gridWidth)
        // `allCases` runs from the biggest tiles (one column) to the smallest.
        let tiers: [MomentsGridZoomTier] = MomentsGridZoomTier.allCases
        guard let from = tiers.firstIndex(of: resting), let to = tiers.firstIndex(of: flicked) else { return resting }
        let step: Int = min(max(to - from, -1), 1)
        return tiers[from + step]
    }

    /// The tier with the largest tiles that are still no bigger than
    /// `tileSide` (nine columns when every tile is bigger).
    static func denserTier(around tileSide: Double, gridWidth: Double) -> MomentsGridZoomTier {
        let fitting: [MomentsGridZoomTier] = MomentsGridZoomTier.allCases.filter { (tier: MomentsGridZoomTier) -> Bool in
            tier.tileSide(gridWidth: gridWidth) <= tileSide * (1 + 1e-9)
        }
        return fitting.min { (lhs: MomentsGridZoomTier, rhs: MomentsGridZoomTier) -> Bool in
            lhs.columnCount < rhs.columnCount
        } ?? .nineColumns
    }
}

/// Where things are on screen while the Moments grid is pinched: which
/// photo the fingers hold, and the scale and shift that keep it under them.
/// All points are in the window's coordinates.
public enum MomentsGridPinchGeometry {
    /// The photo under `point` among `frames` (the photos' frames as laid
    /// out, unscaled), else the nearest one; and where in it `point` falls,
    /// as a share of its width and height.
    public static func anchor(at point: CGPoint, frames: [String: CGRect]) -> (id: String, fraction: CGPoint)? {
        var best: (id: String, frame: CGRect, distance: CGFloat)?
        for (id, frame) in frames where frame.width > 0 && frame.height > 0 {
            let dx: CGFloat = max(frame.minX - point.x, 0, point.x - frame.maxX)
            let dy: CGFloat = max(frame.minY - point.y, 0, point.y - frame.maxY)
            let distance: CGFloat = dx * dx + dy * dy
            if let current = best {
                if distance < current.distance || (distance == current.distance && id < current.id) {
                    best = (id, frame, distance)
                }
            } else {
                best = (id, frame, distance)
            }
        }
        guard let best else { return nil }
        let fraction = CGPoint(
            x: (point.x - best.frame.minX) / best.frame.width,
            y: (point.y - best.frame.minY) / best.frame.height
        )
        return (best.id, fraction)
    }

    /// The point at `fraction` of `frame`.
    public static func point(at fraction: CGPoint, in frame: CGRect) -> CGPoint {
        CGPoint(x: frame.minX + fraction.x * frame.width, y: frame.minY + fraction.y * frame.height)
    }

    /// How far to scroll (points down) to bring `focusY` to `targetY`, kept
    /// within the scroll range `minOffset...maxOffset` from `offset`.
    public static func scrollAdjustment(
        focusY: CGFloat,
        targetY: CGFloat,
        offset: CGFloat,
        minOffset: CGFloat,
        maxOffset: CGFloat
    ) -> CGFloat {
        guard focusY.isFinite, targetY.isFinite, offset.isFinite else { return 0 }
        let wanted: CGFloat = offset + (focusY - targetY)
        let upper: CGFloat = max(minOffset, maxOffset)
        let clamped: CGFloat = min(max(wanted, minOffset), upper)
        return clamped - offset
    }

    /// The scale and shift, about `center`, that draw the point laid out at
    /// `focus` at `target` and scale everything around it by `scale`.
    /// A point `q` is drawn at `center + scale * (q - center) + translation`.
    public static func transform(
        focus: CGPoint,
        target: CGPoint,
        scale: CGFloat,
        center: CGPoint
    ) -> (scale: CGFloat, translation: CGPoint) {
        guard scale.isFinite, scale > 0 else { return (1, .zero) }
        let translation = CGPoint(
            x: (target.x - center.x) - scale * (focus.x - center.x),
            y: (target.y - center.y) - scale * (focus.y - center.y)
        )
        return (scale, translation)
    }
}
