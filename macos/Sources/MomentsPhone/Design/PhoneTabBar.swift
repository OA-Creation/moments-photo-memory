import MomentsCore
import ObjectiveC
import Observation
import SwiftUI
import UIKit

/// Pure deterministic decision rules for genuine UIKit `UITabBarController`
/// 1:1 interactive horizontal tab sliding (`Recent ↔ Chapters ↔ Moments`,
/// Item 111 Route 1).
enum PhoneNativeTabSwipePolicy {
    /// Leading-edge band (points) left untouched for system/navigation edge gestures.
    static let leadingEdgeExclusion: CGFloat = 24
    /// Horizontal velocity must exceed vertical velocity by at least this factor.
    static let horizontalAngleRatio: CGFloat = 1.25
    /// Minimum drag progress (`0...1`) that commits the tab switch on release.
    static let commitProgressThreshold: CGFloat = 0.30
    /// Minimum projected horizontal velocity (pt/s) toward the target tab that
    /// commits even before `commitProgressThreshold` is reached.
    static let commitVelocityThreshold: CGFloat = 420
    /// Duration for the interactive slide animator (`UIPercentDrivenInteractiveTransition`).
    static let transitionDuration: TimeInterval = 0.32

    /// Evaluates whether a touch may be tracked by the root horizontal tab-swipe
    /// recognizer without interfering with native `UITabBar` water-drop scrubbing,
    /// leading-edge gestures, child horizontal scroll views, text editing, or
    /// pushed navigation stacks.
    static func isTouchAllowed(
        leadingEdgeDistance: CGFloat,
        isInsideTabBar: Bool,
        isInsideHorizontalScrollView: Bool,
        isInsideTextInputOrControl: Bool,
        hasActiveTextInputFirstResponder: Bool,
        isAtRoot: Bool,
        isShowingModalOrSettings: Bool,
        isTransitioning: Bool
    ) -> Bool {
        guard isAtRoot,
              !isShowingModalOrSettings,
              !isTransitioning,
              !isInsideTabBar,
              !isInsideHorizontalScrollView,
              !isInsideTextInputOrControl,
              !hasActiveTextInputFirstResponder,
              leadingEdgeDistance.isFinite,
              leadingEdgeDistance >= leadingEdgeExclusion else {
            return false
        }
        return true
    }

    /// Resolves the adjacent destination tab index for a horizontal pan gesture
    /// when horizontal dominance clears `horizontalAngleRatio` and an adjacent
    /// tab exists in the swipe direction (RTL-aware).
    static func targetTabIndex(
        currentIndex: Int,
        tabCount: Int,
        velocityX: CGFloat,
        velocityY: CGFloat,
        isRightToLeft: Bool
    ) -> Int? {
        guard tabCount > 1,
              (0..<tabCount).contains(currentIndex),
              velocityX.isFinite,
              velocityY.isFinite else {
            return nil
        }
        let absX: CGFloat = abs(velocityX)
        let absY: CGFloat = abs(velocityY)
        guard absX > 0, absX > absY * horizontalAngleRatio else {
            return nil
        }
        let movesNext: Bool = isRightToLeft ? (velocityX > 0) : (velocityX < 0)
        let target: Int = currentIndex + (movesNext ? 1 : -1)
        guard (0..<tabCount).contains(target) else {
            return nil
        }
        return target
    }

    /// Visual screen-space sign (`+1` or `-1`) placing `toView` at
    /// `visualSlideSign * width` before sliding to `0` while `fromView` slides to
    /// `-visualSlideSign * width`.
    static func visualSlideSign(
        fromIndex: Int,
        toIndex: Int,
        isRightToLeft: Bool
    ) -> CGFloat {
        let delta: CGFloat = toIndex >= fromIndex ? 1 : -1
        return isRightToLeft ? -delta : delta
    }

    /// Clamped 1:1 interactive progress in `[0, 1]` from horizontal finger travel.
    static func interactiveProgress(
        translationX: CGFloat,
        containerWidth: CGFloat,
        visualSlideSign: CGFloat
    ) -> CGFloat {
        guard translationX.isFinite,
              containerWidth.isFinite,
              containerWidth > 1,
              visualSlideSign != 0 else {
            return 0
        }
        let travelTowardTarget: CGFloat = -visualSlideSign * translationX
        return min(max(travelTowardTarget / containerWidth, 0), 1)
    }

