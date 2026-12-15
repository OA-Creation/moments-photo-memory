import ObjectiveC
import SwiftUI
import UIKit

/// Pure rule for the sideways-swipe guard: a one-finger drag counts as a
/// sideways swipe by the same angle the tab swipe uses.
enum PhoneSidewaysSwipePolicy {
    /// Whether a pan moving at `velocity` (or, before it has a velocity, by
    /// `translation`) is a sideways swipe.
    static func isSideways(velocity: CGPoint, translation: CGPoint) -> Bool {
        let useVelocity: Bool = abs(velocity.x) > 1
        let dx: CGFloat = useVelocity ? velocity.x : translation.x
        let dy: CGFloat = useVelocity ? velocity.y : translation.y
        guard dx.isFinite, dy.isFinite else { return false }
        return abs(dx) > 0 && abs(dx) > abs(dy) * PhoneNativeTabSwipePolicy.horizontalAngleRatio
    }
}

extension View {
    /// Makes a sideways swipe on this page a swipe, never a tap (maple
    /// 2026-12-12).
    ///
    /// A sideways swipe belongs to the tab swipe (`Recent ↔ Chapters ↔
    /// Moments`) at the root and to the back-swipe on a pushed page. Where
    /// neither wants it (to the left on the last tab, to the right on the
    /// first, from the leading edge at the root, to the left on a pushed
    /// page) nothing else took it either, since the page scrolls only up and
    /// down, so the photo or card under the finger took it as a tap when the
    /// finger lifted. This adds a pan to the page's view that waits for both
    /// of those to decline, then takes the swipe and does nothing with it,
    /// which cancels the tap the way a scroll does. Horizontal scroll views,
    /// text fields and controls keep their own swipes; a pinch and a long-press
    /// menu are left alone.
    func phoneSidewaysSwipeGuard(isEnabled: Bool = true) -> some View {
        background(PhoneSidewaysSwipeGuardBridge(isEnabled: isEnabled))
    }
}

private struct PhoneSidewaysSwipeGuardBridge: UIViewControllerRepresentable {
    let isEnabled: Bool

    func makeUIViewController(context: Context) -> SidewaysSwipeGuardInstaller {
        SidewaysSwipeGuardInstaller(isEnabled: isEnabled)
    }

    func updateUIViewController(_ uiViewController: SidewaysSwipeGuardInstaller, context: Context) {
        uiViewController.isGuardEnabled = isEnabled
        uiViewController.installIfPossible()
    }
}

private final class SidewaysSwipeGuardInstaller: UIViewController {
    var isGuardEnabled: Bool

    init(isEnabled: Bool) {
        self.isGuardEnabled = isEnabled
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let container = UIView(frame: .zero)
        container.isUserInteractionEnabled = false
        container.isHidden = true
        view = container
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        installIfPossible()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        installIfPossible()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        installIfPossible()
    }

    /// Attaches the guard to the page's own view: the view controller this
    /// page is pushed as (the child of its navigation controller), so it
    /// sees only touches on this page.
    func installIfPossible() {
        var pageController: UIViewController? = parent
        while let current = pageController {
            if current.parent is UINavigationController {
                break
            }
            pageController = current.parent
        }
        guard let pageView = (pageController ?? parent)?.view else { return }
        PhoneSidewaysSwipeGuard.attach(to: pageView, isEnabled: isGuardEnabled)
    }
}

/// The page's sideways-swipe pan and its delegate (see
/// `View.phoneSidewaysSwipeGuard()`).
@MainActor
final class PhoneSidewaysSwipeGuard: NSObject, UIGestureRecognizerDelegate {
    private static var associationKey: UInt8 = 0
    private weak var panRecognizer: UIPanGestureRecognizer?

    static func attach(to view: UIView, isEnabled: Bool = true) {
        if let existing = objc_getAssociatedObject(view, &associationKey) as? PhoneSidewaysSwipeGuard {
            existing.panRecognizer?.isEnabled = isEnabled
            return
        }
        let guardDelegate = PhoneSidewaysSwipeGuard()
        objc_setAssociatedObject(view, &associationKey, guardDelegate, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        let pan = UIPanGestureRecognizer(target: guardDelegate, action: #selector(absorb(_:)))
        pan.name = "moments.sidewaysSwipeGuard"
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = true
        pan.delaysTouchesBegan = false
        pan.delaysTouchesEnded = false
        pan.isEnabled = isEnabled
        pan.delegate = guardDelegate
        view.addGestureRecognizer(pan)
        guardDelegate.panRecognizer = pan
    }

    /// The swipe is taken only so that nothing under it takes it as a tap.
    @objc
    private func absorb(_ pan: UIPanGestureRecognizer) {}

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        !PhoneInteractivePopCoordinator.isInsideHorizontalScrollView(touch.view)
            && !PhoneInteractivePopCoordinator.isInsideTextInputOrControl(touch.view)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer,
              let view = pan.view else {
            return false
        }
        return PhoneSidewaysSwipePolicy.isSideways(
            velocity: pan.velocity(in: view),
            translation: pan.translation(in: view)
        )
    }

    /// The tab swipe and the back-swipe come first: the guard takes only
    /// what they decline.
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        otherGestureRecognizer.delegate is PhoneNativeTabTransitionCoordinator
            || otherGestureRecognizer.delegate is PhoneInteractivePopCoordinator
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        otherGestureRecognizer is UIPinchGestureRecognizer
            || PhoneInteractivePopPolicy.isContextMenuRecognizer(named: otherGestureRecognizer.name)
    }
}
