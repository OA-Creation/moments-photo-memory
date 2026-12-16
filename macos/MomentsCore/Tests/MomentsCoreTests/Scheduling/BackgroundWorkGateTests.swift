import Foundation
import XCTest
@testable import MomentsCore

private final class GateStateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var lowPower = false
    private var thermal: BackgroundThermalState = .nominal
    private var pauseEvents = 0

    func set(lowPower: Bool, thermal: BackgroundThermalState) {
        lock.lock()
        self.lowPower = lowPower
        self.thermal = thermal
        lock.unlock()
    }

    func snapshot() -> (lowPowerMode: Bool, thermalState: BackgroundThermalState) {
        lock.lock()
        defer { lock.unlock() }
        return (lowPower, thermal)
    }

    func notePause() {
        lock.lock()
        pauseEvents += 1
        lock.unlock()
    }

    var pauseCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pauseEvents
    }
}

private final class AtomicInt: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    @discardableResult func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
    var current: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

final class BackgroundWorkGateTests: XCTestCase {
    func testShouldPauseOnlyInLowPowerOrSeriousCriticalThermal() {
        XCTAssertFalse(BackgroundWorkGate.shouldPause(lowPowerMode: false, thermalState: .nominal))
        XCTAssertFalse(BackgroundWorkGate.shouldPause(lowPowerMode: false, thermalState: .fair))
        XCTAssertTrue(BackgroundWorkGate.shouldPause(lowPowerMode: true, thermalState: .nominal))
        XCTAssertTrue(BackgroundWorkGate.shouldPause(lowPowerMode: false, thermalState: .serious))
        XCTAssertTrue(BackgroundWorkGate.shouldPause(lowPowerMode: false, thermalState: .critical))
    }

    func testWaitIfPausedBlocksUntilThermalRecovers() async {
        let box = GateStateBox()
        box.set(lowPower: false, thermal: .serious)
        let gate = BackgroundWorkGate(pollIntervalNanoseconds: 10_000_000, stateProvider: { box.snapshot() })
        XCTAssertTrue(gate.isPaused)

        let waiter = Task {
            await gate.waitIfPaused(onPause: { box.notePause() })
        }
        try? await Task.sleep(nanoseconds: 35_000_000)
        XCTAssertGreaterThanOrEqual(box.pauseCount, 1)

        box.set(lowPower: false, thermal: .fair)
        let resumed = await waiter.value
        XCTAssertTrue(resumed)
        XCTAssertFalse(gate.isPaused)
    }

    func testWaitIfPausedReturnsFalseWhenCancelled() async {
        let box = GateStateBox()
        box.set(lowPower: true, thermal: .nominal)
        let gate = BackgroundWorkGate(pollIntervalNanoseconds: 20_000_000, stateProvider: { box.snapshot() })

        let waiter = Task {
            await gate.waitIfPaused(onPause: { box.notePause() })
        }
        try? await Task.sleep(nanoseconds: 30_000_000)
        waiter.cancel()
        let resumed = await waiter.value
        XCTAssertFalse(resumed)
    }

    func testVisionClassificationCacheDeduplicatesSequentialAndConcurrentCalls() async {
        let cache = VisionClassificationCache(capacity: 16, minimumCachedConfidence: 0.05)
        let runs = AtomicInt()
        let observations = [
            VisionClassificationObservation(identifier: "beach", confidence: 0.91),
            VisionClassificationObservation(identifier: "noise", confidence: 0.01),
        ]

        // Concurrent callers for the same photo coalesce into one Vision call.
        async let first = cache.classify(mediaID: "synthetic-a", revision: 1) {
            runs.increment()
            try? await Task.sleep(nanoseconds: 30_000_000)
            return .classified(observations)
        }
        async let second = cache.classify(mediaID: "synthetic-a", revision: 1) {
            runs.increment()
            return .classified(observations)
        }
        let (r1, r2) = await (first, second)
        let expected = VisionClassificationOutcome.classified([
            VisionClassificationObservation(identifier: "beach", confidence: 0.91)
        ])
        XCTAssertEqual(r1, expected)
        XCTAssertEqual(r2, expected)
        XCTAssertEqual(runs.current, 1)

        // Sequential caller hits the cache without running Vision again.
        let r3 = await cache.classify(mediaID: "synthetic-a", revision: 1) {
            runs.increment()
            return .classified(observations)
        }
        XCTAssertEqual(r3, expected)
        XCTAssertEqual(runs.current, 1)

        // Different revision misses and runs separately.
        let r4 = await cache.classify(mediaID: "synthetic-a", revision: 2) {
            runs.increment()
            return .classified(observations)
        }
        XCTAssertEqual(r4, expected)
        XCTAssertEqual(runs.current, 2)
    }