    /// Decides whether releasing an interactive horizontal tab drag should finish
    /// into the target tab or spring back to the source tab.
    static func shouldFinishTransition(
        progress: CGFloat,
        velocityX: CGFloat,
        visualSlideSign: CGFloat
    ) -> Bool {
        guard progress.isFinite, velocityX.isFinite, visualSlideSign != 0 else {
            return false
        }
        let velocityTowardTarget: CGFloat = -visualSlideSign * velocityX
        if velocityTowardTarget >= commitVelocityThreshold {
            return true
        }
        if velocityTowardTarget <= -commitVelocityThreshold {
            return false
        }
        return progress >= commitProgressThreshold
    }
}

extension View {
    /// Attaches genuine UIKit `UITabBarControllerDelegate` +
    /// `UIPercentDrivenInteractiveTransition` 1:1 horizontal page sliding to the
    /// enclosing native SwiftUI `TabView` without replacing or obstructing Apple's
    /// native iOS 26 Liquid Glass `UITabBar`.
    func phoneNativeTabInteractiveSwipe(
        isAtRoot: @escaping @MainActor () -> Bool,
        onTabCommitted: @escaping @MainActor (Int) -> Void
    ) -> some View {
        background(
            PhoneNativeTabInteractiveTransitionBridge(
                isAtRoot: isAtRoot,
                onTabCommitted: onTabCommitted
            )
        )
    }
}

/// Zero-size UIKit bridge locating the hosting `UITabBarController` of SwiftUI's
/// genuine `TabView` and installing `PhoneNativeTabTransitionCoordinator`.
struct PhoneNativeTabInteractiveTransitionBridge: UIViewControllerRepresentable {
    let isAtRoot: @MainActor () -> Bool
    let onTabCommitted: @MainActor (Int) -> Void

    func makeUIViewController(context: Context) -> NativeTabTransitionInstallerController {
        NativeTabTransitionInstallerController(
            isAtRoot: isAtRoot,
            onTabCommitted: onTabCommitted
        )
    }

    func updateUIViewController(
        _ uiViewController: NativeTabTransitionInstallerController,
        context: Context
    ) {
        uiViewController.isAtRoot = isAtRoot
        uiViewController.onTabCommitted = onTabCommitted
        uiViewController.installIfPossible()
    }
}

final class NativeTabTransitionInstallerController: UIViewController {
    var isAtRoot: @MainActor () -> Bool
    var onTabCommitted: @MainActor (Int) -> Void

    init(
        isAtRoot: @escaping @MainActor () -> Bool,
        onTabCommitted: @escaping @MainActor (Int) -> Void
    ) {
        self.isAtRoot = isAtRoot
        self.onTabCommitted = onTabCommitted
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
        guard let tabBarController = enclosingTabBarController() else { return }
        PhoneNativeTabTransitionCoordinator.attach(
            to: tabBarController,
            isAtRoot: isAtRoot,
            onTabCommitted: onTabCommitted
        )
    }

    private func enclosingTabBarController() -> UITabBarController? {
        if let tabBarController {
            return tabBarController
        }
        var ancestor: UIViewController? = parent
        while let current = ancestor {
            if let tabController = current as? UITabBarController {
                return tabController
            }
            if let tabController = current.tabBarController {
                return tabController
            }
            ancestor = current.parent
        }
        return nil
    }
}

/// Official `UITabBarControllerDelegate` + `UIPercentDrivenInteractiveTransition`
/// coordinator associated with SwiftUI's native `UITabBarController`.
///
/// Key guarantees (Item 111 Route 1):
/// - Preserves and forwards ALL non-transition delegate calls to SwiftUI's original
///   `UITabBarControllerDelegate` (including dynamic iOS 26 selector forwarding).
/// - Returns a custom `UIViewControllerAnimatedTransitioning` **ONLY** when an
///   interactive horizontal page drag (`interactionController != nil`) is active;
///   direct taps and water-drop lens scrubs on Apple's native `UITabBar` return
///   the system default (`nil`), keeping 100% pure Apple iOS 26 Liquid Glass feel.
/// - Enforces root-only, 24pt leading-edge, `UITabBar`, child horizontal
///   `UIScrollView`, text-input, and 1-finger (`maximumNumberOfTouches = 1`)
///   guardrails so vertical scrolling, `Moments` 2-finger pinch zoom, `Recent`
///   carousels, and pushed swipe-back remain completely conflict-free.
@MainActor
final class PhoneNativeTabTransitionCoordinator: NSObject, UITabBarControllerDelegate, UIGestureRecognizerDelegate {
    private static var associationKey: UInt8 = 0

