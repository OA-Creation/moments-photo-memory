import MomentsCore
import ObjectiveC
import Observation
import SwiftUI
import UIKit

/// How far and how fast a tab swipe had gone when it began.
///
/// After a quick swipe, UIKit can hand the pan to `.began` with its
/// translation and velocity both read as zero, and even
/// `gestureRecognizerShouldBegin` can read a distance with no velocity
/// (maple 2026-12-13: a quick swipe did nothing, a slow one worked; seen on
/// the simulator: `gestureRecognizerShouldBegin` read 150 points and no
/// speed, `.began` read 0). What the pan showed when it was allowed to begin
/// then stands in, the distance it had covered is carried into the slide,
/// and its speed is worked out from the time since the finger came down.
struct PhoneNativeTabSwipeStart: Equatable {
    /// The horizontal and vertical motion that picks the target tab: the
    /// velocity when there is one, else the translation.
    let directionX: CGFloat
    let directionY: CGFloat
    /// Added to the pan's own translation from `.began` on.
    let carriedTranslationX: CGFloat
    /// The best known horizontal speed (points per second), for a release
    /// that reads none; 0 when nothing is known.
    let velocityX: CGFloat
    /// `.began` read nothing and what was seen before stood in (a quick
    /// flick).
    let isMadeUp: Bool

    static let none = PhoneNativeTabSwipeStart(directionX: 0, directionY: 0, carriedTranslationX: 0, velocityX: 0, isMadeUp: false)

    /// How long a finger may rest before it lifts and still be flicking;
    /// held still for longer, it has stopped.
    static let flickReleaseWindow: TimeInterval = 0.1

    /// The horizontal speed a release is judged by (review of #585: a slow
    /// swipe held halfway and released went through).
    /// - A finger that rested longer than `flickReleaseWindow` before it
    ///   lifted (`stillBeforeLift`, in the touches' own time) has no speed:
    ///   UIKit works the speed out only from moves, so a finger held still
    ///   still reads the speed it had before it stopped.
    /// - Otherwise the release's own speed, when it reads one.
    /// - A quick flick whose release reads none (its start was made up,
    ///   `.began` read nothing) keeps the last speed seen.
    static func releaseVelocityX(
        read: CGFloat,
        lastSeen: CGFloat,
        startWasMadeUp: Bool,
        stillBeforeLift: TimeInterval?
    ) -> CGFloat {
        if let stillBeforeLift, stillBeforeLift > flickReleaseWindow {
            return 0
        }
        if abs(read) > 1 {
            return read
        }
        return startWasMadeUp ? lastSeen : read
    }

    static func resolve(
        beganTranslation: CGPoint,
        beganVelocity: CGPoint,
        seenTranslation: CGPoint?,
        seenVelocity: CGPoint?,
        secondsSinceTouchDown: TimeInterval?
    ) -> PhoneNativeTabSwipeStart {
        if abs(beganTranslation.x) > 0.5 || abs(beganVelocity.x) > 1 {
            let useVelocity: Bool = abs(beganVelocity.x) > 1
            return PhoneNativeTabSwipeStart(
                directionX: useVelocity ? beganVelocity.x : beganTranslation.x,
                directionY: useVelocity ? beganVelocity.y : beganTranslation.y,
                carriedTranslationX: 0,
                velocityX: useVelocity ? beganVelocity.x : 0,
                isMadeUp: false
            )
        }
        guard let seenTranslation else {
            return .none
        }
        var velocity: CGPoint = seenVelocity ?? .zero
        if abs(velocity.x) <= 1,
           let seconds = secondsSinceTouchDown,
           seconds > 0.001 {
            velocity = CGPoint(x: seenTranslation.x / seconds, y: seenTranslation.y / seconds)
        }
        let useVelocity: Bool = abs(velocity.x) > 1
        return PhoneNativeTabSwipeStart(
            directionX: useVelocity ? velocity.x : seenTranslation.x,
            directionY: useVelocity ? velocity.y : seenTranslation.y,
            carriedTranslationX: seenTranslation.x,
            velocityX: useVelocity ? velocity.x : 0,
            isMadeUp: true
        )
    }
}

/// The tab swipe's pan. It also notes, in the touches' own time (not
/// when the main thread gets to them), when the finger last moved and when
/// it lifted, so a release can tell a flick from a finger that stopped
/// first (`PhoneNativeTabSwipeStart.releaseVelocityX`).
final class PhoneTabSwipePan: UIPanGestureRecognizer {
    private var lastMoveTimestamp: TimeInterval?
    private var lastLocation: CGPoint?
    private var liftTimestamp: TimeInterval?

