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
    static func shouldRequireFailure(
        viewControllerCount: Int,
        hasPresentedViewController: Bool,
        isEdgePopRecognizer: Bool = true,
        otherIsContentPopRecognizer: Bool = false,
        otherRecognizerOnNavView: Bool
    ) -> Bool {
        guard viewControllerCount > 1,
              !hasPresentedViewController else {
            return false
        }
        if isEdgePopRecognizer && otherIsContentPopRecognizer {
            return true
        }
        return !otherRecognizerOnNavView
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
        hasActiveTextInputFirstResponder: Bool
    ) -> Bool {
        if isEdgePopRecognizer {
            return true
        }
        return !isInsideHorizontalScrollView
            && !isInsideTextInputOrControl
            && !hasActiveTextInputFirstResponder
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
    /// destinations for the cover-photo zoom transition.
    @Entry var chapterZoomNamespace: Namespace.ID? = nil
}

extension View {
    /// Restores UIKit's interactive leading-edge swipe-to-pop gesture on a
    /// pushed `NavigationStack` destination that hides the system navigation
    /// bar, and prevents underlying photo buttons from firing on a back-swipe.
    func phoneInteractivePopEnabled() -> some View {
        background(PhoneInteractivePopBridge())
    }

    /// Marks the chapter card's front cover photo as the zoom transition
    /// source when presented inside a stack that supplies `chapterZoomNamespace`.
    @ViewBuilder
    func chapterZoomSource(id: String?, in namespace: Namespace.ID?) -> some View {
        if let id, let namespace {
            matchedTransitionSource(id: id, in: namespace) { source in
                source.background(.clear)
            }
        } else {
            self
        }
    }

    /// Attaches a non-blocking horizontal pan recognizer to the enclosing
    /// root `UINavigationController.view` so root tabs can switch horizontally
    /// (`Recent ↔ Chapters ↔ Moments`) without interfering with vertical scroll
    /// views, child horizontal scroll strips, text inputs, or pushed pop/paging.
    func phoneRootTabSwipe(
        isEnabled: @escaping @MainActor () -> Bool,
        onSwipeEnded: @escaping @MainActor (_ translation: CGPoint, _ velocity: CGPoint, _ isRightToLeft: Bool) -> Void
    ) -> some View {
        background(PhoneRootTabSwipeBridge(isEnabled: isEnabled, onSwipeEnded: onSwipeEnded))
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
            return PhoneInteractivePopPolicy.shouldReceiveTouch(
                isEdgePopRecognizer: false,
                isInsideHorizontalScrollView: Self.isInsideHorizontalScrollView(touch.view),
                isInsideTextInputOrControl: Self.isInsideTextInputOrControl(touch.view),
                hasActiveTextInputFirstResponder: Self.hasActiveTextInputFirstResponder(in: nav.view.window ?? nav.view)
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
            otherRecognizerOnNavView: otherOnNavView
        )
    }
}

/// Zero-size UIKit bridge that attaches a non-blocking horizontal root-tab
/// swipe recognizer to the enclosing `UINavigationController.view`.
private struct PhoneRootTabSwipeBridge: UIViewControllerRepresentable {
    let isEnabled: @MainActor () -> Bool
    let onSwipeEnded: @MainActor (_ translation: CGPoint, _ velocity: CGPoint, _ isRightToLeft: Bool) -> Void

    func makeUIViewController(context: Context) -> RootTabSwipeInstallerController {
        RootTabSwipeInstallerController(isEnabled: isEnabled, onSwipeEnded: onSwipeEnded)
    }

    func updateUIViewController(_ uiViewController: RootTabSwipeInstallerController, context: Context) {
        uiViewController.isEnabled = isEnabled
        uiViewController.onSwipeEnded = onSwipeEnded
        uiViewController.installIfPossible()
    }
}

private final class RootTabSwipeInstallerController: UIViewController {
    var isEnabled: @MainActor () -> Bool
    var onSwipeEnded: @MainActor (_ translation: CGPoint, _ velocity: CGPoint, _ isRightToLeft: Bool) -> Void

