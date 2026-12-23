import CoreGraphics
import UIKit
import XCTest
@testable import MomentsPhone

/// A quick sideways swipe between the root tabs (maple 2026-12-13: a slow
/// swipe worked, a quick one did nothing). UIKit can begin the tab pan with
/// its translation and speed read as zero; what the pan showed when it was
/// allowed to begin then picks the tab and carries the slide.
final class PhoneTabSwipeStartTests: XCTestCase {
    func testWhatThePanReadsAtItsStartIsUsedWhenThereIsAny() {
        let start = PhoneNativeTabSwipeStart.resolve(
            beganTranslation: CGPoint(x: -30, y: 4),
            beganVelocity: CGPoint(x: -900, y: 40),
            seenTranslation: CGPoint(x: -150, y: 0),
            seenVelocity: .zero,
            secondsSinceTouchDown: 0.1
        )
        XCTAssertEqual(start.directionX, -900)
        XCTAssertEqual(start.directionY, 40)
        XCTAssertEqual(start.carriedTranslationX, 0, "the pan's own translation already counts the distance")
        XCTAssertEqual(start.velocityX, -900)
    }

    /// The case seen on the simulator: allowed to begin at 150 points with
    /// no speed, then `.began` read nothing at all.
    func testAQuickSwipeThatBeganAtZeroKeepsItsDistanceAndSpeed() {
        let start = PhoneNativeTabSwipeStart.resolve(
            beganTranslation: .zero,
            beganVelocity: .zero,
            seenTranslation: CGPoint(x: -150, y: 6),
            seenVelocity: .zero,
            secondsSinceTouchDown: 0.1
        )
        XCTAssertEqual(start.carriedTranslationX, -150)
        XCTAssertEqual(start.directionX, -1_500, accuracy: 0.001)
        XCTAssertEqual(start.directionY, 60, accuracy: 0.001)
        XCTAssertEqual(start.velocityX, -1_500, accuracy: 0.001)

        // It picks the next tab (Recent → Chapters).
        XCTAssertEqual(
            PhoneNativeTabSwipePolicy.targetTabIndex(
                currentIndex: 0,
                tabCount: 3,
                velocityX: start.directionX,
                velocityY: start.directionY,
                isRightToLeft: false
            ),
            1
        )
        // And it finishes on release even when the release reads no speed.
        let sign: CGFloat = PhoneNativeTabSwipePolicy.visualSlideSign(fromIndex: 0, toIndex: 1, isRightToLeft: false)
        let progress: CGFloat = PhoneNativeTabSwipePolicy.interactiveProgress(
            translationX: start.carriedTranslationX,
            containerWidth: 402,
            visualSlideSign: sign
        )
        XCTAssertEqual(progress, 150 / 402, accuracy: 0.001, "the slide starts where the finger already is")
        XCTAssertTrue(PhoneNativeTabSwipePolicy.shouldFinishTransition(
            progress: progress,
            velocityX: start.velocityX,
            visualSlideSign: sign
        ))
    }

    func testASpeedReadWhenTheSwipeWasAllowedIsKept() {
        let start = PhoneNativeTabSwipeStart.resolve(
            beganTranslation: .zero,
            beganVelocity: .zero,
            seenTranslation: CGPoint(x: 40, y: 0),
            seenVelocity: CGPoint(x: 700, y: -20),
            secondsSinceTouchDown: 0.5
        )
        XCTAssertEqual(start.directionX, 700)
        XCTAssertEqual(start.directionY, -20)
        XCTAssertEqual(start.carriedTranslationX, 40)
        XCTAssertEqual(start.velocityX, 700)
    }

    func testWithoutAnythingSeenNothingStarts() {
        XCTAssertEqual(
            PhoneNativeTabSwipeStart.resolve(
                beganTranslation: .zero,
                beganVelocity: .zero,
                seenTranslation: nil,
                seenVelocity: nil,
                secondsSinceTouchDown: nil
            ),
            .none
        )
        // Without the time the finger came down, the distance alone points the way.
        let start = PhoneNativeTabSwipeStart.resolve(
            beganTranslation: .zero,
            beganVelocity: .zero,
            seenTranslation: CGPoint(x: -80, y: 2),
            seenVelocity: nil,
            secondsSinceTouchDown: nil
        )
        XCTAssertEqual(start.directionX, -80)
        XCTAssertEqual(start.carriedTranslationX, -80)
        XCTAssertEqual(start.velocityX, 0)
    }

