import SwiftUI
import UIKit

/// The pull-down that closes `WritingPage`'s full-screen photo on non-zoom
/// `NavigationStack` routes (`ChapterRead`, `Recent`, deep links), as a UIKit
/// pan that only begins for a drag the page accepts (`canBegin`: downward, away
/// from the leading edge, photo fitted). Photos opened from the Moments grid
/// use iOS's system `.zoom` interactive dismissal (`PhonePhotoZoomTransition`)
/// instead.
///
/// A SwiftUI `DragGesture` on a page of the horizontal pager recognised every
/// drag past its minimum distance, sideways ones included, and the pager's
/// own pan then never began: a fitted photo could not be swiped to the next
/// one (Item 127). This pan fails as soon as the drag turns out sideways or
/// upwards, so the pager, the leading-edge back swipe and the zoom container
/// get the touch as if it were not there.
///
/// A second finger cancels it (the photo springs back) and goes on as a
/// pinch in the zoom container, which may recognise alongside it.
struct PhotoDismissPanGesture: UIGestureRecognizerRepresentable {
    /// Whether a drag that has just moved past the pan's start threshold
    /// should close the photo: `start` and `translation` in window points.
    let canBegin: (_ start: CGPoint, _ translation: CGSize) -> Bool
    /// The drag's translation in window points while it runs.
    let onChanged: (_ translation: CGSize) -> Void
    /// The drag's last translation and velocity; `cancelled` when it ended
    /// without the finger lifting (a second finger, the system).
    let onEnded: (_ translation: CGSize, _ velocity: CGSize, _ cancelled: Bool) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator(canBegin: canBegin)
    }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.delegate = context.coordinator
        return pan
    }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
        context.coordinator.canBegin = canBegin
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        let translation: CGPoint = recognizer.translation(in: nil)
        let size = CGSize(width: translation.x, height: translation.y)
        switch recognizer.state {
        case .began, .changed:
            if recognizer.numberOfTouches > 1 {
                // Toggling cancels the pan; the next call reports it.
                recognizer.isEnabled = false
                recognizer.isEnabled = true
                return
            }
            onChanged(size)
        case .ended:
            let velocity: CGPoint = recognizer.velocity(in: nil)
            onEnded(size, CGSize(width: velocity.x, height: velocity.y), false)
        case .cancelled, .failed:
            onEnded(size, .zero, true)
        default:
            break
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var canBegin: (_ start: CGPoint, _ translation: CGSize) -> Bool

        init(canBegin: @escaping (_ start: CGPoint, _ translation: CGSize) -> Bool) {
            self.canBegin = canBegin
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
            let location: CGPoint = pan.location(in: nil)
            let translation: CGPoint = pan.translation(in: nil)
            let start = CGPoint(x: location.x - translation.x, y: location.y - translation.y)
            return canBegin(start, CGSize(width: translation.x, height: translation.y))
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            otherGestureRecognizer is UIPinchGestureRecognizer
        }
    }
}
