import AppKit
import CoreGraphics
import XCTest
@testable import Moments

@MainActor
final class FrameZeroAndFreezeGateM0Tests: XCTestCase {
    // MARK: - Pillar 1: FrameZeroTextureBridge in ThumbnailCache

    func testBestCachedImageHitsAcrossMismatchedGridSizesAndKeepsHighestRes() async throws {
        let cache = ThumbnailCache(directory: nil, photos: nil)
        let source = ThumbnailSource(id: "m0-grid-photo")

        XCTAssertNil(cache.bestCachedImage(for: source.id))

        // 1. Seed at ChapterCard size 270x210
        let smallLoaded = await cache.image(for: source, width: 270, height: 210)
        let small = try XCTUnwrap(smallLoaded)
        XCTAssertNil(cache.cachedImage(for: source.id, width: 1200, height: 900))
        let hit270 = try XCTUnwrap(cache.bestCachedImage(for: source.id))
        XCTAssertEqual(Int(hit270.size.width), Int(small.size.width))
        XCTAssertEqual(Int(hit270.size.height), Int(small.size.height))

        // 2. Upgrade to Moments grid size 480x480
        let mediumLoaded = await cache.image(for: source, width: 480, height: 480)
        let medium = try XCTUnwrap(mediumLoaded)
        let hit480 = try XCTUnwrap(cache.bestCachedImage(for: source.id))
        XCTAssertEqual(Int(hit480.size.width), Int(medium.size.width))
        XCTAssertEqual(Int(hit480.size.height), Int(medium.size.height))

        // 3. Upgrade to ChapterRead grid size 600x600
        let largeLoaded = await cache.image(for: source, width: 600, height: 600)
        let large = try XCTUnwrap(largeLoaded)
        let hit600 = try XCTUnwrap(cache.bestCachedImage(for: source.id))
        XCTAssertEqual(Int(hit600.size.width), Int(large.size.width))
        XCTAssertEqual(Int(hit600.size.height), Int(large.size.height))

        // 4. Subsequent hit on smaller 270x210 must NOT downgrade bestCachedImage
        XCTAssertNotNil(cache.cachedImage(for: source.id, width: 270, height: 210))
        let stillLarge = try XCTUnwrap(cache.bestCachedImage(for: source.id))
        XCTAssertEqual(Int(stillLarge.size.width), Int(large.size.width))
        XCTAssertEqual(Int(stillLarge.size.height), Int(large.size.height))
    }

    func testBestCachedImageInvalidatesOnEditionBumpAndReloads() async throws {
        let cache = ThumbnailCache(directory: nil, photos: nil)
        let id = "m0-edited-photo"
        let original = try makeSolidImage(width: 600, height: 600, red: 220, green: 40, blue: 40)

        cache.registerHotTexture(id: id, image: original, pixelWidth: 600, pixelHeight: 600)
        XCTAssertTrue(cache.bestCachedImage(for: id) === original)

        // Editing in Apple Photos bumps the edition; stale RAM variant must not be returned.
        cache.editions.bump([id])
        XCTAssertNil(cache.bestCachedImage(for: id))
        XCTAssertNil(cache.cachedImage(for: id, width: 600, height: 600))

        // Fresh decode / hot texture at the new edition becomes immediately available.
        let edited = try makeSolidImage(width: 480, height: 480, red: 40, green: 220, blue: 40)
        cache.registerHotTexture(id: id, image: edited, pixelWidth: 480, pixelHeight: 480)
        XCTAssertTrue(cache.bestCachedImage(for: id) === edited)
    }

