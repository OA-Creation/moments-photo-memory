import MomentsCore
import ObjectiveC
import SwiftUI
import UIKit

/// Persists the user's chosen Moments grid zoom tier (`1 / 3 / 5 / 9` columns)
/// in `UserDefaults`, while always resetting cleanly to `.threeColumns` under
/// `-MomentsUITesting` without mutating `UserDefaults.standard`.
enum MomentsGridZoomPersistence {
    static func loadInitialTier(
        defaults: UserDefaults = .standard,
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> MomentsGridZoomTier {
        let stored: Int? = defaults.object(forKey: MomentsGridZoomTier.storageKey) as? Int
        return MomentsGridZoomTier.resolveInitialTier(
            storedRawValue: stored,
            launchArguments: arguments
        )
    }

    static func save(
        _ tier: MomentsGridZoomTier,
        defaults: UserDefaults = .standard,
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) {
        if defaults === UserDefaults.standard,
           arguments.contains(MomentsGridZoomTier.uiTestingLaunchArgument) {
            return
        }
        defaults.set(tier.rawValue, forKey: MomentsGridZoomTier.storageKey)
    }
}

/// Non-observable tracker of currently visible Moments tile IDs so `.onAppear`
/// and `.onDisappear` never trigger SwiftUI body recomputations during 120Hz
/// scrolling; the prefetchers read it.
@MainActor
final class MomentsVisiblePhotoTracker {
    private(set) var visibleIDs: Set<String> = []

    func markVisible(_ id: String) {
        visibleIDs.insert(id)
    }

    func markHidden(_ id: String) {
        visibleIDs.remove(id)
    }

    func reset() {
        visibleIDs.removeAll()
    }
}

/// Where the Moments tiles are while a pinch is on: each tile reports its
/// frame (window coordinates, as laid out, before the pinch's scale) only
/// while `isMeasuring` is true, so scrolling never pays for it.
@MainActor
@Observable
final class MomentsPinchFrames {
    /// Whether the tiles report their frames (a pinch is on).
    private(set) var isMeasuring = false
    /// The latest frame of each tile that reported one during this pinch.
    @ObservationIgnored private(set) var frames: [String: CGRect] = [:]
    /// Told about each frame as it is reported.
    @ObservationIgnored var onReport: ((String, CGRect) -> Void)?

    func start() {
        frames = [:]
        if !isMeasuring { isMeasuring = true }
    }

    func stop() {
        if isMeasuring { isMeasuring = false }
        frames = [:]
    }

    func report(_ id: String, frame: CGRect) {
        guard isMeasuring else { return }
        frames[id] = frame
        onReport?(id, frame)
    }
}

/// Sits behind a Moments tile and reports the tile's frame while a pinch is
/// on (`MomentsPinchFrames`); otherwise it is an empty view that never
/// changes, so the tile itself is not redrawn when a pinch starts or ends.
struct MomentsTileFrameProbe: View {
    let photoID: String
    @Environment(MomentsPinchFrames.self) private var pinchFrames: MomentsPinchFrames?

