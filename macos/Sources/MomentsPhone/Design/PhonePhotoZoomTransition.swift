import MomentsCore
import Observation
import SwiftUI
import UIKit

/// Implemented by the Moments grid controller so UIKit's system `.zoom`
/// transition can locate (and synchronously scroll into view, when off-screen
/// after paging) the source cell for any photo ID, and defensively restore cell
/// visibility after cancelled or interrupted transitions.
@MainActor
protocol PhonePhotoZoomSourceProviding: AnyObject {
    func zoomSourceView(for photoID: String, initialPhotoID: String?) -> UIView?
    func restoreVisibleZoomSourceCells()
}

/// Shared weak registry connecting the Moments `UICollectionView` grid to the
/// root photo zoom presenter without coupling SwiftUI views to UIKit cells.
@MainActor
final class PhonePhotoZoomSourceRegistry {
    weak var momentsGrid: (any PhonePhotoZoomSourceProviding)?
}

extension EnvironmentValues {
    @Entry var phonePhotoZoomRegistry: PhonePhotoZoomSourceRegistry? = nil
}

/// Identifies a photo presented from the Moments grid via the system `.zoom`
/// transition.
struct PhonePhotoZoomRoute: Equatable, Hashable {
    let photoID: String
    let memoryID: String?
}

/// Live state shared between `WritingPage` and `PhonePhotoZoomHostingController`
/// while presented through UIKit's `UIViewController.Transition.zoom`.
///
/// UIKit-read properties are `@ObservationIgnored` so gesture callbacks never
/// trigger SwiftUI body recomputation; only the visual chrome/backdrop opacity
/// values are observed by `WritingPage`.
@MainActor
@Observable
final class PhonePhotoZoomSession {
    @ObservationIgnored let initialPhotoID: String
    /// Fixed for the lifetime of this presentation (`!reduceMotionEnabled` at
    /// presentation start) so runtime Control Center toggles never split
    /// backdrop or gesture ownership between `WritingPage` and the host VC.
    @ObservationIgnored let usesSystemZoom: Bool
    @ObservationIgnored var activePhotoID: String
    @ObservationIgnored var isZoomed = false
    @ObservationIgnored var isZoomedProvider: (() -> Bool)?
    @ObservationIgnored var isPinchingProvider: (() -> Bool)?
    @ObservationIgnored var hasMultipleTouchesProvider: (() -> Bool)?
    @ObservationIgnored var hasPresentedViewControllerProvider: (() -> Bool)?
    @ObservationIgnored var isEditorFocused = false
    @ObservationIgnored var isImmersiveFullscreen = false
    @ObservationIgnored var hasPresentedSheet = false
    @ObservationIgnored var hasMultiplePages = false
    @ObservationIgnored var aspectRatioProvider: ((String) -> Double?)?
    @ObservationIgnored var onBeforeDismiss: (() -> Void)?
    @ObservationIgnored var onImmersiveChanged: ((Bool) -> Void)?

    /// Opacity of `WritingPage`'s own full-screen backdrop. Stays `0` while
    /// presented through UIKit's system `.zoom` transition so
    /// `PhonePhotoZoomHostingController` owns both the settled canvas color and
    /// the smooth transition backdrop synchronously without any SwiftUI frame lag.
    var backdropOpacity: Double = 1.0
    /// Opacity of `WritingPage`'s top bar, bottom memory card, and legibility
    /// scrim so interactive pull-down and close fade them out immediately.
    var chromeOpacity: Double = 1.0

    init(initialPhotoID: String, usesSystemZoom: Bool = true) {
        self.initialPhotoID = initialPhotoID
        self.usesSystemZoom = usesSystemZoom
        self.activePhotoID = initialPhotoID
    }
}

