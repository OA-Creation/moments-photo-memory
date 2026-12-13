import CoreGraphics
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
}
