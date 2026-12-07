import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import MomentsCore

/// A clock that moves only when the throttle waits.
private final class StillTime: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) { current = start }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func sleep(_ seconds: TimeInterval) async throws {
        pass(seconds)
        await Task.yield()
        try Task.checkCancellation()
    }

    private func pass(_ seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(max(0, seconds))
        lock.unlock()
    }
}

/// What a stand-in service was sent, and how many questions it had at once.
private final class Service: @unchecked Sendable {
    private let lock = NSLock()
    private var questions: [String] = []
    private var outNow = 0
    private var mostOut = 0

    var sent: [String] { lock.lock(); defer { lock.unlock() }; return questions }
    var out: Int { lock.lock(); defer { lock.unlock() }; return outNow }
    var most: Int { lock.lock(); defer { lock.unlock() }; return mostOut }

    func arrive(_ question: String) {
        lock.lock()
        questions.append(question)
        outNow += 1
        mostOut = max(mostOut, outNow)
        lock.unlock()
    }

    func leave() {
        lock.lock()
        outNow -= 1
        lock.unlock()
    }
}

/// Holds the stand-in service's answers until the test lets them go.
private actor Hold {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func pass() async {
        if isOpen { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in waiters.append(continuation) }
    }

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}

/// What the batch told its caller, kept on an actor of its own as the
/// chapters page keeps it on the main actor.
private actor Desk {
    private(set) var prepared: [Int] = []
    private(set) var mostPreparing = 0
    private(set) var mostAhead = 0
    private(set) var answers: [Int: String] = [:]
    private(set) var failures: [Int: AIFailure.Kind] = [:]
    private(set) var order: [Int] = []
    private(set) var notAsked: [Int: String?] = [:]
    private(set) var stops = 0
    private var preparing = 0

    var handled: Int { answers.count + failures.count }

    func prepare(_ index: Int, leavingOut: Set<Int>) async -> String? {
        preparing += 1
        mostPreparing = max(mostPreparing, preparing)
        prepared.append(index)
        mostAhead = max(mostAhead, prepared.count - handled - notAsked.count)
        // Looking at the photos takes a moment: answers come in meanwhile.
        await Task.yield()
        preparing -= 1
        return leavingOut.contains(index) ? nil : "chapter \(index)"
    }

    func run(
        count: Int,
        oneAtATime: Bool = false,
        leavingOut: Set<Int> = [],
        ask: @escaping @Sendable (String) async throws -> String
    ) async {
        await AIBatch.run(
            count: count,
            oneAtATime: oneAtATime,
            prepare: { index in await self.prepare(index, leavingOut: leavingOut) },
            ask: ask,
            answered: { (index: Int, question: String, result: Result<String, any Error>) -> AIBatch.Next in
                XCTAssertEqual(question, "chapter \(index)")
                XCTAssertNil(self.answers[index], "answered once")
                XCTAssertNil(self.failures[index], "answered once")
                XCTAssertNil(self.notAsked[index] ?? nil, "answered or not asked, never both")
                self.order.append(index)
                switch result {
                case .success(let answer):
                    self.answers[index] = answer
                    return .goOn
                case .failure(let error):
                    self.failures[index] = (error as? AIFailure)?.kind ?? .other
                    // Trouble with the setup: ask nothing more.
                    self.stops += 1
                    return .stop
                }
            },
            notAsked: { (index: Int, question: String?) in
                XCTAssertFalse(self.notAsked.keys.contains(index), "called off once")
                XCTAssertNil(self.answers[index])
                self.notAsked[index] = question
            }
        )
    }
}

