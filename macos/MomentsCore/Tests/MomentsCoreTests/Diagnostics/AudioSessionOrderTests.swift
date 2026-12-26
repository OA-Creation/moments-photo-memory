import XCTest
@testable import MomentsCore

final class AudioSessionOrderTests: XCTestCase {
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var steps: [Int] = []
        var all: [Int] { lock.withLock { steps } }
        func add(_ step: Int) { lock.withLock { steps.append(step) } }
    }

    func testChangesRunInOrderAndTheCallerWaitsOnlyWhenItAsks() {
        let order = AudioSessionOrder()
        let gate = DispatchSemaphore(value: 0)
        let log = Log()
        order.enqueue {
            gate.wait()
            log.add(1)
        }
        order.enqueue { log.add(2) }
        XCTAssertEqual(log.all, [], "Asking for a change must not wait for it")

        gate.signal()
        order.waitForEarlier()
        XCTAssertEqual(log.all, [1, 2])
    }
}
