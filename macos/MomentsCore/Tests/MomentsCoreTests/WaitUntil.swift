import XCTest

// The Mac test target compiles this same source via project.yml.
extension XCTestCase {
    struct WaitedTooLong: Error {}

    /// Waits for a state that comes by itself. A test must never wait without
    /// a limit: this fails with a message and ends the test. It looks again at
    /// every turn of the main actor, so that it sees what a quick click would.
    @MainActor
    func wait(
        until what: String, seconds: Double = 10, file: StaticString = #filePath, line: UInt = #line, _ holds: () -> Bool
    ) async throws {
        let limit = ContinuousClock.now + .seconds(seconds)
        while !holds() {
            guard ContinuousClock.now < limit else {
                XCTFail("Waited \(seconds) s in vain until \(what)", file: file, line: line)
                throw WaitedTooLong()
            }
            await Task.yield()
        }
    }
}
