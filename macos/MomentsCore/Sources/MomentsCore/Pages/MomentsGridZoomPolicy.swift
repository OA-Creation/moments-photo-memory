import Foundation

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

/// Output produced by one pinch-scale sample inside `MomentsPinchSession`.
public struct MomentsPinchStepResult: Equatable, Sendable {
    /// Current active tier after processing this pinch sample.
    public let tier: MomentsGridZoomTier
    /// Every tier crossed during this update, in order (empty when no threshold was crossed).
    public let steppedTiers: [MomentsGridZoomTier]
    /// Bounded live visual scale factor applied to the grid while pinching (`1.0` at rest).
    public let interactiveScale: Double

    public init(
        tier: MomentsGridZoomTier,
        steppedTiers: [MomentsGridZoomTier],
        interactiveScale: Double
    ) {
        self.tier = tier
        self.steppedTiers = steppedTiers
        self.interactiveScale = interactiveScale
    }
}

/// Pure pinch-to-zoom thresholds, rubber-band scaling, and centroid-to-anchor
/// photo resolution for the iPhone Moments grid.
public enum MomentsGridZoomPolicy {
    /// Pinch-OUT relative scale (`>= 1.28`) zooms IN to fewer, larger columns (`9 → 5 → 3 → 1`).
    public static let zoomInThreshold: Double = 1.28
    /// Pinch-IN relative scale (`<= 0.76`) zooms OUT to more, denser columns (`1 → 3 → 5 → 9`).
    public static let zoomOutThreshold: Double = 0.76
    /// Subtle lower rubber-band bound for live visual feedback during pinch.
    public static let minInteractiveScale: Double = 0.92
    /// Subtle upper rubber-band bound for live visual feedback during pinch.
    public static let maxInteractiveScale: Double = 1.08
    /// Damping factor mapping relative pinch travel to live visual scale.
    public static let interactiveScaleGain: Double = 0.16
    /// Grace period (seconds) after a pinch ends during which accidental tile taps are ignored.
    public static let postPinchTapSuppressionInterval: TimeInterval = 0.14

    /// Computes a subtle, bounded rubber-band visual scale around `1.0` for live
    /// interactive pinch feedback.
    public static func interactiveScale(relativeScale: Double) -> Double {
        guard relativeScale.isFinite, relativeScale > 0 else { return 1.0 }
        let delta: Double = relativeScale - 1.0
        let raw: Double = 1.0 + delta * interactiveScaleGain
        return min(max(raw, minInteractiveScale), maxInteractiveScale)
    }

    /// Resolves the best anchor photo ID under the user's two-finger pinch
    /// centroid so column changes preserve the exact photo on screen.
    ///
    /// - Parameters:
    ///   - orderedPhotoIDs: Every displayed photo ID in visual grid order.
    ///   - visiblePhotoIDs: Photo IDs currently visible in the viewport.
    ///   - columnCount: Active grid column count before stepping.
    ///   - normalizedCentroidX: Pinch centroid X in `[0, 1]` (left → right).
    ///   - normalizedCentroidY: Pinch centroid Y in `[0, 1]` (top → bottom).
    public static func anchorPhotoID(
        orderedPhotoIDs: [String],
        visiblePhotoIDs: Set<String>,
        columnCount: Int,
        normalizedCentroidX: Double,
        normalizedCentroidY: Double
    ) -> String? {
        guard !orderedPhotoIDs.isEmpty else { return nil }
        let visibleOrdered: [String] = orderedPhotoIDs.filter { visiblePhotoIDs.contains($0) }
        guard !visibleOrdered.isEmpty else { return orderedPhotoIDs.first }
        if visibleOrdered.count == 1 {
            return visibleOrdered[0]
        }

        let clampedX: Double = normalizedCentroidX.isFinite ? min(max(normalizedCentroidX, 0), 1) : 0.5
        let clampedY: Double = normalizedCentroidY.isFinite ? min(max(normalizedCentroidY, 0), 1) : 0.5
        let cols: Int = max(1, columnCount)
        let rowCount: Int = (visibleOrdered.count + cols - 1) / cols

        let targetRow: Int = min(max(Int((clampedY * Double(max(rowCount - 1, 0))).rounded()), 0), rowCount - 1)
        let rowStart: Int = targetRow * cols
        let rowEnd: Int = min(rowStart + cols, visibleOrdered.count)
        let itemsInRow: Int = max(1, rowEnd - rowStart)
        let targetColumn: Int = min(max(Int((clampedX * Double(max(itemsInRow - 1, 0))).rounded()), 0), itemsInRow - 1)
        let resolvedIndex: Int = min(max(rowStart + targetColumn, 0), visibleOrdered.count - 1)
        return visibleOrdered[resolvedIndex]
    }
}