    /// A swipe held halfway and then released goes back: a finger that
    /// rested before it lifted has no speed, even when UIKit still reads
    /// the speed it had before it stopped (review of #585).
    func testASwipeThatStopsBeforeLiftingGoesByDistance() {
        let sign: CGFloat = PhoneNativeTabSwipePolicy.visualSlideSign(fromIndex: 2, toIndex: 1, isRightToLeft: false)
        let progress: CGFloat = PhoneNativeTabSwipePolicy.interactiveProgress(
            translationX: 110,
            containerWidth: 402,
            visualSlideSign: sign
        )
        for (read, madeUp) in [(CGFloat(730), false), (0, false), (0, true), (2_400, true)] {
            let released: CGFloat = PhoneNativeTabSwipeStart.releaseVelocityX(
                read: read,
                lastSeen: 2_400,
                startWasMadeUp: madeUp,
                stillBeforeLift: 0.5
            )
            XCTAssertEqual(released, 0, "a finger that rested 0.5 s has no speed (read \(read))")
            XCTAssertFalse(PhoneNativeTabSwipePolicy.shouldFinishTransition(
                progress: progress,
                velocityX: released,
                visualSlideSign: sign
            ))
        }
        // A slow swipe that lifts as it moves keeps what it reads.
        XCTAssertEqual(
            PhoneNativeTabSwipeStart.releaseVelocityX(read: 0, lastSeen: 700, startWasMadeUp: false, stillBeforeLift: 0.01),
            0
        )
        XCTAssertEqual(
            PhoneNativeTabSwipeStart.releaseVelocityX(read: 300, lastSeen: 700, startWasMadeUp: false, stillBeforeLift: 0.01),
            300
        )
    }

    /// A quick flick that lifts as it moves keeps its speed when the
    /// release reads none, and a release that reads a speed keeps its own.
    func testAFlickThatLiftsWhileMovingKeepsItsSpeed() {
        XCTAssertEqual(
            PhoneNativeTabSwipeStart.releaseVelocityX(read: 0, lastSeen: 2_400, startWasMadeUp: true, stillBeforeLift: 0.008),
            2_400
        )
        XCTAssertEqual(
            PhoneNativeTabSwipeStart.releaseVelocityX(
                read: 0,
                lastSeen: 2_400,
                startWasMadeUp: true,
                stillBeforeLift: PhoneNativeTabSwipeStart.flickReleaseWindow
            ),
            2_400
        )
        XCTAssertEqual(
            PhoneNativeTabSwipeStart.releaseVelocityX(read: 0, lastSeen: 2_400, startWasMadeUp: true, stillBeforeLift: nil),
            2_400
        )
        XCTAssertEqual(
            PhoneNativeTabSwipeStart.releaseVelocityX(read: -900, lastSeen: 2_400, startWasMadeUp: true, stillBeforeLift: 0.01),
            -900
        )
        XCTAssertTrue(PhoneNativeTabSwipeStart.resolve(
            beganTranslation: .zero,
            beganVelocity: .zero,
            seenTranslation: CGPoint(x: 150, y: 0),
            seenVelocity: nil,
            secondsSinceTouchDown: 0.06
        ).isMadeUp)
    }

    // MARK: Going on at the hand's speed after the release

