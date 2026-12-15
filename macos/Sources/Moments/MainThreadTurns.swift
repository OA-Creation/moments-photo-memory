#if os(macOS)
import AppKit
#else
import UIKit
#endif
import MomentsCore
import QuartzCore

/// The one budget every background job on the main thread shares
/// (`TurnBudget`): the library store's slices, the photo facts, the search
/// index and the chapters' inputs ask it before each unit of work, so
/// together they never hold one pass of the run loop longer than the budget,
/// and less while the person is clicking, scrolling or typing.
///
/// A pass starts when the run loop wakes (an observer notes the time). Once
/// it has used its budget, `waitForBudget()` lets the run loop finish the
/// pass, draw and answer input, and returns in a later pass. Before `start()`
/// (unit tests, the unit-test host) it only yields, as the jobs did before.
@MainActor
enum MainThreadTurns {
    static let rule = TurnBudget()
    private static var passStart: CFTimeInterval = CACurrentMediaTime()
    private static var lastInput: CFTimeInterval?
    private static var observer: CFRunLoopObserver?
    private static var inputMonitor: Any?

    /// Call once, when the app's window is about to show.
    static func start() {
        guard observer == nil else { return }
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue, true, 0) { _, _ in
            let now: CFTimeInterval = CACurrentMediaTime()
            // A menu, a drag or a live resize runs its own tracking loop,
            // whose events the monitor below never sees: the person is
            // active as long as it runs. iOS has no such monitor (yet), so
            // there only a touch that scrolls or drags counts as input.
            let tracking: Bool = CFRunLoopCopyCurrentMode(CFRunLoopGetMain()).map { (mode: CFRunLoopMode) -> Bool in
                mode.rawValue as String == trackingMode
            } ?? false
            MainActor.assumeIsolated {
                MainThreadTurns.passStart = now
                if tracking { MainThreadTurns.lastInput = now }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
        #if os(macOS)
        let input: NSEvent.EventTypeMask = [
            .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown,
            .leftMouseDragged, .rightMouseDragged, .scrollWheel,
            .magnify, .swipe, .rotate, .smartMagnify
        ]
        inputMonitor = NSEvent.addLocalMonitorForEvents(matching: input) { (event: NSEvent) -> NSEvent? in
            let now: CFTimeInterval = CACurrentMediaTime()
            MainActor.assumeIsolated { MainThreadTurns.lastInput = now }
            return event
        }
        #endif
    }

    /// The run loop mode of a menu, a drag or a live resize on macOS, and of
    /// a touch that scrolls or drags on iOS.
    #if os(macOS)
    private nonisolated static let trackingMode: String = RunLoop.Mode.eventTracking.rawValue
    #else
    private nonisolated static let trackingMode: String = RunLoop.Mode.tracking.rawValue
    #endif

    /// Whether `start()` has installed the main run loop observer.
    static var isRunning: Bool { observer != nil }

    /// Seconds since the person last clicked, scrolled, dragged or typed in
    /// Moments; `nil` before any input, and before `start()`.
    static var secondsSinceInput: Double? {
        guard let lastInput else { return nil }
        let now: CFTimeInterval = CACurrentMediaTime()
        return now - lastInput
    }

    /// Seconds of budget the current pass has left (0 when it is used up).
    /// Before `start()` the whole budget, as there is no pass to measure.
    static var remaining: Double {
        guard observer != nil else { return rule.budget }
        let now: CFTimeInterval = CACurrentMediaTime()
        let limit: Double = rule.limit(now: now, lastInput: lastInput)
        return max(0, limit - (now - passStart))
    }

    /// Whether the current pass has used its budget; cheap enough to ask
    /// before every row. Never before `start()` (unit tests).
    static var mustWait: Bool {
        guard observer != nil else { return false }
        return rule.mustWait(now: CACurrentMediaTime(), passStart: passStart, lastInput: lastInput)
    }

    /// Returns at once while the pass has budget left; otherwise waits for a
    /// later pass. Returns the seconds of budget left for the caller's next
    /// unit of work.
    @discardableResult
    static func waitForBudget() async -> Double {
        guard observer != nil else {
            await Task.yield()
            return rule.budget
        }
        var waits = 0
        // A 1 ms sleep ends the pass: the run loop commits the frame, sleeps,
        // and wakes for the timer, which starts a new pass. The cap keeps a
        // job moving if no wake is ever seen.
        while mustWait, waits < 50 {
            try? await Task.sleep(for: .milliseconds(1))
            waits += 1
        }
        return max(remaining, rule.interactiveBudget / 2)
    }
}