/// Deterministic state machine tracking a continuous two-finger pinch gesture on
/// the iPhone Moments grid. Resets its baseline scale at each threshold crossing
/// so one continuous wide pinch can traverse multiple tiers cleanly (for example
/// `scale >= 1.75` steps `9 → 5 → 3`) while emitting one step event per tier.
public struct MomentsPinchSession: Equatable, Sendable {
    public private(set) var tier: MomentsGridZoomTier
    public private(set) var baselineScale: Double = 1.0
    public private(set) var interactiveScale: Double = 1.0
    public private(set) var anchorPhotoID: String?
    public private(set) var isActive: Bool = false

    public init(tier: MomentsGridZoomTier = .defaultTier) {
        self.tier = tier
    }

    /// Syncs the session's resting tier with an external change (such as `9 → 5` tap).
    public mutating func syncTier(_ newTier: MomentsGridZoomTier) {
        tier = newTier
        if !isActive {
            baselineScale = 1.0
            interactiveScale = 1.0
        }
    }

    /// Starts a new two-finger pinch anchored on `anchorPhotoID`.
    public mutating func begin(tier: MomentsGridZoomTier, anchorPhotoID: String?) {
        self.tier = tier
        self.baselineScale = 1.0
        self.interactiveScale = 1.0
        self.anchorPhotoID = anchorPhotoID
        self.isActive = true
    }

    /// Processes a live gesture scale (`1.0` at gesture start) and returns any
    /// crossed tiers plus the updated bounded rubber-band visual scale.
    @discardableResult
    public mutating func update(scale rawScale: Double) -> MomentsPinchStepResult {
        guard isActive, rawScale.isFinite, rawScale > 0 else {
            return MomentsPinchStepResult(
                tier: tier,
                steppedTiers: [],
                interactiveScale: interactiveScale
            )
        }

        var crossed: [MomentsGridZoomTier] = []

        // Pinch OUT → zoom IN to fewer, larger columns (9 → 5 → 3 → 1).
        while let next = tier.zoomedIn,
              rawScale / baselineScale >= MomentsGridZoomPolicy.zoomInThreshold {
            tier = next
            baselineScale *= MomentsGridZoomPolicy.zoomInThreshold
            crossed.append(next)
        }

        // Pinch IN → zoom OUT to more, denser columns (1 → 3 → 5 → 9).
        while let next = tier.zoomedOut,
              rawScale / baselineScale <= MomentsGridZoomPolicy.zoomOutThreshold {
            tier = next
            baselineScale *= MomentsGridZoomPolicy.zoomOutThreshold
            crossed.append(next)
        }

        let relative: Double = rawScale / baselineScale
        interactiveScale = MomentsGridZoomPolicy.interactiveScale(relativeScale: relative)
        return MomentsPinchStepResult(
            tier: tier,
            steppedTiers: crossed,
            interactiveScale: interactiveScale
        )
    }

    /// Ends or cancels the active pinch gesture and restores resting visual scale.
    public mutating func end() {
        isActive = false
        baselineScale = 1.0
        interactiveScale = 1.0
    }
}
