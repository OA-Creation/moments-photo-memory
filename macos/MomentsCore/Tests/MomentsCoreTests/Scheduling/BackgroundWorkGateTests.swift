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

#if os(macOS) || os(iOS)
private final class TrackingNotificationCenter: NotificationCenter, @unchecked Sendable {
    private let lock = NSLock()
    private var activeTokens: Set<ObjectIdentifier> = []

    override func addObserver(
        forName name: NSNotification.Name?,
        object obj: Any?,
        queue: OperationQueue?,
        using block: @escaping @Sendable (Notification) -> Void
    ) -> any NSObjectProtocol {
        let token = super.addObserver(forName: name, object: obj, queue: queue, using: block)
        lock.withLock { _ = activeTokens.insert(ObjectIdentifier(token as AnyObject)) }
        return token
    }

    override func removeObserver(_ observer: Any) {
        lock.withLock { _ = activeTokens.remove(ObjectIdentifier(observer as AnyObject)) }
        super.removeObserver(observer)
    }

    var activeObserverCount: Int {
        lock.withLock { activeTokens.count }
    }
}
#endif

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

        let finished = AtomicInt()
        let waiter = Task {
            let result = await gate.waitIfPaused(onPause: { box.notePause() })
            finished.increment()
            return result
        }
        try? await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(finished.current, 0, "waitIfPaused must stay blocked while thermal state is .serious")
        XCTAssertEqual(box.pauseCount, 1, "onPause must fire once per pause entry")

        box.set(lowPower: false, thermal: .fair)
        let resumed = await waiter.value
        XCTAssertTrue(resumed)
        XCTAssertEqual(finished.current, 1)
        XCTAssertFalse(gate.isPaused)
    }

    func testWaitIfPausedReturnsFalseWhenCancelledByTaskOrCustomClosure() async {
        let box = GateStateBox()
        box.set(lowPower: true, thermal: .nominal)
        let gate = BackgroundWorkGate(pollIntervalNanoseconds: 10_000_000, stateProvider: { box.snapshot() })

        // 1. Task.cancel()
        let taskWaiter = Task {
            await gate.waitIfPaused(onPause: { box.notePause() })
        }
        try? await Task.sleep(nanoseconds: 25_000_000)
        taskWaiter.cancel()
        let taskResumed = await taskWaiter.value
        XCTAssertFalse(taskResumed)

        // 2. Custom isCancelled closure
        let flag = AtomicInt()
        let closureWaiter = Task {
            await gate.waitIfPaused(isCancelled: { flag.current > 0 })
        }
        try? await Task.sleep(nanoseconds: 25_000_000)
        flag.increment()
        let closureResumed = await closureWaiter.value
        XCTAssertFalse(closureResumed)
    }

    func testZeroPollIntervalIsClampedAgainstBusySpin() {
        let gate = BackgroundWorkGate(pollIntervalNanoseconds: 0, stateProvider: { (false, .nominal) })
        XCTAssertEqual(gate.pollIntervalNanoseconds, BackgroundWorkGate.minimumPollIntervalNanoseconds)
        XCTAssertGreaterThanOrEqual(gate.pollIntervalNanoseconds, 1_000_000)
    }

    #if os(macOS) || os(iOS)
    func testNativeNotificationWakeupResumesImmediatelyWithoutPolling() async {
        let center = TrackingNotificationCenter()
        let box = GateStateBox()
        box.set(lowPower: false, thermal: .critical)
        // Use a long 30 s poll interval so only the notification can wake this test in < 1 s.
        let gate = BackgroundWorkGate(
            notificationCenter: center,
            pollIntervalNanoseconds: 30_000_000_000,
            stateProvider: { box.snapshot() }
        )
        let finished = AtomicInt()
        let waiter = Task {
            let result = await gate.waitIfPaused(onPause: { box.notePause() })
            finished.increment()
            return result
        }
        let installDeadline = Date().addingTimeInterval(2.0)
        while center.activeObserverCount < 2, Date() < installDeadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(center.activeObserverCount, 2, "Should install power and thermal observers while suspended")
        XCTAssertEqual(finished.current, 0, "Must remain suspended before recovery notification")
        XCTAssertEqual(box.pauseCount, 1)

        box.set(lowPower: false, thermal: .nominal)
        center.post(name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        let resumed = await waiter.value
        XCTAssertTrue(resumed)
        XCTAssertEqual(finished.current, 1)
        XCTAssertEqual(center.activeObserverCount, 0, "Observers must be removed on wakeup")
    }

    func testNotificationBackedWaitDoesNotDeadlockOrLeakWhenCancelledInsideOnPause() async {
        let center = TrackingNotificationCenter()
        let box = GateStateBox()
        box.set(lowPower: true, thermal: .nominal)
        let gate = BackgroundWorkGate(
            notificationCenter: center,
            pollIntervalNanoseconds: 30_000_000_000,
            stateProvider: { box.snapshot() }
        )

        // Deterministically triggers finish() before WakeBox.install():
        // onPause cancels the current task right before withTaskCancellationHandler runs.
        let waiter = Task {
            await gate.waitIfPaused(onPause: {
                box.notePause()
                withUnsafeCurrentTask { $0?.cancel() }
            })
        }
        let resumed = await waiter.value
        XCTAssertFalse(resumed, "Pre-install cancellation must return false immediately without deadlocking")
        XCTAssertEqual(box.pauseCount, 1)
        XCTAssertEqual(center.activeObserverCount, 0, "Pre-install cancellation must remove observers cleanly")
    }

    func testNotificationBackedWaitReturnsFalseImmediatelyWhenCancelledMidWait() async {
        let center = TrackingNotificationCenter()
        let box = GateStateBox()
        box.set(lowPower: true, thermal: .nominal)
        let gate = BackgroundWorkGate(
            notificationCenter: center,
            pollIntervalNanoseconds: 30_000_000_000,
            stateProvider: { box.snapshot() }
        )

        let startedAt = Date()
        let waiter = Task {
            await gate.waitIfPaused(onPause: { box.notePause() })
        }
        let installDeadline = Date().addingTimeInterval(2.0)
        while center.activeObserverCount < 2, Date() < installDeadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(center.activeObserverCount, 2, "Waiter must be suspended with observers installed")

        waiter.cancel()
        let resumed = await waiter.value
        XCTAssertFalse(resumed)
        XCTAssertLessThan(Date().timeIntervalSince(startedAt), 2.0, "Mid-wait Task.cancel() must wake immediately without waiting 30 s")
        XCTAssertEqual(center.activeObserverCount, 0, "Observers must be removed on mid-wait cancellation")
    }

    func testNotificationBackedWaitWakesPromptlyOnCustomIsCancelledClosure() async {
        let center = TrackingNotificationCenter()
        let box = GateStateBox()
        box.set(lowPower: true, thermal: .nominal)
        // Mirrors BackgroundWorkGate.shared (30 s default pollInterval + NotificationCenter).
        let gate = BackgroundWorkGate(
            notificationCenter: center,
            pollIntervalNanoseconds: BackgroundWorkGate.defaultPollIntervalNanoseconds,
            stateProvider: { box.snapshot() }
        )
        let flag = AtomicInt()
        let finished = AtomicInt()

        let startedAt = Date()
        let waiter = Task {
            let result = await gate.waitIfPaused(
                isCancelled: { flag.current > 0 },
                onPause: { box.notePause() }
            )
            finished.increment()
            return result
        }
        let installDeadline = Date().addingTimeInterval(2.0)
        while center.activeObserverCount < 2, Date() < installDeadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(center.activeObserverCount, 2)
        XCTAssertEqual(finished.current, 0, "Must stay suspended until custom cancellation flag flips")

        flag.increment()
        let resumed = await waiter.value
        XCTAssertFalse(resumed, "Custom isCancelled closure must wake notification-backed gate")
        XCTAssertEqual(finished.current, 1)
        XCTAssertLessThan(Date().timeIntervalSince(startedAt), 2.0, "Custom isCancelled must not hang or wait 30 s")
        XCTAssertEqual(center.activeObserverCount, 0, "Observers must be removed when custom cancellation fires")
    }
    #endif

    func testVisionClassificationCacheDeduplicatesSequentialAndConcurrentCalls() async {
        let cache = VisionClassificationCache(capacity: 16, minimumCachedConfidence: 0.05)
        let runs = AtomicInt()
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let observations = [
            VisionClassificationObservation(identifier: "beach", confidence: 0.91),
            VisionClassificationObservation(identifier: "noise", confidence: 0.01),
        ]

        // Deterministically hold Caller 1 inside compute so Caller 2 is guaranteed
        // to exercise inFlight[key] coalescing.
        let first = Task {
            await cache.classify(mediaID: "synthetic-a", revision: 1) {
                runs.increment()
                entered.continuation.yield()
                for await _ in release.stream { break }
                return .classified(observations)
            }
        }
        for await _ in entered.stream { break }

        let second = Task {
            await cache.classify(mediaID: "synthetic-a", revision: 1) {
                runs.increment()
                return .classified(observations)
            }
        }
        try? await Task.sleep(nanoseconds: 25_000_000)
        release.continuation.yield()

        let (r1, r2) = await (first.value, second.value)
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

        // Capacity of 2 evicts oldest ("synthetic-f") while keeping "synthetic-2" and "synthetic-3".
        _ = await cache.classify(mediaID: "synthetic-2", revision: 1) {
            runs.increment()
            return .classified([VisionClassificationObservation(identifier: "cat", confidence: 0.9)])
        }
        _ = await cache.classify(mediaID: "synthetic-3", revision: 1) {
            runs.increment()
            return .classified([VisionClassificationObservation(identifier: "dog", confidence: 0.9)])
        }
        let cappedCount = await cache.cachedCount
        XCTAssertEqual(cappedCount, 2)
        XCTAssertEqual(runs.current, 5)

        // "synthetic-2" and "synthetic-3" must still be cache hits.
        _ = await cache.classify(mediaID: "synthetic-2", revision: 1) { runs.increment(); return .classified([]) }
        _ = await cache.classify(mediaID: "synthetic-3", revision: 1) { runs.increment(); return .classified([]) }
        XCTAssertEqual(runs.current, 5, "Newer entries must remain cached")

        // "synthetic-f" (oldest) was evicted -> must miss and re-run compute.
        _ = await cache.classify(mediaID: "synthetic-f", revision: 1) {
            runs.increment()
            return .classified([VisionClassificationObservation(identifier: "sky", confidence: 0.8)])
        }
        XCTAssertEqual(runs.current, 6, "Oldest entry must be evicted at capacity")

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
