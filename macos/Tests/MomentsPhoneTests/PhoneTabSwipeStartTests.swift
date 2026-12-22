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
        let slide = try StartedSlide()
        slide.interaction.end(finishing: true, velocity: 0.5, width: 400)
        XCTAssertTrue(slide.interaction.isSettling)
        var last: CGFloat = slide.interaction.progress
        XCTAssertEqual(last, 0.5, accuracy: 0.001)
        let released: CFTimeInterval = CACurrentMediaTime()
        while slide.committed.isEmpty, CACurrentMediaTime() - released < 3 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            XCTAssertGreaterThanOrEqual(slide.interaction.progress, last)
            last = slide.interaction.progress
        }
        XCTAssertEqual(slide.committed, [1])
        XCTAssertEqual(slide.tabController.selectedIndex, 1)
        XCTAssertGreaterThan(CACurrentMediaTime() - released, 0.25, "the slide was yanked to its end")
    }

    @MainActor
    func testASlideTakenHoldOfCanGoBack() throws {
        let slide = try StartedSlide()
        slide.interaction.end(finishing: true, velocity: 0.5, width: 400)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        slide.interaction.hold()
        let held: CGFloat = slide.interaction.progress
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(slide.interaction.progress, held, "a held slide moved")
        XCTAssertEqual(slide.committed, [])
        slide.interaction.end(finishing: false, velocity: -1, width: 400)
        slide.waitForCommit()
        XCTAssertEqual(slide.committed, [0])
        XCTAssertEqual(slide.tabController.selectedIndex, 0)
    }

    @MainActor
    func testATouchOnTheTabBarLandsTheSlideAtOnce() throws {
        let slide = try StartedSlide()
        slide.interaction.end(finishing: true, velocity: 0, width: 400)
        slide.interaction.land()
        XCTAssertFalse(slide.interaction.isSettling)
        slide.waitForCommit()
        XCTAssertEqual(slide.committed, [1])
    }
}

/// Three empty tabs in a window, with a slide from the first to the second
/// held halfway.
@MainActor
private final class StartedSlide {
    let tabController = UITabBarController()
    let interaction: PhoneTabSwipeInteraction
    private(set) var committed: [Int] = []
    private let window: UIWindow

    init() throws {
        let scenes: [UIWindowScene] = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        window = UIWindow(windowScene: try XCTUnwrap(scenes.first))
        tabController.viewControllers = (0..<3).map { _ in UIViewController() }
        window.rootViewController = tabController
        window.isHidden = false
        window.layoutIfNeeded()
        let box = CommitBox()
        let coordinator = PhoneNativeTabTransitionCoordinator.attach(
            to: tabController,
            isAtRoot: { true },
            onTabCommitted: { box.commit?($0) }
        )
        coordinator.beginTestInteractiveTransition(visualSlideSign: 1, sourceIndex: 0, targetIndex: 1)
        interaction = try XCTUnwrap(coordinator.interactionController)
        box.commit = { [weak self] in self?.committed.append($0) }
        tabController.selectedIndex = 1
        interaction.update(0.5)
        let asked = Date()
        while !interaction.hasStarted, Date().timeIntervalSince(asked) < 3 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(interaction.hasStarted)
        committed = []
    }

    func waitForCommit() {
        let asked = Date()
        while committed.isEmpty, Date().timeIntervalSince(asked) < 3 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
    }

    private final class CommitBox {
        var commit: ((Int) -> Void)?
    }
}
