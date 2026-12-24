import ObjectiveC
import SwiftUI
import UIKit

/// Pure decision rules for restoring `UINavigationController` interactive
/// swipe-back on pushed iPhone screens whose navigation bar is hidden
/// (`.toolbar(.hidden, for: .navigationBar)`), and for disambiguating
/// full-screen vertical pull-down dismissal from left-edge swipe-back.
enum PhoneInteractivePopPolicy {
    /// Minimum horizontal movement (points) before a horizontal drag is locked
    /// out of vertical pull-down dismissal.
    static let horizontalLockThreshold: CGFloat = 10
    /// Leading-edge band (points) reserved for interactive pop gestures.
    static let leadingEdgeBand: CGFloat = 36

    enum DismissDragAxis: Equatable {
        case verticalDismiss
        case ignored
    }

    /// Returns true only when `UINavigationController` can safely start an
    /// interactive pop without freezing on a root view controller or hijacking
    /// a vertical scroll near the leading edge.
    static func shouldBeginInteractivePop(
        viewControllerCount: Int,
        isTransitioning: Bool,
        hasPresentedViewController: Bool,
        velocity: CGPoint,
        isRightToLeft: Bool
    ) -> Bool {
        guard viewControllerCount > 1,
              !isTransitioning,
              !hasPresentedViewController else {
            return false
        }
        if velocity != .zero {
            let towardPop: CGFloat = isRightToLeft ? -velocity.x : velocity.x
            guard towardPop > 0, abs(velocity.x) > abs(velocity.y) else {
                return false
            }
        }
        return true
    }

    /// Requires gestures inside the pushed content view (scroll views and
    /// SwiftUI `NavigationLink` / `Button` tap recognizers on photos) to wait
    /// for the navigation controller's pop recognizer to fail first. Also lets
    /// the leading-edge pop recognizer take priority over the full-content pop
    /// recognizer, while never blocking other recognizers owned by `nav.view`
    /// (such as iOS 26 zoom transition dismissal gestures).
    ///
    /// The system context menu's own recognizers (`otherIsContextMenuDriver`,
    /// see `isContextMenuRecognizer(named:)`) never wait: a pop recognizer
    /// fails only when the finger lifts, so a long press would turn into a
    /// tap that opens the photo instead of its menu. A back-swipe moves the
    /// finger before the menu's press duration, which fails the menu, so
    /// swiping back still wins.
    static func shouldRequireFailure(
        viewControllerCount: Int,
        hasPresentedViewController: Bool,
        isEdgePopRecognizer: Bool = true,
        otherIsContentPopRecognizer: Bool = false,
        otherIsContextMenuDriver: Bool = false,
        otherRecognizerOnNavView: Bool
    ) -> Bool {
        guard viewControllerCount > 1,
              !hasPresentedViewController,
              !otherIsContextMenuDriver else {
            return false
        }
        if isEdgePopRecognizer && otherIsContentPopRecognizer {
            return true
        }
        return !otherRecognizerOnNavView
    }

    /// Whether a gesture recognizer belongs to UIKit's context menu (the
    /// long-press driver and the click presentation's relationship
    /// recognizers that `UIContextMenuInteraction` installs), told by the
    /// names UIKit gives them (iOS 26: `com.apple.UIKit.longPressClickDriverPrimary`,
    /// `com.apple.UIKit.clickPresentationFailure`,
    /// `com.apple.UIKit.clickPresentationExclusion`).
    static func isContextMenuRecognizer(named name: String?) -> Bool {
        guard let name else { return false }
        return name.hasPrefix("com.apple.UIKit.longPressClickDriver")
            || name.hasPrefix("com.apple.UIKit.clickPresentation")
    }

    /// Decides whether an interactive pop recognizer should receive a touch.
    /// The leading-edge recognizer stays active everywhere when the stack can
    /// pop, while iOS 26's full-content pop recognizer yields to horizontal
    /// scroll views, text inputs, UIControls, and any active text-input first
    /// responder so typing, cursor dragging, and selection are never hijacked.
    static func shouldReceiveTouch(
        isEdgePopRecognizer: Bool,
        isInsideHorizontalScrollView: Bool,
        isInsideTextInputOrControl: Bool,
        hasActiveTextInputFirstResponder: Bool,
        isInLeadingEdgeBand: Bool = false
    ) -> Bool {
        if isEdgePopRecognizer {
            return true
        }
        return !isInsideHorizontalScrollView
            && !isInsideTextInputOrControl
            && (!hasActiveTextInputFirstResponder || isInLeadingEdgeBand)
    }

