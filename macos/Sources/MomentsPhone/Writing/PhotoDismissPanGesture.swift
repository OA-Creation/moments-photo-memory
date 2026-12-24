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
    /// Whether a single-finger drag that has just moved past the pan's start
    /// threshold should close the photo: `start` and `translation` in window
    /// points, plus live touch count and first-responder text-input state.
    let canBegin: (_ start: CGPoint, _ translation: CGSize, _ touchCount: Int, _ hasActiveTextInput: Bool) -> Bool
    /// Checked during `.began` / `.changed` so a second finger, active pinch,
    /// zoom, focused keyboard, or modal sheet cancels an in-flight pull-down.
    let shouldCancel: () -> Bool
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
            if recognizer.numberOfTouches != 1 || shouldCancel() {
                #if DEBUG
                PhotoPullLog.shared?.action(pan: recognizer, cancelledByPage: true)
                #endif
                // Toggling cancels the pan; the next call reports it.
                recognizer.isEnabled = false
                recognizer.isEnabled = true
                return
            }
            #if DEBUG
            PhotoPullLog.shared?.action(pan: recognizer)
            #endif
            onChanged(size)
        case .ended:
            #if DEBUG
            PhotoPullLog.shared?.action(pan: recognizer)
            #endif
            let velocity: CGPoint = recognizer.velocity(in: nil)
            onEnded(size, CGSize(width: velocity.x, height: velocity.y), false)
        case .cancelled, .failed:
            #if DEBUG
            PhotoPullLog.shared?.action(pan: recognizer)
            #endif
            onEnded(size, .zero, true)
        default:
            break
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var canBegin: (_ start: CGPoint, _ translation: CGSize, _ touchCount: Int, _ hasActiveTextInput: Bool) -> Bool

        init(canBegin: @escaping (_ start: CGPoint, _ translation: CGSize, _ touchCount: Int, _ hasActiveTextInput: Bool) -> Bool) {
            self.canBegin = canBegin
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
            let touchCount: Int = pan.numberOfTouches
            guard touchCount == 1 else {
                #if DEBUG
                PhotoPullLog.shared?.ask("close", pan: pan, begins: false)
                #endif
                return false
            }
            let location: CGPoint = pan.location(in: nil)
            let translation: CGPoint = pan.translation(in: nil)
            let start = CGPoint(x: location.x - translation.x, y: location.y - translation.y)
            let hasActiveTextInput: Bool = PhoneInteractivePopCoordinator.hasActiveTextInputFirstResponder(
                in: pan.view?.window ?? pan.view
            )
            let begins: Bool = canBegin(start, CGSize(width: translation.x, height: translation.y), touchCount, hasActiveTextInput)
            #if DEBUG
            PhotoPullLog.shared?.ask("close", pan: pan, begins: begins)
            #endif
            return begins
        }

        #if DEBUG
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            PhotoPullLog.shared?.touch(at: touch.location(in: nil))
            return true
        }
        #endif

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            otherGestureRecognizer is UIPinchGestureRecognizer
        }
    }
}
