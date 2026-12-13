import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Where the grid's scroll view stands when the pinch needs to scroll it:
/// its offset and the range the offset may take (points, down positive).
public struct MomentsGridScrollRange: Equatable, Sendable {
    public var offset: Double
    public var minOffset: Double
    public var maxOffset: Double

    public init(offset: Double, minOffset: Double, maxOffset: Double) {
        self.offset = offset
        self.minOffset = minOffset
        self.maxOffset = maxOffset
    }
}

/// Everything one pinch on the iPhone Moments grid decides, from the first
/// two fingers to the grid at rest, without UIKit: the app feeds it what
/// happens (`begin`, `follow`, `frameReported`, `release`, `timeout`,
/// `springEnded`, `interrupt`) and carries out the effects it returns, in
/// order. `drawing` says how the grid is drawn whenever an effect asks.
///
/// The page is asked to lay the grid out in a tier (`layout`) and the photo
/// under the fingers then reports where it is in that layout
/// (`frameReported`); until it does, `isAwaitingReport` is true. When the pinch ends the page always settles in the tier
/// it was last asked for, and when the photo has not reported yet the page
/// scrolls it under the fingers itself (`Effect.settled`), so a pinch that
/// ends early never sends the grid back to an older tier or far away.
public struct MomentsGridPinchSession: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        /// No pinch.
        case idle
        /// The fingers are on the glass.
        case following
        /// The fingers lifted; waiting for the photo under them to report
        /// its place in the tier the grid settles on.
        case settling
        /// The scale springs back to 1.
        case springing
    }

    public enum Effect: Equatable, Sendable {
        /// A pinch began on the grid.
        case began
        /// The fingers began closing: warm the denser tiers' pictures,
        /// nearest the photo under the fingers first.
        case warm(anchorPhotoID: String?)
        /// Lay the grid out in `tier`, scrolling `anchorPhotoID` to about
        /// `anchorY` (0 top, 1 bottom of the grid's viewport) without
        /// animation.
        case layout(tier: MomentsGridZoomTier, anchorPhotoID: String, anchorY: Double)
        /// Have every tile on screen report where it is again.
        case remeasure
        /// Scroll the grid down by `delta` points (at once).
        case scroll(by: Double)
        /// Draw the grid as `drawing` says, at once.
        case draw
        /// The grid scrolled by `delta` while springing: shift the spring
        /// so nothing on screen moves.
        case shiftSpring(by: Double)
        /// Spring the drawing back to unscaled (`move`), then report
        /// `springEnded`.
        case spring
        /// Draw the grid unscaled, at once.
        case resetDrawing
        /// Call `timeout` after `MomentsGridPinchSession.settleTimeout`.
        case startTimeout
        case cancelTimeout
        /// The pinch is over and the grid rests in `tier`. When
        /// `anchorPhotoID` is set, the page scrolls it to about `anchorY`
        /// (0 top, 1 bottom of the viewport), since its place in `tier` was
        /// never reported.
        case settled(
            tier: MomentsGridZoomTier,
            startTier: MomentsGridZoomTier,
            anchorPhotoID: String?,
            anchorY: Double
        )
    }

    /// How the grid is drawn now: the point laid out at `focus` drawn at
    /// `fingers`, everything around it scaled by `scale`.
    public struct Drawing: Equatable, Sendable {
        public var scale: Double
        public var focus: CGPoint
        public var fingers: CGPoint
    }

    /// How long (seconds) the fingers may be up before the grid settles in
    /// the tier asked for without the photo under them reporting.
    public static let settleTimeout: Double = 0.35
    /// How often a spring is corrected for the lazy grid's late heights.
    public static let maxSpringCorrections: Int = 4
    /// How often the tiles are asked to report again when the photo under
    /// the fingers reported a place between two layouts.
    public static let maxLayoutRetries: Int = 2

    public private(set) var phase: Phase = .idle
    public private(set) var pinch: MomentsGridPinch?
    /// The tier the page was last asked to lay the grid out in.
    public private(set) var pageTier: MomentsGridZoomTier = .defaultTier
    /// The tier the photo under the fingers last reported a place in: the
    /// layout `focus` and `drawing` are measured in.
    public private(set) var layoutTier: MomentsGridZoomTier = .defaultTier
    /// Whether the page was asked for a layout the photo under the fingers
    /// has not reported a place in yet.
    public private(set) var isAwaitingReport = false
    /// The photo under the fingers and where in it they are.
    public private(set) var anchorID: String?
    public private(set) var anchorFraction: CGPoint = .zero
    /// Where the point under the fingers is laid out (window points).
    public private(set) var focus: CGPoint = .zero
    /// Where the fingers are (window points).
    public private(set) var fingers: CGPoint = .zero
    /// The tiles' frames reported in the current layout, the implausible
    /// ones left out.
    public private(set) var frames: [String: CGRect] = [:]
    private var viewport: CGRect = .zero
    private var hasWarmed = false
    private var springCorrections = 0
    private var layoutRetries = 0

    public init() {}

    public var isActive: Bool { phase != .idle }

    public var drawing: Drawing {
        let scale: Double = pinch.map { $0.scale(for: layoutTier) } ?? 1
        return Drawing(scale: scale, focus: focus, fingers: fingers)
    }

    // MARK: Inputs

    /// Two fingers came down at `point` on a grid laid out in `tier`,
    /// `gridWidth` points wide and shown in `viewport` (window points).
    /// Call `interrupt` first if a pinch is still settling.
    public mutating func begin(
        tier: MomentsGridZoomTier,
        gridWidth: Double,
        viewport: CGRect,
        at point: CGPoint
    ) -> [Effect] {
        self = MomentsGridPinchSession()
        phase = .following
        pinch = MomentsGridPinch(tier: tier, gridWidth: gridWidth)
        pageTier = tier
        layoutTier = tier
        self.viewport = viewport
        focus = point
        fingers = point
        return [.began, .draw]
    }

    /// The fingers moved: `scale` is the recognizer's (1 when it began).
    public mutating func follow(scale: Double, at point: CGPoint) -> [Effect] {
        guard phase == .following, var pinch else { return [] }
        fingers = point
        pinch.update(pinchScale: scale)
        self.pinch = pinch
        var effects: [Effect] = []
        if !hasWarmed, pinch.startTier != .nineColumns,
           pinch.tileSide < pinch.startTier.tileSide(gridWidth: pinch.gridWidth) {
            hasWarmed = true
            ensureAnchor()
            effects.append(.warm(anchorPhotoID: anchorID))
        }
        if pinch.displayedTier != pageTier, let layout = requestLayout(pinch.displayedTier) {
            effects.append(layout)
        }
        effects.append(.draw)
        return effects
    }

    /// A tile reported where it is laid out (window points, unscaled).
    /// `scroll` is the scroll view as it stands now.
    public mutating func frameReported(
        _ id: String,
        frame: CGRect,
        scroll: MomentsGridScrollRange
    ) -> [Effect] {
        guard phase != .idle, let pinch else { return [] }
        // Right after the grid is laid out again, SwiftUI can report a tile
        // once at a place between the two layouts (outside the grid's
        // width); the next report is the real one. A place far off screen
        // within the grid's width is real (the grid was laid out again at
        // the same scroll offset) and is scrolled to.
        guard frame.width > 0, frame.height > 0,
              frame.minX >= viewport.minX - 1,
              frame.maxX <= viewport.minX + CGFloat(pinch.gridWidth) + 1 else {
            // That place can also be the last one reported (SwiftUI does
            // not always report a tile's last move after the grid is laid
            // out again): have the tiles report where they are.
            if id == anchorID, isAwaitingReport, layoutRetries < Self.maxLayoutRetries {
                layoutRetries += 1
                return [.remeasure]
            }
            return []
        }
        frames[id] = frame
        if anchorID == nil, !isAwaitingReport, frame.contains(focus) {
            setAnchor(MomentsGridPinchGeometry.anchor(at: focus, frames: [id: frame]))
        }
        guard let anchorID, anchorID == id else { return [] }
        let reportedTier: MomentsGridZoomTier = MomentsGridPinchPolicy.nearestTier(
            toTileSide: Double(frame.width),
            gridWidth: pinch.gridWidth
        )
        guard reportedTier == pageTier else { return [] }
        if isAwaitingReport {
            // The grid is now laid out in the tier asked for.
            isAwaitingReport = false
            layoutTier = pageTier
            switch phase {
            case .following:
                return realign(anchorFrame: frame, targetY: focus.y, scroll: scroll) + [.draw]
            case .settling:
                return [.cancelTimeout] + realign(anchorFrame: frame, targetY: fingers.y, scroll: scroll) + startSpring()
            case .springing, .idle:
                return []
            }
        }
        switch phase {
        case .following:
            focus = MomentsGridPinchGeometry.point(at: anchorFraction, in: frame)
            return [.draw]
        case .springing:
            // The lazy grid settles its estimated heights as rows come in:
            // keep the photo where the fingers lifted (a few times at most,
            // so two estimates can never chase each other).
            guard springCorrections < Self.maxSpringCorrections else { return [] }
            springCorrections += 1
            let effects: [Effect] = realign(anchorFrame: frame, targetY: fingers.y, scroll: scroll)
            return effects.flatMap { (effect: Effect) -> [Effect] in
                if case .scroll(let delta) = effect {
                    return [effect, .shiftSpring(by: delta)]
                }
                return [effect]
            }
        case .settling, .idle:
            focus = MomentsGridPinchGeometry.point(at: anchorFraction, in: frame)
            return []
        }
    }

    /// The fingers lifted, the pinch still moving at `velocity` (scale per
    /// second). `scroll` is the scroll view as it stands now.
    public mutating func release(velocity: Double, scroll: MomentsGridScrollRange) -> [Effect] {
        guard phase == .following, let pinch else { return [] }
        phase = .settling
        ensureAnchor()
        // Without the photo under the fingers the grid cannot be laid out
        // again in place, so it stays in the tier it has.
        let target: MomentsGridZoomTier = anchorID == nil ? pageTier : pinch.settledTier(velocity: velocity)
        if target != pageTier, let layout = requestLayout(target) {
            // The timeout starts first: the page may lay the grid out and
            // the photo report its place before `layout` returns.
            return [.startTimeout, layout]
        }
        if isAwaitingReport {
            // The page was asked for this tier while the fingers moved and
            // the photo under them has not reported its place in it yet.
            return [.startTimeout]
        }
        var effects: [Effect] = []
        if let anchorID, let frame = frames[anchorID] {
            effects += realign(anchorFrame: frame, targetY: fingers.y, scroll: scroll)
        }
        return effects + startSpring()
    }

    /// The photo under the fingers never reported its place in the tier
    /// the grid settles on: end now, and let the page bring it under the
    /// fingers.
    public mutating func timeout() -> [Effect] {
        guard phase == .settling else { return [] }
        return [.resetDrawing] + finish()
    }

    /// The spring back to unscaled ended.
    public mutating func springEnded() -> [Effect] {
        guard phase == .springing else { return [] }
        return finish()
    }

    /// A new pinch begins (or the page leaves) while this one is still
    /// settling or springing: end it at once.
    public mutating func interrupt() -> [Effect] {
        guard phase != .idle else { return [] }
        return [.cancelTimeout, .resetDrawing] + finish()
    }

    // MARK: Helpers

    private mutating func setAnchor(_ found: (id: String, fraction: CGPoint)?) {
        guard let found else { return }
        anchorID = found.id
        anchorFraction = found.fraction
    }

    private mutating func ensureAnchor() {
        guard anchorID == nil else { return }
        setAnchor(MomentsGridPinchGeometry.anchor(at: focus, frames: frames))
    }

    /// Asks the page for `tier`, once the photo under the fingers is known
    /// (the tiles report where they are a frame or two after the pinch
    /// begins; until then the current layout is only scaled).
    private mutating func requestLayout(_ tier: MomentsGridZoomTier) -> Effect? {
        ensureAnchor()
        guard let anchorID else { return nil }
        pageTier = tier
        isAwaitingReport = true
        layoutRetries = 0
        // Frames from the layout being left behind would mislead.
        frames = frames.filter { $0.key == anchorID }
        return .layout(tier: tier, anchorPhotoID: anchorID, anchorY: unitY(focus.y))
    }

    /// Scrolls so the anchor's point is laid out at `targetY` (as near as
    /// the scroll range allows), and notes where it now is.
    private mutating func realign(anchorFrame: CGRect, targetY: CGFloat, scroll: MomentsGridScrollRange) -> [Effect] {
        let laidOut: CGPoint = MomentsGridPinchGeometry.point(at: anchorFraction, in: anchorFrame)
        let delta: CGFloat = MomentsGridPinchGeometry.scrollAdjustment(
            focusY: laidOut.y,
            targetY: targetY,
            offset: CGFloat(scroll.offset),
            minOffset: CGFloat(scroll.minOffset),
            maxOffset: CGFloat(scroll.maxOffset)
        )
        focus = CGPoint(x: laidOut.x, y: laidOut.y - delta)
        if let anchorID {
            frames[anchorID] = anchorFrame.offsetBy(dx: 0, dy: -delta)
        }
        return delta == 0 ? [] : [.scroll(by: Double(delta))]
    }

    /// `y` (window points) as a share of the viewport's height.
    private func unitY(_ y: CGFloat) -> Double {
        guard viewport.height > 0 else { return 0.5 }
        return Double(min(max((y - viewport.minY) / viewport.height, 0), 1))
    }

    private mutating func startSpring() -> [Effect] {
        phase = .springing
        springCorrections = 0
        return [.draw, .spring]
    }

    private mutating func finish() -> [Effect] {
        let start: MomentsGridZoomTier = pinch?.startTier ?? pageTier
        let tier: MomentsGridZoomTier = pageTier
        // Only a tier whose layout the photo never reported needs the page
        // to bring the photo under the fingers.
        let scrollAnchor: String? = isAwaitingReport ? anchorID : nil
        let anchorY: Double = unitY(fingers.y)
        self = MomentsGridPinchSession()
        return [.settled(tier: tier, startTier: start, anchorPhotoID: scrollAnchor, anchorY: anchorY)]
    }
}
