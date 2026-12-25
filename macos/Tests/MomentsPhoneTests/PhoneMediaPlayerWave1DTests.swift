import AVFoundation
import CoreGraphics
import Foundation
import MomentsCore
import Photos
import XCTest
@testable import MomentsPhone

private final class Wave1DMockAudioSessionBackend: PhoneAudioSessionBackend, @unchecked Sendable {
    var activeCalls: [(active: Bool, options: AVAudioSession.SetActiveOptions)] = []

    func setCategory(
        _ category: AVAudioSession.Category,
        mode: AVAudioSession.Mode,
        options: AVAudioSession.CategoryOptions
    ) throws {}

    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
        activeCalls.append((active: active, options: options))
    }
}

/// Unit tests for Wave 1-D Part 2 (media player scrubbing, observer lifecycle &
/// generation gating, cancellable off-main-thread PHAsset lookup, and high-res
/// decode scheduling).
@MainActor
final class PhoneMediaPlayerWave1DTests: XCTestCase {
    // MARK: - Video scrubbing policy & controller state (iOS-7.2 / tech #15)

    func testVideoScrubbingPolicyClampsDetectsEndAndFormatsTimestamps() {
        XCTAssertEqual(PhoneVideoScrubbingPolicy.clampedTime(-4, duration: 20), 0)
        XCTAssertEqual(PhoneVideoScrubbingPolicy.clampedTime(8.5, duration: 20), 8.5, accuracy: 0.001)
        XCTAssertEqual(PhoneVideoScrubbingPolicy.clampedTime(35, duration: 20), 20)
        XCTAssertEqual(PhoneVideoScrubbingPolicy.clampedTime(.nan, duration: 20), 0)
        XCTAssertEqual(PhoneVideoScrubbingPolicy.clampedTime(5, duration: 0), 0)

        XCTAssertFalse(PhoneVideoScrubbingPolicy.isAtEnd(10, duration: 20))
        XCTAssertTrue(PhoneVideoScrubbingPolicy.isAtEnd(19.95, duration: 20))
        XCTAssertTrue(PhoneVideoScrubbingPolicy.isAtEnd(20, duration: 20))
        XCTAssertFalse(PhoneVideoScrubbingPolicy.isAtEnd(0, duration: 0))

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
        XCTAssertFalse(controller.hasEnded)

        controller.endScrubbing(at: 18.0, fallbackDuration: 30)
        XCTAssertFalse(controller.isScrubbing)
        XCTAssertEqual(controller.currentTime, 18.0, accuracy: 0.001)

        controller.stop()
        XCTAssertEqual(controller.currentTime, 0)
        XCTAssertEqual(controller.duration, 0)
        XCTAssertFalse(controller.isScrubbing)
        XCTAssertFalse(controller.hasEnded)
    }

    func testScrubbingToEndWhilePausedSetsHasEndedAndNextPlayRestartsFromZero() {
        let backend = Wave1DMockAudioSessionBackend()
        let session = PhoneMediaAudioSessionController(backend: backend)
        let controller = PhoneVideoPlaybackController(audioSession: session, fetchAsset: { _ in nil })
        let item = AVPlayerItem(url: URL(fileURLWithPath: "/dev/null"))

        controller.attachAndPlay(item: item, fallbackDuration: 20)
        controller.pause()
        XCTAssertFalse(controller.isPlaying)
        XCTAssertFalse(controller.hasEnded)

        // Dragging to the end while paused marks `hasEnded = true`.
        controller.beginScrubbing()
        controller.scrub(to: 20, fallbackDuration: 20)
        controller.endScrubbing(at: 20, fallbackDuration: 20)
        XCTAssertTrue(controller.hasEnded)
        XCTAssertFalse(controller.isPlaying)
        XCTAssertEqual(controller.currentTime, 20, accuracy: 0.001)

        // Tapping Play restarts from 0:00 and clears `hasEnded`.
        controller.togglePlayPause()
        XCTAssertTrue(controller.isPlaying)
        XCTAssertFalse(controller.hasEnded)
        XCTAssertEqual(controller.currentTime, 0, accuracy: 0.001)

        controller.stop()
    }