/// Full-screen `UIHostingController` that presents `WritingPage` from the
/// Moments grid with iOS's native `UIViewController.Transition.zoom`:
/// - Expands smoothly from the tapped 1:1 grid tile into the photo's natural
///   aspect ratio via `alignmentRectProvider`.
/// - Uses warm `Paper.canvas` (`dimmingColor`) so the grid behind never dims
///   to dark gray and stays exposed with an empty slot during pull-down drag.
/// - Re-queries `sourceViewProvider` on close using `session.activePhotoID` so
///   paging to photo N zooms straight back into photo N's tile (scrolling the
///   grid synchronously when off-screen).
/// - Gates `interactiveDismissShouldBegin` through `PhotoZoomDismissPolicy` so
///   zoomed panning, below-fit pinch rubber-banding, horizontal paging, typing
///   keyboard drags, and modal sheets never collide with zoom dismissal.
@MainActor
final class PhonePhotoZoomHostingController: UIHostingController<AnyView>, UIGestureRecognizerDelegate {
    let session: PhonePhotoZoomSession
    private weak var registry: PhonePhotoZoomSourceRegistry?
    private var freezeToken: TransitionFreezeGate.Token?
    var onDismissed: (() -> Void)?
    private var didNotifyDismiss = false
    private let haptic = UIImpactFeedbackGenerator(style: .light)
    let touchCounter = PhoneActiveTouchCounterRecognizer()
    private var reducedMotionEdgeBack: UIPanGestureRecognizer?
    private let transitionBackdropView: UIView = {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        return view
    }()
    private var transitionGeneration: Int = 0
    private var isInZoomTransition = false
    private var isInteractiveDismissActive = false
    private var interactiveRestCenter: CGPoint = .zero
    private var interactiveDisplayLink: PhoneZoomDisplayLinkSession?
    let usesReducedMotionCrossDissolve: Bool

    private var settledBackdropColor: UIColor {
        session.isImmersiveFullscreen ? .black : UIColor(Paper.canvas)
    }

    private var isPhotoCurrentlyZoomed: Bool {
        session.isZoomed || (session.isZoomedProvider?() ?? false)
    }

    private var isAnyTextInputFocused: Bool {
        session.isEditorFocused
            || PhoneInteractivePopCoordinator.hasActiveTextInputFirstResponder(in: viewIfLoaded)
    }

    init(
        rootView: AnyView,
        session: PhonePhotoZoomSession,
        registry: PhonePhotoZoomSourceRegistry,
        freezeToken: TransitionFreezeGate.Token?,
        reduceMotionEnabled: Bool? = nil
    ) {
        self.session = session
        self.registry = registry
        self.freezeToken = freezeToken
        self.usesReducedMotionCrossDissolve = reduceMotionEnabled ?? !session.usesSystemZoom
        super.init(rootView: rootView)

        modalPresentationStyle = .fullScreen
        modalPresentationCapturesStatusBarAppearance = true
        session.backdropOpacity = usesReducedMotionCrossDissolve ? 1.0 : 0.0
        session.chromeOpacity = 1.0
        session.onImmersiveChanged = { [weak self] (immersive: Bool) in
            self?.handleImmersiveToneChange(immersive)
        }
        session.hasMultipleTouchesProvider = { [weak self] in
            guard let self else { return false }
            return self.touchCounter.hasMultipleTouches
                || self.touchCounter.hadMultipleTouchesInCurrentSequence
        }
        session.hasPresentedViewControllerProvider = { [weak self] in
            self?.presentedViewController != nil
        }

        configureZoomTransition()
    }

