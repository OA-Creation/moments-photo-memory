import SwiftUI
import UIKit
import XCTest
@testable import MomentsPhone

@MainActor
final class PhoneInteractivePopTests: XCTestCase {
    func testInteractivePopBlockedOnRootAndDuringTransitionsOrModals() {
        XCTAssertFalse(PhoneInteractivePopPolicy.shouldBeginInteractivePop(
            viewControllerCount: 1,
            isTransitioning: false,
            hasPresentedViewController: false,
            velocity: CGPoint(x: 400, y: 0),
            isRightToLeft: false
        ))
        XCTAssertFalse(PhoneInteractivePopPolicy.shouldRequireFailure(
            viewControllerCount: 1,
            hasPresentedViewController: false,
            otherRecognizerOnNavView: false
        ))

        XCTAssertFalse(PhoneInteractivePopPolicy.shouldBeginInteractivePop(
            viewControllerCount: 2,
            isTransitioning: true,
            hasPresentedViewController: false,
            velocity: CGPoint(x: 400, y: 0),
            isRightToLeft: false
        ))

        XCTAssertFalse(PhoneInteractivePopPolicy.shouldBeginInteractivePop(
            viewControllerCount: 2,
            isTransitioning: false,
            hasPresentedViewController: true,
            velocity: CGPoint(x: 400, y: 0),
            isRightToLeft: false
        ))
        XCTAssertFalse(PhoneInteractivePopPolicy.shouldRequireFailure(
            viewControllerCount: 2,
            hasPresentedViewController: true,
            otherRecognizerOnNavView: false
        ))
    }

    func testInteractivePopRequiresLeadingHorizontalDirection() {
        XCTAssertTrue(PhoneInteractivePopPolicy.shouldBeginInteractivePop(
            viewControllerCount: 2,
            isTransitioning: false,
            hasPresentedViewController: false,
            velocity: CGPoint(x: 320, y: 20),
            isRightToLeft: false
        ))
        XCTAssertTrue(PhoneInteractivePopPolicy.shouldBeginInteractivePop(
            viewControllerCount: 2,
            isTransitioning: false,
            hasPresentedViewController: false,
            velocity: .zero,
            isRightToLeft: false
        ))
        XCTAssertFalse(PhoneInteractivePopPolicy.shouldBeginInteractivePop(
            viewControllerCount: 2,
            isTransitioning: false,
            hasPresentedViewController: false,
            velocity: CGPoint(x: 20, y: -380),
            isRightToLeft: false
        ))
        XCTAssertFalse(PhoneInteractivePopPolicy.shouldBeginInteractivePop(
            viewControllerCount: 2,
            isTransitioning: false,
            hasPresentedViewController: false,
            velocity: CGPoint(x: -320, y: 0),
            isRightToLeft: false
        ))
        XCTAssertTrue(PhoneInteractivePopPolicy.shouldBeginInteractivePop(
            viewControllerCount: 2,
            isTransitioning: false,
            hasPresentedViewController: false,
            velocity: CGPoint(x: -320, y: 15),
            isRightToLeft: true
        ))
        XCTAssertFalse(PhoneInteractivePopPolicy.shouldBeginInteractivePop(
            viewControllerCount: 2,
            isTransitioning: false,
            hasPresentedViewController: false,
            velocity: CGPoint(x: 320, y: 15),
            isRightToLeft: true
        ))
    }

    func testInteractivePopFailurePrecedenceAllowsNavRecognizersAndCancelsContentTaps() {
        XCTAssertFalse(PhoneInteractivePopPolicy.shouldRequireFailure(
            viewControllerCount: 2,
            hasPresentedViewController: false,
            otherRecognizerOnNavView: true
        ))
        XCTAssertTrue(PhoneInteractivePopPolicy.shouldRequireFailure(
            viewControllerCount: 2,
            hasPresentedViewController: false,
            isEdgePopRecognizer: true,
            otherIsContentPopRecognizer: true,
            otherRecognizerOnNavView: true
        ))
        XCTAssertFalse(PhoneInteractivePopPolicy.shouldRequireFailure(
            viewControllerCount: 2,
            hasPresentedViewController: false,
            isEdgePopRecognizer: false,
            otherIsContentPopRecognizer: false,
            otherRecognizerOnNavView: true
        ))
        XCTAssertTrue(PhoneInteractivePopPolicy.shouldRequireFailure(
            viewControllerCount: 2,
            hasPresentedViewController: false,
            otherRecognizerOnNavView: false
        ))
    }