    private weak var tabBarController: UITabBarController?
    private weak var originalDelegate: (any UITabBarControllerDelegate)?
    private weak var panRecognizer: UIPanGestureRecognizer?

    var isAtRoot: @MainActor () -> Bool
    var onTabCommitted: @MainActor (Int) -> Void

    private(set) var interactionController: UIPercentDrivenInteractiveTransition?
    private var activeVisualSlideSign: CGFloat?
    private var pendingSourceIndex: Int?
    private var pendingTargetIndex: Int?
    private var transitionDidStart = false
    private var isFinishingTransition = false

    private init(
        tabBarController: UITabBarController,
        isAtRoot: @escaping @MainActor () -> Bool,
        onTabCommitted: @escaping @MainActor (Int) -> Void
    ) {
        self.tabBarController = tabBarController
        self.isAtRoot = isAtRoot
        self.onTabCommitted = onTabCommitted
        super.init()
    }

    @discardableResult
    static func attach(
        to tabBarController: UITabBarController,
        isAtRoot: @escaping @MainActor () -> Bool,
        onTabCommitted: @escaping @MainActor (Int) -> Void
    ) -> PhoneNativeTabTransitionCoordinator {
        let coordinator: PhoneNativeTabTransitionCoordinator
        if let existing = objc_getAssociatedObject(tabBarController, &associationKey) as? PhoneNativeTabTransitionCoordinator {
            coordinator = existing
            coordinator.isAtRoot = isAtRoot
            coordinator.onTabCommitted = onTabCommitted
        } else {
            coordinator = PhoneNativeTabTransitionCoordinator(
                tabBarController: tabBarController,
                isAtRoot: isAtRoot,
                onTabCommitted: onTabCommitted
            )
            objc_setAssociatedObject(
                tabBarController,
                &associationKey,
                coordinator,
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
        }

        if tabBarController.delegate !== coordinator {
            if let existingDelegate = tabBarController.delegate, existingDelegate !== coordinator {
                coordinator.originalDelegate = existingDelegate
            }
            tabBarController.delegate = coordinator
        }

        if coordinator.panRecognizer == nil, let hostView = tabBarController.view {
            let pan = UIPanGestureRecognizer(target: coordinator, action: #selector(handlePan(_:)))
            pan.maximumNumberOfTouches = 1
            pan.cancelsTouchesInView = true
            pan.delaysTouchesBegan = false
            pan.delaysTouchesEnded = false
            pan.delegate = coordinator
            hostView.addGestureRecognizer(pan)
            coordinator.panRecognizer = pan
        }

        return coordinator
    }

    /// Exposed for deterministic unit tests verifying interactive transition
    /// animator selection vs non-interactive native `UITabBar` behavior.
    func beginTestInteractiveTransition(visualSlideSign: CGFloat, sourceIndex: Int, targetIndex: Int) {
        let interaction = UIPercentDrivenInteractiveTransition()
        interaction.completionCurve = UIView.AnimationCurve.easeOut
        interactionController = interaction
        activeVisualSlideSign = visualSlideSign
        pendingSourceIndex = sourceIndex
        pendingTargetIndex = targetIndex
        transitionDidStart = false
        isFinishingTransition = false
    }

    func endTestInteractiveTransition() {
        interactionController = nil
        activeVisualSlideSign = nil
        pendingSourceIndex = nil
        pendingTargetIndex = nil
        transitionDidStart = false
        isFinishingTransition = false
    }

    // MARK: Objective-C delegate forwarding (preserves all SwiftUI / iOS 26 hooks)

    override func responds(to aSelector: Selector!) -> Bool {
        if super.responds(to: aSelector) {
            return true
        }
        if let originalDelegate, originalDelegate.responds(to: aSelector) {
            return true
        }
        return false
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if !super.responds(to: aSelector),
           let originalDelegate,
           originalDelegate.responds(to: aSelector) {
            return originalDelegate
        }
        return super.forwardingTarget(for: aSelector)
    }

    // MARK: UITabBarControllerDelegate

    func tabBarController(
        _ tabBarController: UITabBarController,
        shouldSelect viewController: UIViewController
    ) -> Bool {
        if let allowed = originalDelegate?.tabBarController?(tabBarController, shouldSelect: viewController) {
            return allowed
        }
        return true
    }

    func tabBarController(
        _ tabBarController: UITabBarController,
        didSelect viewController: UIViewController
    ) {
        originalDelegate?.tabBarController?(tabBarController, didSelect: viewController)
        if let index = indexOf(viewController, in: tabBarController) {
            onTabCommitted(index)
        }
    }

    func tabBarController(
        _ tabBarController: UITabBarController,
        animationControllerForTransitionFrom fromVC: UIViewController,
        to toVC: UIViewController
    ) -> (any UIViewControllerAnimatedTransitioning)? {
        guard let visualSlideSign = activeVisualSlideSign,
              interactionController != nil else {
            return originalDelegate?.tabBarController?(
                tabBarController,
                animationControllerForTransitionFrom: fromVC,
                to: toVC
            )
        }
        transitionDidStart = true
        let sourceIndex: Int = pendingSourceIndex ?? indexOf(fromVC, in: tabBarController) ?? tabBarController.selectedIndex
        let targetIndex: Int = pendingTargetIndex ?? indexOf(toVC, in: tabBarController) ?? tabBarController.selectedIndex
        return PhoneNativeTabSlideAnimator(
            visualSlideSign: visualSlideSign,
            reduceMotion: UIAccessibility.isReduceMotionEnabled
        ) { [weak self] committed in
            self?.finishInteractiveTransitionCleanup(
                committed: committed,
                targetIndex: targetIndex,
                sourceIndex: sourceIndex
            )
        }
    }

    func tabBarController(
        _ tabBarController: UITabBarController,
        interactionControllerFor animationController: any UIViewControllerAnimatedTransitioning
    ) -> (any UIViewControllerInteractiveTransitioning)? {
        if animationController is PhoneNativeTabSlideAnimator {
            return interactionController
        }
        return originalDelegate?.tabBarController?(
            tabBarController,
            interactionControllerFor: animationController
        )
    }

    // MARK: UIGestureRecognizerDelegate

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldReceive touch: UITouch
    ) -> Bool {
        guard let tabBarController,
              let hostView = tabBarController.view else {
            return false
        }
        let activeNav: UINavigationController? = activeNavigationController(in: tabBarController)
        let navAtRoot: Bool = (activeNav?.viewControllers.count ?? 1) <= 1
        let locationInHost: CGPoint = touch.location(in: hostView)
        let isRTL: Bool = hostView.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let leadingDistance: CGFloat = isRTL
            ? (hostView.bounds.width - locationInHost.x)
            : locationInHost.x
        let isInsideTabBar: Bool = Self.isTouchInsideTabBar(
            touch,
            in: tabBarController,
            hostView: hostView,
            locationInHost: locationInHost
        )
        let isModalOrSettings: Bool = tabBarController.presentedViewController != nil
            || activeNav?.presentedViewController != nil
            || !isAtRoot()
        let isTransitioning: Bool = interactionController != nil
            || isFinishingTransition
            || tabBarController.transitionCoordinator != nil
            || activeNav?.transitionCoordinator != nil

        return PhoneNativeTabSwipePolicy.isTouchAllowed(
            leadingEdgeDistance: leadingDistance,
            isInsideTabBar: isInsideTabBar,
            isInsideHorizontalScrollView: PhoneInteractivePopCoordinator.isInsideHorizontalScrollView(touch.view),
            isInsideTextInputOrControl: Self.isInsideTextInputOrSlider(touch.view),
            hasActiveTextInputFirstResponder: PhoneInteractivePopCoordinator.hasActiveTextInputFirstResponder(in: hostView.window ?? hostView),
            isAtRoot: navAtRoot && isAtRoot(),
            isShowingModalOrSettings: isModalOrSettings,
            isTransitioning: isTransitioning
        )
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer,
              let tabBarController,
              let hostView = tabBarController.view,
              interactionController == nil,
              !isFinishingTransition,
              tabBarController.transitionCoordinator == nil,
              tabBarController.presentedViewController == nil,
              isAtRoot() else {
            return false
        }
        if let activeNav = activeNavigationController(in: tabBarController),
           activeNav.viewControllers.count > 1 || activeNav.transitionCoordinator != nil || activeNav.presentedViewController != nil {
            return false
        }
        let tabCount: Int = self.tabCount(in: tabBarController)
        let currentIndex: Int = tabBarController.selectedIndex
        let velocity: CGPoint = pan.velocity(in: hostView)
        let translation: CGPoint = pan.translation(in: hostView)
        let effectiveVX: CGFloat = abs(velocity.x) > 1 ? velocity.x : translation.x
        let effectiveVY: CGFloat = abs(velocity.x) > 1 ? velocity.y : translation.y
        let isRTL: Bool = hostView.effectiveUserInterfaceLayoutDirection == .rightToLeft
        return PhoneNativeTabSwipePolicy.targetTabIndex(
            currentIndex: currentIndex,
            tabCount: tabCount,
            velocityX: effectiveVX,
            velocityY: effectiveVY,
            isRightToLeft: isRTL
        ) != nil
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
        // Let horizontal root-tab swipes lock cleanly ahead of vertical ScrollView
        // panning without delaying taps, pinches, or horizontal carousels.
        guard let scrollView = otherGestureRecognizer.view as? UIScrollView,
              otherGestureRecognizer === scrollView.panGestureRecognizer else {
            return false
        }
        let isHorizontalCarousel: Bool = scrollView.contentSize.width > scrollView.bounds.width + 1
        return !isHorizontalCarousel
    }

    // MARK: Interactive 120Hz Pan Handling

    @objc
    private func handlePan(_ pan: UIPanGestureRecognizer) {
        guard let tabBarController,
              let hostView = tabBarController.view else {
            return
        }
        let width: CGFloat = max(hostView.bounds.width, 1)
        let translation: CGPoint = pan.translation(in: hostView)
        let velocity: CGPoint = pan.velocity(in: hostView)
        let isRTL: Bool = hostView.effectiveUserInterfaceLayoutDirection == .rightToLeft

        switch pan.state {
        case .began:
            let currentIndex: Int = tabBarController.selectedIndex
            let count: Int = tabCount(in: tabBarController)
            let effectiveVX: CGFloat = abs(velocity.x) > 1 ? velocity.x : translation.x
            let effectiveVY: CGFloat = abs(velocity.x) > 1 ? velocity.y : translation.y
            guard let targetIndex = PhoneNativeTabSwipePolicy.targetTabIndex(
                currentIndex: currentIndex,
                tabCount: count,
                velocityX: effectiveVX,
                velocityY: effectiveVY,
                isRightToLeft: isRTL
            ) else {
                return
            }

            let slideSign: CGFloat = PhoneNativeTabSwipePolicy.visualSlideSign(
                fromIndex: currentIndex,
                toIndex: targetIndex,
                isRightToLeft: isRTL
            )
            let interaction = UIPercentDrivenInteractiveTransition()
            interaction.completionCurve = UIView.AnimationCurve.easeOut

            interactionController = interaction
            activeVisualSlideSign = slideSign
            pendingSourceIndex = currentIndex
            pendingTargetIndex = targetIndex
            transitionDidStart = false
            isFinishingTransition = false

            selectTab(at: targetIndex, in: tabBarController)

            if !transitionDidStart && tabBarController.transitionCoordinator == nil {
                // Fallback if UIKit switched synchronously without invoking custom transition.
                finishInteractiveTransitionCleanup(
                    committed: true,
                    targetIndex: targetIndex,
                    sourceIndex: currentIndex
                )
                return
            }

            let initialProgress: CGFloat = PhoneNativeTabSwipePolicy.interactiveProgress(
                translationX: translation.x,
                containerWidth: width,
                visualSlideSign: slideSign
            )
            interaction.update(min(max(initialProgress, 0.001), 0.999))

        case .changed:
            guard let interaction = interactionController,
                  let slideSign = activeVisualSlideSign else {
                return
            }
            let progress: CGFloat = PhoneNativeTabSwipePolicy.interactiveProgress(
                translationX: translation.x,
                containerWidth: width,
                visualSlideSign: slideSign
            )
            interaction.update(min(max(progress, 0.001), 0.999))

        case .ended:
            guard let interaction = interactionController,
                  let slideSign = activeVisualSlideSign else {
                return
            }
            let progress: CGFloat = PhoneNativeTabSwipePolicy.interactiveProgress(
                translationX: translation.x,
                containerWidth: width,
                visualSlideSign: slideSign
            )
            let shouldFinish: Bool = PhoneNativeTabSwipePolicy.shouldFinishTransition(
                progress: progress,
                velocityX: velocity.x,
                visualSlideSign: slideSign
            )
            isFinishingTransition = true
            interactionController = nil
            activeVisualSlideSign = nil
            interaction.completionSpeed = 1.0
            if shouldFinish {
                interaction.finish()
            } else {
                interaction.cancel()
            }

        case .cancelled, .failed:
            guard let interaction = interactionController else {
                return
            }
            isFinishingTransition = true
            interactionController = nil
            activeVisualSlideSign = nil
            interaction.completionSpeed = 1.0
            interaction.cancel()

        default:
            break
        }
    }

    private func finishInteractiveTransitionCleanup(
        committed: Bool,
        targetIndex: Int,
        sourceIndex: Int
    ) {
        interactionController = nil
        activeVisualSlideSign = nil
        pendingSourceIndex = nil
        pendingTargetIndex = nil
        transitionDidStart = false
        isFinishingTransition = false
        onTabCommitted(committed ? targetIndex : sourceIndex)
    }

    private func tabCount(in tabBarController: UITabBarController) -> Int {
        if let viewControllers = tabBarController.viewControllers, !viewControllers.isEmpty {
            return viewControllers.count
        }
        return tabBarController.tabs.count
    }

    private func selectTab(at index: Int, in tabBarController: UITabBarController) {
        if let viewControllers = tabBarController.viewControllers, viewControllers.indices.contains(index) {
            tabBarController.selectedIndex = index
        } else if tabBarController.tabs.indices.contains(index) {
            tabBarController.selectedTab = tabBarController.tabs[index]
        }
    }

    private func indexOf(_ viewController: UIViewController, in tabBarController: UITabBarController) -> Int? {
        if let viewControllers = tabBarController.viewControllers,
           let idx = viewControllers.firstIndex(where: { $0 === viewController }) {
            return idx
        }
        return nil
    }

    private func activeNavigationController(in tabBarController: UITabBarController) -> UINavigationController? {
        guard let selected = tabBarController.selectedViewController else { return nil }
        if let nav = selected as? UINavigationController {
            return nav
        }
        var queue: [UIViewController] = selected.children
        var head = 0
        while head < queue.count {
            let current = queue[head]
            head += 1
            if let nav = current as? UINavigationController {
                return nav
            }
            queue.append(contentsOf: current.children)
        }
        return nil
    }

    private static func isTouchInsideTabBar(
        _ touch: UITouch,
        in tabBarController: UITabBarController,
        hostView: UIView,
        locationInHost: CGPoint
    ) -> Bool {
        let tabBar: UITabBar = tabBarController.tabBar
        var current: UIView? = touch.view
        while let candidate = current {
            if candidate === tabBar || candidate is UITabBar {
                return true
            }
            current = candidate.superview
        }
        if !tabBar.isHidden, tabBar.alpha > 0.01, tabBar.window != nil {
            let tabBarFrameInHost: CGRect = tabBar.convert(tabBar.bounds, to: hostView)
            if !tabBarFrameInHost.isEmpty,
               tabBarFrameInHost.insetBy(dx: -8, dy: -12).contains(locationInHost) {
                return true
            }
        }
        return false
    }

    private static func isInsideTextInputOrSlider(_ view: UIView?) -> Bool {
        var current: UIView? = view
        while let candidate = current {
            if candidate is UITextView
                || candidate is UITextField
                || candidate is UITextInput
                || candidate is UISearchBar
                || candidate is UISlider
                || candidate is UISwitch {
                return true
            }
            current = candidate.superview
        }
        return false
    }
}

/// 120Hz side-by-side horizontal slide animator driven 1:1 by
/// `UIPercentDrivenInteractiveTransition` while Apple's genuine Liquid Glass
/// `UITabBar` floats above the transitioning pages.
@MainActor
final class PhoneNativeTabSlideAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    let visualSlideSign: CGFloat
    let reduceMotion: Bool
    private let onComplete: @MainActor (Bool) -> Void