    @available(*, unavailable)
    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = usesReducedMotionCrossDissolve ? UIColor(Paper.canvas) : .clear
        view.addGestureRecognizer(touchCounter)
        if usesReducedMotionCrossDissolve {
            let edgePan = UIPanGestureRecognizer(
                target: self,
                action: #selector(handleReducedMotionEdgeBack(_:))
            )
            edgePan.maximumNumberOfTouches = 1
            edgePan.delegate = self
            view.addGestureRecognizer(edgePan)
            reducedMotionEdgeBack = edgePan
        }
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let edgePan = reducedMotionEdgeBack, gestureRecognizer === edgePan else {
            return true
        }
        guard !isPhotoCurrentlyZoomed,
              !touchCounter.hasMultipleTouches,
              !touchCounter.hadMultipleTouchesInCurrentSequence,
              !(session.isPinchingProvider?() ?? false),
              !isAnyTextInputFocused,
              !session.hasPresentedSheet,
              presentedViewController == nil else {
            return false
        }
        let location: CGPoint = edgePan.location(in: view)
        let isRTL: Bool = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let leadingDistance: CGFloat = isRTL ? max(0, view.bounds.width - location.x) : location.x
        guard leadingDistance <= PhoneInteractivePopPolicy.leadingEdgeBand else {
            return false
        }
        let velocity: CGPoint = edgePan.velocity(in: view)
        let forwardVelocity: CGFloat = isRTL ? -velocity.x : velocity.x
        return forwardVelocity > 0 && abs(velocity.x) > abs(velocity.y)
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard let edgePan = reducedMotionEdgeBack,
              gestureRecognizer === edgePan,
              otherGestureRecognizer !== touchCounter else {
            return false
        }
        return !PhoneInteractivePopPolicy.isContextMenuRecognizer(named: otherGestureRecognizer.name)
    }

    @objc private func handleReducedMotionEdgeBack(_ recognizer: UIPanGestureRecognizer) {
        guard !isBeingDismissed else { return }
        let isRTL: Bool = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let dx: CGFloat = recognizer.translation(in: view).x
        let vx: CGFloat = recognizer.velocity(in: view).x
        let forwardDistance: CGFloat = isRTL ? -dx : dx
        let forwardVelocity: CGFloat = isRTL ? -vx : vx
        switch recognizer.state {
        case .changed:
            if forwardDistance >= 56 {
                recognizer.isEnabled = false
                recognizer.isEnabled = true
                dismiss(animated: true)
            }
        case .ended:
            if forwardDistance >= 36 || forwardVelocity >= 320 {
                dismiss(animated: true)
            }
        default:
            break
        }
    }

    private func configureZoomTransition() {
        if usesReducedMotionCrossDissolve {
            modalTransitionStyle = .crossDissolve
            preferredTransition = .crossDissolve
            return
        }

        let options = UIViewController.Transition.ZoomOptions()
        // Keep UIKit's built-in dimming clear so the stationary Moments grid
        // stays completely undimmed and visible behind the dragged photo;
        // `transitionBackdropView` scrubs `Paper.canvas` 1:1 alongside the
        // interactive transition coordinator instead.
        options.dimmingColor = .clear
        options.alignmentRectProvider = { [weak self] context in
            guard let self else { return nil }
            let bounds: CGRect = context.zoomedViewController.view.bounds
            let size: CGSize = (bounds.width > 0 && bounds.height > 0)
                ? bounds.size
                : (self.presentingViewController?.view.bounds.size ?? CGSize(width: 402, height: 874))
            let aspect: Double? = self.session.aspectRatioProvider?(self.session.activePhotoID)
            guard let rect = PhotoZoomTransitionGeometry.alignmentRect(
                viewportWidth: Double(size.width),
                viewportHeight: Double(size.height),
                aspectRatio: aspect
            ) else {
                return nil
            }
            return CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
        }
        options.interactiveDismissShouldBegin = { [weak self] context in
            guard let self else { return false }
            let viewportWidth: Double = Double(max(self.view.bounds.width, 1))
            let isRTL: Bool = self.view.effectiveUserInterfaceLayoutDirection == .rightToLeft
            let pinching: Bool = self.touchCounter.hasMultipleTouches
                || self.touchCounter.hadMultipleTouchesInCurrentSequence
                || (self.session.isPinchingProvider?() ?? false)
            return PhotoZoomDismissPolicy.shouldBegin(
                willBegin: context.willBegin,
                isZoomed: self.isPhotoCurrentlyZoomed,
                isPinching: pinching,
                isEditorFocused: self.isAnyTextInputFocused,
                hasPresentedSheet: self.session.hasPresentedSheet || self.presentedViewController != nil,
                locationX: Double(context.location.x),
                viewportWidth: viewportWidth,
                velocityX: Double(context.velocity.dx),
                velocityY: Double(context.velocity.dy),
                isRightToLeft: isRTL,
                hasMultiplePages: self.session.hasMultiplePages,
                leadingEdgeBand: Double(PhoneInteractivePopPolicy.leadingEdgeBand)
            )
        }

        preferredTransition = .zoom(options: options) { [weak self] _ in
            guard let self else { return nil }
            return self.registry?.momentsGrid?.zoomSourceView(
                for: self.session.activePhotoID,
                initialPhotoID: self.session.initialPhotoID
            )
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)

        guard let coordinator = transitionCoordinator, !usesReducedMotionCrossDissolve else {
            view.backgroundColor = settledBackdropColor
            session.backdropOpacity = usesReducedMotionCrossDissolve ? 1.0 : 0.0
            session.chromeOpacity = 1.0
            endFreezeGate()
            return
        }

        if isBeingPresented {
            transitionGeneration += 1
            let generation: Int = transitionGeneration
            isInZoomTransition = true
            view.backgroundColor = .clear
            session.backdropOpacity = 0.0
            installTransitionBackdrop(color: UIColor(Paper.canvas), initialAlpha: 0.0)
            // Motion spec 6.1: warm paper canvas fades in ~0.17 s over the
            // stationary Moments grid while the tapped tile expands into place.
            UIView.animate(
                withDuration: MotionTiming.fadeIn,
                delay: 0,
                options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]
            ) { [weak self] in
                self?.transitionBackdropView.alpha = 1.0
            }
            coordinator.animate(alongsideTransition: nil, completion: { [weak self] context in
                guard let self else { return }
                self.endFreezeGate()
                guard self.transitionGeneration == generation else { return }
                self.isInZoomTransition = false
                self.transitionBackdropView.layer.removeAllAnimations()
                self.transitionBackdropView.removeFromSuperview()
                if context.isCancelled {
                    self.view.backgroundColor = .clear
                    self.registry?.momentsGrid?.restoreVisibleZoomSourceCells()
                    self.finishDismissIfNeeded()
                } else {
                    self.view.backgroundColor = self.settledBackdropColor
                    self.session.chromeOpacity = 1.0
                }
            })
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        endFreezeGate()
        if !isInZoomTransition {
            transitionBackdropView.removeFromSuperview()
            view.backgroundColor = settledBackdropColor
            if session.chromeOpacity < 1.0 {
                session.chromeOpacity = 1.0
            }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        guard isBeingDismissed else { return }

        guard let coordinator = transitionCoordinator else { return }

        transitionGeneration += 1
        let generation: Int = transitionGeneration

        if usesReducedMotionCrossDissolve {
            var revealedTargetCell = false
            coordinator.animate(alongsideTransition: { [weak self] _ in
                guard let self, self.transitionGeneration == generation else { return }
                // Reveal paged-to photo N once UIKit has re-attached the
                // presenting Moments grid to the transition container window.
                UIView.performWithoutAnimation {
                    if self.registry?.momentsGrid?.zoomSourceView(
                        for: self.session.activePhotoID,
                        initialPhotoID: self.session.initialPhotoID
                    ) != nil {
                        revealedTargetCell = true
                    }
                }
            }) { [weak self] context in
                guard let self, self.transitionGeneration == generation else { return }
                if !context.isCancelled {
                    if !revealedTargetCell {
                        UIView.performWithoutAnimation {
                            _ = self.registry?.momentsGrid?.zoomSourceView(
                                for: self.session.activePhotoID,
                                initialPhotoID: self.session.initialPhotoID
                            )
                        }
                    }
                    self.finishDismissIfNeeded()
                } else {
                    self.registry?.momentsGrid?.restoreVisibleZoomSourceCells()
                }
            }
            return
        }

        isInZoomTransition = true
        isInteractiveDismissActive = coordinator.isInteractive
        // Synchronously hand off the canvas color from `self.view` to
        // `transitionBackdropView` above the stationary Moments grid so the
        // flying photo never drags opaque letterbox bars or pops on Frame 0.
        installTransitionBackdrop(color: settledBackdropColor, initialAlpha: 1.0)
        view.backgroundColor = .clear
        withAnimation(Motion.fadeOut) {
            session.chromeOpacity = 0.0
        }

        if coordinator.isInteractive {
            haptic.prepare()
            startInteractiveBackdropTracking()
        } else {
            UIView.animate(
                withDuration: MotionTiming.settle,
                delay: 0,
                options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]
            ) { [weak self] in
                self?.transitionBackdropView.alpha = 0.0
            }
        }

        coordinator.notifyWhenInteractionChanges { [weak self] context in
            guard let self, self.transitionGeneration == generation else { return }
            self.stopInteractiveBackdropTracking()
            if context.isCancelled {
                UIView.animate(
                    withDuration: MotionTiming.fadeIn,
                    delay: 0,
                    options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]
                ) {
                    self.transitionBackdropView.alpha = 1.0
                }
                withAnimation(Motion.fadeIn) {
                    self.session.chromeOpacity = 1.0
                }
            } else {
                UIView.animate(
                    withDuration: MotionTiming.fadeOut,
                    delay: 0,
                    options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]
                ) {
                    self.transitionBackdropView.alpha = 0.0
                }
                // Motion spec 6.7: light impact once interactive pull-down
                // commits to closing.
                self.haptic.impactOccurred()
            }
        }

        coordinator.animate(alongsideTransition: nil, completion: { [weak self] context in
            guard let self, self.transitionGeneration == generation else { return }
            self.isInZoomTransition = false
            self.stopInteractiveBackdropTracking()
            self.transitionBackdropView.layer.removeAllAnimations()
            self.transitionBackdropView.removeFromSuperview()
            if context.isCancelled {
                self.view.backgroundColor = self.settledBackdropColor
                self.session.chromeOpacity = 1.0
                // Defensively restore tile visibility in case an interrupted
                // iOS 26 zoom transition left the source cell hidden.
                self.registry?.momentsGrid?.restoreVisibleZoomSourceCells()
            } else {
                self.finishDismissIfNeeded()
            }
        })
    }

    private func handleImmersiveToneChange(_ immersive: Bool) {
        guard !usesReducedMotionCrossDissolve, !isInZoomTransition, isViewLoaded else { return }
        let target: UIColor = immersive ? .black : UIColor(Paper.canvas)
        UIView.animate(
            withDuration: immersive ? MotionTiming.fadeOut : MotionTiming.fadeIn,
            delay: 0,
            options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]
        ) { [weak self] in
            self?.view.backgroundColor = target
        }
    }

    private func installTransitionBackdrop(color: UIColor, initialAlpha: CGFloat) {
        transitionBackdropView.layer.removeAllAnimations()
        transitionBackdropView.removeFromSuperview()
        guard let hostView = presentingViewController?.view else { return }
        transitionBackdropView.frame = hostView.bounds
        transitionBackdropView.backgroundColor = color
        transitionBackdropView.alpha = initialAlpha
        // Mounting at the top of `presentingViewController.view` puts the warm
        // paper canvas directly above the stationary Moments grid & TabBar and
        // strictly below UIKit's zoom portal and flying zoomed view controller.
        hostView.addSubview(transitionBackdropView)
    }

    private func startInteractiveBackdropTracking() {
        stopInteractiveBackdropTracking()
        isInteractiveDismissActive = true
        if let window = view.window {
            interactiveRestCenter = CGPoint(x: window.bounds.midX, y: window.bounds.midY)
        } else {
            interactiveRestCenter = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        }
        interactiveDisplayLink = PhoneZoomDisplayLinkSession { [weak self] in
            self?.updateInteractiveBackdropOpacity()
        }
        updateInteractiveBackdropOpacity()
    }

    private func stopInteractiveBackdropTracking() {
        isInteractiveDismissActive = false
        interactiveDisplayLink?.invalidate()
        interactiveDisplayLink = nil
    }

    private func updateInteractiveBackdropOpacity() {
        guard isInteractiveDismissActive else { return }
        let liveLayer: CALayer = view.layer.presentation() ?? view.layer
        let windowLayer: CALayer? = view.window?.layer.presentation() ?? view.window?.layer
        let rectInWindow: CGRect = liveLayer.convert(liveLayer.bounds, to: windowLayer)
        let dx: Double = Double(rectInWindow.midX - interactiveRestCenter.x)
        let dy: Double = max(0, Double(rectInWindow.midY - interactiveRestCenter.y))
        let layerDistance: Double = hypot(dx, dy)
        let distance: Double = layerDistance > 0.5 ? layerDistance : touchCounter.currentDragDistance
        transitionBackdropView.alpha = CGFloat(
            PhotoZoomTransitionGeometry.interactiveBackdropOpacity(forDragDistance: distance)
        )
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        stopInteractiveBackdropTracking()
        if isBeingDismissed {
            transitionBackdropView.removeFromSuperview()
            if usesReducedMotionCrossDissolve, !didNotifyDismiss {
                _ = registry?.momentsGrid?.zoomSourceView(
                    for: session.activePhotoID,
                    initialPhotoID: session.initialPhotoID
                )
            }
            finishDismissIfNeeded()
        }
    }

    private func endFreezeGate() {
        if let token = freezeToken {
            freezeToken = nil
            TransitionFreezeGate.shared.end(token)
        }
    }

    private func finishDismissIfNeeded() {
        guard !didNotifyDismiss else { return }
        didNotifyDismiss = true
        stopInteractiveBackdropTracking()
        transitionBackdropView.removeFromSuperview()
        endFreezeGate()
        session.onBeforeDismiss?()
        registry?.momentsGrid?.restoreVisibleZoomSourceCells()
        onDismissed?()
    }
}

