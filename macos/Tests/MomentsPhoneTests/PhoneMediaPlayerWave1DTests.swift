import CoreGraphics
import Foundation
import Photos
import XCTest
@testable import MomentsPhone

/// Unit tests for Wave 1-D Part 2 (media player scrubbing, off-main-thread
/// PHAsset resolution with cancellation, and high-res decode scheduling).
@MainActor
final class PhoneMediaPlayerWave1DTests: XCTestCase {
    // MARK: - Video scrubbing policy & controller state (iOS-7.2 / tech #15)

    func testVideoScrubbingPolicyClampsAndFormatsTimestamps() {
        XCTAssertEqual(PhoneVideoScrubbingPolicy.clampedTime(-4, duration: 20), 0)
        XCTAssertEqual(PhoneVideoScrubbingPolicy.clampedTime(8.5, duration: 20), 8.5, accuracy: 0.001)
        XCTAssertEqual(PhoneVideoScrubbingPolicy.clampedTime(35, duration: 20), 20)
        XCTAssertEqual(PhoneVideoScrubbingPolicy.clampedTime(.nan, duration: 20), 0)
        XCTAssertEqual(PhoneVideoScrubbingPolicy.clampedTime(5, duration: 0), 0)

        XCTAssertEqual(PhoneVideoScrubbingPolicy.progress(currentTime: 5, duration: 20), 0.25, accuracy: 0.001)
        XCTAssertEqual(PhoneVideoScrubbingPolicy.progress(currentTime: 5, duration: 0), 0)

        XCTAssertEqual(PhoneVideoScrubbingPolicy.formattedTimestamp(-2), "0:00")
        XCTAssertEqual(PhoneVideoScrubbingPolicy.formattedTimestamp(0.8), "0:00")
        XCTAssertEqual(PhoneVideoScrubbingPolicy.formattedTimestamp(14.9), "0:14")
        XCTAssertEqual(PhoneVideoScrubbingPolicy.formattedTimestamp(75), "1:15")
        XCTAssertEqual(PhoneVideoScrubbingPolicy.formattedTimestamp(3_661), "1:01:01")
    }

    func testVideoControllerScrubbingUpdatesCurrentTimeAndResetsOnStop() {
        let controller = PhoneVideoPlaybackController(fetchAsset: { _ in nil })
        controller.beginScrubbing()
        XCTAssertTrue(controller.isScrubbing)
        controller.scrub(to: 12.5, fallbackDuration: 30)
        XCTAssertEqual(controller.currentTime, 12.5, accuracy: 0.001)

        controller.endScrubbing(at: 18.0, fallbackDuration: 30)
        XCTAssertFalse(controller.isScrubbing)
        XCTAssertEqual(controller.currentTime, 18.0, accuracy: 0.001)

        controller.stop()
        XCTAssertEqual(controller.currentTime, 0)
        XCTAssertEqual(controller.duration, 0)
        XCTAssertFalse(controller.isScrubbing)
    }

    // MARK: - Off-main-thread PHAsset lookup & cancellation (S-23 / tech #37)

    func testVideoControllerResolvesAssetAsynchronouslyAndClearsLoadingWhenMissing() async {
        let expectation = XCTestExpectation(description: "Video asset lookup runs off main thread")
        let controller = PhoneVideoPlaybackController { _ in
            await Task.detached(priority: .userInitiated) {
                XCTAssertFalse(Thread.isMainThread)
                expectation.fulfill()
                return nil
            }.value
        }

        controller.loadAndPlay(localIdentifier: "video-local-1")
        XCTAssertTrue(controller.isLoading)

        await fulfillment(of: [expectation], timeout: 2.0)
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertFalse(controller.isLoading)
    }

    func testLivePhotoLoaderResolvesAssetAsynchronouslyAndCancelsOnStop() async {
        let started = XCTestExpectation(description: "Live Photo asset lookup started")
        let cancelled = XCTestExpectation(description: "Live Photo asset lookup cancelled")

        let loader = PhoneLivePhotoLoader { _ in
            started.fulfill()
            do {
                try await Task.sleep(for: .seconds(5))
            } catch {
                cancelled.fulfill()
            }
            return nil
        }

        loader.load(localIdentifier: "live-local-1", targetSize: CGSize(width: 800, height: 800))
        XCTAssertTrue(loader.isLoading)

        await fulfillment(of: [started], timeout: 2.0)
        loader.stop()
        XCTAssertFalse(loader.isLoading)
        await fulfillment(of: [cancelled], timeout: 2.0)
    }

    // MARK: - High-res decode scheduling policy (S-16 / tech #11)

    func testHighResLoadPolicyDetectsAlreadySharpImagesAndSchedulesActiveDecodeImmediately() {
        XCTAssertTrue(PhoneHighResLoadPolicy.isAlreadySharpEnough(pixelWidth: 1600, pixelHeight: 1200, targetLongEdge: 1600))
        XCTAssertTrue(PhoneHighResLoadPolicy.isAlreadySharpEnough(pixelWidth: 1200, pixelHeight: 1800, targetLongEdge: 1600))
        XCTAssertFalse(PhoneHighResLoadPolicy.isAlreadySharpEnough(pixelWidth: 480, pixelHeight: 480, targetLongEdge: 1600))
        XCTAssertFalse(PhoneHighResLoadPolicy.isAlreadySharpEnough(pixelWidth: 0, pixelHeight: 1600, targetLongEdge: 1600))
        XCTAssertFalse(PhoneHighResLoadPolicy.isAlreadySharpEnough(pixelWidth: 1600, pixelHeight: 1200, targetLongEdge: 0))

        // Active page starts background decode immediately (overlaps transition);
        // neighbor pages defer behind active transitions.
        XCTAssertFalse(PhoneHighResLoadPolicy.shouldDeferDecodeBehindTransition(isActivePage: true, hasRAMThumbnail: true))
        XCTAssertFalse(PhoneHighResLoadPolicy.shouldDeferDecodeBehindTransition(isActivePage: true, hasRAMThumbnail: false))
        XCTAssertTrue(PhoneHighResLoadPolicy.shouldDeferDecodeBehindTransition(isActivePage: false, hasRAMThumbnail: true))
        XCTAssertTrue(PhoneHighResLoadPolicy.shouldDeferDecodeBehindTransition(isActivePage: false, hasRAMThumbnail: false))

        // Main-thread reveal waits only when a RAM thumbnail is already on screen and Reduce Motion is off.
        XCTAssertTrue(PhoneHighResLoadPolicy.shouldWaitForTransitionBeforeReveal(hasRAMThumbnail: true, reduceMotion: false))
        XCTAssertFalse(PhoneHighResLoadPolicy.shouldWaitForTransitionBeforeReveal(hasRAMThumbnail: false, reduceMotion: false))
        XCTAssertFalse(PhoneHighResLoadPolicy.shouldWaitForTransitionBeforeReveal(hasRAMThumbnail: true, reduceMotion: true))
    }
}