    init(
        visualSlideSign: CGFloat,
        reduceMotion: Bool,
        onComplete: @escaping @MainActor (Bool) -> Void
    ) {
        self.visualSlideSign = visualSlideSign
        self.reduceMotion = reduceMotion
        self.onComplete = onComplete
        super.init()
    }

    func transitionDuration(using transitionContext: (any UIViewControllerContextTransitioning)?) -> TimeInterval {
        PhoneNativeTabSwipePolicy.transitionDuration
    }

    func animateTransition(using transitionContext: any UIViewControllerContextTransitioning) {
        guard let fromVC = transitionContext.viewController(forKey: .from),
              let toVC = transitionContext.viewController(forKey: .to),
              let fromView = transitionContext.view(forKey: .from) ?? fromVC.view,
              let toView = transitionContext.view(forKey: .to) ?? toVC.view else {
            transitionContext.completeTransition(false)
            onComplete(false)
            return
        }

        let containerView: UIView = transitionContext.containerView
        let rawFinalFrame: CGRect = transitionContext.finalFrame(for: toVC)
        let finalFrame: CGRect = rawFinalFrame.isEmpty ? containerView.bounds : rawFinalFrame
        let width: CGFloat = max(finalFrame.width, containerView.bounds.width, 1)

        toView.frame = finalFrame
        if toView.superview !== containerView {
            containerView.addSubview(toView)
        }

        let sign: CGFloat = visualSlideSign
        if reduceMotion {
            fromView.transform = .identity
            toView.transform = .identity
            fromView.alpha = 1
            toView.alpha = 0
        } else {
            fromView.transform = .identity
            toView.transform = CGAffineTransform(translationX: sign * width, y: 0)
            fromView.alpha = 1
            toView.alpha = 1
        }

        UIView.animate(
            withDuration: transitionDuration(using: transitionContext),
            delay: 0,
            options: [UIView.AnimationOptions.curveLinear],
            animations: {
                if self.reduceMotion {
                    fromView.alpha = 0
                    toView.alpha = 1
                } else {
                    fromView.transform = CGAffineTransform(translationX: -sign * width, y: 0)
                    toView.transform = .identity
                }
            },
            completion: { _ in
                let cancelled: Bool = transitionContext.transitionWasCancelled
                fromView.transform = .identity
                toView.transform = .identity
                fromView.alpha = 1
                toView.alpha = 1
                if cancelled {
                    toView.removeFromSuperview()
                }
                transitionContext.completeTransition(!cancelled)
                self.onComplete(!cancelled)
            }
        )
    }
}