    var body: some View {
        if let pinchFrames, pinchFrames.isMeasuring {
            Color.clear
                .onGeometryChange(for: CGRect.self) { (proxy: GeometryProxy) -> CGRect in
                    proxy.frame(in: .global)
                } action: { (frame: CGRect) in
                    pinchFrames.report(photoID, frame: frame)
                }
        } else {
            Color.clear
        }
    }
}

/// What the pinch on the Moments grid asks of the page.
enum MomentsPinchEvent {
    /// Two fingers came down on the grid.
    case began
    /// Lay the grid out in `tier`, without animation: the pinch keeps the
    /// photo under the fingers in place.
    case layout(tier: MomentsGridZoomTier)
    /// The photo under the fingers was not laid out near the screen in the
    /// new tier: scroll it to about `anchorY` (0 top, 1 bottom of the
    /// scroll view), without animation, so it reports where it is.
    case reveal(anchorPhotoID: String, anchorY: CGFloat)
    /// The fingers lifted and the grid has settled in `tier`.
    case settled(tier: MomentsGridZoomTier, startTier: MomentsGridZoomTier)
}

extension View {
    /// Pinching the Moments grid (maple 2026-12-12, as in Apple's Photos):
    /// a system `UIPinchGestureRecognizer` on the tab's root view. The grid
    /// follows the fingers (the photo under them stays under them), and
    /// settles on the nearest tier when they lift. One-finger scrolling,
    /// taps, the long-press menu, the tab swipe and the sideways-swipe guard
    /// work as before; a pinch never opens a photo.
    func momentsPinchZoom(
        frames: MomentsPinchFrames,
        currentTier: @escaping @MainActor () -> MomentsGridZoomTier,
        isEnabled: @escaping @MainActor () -> Bool,
        reduceMotion: Bool,
        onEvent: @escaping @MainActor (MomentsPinchEvent) -> Void
    ) -> some View {
        background(
            MomentsPinchBridge(
                hooks: MomentsPinchHooks(
                    frames: frames,
                    currentTier: currentTier,
                    isEnabled: isEnabled,
                    reduceMotion: reduceMotion,
                    onEvent: onEvent
                )
            )
        )
    }
}

/// What the pinch coordinator needs from the page.
struct MomentsPinchHooks {
    let frames: MomentsPinchFrames
    let currentTier: @MainActor () -> MomentsGridZoomTier
    let isEnabled: @MainActor () -> Bool
    let reduceMotion: Bool
    let onEvent: @MainActor (MomentsPinchEvent) -> Void
}

private struct MomentsPinchBridge: UIViewControllerRepresentable {
    let hooks: MomentsPinchHooks

    func makeUIViewController(context: Context) -> MomentsPinchInstallerController {
        MomentsPinchInstallerController(hooks: hooks)
    }

    func updateUIViewController(_ uiViewController: MomentsPinchInstallerController, context: Context) {
        uiViewController.hooks = hooks
        uiViewController.installIfPossible()
    }
}

private final class MomentsPinchInstallerController: UIViewController {
    var hooks: MomentsPinchHooks