    /// Locks the axis of `WritingPage`'s vertical pull-down dismiss drag so
    /// leading-edge swipe-back or horizontal swipes never fight with
    /// `UINavigationController` pop or jitter the full-screen photo.
    static func lockPhotoDismissDrag(
        leadingEdgeDistance: CGFloat,
        translation: CGSize
    ) -> DismissDragAxis? {
        let absX: CGFloat = abs(translation.width)
        let absY: CGFloat = abs(translation.height)
        if leadingEdgeDistance < leadingEdgeBand && absX >= absY {
            return .ignored
        }
        if translation.height > 0 && absY > absX {
            return .verticalDismiss
        }
        if absX >= absY && absX >= horizontalLockThreshold {
            return .ignored
        }
        return nil
    }
}

extension EnvironmentValues {
    /// Namespace shared between `ChaptersPage` cards and `ChapterReadPage`
    /// destinations for the zoom transition.
    @Entry var chapterZoomNamespace: Namespace.ID? = nil
}

extension View {
    /// Restores UIKit's interactive leading-edge swipe-to-pop gesture on a
    /// pushed `NavigationStack` destination that hides the system navigation
    /// bar, and prevents underlying photo buttons from firing on a back-swipe.
    func phoneInteractivePopEnabled() -> some View {
        background(PhoneInteractivePopBridge())
    }

    /// Marks a whole chapter card as the zoom transition's source when shown
    /// inside a stack that supplies `chapterZoomNamespace`: the card itself
    /// opens into the page and closes back into its place, with its own
    /// paper and corners on the way.
    @ViewBuilder
    func chapterZoomSource(id: String, in namespace: Namespace.ID?) -> some View {
        if let namespace {
            matchedTransitionSource(id: id, in: namespace) { source in
                source
                    .background(Paper.raised)
                    .clipShape(RoundedRectangle(cornerRadius: PhoneRadius.card, style: .continuous))
            }
        } else {
            self
        }
    }
}

/// Zero-size UIKit bridge embedded in pushed SwiftUI views to locate their
/// enclosing `UINavigationController` and attach `PhoneInteractivePopCoordinator`.
private struct PhoneInteractivePopBridge: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> InteractivePopInstallerController {
        InteractivePopInstallerController()
    }

    func updateUIViewController(_ uiViewController: InteractivePopInstallerController, context: Context) {
        uiViewController.installIfPossible()
    }
}

private final class InteractivePopInstallerController: UIViewController {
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

    func installIfPossible() {
        guard let nav = enclosingNavigationController() else { return }
        PhoneInteractivePopCoordinator.attach(to: nav)
    }

    private func enclosingNavigationController() -> UINavigationController? {
        if let nav = navigationController {
            return nav
        }
        var ancestor: UIViewController? = parent
        while let current = ancestor {
            if let nav = current as? UINavigationController {
                return nav
            }
            if let nav = current.navigationController {
                return nav
            }
            ancestor = current.parent
        }
        return nil
    }
}

/// Safe `UIGestureRecognizerDelegate` associated with a `UINavigationController`
/// so interactive pop works on pages with hidden navigation bars, never freezes
/// at the root view controller (`viewControllers.count <= 1`), and cancels
/// competing photo taps when a leading-edge back-swipe begins.
@MainActor
final class PhoneInteractivePopCoordinator: NSObject, UIGestureRecognizerDelegate {
    private static var associationKey: UInt8 = 0
    private weak var navigationController: UINavigationController?

    private init(navigationController: UINavigationController) {
        self.navigationController = navigationController
        super.init()
    }

