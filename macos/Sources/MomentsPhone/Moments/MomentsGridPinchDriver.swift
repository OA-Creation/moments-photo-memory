import MomentsCore
import QuartzCore
import UIKit

// The pinch on the Moments grid, as in Photos (maple 2026-12-13, studied
// frame by frame on the simulator):
// - two fingers anywhere, on a photo too, hold the photo between them and
//   it stays under them;
// - while they move, the whole grid scales like one picture (no reflow):
//   closing shows margins at the sides and more rows above and below;
// - between two tiers both layouts are drawn, each scaled so that photo is
//   the same size in the same place, and the denser one fades in as the
//   fingers close (out as they open), so changing tier is a crossfade that
//   follows the fingers and goes back when they do;
// - past one and nine columns the grid gives only a little, and when the
//   fingers lift it glides to the nearest tier (or the next one, flicked).
//
// The anchor math (keep one point of the content under the fingers while
// the layout changes, and work out the scroll offset that ends there) is
// the idea of TLLayoutTransitioning's `toContentOffsetForLayout:` placement
// (https://github.com/SwiftKickMobile/TLLayoutTransitioning, MIT License,
// Copyright (c) 2013 wtmoose); no code is taken from it. Photos crossfades
// rather than moving each photo, so the drawing is our own.

/// Tracks the two-finger midpoint at the exact moment the second finger lands
/// (before UIKit's pinch recognition threshold or a concurrent scroll can move
/// past the touched photo) and lets the driver ignore single-touch updates
/// when one finger lifts ahead of the other.
@MainActor
final class MomentsGridPinchRecognizer: UIPinchGestureRecognizer {
    weak var viewportView: UIView?
    /// Invoked when the last live touch leaves the grid so transient multi-touch
    /// handoff rollback baselines never outlive a completed gesture.
    var onAllTouchesEnded: (() -> Void)?
    private var activeTouches: [UITouch] = []
    /// Two-finger midpoint in `view` (content) coordinates when the second
    /// finger landed while the gesture was still `.possible`.
    private(set) var initialTwoFingerContentPoint: CGPoint?
    /// Two-finger midpoint in `viewportView` (canvas) coordinates when the
    /// second finger landed while the gesture was still `.possible`.
    private(set) var initialTwoFingerViewportPoint: CGPoint?
    /// Euclidean distance (in window points) between the two fingers when the
    /// second finger landed while the gesture was still `.possible`.
    private(set) var initialTwoFingerSpan: CGFloat?
    /// Most recent Euclidean distance (in window points) between the two live
    /// fingers, frozen once either finger begins lifting.
    private(set) var latestTwoFingerSpan: CGFloat?
    private var lastSpan: CGFloat?
    private var lastSpanChangeTimestamp: TimeInterval?
    /// Last touch-timestamp logarithmic span velocity `d(ln span)/dt` (1/s),
    /// immune to wall-clock coalescing spikes and `scale` magnification.
    private(set) var lastSpanLogVelocity: Double?
    private var liftTimestamp: TimeInterval?

    /// How long the two-finger span stayed still before a finger lifted
    /// (in touch-event time, ~3 frames at 60 Hz), so a held pause never
    /// inherits stale pre-pause velocity from `UIPinchGestureRecognizer.velocity`.
    static let flickReleaseWindow: TimeInterval = 0.045

    var stillBeforeLift: TimeInterval? {
        guard let liftTimestamp, let lastSpanChangeTimestamp else { return nil }
        return max(0, liftTimestamp - lastSpanChangeTimestamp)
    }

    static func releaseVelocity(read: Double, stillBeforeLift: TimeInterval?) -> Double {
        if let stillBeforeLift, stillBeforeLift >= flickReleaseWindow {
            return 0
        }
        return read
    }

    /// Converts UIKit's `UIPinchGestureRecognizer.velocity` (`d(scale)/dt`) into
    /// the release velocity expected by `MomentsGridPinch.settledTier(velocity:)`:
    /// divides spreading velocity (`scale > 1`) by `scale` to remove `d(scale)/dt`
    /// magnification without amplifying closing velocity (`scale < 1`), drops
    /// stale velocity after a held pause, and bounds wall-clock coalescing spikes
    /// by the real touch-timestamp span rate when available.
    static func effectiveReleaseVelocity(
        read: Double,
        scale: Double,
        stillBeforeLift: TimeInterval?,
        spanLogVelocity: Double?
    ) -> Double {
        let released: Double = releaseVelocity(read: read, stillBeforeLift: stillBeforeLift)
        guard released.isFinite, released != 0 else { return 0 }
        let safeScale: Double = scale.isFinite && scale > 1 ? scale : 1
        let normalized: Double = released / safeScale
        if let spanLogVelocity, spanLogVelocity.isFinite, spanLogVelocity * normalized > 0 {
            return abs(normalized) <= abs(spanLogVelocity) ? normalized : spanLogVelocity
        }
        return normalized
    }

    /// Minimum starting two-finger distance (points) required before computing
    /// scale directly from the touchdown-to-live span ratio rather than UIKit's
    /// post-hysteresis `UIPinchGestureRecognizer.scale`.
    static let minimumSpanForRatio: CGFloat = 16