    init(hooks: MomentsPinchHooks) {
        self.hooks = hooks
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
        let nav: UINavigationController? = enclosingNavigationController()
        guard let hostView: UIView = nav?.viewControllers.first?.view ?? parent?.view ?? view.superview else {
            return
        }
        MomentsPinchCoordinator.attach(to: hostView, navigationController: nav, hooks: hooks)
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

/// The pinch on the Moments grid and everything it moves (see
/// `View.momentsPinchZoom`).
///
/// While the fingers move, the grid's scroll view is drawn scaled and
/// shifted (its layer's `sublayerTransform`, on the render server, so a
/// frame of the pinch costs SwiftUI nothing) so that the point under the
/// fingers when they came down stays under them (`MomentsGridPinch`,
/// `MomentsGridPinchGeometry`). When the scale passes into another tier the
/// page lays the grid out in that tier; the tile under the fingers reports
/// where it now is (`MomentsPinchFrames`), and the scroll position and the
/// scale are corrected in the same update, so nothing jumps. When the
/// fingers lift, the grid is laid out in the nearest tier with the photo
/// under the fingers where they lifted, and the scale springs back to 1
/// (`move`; at once with Reduce Motion).
@MainActor
final class MomentsPinchCoordinator: NSObject, UIGestureRecognizerDelegate {
    private enum Phase {
        case idle
        case following
        case settling
    }

    private static var associationKey: UInt8 = 0
    private static let settleTimeout: Duration = .milliseconds(300)

    private weak var hostView: UIView?
    private weak var navigationController: UINavigationController?
    private(set) weak var recognizer: UIPinchGestureRecognizer?
    private weak var scrollView: UIScrollView?
    var hooks: MomentsPinchHooks

    private var phase: Phase = .idle
    private var pinch: MomentsGridPinch?
    /// The tier the grid is laid out in now.
    private var layoutTier: MomentsGridZoomTier = .defaultTier
    /// The tier the page was asked to lay out, until the anchor reports it.
    private var requestedTier: MomentsGridZoomTier?
    /// The photo under the fingers and where in it they are.
    private var anchor: (id: String, fraction: CGPoint)?
    /// Where the point under the fingers is laid out (window).
    private var focus: CGPoint = .zero
    /// Where the fingers are (window).
    private var fingers: CGPoint = .zero
    private var settleTask: Task<Void, Never>?
    private var isSpringing = false
    private var springCorrections = 0
    private static let maxSpringCorrections = 4
    private var revealTask: Task<Void, Never>?
    private static let revealDelay: Duration = .milliseconds(50)

    private init(hostView: UIView, navigationController: UINavigationController?, hooks: MomentsPinchHooks) {
        self.hostView = hostView
        self.navigationController = navigationController
        self.hooks = hooks
        super.init()
    }

    static func attach(to hostView: UIView, navigationController: UINavigationController?, hooks: MomentsPinchHooks) {
        let coordinator: MomentsPinchCoordinator
        if let existing = objc_getAssociatedObject(hostView, &associationKey) as? MomentsPinchCoordinator {
            coordinator = existing
            coordinator.navigationController = navigationController
            coordinator.hooks = hooks
        } else {
            coordinator = MomentsPinchCoordinator(hostView: hostView, navigationController: navigationController, hooks: hooks)
            objc_setAssociatedObject(hostView, &associationKey, coordinator, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        hooks.frames.onReport = { [weak coordinator] (id: String, frame: CGRect) in
            coordinator?.frameReported(id, frame: frame)
        }
        if coordinator.recognizer == nil {
            let pinch = UIPinchGestureRecognizer(target: coordinator, action: #selector(handlePinch(_:)))
            pinch.name = "moments.gridPinch"
            // Once it is a pinch, the tile under the fingers is not tapped.
            pinch.cancelsTouchesInView = true
            pinch.delaysTouchesBegan = false
            pinch.delaysTouchesEnded = false
            pinch.delegate = coordinator
            hostView.addGestureRecognizer(pinch)
            coordinator.recognizer = pinch
        }
    }

    // MARK: The gesture

    @objc
    private func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
        let location: CGPoint = recognizer.location(in: nil)
        switch recognizer.state {
        case .began:
            begin(at: location, in: recognizer)
        case .changed:
            follow(scale: recognizer.scale, at: location)
        case .ended:
            settle(velocity: recognizer.velocity)
        case .cancelled, .failed:
            settle(velocity: 0)
        default:
            break
        }
    }

    private func begin(at location: CGPoint, in recognizer: UIPinchGestureRecognizer) {
        finishSettling()
        guard let scrollView = gridScrollView(at: recognizer) else { return }
        self.scrollView = scrollView
        // Stop a scroll the fingers had started, and its momentum.
        scrollView.setContentOffset(scrollView.contentOffset, animated: false)
        if scrollView.panGestureRecognizer.state == .began || scrollView.panGestureRecognizer.state == .changed {
            scrollView.panGestureRecognizer.isEnabled = false
            scrollView.panGestureRecognizer.isEnabled = true
        }
        layoutTier = hooks.currentTier()
        requestedTier = nil
        pinch = MomentsGridPinch(tier: layoutTier, gridWidth: Double(scrollView.bounds.width))
        anchor = nil
        focus = location
        fingers = location
        phase = .following
        hooks.frames.start()
        hooks.onEvent(.began)
        applyTransform()
    }

    private func follow(scale: CGFloat, at location: CGPoint) {
        guard phase == .following, var pinch else { return }
        fingers = location
        pinch.update(pinchScale: Double(scale))
        self.pinch = pinch
        // The grid is laid out again only once the photo under the fingers
        // is known (the tiles report where they are a frame or two after the
        // pinch begins); until then the current layout is only scaled.
        if pinch.displayedTier != (requestedTier ?? layoutTier) {
            ensureAnchor()
            if anchor != nil {
                requestLayout(pinch.displayedTier)
            }
        }
        applyTransform()
    }

    private func settle(velocity: CGFloat) {
        guard phase == .following, let pinch else {
            return
        }
        phase = .settling
        let target: MomentsGridZoomTier = pinch.settledTier(velocity: Double(velocity))
        if target != layoutTier {
            requestLayout(target)
            settleTask?.cancel()
            settleTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.settleTimeout)
                guard !Task.isCancelled else { return }
                self?.springBack()
            }
            return
        }
        requestedTier = nil
        ensureAnchor()
        if let anchor, let frame = hooks.frames.frames[anchor.id] {
            realign(anchorFrame: frame, targetY: fingers.y)
        }
        springBack()
    }

    // MARK: Layout and the anchor

    private func requestLayout(_ tier: MomentsGridZoomTier) {
        ensureAnchor()
        requestedTier = tier
        hooks.onEvent(.layout(tier: tier))
        // Usually the photo under the fingers reports its new place in the
        // same update. If it was laid out far off screen it is not drawn and
        // cannot: then it is scrolled to.
        revealTask?.cancel()
        revealTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.revealDelay)
            guard !Task.isCancelled, let self, self.requestedTier == tier, let id = self.anchor?.id else { return }
            self.hooks.onEvent(.reveal(anchorPhotoID: id, anchorY: self.anchorY()))
        }
    }