    func testVisionClassificationCacheDoesNotCacheFailuresOrUnavailableAndEvictsAtCapacity() async {
        let cache = VisionClassificationCache(capacity: 2, minimumCachedConfidence: 0.05)
        let runs = AtomicInt()

        let unavailable = await cache.classify(mediaID: "synthetic-u", revision: 1) {
            runs.increment()
            return .imageUnavailable
        }
        XCTAssertEqual(unavailable, .imageUnavailable)

        let failed = await cache.classify(mediaID: "synthetic-f", revision: 1) {
            runs.increment()
            return .failed
        }
        XCTAssertEqual(failed, .failed)
        let countAfterErrors = await cache.cachedCount
        XCTAssertEqual(countAfterErrors, 0)

        // Retry runs compute again.
        let retried = await cache.classify(mediaID: "synthetic-f", revision: 1) {
            runs.increment()
            return .classified([VisionClassificationObservation(identifier: "sky", confidence: 0.8)])
        }
        XCTAssertEqual(retried, .classified([VisionClassificationObservation(identifier: "sky", confidence: 0.8)]))
        XCTAssertEqual(runs.current, 3)

        // Capacity of 2 evicts oldest when a 3rd entry is cached.
        _ = await cache.classify(mediaID: "synthetic-2", revision: 1) {
            .classified([VisionClassificationObservation(identifier: "cat", confidence: 0.9)])
        }
        _ = await cache.classify(mediaID: "synthetic-3", revision: 1) {
            .classified([VisionClassificationObservation(identifier: "dog", confidence: 0.9)])
        }
        let cappedCount = await cache.cachedCount
        XCTAssertEqual(cappedCount, 2)

        await cache.removeAll()
        let clearedCount = await cache.cachedCount
        XCTAssertEqual(clearedCount, 0)
    }

    func testVisionClassificationCacheContentVersionAndInvalidateForceReclassification() async {
        let cache = VisionClassificationCache(capacity: 8, minimumCachedConfidence: 0.05)
        let runs = AtomicInt()

        let v1 = await cache.classify(mediaID: "photo-1", revision: 1, contentVersion: "v1") {
            runs.increment()
            return .classified([VisionClassificationObservation(identifier: "screenshot", confidence: 0.95)])
        }
        XCTAssertEqual(v1, .classified([VisionClassificationObservation(identifier: "screenshot", confidence: 0.95)]))
        XCTAssertEqual(runs.current, 1)

        // Same contentVersion hits cache.
        _ = await cache.classify(mediaID: "photo-1", revision: 1, contentVersion: "v1") {
            runs.increment()
            return .classified([VisionClassificationObservation(identifier: "beach", confidence: 0.9)])
        }
        XCTAssertEqual(runs.current, 1)

        // Edited photo changes contentVersion -> must re-classify, never reuse pre-edit labels.
        let v2 = await cache.classify(mediaID: "photo-1", revision: 1, contentVersion: "v2") {
            runs.increment()
            return .classified([VisionClassificationObservation(identifier: "beach", confidence: 0.92)])
        }
        XCTAssertEqual(v2, .classified([VisionClassificationObservation(identifier: "beach", confidence: 0.92)]))
        XCTAssertEqual(runs.current, 2)

        // Explicit invalidate(mediaIDs:) clears all versions for that mediaID.
        await cache.invalidate(mediaIDs: ["photo-1"])
        let v2Again = await cache.classify(mediaID: "photo-1", revision: 1, contentVersion: "v2") {
            runs.increment()
            return .classified([VisionClassificationObservation(identifier: "sunset", confidence: 0.88)])
        }
        XCTAssertEqual(v2Again, .classified([VisionClassificationObservation(identifier: "sunset", confidence: 0.88)]))
        XCTAssertEqual(runs.current, 3)
    }

