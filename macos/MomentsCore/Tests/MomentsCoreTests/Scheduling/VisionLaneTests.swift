import Dispatch
import Foundation
import XCTest
@testable import MomentsCore

final class VisionLaneTests: XCTestCase {
    /// The hang it prevents, without Vision: more callers than there are
    /// cores each run a job that waits until a task lets it go. A job run on
    /// a task's own thread would hold every one of those threads, so the
    /// task that lets the jobs go could never run, and each job would give up
    /// after its time ran out. On the lane the callers wait without a thread
    /// and every job is let go. Only Apple platforms catch that regression:
    /// their task threads are a fixed pool, one per core. On Linux, tasks
    /// run on dispatch queues that add a thread when one blocks, so there the
    /// test checks only that every job comes back.
    func testWaitingJobsHoldNoTaskThread() async {
        let callers: Int = ProcessInfo.processInfo.activeProcessorCount + 2
        let gate = DispatchSemaphore(value: 0)
        let started = Counter()
        let timedOut = Counter()
        let finished: Int = await withTaskGroup(of: Int.self, returning: Int.self) { (group: inout TaskGroup<Int>) -> Int in
            for index in 0..<callers {
                group.addTask {
                    await VisionLane.run { () -> Int in
                        started.add()
                        if gate.wait(timeout: .now() + 30) == .timedOut { timedOut.add() }
                        return index
                    }
                }
            }
            // Lets the jobs go only from a task, once the lane has started
            // some: it needs a free task thread to do so.
            group.addTask {
                while started.value == 0 { try? await Task.sleep(nanoseconds: 1_000_000) }
                for _ in 0..<callers { gate.signal() }
                return -1
            }
            var count = 0
            for await value in group where value >= 0 { count += 1 }
            return count
        }
        XCTAssertEqual(finished, callers)
        XCTAssertEqual(timedOut.value, 0, "A job waited out its time: the task that lets them go never ran")
    }

    /// No more than `width` jobs run at once, however many callers wait.
    func testRunsAtMostWidthJobsAtOnce() async {
        let running = Counter()
        let most = Counter()
        await withTaskGroup(of: Void.self) { (group: inout TaskGroup<Void>) in
            for _ in 0..<12 {
                group.addTask {
                    await VisionLane.run { () -> Void in
                        let now: Int = running.add()
                        most.raise(to: now)
                        usleep(20_000)
                        running.remove()
                    }
                }
            }
        }
        XCTAssertEqual(VisionLane.width, 2)
        XCTAssertLessThanOrEqual(most.value, VisionLane.width)
        XCTAssertGreaterThanOrEqual(most.value, 1)
    }

    func testReturnsTheJobsResult() async {
        let value: String = await VisionLane.run { () -> String in "scored" }
        XCTAssertEqual(value, "scored")
    }
}

/// A count any thread can change.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    @discardableResult
    func add() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }

    func remove() {
        lock.lock()
        count -= 1
        lock.unlock()
    }

    func raise(to candidate: Int) {
        lock.lock()
        count = max(count, candidate)
        lock.unlock()
    }
}