    private func anchorY() -> CGFloat {
        var anchorY: CGFloat = 0.5
        if let scrollView {
            let frame: CGRect = scrollView.convert(scrollView.bounds, to: nil)
            if frame.height > 0 {
                anchorY = min(max((focus.y - frame.minY) / frame.height, 0), 1)
            }
        }
        return anchorY
    }

    private func ensureAnchor() {
        guard anchor == nil else { return }
        anchor = MomentsGridPinchGeometry.anchor(at: focus, frames: hooks.frames.frames)
    }

    private func frameReported(_ id: String, frame: CGRect) {
        guard phase != .idle, let pinch else { return }
        if anchor == nil, requestedTier == nil, frame.contains(focus) {
            anchor = MomentsGridPinchGeometry.anchor(at: focus, frames: [id: frame])
        }
        guard let anchor, anchor.id == id else { return }
        // Right after the grid is laid out again, SwiftUI can report a tile
        // once at a place between the two layouts (outside the grid's
        // width); the next report is the real one.
        guard frame.width > 0, frame.minX >= -1, frame.maxX <= CGFloat(pinch.gridWidth) + 1 else { return }
        let reportedTier: MomentsGridZoomTier = MomentsGridPinchPolicy.nearestTier(
            toTileSide: Double(frame.width),
            gridWidth: pinch.gridWidth
        )
        if let requestedTier, reportedTier == requestedTier {
            // The grid is now laid out in the tier asked for.
            layoutTier = requestedTier
            self.requestedTier = nil
            revealTask?.cancel()
            revealTask = nil
            let settling: Bool = phase == .settling
            realign(anchorFrame: frame, targetY: settling ? fingers.y : focus.y)
            if settling {
                springBack()
            } else {
                applyTransform()
            }
        } else if requestedTier == nil, reportedTier == layoutTier {
            if isSpringing {
                // The lazy grid settles its estimated heights as rows come
                // in: keep the photo where the fingers lifted (a few times
                // at most, so two estimates can never chase each other).
                if springCorrections < Self.maxSpringCorrections {
                    springCorrections += 1
                    realign(anchorFrame: frame, targetY: fingers.y)
                }
            } else {
                focus = MomentsGridPinchGeometry.point(at: anchor.fraction, in: frame)
                if phase == .following {
                    applyTransform()
                }
            }
        }
    }

    /// Scrolls so the anchor's point is laid out at `targetY` (as near as
    /// the scroll range allows), and notes where it now is.
    private func realign(anchorFrame: CGRect, targetY: CGFloat) {
        guard let anchor else { return }
        let laidOut: CGPoint = MomentsGridPinchGeometry.point(at: anchor.fraction, in: anchorFrame)
        guard let scrollView else {
            focus = laidOut
            return
        }
        let insets: UIEdgeInsets = scrollView.adjustedContentInset
        let delta: CGFloat = MomentsGridPinchGeometry.scrollAdjustment(
            focusY: laidOut.y,
            targetY: targetY,
            offset: scrollView.contentOffset.y,
            minOffset: -insets.top,
            maxOffset: scrollView.contentSize.height - scrollView.bounds.height + insets.bottom
        )
        if delta != 0 {
            scrollView.contentOffset.y += delta
        }
        focus = CGPoint(x: laidOut.x, y: laidOut.y - delta)
    }

    // MARK: Drawing

    private var currentScale: CGFloat {
        guard let pinch else { return 1 }
        return CGFloat(pinch.scale(for: layoutTier))
    }