    func testVisionClassificationCacheInvalidateDuringInFlightPreventsStaleCoalescingAndOverwrite() async {
        let cache = VisionClassificationCache(capacity: 8, minimumCachedConfidence: 0.05)
        let startedA = AsyncStream<Void>.makeStream()
        let releaseA = AsyncStream<Void>.makeStream()
        let startedB = AsyncStream<Void>.makeStream()
        let releaseB = AsyncStream<Void>.makeStream()
        let runs = AtomicInt()

        let taskA = Task {
            await cache.classify(mediaID: "photo-race", revision: 1, contentVersion: "v1") {
                runs.increment()
                startedA.continuation.yield()
                for await _ in releaseA.stream { break }
                return .classified([VisionClassificationObservation(identifier: "stale", confidence: 0.95)])
            }
        }
        for await _ in startedA.stream { break }

        // Invalidate while taskA is suspended in-flight.
        await cache.invalidate(mediaIDs: ["photo-race"])

        // Caller B arrives after invalidation -> must NOT coalesce onto stale taskA.
        let taskB = Task {
            await cache.classify(mediaID: "photo-race", revision: 1, contentVersion: "v1") {
                runs.increment()
                startedB.continuation.yield()
                for await _ in releaseB.stream { break }
                return .classified([VisionClassificationObservation(identifier: "fresh", confidence: 0.91)])
            }
        }
        for await _ in startedB.stream { break }
        XCTAssertEqual(runs.current, 2, "Post-invalidation caller must launch fresh compute")

        // Caller C arrives while taskB is in-flight -> must coalesce onto taskB even after stale taskA finishes.
        releaseA.continuation.yield()
        let outcomeA = await taskA.value
        XCTAssertEqual(outcomeA, .classified([VisionClassificationObservation(identifier: "stale", confidence: 0.95)]))

        let taskC = Task {
            await cache.classify(mediaID: "photo-race", revision: 1, contentVersion: "v1") {
                runs.increment()
                return .classified([VisionClassificationObservation(identifier: "unexpected-third", confidence: 0.9)])
            }
        }
        try? await Task.sleep(nanoseconds: 25_000_000)
        releaseB.continuation.yield()

        let (outcomeB, outcomeC) = await (taskB.value, taskC.value)
        let fresh = VisionClassificationOutcome.classified([VisionClassificationObservation(identifier: "fresh", confidence: 0.91)])
        XCTAssertEqual(outcomeB, fresh)
        XCTAssertEqual(outcomeC, fresh, "Stale taskA completion must not delete taskB from inFlight")
        XCTAssertEqual(runs.current, 2)

        // Subsequent cache lookup must return fresh, never stale.
        let cachedOutcome = await cache.classify(mediaID: "photo-race", revision: 1, contentVersion: "v1") {
            runs.increment()
            return .classified([])
        }
        XCTAssertEqual(cachedOutcome, fresh)
        XCTAssertEqual(runs.current, 2)
    }

    func testVisionClassificationCacheReinsertionAfterInvalidationIsNotPrematurelyEvicted() async {
        let cache = VisionClassificationCache(capacity: 2, minimumCachedConfidence: 0.05)
        let runs = AtomicInt()

        _ = await cache.classify(mediaID: "k1", revision: 1) { runs.increment(); return .classified([VisionClassificationObservation(identifier: "a", confidence: 0.9)]) }
        _ = await cache.classify(mediaID: "k2", revision: 1) { runs.increment(); return .classified([VisionClassificationObservation(identifier: "b", confidence: 0.9)]) }

        // Invalidate k1 and re-insert it (so k2 is now the oldest live entry, k1 is newest).
        await cache.invalidate(mediaIDs: ["k1"])
        _ = await cache.classify(mediaID: "k1", revision: 1) { runs.increment(); return .classified([VisionClassificationObservation(identifier: "a2", confidence: 0.9)]) }

        // Inserting k3 should evict k2 (oldest), NOT the freshly re-inserted k1.
        _ = await cache.classify(mediaID: "k3", revision: 1) { runs.increment(); return .classified([VisionClassificationObservation(identifier: "c", confidence: 0.9)]) }

        let k1Hit = await cache.classify(mediaID: "k1", revision: 1) {
            runs.increment()
            return .classified([VisionClassificationObservation(identifier: "missed", confidence: 0.9)])
        }
        XCTAssertEqual(k1Hit, .classified([VisionClassificationObservation(identifier: "a2", confidence: 0.9)]))
        XCTAssertEqual(runs.current, 4, "Freshly re-inserted k1 must still be cached")
    }
}