    func testTheHandsSpeedCountsTowardsTheNewTabInBothDirections() {
        for isRightToLeft in [false, true] {
            let sign: CGFloat = PhoneNativeTabSwipePolicy.visualSlideSign(fromIndex: 0, toIndex: 1, isRightToLeft: isRightToLeft)
            let towards: CGFloat = isRightToLeft ? 200 : -200
            XCTAssertEqual(
                PhoneNativeTabSwipePolicy.slideVelocity(velocityX: towards, containerWidth: 400, visualSlideSign: sign),
                0.5,
                accuracy: 0.001
            )
            XCTAssertEqual(
                PhoneNativeTabSwipePolicy.slideVelocity(velocityX: -towards, containerWidth: 400, visualSlideSign: sign),
                -0.5,
                accuracy: 0.001
            )
        }
    }

    func testAFingerThatTakesHoldOfASlideDoesNotMoveIt() {
        for sign in [CGFloat(1), -1] {
            let carried: CGFloat = PhoneNativeTabSwipePolicy.heldTranslationX(
                progress: 0.7,
                translationX: 12,
                containerWidth: 400,
                visualSlideSign: sign
            )
            let progress: CGFloat = PhoneNativeTabSwipePolicy.interactiveProgress(
                translationX: 12 + carried,
                containerWidth: 400,
                visualSlideSign: sign
            )
            XCTAssertEqual(progress, 0.7, accuracy: 0.001)
        }
    }

    @MainActor
    func testAReleasedSlideGoesOnSlowlyAndCommits() throws {
        let stage = try TabStage()
        let slide = try stage.dragHalfway(from: 0, to: 1)
        let released: CFTimeInterval = CACurrentMediaTime()
        stage.pan(.ended, x: -200, speed: -200)
        XCTAssertTrue(slide.isSettling)
        var last: CGFloat = slide.progress
        XCTAssertEqual(last, 0.5, accuracy: 0.001)
        stage.wait {
            XCTAssertGreaterThanOrEqual(slide.progress, last)
            last = slide.progress
            return !stage.committed.isEmpty
        }
        XCTAssertGreaterThan(CACurrentMediaTime() - released, 0.25, "the slide was yanked to its end")
        stage.expectAtRest(on: 1)
    }

    @MainActor
    func testASwipeBackTakesHoldOfTheSlide() throws {
        let stage = try TabStage()
        let slide = try stage.dragHalfway(from: 0, to: 1)
        stage.pan(.ended, x: -200, speed: -200)
        stage.pan(.began, x: 10, speed: 600)
        XCTAssertFalse(slide.isSettling)
        XCTAssertTrue(stage.coordinator.interactionController === slide)
        let held: CGFloat = slide.progress
        stage.pan(.changed, x: 10, speed: 600)
        XCTAssertEqual(slide.progress, held, accuracy: 0.001, "taking hold moved the slide")
        stage.pan(.changed, x: 90, speed: 600)
        XCTAssertEqual(slide.progress, held - 0.2, accuracy: 0.001)
        stage.pan(.ended, x: 90, speed: 600)
        stage.wait { !stage.committed.isEmpty }
        stage.expectAtRest(on: 0)
    }

    /// The second flick lifts before the first slide has landed.
    @MainActor
    func testTwoQuickSwipesGoTwoTabsOn() throws {
        let stage = try TabStage()
        _ = try stage.dragHalfway(from: 0, to: 1)
        stage.pan(.ended, x: -200, speed: -900)
        stage.pan(.began, x: -10, speed: -900)
        stage.pan(.ended, x: -120, speed: -900)
        stage.wait { stage.committed.last == 2 }
        XCTAssertEqual(stage.committed, [1, 2])
        stage.expectAtRest(on: 2)
    }

    /// The second swipe begins just after the first slide has committed.
    @MainActor
    func testASwipeRightAfterTheCommitWaitsForIt() throws {
        let stage = try TabStage()
        _ = try stage.dragHalfway(from: 0, to: 1)
        stage.pan(.ended, x: -200, speed: -900)
        stage.wait { stage.committed == [1] }
        stage.pan(.began, x: -10, speed: -900)
        XCTAssertNil(stage.coordinator.interactionController)
        stage.wait { stage.coordinator.interactionController != nil }
        stage.pan(.ended, x: -250, speed: -900)
        stage.wait { stage.committed.last == 2 }
        stage.expectAtRest(on: 2)
    }