/// Isolated scroll-progress & directional collapse tracker kept for pure
/// `PhoneTabPagerMath` / `PhoneTabBarScrollState` consumers and unit tests.
@MainActor
@Observable
final class PhoneTabPagerProgress {
    private(set) var progress: Double
    private(set) var isCollapsed: Bool = false
    @ObservationIgnored private var scrollState = PhoneTabBarScrollState()

    init(initialTab: PhoneTab = .recent) {
        self.progress = PhoneTabPagerMath.progress(
            forTabIndex: initialTab.index,
            pageCount: PhoneTab.allCases.count
        )
    }

    func update(_ candidate: Double) {
        let clamped: Double = min(
            max(candidate, 0),
            Double(max(PhoneTab.allCases.count - 1, 0))
        )
        guard PhoneTabPagerMath.shouldCommitProgressUpdate(current: progress, candidate: clamped) else {
            return
        }
        progress = clamped
    }

    func snap(to tab: PhoneTab) {
        let target: Double = PhoneTabPagerMath.progress(
            forTabIndex: tab.index,
            pageCount: PhoneTab.allCases.count
        )
        if progress != target {
            progress = target
        }
    }

    func handleVerticalScroll(offsetY: Double) {
        if scrollState.update(scrollOffsetY: offsetY) {
            isCollapsed = scrollState.isCollapsed
        }
    }

    func expandTabBar() {
        if scrollState.expand() || isCollapsed {
            isCollapsed = false
        }
    }

    func resetScrollForTabSwitch(initialOffsetY: Double? = nil) {
        scrollState.resetForTabSwitch(initialOffsetY: initialOffsetY)
        if isCollapsed {
            isCollapsed = false
        }
    }
}