    static func attach(to navigationController: UINavigationController) {
        let coordinator: PhoneInteractivePopCoordinator
        if let existing = objc_getAssociatedObject(navigationController, &associationKey) as? PhoneInteractivePopCoordinator {
            coordinator = existing
        } else {
            coordinator = PhoneInteractivePopCoordinator(navigationController: navigationController)
            objc_setAssociatedObject(
                navigationController,
                &associationKey,
                coordinator,
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
        }
        if let popGesture = navigationController.interactivePopGestureRecognizer {
            configure(popGesture, with: coordinator)
        }
        if let contentPopGesture = navigationController.interactiveContentPopGestureRecognizer {
            configure(contentPopGesture, with: coordinator)
        }
    }

    private static func configure(_ gesture: UIGestureRecognizer, with coordinator: PhoneInteractivePopCoordinator) {
        gesture.isEnabled = true
        gesture.cancelsTouchesInView = true
        if gesture.delegate !== coordinator {
            gesture.delegate = coordinator
        }
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let nav = navigationController else { return false }
        let velocity: CGPoint = (gestureRecognizer as? UIPanGestureRecognizer)?.velocity(in: nav.view) ?? .zero
        let isRTL: Bool = nav.view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        return PhoneInteractivePopPolicy.shouldBeginInteractivePop(
            viewControllerCount: nav.viewControllers.count,
            isTransitioning: nav.transitionCoordinator != nil,
            hasPresentedViewController: nav.presentedViewController != nil,
            velocity: velocity,
            isRightToLeft: isRTL
        )
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldReceive touch: UITouch
    ) -> Bool {
        guard let nav = navigationController,
              nav.viewControllers.count > 1,
              nav.presentedViewController == nil else {
            return false
        }
        let isEdgePop: Bool = gestureRecognizer === nav.interactivePopGestureRecognizer
        if !isEdgePop {
            let locationX: CGFloat = touch.location(in: nav.view).x
            let isRTL: Bool = nav.view.effectiveUserInterfaceLayoutDirection == .rightToLeft
            let leadingDistance: CGFloat = isRTL
                ? max(0, nav.view.bounds.width - locationX)
                : max(0, locationX)
            return PhoneInteractivePopPolicy.shouldReceiveTouch(
                isEdgePopRecognizer: false,
                isInsideHorizontalScrollView: Self.isInsideHorizontalScrollView(touch.view),
                isInsideTextInputOrControl: Self.isInsideTextInputOrControl(touch.view),
                hasActiveTextInputFirstResponder: Self.hasActiveTextInputFirstResponder(in: nav.view.window ?? nav.view),
                isInLeadingEdgeBand: leadingDistance < PhoneInteractivePopPolicy.leadingEdgeBand
            )
        }
        return true
    }

    static func isInsideHorizontalScrollView(_ view: UIView?) -> Bool {
        var current: UIView? = view
        while let candidate = current {
            if let scrollView = candidate as? UIScrollView,
               scrollView.isScrollEnabled,
               scrollView.contentSize.width > scrollView.bounds.width + 1 {
                return true
            }
            current = candidate.superview
        }
        return false
    }

    static func isInsideTextInputOrControl(_ view: UIView?) -> Bool {
        var current: UIView? = view
        while let candidate = current {
            if isTextInput(candidate) || candidate is UIControl {
                return true
            }
            current = candidate.superview
        }
        return false
    }

    static func hasActiveTextInputFirstResponder(in root: UIView?) -> Bool {
        guard let root else { return false }
        var stack: [UIView] = [root]
        while let current = stack.popLast() {
            if current.isFirstResponder, isInsideTextInput(current) {
                return true
            }
            if !current.subviews.isEmpty {
                stack.append(contentsOf: current.subviews)
            }
        }
        return false
    }

    private static func isInsideTextInput(_ view: UIView?) -> Bool {
        var current: UIView? = view
        while let candidate = current {
            if isTextInput(candidate) {
                return true
            }
            current = candidate.superview
        }
        return false
    }

    private static func isTextInput(_ view: UIView) -> Bool {
        view is UITextView || view is UITextField || view is UITextInput
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        false
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard let nav = navigationController else { return false }
        let isEdge: Bool = gestureRecognizer === nav.interactivePopGestureRecognizer
        let otherIsContent: Bool = otherGestureRecognizer === nav.interactiveContentPopGestureRecognizer
        let otherOnNavView: Bool = otherGestureRecognizer.view === nav.view
        return PhoneInteractivePopPolicy.shouldRequireFailure(
            viewControllerCount: nav.viewControllers.count,
            hasPresentedViewController: nav.presentedViewController != nil,
            isEdgePopRecognizer: isEdge,
            otherIsContentPopRecognizer: otherIsContent,
            otherIsContextMenuDriver: PhoneInteractivePopPolicy.isContextMenuRecognizer(named: otherGestureRecognizer.name),
            otherRecognizerOnNavView: otherOnNavView
        )
    }
}
