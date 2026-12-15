import MomentsCore
import QuartzCore
import UIKit

// One-finger horizontal drag-to-select with edge auto-scrolling on the iPhone
// Moments grid, matching Apple Photos 1:1 (item #9):
// - Horizontal start (|dx| > |dy| * 1.15) locks into continuous range selection;
//   vertical start yields immediately to UICollectionView vertical scrolling.
// - The first touched tile's inverse state chooses select vs deselect for the
//   entire drag, and dragging backward restores tiles to the pre-drag snapshot.
// - Holding near the visible top/bottom edge (<= 36 pt) drives a 60-120 Hz
//   CADisplayLink auto-scroll while extending the selection continuously.
// - While selecting, takes priority over root tab-swipe and sideways-swipe
//   guard so sweeping across a row never accidentally switches tabs.
//
// Algorithm ideas inspired by ZLPhotoBrowser (Apache-2.0) and HXPhotoPicker
// (MIT) slide-select + CADisplayLink edge auto-scroll; no code is copied.
@MainActor
final class MomentsGridSelectionDriver: NSObject, UIGestureRecognizerDelegate {
    static let recognizerName = "moments.gridSlideSelect"

    private weak var controller: MomentsGridController?
    private(set) var panRecognizer: UIPanGestureRecognizer?
    private var session: MomentsGridDragSelectionSession?
    private var lastAppliedSelection: Set<String>?
    private var lastTouchViewportPoint: CGPoint?
    private var displayLink: CADisplayLink?
    private var lastTickTimestamp: CFTimeInterval?
    /// Tracks whether the active horizontal pan was started on a photo vs empty
    /// chrome (still consumed while selecting so it never switches tabs).
    private(set) var isDragging = false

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

    func attach(to collectionView: UICollectionView) {
        guard panRecognizer == nil else { return }
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.name = Self.recognizerName
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = true
        pan.delaysTouchesBegan = false
        pan.delaysTouchesEnded = false
        pan.isEnabled = isSelecting
        pan.delegate = self
        collectionView.addGestureRecognizer(pan)
        panRecognizer = pan
    }

    func cancelActiveDrag() {
        stopAutoScroll()
        session = nil
        lastAppliedSelection = nil
        lastTouchViewportPoint = nil
        isDragging = false
        if let pan = panRecognizer, pan.state == .began || pan.state == .changed {
            pan.isEnabled = false
            pan.isEnabled = isSelecting
        }
    }

    // MARK: Gesture handling

    @objc
    private func handlePan(_ pan: UIPanGestureRecognizer) {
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
            beginSlideSelection(atContentPoint: contentPoint, viewportPoint: viewportPoint)
        case .changed:
            updateSlideSelection(atContentPoint: contentPoint, viewportPoint: viewportPoint)
        case .ended, .cancelled, .failed:
            endSlideSelection()
        default:
            break
        }
    }

    /// Starts one drag-selection pass at `contentPoint` / `viewportPoint`.
    /// Exposed internally so unit tests can drive drag-select deterministically.
    func beginSlideSelection(atContentPoint contentPoint: CGPoint, viewportPoint: CGPoint) {
        guard let controller, isSelecting else { return }
        isDragging = true
        lastTouchViewportPoint = viewportPoint
        session = nil
        lastAppliedSelection = controller.selectedPhotoIDs
        applyDragPoint(contentPoint)
        updateAutoScroll(for: viewportPoint)
    }

    /// Advances an active drag-selection pass to `contentPoint` / `viewportPoint`.
    func updateSlideSelection(atContentPoint contentPoint: CGPoint, viewportPoint: CGPoint) {
        guard isSelecting, isDragging else { return }
        lastTouchViewportPoint = viewportPoint
        applyDragPoint(contentPoint)
        updateAutoScroll(for: viewportPoint)
    }

    /// Finishes the current drag-selection pass and stops any edge auto-scroll.
    func endSlideSelection() {
        stopAutoScroll()
        session = nil
        lastAppliedSelection = nil
        lastTouchViewportPoint = nil
        isDragging = false
    }

    /// Advances edge auto-scroll by `deltaTime` seconds; returns whether
    /// `contentOffset.y` moved. Exposed for deterministic unit tests.
    @discardableResult
    func stepAutoScroll(deltaTime: Double) -> Bool {
        guard isSelecting, isDragging,
              let controller,
              let viewportPoint = lastTouchViewportPoint else {
            stopAutoScroll()
            return false
        }
        let collectionView: UICollectionView = controller.collectionView
        let insets: UIEdgeInsets = collectionView.adjustedContentInset
        let visibleMinY = Double(insets.top)
        let visibleMaxY = Double(collectionView.bounds.height - insets.bottom)
        let speed: Double = MomentsGridAutoScrollPolicy.velocity(
            touchY: Double(viewportPoint.y),
            visibleMinY: visibleMinY,
            visibleMaxY: visibleMaxY
        )
        guard abs(speed) > 0.1 else {
            stopAutoScroll()
            return false
        }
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
        if moved {
            collectionView.setContentOffset(CGPoint(x: collectionView.contentOffset.x, y: CGFloat(nextY)), animated: false)
            let updatedContentPoint = CGPoint(
                x: viewportPoint.x + collectionView.contentOffset.x,
                y: viewportPoint.y + collectionView.contentOffset.y
            )
            applyDragPoint(updatedContentPoint)
        }
        return moved
    }

    // MARK: Internals

    private func applyDragPoint(_ contentPoint: CGPoint) {
        guard let controller, let photoID = photoID(atContentPoint: contentPoint) else { return }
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
            startAutoScrollIfNeeded()
        } else {
            stopAutoScroll()
        }
    }

    private func startAutoScrollIfNeeded() {
        guard displayLink == nil else { return }
        lastTickTimestamp = nil
        let link = CADisplayLink(target: self, selector: #selector(tickAutoScroll(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopAutoScroll() {
        displayLink?.invalidate()
        displayLink = nil
        lastTickTimestamp = nil
    }

    @objc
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
              let pan = gestureRecognizer as? UIPanGestureRecognizer,
              let controller,
              !controller.pinch.isActive,
              !controller.sections.isEmpty else {
            return false
        }
        let view: UIView = controller.view
        let translation: CGPoint = pan.translation(in: view)
        let velocity: CGPoint = pan.velocity(in: view)
        return MomentsGridSlideSelectPolicy.shouldBeginSlideSelect(
            translationX: Double(translation.x),
            translationY: Double(translation.y),
            velocityX: Double(velocity.x),
            velocityY: Double(velocity.y)
        )
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        false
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