/// Invisible UIKit bridge inside `PhoneRootView` that presents and dismisses
/// `PhonePhotoZoomHostingController` whenever the Moments tab opens a photo
/// directly from its grid (`router.momentsPath == [.photo(...)]`).
struct PhonePhotoZoomPresenter: UIViewControllerRepresentable {
    let route: PhonePhotoZoomRoute?
    let registry: PhonePhotoZoomSourceRegistry
    let aspectRatioProvider: (String) -> Double?
    let makeContent: (PhonePhotoZoomRoute, PhonePhotoZoomSession) -> AnyView
    let onDismissed: (PhonePhotoZoomRoute) -> Void

    func makeUIViewController(context: Context) -> PhonePhotoZoomPresenterController {
        PhonePhotoZoomPresenterController()
    }

    func updateUIViewController(_ controller: PhonePhotoZoomPresenterController, context: Context) {
        controller.sync(
            route: route,
            registry: registry,
            aspectRatioProvider: aspectRatioProvider,
            makeContent: makeContent,
            onDismissed: onDismissed
        )
    }
}

@MainActor
final class PhonePhotoZoomPresenterController: UIViewController {
    private weak var presentedZoomController: PhonePhotoZoomHostingController?
    private var presentedRoute: PhonePhotoZoomRoute?
    private var pendingRoute: PhonePhotoZoomRoute?
    private var isAwaitingDismissRetry = false
    private var registry: PhonePhotoZoomSourceRegistry?
    private var aspectRatioProvider: ((String) -> Double?)?
    private var makeContent: ((PhonePhotoZoomRoute, PhonePhotoZoomSession) -> AnyView)?
    private var onDismissed: ((PhonePhotoZoomRoute) -> Void)?

