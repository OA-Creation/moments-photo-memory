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
/// while `isMeasuring` is true, so scrolling never pays for it. The pinch
/// keeps the frames it can use (`MomentsGridPinchSession`).
@MainActor
@Observable
final class MomentsPinchFrames {
    /// Whether the tiles report their frames (a pinch is on).
    private(set) var isMeasuring = false
    /// Changed to have every tile on screen report its frame again.
    private(set) var generation = 0
    /// Told about each frame as it is reported.
    @ObservationIgnored var onReport: ((String, CGRect) -> Void)?

    func start() {
        if !isMeasuring { isMeasuring = true }
    }

    func stop() {
        if isMeasuring { isMeasuring = false }
    }

    /// Has every tile on screen report its frame again (SwiftUI does not
    /// always report a tile's last move after the grid is laid out again).
    func remeasure() {
        generation &+= 1
    }

    func report(_ id: String, frame: CGRect) {
        guard isMeasuring else { return }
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
                .id(pinchFrames.generation)
        } else {
            Color.clear
        }
    }
}

/// What the pinch on the Moments grid asks of the page.
enum MomentsPinchEvent {
    /// Two fingers came down on the grid.
    case began
    /// The fingers began closing: warm the denser tiers' pictures, nearest
    /// `anchorPhotoID` (the photo under the fingers) first.
    case warm(anchorPhotoID: String?)
    /// Lay the grid out in `tier` and scroll `anchorPhotoID` (the photo
    /// under the fingers) to about `anchorY` (0 top, 1 bottom of the scroll
    /// view), so it is laid out on screen and reports where it is; the
    /// pinch then corrects the rest. Without animation.
    case layout(tier: MomentsGridZoomTier, anchorPhotoID: String, anchorY: CGFloat)
    /// The pinch is over and the grid rests in `tier` (the tier it was
    /// last laid out in). When `anchorPhotoID` is set, its place in `tier`
    /// was never reported: scroll it to about `anchorY`, without animation.
    case settled(tier: MomentsGridZoomTier, startTier: MomentsGridZoomTier, anchorPhotoID: String?, anchorY: CGFloat)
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
/// `View.momentsPinchZoom`); what it decides is `MomentsGridPinchSession`,
/// which this carries out.
///
/// While the fingers move, the grid's scroll view is drawn scaled and
/// shifted (its layer's `sublayerTransform`, on the render server, so a
/// frame of the pinch costs SwiftUI nothing) so that the point under the
/// fingers when they came down stays under them. When the scale passes
/// into another tier the page lays the grid out in that tier; the tile
/// under the fingers reports where it now is (`MomentsPinchFrames`), and the
/// scroll position and the scale are corrected in the same update, so
/// nothing jumps. When the fingers lift, the grid is laid out in the
/// nearest tier with the photo under the fingers where they lifted, and the
/// scale springs back to 1 (`move`; at once with Reduce Motion).
@MainActor
final class MomentsPinchCoordinator: NSObject, UIGestureRecognizerDelegate {
    private static var associationKey: UInt8 = 0
    private static let springKey = "moments.gridPinch.settle"

    private weak var hostView: UIView?
    private weak var navigationController: UINavigationController?
    private(set) weak var recognizer: UIPinchGestureRecognizer?
    private weak var scrollView: UIScrollView?
    var hooks: MomentsPinchHooks

