import Foundation

/// Where Vision's synchronous requests run: two at a time, on threads of
/// their own, never on Swift concurrency's shared threads.
///
/// `VNImageRequestHandler.perform` hands its work to Vision's own queues and
/// waits for it. Called in a task, that wait holds one of Swift
/// concurrency's threads, and there are only as many of those as the device
/// has cores. Once every one of them waits on Vision this way, Vision's work
/// never gets to run and nothing finishes. On a three-core Mac in the cloud
/// the chapter judge's scene classifier and two cover passes' aesthetics
/// scores held all three threads; from then on no task in the app went on,
/// while the main thread sat idle (12-07, UI-test run 47770490110).
///
/// Swift's rule is never to block a task's thread on work that is not
/// already running. The Swift forums thread "Cooperative pool deadlock when
/// calling into an opaque subsystem" shows Vision's `perform` in a task group
/// hanging the same way, and settles on a queue of limited width that the
/// task waits for through a continuation, as here.
///
/// Two at a time keeps two scans going side by side, and keeps Vision from
/// starving itself: Apple's developer forums (thread 784672) report Vision
/// requests stalling with more than two at once, which Apple put down to the
/// Neural Engine.
public enum VisionLane {
    /// Requests that run at once.
    public static let width = 2

    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "Moments.VisionLane"
        queue.maxConcurrentOperationCount = VisionLane.width
        queue.qualityOfService = .utility
        return queue
    }()

    /// Runs `work` on the lane and returns its result. The calling task
    /// waits without holding a thread. `work` is not stopped when the task
    /// is cancelled: check before and after.
    public static func run<Value>(_ work: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { (continuation: CheckedContinuation<Value, Never>) in
            queue.addOperation {
                continuation.resume(returning: work())
            }
        }
    }
}