    /// Scale relative to the two-finger span when the second finger landed,
    /// preserving finger travel lost to UIKit's pinch recognition deadzone or
    /// coalesced `.began` delivery (especially when spreading closely spaced
    /// fingers on a 5-column photo).
    static func effectiveScale(
        recognizerScale: Double,
        initialSpan: CGFloat?,
        currentSpan: CGFloat?
    ) -> Double {
        if let initialSpan,
           let currentSpan,
           initialSpan.isFinite,
           currentSpan.isFinite,
           initialSpan >= minimumSpanForRatio,
           currentSpan > 0 {
            let ratio = Double(currentSpan / initialSpan)
            if ratio.isFinite, ratio > 0 {
                return ratio
            }
        }
        return recognizerScale.isFinite && recognizerScale > 0 ? recognizerScale : 1
    }

    /// Any finger is down on the grid.
    var isTouched: Bool {
        activeTouches.contains { $0.phase != .ended && $0.phase != .cancelled }
    }

    var currentScale: Double {
        Self.effectiveScale(
            recognizerScale: Double(scale),
            initialSpan: initialTwoFingerSpan,
            currentSpan: latestTwoFingerSpan
        )
    }

    /// Two fingers have been down since the grid was last untouched.
    private var hadTwoTouches = false
    private var twoTouchesEndedAt: Date = .distantPast

    /// A photo picked now was picked by one of two fingers that are, or were
    /// a moment ago, down together, seen as a pinch or not: it is no tap.
    var isTapFromTwoTouches: Bool {
        hadTwoTouches
            || Date().timeIntervalSince(twoTouchesEndedAt) < MomentsGridPinchPolicy.postPinchTapSuppressionInterval
    }