    private var session = MomentsGridPinchSession()
    private var settleTask: Task<Void, Never>?
    /// Counts springs, so the end of one replaced by another is ignored.
    private var springGeneration = 0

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
            run(session.follow(scale: Double(recognizer.scale), at: location))
        case .ended:
            run(session.release(velocity: Double(recognizer.velocity), scroll: scrollRange()))
        case .cancelled, .failed:
            run(session.release(velocity: 0, scroll: scrollRange()))
        default:
            break
        }
    }

    private func begin(at location: CGPoint, in recognizer: UIPinchGestureRecognizer) {
        // A pinch still settling ends at once, in the tier the page has.
        run(session.interrupt())
        guard let scrollView = gridScrollView(at: recognizer) else { return }
        self.scrollView = scrollView
        // Stop a scroll the fingers had started, and its momentum.
        scrollView.setContentOffset(scrollView.contentOffset, animated: false)
        if scrollView.panGestureRecognizer.state == .began || scrollView.panGestureRecognizer.state == .changed {
            scrollView.panGestureRecognizer.isEnabled = false
            scrollView.panGestureRecognizer.isEnabled = true
        }
        hooks.frames.start()
        run(session.begin(
            tier: hooks.currentTier(),
            gridWidth: Double(scrollView.bounds.width),
            viewport: scrollView.convert(scrollView.bounds, to: nil),
            at: location
        ))
    }

    private func frameReported(_ id: String, frame: CGRect) {
        guard session.isActive else { return }
        run(session.frameReported(id, frame: frame, scroll: scrollRange()))
    }

    private func scrollRange() -> MomentsGridScrollRange {
        guard let scrollView else { return MomentsGridScrollRange(offset: 0, minOffset: 0, maxOffset: 0) }
        let insets: UIEdgeInsets = scrollView.adjustedContentInset
        return MomentsGridScrollRange(
            offset: Double(scrollView.contentOffset.y),
            minOffset: Double(-insets.top),
            maxOffset: Double(scrollView.contentSize.height - scrollView.bounds.height + insets.bottom)
        )
    }

    // MARK: Carrying out what the session decides

    /// Carries out `effects` in order. One of them can lead straight back
    /// here (the page lays the grid out during `layout` and the photo
    /// reports its place at once); the session has already moved on by
    /// then, and `draw` always draws the session as it is now.
    private func run(_ effects: [MomentsGridPinchSession.Effect]) {
        for effect in effects {
            switch effect {
            case .began:
                hooks.onEvent(.began)
            case .warm(let anchorPhotoID):
                hooks.onEvent(.warm(anchorPhotoID: anchorPhotoID))
            case .layout(let tier, let anchorPhotoID, let anchorY):
                hooks.onEvent(.layout(tier: tier, anchorPhotoID: anchorPhotoID, anchorY: CGFloat(anchorY)))
            case .remeasure:
                hooks.frames.remeasure()
            case .scroll(let delta):
                scrollView?.contentOffset.y += CGFloat(delta)
            case .draw:
                draw()
            case .shiftSpring(let delta):
                shiftSpring(by: CGFloat(delta))
            case .spring:
                spring()
            case .resetDrawing:
                if let layer = scrollView?.layer {
                    setIdentity(on: layer)
                }
            case .startTimeout:
                settleTask?.cancel()
                settleTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(MomentsGridPinchSession.settleTimeout))
                    guard !Task.isCancelled, let self else { return }
                    self.run(self.session.timeout())
                }
            case .cancelTimeout:
                settleTask?.cancel()
                settleTask = nil
            case .settled(let tier, let startTier, let anchorPhotoID, let anchorY):
                settleTask?.cancel()
                settleTask = nil
                hooks.frames.stop()
                hooks.onEvent(.settled(
                    tier: tier,
                    startTier: startTier,
                    anchorPhotoID: anchorPhotoID,
                    anchorY: CGFloat(anchorY)
                ))
            }
        }
    }

    private func matrix(for drawing: MomentsGridPinchSession.Drawing, in scrollView: UIScrollView) -> CATransform3D {
        let bounds: CGRect = scrollView.bounds
        let center: CGPoint = scrollView.convert(CGPoint(x: bounds.midX, y: bounds.midY), to: nil)
        let t = MomentsGridPinchGeometry.transform(
            focus: drawing.focus,
            target: drawing.fingers,
            scale: CGFloat(drawing.scale),
            center: center
        )
        return CATransform3DConcat(
            CATransform3DMakeScale(t.scale, t.scale, 1),
            CATransform3DMakeTranslation(t.translation.x, t.translation.y, 0)
        )
    }

    private func draw() {
        guard let scrollView else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        scrollView.layer.removeAnimation(forKey: Self.springKey)
        scrollView.layer.sublayerTransform = matrix(for: session.drawing, in: scrollView)
        CATransaction.commit()
    }

    /// Lets the drawing go back to unscaled, from the drawing just set
    /// (`draw` runs right before; its matrix is not on screen yet, so the
    /// presentation layer would still hold the one before the last scroll).
    private func spring() {
        guard let scrollView else {
            run(session.springEnded())
            return
        }
        let layer: CALayer = scrollView.layer
        let from: CATransform3D = layer.sublayerTransform
        startSpring(on: layer, from: from)
    }

    private func startSpring(on layer: CALayer, from: CATransform3D) {
        springGeneration += 1
        let generation: Int = springGeneration
        guard !hooks.reduceMotion,
              !CATransform3DIsIdentity(from),
              let tempo: MotionTempo = MotionStep.move.tempo(on: .phone) else {
            setIdentity(on: layer)
            run(session.springEnded())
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
                guard let self, self.springGeneration == generation else { return }
                self.run(self.session.springEnded())
            }
        }
        layer.removeAnimation(forKey: Self.springKey)
        layer.sublayerTransform = CATransform3DIdentity
        layer.add(spring, forKey: Self.springKey)
        CATransaction.commit()
    }

    /// The grid was scrolled down by `delta` while springing back: the
    /// spring goes on from where the photos are drawn now, moved back by
    /// `delta`, so nothing on screen jumps.
    private func shiftSpring(by delta: CGFloat) {
        guard let layer = scrollView?.layer else { return }
        var from: CATransform3D = layer.presentation()?.sublayerTransform ?? layer.sublayerTransform
        from.m42 += delta
        startSpring(on: layer, from: from)
    }

    private func setIdentity(on layer: CALayer) {
        springGeneration += 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: Self.springKey)
        layer.sublayerTransform = CATransform3DIdentity
        CATransaction.commit()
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

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        Self.mayRecognizeSimultaneously(with: otherGestureRecognizer)
    }

    /// Only a scroll view's own scrolling pan (the pinch stops it when it
    /// begins) and the sideways-swipe guard may run with the pinch; the
    /// long-press menu, a tap, the tab swipe and the back swipe may not,
    /// even when they sit on the grid's scroll view.
    static func mayRecognizeSimultaneously(with other: UIGestureRecognizer) -> Bool {
        if let scrollView = other.view as? UIScrollView, other === scrollView.panGestureRecognizer {
            return true
        }
        return other.delegate is PhoneSidewaysSwipeGuard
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