    func testRegisterHotTextureWorksNonisolatedAndPreservesHigherResolution() async throws {
        let cache = ThumbnailCache(directory: nil, photos: nil)
        let id = "m0-hot-texture"
        let img480 = try makeSolidImage(width: 480, height: 480, red: 10, green: 20, blue: 220)
        let img1200 = try makeSolidImage(width: 1200, height: 900, red: 10, green: 200, blue: 220)
        let img270 = try makeSolidImage(width: 270, height: 210, red: 200, green: 20, blue: 20)

        // Register and query from a detached background task (verifying nonisolated O(1) access).
        let detachedHit: Bool = await Task.detached {
            cache.registerHotTexture(id: id, image: img480, pixelWidth: 480, pixelHeight: 480)
            return cache.bestCachedImage(for: id) === img480
        }.value
        XCTAssertTrue(detachedHit)
        XCTAssertTrue(cache.cachedImage(for: id, width: 480, height: 480) === img480)

        // Higher-res registration upgrades bestCachedImage.
        cache.registerHotTexture(id: id, image: img1200, pixelWidth: 1200, pixelHeight: 900)
        XCTAssertTrue(cache.bestCachedImage(for: id) === img1200)

        // Lower-res registration keeps the resident 1200x900 as best while also caching 270x210.
        cache.registerHotTexture(id: id, image: img270, pixelWidth: 270, pixelHeight: 210)
        XCTAssertTrue(cache.bestCachedImage(for: id) === img1200)
        XCTAssertTrue(cache.cachedImage(for: id, width: 270, height: 210) === img270)
    }

    func testBestCachedImageDiscardsEvictedEntryCleanly() throws {
        let cache = ThumbnailCache(directory: nil, photos: nil)
        let id = "m0-eviction-target"
        let initial = try makeSolidImage(width: 480, height: 480, red: 120, green: 120, blue: 200)
        cache.registerHotTexture(id: id, image: initial, pixelWidth: 480, pixelHeight: 480)
        XCTAssertTrue(cache.bestCachedImage(for: id) === initial)

        // Trigger real NSCache eviction by exceeding the 200 MB totalCostLimit with an oversized cost entry.
        let evictor = try makeSolidImage(width: 16, height: 16, red: 1, green: 2, blue: 3)
        cache.registerHotTexture(id: "m0-evictor", image: evictor, pixelWidth: 8192, pixelHeight: 8192)

        // Evicted key must be discarded cleanly without crashing or returning stale state.
        XCTAssertNil(cache.bestCachedImage(for: id))

        // Re-registering after eviction works seamlessly.
        let fresh = try makeSolidImage(width: 270, height: 210, red: 200, green: 120, blue: 40)
        cache.registerHotTexture(id: id, image: fresh, pixelWidth: 270, pixelHeight: 210)
        XCTAssertTrue(cache.bestCachedImage(for: id) === fresh)
    }

    // MARK: - Pillar 2: TransitionFreezeGate

    func testFreezeGateReturnsImmediatelyWhenIdle() async {
        let gate = TransitionFreezeGate()
        XCTAssertFalse(gate.isInFlight)
        await gate.waitUntilSettled()
        XCTAssertFalse(gate.isInFlight)
    }

    func testFreezeGateMultiTokenOverlapAndFIFOResumeOrder() async {
        let gate = TransitionFreezeGate()
        let t1 = gate.begin(maxDuration: .seconds(5))
        let t2 = gate.begin(maxDuration: .seconds(5))
        XCTAssertTrue(gate.isInFlight)

        var started = 0
        var resumedOrder: [Int] = []
        let w1 = Task { @MainActor in
            started += 1
            await gate.waitUntilSettled()
            resumedOrder.append(1)
        }
        while started < 1 { await Task.yield() }
        let w2 = Task { @MainActor in
            started += 1
            await gate.waitUntilSettled()
            resumedOrder.append(2)
        }
        while started < 2 { await Task.yield() }
        let w3 = Task { @MainActor in
            started += 1
            await gate.waitUntilSettled()
            resumedOrder.append(3)
        }
        while started < 3 { await Task.yield() }
        await Task.yield()
        XCTAssertEqual(resumedOrder, [])

        // Ending only the first token keeps the gate frozen.
        gate.end(t1)
        gate.end(t1) // Idempotent duplicate end must be a safe no-op.
        for _ in 0..<5 { await Task.yield() }
        XCTAssertTrue(gate.isInFlight)
        XCTAssertEqual(resumedOrder, [])

        // Ending the last token immediately resumes all waiters in FIFO order.
        gate.end(t2)
        XCTAssertFalse(gate.isInFlight)
        await w1.value
        await w2.value
        await w3.value
        XCTAssertEqual(resumedOrder, [1, 2, 3])
    }