    func testScrubbingToEndWhilePlayingDoesNotFlashAudioSessionOnRelease() {
        let backend = Wave1DMockAudioSessionBackend()
        let session = PhoneMediaAudioSessionController(backend: backend)
        let controller = PhoneVideoPlaybackController(audioSession: session, fetchAsset: { _ in nil })
        let item = AVPlayerItem(url: URL(fileURLWithPath: "/dev/null"))

        controller.attachAndPlay(item: item, fallbackDuration: 20)
        XCTAssertTrue(controller.isPlaying)

        controller.beginScrubbing()
        XCTAssertFalse(controller.isPlaying)
        AudioSessionOrder.shared.waitForEarlier()
        let activationsBeforeEndScrub = backend.activeCalls.filter(\.active).count

        controller.scrub(to: 20, fallbackDuration: 20)
        controller.endScrubbing(at: 20, fallbackDuration: 20)
        XCTAssertTrue(controller.hasEnded)
        XCTAssertFalse(controller.isPlaying)
        AudioSessionOrder.shared.waitForEarlier()
        XCTAssertEqual(
            backend.activeCalls.filter(\.active).count,
            activationsBeforeEndScrub,
            "Releasing at the end must not flash-activate the audio session"
        )

        // Dragging back from the end clears `hasEnded`.
        controller.beginScrubbing()
        controller.scrub(to: 10, fallbackDuration: 20)
        XCTAssertFalse(controller.hasEnded)
        controller.endScrubbing(at: 10, fallbackDuration: 20)
        XCTAssertFalse(controller.hasEnded)

        controller.stop()
    }

    func testScrubberSessionStatePreservesNewValueWhenBindingSetPrecedesEditingBegan() {
        var session = PhoneVideoScrubberSessionState()
        // Tap-to-jump on Slider can invoke Binding.set(14.0) before onEditingChanged(true)
        // runs with the stale pre-tap snapshot (3.0).
        session.recordValue(14.0)
        session.beginEditing(fallbackTime: 3.0)
        XCTAssertTrue(session.isDragging)
        XCTAssertEqual(session.scrubTime, 14.0, accuracy: 0.001)

        let finalTime = session.endEditing(fallbackTime: 3.0)
        XCTAssertEqual(finalTime, 14.0, accuracy: 0.001)
        XCTAssertFalse(session.isDragging)
        XCTAssertFalse(session.hasValueInCurrentDrag)
    }

    // MARK: - Generation gating, observer isolation & deinit cleanup (Blocking 1)

    func testVideoControllerGenerationRejectsABACollisionAndStaleObservers() {
        let backend = Wave1DMockAudioSessionBackend()
        let session = PhoneMediaAudioSessionController(backend: backend)
        let controller = PhoneVideoPlaybackController(audioSession: session, fetchAsset: { _ in nil })

        // Rapid A -> B -> A paging must advance generation so stale A callbacks cannot match.
        controller.loadAndPlay(localIdentifier: "A")
        let genA1 = controller.currentGeneration
        controller.loadAndPlay(localIdentifier: "B")
        let genB = controller.currentGeneration
        controller.loadAndPlay(localIdentifier: "A")
        let genA2 = controller.currentGeneration

        XCTAssertGreaterThan(genB, genA1)
        XCTAssertGreaterThan(genA2, genB)
        XCTAssertFalse(controller.shouldAcceptCallback(generation: genA1, localIdentifier: "A"))
        XCTAssertFalse(controller.shouldAcceptCallback(generation: genB, localIdentifier: "B"))
        XCTAssertTrue(controller.shouldAcceptCallback(generation: genA2, localIdentifier: "A"))

        // Stale generation attach is rejected completely.
        let staleItem = AVPlayerItem(url: URL(fileURLWithPath: "/dev/null"))
        controller.attachAndPlay(item: staleItem, generation: genA1, fallbackDuration: 15)
        XCTAssertNil(controller.player)
        XCTAssertFalse(controller.hasActiveObservers)

        // Attaching twice replaces cleanly without leaving the first item's end observer active.
        let firstItem = AVPlayerItem(url: URL(fileURLWithPath: "/dev/null"))
        let secondItem = AVPlayerItem(url: URL(fileURLWithPath: "/dev/null"))
        controller.attachAndPlay(item: firstItem, generation: genA2, fallbackDuration: 15)
        XCTAssertTrue(controller.hasActiveObservers)
        controller.attachAndPlay(item: secondItem, generation: genA2, fallbackDuration: 25)
        XCTAssertTrue(controller.hasActiveObservers)
        XCTAssertEqual(controller.duration, 25, accuracy: 0.001)

        // End notification from the superseded firstItem must not mark secondItem ended.
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: firstItem)
        XCTAssertTrue(controller.isPlaying)
        XCTAssertFalse(controller.hasEnded)