    override func loadView() {
        let container = UIView(frame: .zero)
        container.isUserInteractionEnabled = false
        container.isHidden = true
        view = container
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        presentPendingIfReady()
    }

    func sync(
        route: PhonePhotoZoomRoute?,
        registry: PhonePhotoZoomSourceRegistry,
        aspectRatioProvider: @escaping (String) -> Double?,
        makeContent: @escaping (PhonePhotoZoomRoute, PhonePhotoZoomSession) -> AnyView,
        onDismissed: @escaping (PhonePhotoZoomRoute) -> Void
    ) {
        self.registry = registry
        self.aspectRatioProvider = aspectRatioProvider
        self.makeContent = makeContent
        self.onDismissed = onDismissed

        // If the previous zoom controller finished dismissing outside our
        // callback (for example, window scene teardown), clear stale refs.
        if let existing = presentedZoomController, existing.presentingViewController == nil, !existing.isBeingPresented {
            presentedZoomController = nil
            presentedRoute = nil
        }

        if route == presentedRoute {
            return
        }

        if let existing = presentedZoomController {
            pendingRoute = route
            if !existing.isBeingDismissed {
                existing.dismiss(animated: route == nil) { [weak self] in
                    self?.presentPendingIfReady()
                }
            }
            return
        }

        pendingRoute = route
        presentPendingIfReady()
    }