    private func noteTwoTouchesOver() {
        guard hadTwoTouches else { return }
        hadTwoTouches = false
        twoTouchesEndedAt = Date()
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches where !activeTouches.contains(where: { $0 === touch }) {
            activeTouches.append(touch)
        }
        if activeTouches.count >= 2 {
            hadTwoTouches = true
        }
        captureInitialTwoFingerPointsIfNeeded()
        noteSpan(in: event)
        super.touchesBegan(touches, with: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        captureInitialTwoFingerPointsIfNeeded()
        noteSpan(in: event)
        super.touchesMoved(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        if liftTimestamp == nil, let ended = touches.first {
            liftTimestamp = ended.timestamp
        }
        activeTouches.removeAll { (tracked: UITouch) in
            touches.contains { $0 === tracked }
        }
        if state == .possible, activeTouches.count < 2 {
            initialTwoFingerContentPoint = nil
            initialTwoFingerViewportPoint = nil
            initialTwoFingerSpan = nil
            latestTwoFingerSpan = nil
            lastSpan = nil
            lastSpanChangeTimestamp = nil
            lastSpanLogVelocity = nil
            liftTimestamp = nil
        }
        if activeTouches.isEmpty {
            noteTwoTouchesOver()
            onAllTouchesEnded?()
        }
        super.touchesEnded(touches, with: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        activeTouches.removeAll { (tracked: UITouch) in
            touches.contains { $0 === tracked }
        }
        if state == .possible, activeTouches.count < 2 {
            initialTwoFingerContentPoint = nil
            initialTwoFingerViewportPoint = nil
            initialTwoFingerSpan = nil
            latestTwoFingerSpan = nil
            lastSpan = nil
            lastSpanChangeTimestamp = nil
            lastSpanLogVelocity = nil
            liftTimestamp = nil
        }
        if activeTouches.isEmpty {
            noteTwoTouchesOver()
            onAllTouchesEnded?()
        }
        super.touchesCancelled(touches, with: event)
    }

    override func reset() {
        super.reset()
        activeTouches.removeAll()
        noteTwoTouchesOver()
        initialTwoFingerContentPoint = nil
        initialTwoFingerViewportPoint = nil
        initialTwoFingerSpan = nil
        latestTwoFingerSpan = nil
        lastSpan = nil
        lastSpanChangeTimestamp = nil
        lastSpanLogVelocity = nil
        liftTimestamp = nil
    }

    private func noteSpan(in event: UIEvent) {
        let live: [UITouch] = activeTouches.filter { $0.phase != .ended && $0.phase != .cancelled }
        guard live.count >= 2 else { return }
        let first: UITouch = live[0]
        let second: UITouch = live[1]
        let firstSamples: [UITouch] = event.coalescedTouches(for: first) ?? [first]
        let secondSamples: [UITouch] = event.coalescedTouches(for: second) ?? [second]
        let count: Int = max(firstSamples.count, secondSamples.count)
        for index in 0..<count {
            let a: UITouch = firstSamples[min(index, firstSamples.count - 1)]
            let b: UITouch = secondSamples[min(index, secondSamples.count - 1)]
            let p1: CGPoint = a.location(in: nil)
            let p2: CGPoint = b.location(in: nil)
            let span: CGFloat = hypot(p1.x - p2.x, p1.y - p2.y)
            let timestamp: TimeInterval = max(a.timestamp, b.timestamp)
            if let lastSpan, abs(span - lastSpan) < 0.5 {
                continue
            }
            if let prevSpan = lastSpan,
               let prevTimestamp = lastSpanChangeTimestamp,
               prevSpan >= Self.minimumSpanForRatio,
               span > 0 {
                let dt: TimeInterval = timestamp - prevTimestamp
                if dt >= 0.004 {
                    let rate: Double = log(Double(span / prevSpan)) / dt
                    if rate.isFinite {
                        lastSpanLogVelocity = rate
                    }
                }
            }
            lastSpan = span
            lastSpanChangeTimestamp = timestamp
        }
        let current1: CGPoint = first.location(in: nil)
        let current2: CGPoint = second.location(in: nil)
        latestTwoFingerSpan = hypot(current1.x - current2.x, current1.y - current2.y)
    }

    /// Current midpoint of the two live touches in `viewportView` (canvas)
    /// coordinates, or `nil` once either finger has begun lifting.
    ///
    /// UIKit's `UIPinchGestureRecognizer.location(in:)` jumps to the lifting
    /// finger while still reporting `numberOfTouches == 2` during
    /// `touchesEnded`, and then to the remaining finger when `numberOfTouches`
    /// drops to `1`. Reading the live touches directly avoids both jumps.
    var twoFingerViewportMidpoint: CGPoint? {
        let live: [UITouch] = activeTouches.filter { $0.phase != .ended && $0.phase != .cancelled }
        guard live.count >= 2, let viewport = viewportView ?? view?.superview else { return nil }
        let first: CGPoint = live[0].location(in: viewport)
        let second: CGPoint = live[1].location(in: viewport)
        return CGPoint(x: (first.x + second.x) / 2, y: (first.y + second.y) / 2)
    }

    private func captureInitialTwoFingerPointsIfNeeded() {
        let live: [UITouch] = activeTouches.filter { $0.phase != .ended && $0.phase != .cancelled }
        guard state == .possible, initialTwoFingerContentPoint == nil, live.count >= 2, let view else { return }
        let first: UITouch = live[0]
        let second: UITouch = live[1]
        let c1: CGPoint = first.location(in: view)
        let c2: CGPoint = second.location(in: view)
        initialTwoFingerContentPoint = CGPoint(x: (c1.x + c2.x) / 2, y: (c1.y + c2.y) / 2)
        let viewport: UIView? = viewportView ?? view.superview
        if let viewport {
            let v1: CGPoint = first.location(in: viewport)
            let v2: CGPoint = second.location(in: viewport)
            initialTwoFingerViewportPoint = CGPoint(x: (v1.x + v2.x) / 2, y: (v1.y + v2.y) / 2)
        }
        let w1: CGPoint = first.location(in: nil)
        let w2: CGPoint = second.location(in: nil)
        let span: CGFloat = hypot(w1.x - w2.x, w1.y - w2.y)
        initialTwoFingerSpan = span
        latestTwoFingerSpan = span
    }
}

/// Breaks the `CADisplayLink -> target` retain cycle so a pinch settle or
/// slide-selection auto-scroll link never retains its driver or keeps firing
/// at 120 Hz after the driver deallocates.
final class MomentsGridDisplayLinkProxy: NSObject {
    private weak var owner: AnyObject?
    private let handler: @MainActor (CADisplayLink) -> Void

    init(owner: AnyObject, handler: @escaping @MainActor (CADisplayLink) -> Void) {
        self.owner = owner
        self.handler = handler
        super.init()
    }

    @objc func tick(_ link: CADisplayLink) {
        guard owner != nil else {
            link.invalidate()
            return
        }
        MainActor.assumeIsolated {
            handler(link)
        }
    }
}

/// Drives one pinch, and the 9 → 5 tap, on the Moments grid: follows the
/// fingers on a canvas over the collection view, then lays the collection
/// view out in the settled tier under the canvas and glides the canvas
/// there before it steps aside.
@MainActor
final class MomentsGridPinchDriver: NSObject, UIGestureRecognizerDelegate {
    private struct Session {
        let startTier: MomentsGridZoomTier
        var pinch: MomentsGridPinch
        let anchor: MomentsGridAnchor
        /// Where the fingers are, in the canvas (the collection view's
        /// visible rectangle).
        var fingers: CGPoint
        var tileSide: Double
        /// True when Reduce Motion was active when the gesture began: the grid
        /// stays full-width in place (no scaling canvas or side margins) and
        /// cross-dissolves directly when switching tiers.
        let reduceMotion: Bool
        /// The photos a closing pinch brings on screen are being warmed.
        var isWarming = false
    }

    private struct Settle {
        let target: MomentsGridZoomTier
        let fromSide: Double
        let toSide: Double
        let fromFingers: CGPoint
        let toFingers: CGPoint
        let start: CFTimeInterval
        let duration: Double
    }

    private weak var controller: MomentsGridController?
    private(set) var recognizer: MomentsGridPinchRecognizer?
    let canvas = MomentsGridPinchCanvas()
    var isEnabled = true
    private var session: Session?
    private var settle: Settle?
    private var geometries: [MomentsGridZoomTier: MomentsGridGeometry] = [:]
    /// The lead each tier was drawn with, so it is laid out alike on lifting.
    private var leads: [MomentsGridZoomTier: GridLead] = [:]
    nonisolated(unsafe) private var displayLink: CADisplayLink?
    private var lastEndedAt: Date = .distantPast

    init(controller: MomentsGridController) {
        self.controller = controller
        super.init()
    }

    deinit {
        displayLink?.invalidate()
    }

    /// A pinch (or a 9 → 5 tap) is being drawn.
    var isActive: Bool { session != nil }

    /// True while a settle `CADisplayLink` is running.
    var isSettling: Bool { displayLink != nil }

    /// Stops any in-flight pinch or settle glide immediately (e.g. when the
    /// Moments grid disappears during a tab switch or dismissal).
    func cancelIfActive() {
        guard session != nil || settle != nil || displayLink != nil else { return }
        finish()
    }

    /// True while two or more live touches are currently down on the grid.
    var hasMultipleLiveTouches: Bool { recognizer?.twoFingerViewportMidpoint != nil }

    /// Taps open photos only when no pinch is on, nor ended a moment ago
    /// (lifting the second finger never opens a photo).
    var acceptsTaps: Bool {
        session == nil
            && Date().timeIntervalSince(lastEndedAt) >= MomentsGridPinchPolicy.postPinchTapSuppressionInterval
    }

    func attach(to collectionView: UICollectionView) {
        guard recognizer == nil else { return }
        let pinch = MomentsGridPinchRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.name = "moments.gridPinch"
        pinch.viewportView = canvas
        // Once it is a pinch, the photo under the fingers is not tapped.
        pinch.cancelsTouchesInView = true
        pinch.delaysTouchesBegan = false
        pinch.delaysTouchesEnded = false
        pinch.delegate = self
        pinch.onAllTouchesEnded = { [weak self] in
            self?.controller?.clearGestureRollbackBaselines()
        }
        collectionView.addGestureRecognizer(pinch)
        recognizer = pinch
    }

    /// Keeps the canvas over the collection view, on top.
    func layoutCanvas(in view: UIView) {
        guard let controller else { return }
        if canvas.superview !== view {
            canvas.isHidden = true
            view.addSubview(canvas)
        }
        canvas.frame = controller.collectionView.frame
        view.bringSubviewToFront(canvas)
    }

    // MARK: The gesture

    @objc
    private func handlePinch(_ recognizer: MomentsGridPinchRecognizer) {
        switch recognizer.state {
        case .began:
            guard let collectionView = controller?.collectionView else { return }
            let landedViewport: CGPoint = recognizer.initialTwoFingerViewportPoint
                ?? recognizer.twoFingerViewportMidpoint
                ?? recognizer.location(in: canvas)
            let contentPoint: CGPoint = visualContentPointOnCanvas(for: landedViewport)
                ?? recognizer.initialTwoFingerContentPoint
                ?? recognizer.location(in: collectionView)
            let fingers: CGPoint = recognizer.twoFingerViewportMidpoint ?? landedViewport
            pinchBegan(at: contentPoint, fingers: fingers, initialScale: recognizer.currentScale)
        case .changed:
            // When either finger starts lifting (`twoFingerViewportMidpoint == nil`),
            // keep `session.fingers` frozen at the last two-finger midpoint so the
            // anchor never jumps to the single finger, while still honoring any
            // final coalesced `scale` update from UIKit.
            let fingers: CGPoint = recognizer.twoFingerViewportMidpoint
                ?? session?.fingers
                ?? recognizer.initialTwoFingerViewportPoint
                ?? recognizer.location(in: canvas)
            pinchChanged(scale: recognizer.currentScale, fingers: fingers)
        case .ended:
            let velocity: Double = MomentsGridPinchRecognizer.effectiveReleaseVelocity(
                read: Double(recognizer.velocity),
                scale: max(Double(recognizer.scale), recognizer.currentScale),
                stillBeforeLift: recognizer.stillBeforeLift,
                spanLogVelocity: recognizer.lastSpanLogVelocity
            )
            pinchEnded(velocity: velocity)
        case .cancelled, .failed:
            pinchEnded(velocity: 0)
        default:
            break
        }
    }

    /// Maps a point on the visible gliding canvas back into the target tier's
    /// content coordinates, so a second pinch interrupting a settle glide
    /// anchors on the photo actually under the fingers on screen rather than
    /// the hidden collection view underneath.
    func visualContentPointOnCanvas(for viewportPoint: CGPoint) -> CGPoint? {
        guard let session, let settle, let targetGeometry = geometry(for: settle.target) else { return nil }
        let scale: CGFloat = max(CGFloat(session.tileSide / targetGeometry.tileSide), 0.01)
        let anchorPoint: CGPoint = targetGeometry.point(of: session.anchor)
        let origin = CGPoint(
            x: session.fingers.x - scale * anchorPoint.x,
            y: session.fingers.y - scale * anchorPoint.y
        )
        return CGPoint(
            x: (viewportPoint.x - origin.x) / scale,
            y: (viewportPoint.y - origin.y) / scale
        )
    }

    /// Two fingers came down and moved apart or together, around
    /// `contentPoint` in the grid's content (`fingers` in the canvas).
    func pinchBegan(at contentPoint: CGPoint, fingers: CGPoint, initialScale: Double = 1) {
        // A pinch still settling ends at once, where it was going.
        finish()
        guard let controller else { return }
        controller.selectionDriver?.cancelActiveDragAndRevertSelection()
        controller.cancelSystemMultiSelectAndRevertIfNeeded()
        let collectionView: UICollectionView = controller.collectionView
        // Before the scroll stops, which may move the grid's content.
        guard let anchor = controller.layout.geometry.anchor(at: contentPoint) else { return }
        // Stop a scroll the fingers had started, and its momentum, and keep
        // the fingers from scrolling until they lift: the grid is placed
        // under them when they do.
        collectionView.setContentOffset(collectionView.contentOffset, animated: false)
        collectionView.panGestureRecognizer.isEnabled = false
        start(anchor: anchor, fingers: fingers)
        if initialScale.isFinite, initialScale > 0, abs(initialScale - 1) > 1e-6 {
            pinchChanged(scale: initialScale, fingers: fingers)
        }
    }

    private func start(anchor: MomentsGridAnchor, fingers: CGPoint) {
        guard let controller else { return }
        let geometry: MomentsGridGeometry = controller.layout.geometry
        let reduceMotion: Bool = controller.inputs?.reduceMotion ?? false
        geometries = [geometry.tier: geometry]
        leads = [:]
        leads[geometry.tier] = controller.lead
        session = Session(
            startTier: geometry.tier,
            pinch: MomentsGridPinch(tier: geometry.tier, gridWidth: geometry.width),
            anchor: anchor,
            fingers: fingers,
            tileSide: geometry.tileSide,
            reduceMotion: reduceMotion
        )
        if !reduceMotion {
            canvas.begin(controller: controller)
            draw()
        }
    }

    /// The fingers moved: `scale` is the recognizer's (1 when they came down).
    func pinchChanged(scale: Double, fingers: CGPoint) {
        guard var session, settle == nil else { return }
        session.pinch.update(pinchScale: scale)
        session.tileSide = session.pinch.tileSide
        session.fingers = fingers
        if !session.isWarming, scale < 0.98 {
            // The fingers began closing: the photos about to come on screen
            // are warmed before they show.
            session.isWarming = true
            controller?.warmForPinch(around: session.anchor, fingersY: fingers.y)
        }
        self.session = session
        if !session.reduceMotion {
            draw()
        }
    }

    /// The fingers lifted, still moving at `velocity` (scale per second).
    func pinchEnded(velocity: Double) {
        guard let session, settle == nil else { return }
        glide(to: session.pinch.settledTier(velocity: velocity))
    }

    /// A tap in the nine-column grid opens it out to five, around the photo
    /// tapped, the way a pinch would.
    func step(to tier: MomentsGridZoomTier, around indexPath: IndexPath) {
        guard session == nil, let controller else { return }
        let collectionView: UICollectionView = controller.collectionView
        let frame: CGRect = controller.layout.geometry.itemFrame(section: indexPath.section, item: indexPath.item)
        let anchor = MomentsGridAnchor(section: indexPath.section, item: indexPath.item, fraction: CGPoint(x: 0.5, y: 0.5))
        let fingers: CGPoint = collectionView.convert(CGPoint(x: frame.midX, y: frame.midY), to: canvas)
        start(anchor: anchor, fingers: fingers)
        glide(to: tier)
    }

    /// Lays the collection view out in `target` under the canvas, with the
    /// photo under the fingers where they are (within the content), and
    /// glides the canvas there. Under Reduce Motion, skips the scaling canvas
    /// completely and cross-dissolves the collection view in place.
    private func glide(to target: MomentsGridZoomTier) {
        guard let session, let controller else { return }
        if target != session.startTier, let drawn = geometries[target],
           lead(in: drawn, for: session) != leads[target] {
            // The fingers wandered to another column since this tier was
            // first drawn: arrange it for where they lifted, and dissolve.
            geometries[target] = nil
            canvas.rearrange(target)
        }
        // A flick may settle on a tier not drawn yet: this works out its lead.
        _ = geometry(for: target)
        let targetLead: GridLead? = leads[target]
        let collectionView: UICollectionView = controller.collectionView
        let reduceMotion: Bool = controller.pendingInputs?.reduceMotion ?? session.reduceMotion
        if reduceMotion {
            let applyTargetTier: () -> Void = {
                _ = controller.adoptTier(
                    target,
                    lead: targetLead,
                    keeping: session.anchor,
                    atViewportY: session.fingers.y
                )
                controller.refreshVisible()
            }
            if target != session.startTier {
                if collectionView.window != nil {
                    UIView.transition(
                        with: collectionView,
                        duration: MotionTiming.fadeIn,
                        options: [.transitionCrossDissolve, .allowUserInteraction, .beginFromCurrentState],
                        animations: {
                            UIView.performWithoutAnimation(applyTargetTier)
                        }
                    )
                } else {
                    applyTargetTier()
                }
            }
            let geometry: MomentsGridGeometry = controller.layout.geometry
            geometries[target] = geometry
            let resting = CGPoint(
                x: geometry.point(of: session.anchor).x - collectionView.contentOffset.x,
                y: geometry.point(of: session.anchor).y - collectionView.contentOffset.y
            )
            settle = Settle(
                target: target,
                fromSide: geometry.tileSide,
                toSide: geometry.tileSide,
                fromFingers: resting,
                toFingers: resting,
                start: CACurrentMediaTime(),
                duration: 0
            )
            finish()
            return
        }
        // Scrolling stays off until the canvas steps aside (`finish`): a
        // scroll during the glide would move the grid out from under it.
        let restingY: CGFloat = controller.adoptTier(
            target,
            lead: targetLead,
            keeping: session.anchor,
            atViewportY: session.fingers.y
        ) ?? session.fingers.y
        controller.refreshVisible()
        let geometry: MomentsGridGeometry = controller.layout.geometry
        geometries[target] = geometry
        // The canvas covers the collection view's visible rectangle, so a
        // point in it is the content point less the scroll offset.
        let resting = CGPoint(
            x: geometry.point(of: session.anchor).x - collectionView.contentOffset.x,
            y: restingY
        )
        guard let tempo = MotionStep.move.tempo(on: .phone) else {
            settle = Settle(
                target: target,
                fromSide: geometry.tileSide,
                toSide: geometry.tileSide,
                fromFingers: resting,
                toFingers: resting,
                start: CACurrentMediaTime(),
                duration: 0
            )
            finish()
            return
        }
        settle = Settle(
            target: target,
            fromSide: session.tileSide,
            toSide: geometry.tileSide,
            fromFingers: session.fingers,
            toFingers: resting,
            start: CACurrentMediaTime(),
            duration: tempo.duration
        )
        displayLink?.invalidate()
        let proxy = MomentsGridDisplayLinkProxy(owner: self) { [weak self] link in
            self?.tick(link)
        }
        let link = CADisplayLink(target: proxy, selector: #selector(MomentsGridDisplayLinkProxy.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func tick(_ link: CADisplayLink) {
        guard let settle, var session else {
            finish()
            return
        }
        let elapsed: Double = CACurrentMediaTime() - settle.start
        let progress: Double = MomentsGridSettleCurve.progress(elapsed: elapsed, duration: settle.duration)
        session.tileSide = MomentsGridSettleCurve.tileSide(from: settle.fromSide, to: settle.toSide, progress: progress)
        session.fingers = CGPoint(
            x: settle.fromFingers.x + (settle.toFingers.x - settle.fromFingers.x) * progress,
            y: settle.fromFingers.y + (settle.toFingers.y - settle.fromFingers.y) * progress
        )
        self.session = session
        draw()
        if MomentsGridSettleCurve.isDone(elapsed: elapsed, duration: settle.duration) {
            finish()
        }
    }

    /// Ends the pinch where it was going: the collection view (already in
    /// the settled tier and place) shows again.
    private func finish() {
        displayLink?.invalidate()
        displayLink = nil
        controller?.collectionView.panGestureRecognizer.isEnabled = true
        guard let session else {
            settle = nil
            return
        }
        let target: MomentsGridZoomTier? = settle?.target
        self.session = nil
        settle = nil
        geometries = [:]
        leads = [:]
        canvas.end()
        lastEndedAt = Date()
        guard let controller else { return }
        if let target {
            controller.settled(on: target, from: session.startTier)
        } else if controller.tier != session.startTier {
            controller.settled(on: controller.tier, from: session.startTier)
        }
        controller.applyPendingInputs()
    }

    // MARK: Drawing

    private func geometry(for tier: MomentsGridZoomTier) -> MomentsGridGeometry? {
        if let known = geometries[tier] {
            return known
        }
        guard let controller else { return nil }
        let width: CGFloat = controller.collectionView.bounds.width
        var made: MomentsGridGeometry = controller.makeGeometry(tier: tier, width: width, lead: nil)
        if let session, let lead = lead(in: made, for: session) {
            leads[tier] = lead
            made = controller.makeGeometry(tier: tier, width: width, lead: lead)
        }
        geometries[tier] = made
        return made
    }

    /// The lead that gives the photo under the fingers the column under them.
    private func lead(in geometry: MomentsGridGeometry, for session: Session) -> GridLead? {
        guard let controller, controller.sections.indices.contains(session.anchor.section) else { return nil }
        return geometry.lead(
            keeping: session.anchor,
            atX: Double(session.fingers.x),
            sectionID: controller.sections[session.anchor.section].id
        )
    }

    private func draw() {
        guard let session, let controller else { return }
        let width: Double = controller.layout.geometry.width
        let blend = MomentsGridPinchBlend(tileSide: session.tileSide, gridWidth: width)
        guard let base = geometry(for: blend.base) else { return }
        var layers: [MomentsGridPinchCanvas.Layer] = [
            .init(
                geometry: base,
                scale: CGFloat(session.tileSide / base.tileSide),
                anchorPoint: base.point(of: session.anchor),
                opacity: CGFloat(blend.baseOpacity)
            ),
        ]
        if let overlayTier = blend.overlay, blend.overlayOpacity > 0, let overlay = geometry(for: overlayTier) {
            layers.append(.init(
                geometry: overlay,
                scale: CGFloat(session.tileSide / overlay.tileSide),
                anchorPoint: overlay.point(of: session.anchor),
                opacity: CGFloat(blend.overlayOpacity)
            ))
        }
        canvas.draw(layers, fingers: session.fingers)
    }

    // MARK: Which pinches are the grid's

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard isEnabled, let controller, !controller.sections.isEmpty,
              controller.viewIfLoaded?.window != nil,
              controller.presentedViewController == nil else { return false }
        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        Self.mayRecognizeSimultaneously(with: otherGestureRecognizer)
    }

    /// Only a scroll view's own scrolling pan (the pinch stops it when it
    /// begins), the sideways-swipe guard and grid slide-selection (which the
    /// pinch cancels and reverts when it begins) may run with the pinch; the
    /// long-press menu, a tap, the tab swipe and the back swipe may not.
    static func mayRecognizeSimultaneously(with other: UIGestureRecognizer) -> Bool {
        if let scrollView = other.view as? UIScrollView, other === scrollView.panGestureRecognizer {
            return true
        }
        return other.delegate is PhoneSidewaysSwipeGuard
            || other.delegate is MomentsGridSelectionDriver
    }
}

/// What a pinch draws over the collection view: the grid in one or two
/// tiers, each scaled about the photo under the fingers, from the same
/// tiles as the collection view's cells.
@MainActor
final class MomentsGridPinchCanvas: UIView {
    struct Layer {
        let geometry: MomentsGridGeometry
        /// How much the tier's layout is scaled.
        let scale: CGFloat
        /// The point under the fingers, in the tier's content.
        let anchorPoint: CGPoint
        let opacity: CGFloat
    }

    private let drawings: [MomentsGridDrawing] = [MomentsGridDrawing(), MomentsGridDrawing()]
    private weak var controller: MomentsGridController?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(Paper.canvas)
        clipsToBounds = true
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        for drawing in drawings {
            addSubview(drawing)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        for drawing in drawings {
            drawing.frame = bounds
        }
    }

    func begin(controller: MomentsGridController) {
        self.controller = controller
        let top: UIView? = controller.collectionView.supplementaryView(
            forElementKind: MomentsGridTopView.kind,
            at: IndexPath(item: 0, section: 0)
        )
        for drawing in drawings {
            drawing.begin(top: top?.snapshotView(afterScreenUpdates: false), headerHeight: controller.headerHeight)
        }
        isHidden = false
    }

    /// Draws `layers` (the first underneath), each holding its anchor point
    /// under `fingers`.
    func draw(_ layers: [Layer], fingers: CGPoint) {
        guard let controller else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Each tier keeps the drawing that already shows it, so crossing
        // from one pair of tiers to the next lays out only the new one.
        var free: [MomentsGridDrawing] = drawings
        var assigned: [(MomentsGridDrawing, Layer)] = []
        for sheet in layers {
            if let index = free.firstIndex(where: { $0.tier == sheet.geometry.tier }) {
                assigned.append((free.remove(at: index), sheet))
            }
        }
        for sheet in layers where !assigned.contains(where: { $0.1.geometry.tier == sheet.geometry.tier }) {
            guard !free.isEmpty else { break }
            assigned.append((free.removeFirst(), sheet))
        }
        for drawing in free {
            drawing.isHidden = true
        }
        for sheet in layers {
            guard let pair = assigned.first(where: { $0.1.geometry.tier == sheet.geometry.tier }) else { continue }
            let drawing: MomentsGridDrawing = pair.0
            bringSubviewToFront(drawing)
            drawing.isHidden = false
            drawing.alpha = sheet.opacity
            drawing.draw(sheet, fingers: fingers, viewport: bounds, controller: controller)
        }
        CATransaction.commit()
    }

    /// `tier` is about to be drawn with its photos in other columns: the
    /// frame on screen dissolves into it instead of jumping.
    func rearrange(_ tier: MomentsGridZoomTier) {
        guard let drawing = drawings.first(where: { $0.tier == tier }) else { return }
        drawing.forgetTier()
        let dissolve = CATransition()
        dissolve.type = .fade
        dissolve.duration = MotionTiming.fadeIn
        layer.add(dissolve, forKey: "moments.rearrange")
    }

    /// The tiers drawn now, bottom first, with their opacity.
    var shownLayers: [(tier: MomentsGridZoomTier, opacity: CGFloat, tiles: Int)] {
        guard !isHidden else { return [] }
        return subviews.compactMap { (view: UIView) -> (tier: MomentsGridZoomTier, opacity: CGFloat, tiles: Int)? in
            guard let drawing = view as? MomentsGridDrawing, !drawing.isHidden, let tier = drawing.tier else { return nil }
            return (tier: tier, opacity: drawing.alpha, tiles: drawing.tileCount)
        }
    }

    func end() {
        isHidden = true
        for drawing in drawings {
            drawing.end()
        }
        controller = nil
    }
}

/// The grid in one tier, drawn for a pinch: only the tiles and headers on
/// screen, kept and reused while the fingers move.
@MainActor
final class MomentsGridDrawing: UIView {
    private let content = UIView()
    private(set) var tier: MomentsGridZoomTier?
    private var tiles: [IndexPath: MomentsPhotoTileView] = [:]
    private var spareTiles: [MomentsPhotoTileView] = []
    private var headers: [Int: MomentsSectionHeaderView] = [:]
    private var spareHeaders: [MomentsSectionHeaderView] = []
    private var top: UIView?
    private var headerHeight: CGFloat = 0

    var tileCount: Int { tiles.count }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        // Fades as one picture (group opacity, the default): each tile's
        // grey well sits under its photo, and fading them one by one would
        // let the grey show through the photo.
        content.layer.anchorPoint = .zero
        addSubview(content)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func begin(top: UIView?, headerHeight: CGFloat) {
        self.top?.removeFromSuperview()
        self.top = top
        self.headerHeight = headerHeight
        if let top {
            content.addSubview(top)
        }
    }

    func draw(
        _ sheet: MomentsGridPinchCanvas.Layer,
        fingers: CGPoint,
        viewport: CGRect,
        controller: MomentsGridController
    ) {
        let geometry: MomentsGridGeometry = sheet.geometry
        if tier != geometry.tier {
            recycleAll()
            tier = geometry.tier
        }
        let scale: CGFloat = max(sheet.scale, 0.01)
        let origin = CGPoint(x: fingers.x - scale * sheet.anchorPoint.x, y: fingers.y - scale * sheet.anchorPoint.y)
        content.transform = .identity
        content.bounds = CGRect(x: 0, y: 0, width: geometry.width, height: geometry.contentHeight)
        content.layer.position = origin
        content.transform = CGAffineTransform(scaleX: scale, y: scale)
        top?.frame = CGRect(x: 0, y: 0, width: geometry.width, height: Double(headerHeight))

        let minY = Double((viewport.minY - origin.y) / scale)
        let maxY = Double((viewport.maxY - origin.y) / scale)
        var shownTiles = Set<IndexPath>()
        var shownHeaders = Set<Int>()
        guard let inputs = controller.inputs else { return }
        for section in geometry.sections(meeting: minY, maxY) {
            let headerFrame: CGRect = geometry.headerFrame(section: section)
            if Double(headerFrame.maxY) >= minY, Double(headerFrame.minY) <= maxY {
                shownHeaders.insert(section)
                let header: MomentsSectionHeaderView
                if let shown = headers[section] {
                    header = shown
                } else {
                    header = spareHeaders.popLast() ?? makeHeader()
                    let text = controller.headerTitle(section: section)
                    header.configure(
                        title: text.title,
                        subtitle: text.subtitle,
                        showsDisclosure: text.opensChapter && !controller.isSelecting
                    )
                    header.isHidden = false
                    headers[section] = header
                }
                header.frame = headerFrame
            }
            for item in geometry.items(inSection: section, meeting: minY, maxY) {
                let indexPath = IndexPath(item: item, section: section)
                shownTiles.insert(indexPath)
                guard tiles[indexPath] == nil, let photo = controller.photo(at: indexPath) else { continue }
                let tile: MomentsPhotoTileView = spareTiles.popLast() ?? makeTile()
                tile.isHidden = false
                tile.frame = geometry.itemFrame(section: section, item: item)
                tile.configure(
                    photo: photo,
                    tier: geometry.tier,
                    thumbnails: inputs.thumbnails,
                    actions: inputs.actions,
                    displayScale: controller.displayScale,
                    reduceMotion: inputs.reduceMotion,
                    isSelecting: controller.isSelecting,
                    isSelected: controller.selectedPhotoIDs.contains(photo.id)
                )
                tiles[indexPath] = tile
            }
        }
        for (indexPath, tile) in tiles where !shownTiles.contains(indexPath) {
            recycle(tile)
            tiles[indexPath] = nil
        }
        for (section, header) in headers where !shownHeaders.contains(section) {
            header.isHidden = true
            spareHeaders.append(header)
            headers[section] = nil
        }
    }

    private func makeTile() -> MomentsPhotoTileView {
        let tile = MomentsPhotoTileView()
        content.addSubview(tile)
        return tile
    }

    private func makeHeader() -> MomentsSectionHeaderView {
        let header = MomentsSectionHeaderView()
        content.addSubview(header)
        return header
    }

    private func recycle(_ tile: MomentsPhotoTileView) {
        tile.cancelLoad()
        tile.isHidden = true
        spareTiles.append(tile)
    }

    func forgetTier() {
        recycleAll()
        tier = nil
    }

    private func recycleAll() {
        for tile in tiles.values {
            recycle(tile)
        }
        tiles = [:]
        for header in headers.values {
            header.isHidden = true
            spareHeaders.append(header)
        }
        headers = [:]
    }

    func end() {
        recycleAll()
        // The spare tiles let go of their pictures (memory the cache can
        // free); the next pinch configures them afresh.
        for tile in spareTiles {
            tile.reset()
        }
        tier = nil
        top?.removeFromSuperview()
        top = nil
        isHidden = true
    }
}