        // End notification for active secondItem updates synchronously.
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: secondItem)
        XCTAssertFalse(controller.isPlaying)
        XCTAssertTrue(controller.hasEnded)
        XCTAssertEqual(controller.currentTime, 25, accuracy: 0.001)

        // After stop(), observers are removed and stale notifications have no effect.
        controller.stop()
        XCTAssertFalse(controller.hasActiveObservers)
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: secondItem)
        XCTAssertFalse(controller.hasEnded)
        XCTAssertEqual(controller.currentTime, 0)
    }

    func testVideoControllerDeinitCleansUpObserversWithoutExplicitStop() {
        let backend = Wave1DMockAudioSessionBackend()
        let session = PhoneMediaAudioSessionController(backend: backend)
        weak var weakController: PhoneVideoPlaybackController?
        let item = AVPlayerItem(url: URL(fileURLWithPath: "/dev/null"))

        do {
            let controller = PhoneVideoPlaybackController(audioSession: session, fetchAsset: { _ in nil })
            weakController = controller
            controller.attachAndPlay(item: item, fallbackDuration: 12)
            XCTAssertTrue(controller.hasActiveObservers)
        }

        XCTAssertNil(weakController)
        // Posting after deallocation must be a clean no-op with no lingering observer.
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: item)
    }

    func testLivePhotoLoaderGenerationRejectsStaleABACallbacks() {
        let loader = PhoneLivePhotoLoader { _ in nil }
        loader.load(localIdentifier: "live-A", targetSize: CGSize(width: 400, height: 400))
        let genA1 = loader.currentGeneration
        loader.load(localIdentifier: "live-B", targetSize: CGSize(width: 400, height: 400))
        loader.load(localIdentifier: "live-A", targetSize: CGSize(width: 400, height: 400))
        let genA2 = loader.currentGeneration

        XCTAssertGreaterThan(genA2, genA1)
        XCTAssertFalse(loader.shouldAcceptCallback(generation: genA1, localIdentifier: "live-A"))
        XCTAssertTrue(loader.shouldAcceptCallback(generation: genA2, localIdentifier: "live-A"))
        loader.stop()
    }

    // MARK: - Off-main-thread PHAsset lookup & cancellation (S-23 / tech #37 / Blocking 2)

    func testSystemAssetLookupShortCircuitsWhenParentTaskIsCancelled() async {
        let task = Task<PHAsset?, Never> {
            withUnsafeCurrentTask { $0?.cancel() }
            return await PhoneMediaAssetLookup.system("cancelled-local-id")
        }
        let result = await task.value
        XCTAssertNil(result)
    }

    func testRunCancellableDetachedShortCircuitsWhenCancelledAndRunsOffMainThread() async {
        let executedOnMain = await PhoneMediaAssetLookup.runCancellableDetached(priority: .userInitiated) {
            Thread.isMainThread
        }
        XCTAssertEqual(executedOnMain, false)

        let cancelledTask = Task<Bool?, Never> {
            withUnsafeCurrentTask { $0?.cancel() }
            return await PhoneMediaAssetLookup.runCancellableDetached(priority: .userInitiated) {
                true
            }
        }
        let cancelledResult = await cancelledTask.value
        XCTAssertNil(cancelledResult)
    }

    func testVideoControllerResolvesAssetAsynchronouslyAndClearsLoadingWhenMissing() async {
        let expectation = XCTestExpectation(description: "Video asset lookup runs off main thread")
        let controller = PhoneVideoPlaybackController { _ in
            await PhoneMediaAssetLookup.runCancellableDetached(priority: .userInitiated) {
                XCTAssertFalse(Thread.isMainThread)
                expectation.fulfill()
                return nil
            }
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
