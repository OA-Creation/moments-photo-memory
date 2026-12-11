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
/// scrolling, while pinch-to-zoom can resolve the exact anchor photo under the
/// user's two fingers in O(visible).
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

    func anchorPhotoID(
        in sections: [MomentsGridSection],
        tier: MomentsGridZoomTier,
        normalizedCentroid: CGPoint
    ) -> String? {
        let orderedPhotoIDs: [String] = sections.flatMap { (section: MomentsGridSection) in
            section.photos.map(\.id)
        }
        return MomentsGridZoomPolicy.anchorPhotoID(
            orderedPhotoIDs: orderedPhotoIDs,
            visiblePhotoIDs: visibleIDs,
            columnCount: tier.columnCount,
            normalizedCentroidX: Double(normalizedCentroid.x),
            normalizedCentroidY: Double(normalizedCentroid.y)
        )
    }
}

/// Discrete events emitted by the UIKit two-finger pinch bridge on `MomentsPage`.
enum MomentsPinchEvent {
    case began(normalizedCentroid: CGPoint)
    case changed(scale: CGFloat, normalizedCentroid: CGPoint)
    case ended
}

extension View {
    /// Attaches a non-blocking two-finger `UIPinchGestureRecognizer` to the
    /// Moments tab's root view controller so two-finger pinching zooms the grid
    /// (`1 ↔ 3 ↔ 5 ↔ 9` columns) at 120Hz without delaying 1-finger vertical
    /// scrolling, single-tap navigation, or root-tab horizontal swipes.
    func momentsPinchZoom(
        isEnabled: @escaping @MainActor () -> Bool,
        onEvent: @escaping @MainActor (MomentsPinchEvent) -> Void
    ) -> some View {
        background(MomentsPinchBridge(isEnabled: isEnabled, onEvent: onEvent))
    }
}

private struct MomentsPinchBridge: UIViewControllerRepresentable {
    let isEnabled: @MainActor () -> Bool
    let onEvent: @MainActor (MomentsPinchEvent) -> Void

    func makeUIViewController(context: Context) -> MomentsPinchInstallerController {
        MomentsPinchInstallerController(isEnabled: isEnabled, onEvent: onEvent)
    }

    func updateUIViewController(_ uiViewController: MomentsPinchInstallerController, context: Context) {
        uiViewController.isEnabled = isEnabled
        uiViewController.onEvent = onEvent
        uiViewController.installIfPossible()
    }
}

private final class MomentsPinchInstallerController: UIViewController {
    var isEnabled: @MainActor () -> Bool
    var onEvent: @MainActor (MomentsPinchEvent) -> Void

    init(
        isEnabled: @escaping @MainActor () -> Bool,
        onEvent: @escaping @MainActor (MomentsPinchEvent) -> Void
    ) {
        self.isEnabled = isEnabled
        self.onEvent = onEvent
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
        MomentsPinchCoordinator.attach(
            to: hostView,
            navigationController: nav,
            isEnabled: isEnabled,
            onEvent: onEvent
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

/// Non-blocking `UIPinchGestureRecognizer` delegate attached to the Moments
/// tab's root view. Leaves 1-finger scrolling and taps untouched
/// (`cancelsTouchesInView = false`, `delaysTouchesBegan = false`,
/// `delaysTouchesEnded = false`).
@MainActor
final class MomentsPinchCoordinator: NSObject, UIGestureRecognizerDelegate {
    private static var associationKey: UInt8 = 0
    private weak var hostView: UIView?
    private weak var navigationController: UINavigationController?
    private weak var recognizer: UIPinchGestureRecognizer?
    var isEnabled: @MainActor () -> Bool
    var onEvent: @MainActor (MomentsPinchEvent) -> Void

    private init(
        hostView: UIView,
        navigationController: UINavigationController?,
        isEnabled: @escaping @MainActor () -> Bool,
        onEvent: @escaping @MainActor (MomentsPinchEvent) -> Void
    ) {
        self.hostView = hostView
        self.navigationController = navigationController
        self.isEnabled = isEnabled
        self.onEvent = onEvent
        super.init()
    }

    static func attach(
        to hostView: UIView,
        navigationController: UINavigationController?,
        isEnabled: @escaping @MainActor () -> Bool,
        onEvent: @escaping @MainActor (MomentsPinchEvent) -> Void
    ) {
        let coordinator: MomentsPinchCoordinator
        if let existing = objc_getAssociatedObject(hostView, &associationKey) as? MomentsPinchCoordinator {
            coordinator = existing
            coordinator.navigationController = navigationController
            coordinator.isEnabled = isEnabled
            coordinator.onEvent = onEvent
        } else {
            coordinator = MomentsPinchCoordinator(
                hostView: hostView,
                navigationController: navigationController,
                isEnabled: isEnabled,
                onEvent: onEvent
            )
            objc_setAssociatedObject(
                hostView,
                &associationKey,
                coordinator,
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
        }

        if coordinator.recognizer == nil {
            let pinch = UIPinchGestureRecognizer(target: coordinator, action: #selector(handlePinch(_:)))
            pinch.cancelsTouchesInView = false
            pinch.delaysTouchesBegan = false
            pinch.delaysTouchesEnded = false
            pinch.delegate = coordinator
            hostView.addGestureRecognizer(pinch)
            coordinator.recognizer = pinch
        }
    }

    @objc
    private func handlePinch(_ pinch: UIPinchGestureRecognizer) {
        guard let hostView else { return }
        let centroid: CGPoint = normalizedLocation(of: pinch, in: hostView)
        switch pinch.state {
        case .began:
            onEvent(.began(normalizedCentroid: centroid))
        case .changed:
            onEvent(.changed(scale: pinch.scale, normalizedCentroid: centroid))
        case .ended, .cancelled, .failed:
            onEvent(.ended)
        default:
            break
        }
    }

    private func normalizedLocation(of pinch: UIPinchGestureRecognizer, in view: UIView) -> CGPoint {
        let bounds: CGRect = view.bounds
        guard bounds.width > 0, bounds.height > 0 else {
            return CGPoint(x: 0.5, y: 0.5)
        }
        let point: CGPoint = pinch.location(in: view)
        let nx: CGFloat = min(max((point.x - bounds.minX) / bounds.width, 0), 1)
        let ny: CGFloat = min(max((point.y - bounds.minY) / bounds.height, 0), 1)
        return CGPoint(x: nx, y: ny)
    }

    private func canRecognizeAtCurrentDepth() -> Bool {
        guard isEnabled() else { return false }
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
        canRecognizeAtCurrentDepth()
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        if otherGestureRecognizer.view is UIScrollView {
            return true
        }
        return false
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