    /// The system context menu's recognizers never wait for the pop
    /// recognizers, or a long press on a photo in a pushed page becomes a tap
    /// (maple 2026-12-12); SwiftUI's own taps still wait.
    func testContextMenuRecognizersNeverWaitForInteractivePop() {
        for name in [
            "com.apple.UIKit.longPressClickDriverPrimary",
            "com.apple.UIKit.clickPresentationFailure",
            "com.apple.UIKit.clickPresentationExclusion",
        ] {
            XCTAssertTrue(PhoneInteractivePopPolicy.isContextMenuRecognizer(named: name), name)
        }
        for name in [nil, "Button<ResolvedButtonStyleBody<PlainButtonStyleBase>>", "com.apple.UIKit.ZoomInteractiveDismissPinch"] {
            XCTAssertFalse(PhoneInteractivePopPolicy.isContextMenuRecognizer(named: name), name ?? "nil")
        }
        for isEdge in [true, false] {
            XCTAssertFalse(PhoneInteractivePopPolicy.shouldRequireFailure(
                viewControllerCount: 2,
                hasPresentedViewController: false,
                isEdgePopRecognizer: isEdge,
                otherIsContextMenuDriver: true,
                otherRecognizerOnNavView: false
            ))
            XCTAssertTrue(PhoneInteractivePopPolicy.shouldRequireFailure(
                viewControllerCount: 2,
                hasPresentedViewController: false,
                isEdgePopRecognizer: isEdge,
                otherIsContextMenuDriver: false,
                otherRecognizerOnNavView: false
            ))
        }
    }

    func testPhotoDismissDragAxisDisambiguatesVerticalPullFromEdgeSwipe() {
        XCTAssertEqual(
            PhoneInteractivePopPolicy.lockPhotoDismissDrag(
                leadingEdgeDistance: 10,
                translation: CGSize(width: 24, height: 6)
            ),
            .ignored
        )
        XCTAssertEqual(
            PhoneInteractivePopPolicy.lockPhotoDismissDrag(
                leadingEdgeDistance: 120,
                translation: CGSize(width: 22, height: 4)
            ),
            .ignored
        )
        XCTAssertEqual(
            PhoneInteractivePopPolicy.lockPhotoDismissDrag(
                leadingEdgeDistance: 120,
                translation: CGSize(width: 5, height: 22)
            ),
            .verticalDismiss
        )
        XCTAssertNil(
            PhoneInteractivePopPolicy.lockPhotoDismissDrag(
                leadingEdgeDistance: 120,
                translation: CGSize(width: 4, height: -3)
            )
        )
    }

    func testCoordinatorAttachesSafelyToNavigationController() throws {
        let root = UIViewController()
        let nav = UINavigationController(rootViewController: root)
        nav.loadViewIfNeeded()

        PhoneInteractivePopCoordinator.attach(to: nav)
        let popGesture = try XCTUnwrap(nav.interactivePopGestureRecognizer)
        let delegate = try XCTUnwrap(popGesture.delegate)
        XCTAssertTrue(popGesture.isEnabled)
        XCTAssertTrue(popGesture.cancelsTouchesInView)

        // Root controller (count == 1): gesture must NOT begin, preventing UIKit freeze.
        XCTAssertFalse(delegate.gestureRecognizerShouldBegin?(popGesture) ?? true)

        // Pushed controller (count == 2): gesture may begin and takes precedence over child taps.
        let child = UIViewController()
        nav.pushViewController(child, animated: false)
        XCTAssertTrue(delegate.gestureRecognizerShouldBegin?(popGesture) ?? false)

        let childTap = UITapGestureRecognizer()
        child.view.addGestureRecognizer(childTap)
        XCTAssertTrue(delegate.gestureRecognizer?(popGesture, shouldBeRequiredToFailBy: childTap) ?? false)
        XCTAssertFalse(delegate.gestureRecognizer?(popGesture, shouldRecognizeSimultaneouslyWith: childTap) ?? true)

        // Never blocks sibling recognizers owned by nav.view itself (such as zoom dismissal).
        let navPan = UIPanGestureRecognizer()
        nav.view.addGestureRecognizer(navPan)
        XCTAssertFalse(delegate.gestureRecognizer?(popGesture, shouldBeRequiredToFailBy: navPan) ?? true)
    }