/// Many questions at once through the throttle: made ready in turn, asked
/// as they are ready, answers handled in turn (the 12-06 throttling plan).
final class AIBatchTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let endpoint = AIEndpoint(style: .openAICompatible, url: URL(string: "https://ai.example.test/v1/chat/completions")!, apiKey: "test-key-1", model: "test-model")

    /// A throttle whose service has answered once, so its lanes are open.
    private func provenThrottle() async throws -> AIThrottle {
        let time = StillTime(start)
        let throttle = AIThrottle(now: { time.now }, sleep: { seconds in try await time.sleep(seconds) }, random: { 0.5 })
        _ = try await throttle.ask(endpoint, .background) { "proven" }
        return throttle
    }

    /// Waits, in real time, until `condition` holds (at most 10 seconds).
    private func eventually(_ what: String, _ condition: @escaping () async -> Bool) async {
        for _ in 0..<2_000 {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("never: \(what)")
    }

    func testTwoHundredQuestionsGoAsTheThrottleLetsThemAndEachAnswerIsHandledOnce() async throws {
        let throttle = try await provenThrottle()
        let endpoint = endpoint
        let service = Service()
        let hold = Hold()
        let desk = Desk()
        let run = Task {
            await desk.run(count: 200) { question in
                try await throttle.ask(endpoint, .background) {
                    service.arrive(question)
                    await hold.pass()
                    service.leave()
                    return "kind of \(question)"
                }
            }
        }
        // Eighteen out, and made ready ahead no further than a service's most lanes.
        await eventually("eighteen out, sixty-four made ready") {
            let prepared = await desk.prepared.count
            return service.out == 18 && prepared == AIBatch.mostAhead
        }
        let line = await throttle.lanes(of: endpoint)?.line.count
        XCTAssertEqual(line, AIBatch.mostAhead - 18)
        await hold.open()
        await run.value
        let answers = await desk.answers
        XCTAssertEqual(answers.count, 200)
        for index in 0..<200 {
            XCTAssertEqual(answers[index], "kind of chapter \(index)", "each its own answer")
        }
        let prepared = await desk.prepared
        XCTAssertEqual(prepared, Array(0..<200), "made ready in order")
        let mostPreparing = await desk.mostPreparing
        XCTAssertEqual(mostPreparing, 1, "one made ready at a time")
        let notAsked = await desk.notAsked
        XCTAssertTrue(notAsked.isEmpty)
        XCTAssertEqual(service.sent.count, 200)
        XCTAssertEqual(Set(service.sent).count, 200, "each asked once")
        XCTAssertEqual(service.most, 18)
        let lanes = await throttle.lanes(of: endpoint)
        XCTAssertEqual(lanes?.background, 0)
    }

    func testStoppingCallsOffWhatWasNotSentAndHandlesWhatWas() async throws {
        let throttle = try await provenThrottle()
        let endpoint = endpoint
        let service = Service()
        let hold = Hold()
        let desk = Desk()
        let run = Task {
            await desk.run(count: 100) { question in
                try await throttle.ask(endpoint, .background) {
                    service.arrive(question)
                    defer { service.leave() }
                    // The key stopped working: this one hears it at once.
                    if question == "chapter 3" {
                        throw AIFailure.http(status: 401, body: Data(#"{"error":{"message":"Incorrect API key provided"}}"#.utf8))
                    }
                    await hold.pass()
                    return "kind of \(question)"
                }
            }
        }
        // Everything not sent is called off while what was sent still waits.
        await eventually("everything not sent called off") {
            let notAsked = await desk.notAsked.count
            return notAsked + service.sent.count == 100
        }
        await hold.open()
        await run.value
        let stops = await desk.stops
        XCTAssertEqual(stops, 1)
        let failures = await desk.failures
        XCTAssertEqual(failures, [3: .badKey])
        let answers = await desk.answers
        let notAsked = await desk.notAsked
        let sent = Set(service.sent)
        XCTAssertTrue(sent.contains("chapter 3"))
        XCTAssertEqual(answers.count + failures.count, sent.count, "what was sent is handled")
        for index in answers.keys {
            XCTAssertTrue(sent.contains("chapter \(index)"))
        }
        for index in notAsked.keys {
            XCTAssertFalse(sent.contains("chapter \(index)"), "what was called off never went")
        }
        XCTAssertEqual(answers.count + failures.count + notAsked.count, 100, "every chapter is told of once")
        // Those made ready come back with their question; the rest without.
        let prepared = await desk.prepared
        for (index, question) in notAsked {
            XCTAssertEqual(question, prepared.contains(index) ? "chapter \(index)" : nil)
        }
        XCTAssertGreaterThanOrEqual(notAsked.values.filter { $0 == nil }.count, 100 - AIBatch.mostAhead - 1, "made ready no further ahead than the lanes")
        let lanes = await throttle.lanes(of: endpoint)
        XCTAssertEqual(lanes?.background, 0)
        XCTAssertEqual(lanes?.line, [])
    }

    func testOneAtATimeAsksTheNextOnceTheLastIsAnsweredAndLooksOneAhead() async {
        let service = Service()
        let desk = Desk()
        await desk.run(count: 20, oneAtATime: true) { question in
            service.arrive(question)
            for _ in 0..<3 { await Task.yield() }
            service.leave()
            return "kind of \(question)"
        }
        XCTAssertEqual(service.most, 1)
        let order = await desk.order
        XCTAssertEqual(order, Array(0..<20), "answered in order")
        let mostAhead = await desk.mostAhead
        XCTAssertLessThanOrEqual(mostAhead, 2, "the next made ready while the last is asked")
    }

    func testOneAtATimeStopsWithTheNextMadeReadyCalledOff() async {
        let service = Service()
        let desk = Desk()
        await desk.run(count: 10, oneAtATime: true) { question in
            service.arrive(question)
            defer { service.leave() }
            if question == "chapter 2" { throw AIFailure(.noBalance, status: 402) }
            return "kind of \(question)"
        }
        XCTAssertEqual(service.sent, ["chapter 0", "chapter 1", "chapter 2"])
        let notAsked = await desk.notAsked
        XCTAssertEqual(Set(notAsked.keys), Set(3..<10))
        let failures = await desk.failures
        XCTAssertEqual(failures, [2: .noBalance])
    }

    func testChaptersLeftOutAreNeitherAskedNorCalledOff() async throws {
        let throttle = try await provenThrottle()
        let endpoint = endpoint
        let service = Service()
        let desk = Desk()
        await desk.run(count: 20, leavingOut: Set(stride(from: 0, to: 20, by: 2))) { question in
            try await throttle.ask(endpoint, .background) {
                    service.arrive(question)
                service.leave()
                return "kind of \(question)"
            }
        }
        let answers = await desk.answers
        XCTAssertEqual(Set(answers.keys), Set(stride(from: 1, to: 20, by: 2)))
        let notAsked = await desk.notAsked
        XCTAssertTrue(notAsked.isEmpty)
        XCTAssertEqual(service.sent.count, 10)
    }

    func testACancelledBatchSendsNothingMoreAndSaysNothingMore() async throws {
        let throttle = try await provenThrottle()
        let endpoint = endpoint
        let service = Service()
        let hold = Hold()
        let desk = Desk()
        let run = Task {
            await desk.run(count: 100) { question in
                try await throttle.ask(endpoint, .background) {
                    service.arrive(question)
                    await hold.pass()
                    service.leave()
                    return "kind of \(question)"
                }
            }
        }
        await eventually("eighteen out") { service.out == 18 }
        run.cancel()
        await eventually("the line empty") { await throttle.lanes(of: endpoint)?.line.isEmpty == true }
        await hold.open()
        await run.value
        XCTAssertEqual(service.sent.count, 18, "nothing more was sent")
        let handled = await desk.handled
        let notAsked = await desk.notAsked
        XCTAssertEqual(handled, 0, "nothing more is said")
        XCTAssertTrue(notAsked.isEmpty)
        let lanes = await throttle.lanes(of: endpoint)
        XCTAssertEqual(lanes?.background, 0)
    }

    func testNoChaptersNothingHappens() async {
        let desk = Desk()
        await desk.run(count: 0) { _ in
            XCTFail("nothing to ask")
            return ""
        }
        let prepared = await desk.prepared
        XCTAssertTrue(prepared.isEmpty)
    }
}
