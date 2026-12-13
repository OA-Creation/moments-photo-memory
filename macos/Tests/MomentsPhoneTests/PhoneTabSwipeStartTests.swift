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
}