    /// How long the finger rested before it lifted; nil until it lifts.
    var stillBeforeLift: TimeInterval? {
        guard let liftTimestamp, let lastMoveTimestamp else { return nil }
        return max(0, liftTimestamp - lastMoveTimestamp)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if lastMoveTimestamp == nil, let touch = touches.first {
            lastMoveTimestamp = touch.timestamp
            lastLocation = touch.location(in: nil)
        }
        super.touchesBegan(touches, with: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        if let touch = touches.first {
            noteMoves(of: touch, in: event)
        }
        super.touchesMoved(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        if let touch = touches.first {
            noteMoves(of: touch, in: event)
            liftTimestamp = touch.timestamp
        }
        super.touchesEnded(touches, with: event)
    }

    /// Goes through every sample the event holds: when the main thread is
    /// busy, UIKit hands over the moves in one batch and the touch itself
    /// carries only the latest sample's time.
    private func noteMoves(of touch: UITouch, in event: UIEvent) {
        for sample in event.coalescedTouches(for: touch) ?? [touch] {
            let location: CGPoint = sample.location(in: nil)
            if let lastLocation, hypot(location.x - lastLocation.x, location.y - lastLocation.y) < 0.5 {
                continue
            }
            lastMoveTimestamp = sample.timestamp
            lastLocation = location
        }
    }

    override func reset() {
        super.reset()
        lastMoveTimestamp = nil
        lastLocation = nil
        liftTimestamp = nil
    }
}

/// The tab slide's interaction. UIKit starts the interactive transition a
/// moment after the tab is switched, and a quick flick can lift before it
/// has: a `finish()` sent then is lost and the slide stays paused halfway
/// for good (maple 2026-12-13, seen on the simulator after a quick swipe).
/// Progress that comes before the start is applied when it starts; a
/// release that comes before it is played one turn of the run loop later,
/// once UIKit has finished starting the transition (finishing it from
/// inside the start left it paused just the same).
///
/// After the release the slide goes on at the hand's speed
/// (`PageSlideSettle`). UIKit's own `finish()` cannot: it leaves at the same
/// speed however slow the hand was, about 5.4 screen widths a second. So the
/// slide stays interactive and a display link moves it, and UIKit gets its
/// `finish()` or `cancel()` for the last point. Until then a new swipe can
/// take hold of it (`hold()`).
final class PhoneTabSwipeInteraction: UIPercentDrivenInteractiveTransition {
    private(set) var hasStarted = false
    private var earlyProgress: CGFloat?
    /// A release that came before the start.
    private var earlyEnd: Release?
    /// Where the slide is, `0...1`.
    private(set) var progress: CGFloat = 0
    private var landsAtOnce = false
    private var settle: PageSlideSettle?
    private var settleStart: CFTimeInterval = 0
    private var settleTolerance: Double = 0
    private var displayLink: CADisplayLink?
    /// Completes the transition when UIKit has not done so soon after
    /// `finish()` or `cancel()`; does nothing once it is complete.
    var completeIfPending: (() -> Void)?
    /// Longer than UIKit needs for what is left, `land()` included.
    static let completionPatience: TimeInterval = 0.1

    private struct Release {
        let finishing: Bool
        let velocity: CGFloat
        let width: CGFloat
    }

    /// The finger has lifted and the slide is on its way to its end.
    var isSettling: Bool { displayLink != nil }

    override func startInteractiveTransition(_ transitionContext: any UIViewControllerContextTransitioning) {
        super.startInteractiveTransition(transitionContext)
        hasStarted = true
        if let earlyProgress {
            super.update(earlyProgress)
        }
        earlyProgress = nil
        if let earlyEnd {
            self.earlyEnd = nil
            DispatchQueue.main.async { [weak self] in
                self?.startSettling(earlyEnd)
            }
        }
    }

    override func update(_ percentComplete: CGFloat) {
        progress = percentComplete
        guard hasStarted else {
            earlyProgress = percentComplete
            return
        }
        super.update(percentComplete)
    }

    /// The finger lifted: go on to the new tab, or go back, from the speed
    /// of the hand (`velocity`, in slides a second, positive towards the new
    /// tab).
    func end(finishing: Bool, velocity: CGFloat, width: CGFloat) {
        let release = Release(finishing: finishing, velocity: velocity, width: width)
        guard hasStarted else {
            earlyEnd = release
            return
        }
        startSettling(release)
    }

    /// Stops the slide where it is, for a finger that takes hold of it again.
    func hold() {
        stopDisplayLink()
        settle = nil
    }

    /// Ends the slide without its slow last part, because the next touch is
    /// already there: whatever is left takes less than 0.06 s, so the tabs
    /// are at rest before that finger lifts.
    func land() {
        landsAtOnce = true
        completionSpeed = 6
        guard isSettling, let settle else { return }
        complete(finishing: settle.finishes)
    }

    private func startSettling(_ release: Release) {
        let settle = PageSlideSettle(
            start: Double(progress),
            velocity: Double(release.velocity),
            finishes: release.finishing,
            platform: .phone
        )
        // One point is too little to see; UIKit plays it.
        settleTolerance = 1 / Double(max(release.width, 1))
        guard !landsAtOnce, !settle.isSettled(at: 0, tolerance: settleTolerance) else {
            complete(finishing: release.finishing)
            return
        }
        self.settle = settle
        settleStart = CACurrentMediaTime()
        stopDisplayLink()
        // The link keeps this object until the slide has ended.
        let link = CADisplayLink(target: self, selector: #selector(settleTick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc
    private func settleTick(_ link: CADisplayLink) {
        guard let settle else {
            stopDisplayLink()
            return
        }
        let time: Double = max(link.targetTimestamp - settleStart, 0)
        guard !settle.isSettled(at: time, tolerance: settleTolerance) else {
            complete(finishing: settle.finishes)
            return
        }
        update(min(max(CGFloat(settle.progress(at: time)), 0.001), 0.999))
    }

    private func complete(finishing: Bool) {
        hold()
        if finishing {
            finish()
        } else {
            cancel()
        }
        // With only a point left, UIKit's own completion sometimes never came
        // (seen in a test window on the simulator, 2026-12-23). The tabs would
        // then stay in the transition for good, so it is not left to UIKit.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.completionPatience) {
            self.completeIfPending?()
        }
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }
}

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
    /// The whole slide's length for UIKit. The hand drives the slide and
    /// `PageSlideSettle` ends it, so it only shows in the last point, or when
    /// the slide lands early for the next touch.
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

    /// Finger speed (points a second) as slides a second, positive towards
    /// the target tab.
    static func slideVelocity(
        velocityX: CGFloat,
        containerWidth: CGFloat,
        visualSlideSign: CGFloat
    ) -> CGFloat {
        guard velocityX.isFinite, containerWidth.isFinite, containerWidth > 1 else { return 0 }
        return -visualSlideSign * velocityX / containerWidth
    }

    /// What to add to a new finger's translation so that a slide it takes
    /// hold of at `progress` stays where it is.
    static func heldTranslationX(
        progress: CGFloat,
        translationX: CGFloat,
        containerWidth: CGFloat,
        visualSlideSign: CGFloat
    ) -> CGFloat {
        -visualSlideSign * progress * containerWidth - translationX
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
        onTabCommitted: @escaping @MainActor (Int) -> Void,
        minimizeController: PhoneTabBarMinimizeController? = nil
    ) -> some View {
        background(
            PhoneNativeTabInteractiveTransitionBridge(
                isAtRoot: isAtRoot,
                onTabCommitted: onTabCommitted,
                minimizeController: minimizeController
            )
        )
    }
}

/// Zero-size UIKit bridge locating the hosting `UITabBarController` of SwiftUI's
/// genuine `TabView` and installing `PhoneNativeTabTransitionCoordinator`.
struct PhoneNativeTabInteractiveTransitionBridge: UIViewControllerRepresentable {
    let isAtRoot: @MainActor () -> Bool
    let onTabCommitted: @MainActor (Int) -> Void
    var minimizeController: PhoneTabBarMinimizeController? = nil

    func makeUIViewController(context: Context) -> NativeTabTransitionInstallerController {
        NativeTabTransitionInstallerController(
            isAtRoot: isAtRoot,
            onTabCommitted: onTabCommitted,
            minimizeController: minimizeController
        )
    }

    func updateUIViewController(
        _ uiViewController: NativeTabTransitionInstallerController,
        context: Context
    ) {
        uiViewController.isAtRoot = isAtRoot
        uiViewController.onTabCommitted = onTabCommitted
        uiViewController.minimizeController = minimizeController
        uiViewController.installIfPossible()
    }
}

final class NativeTabTransitionInstallerController: UIViewController {
    var isAtRoot: @MainActor () -> Bool
    var onTabCommitted: @MainActor (Int) -> Void
    weak var minimizeController: PhoneTabBarMinimizeController?

    init(
        isAtRoot: @escaping @MainActor () -> Bool,
        onTabCommitted: @escaping @MainActor (Int) -> Void,
        minimizeController: PhoneTabBarMinimizeController? = nil
    ) {
        self.isAtRoot = isAtRoot
        self.onTabCommitted = onTabCommitted
        self.minimizeController = minimizeController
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
        minimizeController?.attach(tabBarController: tabBarController)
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

    private(set) var interactionController: PhoneTabSwipeInteraction?
    private var activeVisualSlideSign: CGFloat?
    private var pendingSourceIndex: Int?
    private var pendingTargetIndex: Int?
    private var transitionDidStart = false
    private var isFinishingTransition = false
    /// The released slide while it comes to rest, its direction, and whether
    /// it goes on to the new tab.
    private var settlingInteraction: PhoneTabSwipeInteraction?
    private var settlingSlideSign: CGFloat = 1
    private var settlingFinishes = false
    /// A swipe to a further tab, begun while the last slide came to rest.
    private var waitingSwipe: WaitingSwipe?
    /// A tab tapped before the released slide had ended; it wins over the slide.
    private var tappedIndex: Int?
    /// SwiftUI has not yet taken in the tab the last slide committed; its
    /// update would select that tab over a slide begun now.
    private var isTakingInCommit = false

    private struct WaitingSwipe {
        let targetIndex: Int
        var translationX: CGFloat
        /// Set once its finger has lifted.
        var releaseVelocityX: CGFloat?
    }

    /// What the pan showed when it was allowed to begin.
    private var seenTranslation: CGPoint?
    private var seenVelocity: CGPoint?
    private var seenSecondsSinceTouchDown: TimeInterval?
    /// When the first finger of the current touch came down.
    private var touchDownTimestamp: TimeInterval?
    /// Carried into the pan's own translation (`PhoneNativeTabSwipeStart`).
    private var carriedTranslationX: CGFloat = 0
    /// The last horizontal velocity the pan reported, for a quick flick's
    /// release that reads none (`PhoneNativeTabSwipeStart.releaseVelocityX`).
    private var lastVelocityX: CGFloat = 0
    /// The slide's start was made up (`PhoneNativeTabSwipeStart.isMadeUp`).
    private var startWasMadeUp = false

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
            let pan = PhoneTabSwipePan(target: coordinator, action: #selector(handlePan(_:)))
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
        let interaction = PhoneTabSwipeInteraction()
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
            if settlingInteraction != nil {
                tappedIndex = index
            }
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
        let animator = PhoneNativeTabSlideAnimator(
            visualSlideSign: visualSlideSign,
            reduceMotion: UIAccessibility.isReduceMotionEnabled
        ) { [weak self] committed in
            self?.finishInteractiveTransitionCleanup(
                committed: committed,
                targetIndex: targetIndex,
                sourceIndex: sourceIndex
            )
        }
        interactionController?.completeIfPending = { animator.completeIfPending() }
        return animator
    }

    func tabBarController(
        _ tabBarController: UITabBarController,
        interactionControllerFor animationController: any UIViewControllerAnimatedTransitioning
    ) -> (any UIViewControllerInteractiveTransitioning)? {
        if animationController is PhoneNativeTabSlideAnimator {
            return interactionController ?? settlingInteraction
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
        if gestureRecognizer.state == .possible, gestureRecognizer.numberOfTouches == 0 {
            touchDownTimestamp = touch.timestamp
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
        // A slide coming to rest can be taken hold of; a touch on the tab bar
        // ends it, so the tap finds the tabs at rest.
        if isInsideTabBar {
            settlingInteraction?.land()
        }
        let isTransitioning: Bool = interactionController != nil
            || waitingSwipe != nil
            || (settlingInteraction == nil
                && (isFinishingTransition
                    || tabBarController.transitionCoordinator != nil
                    || activeNav?.transitionCoordinator != nil))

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
              waitingSwipe == nil,
              settlingInteraction != nil
                || (!isFinishingTransition && tabBarController.transitionCoordinator == nil),
              tabBarController.presentedViewController == nil,
              isAtRoot() else {
            return false
        }
        if let activeNav = activeNavigationController(in: tabBarController),
           activeNav.viewControllers.count > 1
            || (settlingInteraction == nil && activeNav.transitionCoordinator != nil)
            || activeNav.presentedViewController != nil {
            return false
        }
        let tabCount: Int = self.tabCount(in: tabBarController)
        let currentIndex: Int = restingIndex(in: tabBarController)
        let velocity: CGPoint = pan.velocity(in: hostView)
        let translation: CGPoint = pan.translation(in: hostView)
        let effectiveVX: CGFloat = abs(velocity.x) > 1 ? velocity.x : translation.x
        let effectiveVY: CGFloat = abs(velocity.x) > 1 ? velocity.y : translation.y
        let isRTL: Bool = hostView.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let allowed: Bool = PhoneNativeTabSwipePolicy.targetTabIndex(
            currentIndex: currentIndex,
            tabCount: tabCount,
            velocityX: effectiveVX,
            velocityY: effectiveVY,
            isRightToLeft: isRTL
        ) != nil
        seenTranslation = allowed ? translation : nil
        seenVelocity = allowed ? velocity : nil
        seenSecondsSinceTouchDown = touchDownTimestamp.map { ProcessInfo.processInfo.systemUptime - $0 }
        return allowed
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

    /// Not private, so tests can hand it a pan.
    @objc
    func handlePan(_ pan: UIPanGestureRecognizer) {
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
            let currentIndex: Int = restingIndex(in: tabBarController)
            let count: Int = tabCount(in: tabBarController)
            let start = PhoneNativeTabSwipeStart.resolve(
                beganTranslation: translation,
                beganVelocity: velocity,
                seenTranslation: seenTranslation,
                seenVelocity: seenVelocity,
                secondsSinceTouchDown: seenSecondsSinceTouchDown
            )
            seenTranslation = nil
            seenVelocity = nil
            seenSecondsSinceTouchDown = nil
            carriedTranslationX = start.carriedTranslationX
            lastVelocityX = start.velocityX
            startWasMadeUp = start.isMadeUp
            guard let targetIndex = PhoneNativeTabSwipePolicy.targetTabIndex(
                currentIndex: currentIndex,
                tabCount: count,
                velocityX: start.directionX,
                velocityY: start.directionY,
                isRightToLeft: isRTL
            ) else {
                return
            }

            if let settling = settlingInteraction {
                takeOver(settling, targetIndex: targetIndex, translationX: translation.x, width: width)
                return
            }
            if isTakingInCommit {
                waitingSwipe = WaitingSwipe(targetIndex: targetIndex, translationX: translation.x)
                return
            }
            beginSlide(
                from: currentIndex,
                to: targetIndex,
                translationX: translation.x,
                width: width,
                isRightToLeft: isRTL,
                in: tabBarController
            )

        case .changed:
            if abs(velocity.x) > 1 {
                lastVelocityX = velocity.x
            }
            waitingSwipe?.translationX = translation.x
            guard let interaction = interactionController,
                  let slideSign = activeVisualSlideSign else {
                return
            }
            let progress: CGFloat = PhoneNativeTabSwipePolicy.interactiveProgress(
                translationX: translation.x + carriedTranslationX,
                containerWidth: width,
                visualSlideSign: slideSign
            )
            interaction.update(min(max(progress, 0.001), 0.999))

        case .ended:
            let releaseVelocityX: CGFloat = PhoneNativeTabSwipeStart.releaseVelocityX(
                read: velocity.x,
                lastSeen: lastVelocityX,
                startWasMadeUp: startWasMadeUp,
                stillBeforeLift: (pan as? PhoneTabSwipePan)?.stillBeforeLift
            )
            if waitingSwipe != nil {
                waitingSwipe?.translationX = translation.x
                waitingSwipe?.releaseVelocityX = releaseVelocityX
                return
            }
            releaseSlide(translationX: translation.x, velocityX: releaseVelocityX, width: width)

        case .cancelled, .failed:
            waitingSwipe = nil
            endSlide(finishing: false, velocityX: 0, width: width)

        default:
            break
        }
    }

    /// The tab the pages rest on, or will once the released slide is done.
    private func restingIndex(in tabBarController: UITabBarController) -> Int {
        guard settlingInteraction != nil,
              let index = settlingFinishes ? pendingTargetIndex : pendingSourceIndex else {
            return tabBarController.selectedIndex
        }
        return index
    }

    /// A new swipe while the last slide comes to rest. Back the way it came,
    /// it takes hold of the slide where it is; on to a further tab, it lets
    /// the slide land and starts from there.
    private func takeOver(
        _ settling: PhoneTabSwipeInteraction,
        targetIndex: Int,
        translationX: CGFloat,
        width: CGFloat
    ) {
        let otherEnd: Int? = settlingFinishes ? pendingSourceIndex : pendingTargetIndex
        guard settling.isSettling, targetIndex == otherEnd else {
            waitingSwipe = WaitingSwipe(targetIndex: targetIndex, translationX: translationX)
            settling.land()
            return
        }
        settling.hold()
        settlingInteraction = nil
        isFinishingTransition = false
        interactionController = settling
        activeVisualSlideSign = settlingSlideSign
        carriedTranslationX = PhoneNativeTabSwipePolicy.heldTranslationX(
            progress: settling.progress,
            translationX: translationX,
            containerWidth: width,
            visualSlideSign: settlingSlideSign
        )
    }

    /// Starts the swipe that waited for the last slide to land. The page sets
    /// off from its place, not from where the finger has got to meanwhile.
    private func startWaitingSwipe() {
        guard let swipe = waitingSwipe else { return }
        waitingSwipe = nil
        guard let tabBarController,
              let hostView = tabBarController.view,
              interactionController == nil,
              !isFinishingTransition,
              tabBarController.transitionCoordinator == nil,
              tabBarController.presentedViewController == nil,
              isAtRoot(),
              abs(swipe.targetIndex - tabBarController.selectedIndex) == 1 else {
            return
        }
        let width: CGFloat = max(hostView.bounds.width, 1)
        carriedTranslationX = -swipe.translationX
        beginSlide(
            from: tabBarController.selectedIndex,
            to: swipe.targetIndex,
            translationX: swipe.translationX,
            width: width,
            isRightToLeft: hostView.effectiveUserInterfaceLayoutDirection == .rightToLeft,
            in: tabBarController
        )
        if let velocityX = swipe.releaseVelocityX {
            releaseSlide(translationX: swipe.translationX, velocityX: velocityX, width: width)
        }
    }

    private func beginSlide(
        from currentIndex: Int,
        to targetIndex: Int,
        translationX: CGFloat,
        width: CGFloat,
        isRightToLeft: Bool,
        in tabBarController: UITabBarController
    ) {
        let slideSign: CGFloat = PhoneNativeTabSwipePolicy.visualSlideSign(
            fromIndex: currentIndex,
            toIndex: targetIndex,
            isRightToLeft: isRightToLeft
        )
        let interaction = PhoneTabSwipeInteraction()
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
            translationX: translationX + carriedTranslationX,
            containerWidth: width,
            visualSlideSign: slideSign
        )
        interaction.update(min(max(initialProgress, 0.001), 0.999))
    }

    private func releaseSlide(translationX: CGFloat, velocityX: CGFloat, width: CGFloat) {
        guard let slideSign = activeVisualSlideSign else { return }
        let progress: CGFloat = PhoneNativeTabSwipePolicy.interactiveProgress(
            translationX: translationX + carriedTranslationX,
            containerWidth: width,
            visualSlideSign: slideSign
        )
        let shouldFinish: Bool = PhoneNativeTabSwipePolicy.shouldFinishTransition(
            progress: progress,
            velocityX: velocityX,
            visualSlideSign: slideSign
        )
        endSlide(finishing: shouldFinish, velocityX: velocityX, width: width)
    }

    private func endSlide(finishing: Bool, velocityX: CGFloat, width: CGFloat) {
        guard let interaction = interactionController,
              let slideSign = activeVisualSlideSign else {
            return
        }
        isFinishingTransition = true
        settlingInteraction = interaction
        settlingSlideSign = slideSign
        settlingFinishes = finishing
        interactionController = nil
        activeVisualSlideSign = nil
        interaction.completionSpeed = 1.0
        interaction.end(
            finishing: finishing,
            velocity: PhoneNativeTabSwipePolicy.slideVelocity(
                velocityX: velocityX,
                containerWidth: width,
                visualSlideSign: slideSign
            ),
            width: width
        )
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
        settlingInteraction = nil
        carriedTranslationX = 0
        if waitingSwipe == nil {
            lastVelocityX = 0
            startWasMadeUp = false
        }
        onTabCommitted(tappedIndex ?? (committed ? targetIndex : sourceIndex))
        tappedIndex = nil
        isTakingInCommit = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0 / 60) { [weak self] in
            self?.isTakingInCommit = false
            self?.startWaitingSwipe()
        }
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
    private var pendingCompletion: (() -> Void)?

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

        // Set first: with animations off, UIKit completes at once.
        pendingCompletion = {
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
            completion: { _ in self.completeIfPending() }
        )
    }

    /// Ends the transition once, whoever asks first: UIKit's animation, or
    /// the interaction when that one is overdue.
    func completeIfPending() {
        let completion = pendingCompletion
        pendingCompletion = nil
        completion?()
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

/// User-scroll phase simplified for pure unit testing of mid-list tab bar
/// expansion & re-minimization without needing live SwiftUI `ScrollPhase`.
enum PhoneVerticalScrollPhase: Equatable, Sendable {
    case idle
    case tracking
    case interacting
    case decelerating
    case animating

    init(_ phase: ScrollPhase) {
        switch phase {
        case .idle: self = .idle
        case .tracking: self = .tracking
        case .interacting: self = .interacting
        case .decelerating: self = .decelerating
        case .animating: self = .animating
        @unknown default: self = .idle
        }
    }

    var isUserDriven: Bool {
        switch self {
        case .tracking, .interacting, .decelerating: true
        case .idle, .animating: false
        }
    }

    var isActivelyDragging: Bool {
        self == .interacting || self == .tracking
    }
}

/// Quantized vertical scroll geometry sample captured from SwiftUI's
/// `.onScrollGeometryChange` on each root tab's vertical `ScrollView`.
struct PhoneVerticalScrollSample: Equatable, Sendable {
    /// Resting-top normalized vertical offset (`contentOffset.y + contentInsets.top`).
    /// `0` at resting top, `< 0` during top overscroll, `> maxOffsetY` during bottom overscroll.
    let offsetY: Double
    /// Maximum resting vertical scroll offset (`max(0, contentSize.height + insets - containerHeight)`).
    let maxOffsetY: Double

    init(offsetY: Double, maxOffsetY: Double) {
        self.offsetY = offsetY
        self.maxOffsetY = max(0, maxOffsetY)
    }

    init(geometry: ScrollGeometry, fullViewportHeight: CGFloat = 0) {
        let rawOffset: Double = Double(geometry.contentOffset.y + geometry.contentInsets.top)
        // SwiftUI's `ScrollGeometry.containerSize` excludes safe-area insets while
        // `contentInsets` includes the full `UIScrollView.adjustedContentInset`; using
        // the full-bleed viewport height matches `UIScrollView.bounds.height` to 0pt.
        let effectiveViewportHeight: CGFloat = fullViewportHeight > geometry.containerSize.height
            ? fullViewportHeight
            : geometry.containerSize.height
        let rawMax: Double = Double(
            geometry.contentSize.height
                + geometry.contentInsets.top
                + geometry.contentInsets.bottom
                - effectiveViewportHeight
        )
        // Quantize to 0.5pt so sub-pixel idle jitter does not trigger action callbacks.
        let quantizedOffset: Double = rawOffset.isFinite ? (rawOffset * 2.0).rounded() / 2.0 : 0
        let quantizedMax: Double = rawMax.isFinite ? max(0, (rawMax * 2.0).rounded() / 2.0) : 0
        self.init(offsetY: quantizedOffset, maxOffsetY: quantizedMax)
    }
}

/// Strictly public UIKit inspector locating Apple's genuine minimized iOS 26
/// Liquid Glass orb `UIControl` inside `UITabBar` so mid-list upward scrolling
/// can invoke Apple's exact native reverse Liquid Glass morph animation
/// (`UIControl.sendActions(for: .primaryActionTriggered)`) without touching
/// `tabBarMinimizeBehavior` (which snaps non-animated) and without any private
/// class names or selectors.
@MainActor
enum PhoneTabBarMinimizedOrbFinder {
    static let minOrbDimension: CGFloat = 20
    static let maxOrbDimension: CGFloat = 72

    /// Public-UIKit structural state of Apple's native iOS 26 `UITabBar`.
    enum VisualState: Equatable {
        /// Multi-tab expanded bar (`visibleControls.count >= 2`).
        case expanded
        /// Compact minimized orb `UIControl` ready to receive `.primaryActionTriggered`.
        case minimized(UIControl)
        /// Mid-transition (no visible controls, or a single morphing control outside orb bounds).
        case transitioning
    }

    /// Inspects `tabBar` using strictly public UIKit view properties to distinguish
    /// an expanded multi-tab bar, a ready minimized orb control, and an in-flight
    /// morph transition.
    static func visualState(in tabBar: UIView) -> VisualState {
        var visibleControls: [UIControl] = []
        func collectVisibleControls(in view: UIView) {
            guard !view.isHidden, view.alpha > 0.01 else { return }
            if let control = view as? UIControl {
                visibleControls.append(control)
                return
            }
            for subview in view.subviews {
                collectVisibleControls(in: subview)
            }
        }
        collectVisibleControls(in: tabBar)

        if visibleControls.count == 1, let candidate = visibleControls.first {
            let rectInBar: CGRect = candidate.convert(candidate.bounds, to: tabBar)
            if rectInBar.width >= minOrbDimension,
               rectInBar.width <= maxOrbDimension,
               rectInBar.height >= minOrbDimension,
               rectInBar.height <= maxOrbDimension,
               candidate.allControlEvents.contains(.primaryActionTriggered) {
                return .minimized(candidate)
            }
            return .transitioning
        }
        if visibleControls.count >= 2 {
            return .expanded
        }
        return .transitioning
    }

    /// Returns the single visible compact orb `UIControl` inside `tabBar` when
    /// `UITabBar` is minimized, or `nil` when expanded (multiple visible tab
    /// controls) or when no matching `.primaryActionTriggered` control exists.
    static func findMinimizedOrbControl(in tabBar: UIView) -> UIControl? {
        if case .minimized(let control) = visualState(in: tabBar) {
            return control
        }
        return nil
    }
}

/// Pure deterministic directional-hysteresis state machine coordinating
/// mid-list upward-scroll expansion of Apple's genuine native iOS 26 Liquid Glass
/// `UITabBar` across `Recent`, `Chapters`, and `Moments` (Item 111 · Packages 111-P6 / 111-P7).
///
/// Why this exists:
/// Apple's native `.tabBarMinimizeBehavior(.onScrollDown)` smoothly shrinks the
/// Liquid Glass `UITabBar` into the bottom-left orb on downward scroll, but on
/// iOS 26 does not re-expand on mid-list upward scroll reversals until reaching
/// the scroll edge. Tracking directional vertical scroll with strict top/bottom
/// rubber-band bounce rejection lets `PhoneTabBarMinimizeController` trigger
/// the minimized orb control's `.primaryActionTriggered` action on genuine
/// mid-list upward scroll (`> 16pt`), playing Apple's exact 1:1 reverse Liquid
/// Glass morph animation while keeping `.tabBarMinimizeBehavior(.onScrollDown)`
/// active for immediate first-drag re-minimization on the next downward scroll.
struct PhoneTabBarMinimizePolicy: Equatable, Sendable {
    static let topExpandedThreshold: Double = 12
    static let expandUpwardThreshold: Double = 16
    static let downwardResetThreshold: Double = 6
    static let minimumScrollableExtent: Double = 24
    static let bottomBounceTolerance: Double = 4
    static let jitterEpsilon: Double = 0.5

    /// Prevents redundant expand triggers during a single continuous upward scroll run;
    /// cleared when the gesture returns to `.idle`, when the user scrolls down again,
    /// when returning to top, or when the controller confirms `UITabBar` is still
    /// minimized after a cooldown.
    private(set) var didExpandForCurrentUpwardRun: Bool = false
    private var lastClampedOffsetY: Double?
    private var anchorOffsetY: Double?
    /// Last observed user scroll direction (`+1` down, `-1` up, `0` neutral).
    private(set) var lastDirection: Int = 0
    /// Direction observed while the user's finger was actively dragging (`+1` down,
    /// `-1` up, `0` none). Guarantees that upward rebound during `.decelerating`
    /// after a downward flick (bottom rubber-band bounce) can never falsely trigger expand.
    private var lastActiveDragDirection: Int = 0
    private(set) var inBottomOverscroll: Bool = false

    /// Processes a vertical scroll sample and phase. Returns `true` when the
    /// controller should trigger Apple's native animated reverse-morph expand.
    @discardableResult
    mutating func update(
        offsetY rawOffset: Double,
        maxOffsetY rawMaxOffset: Double,
        phase: PhoneVerticalScrollPhase
    ) -> Bool {
        guard rawOffset.isFinite, rawMaxOffset.isFinite else { return false }
        let maxOffset: Double = max(0, rawMaxOffset)

        // Short pages that cannot meaningfully scroll never trigger mid-list expand.
        guard maxOffset > Self.minimumScrollableExtent else {
            didExpandForCurrentUpwardRun = false
            inBottomOverscroll = false
            lastClampedOffsetY = max(0, min(rawOffset, maxOffset))
            anchorOffsetY = lastClampedOffsetY
            lastDirection = 0
            lastActiveDragDirection = 0
            return false
        }

        // At or near resting top (including top rubber-band pull/bounce):
        // native `.onScrollDown` already keeps the tab bar expanded at top.
        if rawOffset <= Self.topExpandedThreshold {
            didExpandForCurrentUpwardRun = false
            inBottomOverscroll = false
            lastClampedOffsetY = max(0, rawOffset)
            anchorOffsetY = lastClampedOffsetY
            lastDirection = 0
            lastActiveDragDirection = 0
            return false
        }

        // Bottom overscroll zone: record bottom-overscroll latch and clamp
        // tracked offset to `maxOffset` so rubber-band rebound back to `maxOffset`
        // produces zero upward delta and never falsely triggers expand.
        let bottomZone: Double = max(0, maxOffset - Self.bottomBounceTolerance)
        if rawOffset >= bottomZone {
            inBottomOverscroll = true
            lastClampedOffsetY = maxOffset
            anchorOffsetY = maxOffset
            lastDirection = 0
            if phase.isUserDriven {
                didExpandForCurrentUpwardRun = false
                if phase.isActivelyDragging {
                    lastActiveDragDirection = 1
                }
            }
            return false
        }

        let clampedY: Double = min(max(rawOffset, 0), maxOffset)

        // Programmatic or idle layout adjustments resync baseline without triggering.
        // Clearing `didExpandForCurrentUpwardRun` on `.idle` ensures pausing mid-list
        // and dragging upward again (`up -> idle -> up`) can always expand cleanly.
        guard phase.isUserDriven else {
            lastClampedOffsetY = clampedY
            anchorOffsetY = clampedY
            lastDirection = 0
            if phase == .idle {
                didExpandForCurrentUpwardRun = false
                inBottomOverscroll = false
                lastActiveDragDirection = 0
            }
            return false
        }

        // If we just bounced back off the bottom edge during deceleration (finger lifted),
        // suppress any rebound undershoot until the user actively drags again.
        if inBottomOverscroll {
            if !phase.isActivelyDragging {
                lastClampedOffsetY = clampedY
                anchorOffsetY = clampedY
                lastDirection = 0
                return false
            }
            // Active finger drag moving away from bottom clears the latch and anchors at bottom.
            inBottomOverscroll = false
            anchorOffsetY = maxOffset
            lastClampedOffsetY = clampedY
            lastDirection = -1
            lastActiveDragDirection = -1
        }

        guard let previous = lastClampedOffsetY else {
            lastClampedOffsetY = clampedY
            anchorOffsetY = clampedY
            lastDirection = 0
            return false
        }

        let step: Double = clampedY - previous
        guard abs(step) >= Self.jitterEpsilon else { return false }

        let direction: Int = step > 0 ? 1 : -1
        if phase.isActivelyDragging {
            lastActiveDragDirection = direction
        }

        // Defense-in-depth against bottom rubber-band bounce: if the finger was dragging
        // downward and has now lifted (`.decelerating`), any upward offset reversal is
        // physically a bounce rebound, never an intentional upward scroll.
        if direction < 0, !phase.isActivelyDragging, lastActiveDragDirection >= 0 {
            lastClampedOffsetY = clampedY
            anchorOffsetY = clampedY
            lastDirection = 0
            return false
        }

        if direction != lastDirection {
            anchorOffsetY = previous
            lastDirection = direction
        }

        let anchor: Double = anchorOffsetY ?? previous
        let cumulativeDelta: Double = clampedY - anchor
        var shouldExpand = false

        if direction > 0 {
            if cumulativeDelta > Self.downwardResetThreshold {
                didExpandForCurrentUpwardRun = false
            }
        } else {
            // Mid-list upward scroll > 16pt triggers Apple's native reverse morph
            // once per continuous upward run (unless cleared by controller cooldown retry).
            if !didExpandForCurrentUpwardRun, -cumulativeDelta > Self.expandUpwardThreshold {
                didExpandForCurrentUpwardRun = true
                anchorOffsetY = clampedY
                shouldExpand = true
            }
        }

        lastClampedOffsetY = clampedY
        return shouldExpand
    }

    /// Releases the single-run upward expand latch when the controller verifies
    /// that `UITabBar` is still minimized after a cooldown, so continuous upward
    /// scrolling can retry without permanently locking out until top.
    mutating func clearUpwardExpandLatch() {
        didExpandForCurrentUpwardRun = false
    }

    /// Marks the current upward run as having dispatched an expand action (used
    /// when a deferred mid-shrink retry fires cleanly).
    mutating func markExpandedForCurrentUpwardRun() {
        didExpandForCurrentUpwardRun = true
    }

    /// Resets directional tracking when switching tabs.
    mutating func resetForTabSwitch() {
        didExpandForCurrentUpwardRun = false
        lastClampedOffsetY = nil
        anchorOffsetY = nil
        lastDirection = 0
        lastActiveDragDirection = 0
        inBottomOverscroll = false
    }
}

/// Non-SwiftUI-invalidating coordinator bridging vertical scroll geometry from
/// `RecentPage`, `ChaptersPage`, and `MomentsPage` into Apple's genuine native
/// `UITabBar` reverse Liquid Glass morph expansion (zero `TabView` body re-renders).
@MainActor
@Observable
final class PhoneTabBarMinimizeController {
    /// Polling cadence for the deferred mid-shrink verification/retry task.
    static let pendingExpandPollInterval: TimeInterval = 0.07
    /// Minimum cooldown between consecutive `.primaryActionTriggered` retries inside
    /// the deferred mid-shrink task if UIKit ignored an earlier action while shrinking.
    static let expandRetryCooldown: TimeInterval = 0.21
    /// Cooldown before clearing `didExpandForCurrentUpwardRun` during continuous upward
    /// scrolling when `UITabBar` is still minimized as the bottom-left orb.
    static let continuousUpwardRetryCooldown: TimeInterval = 0.24
    /// Upper bound for the deferred mid-shrink verification/retry window (covers
    /// UIKit's ~350ms shrink-to-orb animation plus a confirmation/retry pass).
    static let pendingExpandMaxDuration: TimeInterval = 0.56
    /// Maximum `.primaryActionTriggered` dispatches within a single deferred retry task.
    static let maxPendingExpandDispatches: Int = 3

    @ObservationIgnored private weak var tabBarController: UITabBarController?
    @ObservationIgnored private var activeTab: PhoneTab
    @ObservationIgnored private var policy = PhoneTabBarMinimizePolicy()
    @ObservationIgnored private var phasesByTab: [PhoneTab: PhoneVerticalScrollPhase] = [:]
    @ObservationIgnored private var lastSamplesByTab: [PhoneTab: PhoneVerticalScrollSample] = [:]
    @ObservationIgnored private var pendingExpandTask: Task<Void, Never>?
    @ObservationIgnored private var lastExpandDispatchUptime: TimeInterval?
    @ObservationIgnored private let now: @MainActor () -> TimeInterval
    @ObservationIgnored private let sleep: @MainActor (TimeInterval) async -> Void
    @ObservationIgnored private(set) var expandTriggerCount: Int = 0
    @ObservationIgnored private(set) var expandActionDispatchCount: Int = 0

    var hasPendingExpandRetry: Bool {
        pendingExpandTask != nil
    }

    init(
        initialTab: PhoneTab = .recent,
        now: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        sleep: @escaping @MainActor (TimeInterval) async -> Void = { seconds in
            let nanoseconds = UInt64(max(0, seconds) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanoseconds)
        }
    ) {
        self.activeTab = initialTab
        self.now = now
        self.sleep = sleep
    }

    deinit {
        pendingExpandTask?.cancel()
    }

    func attach(tabBarController: UITabBarController) {
        self.tabBarController = tabBarController
    }

    func setActiveTab(_ tab: PhoneTab) {
        guard activeTab != tab else { return }
        cancelPendingExpandRetry()
        lastExpandDispatchUptime = nil
        activeTab = tab
        policy.resetForTabSwitch()
        if let sample = lastSamplesByTab[tab] {
            _ = policy.update(offsetY: sample.offsetY, maxOffsetY: sample.maxOffsetY, phase: .idle)
        }
        // If arriving on a tab while the bar is still minimized (e.g. horizontal swipe),
        // play Apple's native reverse morph once no tab transition is in flight.
        if tabBarController?.transitionCoordinator == nil {
            _ = expandMinimizedTabBarIfNeeded()
        }
    }

    func updatePhase(_ phase: PhoneVerticalScrollPhase, for tab: PhoneTab) {
        phasesByTab[tab] = phase
        guard tab == activeTab, let sample = lastSamplesByTab[tab] else { return }
        if policy.update(offsetY: sample.offsetY, maxOffsetY: sample.maxOffsetY, phase: phase) {
            triggerNativeExpand()
        } else if policy.lastDirection > 0 || policy.inBottomOverscroll {
            cancelPendingExpandRetry()
            lastExpandDispatchUptime = nil
        }
    }

    func updateScroll(_ sample: PhoneVerticalScrollSample, for tab: PhoneTab) {
        lastSamplesByTab[tab] = sample
        guard tab == activeTab else { return }
        let phase: PhoneVerticalScrollPhase = phasesByTab[tab] ?? .idle
        maybeResetStuckUpwardLatch(for: phase)
        if policy.update(offsetY: sample.offsetY, maxOffsetY: sample.maxOffsetY, phase: phase) {
            triggerNativeExpand()
        } else if policy.lastDirection > 0 || policy.inBottomOverscroll {
            cancelPendingExpandRetry()
            lastExpandDispatchUptime = nil
        }
    }

    /// Triggers Apple's genuine animated reverse Liquid Glass morph from the
    /// minimized orb back to the centered 3-tab bar via the orb control's
    /// public `.primaryActionTriggered` event without changing `selectedIndex`
    /// or `tabBarMinimizeBehavior`.
    @discardableResult
    func expandMinimizedTabBarIfNeeded() -> Bool {
        guard let tabBar = tabBarController?.tabBar,
              let orbControl = PhoneTabBarMinimizedOrbFinder.findMinimizedOrbControl(in: tabBar) else {
            return false
        }
        lastExpandDispatchUptime = now()
        expandActionDispatchCount += 1
        orbControl.sendActions(for: .primaryActionTriggered)
        return true
    }

    /// Releases the upward-run latch during continuous upward scrolling if the
    /// tab bar is STILL minimized as the bottom-left orb after the retry cooldown
    /// (or if no expand action has been dispatched yet because shrink was mid-flight).
    private func maybeResetStuckUpwardLatch(for phase: PhoneVerticalScrollPhase) {
        guard phase.isUserDriven,
              policy.didExpandForCurrentUpwardRun,
              let tabBar = tabBarController?.tabBar,
              PhoneTabBarMinimizedOrbFinder.findMinimizedOrbControl(in: tabBar) != nil else {
            return
        }
        let elapsed: TimeInterval = lastExpandDispatchUptime.map { now() - $0 } ?? .infinity
        if elapsed >= Self.continuousUpwardRetryCooldown {
            policy.clearUpwardExpandLatch()
        }
    }

    private func triggerNativeExpand() {
        expandTriggerCount += 1
        let dispatched: Bool = expandMinimizedTabBarIfNeeded()
        schedulePendingExpandRetry(didDispatchImmediately: dispatched)
    }

    private func cancelPendingExpandRetry() {
        pendingExpandTask?.cancel()
        pendingExpandTask = nil
    }

    /// Handles mid-shrink direction reversals (`down -> immediate up`) where either:
    /// 1. `findMinimizedOrbControl` returned `nil` because UIKit's ~350ms shrink
    ///    transition had not yet settled into the minimized orb, OR
    /// 2. `sendActions(for: .primaryActionTriggered)` was ignored by UIKit while
    ///    the shrink transition was still in flight.
    ///
    /// Cancels immediately if the user reverses downward, enters bottom overscroll,
    /// switches tabs, or once `UITabBar` confirms expansion (`visibleControls.count >= 2`).
    private func schedulePendingExpandRetry(didDispatchImmediately: Bool) {
        cancelPendingExpandRetry()
        let startUptime: TimeInterval = now()
        let pollInterval: TimeInterval = Self.pendingExpandPollInterval
        let retryCooldown: TimeInterval = Self.expandRetryCooldown
        let maxDuration: TimeInterval = Self.pendingExpandMaxDuration

        pendingExpandTask = Task { @MainActor [weak self] in
            var hasDispatched: Bool = didDispatchImmediately
            var dispatchCount: Int = didDispatchImmediately ? 1 : 0

            while !Task.isCancelled {
                await self?.sleep(pollInterval)
                guard let self, !Task.isCancelled else { return }

                let currentUptime: TimeInterval = self.now()
                guard let tabBar = self.tabBarController?.tabBar else {
                    self.pendingExpandTask = nil
                    return
                }

                switch PhoneTabBarMinimizedOrbFinder.visualState(in: tabBar) {
                case .expanded:
                    if hasDispatched {
                        self.pendingExpandTask = nil
                        return
                    }
                case .minimized:
                    let elapsedSinceLastDispatch: TimeInterval = self.lastExpandDispatchUptime
                        .map { currentUptime - $0 } ?? .infinity
                    if !hasDispatched || elapsedSinceLastDispatch >= retryCooldown {
                        if self.expandMinimizedTabBarIfNeeded() {
                            self.policy.markExpandedForCurrentUpwardRun()
                            hasDispatched = true
                            dispatchCount += 1
                            if dispatchCount >= Self.maxPendingExpandDispatches {
                                self.pendingExpandTask = nil
                                return
                            }
                        }
                    }
                case .transitioning:
                    break
                }

                if currentUptime - startUptime >= maxDuration {
                    self.pendingExpandTask = nil
                    return
                }
            }
        }
    }
}

extension View {
    /// Connects a root tab's vertical `ScrollView` to `PhoneTabBarMinimizeController`
    /// using official SwiftUI `onScrollGeometryChange` and `onScrollPhaseChange`
    /// so mid-list upward scroll smoothly expands Apple's native iOS 26 `UITabBar`.
    func phoneTabBarScrollTracking(for tab: PhoneTab) -> some View {
        modifier(PhoneTabBarScrollTrackingModifier(tab: tab))
    }
}

private struct PhoneTabBarScrollTrackingModifier: ViewModifier {
    let tab: PhoneTab
    @Environment(PhoneTabBarMinimizeController.self) private var controller: PhoneTabBarMinimizeController?
    @State private var fullViewportHeight: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .background {
                Color.clear
                    .ignoresSafeArea()
                    .onGeometryChange(for: CGFloat.self) { (proxy: GeometryProxy) -> CGFloat in
                        proxy.size.height
                    } action: { (_: CGFloat, newHeight: CGFloat) in
                        fullViewportHeight = newHeight
                    }
            }
            .onScrollPhaseChange { (_: ScrollPhase, newPhase: ScrollPhase) in
                controller?.updatePhase(PhoneVerticalScrollPhase(newPhase), for: tab)
            }
            .onScrollGeometryChange(for: PhoneVerticalScrollSample.self) { (geometry: ScrollGeometry) -> PhoneVerticalScrollSample in
                PhoneVerticalScrollSample(geometry: geometry, fullViewportHeight: fullViewportHeight)
            } action: { (_: PhoneVerticalScrollSample, newSample: PhoneVerticalScrollSample) in
                controller?.updateScroll(newSample, for: tab)
            }
    }
}

/// Warm-paper serif typography for the three root tabs' native
/// `NavigationStack` large titles and collapsed inline titles (Product #17).
enum PhoneLargeTitleAppearance {
    static func largeTitleFont(for traits: UITraitCollection? = nil) -> UIFont {
        serifFont(textStyle: .largeTitle, weight: .semibold, traits: traits)
    }

    static func inlineTitleFont(for traits: UITraitCollection? = nil) -> UIFont {
        serifFont(textStyle: .headline, weight: .semibold, traits: traits)
    }

    static func serifFont(
        textStyle: UIFont.TextStyle,
        weight: UIFont.Weight,
        traits: UITraitCollection? = nil
    ) -> UIFont {
        let pointSize: CGFloat = UIFontDescriptor.preferredFontDescriptor(
            withTextStyle: textStyle,
            compatibleWith: traits
        ).pointSize
        let base = UIFont.systemFont(ofSize: pointSize, weight: weight)
        if let serifDescriptor = base.fontDescriptor.withDesign(.serif) {
            return UIFont(descriptor: serifDescriptor, size: pointSize)
        }
        return base
    }

    static func makeStandardAppearance(traits: UITraitCollection? = nil) -> UINavigationBarAppearance {
        let appearance = UINavigationBarAppearance()
        appearance.configureWithDefaultBackground()
        applyTitleAttributes(to: appearance, traits: traits)
        return appearance
    }

    static func makeScrollEdgeAppearance(traits: UITraitCollection? = nil) -> UINavigationBarAppearance {
        let appearance = UINavigationBarAppearance()
        appearance.configureWithTransparentBackground()
        applyTitleAttributes(to: appearance, traits: traits)
        return appearance
    }

    @MainActor
    static func apply(to navigationBar: UINavigationBar, traits: UITraitCollection? = nil) {
        let ink = UIColor(Paper.ink)
        let largeAttributes: [NSAttributedString.Key: Any] = [
            .font: largeTitleFont(for: traits),
            .foregroundColor: ink,
        ]
        let inlineAttributes: [NSAttributedString.Key: Any] = [
            .font: inlineTitleFont(for: traits),
            .foregroundColor: ink,
        ]
        let standard = makeStandardAppearance(traits: traits)
        let scrollEdge = makeScrollEdgeAppearance(traits: traits)
        navigationBar.standardAppearance = standard
        navigationBar.compactAppearance = standard
        navigationBar.scrollEdgeAppearance = scrollEdge
        navigationBar.compactScrollEdgeAppearance = scrollEdge
        navigationBar.largeTitleTextAttributes = largeAttributes
        navigationBar.titleTextAttributes = inlineAttributes
    }

    private static func applyTitleAttributes(
        to appearance: UINavigationBarAppearance,
        traits: UITraitCollection?
    ) {
        let ink = UIColor(Paper.ink)
        appearance.largeTitleTextAttributes = [
            .font: largeTitleFont(for: traits),
            .foregroundColor: ink,
        ]
        appearance.titleTextAttributes = [
            .font: inlineTitleFont(for: traits),
            .foregroundColor: ink,
        ]
    }
}

extension View {
    /// Applies warm-paper serif typography to the enclosing root tab's
    /// `UINavigationBar` without touching sheets or pushed pages, and ensures
    /// embedded `UICollectionView` screens (such as `MomentsGridView`) register
    /// their scroll view so the native large title collapses to inline on scroll.
    func phoneLargeTitleNavigationBar() -> some View {
        background(PhoneLargeTitleBarBridge())
    }

    /// Re-registers an embedded vertical `UICollectionView` (such as
    /// `MomentsGridView`) with the root view controller's `contentScrollView`
    /// whenever the view mounts or remounts (for example after clearing an
    /// empty search/filter or finishing initial async projection).
    func phoneSyncLargeTitleScrollView() -> some View {
        background(PhoneEmbeddedScrollViewSyncBridge())
    }
}

private struct PhoneLargeTitleBarBridge: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> PhoneLargeTitleBarInstallerController {
        PhoneLargeTitleBarInstallerController()
    }

    func updateUIViewController(_ controller: PhoneLargeTitleBarInstallerController, context: Context) {
        controller.applyIfPossible()
    }
}

private struct PhoneEmbeddedScrollViewSyncBridge: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> PhoneEmbeddedScrollViewSyncController {
        PhoneEmbeddedScrollViewSyncController()
    }

    func updateUIViewController(_ controller: PhoneEmbeddedScrollViewSyncController, context: Context) {
        controller.syncIfPossible()
    }
}

@MainActor
private final class PhoneEmbeddedScrollViewSyncController: UIViewController {
    override func loadView() {
        let container = UIView(frame: .zero)
        container.isUserInteractionEnabled = false
        container.isHidden = true
        view = container
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        syncIfPossible()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        syncIfPossible()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        syncIfPossible()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        syncIfPossible()
    }

    func syncIfPossible() {
        guard let nav = navigationController else { return }
        PhoneLargeTitleBarInstallerController.syncRootScrollView(in: nav)
    }
}

@MainActor
final class PhoneLargeTitleBarInstallerController: UIViewController {
    private static var lastExpandedScrollViewKey: UInt8 = 0

    override func loadView() {
        let container = UIView(frame: .zero)
        container.isUserInteractionEnabled = false
        container.isHidden = true
        view = container
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (controller: PhoneLargeTitleBarInstallerController, _: UITraitCollection) in
            controller.applyIfPossible()
        }
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        applyIfPossible()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        applyIfPossible()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        applyIfPossible()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if let nav = navigationController {
            Self.syncRootScrollView(in: nav)
        }
    }

    func applyIfPossible() {
        guard let nav = navigationController else { return }
        PhoneLargeTitleAppearance.apply(to: nav.navigationBar, traits: traitCollection)
        Self.syncRootScrollView(in: nav)
    }

    static func syncRootScrollView(in nav: UINavigationController) {
        guard let rootVC = nav.viewControllers.first else { return }
        syncEmbeddedCollectionScrollViewIfNeeded(in: rootVC)
        expandInitialLargeTitleIfNeeded(in: nav, rootVC: rootVC)
    }

    /// Returns `embeddedCollection` when it is live, visible inside `rootView`,
    /// and differs from `current` (covering both `nil` and a stale/outgoing
    /// SwiftUI `ScrollView` left behind after an empty-filter or loading swap).
    static func resolvedEmbeddedCollectionScrollView(
        current: UIScrollView?,
        embeddedCollection: UICollectionView?,
        in rootView: UIView
    ) -> UICollectionView? {
        guard let embeddedCollection,
              embeddedCollection.window != nil,
              !embeddedCollection.isHidden,
              embeddedCollection.isDescendant(of: rootView),
              current !== embeddedCollection else {
            return nil
        }
        return embeddedCollection
    }

    /// On iOS 26+, a SwiftUI `NavigationStack` combining `.navigationBarTitleDisplayMode(.large)`
    /// with `.searchable(placement: .navigationBarDrawer(displayMode: .always))` initially seats
    /// its scroll view at the collapsed inline offset (`largeTitle` height 0) until pulled.
    /// Expanding once synchronously at initial resting top shows both the native `.large` title
    /// and the search bar immediately, and still collapses to inline on scroll.
    private static func expandInitialLargeTitleIfNeeded(
        in nav: UINavigationController,
        rootVC: UIViewController
    ) {
        guard nav.navigationBar.prefersLargeTitles,
              rootVC.navigationItem.largeTitleDisplayMode != .never,
              rootVC.navigationItem.searchController != nil,
              !rootVC.navigationItem.hidesSearchBarWhenScrolling else {
            setLastExpandedScrollView(nil, on: nav)
            return
        }
        guard let scrollView = rootVC.contentScrollView(for: .top),
              scrollView !== lastExpandedScrollView(on: nav),
              scrollView.window != nil,
              scrollView.adjustedContentInset.top > 0 else {
            return
        }
        let distanceFromTop: CGFloat = scrollView.contentOffset.y + scrollView.adjustedContentInset.top
        guard abs(distanceFromTop) < 1 else {
            setLastExpandedScrollView(scrollView, on: nav)
            return
        }
        if nav.navigationBar.bounds.height >= 140 {
            setLastExpandedScrollView(scrollView, on: nav)
            return
        }
        setLastExpandedScrollView(scrollView, on: nav)
        let pullOffsetY: CGFloat = -(scrollView.adjustedContentInset.top + 60)
        scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: pullOffsetY), animated: false)
        nav.view.layoutIfNeeded()
        let restingTopY: CGFloat = -scrollView.adjustedContentInset.top
        scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: restingTopY), animated: false)
        nav.view.layoutIfNeeded()
    }

    private final class WeakScrollViewBox {
        weak var scrollView: UIScrollView?
        init(_ scrollView: UIScrollView?) { self.scrollView = scrollView }
    }

    private static func lastExpandedScrollView(on nav: UINavigationController) -> UIScrollView? {
        (objc_getAssociatedObject(nav, &lastExpandedScrollViewKey) as? WeakScrollViewBox)?.scrollView
    }

    private static func setLastExpandedScrollView(_ scrollView: UIScrollView?, on nav: UINavigationController) {
        let box = scrollView.map(WeakScrollViewBox.init)
        objc_setAssociatedObject(nav, &lastExpandedScrollViewKey, box, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    /// SwiftUI's `UIHostingController` tracks native SwiftUI `ScrollView`s for
    /// large-title collapse automatically, but a `UIViewControllerRepresentable`
    /// hosting a `UICollectionView` (`MomentsGridController`) can need its
    /// vertical scroll view registered via `setContentScrollView(_:for:)`.
    private static func syncEmbeddedCollectionScrollViewIfNeeded(in rootVC: UIViewController) {
        let embedded = findVerticalCollectionView(in: rootVC.view)
        guard let target = resolvedEmbeddedCollectionScrollView(
            current: rootVC.contentScrollView(for: .top),
            embeddedCollection: embedded,
            in: rootVC.view
        ) else {
            return
        }
        rootVC.setContentScrollView(target, for: .top)
    }

    private static func findVerticalCollectionView(in view: UIView?) -> UICollectionView? {
        guard let view else { return nil }
        if let collection = view as? UICollectionView, collection.alwaysBounceVertical {
            return collection
        }
        for subview in view.subviews {
            if let found = findVerticalCollectionView(in: subview) {
                return found
            }
        }
        return nil
    }
}