    init(
        isEnabled: @escaping @MainActor () -> Bool,
        onSwipeEnded: @escaping @MainActor (_ translation: CGPoint, _ velocity: CGPoint, _ isRightToLeft: Bool) -> Void
    ) {
        self.isEnabled = isEnabled
        self.onSwipeEnded = onSwipeEnded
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

    func installIfPossible() {
        guard let nav = enclosingNavigationController() else { return }
        PhoneRootTabSwipeCoordinator.attach(
            to: nav,
            isEnabled: isEnabled,
            onSwipeEnded: onSwipeEnded
        )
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

/// Non-blocking `UIPanGestureRecognizer` coordinator associated with a root
/// tab's `UINavigationController` to support `Recent ↔ Chapters ↔ Moments`
/// horizontal swipes strictly at root depth (`viewControllers.count == 1`).
@MainActor
final class PhoneRootTabSwipeCoordinator: NSObject, UIGestureRecognizerDelegate {
    private static var associationKey: UInt8 = 0
    private weak var navigationController: UINavigationController?
    private weak var recognizer: UIPanGestureRecognizer?
    var isEnabled: @MainActor () -> Bool
    var onSwipeEnded: @MainActor (_ translation: CGPoint, _ velocity: CGPoint, _ isRightToLeft: Bool) -> Void

    private init(
        navigationController: UINavigationController,
        isEnabled: @escaping @MainActor () -> Bool,
        onSwipeEnded: @escaping @MainActor (_ translation: CGPoint, _ velocity: CGPoint, _ isRightToLeft: Bool) -> Void
    ) {
        self.navigationController = navigationController
        self.isEnabled = isEnabled
        self.onSwipeEnded = onSwipeEnded
        super.init()
    }

    static func attach(
        to navigationController: UINavigationController,
        isEnabled: @escaping @MainActor () -> Bool,
        onSwipeEnded: @escaping @MainActor (_ translation: CGPoint, _ velocity: CGPoint, _ isRightToLeft: Bool) -> Void
    ) {
        let coordinator: PhoneRootTabSwipeCoordinator
        if let existing = objc_getAssociatedObject(navigationController, &associationKey) as? PhoneRootTabSwipeCoordinator {
            coordinator = existing
            coordinator.isEnabled = isEnabled
            coordinator.onSwipeEnded = onSwipeEnded
        } else {
            coordinator = PhoneRootTabSwipeCoordinator(
                navigationController: navigationController,
                isEnabled: isEnabled,
                onSwipeEnded: onSwipeEnded
            )
            objc_setAssociatedObject(
                navigationController,
                &associationKey,
                coordinator,
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
        }
        if coordinator.recognizer == nil, let hostView = navigationController.view {
            let pan = UIPanGestureRecognizer(target: coordinator, action: #selector(handlePan(_:)))
            pan.maximumNumberOfTouches = 1
            pan.cancelsTouchesInView = false
            pan.delaysTouchesBegan = false
            pan.delaysTouchesEnded = false
            pan.delegate = coordinator
            hostView.addGestureRecognizer(pan)
            coordinator.recognizer = pan
        }
    }

    @objc
    private func handlePan(_ pan: UIPanGestureRecognizer) {
        guard pan.state == .ended,
              isEnabled(),
              let nav = navigationController,
              nav.viewControllers.count == 1,
              nav.transitionCoordinator == nil,
              nav.presentedViewController == nil,
              nav.tabBarController?.presentedViewController == nil,
              let hostView = nav.view else {
            return
        }
        let translation: CGPoint = pan.translation(in: hostView)
        let velocity: CGPoint = pan.velocity(in: hostView)
        let isRTL: Bool = hostView.effectiveUserInterfaceLayoutDirection == .rightToLeft
        onSwipeEnded(translation, velocity, isRTL)
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldReceive touch: UITouch
    ) -> Bool {
        guard isEnabled(),
              let nav = navigationController,
              nav.viewControllers.count == 1,
              nav.transitionCoordinator == nil,
              nav.presentedViewController == nil,
              nav.tabBarController?.presentedViewController == nil else {
            return false
        }
        if PhoneInteractivePopCoordinator.isInsideHorizontalScrollView(touch.view) {
            return false
        }
        if Self.isInsideTextInputOrTabBar(touch.view) {
            return false
        }
        if PhoneInteractivePopCoordinator.hasActiveTextInputFirstResponder(in: nav.view.window ?? nav.view) {
            return false
        }
        return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard isEnabled(),
              let nav = navigationController,
              nav.viewControllers.count == 1,
              nav.transitionCoordinator == nil,
              nav.presentedViewController == nil,
              nav.tabBarController?.presentedViewController == nil,
              let pan = gestureRecognizer as? UIPanGestureRecognizer,
              let hostView = nav.view else {
            return false
        }
        let velocity: CGPoint = pan.velocity(in: hostView)
        let translation: CGPoint = pan.translation(in: hostView)
        let absX: CGFloat = abs(velocity.x) > 1 ? abs(velocity.x) : abs(translation.x)
        let absY: CGFloat = abs(velocity.x) > 1 ? abs(velocity.y) : abs(translation.y)
        return absX > absY * PhoneRootTabSwipePolicy.horizontalAngleRatio
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        if let scrollView = otherGestureRecognizer.view as? UIScrollView {
            // Never block or delay vertical ScrollViews; child horizontal
            // ScrollViews are already excluded in `shouldReceive`.
            let isHorizontal: Bool = scrollView.contentSize.width > scrollView.bounds.width + 1
            return !isHorizontal
        }
        return false
    }

    private static func isInsideTextInputOrTabBar(_ view: UIView?) -> Bool {
        var current: UIView? = view
        while let candidate = current {
            if candidate is UITextView
                || candidate is UITextField
                || candidate is UITextInput
                || candidate is UISearchBar
                || candidate is UITabBar
                || candidate is UISlider
                || candidate is UISwitch {
                return true
            }
            current = candidate.superview
        }
        return false
    }
}
