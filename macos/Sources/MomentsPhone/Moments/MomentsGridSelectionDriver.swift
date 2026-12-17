import MomentsCore
import QuartzCore
import UIKit

/// Custom single-finger pan recognizer for Moments grid slide-selection.
///
/// Mirrors `MomentsGridPinchRecognizer` (PR #594):
/// - Captures the exact landing touch coordinates in `touchesBegan` before
///   UIKit's pan hysteresis moves into an adjacent tile, so fast/edge starts
///   never skip the first photo or invert select/deselect polarity.
/// - Exposes the real touch displacement since `touchesBegan` so a fast
///   no-pause horizontal drag is never rejected as `.undecided` on UIKit's
///   first `gestureRecognizerShouldBegin(_:)` query.
/// - Cancels itself immediately when a second finger lands so staggered
///   two-finger pinches are never blocked by slide-selection.
@MainActor
final class MomentsGridSlideSelectPanRecognizer: UIPanGestureRecognizer {
    weak var viewportView: UIView?
    var onMultiTouchDetected: (() -> Void)?

    private var activeTouches: [UITouch] = []
    private(set) var initialContentPoint: CGPoint?
    private(set) var initialViewportPoint: CGPoint?
    private(set) var latestViewportPoint: CGPoint?

    var touchDelta: CGPoint {
        guard let start = initialViewportPoint, let latest = latestViewportPoint else {
            return .zero
        }
        return CGPoint(x: latest.x - start.x, y: latest.y - start.y)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches where !activeTouches.contains(where: { $0 === touch }) {
            activeTouches.append(touch)
        }
        let live: [UITouch] = activeTouches.filter { $0.phase != .ended && $0.phase != .cancelled }
        if live.count >= 2 {
            onMultiTouchDetected?()
            if state == .began || state == .changed {
                state = .cancelled
            } else if state == .possible {
                state = .failed
            }
            return
        }
        if initialContentPoint == nil, let first = live.first, let view {
            initialContentPoint = first.location(in: view)
            let viewport: UIView = viewportView ?? view.superview ?? view
            let vp: CGPoint = first.location(in: viewport)
            initialViewportPoint = vp
            latestViewportPoint = vp
        }
        super.touchesBegan(touches, with: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        let live: [UITouch] = activeTouches.filter { $0.phase != .ended && $0.phase != .cancelled }
        if let first = live.first, let view {
            let viewport: UIView = viewportView ?? view.superview ?? view
            latestViewportPoint = first.location(in: viewport)
        }
        super.touchesMoved(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        activeTouches.removeAll { touch in touches.contains(where: { $0 === touch }) }
        super.touchesEnded(touches, with: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        activeTouches.removeAll { touch in touches.contains(where: { $0 === touch }) }
        super.touchesCancelled(touches, with: event)
    }

    override func reset() {
        super.reset()
        activeTouches.removeAll()
        initialContentPoint = nil
        initialViewportPoint = nil
        latestViewportPoint = nil
    }
}

// One-finger horizontal drag-to-select with edge auto-scrolling on the iPhone
// Moments grid, matching Apple Photos 1:1 (item #9):
// - Horizontal start (|dx| > |dy| * 1.15) locks into continuous range selection;
//   vertical start yields immediately to UICollectionView vertical scrolling.
// - Anchors on the exact `touchesBegan` landing tile so fast or edge-of-tile
//   swipes never skip tile 0 or invert polarity.
// - The first touched tile's inverse state chooses select vs deselect for the
//   entire drag, and dragging backward restores tiles to the pre-drag snapshot.
// - Holding near the visible top/bottom edge (<= 36 pt) drives a 60-120 Hz
//   CADisplayLink auto-scroll while clamping tile hits to the visible viewport
//   and stopping the timer immediately at scroll bounds.
// - Allows simultaneous recognition with `MomentsGridPinchDriver` and reverts
//   any accidental first-finger selection when a staggered second finger lands.
//
// Algorithm ideas inspired by ZLPhotoBrowser (Apache-2.0) and HXPhotoPicker
// (MIT) slide-select + CADisplayLink edge auto-scroll; no code is copied.
@MainActor
final class MomentsGridSelectionDriver: NSObject, UIGestureRecognizerDelegate {
    static let recognizerName = "moments.gridSlideSelect"

    private weak var controller: MomentsGridController?
    private(set) var panRecognizer: MomentsGridSlideSelectPanRecognizer?
    private var session: MomentsGridDragSelectionSession?
    private var lastAppliedSelection: Set<String>?
    /// Baseline captured ONLY when an active slide-select drag is interrupted
    /// mid-touch while multiple fingers remain on screen (never after a normal
    /// finger lift).
    private var interruptedDragBaseline: (at: CFTimeInterval, baselineSelection: Set<String>)?
    private var lastMultiTouchCancelAt: CFTimeInterval = -.infinity
    private var lastTouchViewportPoint: CGPoint?
    nonisolated(unsafe) private var displayLink: CADisplayLink?
    private var lastTickTimestamp: CFTimeInterval?
    /// Seconds spent continuously in the current edge auto-scroll hot zone
    /// (drives the 120 ms soft-start ramp from 90 to 560 pt/s).
    private(set) var edgeHoldElapsed: Double = 0
    /// Current edge auto-scroll direction (`-1` top, `0` idle, `+1` bottom).
    private var edgeScrollDirection: Int = 0
    /// True while a one-finger slide-selection pan is in flight.
    private(set) var isDragging = false
    /// True briefly after a second finger cancelled slide-selection, blocking
    /// stray UIKit cell-tap callbacks during the handoff to grid pinch.
    var isInMultiTouchHandoff: Bool {
        CACurrentMediaTime() - lastMultiTouchCancelAt < 0.25
    }
    /// True while the edge auto-scroll `CADisplayLink` is running.
    var isAutoScrolling: Bool { displayLink != nil }

    var isSelecting = false {
        didSet {
            panRecognizer?.isEnabled = isSelecting
            if !isSelecting {
                cancelActiveDrag()
            }
        }
    }

    init(controller: MomentsGridController) {
        self.controller = controller
        super.init()
    }

    deinit {
        displayLink?.invalidate()
    }

    func attach(to collectionView: UICollectionView) {
        guard panRecognizer == nil else { return }
        let pan = MomentsGridSlideSelectPanRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.name = Self.recognizerName
        pan.viewportView = controller?.view
        // Do not cap `maximumNumberOfTouches = 1`: UIKit ends a 1-touch pan
        // with `.ended` instead of delivering the second touch to `touchesBegan`.
        // Leaving it uncapped ensures `MomentsGridSlideSelectPanRecognizer`
        // always receives the second finger, cancels itself, and reverts.
        pan.cancelsTouchesInView = true
        pan.delaysTouchesBegan = false
        pan.delaysTouchesEnded = false
        pan.isEnabled = isSelecting
        pan.delegate = self
        pan.onMultiTouchDetected = { [weak self] in
            guard let self else { return }
            self.lastMultiTouchCancelAt = CACurrentMediaTime()
            self.cancelActiveDragAndRevertSelection()
        }
        collectionView.addGestureRecognizer(pan)
        panRecognizer = pan
    }

    func cancelActiveDrag() {
        let wasDragging: Bool = isDragging
        stopAutoScroll()
        session = nil
        lastAppliedSelection = nil
        interruptedDragBaseline = nil
        lastTouchViewportPoint = nil
        isDragging = false
        if let pan = panRecognizer, pan.state == .began || pan.state == .changed {
            pan.isEnabled = false
            pan.isEnabled = isSelecting
        }
        if wasDragging {
            controller?.notifySlideDragStateChanged()
        }
    }

    /// Clears any interrupted-drag handoff baseline once fingers lift or an
    /// explicit user/external selection change commits.
    func clearRecentDragRollback() {
        interruptedDragBaseline = nil
    }

    /// Returns the pre-drag baseline only while a one-finger drag is still in
    /// flight or was just interrupted while multiple fingers remain on screen.
    func currentOrRecentBaselineSelection() -> Set<String>? {
        if let activeBaseline = session?.baselineSelection {
            return activeBaseline
        }
        if let interrupted = interruptedDragBaseline,
           controller?.pinch.hasMultipleLiveTouches == true,
           CACurrentMediaTime() - interrupted.at < 0.25 {
            return interrupted.baselineSelection
        }
        return nil
    }

    /// Cancels an in-flight slide-selection pass (e.g. when a staggered second
    /// finger lands for a grid pinch) and reverts the selection cleanly to the
    /// pre-drag `baselineSelection` so no stray tile remains toggled.
    func cancelActiveDragAndRevertSelection() {
        let wasDragging: Bool = isDragging
        let baselineToRestore: Set<String>?
        if let activeBaseline = session?.baselineSelection {
            baselineToRestore = activeBaseline
        } else if let interrupted = interruptedDragBaseline,
                  controller?.pinch.hasMultipleLiveTouches == true,
                  CACurrentMediaTime() - interrupted.at < 0.25 {
            baselineToRestore = interrupted.baselineSelection
        } else {
            baselineToRestore = nil
        }
        let currentController = controller
        stopAutoScroll()
        session = nil
        lastAppliedSelection = nil
        interruptedDragBaseline = nil
        lastTouchViewportPoint = nil
        isDragging = false
        if let pan = panRecognizer, pan.state == .began || pan.state == .changed {
            pan.isEnabled = false
            pan.isEnabled = isSelecting
        }
        // Restore baseline before notifying drag end so "Show Selected" never
        // observes a transient empty selection on a reverted drag.
        if let baseline = baselineToRestore, let currentController, currentController.isSelecting {
            let valid = Set(currentController.orderedPhotoIDs)
            currentController.applySelectionFromDriver(baseline.intersection(valid))
        }
        if wasDragging {
            currentController?.notifySlideDragStateChanged()
        }
    }

    /// Rebases an in-flight drag session when `sections` change mid-drag
    /// (e.g. background iCloud sync inserts or removes photos) so newly arrived
    /// photos can be swept and deleted IDs can never resurrect from baseline.
    /// If the anchor photo itself was deleted mid-drag, cancels the pass cleanly
    /// instead of silently re-anchoring and inverting select/deselect polarity.
    func rebaseActiveSession(orderedIDs: [String]) {
        guard !orderedIDs.isEmpty else {
            cancelActiveDrag()
            return
        }
        guard let existing = session else { return }
        if let updated = existing.rebased(orderedIDs: orderedIDs) {
            session = updated
            lastAppliedSelection = controller?.selectedPhotoIDs
        } else {
            cancelActiveDrag()
        }
    }

    // MARK: Gesture handling

    @objc
    private func handlePan(_ pan: MomentsGridSlideSelectPanRecognizer) {
        guard let controller, isSelecting, !controller.pinch.isActive else {
            cancelActiveDrag()
            return
        }
        let collectionView: UICollectionView = controller.collectionView
        let viewportView: UIView = controller.view
        let viewportPoint: CGPoint = pan.location(in: viewportView)
        let contentPoint: CGPoint = pan.location(in: collectionView)

        switch pan.state {
        case .began:
            let translation: CGPoint = pan.translation(in: collectionView)
            let startContent: CGPoint = pan.initialContentPoint
                ?? CGPoint(x: contentPoint.x - translation.x, y: contentPoint.y - translation.y)
            let startViewport: CGPoint = pan.initialViewportPoint ?? viewportPoint
            beginSlideSelection(
                atContentPoint: startContent,
                viewportPoint: startViewport,
                currentContentPoint: contentPoint,
                currentViewportPoint: viewportPoint
            )
        case .changed:
            updateSlideSelection(atContentPoint: contentPoint, viewportPoint: viewportPoint)
        case .ended:
            endSlideSelection(preserveInterruptedBaseline: false)
        case .cancelled, .failed:
            endSlideSelection(preserveInterruptedBaseline: controller.pinch.hasMultipleLiveTouches)
        default:
            break
        }
    }

    /// Starts one drag-selection pass anchored at `contentPoint` / `viewportPoint`,
    /// optionally advancing immediately to `currentContentPoint` / `currentViewportPoint`
    /// (captures tiles crossed between `touchesBegan` and `.began`).
    /// Exposed internally so unit tests can drive drag-select deterministically.
    func beginSlideSelection(
        atContentPoint contentPoint: CGPoint,
        viewportPoint: CGPoint,
        currentContentPoint: CGPoint? = nil,
        currentViewportPoint: CGPoint? = nil
    ) {
        guard let controller, isSelecting, !controller.orderedPhotoIDs.isEmpty else { return }
        let liveViewport: CGPoint = currentViewportPoint ?? viewportPoint
        isDragging = true
        interruptedDragBaseline = nil
        edgeHoldElapsed = 0
        edgeScrollDirection = 0
        controller.notifySlideDragStateChanged()
        lastTouchViewportPoint = liveViewport
        session = nil
        lastAppliedSelection = controller.selectedPhotoIDs
        applyDragPoint(contentPoint, allowBoundarySnap: false)
        if let currentContentPoint, currentContentPoint != contentPoint {
            let clampedCurrent: CGPoint = clampedContentPoint(for: liveViewport, fallback: currentContentPoint)
            applyDragPoint(clampedCurrent, allowBoundarySnap: session != nil)
        }
        updateAutoScroll(for: liveViewport)
    }

    /// Advances an active drag-selection pass to `contentPoint` / `viewportPoint`.
    func updateSlideSelection(atContentPoint contentPoint: CGPoint, viewportPoint: CGPoint) {
        guard isSelecting, isDragging else { return }
        lastTouchViewportPoint = viewportPoint
        applyDragPoint(
            clampedContentPoint(for: viewportPoint, fallback: contentPoint),
            allowBoundarySnap: session != nil
        )
        updateAutoScroll(for: viewportPoint)
    }

    /// Finishes the current drag-selection pass and stops any edge auto-scroll.
    /// A normal finger lift (`preserveInterruptedBaseline == false`) commits the
    /// selection permanently with no post-lift rollback window.
    func endSlideSelection(preserveInterruptedBaseline: Bool = false) {
        let wasDragging: Bool = isDragging
        if preserveInterruptedBaseline, let activeBaseline = session?.baselineSelection {
            interruptedDragBaseline = (CACurrentMediaTime(), activeBaseline)
        } else {
            interruptedDragBaseline = nil
        }
        stopAutoScroll()
        session = nil
        lastAppliedSelection = nil
        lastTouchViewportPoint = nil
        isDragging = false
        if wasDragging {
            controller?.notifySlideDragStateChanged()
        }
    }

    /// Advances edge auto-scroll by `deltaTime` seconds; returns whether
    /// `contentOffset.y` moved. Exposed for deterministic unit tests.
    @discardableResult
    func stepAutoScroll(deltaTime: Double) -> Bool {
        guard isSelecting, isDragging,
              deltaTime.isFinite, deltaTime > 0,
              let controller,
              let viewportPoint = lastTouchViewportPoint else {
            stopAutoScroll()
            return false
        }
        let collectionView: UICollectionView = controller.collectionView
        let insets: UIEdgeInsets = collectionView.adjustedContentInset
        let visibleMinY = Double(insets.top)
        let visibleMaxY = Double(collectionView.bounds.height - insets.bottom)
        let steadySpeed: Double = MomentsGridAutoScrollPolicy.velocity(
            touchY: Double(viewportPoint.y),
            visibleMinY: visibleMinY,
            visibleMaxY: visibleMaxY
        )
        guard abs(steadySpeed) > 0.1 else {
            stopAutoScroll()
            return false
        }
        let direction: Int = steadySpeed > 0 ? 1 : -1
        if direction != edgeScrollDirection {
            edgeScrollDirection = direction
            edgeHoldElapsed = 0
        }
        let speed: Double = MomentsGridAutoScrollPolicy.velocity(
            touchY: Double(viewportPoint.y),
            visibleMinY: visibleMinY,
            visibleMaxY: visibleMaxY,
            elapsedInHotZone: edgeHoldElapsed
        )
        let clampedDT: Double = min(deltaTime, MomentsGridAutoScrollPolicy.maximumStepDuration)
        edgeHoldElapsed = min(edgeHoldElapsed + clampedDT, MomentsGridAutoScrollPolicy.softStartDuration)

        let minOffsetY = Double(-insets.top)
        let maxOffsetY = max(
            minOffsetY,
            Double(collectionView.contentSize.height - collectionView.bounds.height + insets.bottom)
        )
        let currentY = Double(collectionView.contentOffset.y)
        let nextY: Double = MomentsGridAutoScrollPolicy.nextOffsetY(
            currentOffsetY: currentY,
            velocity: speed,
            deltaTime: deltaTime,
            minOffsetY: minOffsetY,
            maxOffsetY: maxOffsetY
        )
        let moved: Bool = abs(nextY - currentY) > 0.01
        guard moved else {
            // Reached the top or bottom scroll bound: resolve the endpoint tile
            // (in case clamped Y rests on section 0 header or bottom padding)
            // and stop the 120Hz timer immediately.
            applyClampedViewportSelection(for: viewportPoint, in: controller, visibleMinY: visibleMinY, visibleMaxY: visibleMaxY)
            stopAutoScroll()
            return false
        }
        collectionView.setContentOffset(CGPoint(x: collectionView.contentOffset.x, y: CGFloat(nextY)), animated: false)
        applyClampedViewportSelection(for: viewportPoint, in: controller, visibleMinY: visibleMinY, visibleMaxY: visibleMaxY)
        let reachedBound: Bool = (speed < 0 && nextY <= minOffsetY + 0.01)
            || (speed > 0 && nextY >= maxOffsetY - 0.01)
        if reachedBound {
            stopAutoScroll()
        }
        return true
    }

    // MARK: Internals

    private func applyClampedViewportSelection(
        for viewportPoint: CGPoint,
        in controller: MomentsGridController,
        visibleMinY: Double,
        visibleMaxY: Double
    ) {
        let collectionView: UICollectionView = controller.collectionView
        let clampedX: CGFloat = collectionView.bounds.width > 2
            ? min(max(viewportPoint.x, 1), collectionView.bounds.width - 1)
            : viewportPoint.x
        let clampedY: CGFloat = visibleMaxY > visibleMinY + 2
            ? CGFloat(min(max(Double(viewportPoint.y), visibleMinY + 1), visibleMaxY - 1))
            : viewportPoint.y
        let updatedContentPoint: CGPoint = controller.view.convert(
            CGPoint(x: clampedX, y: clampedY),
            to: collectionView
        )
        applyDragPoint(updatedContentPoint, allowBoundarySnap: session != nil)
    }

    private func clampedContentPoint(for viewportPoint: CGPoint, fallback: CGPoint) -> CGPoint {
        guard let controller else { return fallback }
        let collectionView: UICollectionView = controller.collectionView
        let insets: UIEdgeInsets = collectionView.adjustedContentInset
        let visibleMinY: CGFloat = insets.top
        let visibleMaxY: CGFloat = collectionView.bounds.height - insets.bottom
        let width: CGFloat = collectionView.bounds.width
        let outOfY: Bool = visibleMaxY > visibleMinY + 2 && (viewportPoint.y < visibleMinY || viewportPoint.y > visibleMaxY)
        let outOfX: Bool = width > 2 && (viewportPoint.x < 0 || viewportPoint.x > width)
        // Keep tile hits inside the visible viewport so holding a finger over
        // the top nav bar, bottom batch bar, or screen bezel never selects
        // obscured tiles underneath the chrome.
        if outOfY || outOfX {
            let clampedX: CGFloat = width > 2 ? min(max(viewportPoint.x, 1), width - 1) : viewportPoint.x
            let clampedY: CGFloat = visibleMaxY > visibleMinY + 2
                ? min(max(viewportPoint.y, visibleMinY + 1), visibleMaxY - 1)
                : viewportPoint.y
            return controller.view.convert(CGPoint(x: clampedX, y: clampedY), to: collectionView)
        }
        return fallback
    }

    private func applyDragPoint(_ contentPoint: CGPoint, allowBoundarySnap: Bool) {
        guard let controller else { return }
        let resolvedID: String? = photoID(atContentPoint: contentPoint)
            ?? (allowBoundarySnap ? boundarySnappedPhotoID(atContentPoint: contentPoint) : nil)
        guard let photoID = resolvedID else { return }
        if session == nil {
            let ordered: [String] = controller.orderedPhotoIDs
            session = MomentsGridDragSelectionSession(
                orderedIDs: ordered,
                anchorID: photoID,
                currentSelection: controller.selectedPhotoIDs
            )
        }
        guard let session, let next = session.selection(throughID: photoID) else { return }
        guard next != lastAppliedSelection else { return }
        lastAppliedSelection = next
        controller.applySelectionFromDriver(next)
    }

    /// Resolves the first or last photo when an already-anchored drag sweeps
    /// above the first section's header or below the last section's footer
    /// padding (for example at the top/bottom auto-scroll bounds). Never snaps
    /// across inter-section headers or before a drag is anchored.
    private func boundarySnappedPhotoID(atContentPoint point: CGPoint) -> String? {
        guard let controller, !controller.orderedPhotoIDs.isEmpty else { return nil }
        let geometry: MomentsGridGeometry = controller.layout.geometry
        let columns: Int = geometry.tier.columnCount
        let spacing: Double = geometry.tier.gridSpacing
        let side: Double = geometry.tileSide
        guard columns > 0, side > 0 else { return nil }

        let y = Double(point.y)
        var firstNonEmptySection: Int?
        var lastNonEmptySection: Int?
        for section in 0..<geometry.sectionCount where geometry.photoCount(inSection: section) > 0 {
            if firstNonEmptySection == nil {
                firstNonEmptySection = section
            }
            lastNonEmptySection = section
        }
        if let first = firstNonEmptySection, y < geometry.gridTop(section: first) - spacing {
            return controller.orderedPhotoIDs.first
        }
        if let last = lastNonEmptySection {
            let count: Int = geometry.photoCount(inSection: last)
            let rows: Int = (count + columns - 1) / columns
            let lastBottom: Double = geometry.gridTop(section: last)
                + Double(rows) * side
                + Double(max(rows - 1, 0)) * spacing
            if y > lastBottom + spacing {
                return controller.orderedPhotoIDs.last
            }
        }
        return nil
    }

    /// Resolves the photo under `contentPoint`, bridging the thin gaps between
    /// adjacent tiles in a row so sweeping across columns never drops a frame.
    private func photoID(atContentPoint point: CGPoint) -> String? {
        guard let controller else { return nil }
        let collectionView: UICollectionView = controller.collectionView
        if let indexPath = collectionView.indexPathForItem(at: point),
           let photo = controller.photo(at: indexPath) {
            return photo.id
        }
        let geometry: MomentsGridGeometry = controller.layout.geometry
        let y = Double(point.y)
        let x = Double(point.x)
        let spacing: Double = geometry.tier.gridSpacing
        let side: Double = geometry.tileSide
        let pitch: Double = side + spacing
        let columns: Int = geometry.tier.columnCount
        guard columns > 0, pitch > 0 else { return nil }

        for section in geometry.sections(meeting: y - spacing, y + spacing) {
            let count: Int = geometry.photoCount(inSection: section)
            guard count > 0 else { continue }
            let gridTop: Double = geometry.gridTop(section: section)
            let rows: Int = (count + columns - 1) / columns
            let gridBottom: Double = gridTop + Double(rows) * side + Double(max(rows - 1, 0)) * spacing
            guard y >= gridTop - spacing, y <= gridBottom + spacing else { continue }
            let row: Int = min(max(Int(((y - gridTop) / pitch).rounded(.down)), 0), rows - 1)
            let column: Int = min(max(Int(((x - geometry.tier.horizontalInset) / pitch).rounded(.down)), 0), columns - 1)
            let item: Int = min(row * columns + column, count - 1)
            if let photo = controller.photo(at: IndexPath(item: item, section: section)) {
                return photo.id
            }
        }
        return nil
    }

    private func updateAutoScroll(for viewportPoint: CGPoint) {
        guard let controller else { return }
        let collectionView: UICollectionView = controller.collectionView
        let insets: UIEdgeInsets = collectionView.adjustedContentInset
        let speed: Double = MomentsGridAutoScrollPolicy.velocity(
            touchY: Double(viewportPoint.y),
            visibleMinY: Double(insets.top),
            visibleMaxY: Double(collectionView.bounds.height - insets.bottom)
        )
        if abs(speed) > 0.1 {
            let direction: Int = speed > 0 ? 1 : -1
            if direction != edgeScrollDirection {
                edgeScrollDirection = direction
                edgeHoldElapsed = 0
            }
            let minOffsetY = Double(-insets.top)
            let maxOffsetY = max(
                minOffsetY,
                Double(collectionView.contentSize.height - collectionView.bounds.height + insets.bottom)
            )
            let currentY = Double(collectionView.contentOffset.y)
            let canScrollFurther: Bool = (speed < 0 && currentY > minOffsetY + 0.5)
                || (speed > 0 && currentY < maxOffsetY - 0.5)
            if canScrollFurther {
                startAutoScrollIfNeeded()
            } else {
                stopAutoScroll()
            }
        } else {
            stopAutoScroll()
        }
    }

    private func startAutoScrollIfNeeded() {
        guard displayLink == nil else { return }
        lastTickTimestamp = nil
        let proxy = MomentsGridDisplayLinkProxy(owner: self) { [weak self] link in
            self?.tickAutoScroll(link)
        }
        let link = CADisplayLink(target: proxy, selector: #selector(MomentsGridDisplayLinkProxy.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopAutoScroll() {
        displayLink?.invalidate()
        displayLink = nil
        lastTickTimestamp = nil
        edgeHoldElapsed = 0
        edgeScrollDirection = 0
    }

    private func tickAutoScroll(_ link: CADisplayLink) {
        let now: CFTimeInterval = link.timestamp
        let dt: Double
        if let last = lastTickTimestamp {
            dt = max(0, now - last)
        } else {
            dt = link.targetTimestamp > now ? (link.targetTimestamp - now) : (1.0 / 60.0)
        }
        lastTickTimestamp = now
        _ = stepAutoScroll(deltaTime: dt)
    }

    // MARK: UIGestureRecognizerDelegate

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard isSelecting,
              let pan = gestureRecognizer as? MomentsGridSlideSelectPanRecognizer,
              let controller,
              !controller.pinch.isActive,
              controller.pinch.acceptsTaps,
              !controller.sections.isEmpty else {
            return false
        }
        let view: UIView = controller.view
        let touchDelta: CGPoint = pan.touchDelta
        let translation: CGPoint = pan.translation(in: view)
        let velocity: CGPoint = pan.velocity(in: view)
        return MomentsGridSlideSelectPolicy.shouldBeginSlideSelect(
            touchDeltaX: Double(touchDelta.x),
            touchDeltaY: Double(touchDelta.y),
            translationX: Double(translation.x),
            translationY: Double(translation.y),
            velocityX: Double(velocity.x),
            velocityY: Double(velocity.y)
        )
    }

    /// Allows simultaneous recognition with `MomentsGridPinchDriver` so a
    /// staggered two-finger pinch whose first finger drifted sideways still
    /// recognizes and hands off cleanly (reverting the stray tile selection).
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        otherGestureRecognizer is UIPinchGestureRecognizer
            || otherGestureRecognizer.delegate is MomentsGridPinchDriver
    }

    /// While selecting, horizontal slide-select takes priority over vertical
    /// scroll panning, root tab-swipe and the sideways-swipe guard; vertical
    /// drags fail immediately in `gestureRecognizerShouldBegin` and fall
    /// through to normal vertical scrolling.
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard isSelecting else { return false }
        if let collectionView = controller?.collectionView,
           otherGestureRecognizer === collectionView.panGestureRecognizer {
            return true
        }
        return otherGestureRecognizer.delegate is PhoneNativeTabTransitionCoordinator
            || otherGestureRecognizer.delegate is PhoneSidewaysSwipeGuard
    }
}
