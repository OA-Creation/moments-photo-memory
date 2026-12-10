import Foundation
import MomentsCore
import Observation

/// What the app's throttle (`AIThrottle.shared`) says of the services it
/// asks, for the chapters page's small line while the service makes every
/// question wait (the 12-06 throttling plan): until when, and whether it
/// refused even one question at a time.
@MainActor
@Observable
final class AIThrottleWatch {
    static let shared = AIThrottleWatch()

    private(set) var statuses: [String: AIThrottleStatus] = [:]
    /// The order the throttle told them in, so a late word never overwrites
    /// a newer one.
    @ObservationIgnored private var heard: [String: Int] = [:]

    private init() {
        let count = Count()
        Task {
            await AIThrottle.shared.observe { (service: String, status: AIThrottleStatus) in
                let order = count.next()
                Task { @MainActor in
                    AIThrottleWatch.shared.hear(service, status, order: order)
                }
            }
        }
    }

    /// The longest wait a service makes every question wait, if any, and
    /// whether that service refused even one at a time.
    var wait: (until: Date, refusedAtOneLane: Bool)? {
        statuses.values
            .compactMap { (status: AIThrottleStatus) -> (until: Date, refusedAtOneLane: Bool)? in
                status.waitingUntil.map { (until: $0, refusedAtOneLane: status.refusedAtOneLane) }
            }
            .max { (a: (until: Date, refusedAtOneLane: Bool), b: (until: Date, refusedAtOneLane: Bool)) -> Bool in a.until < b.until }
    }

    private func hear(_ service: String, _ status: AIThrottleStatus, order: Int) {
        guard order > (heard[service] ?? 0) else { return }
        heard[service] = order
        statuses[service] = status
    }

    /// Numbers the throttle's words as it says them, on its own actor.
    private final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        func next() -> Int {
            lock.lock()
            defer { lock.unlock() }
            value += 1
            return value
        }
    }
}