    @MainActor
    func testATabTappedWhileTheSlideEndsWins() throws {
        let stage = try TabStage()
        let slide = try stage.dragHalfway(from: 0, to: 1)
        stage.pan(.ended, x: -200, speed: -100)
        slide.land()
        XCTAssertFalse(slide.isSettling)
        let tapped: UIViewController = try XCTUnwrap(stage.tabController.viewControllers?[2])
        stage.coordinator.tabBarController(stage.tabController, didSelect: tapped)
        stage.wait { stage.committed.count == 2 }
        XCTAssertEqual(stage.committed, [2, 2], "the slide's own tab replaced the tapped one")
    }
}

/// A pan that reads what the test says.
private final class ScriptedPan: UIPanGestureRecognizer {
    var scriptedState: UIGestureRecognizer.State = .possible
    var scriptedX: CGFloat = 0
    var scriptedSpeed: CGFloat = 0

    override var state: UIGestureRecognizer.State {
        get { scriptedState }
        set { scriptedState = newValue }
    }

    override func translation(in view: UIView?) -> CGPoint { CGPoint(x: scriptedX, y: 0) }
    override func velocity(in view: UIView?) -> CGPoint { CGPoint(x: scriptedSpeed, y: 0) }
}

/// An empty page that knows whether it is on screen.
private final class StagePage: UIViewController {
    private(set) var isOnScreen = false

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isOnScreen = true
    }
}

/// Three empty tabs in a window 400 points wide.
@MainActor
private final class TabStage {
    let tabController = UITabBarController()
    let coordinator: PhoneNativeTabTransitionCoordinator
    private let window: UIWindow
    private let commits: Commits
    private let recognizer = ScriptedPan()

    private final class Commits {
        var tabs: [Int] = []
    }

    var committed: [Int] { commits.tabs }

    init() throws {
        let commits = Commits()
        self.commits = commits
        let scenes: [UIWindowScene] = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene: UIWindowScene = try XCTUnwrap(
            scenes.first { (scene: UIWindowScene) in scene.activationState == .foregroundActive } ?? scenes.first
        )
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
        coordinator = PhoneNativeTabTransitionCoordinator.attach(
            to: tabController,
            isAtRoot: { true },
            onTabCommitted: { (index: Int) in commits.tabs.append(index) }
        )
        let pages: [StagePage] = (0..<3).map { (_: Int) in StagePage() }
        tabController.viewControllers = pages
        window.rootViewController = tabController
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        // UIKit switches tabs without a transition until the first page has
        // appeared, a few turns of the run loop from now.
        wait { pages[0].isOnScreen && tabController.transitionCoordinator == nil }
    }

    func pan(_ state: UIGestureRecognizer.State, x: CGFloat, speed: CGFloat) {
        recognizer.scriptedState = state
        recognizer.scriptedX = x
        recognizer.scriptedSpeed = speed
        coordinator.handlePan(recognizer)
    }

    /// The slide, held at half its way by a finger moving left.
    func dragHalfway(from source: Int, to target: Int) throws -> PhoneTabSwipeInteraction {
        XCTAssertEqual(tabController.selectedIndex, source)
        pan(.began, x: -10, speed: -200)
        let slide: PhoneTabSwipeInteraction = try XCTUnwrap(
            coordinator.interactionController,
            "no slide: committed \(committed), tab \(tabController.selectedIndex), "
                + "animations \(UIView.areAnimationsEnabled), scene \(window.windowScene?.activationState.rawValue ?? -9)"
        )
        wait { slide.hasStarted }
        pan(.changed, x: -200, speed: -200)
        XCTAssertEqual(tabController.selectedIndex, target)
        return slide
    }

    func expectAtRest(on index: Int) {
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(committed.last, index)
        XCTAssertEqual(tabController.selectedIndex, index)
        XCTAssertNil(coordinator.interactionController)
    }

    func wait(until isDone: () -> Bool) {
        let asked = Date()
        while !isDone() {
            guard Date().timeIntervalSince(asked) < 3 else {
                XCTFail("timed out; committed \(committed)")
                return
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
    }
}