    func testSwiftUINavigationStackWithHiddenToolbarInstallsCoordinator() {
        struct HiddenBarDestination: View {
            var body: some View {
                Text("Detail")
                    .toolbar(.hidden, for: .navigationBar)
                    .navigationBarBackButtonHidden(true)
                    .phoneInteractivePopEnabled()
            }
        }
        struct Host: View {
            @State var path: [Int] = [1]
            var body: some View {
                NavigationStack(path: $path) {
                    Text("Root")
                        .navigationDestination(for: Int.self) { _ in
                            HiddenBarDestination()
                        }
                }
            }
        }

        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            XCTFail("No active UIWindowScene in test host")
            return
        }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let hosting = UIHostingController(rootView: Host())
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }

        // Pump run loop so SwiftUI mounts the NavigationStack and pushed destination.
        for _ in 0..<20 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }

        func findNav(in vc: UIViewController) -> UINavigationController? {
            if let nav = vc as? UINavigationController { return nav }
            for child in vc.children {
                if let found = findNav(in: child) { return found }
            }
            return nil
        }

        let nav = findNav(in: hosting)
        XCTAssertNotNil(nav, "Should find backing UINavigationController in SwiftUI NavigationStack")
        if let nav {
            let pop = nav.interactivePopGestureRecognizer
            let contentPop = nav.interactiveContentPopGestureRecognizer
            XCTAssertEqual(nav.viewControllers.count, 2, "Expected 2 VCs, got \(nav.viewControllers.count)")
            XCTAssertTrue(pop?.isEnabled == true, "interactivePopGestureRecognizer disabled")
            XCTAssertTrue(pop?.delegate is PhoneInteractivePopCoordinator)
            XCTAssertTrue(contentPop?.isEnabled == true, "interactiveContentPopGestureRecognizer disabled")
            XCTAssertTrue(contentPop?.delegate is PhoneInteractivePopCoordinator)
        }
    }

    /// The sideways-swipe guard takes the same drags the tab swipe calls
    /// sideways, in either direction, and leaves scrolling to the page.
    func testSidewaysSwipeGuardTakesOnlySidewaysDrags() {
        XCTAssertTrue(PhoneSidewaysSwipePolicy.isSideways(velocity: CGPoint(x: -600, y: 40), translation: .zero))
        XCTAssertTrue(PhoneSidewaysSwipePolicy.isSideways(velocity: CGPoint(x: 600, y: -40), translation: .zero))
        XCTAssertTrue(PhoneSidewaysSwipePolicy.isSideways(velocity: .zero, translation: CGPoint(x: -14, y: 2)))
        XCTAssertFalse(PhoneSidewaysSwipePolicy.isSideways(velocity: CGPoint(x: 20, y: -900), translation: .zero))
        XCTAssertFalse(PhoneSidewaysSwipePolicy.isSideways(velocity: CGPoint(x: 300, y: 300), translation: .zero))
        XCTAssertFalse(PhoneSidewaysSwipePolicy.isSideways(velocity: .zero, translation: .zero))
        XCTAssertFalse(PhoneSidewaysSwipePolicy.isSideways(velocity: CGPoint(x: CGFloat.nan, y: 0), translation: .zero))
    }

    /// The guard waits for the tab swipe and the back-swipe, and never stops
    /// a pinch or a long-press menu.
    func testSidewaysSwipeGuardWaitsForTabAndBackSwipes() {
        let page = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        PhoneSidewaysSwipeGuard.attach(to: page)
        PhoneSidewaysSwipeGuard.attach(to: page)
        let guards: [UIGestureRecognizer] = (page.gestureRecognizers ?? []).filter { $0.name == "moments.sidewaysSwipeGuard" }
        XCTAssertEqual(guards.count, 1, "attaching twice must add one guard")
        guard let pan = guards.first as? UIPanGestureRecognizer,
              let delegate = pan.delegate as? PhoneSidewaysSwipeGuard else {
            return XCTFail("the guard is not a pan with its own delegate")
        }
        XCTAssertEqual(pan.maximumNumberOfTouches, 1)
        XCTAssertTrue(pan.cancelsTouchesInView, "the guard must cancel the tap under it")

        let nav = UINavigationController(rootViewController: UIViewController())
        nav.pushViewController(UIViewController(), animated: false)
        PhoneInteractivePopCoordinator.attach(to: nav)
        if let pop = nav.interactivePopGestureRecognizer {
            XCTAssertTrue(delegate.gestureRecognizer(pan, shouldRequireFailureOf: pop), "the guard must wait for the back-swipe")
        }
        let other = UIPanGestureRecognizer()
        XCTAssertFalse(delegate.gestureRecognizer(pan, shouldRequireFailureOf: other))
        XCTAssertTrue(delegate.gestureRecognizer(pan, shouldRecognizeSimultaneouslyWith: UIPinchGestureRecognizer()))
        let menuDriver = UILongPressGestureRecognizer()
        menuDriver.name = "com.apple.UIKit.longPressClickDriverPrimary"
        XCTAssertTrue(delegate.gestureRecognizer(pan, shouldRecognizeSimultaneouslyWith: menuDriver))
        XCTAssertFalse(delegate.gestureRecognizer(pan, shouldRecognizeSimultaneouslyWith: other))
    }
}