    private func applyTransform() {
        guard let scrollView else { return }
        let bounds: CGRect = scrollView.bounds
        let center: CGPoint = scrollView.convert(CGPoint(x: bounds.midX, y: bounds.midY), to: nil)
        let t = MomentsGridPinchGeometry.transform(focus: focus, target: fingers, scale: currentScale, center: center)
        let matrix: CATransform3D = CATransform3DConcat(
            CATransform3DMakeScale(t.scale, t.scale, 1),
            CATransform3DMakeTranslation(t.translation.x, t.translation.y, 0)
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        scrollView.layer.removeAnimation(forKey: Self.springKey)
        scrollView.layer.sublayerTransform = matrix
        CATransaction.commit()
    }

    private static let springKey = "moments.gridPinch.settle"

    /// Lets the scale go back to 1 around where the photo under the fingers
    /// is laid out, then ends the pinch.
    private func springBack() {
        settleTask?.cancel()
        settleTask = nil
        requestedTier = nil
        guard let scrollView, phase == .settling else {
            finish()
            return
        }
        applyTransform()
        isSpringing = true
        springCorrections = 0
        let layer: CALayer = scrollView.layer
        let from: CATransform3D = layer.sublayerTransform
        guard !hooks.reduceMotion,
              !CATransform3DIsIdentity(from),
              let tempo: MotionTempo = MotionStep.move.tempo(on: .phone) else {
            setIdentity(on: layer)
            finish()
            return
        }
        let spring = CASpringAnimation(perceptualDuration: tempo.duration, bounce: tempo.bounce)
        spring.keyPath = "sublayerTransform"
        spring.fromValue = NSValue(caTransform3D: from)
        spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.phase == .settling else { return }
                self.finish()
            }
        }
        layer.sublayerTransform = CATransform3DIdentity
        layer.add(spring, forKey: Self.springKey)
        CATransaction.commit()
    }

    private func setIdentity(on layer: CALayer) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: Self.springKey)
        layer.sublayerTransform = CATransform3DIdentity
        CATransaction.commit()
    }

    /// Ends a settle still running (a new pinch began) at once.
    private func finishSettling() {
        guard phase != .idle else { return }
        if let layer = scrollView?.layer {
            setIdentity(on: layer)
        }
        finish()
    }

    private func finish() {
        settleTask?.cancel()
        settleTask = nil
        revealTask?.cancel()
        revealTask = nil
        let start: MomentsGridZoomTier = pinch?.startTier ?? layoutTier
        let settledTier: MomentsGridZoomTier = layoutTier
        let wasActive: Bool = phase != .idle
        phase = .idle
        isSpringing = false
        pinch = nil
        anchor = nil
        requestedTier = nil
        hooks.frames.stop()
        if wasActive {
            hooks.onEvent(.settled(tier: settledTier, startTier: start))
        }
    }

    // MARK: Which pinches are the grid's

    /// The vertical scroll view under the pinch, if it is on the grid's page.
    private func gridScrollView(at recognizer: UIGestureRecognizer) -> UIScrollView? {
        guard let hostView else { return nil }
        let point: CGPoint = recognizer.location(in: hostView)
        var current: UIView? = hostView.hitTest(point, with: nil)
        while let view = current, view !== hostView {
            if let scrollView = view as? UIScrollView, scrollView.isScrollEnabled {
                return scrollView
            }
            current = view.superview
        }
        return nil
    }

    private func canRecognizeAtCurrentDepth() -> Bool {
        guard hooks.isEnabled() else { return false }
        if let nav = navigationController {
            guard nav.viewControllers.count == 1,
                  nav.transitionCoordinator == nil,
                  nav.presentedViewController == nil,
                  nav.tabBarController?.presentedViewController == nil else {
                return false
            }
        }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard canRecognizeAtCurrentDepth() else { return false }
        return !Self.isInsideExcludedControl(touch.view)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        canRecognizeAtCurrentDepth() && gridScrollView(at: gestureRecognizer) != nil
    }

    /// The grid's scroll pan may run with it (the pinch stops it when it
    /// begins) and so may the sideways-swipe guard; the long-press menu,
    /// a tap, the tab swipe and the back swipe may not.
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        otherGestureRecognizer.view is UIScrollView
            || otherGestureRecognizer.delegate is PhoneSidewaysSwipeGuard
    }

    private static func isInsideExcludedControl(_ view: UIView?) -> Bool {
        var current: UIView? = view
        while let candidate = current {
            if candidate is UITextField
                || candidate is UITextView
                || candidate is UITextInput
                || candidate is UISearchBar
                || candidate is UITabBar {
                return true
            }
            current = candidate.superview
        }
        return false
    }
}