    private func presentPendingIfReady() {
        guard presentedZoomController == nil,
              let route = pendingRoute,
              let registry,
              let makeContent,
              let anchor = presentationAnchor(),
              anchor.viewIfLoaded?.window != nil else {
            return
        }
        if let blocking = anchor.presentedViewController {
            if blocking.isBeingDismissed, !isAwaitingDismissRetry {
                isAwaitingDismissRetry = true
                let retry: @MainActor () -> Void = { [weak self, weak anchor] in
                    guard let self else { return }
                    self.isAwaitingDismissRetry = false
                    if anchor?.presentedViewController == nil {
                        self.presentPendingIfReady()
                    } else {
                        Task { @MainActor [weak self] in
                            await Task.yield()
                            self?.presentPendingIfReady()
                        }
                    }
                }
                if let coordinator = blocking.transitionCoordinator {
                    coordinator.animate(alongsideTransition: nil) { _ in
                        Task { @MainActor in
                            retry()
                        }
                    }
                } else {
                    Task { @MainActor in
                        await Task.yield()
                        retry()
                    }
                }
            }
            return
        }

        pendingRoute = nil
        let reduceMotionEnabled: Bool = UIAccessibility.isReduceMotionEnabled
        let session = PhonePhotoZoomSession(
            initialPhotoID: route.photoID,
            usesSystemZoom: !reduceMotionEnabled
        )
        session.aspectRatioProvider = aspectRatioProvider
        let freezeToken: TransitionFreezeGate.Token = TransitionFreezeGate.shared.begin(maxDuration: .milliseconds(320))
        let content: AnyView = makeContent(route, session)
        let controller = PhonePhotoZoomHostingController(
            rootView: content,
            session: session,
            registry: registry,
            freezeToken: freezeToken,
            reduceMotionEnabled: reduceMotionEnabled
        )
        controller.onDismissed = { [weak self, weak controller] in
            guard let self else { return }
            let dismissedRoute: PhonePhotoZoomRoute? = self.presentedRoute
            if let controller, self.presentedZoomController === controller {
                self.presentedZoomController = nil
                self.presentedRoute = nil
            } else if self.presentedZoomController == nil {
                self.presentedRoute = nil
            }
            if let dismissedRoute {
                self.onDismissed?(dismissedRoute)
            }
            self.presentPendingIfReady()
        }
        presentedZoomController = controller
        presentedRoute = route
        anchor.present(controller, animated: true)
    }