    func testFreezeGateEndAllClearsActiveTokensAndResumesWaiters() async {
        let gate = TransitionFreezeGate()
        _ = gate.begin(maxDuration: .seconds(5))
        _ = gate.begin(maxDuration: .seconds(5))
        XCTAssertTrue(gate.isInFlight)

        var started = 0
        var resumed: [Int] = []
        let w1 = Task { @MainActor in
            started += 1
            await gate.waitUntilSettled()
            resumed.append(1)
        }
        while started < 1 { await Task.yield() }
        let w2 = Task { @MainActor in
            started += 1
            await gate.waitUntilSettled()
            resumed.append(2)
        }
        while started < 2 { await Task.yield() }
        await Task.yield()
        XCTAssertEqual(resumed, [])

        gate.endAll()
        XCTAssertFalse(gate.isInFlight)
        await w1.value
        await w2.value
        XCTAssertEqual(resumed, [1, 2])
    }

    func testFreezeGateCancellationResumesCancelledWaiterWithoutAffectingOthers() async {
        let gate = TransitionFreezeGate()
        let token = gate.begin(maxDuration: .seconds(10))

        var cancelledWaiterFinished = false
        var activeWaiterFinished = false

        let cancelledTask = Task { @MainActor in
            await gate.waitUntilSettled()
            cancelledWaiterFinished = true
        }
        let activeTask = Task { @MainActor in
            await gate.waitUntilSettled()
            activeWaiterFinished = true
        }
        for _ in 0..<5 { await Task.yield() }

        // Cancelling the first waiter wakes it immediately while the gate stays frozen.
        cancelledTask.cancel()
        await cancelledTask.value
        XCTAssertTrue(cancelledWaiterFinished)
        XCTAssertTrue(gate.isInFlight)
        XCTAssertFalse(activeWaiterFinished)

        // Calling waitUntilSettled() from an already-cancelled task returns immediately.
        let preCancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await gate.waitUntilSettled()
            return true
        }
        let preCancelledDone = await preCancelled.value
        XCTAssertTrue(preCancelledDone)
        XCTAssertTrue(gate.isInFlight)

        // Ending the token wakes the remaining active waiter cleanly.
        gate.end(token)
        await activeTask.value
        XCTAssertTrue(activeWaiterFinished)
        XCTAssertFalse(gate.isInFlight)
    }

    func testFreezeGateAutoReleasesAtMaxDuration() async {
        let gate = TransitionFreezeGate()
        _ = gate.begin(maxDuration: .milliseconds(80))
        XCTAssertTrue(gate.isInFlight)

        let clock = ContinuousClock()
        let start = clock.now
        await gate.waitUntilSettled()
        let elapsed = start.duration(to: clock.now)

        XCTAssertFalse(gate.isInFlight)
        XCTAssertLessThan(elapsed, .seconds(2), "Safety expiration must auto-release the gate promptly")
    }

    // MARK: - Helpers

    private func makeSolidImage(width: Int, height: Int, red: UInt8, green: UInt8, blue: UInt8) throws -> NSImage {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(
            srgbRed: CGFloat(red) / 255,
            green: CGFloat(green) / 255,
            blue: CGFloat(blue) / 255,
            alpha: 1
        ))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let cgImage = try XCTUnwrap(context.makeImage())
        return NSImage(cgImage: cgImage, size: NSSize(width: width, height: height))
    }
}