    private func presentationAnchor() -> UIViewController? {
        var candidate: UIViewController? = view.window?.rootViewController ?? parent ?? self
        while let presented = candidate?.presentedViewController, !presented.isBeingDismissed {
            if presented === presentedZoomController {
                return candidate
            }
            candidate = presented
        }
        return candidate
    }
}

/// Passive observer recognizer that tracks how many live fingers are touching
/// `PhonePhotoZoomHostingController.view` from the very first `touchesBegan`,
/// without claiming or delaying any touches, so UIKit's zoom-dismiss pinch
/// recognizer is rejected immediately on any two-finger pinch.
@MainActor
final class PhoneActiveTouchCounterRecognizer: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private var liveTouches: Set<UITouch> = []
    private var anchorWindowPoint: CGPoint?
    private(set) var currentDragDistance: Double = 0
    /// Remains true from the moment a second finger touches down until every
    /// finger lifts, so lifting one finger of a pinch a frame early cannot
    /// trigger fallback pull-down dismissal on the remaining touch.
    private(set) var hadMultipleTouchesInCurrentSequence: Bool = false

    var hasMultipleTouches: Bool {
        liveTouches.count >= 2
    }

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        let wasEmpty: Bool = liveTouches.isEmpty
        liveTouches.formUnion(touches)
        if wasEmpty {
            hadMultipleTouchesInCurrentSequence = false
            if let first = touches.first {
                anchorWindowPoint = first.location(in: nil)
                currentDragDistance = 0
            }
        }
        if liveTouches.count >= 2 {
            hadMultipleTouchesInCurrentSequence = true
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard liveTouches.count == 1, let anchor = anchorWindowPoint, let touch = liveTouches.first else {
            return
        }
        let point: CGPoint = touch.location(in: nil)
        let dx: Double = Double(point.x - anchor.x)
        let dy: Double = max(0, Double(point.y - anchor.y))
        currentDragDistance = hypot(dx, dy)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        liveTouches.subtract(touches)
        if liveTouches.isEmpty {
            anchorWindowPoint = nil
            currentDragDistance = 0
            hadMultipleTouchesInCurrentSequence = false
            state = .failed
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        liveTouches.subtract(touches)
        if liveTouches.isEmpty {
            anchorWindowPoint = nil
            currentDragDistance = 0
            hadMultipleTouchesInCurrentSequence = false
            state = .failed
        }
    }

    override func reset() {
        super.reset()
        liveTouches.removeAll()
        anchorWindowPoint = nil
        currentDragDistance = 0
        hadMultipleTouchesInCurrentSequence = false
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }
}

/// Leak-proof `CADisplayLink` wrapper whose target proxy holds only a weak
/// reference to the session so abnormal controller teardown always triggers
/// `deinit` and invalidates the display link.
final class PhoneZoomDisplayLinkSession {
    fileprivate let onTick: @MainActor () -> Void
    private var link: CADisplayLink?

    var isActive: Bool {
        link != nil
    }

    @MainActor
    init(onTick: @escaping @MainActor () -> Void) {
        self.onTick = onTick
        let target = PhoneZoomDisplayLinkTarget(session: self)
        let displayLink = CADisplayLink(target: target, selector: #selector(PhoneZoomDisplayLinkTarget.tick(_:)))
        displayLink.add(to: .main, forMode: .common)
        self.link = displayLink
    }

    func invalidate() {
        link?.invalidate()
        link = nil
    }

    deinit {
        link?.invalidate()
    }
}

private final class PhoneZoomDisplayLinkTarget: NSObject {
    private weak var session: PhoneZoomDisplayLinkSession?

    init(session: PhoneZoomDisplayLinkSession) {
        self.session = session
    }

    @MainActor
    @objc func tick(_ displayLink: CADisplayLink) {
        guard let session else {
            displayLink.invalidate()
            return
        }
        session.onTick()
    }
}
