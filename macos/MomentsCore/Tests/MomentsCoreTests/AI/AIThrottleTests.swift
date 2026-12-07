import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import MomentsCore

/// A clock that the throttle's waits move on, and what it was asked to wait.
private final class FakeTime: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    private var asked: [TimeInterval] = []

    init(_ start: Date) { current = start }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    var waits: [TimeInterval] {
        lock.lock()
        defer { lock.unlock() }
        return asked
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }

    func sleep(_ seconds: TimeInterval) async throws {
        pass(seconds)
        await Task.yield()
        try Task.checkCancellation()
    }

    private func pass(_ seconds: TimeInterval) {
        lock.lock()
        asked.append(seconds)
        current = current.addingTimeInterval(max(0, seconds))
        lock.unlock()
    }
}

/// What a stand-in service was sent, and how many requests it had at once.
private final class Tally: @unchecked Sendable {
    private let lock = NSLock()
    private var sentCount = 0
    private var outNow = 0
    private var mostOut = 0

    var sent: Int { lock.lock(); defer { lock.unlock() }; return sentCount }
    var out: Int { lock.lock(); defer { lock.unlock() }; return outNow }
    var most: Int { lock.lock(); defer { lock.unlock() }; return mostOut }

    /// A request arrives: its number, counting from 1.
    @discardableResult
    func arrive() -> Int {
        lock.lock()
        defer { lock.unlock() }
        sentCount += 1
        outNow += 1
        mostOut = max(mostOut, outNow)
        return sentCount
    }

    func leave() {
        lock.lock()
        outNow -= 1
        lock.unlock()
    }
}

/// Holds the stand-in service's answers until the test lets them go.
private actor Gate {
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

/// Lanes kept between launches, in memory.
private final class KeptLanes: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: (lanes: Int, at: Date)] = [:]

    var all: [String: (lanes: Int, at: Date)] { lock.lock(); defer { lock.unlock() }; return entries }

    var memory: AIThrottle.Memory {
        AIThrottle.Memory(
            load: { [unowned self] service in self.lock.lock(); defer { self.lock.unlock() }; return self.entries[service] },
            save: { [unowned self] service, lanes, at in self.lock.lock(); self.entries[service] = (lanes, at); self.lock.unlock() },
            forgetAll: { [unowned self] in self.lock.lock(); self.entries = [:]; self.lock.unlock() }
        )
    }
}

/// The throttle's wake-ups, which come only when the test lets them; a
/// short wait (the spread after a pause) passes at once on the fake clock.
private final class WakeUps: @unchecked Sendable {
    private let lock = NSLock()
    private let time: FakeTime
    private var held: [(seconds: TimeInterval, wake: CheckedContinuation<Void, Never>)] = []

    init(_ time: FakeTime) { self.time = time }

    /// The wake-ups set, in seconds from when each was set.
    var waiting: [TimeInterval] { lock.lock(); defer { lock.unlock() }; return held.map(\.seconds) }

    func sleep(_ seconds: TimeInterval) async throws {
        guard seconds >= 1 else { return try await time.sleep(seconds) }
        await withCheckedContinuation { (wake: CheckedContinuation<Void, Never>) in
            lock.lock()
            held.append((seconds, wake))
            lock.unlock()
        }
    }

    /// Lets go the wake-up set `seconds` ahead; false when there is none.
    @discardableResult
    func wake(_ seconds: TimeInterval) -> Bool {
        lock.lock()
        guard let index = held.firstIndex(where: { abs($0.seconds - seconds) < 0.01 }) else {
            lock.unlock()
            return false
        }
        let wake = held.remove(at: index).wake
        lock.unlock()
        wake.resume()
        return true
    }

    func wakeAll() {
        lock.lock()
        let all = held
        held = []
        lock.unlock()
        for entry in all { entry.wake.resume() }
    }
}

private struct NotWanted: Error {}

/// The throttle between the app's AI requests and a service, with a stand-in
/// service, clock and chance (the 12-06 plan the owner chose).
final class AIThrottleTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let endpoint = AIEndpoint(style: .openAICompatible, url: URL(string: "https://ai.example.test/v1/chat/completions")!, apiKey: "test-key-1", model: "test-model")

    private func throttle(_ time: FakeTime, memory: AIThrottle.Memory? = nil) -> AIThrottle {
        AIThrottle(memory: memory, now: { time.now }, sleep: { seconds in try await time.sleep(seconds) }, random: { 0.5 })
    }

    /// Waits, in real time, until `condition` holds (at most 10 seconds).
    private func eventually(_ what: String, _ condition: @escaping () async -> Bool) async {
        for _ in 0..<2_000 {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("never: \(what)")
    }

    /// The service answers once, so its lanes are open.
    private func prove(_ throttle: AIThrottle) async throws {
        let answer = try await throttle.ask(endpoint, .background) { "proven" }
        XCTAssertEqual(answer, "proven")
    }

    private func limited(_ headers: [String: String] = [:]) -> AIFailure {
        AIFailure.http(status: 429, headers: headers, body: Data(#"{"error":{"message":"Too fast","code":"rate_limit_exceeded"}}"#.utf8))
    }

    func testBackgroundWorkHasEighteenOutAtMostAndAPersonNeverWaits() async throws {
        let time = FakeTime(start)
        let throttle = throttle(time)
        try await prove(throttle)
        let endpoint = endpoint
        let tally = Tally()
        let gate = Gate()
        let answers = try await withThrowingTaskGroup(of: String.self) { group -> [String] in
            for number in 0..<200 {
                group.addTask {
                    try await throttle.ask(endpoint, .background) {
                        tally.arrive()
                        await gate.pass()
                        tally.leave()
                        return "answer \(number)"
                    }
                }
            }
            await eventually("eighteen out and the rest in line") {
                let line = await throttle.lanes(of: endpoint)?.line.count
                return tally.out == 18 && line == 182
            }
            // A person's request goes at once, the line full or not.
            let now = try await throttle.ask(endpoint, .person) { "for the person" }
            XCTAssertEqual(now, "for the person")
            XCTAssertEqual(tally.sent, 18)
            await gate.open()
            var all: [String] = []
            for try await answer in group { all.append(answer) }
            return all
        }
        XCTAssertEqual(Set(answers), Set((0..<200).map { "answer \($0)" }), "each request its own answer, once")
        XCTAssertEqual(tally.sent, 200)
        XCTAssertEqual(tally.most, 18)
        let lanes = await throttle.lanes(of: endpoint)
        XCTAssertEqual(lanes?.background, 0)
        XCTAssertEqual(lanes?.line, [])
    }

    func testAWrongKeyCostsOneRequestAtATimeAndANewOneIsTriedAloneFirst() async throws {
        let time = FakeTime(start)
        let throttle = throttle(time)
        let wrong = endpoint
        let tally = Tally()
        let refusals = await withTaskGroup(of: AIFailure.Kind?.self) { group -> [AIFailure.Kind?] in
            for _ in 0..<30 {
                group.addTask {
                    do {
                        _ = try await throttle.ask(wrong, .background) {
                            tally.arrive()
                            defer { tally.leave() }
                            await Task.yield()
                            throw AIFailure.http(status: 401, body: Data(#"{"error":{"message":"Incorrect API key provided"}}"#.utf8))
                        }
                        return nil
                    } catch {
                        return (error as? AIFailure)?.kind
                    }
                }
            }
            var all: [AIFailure.Kind?] = []
            for await kind in group { all.append(kind) }
            return all
        }
        XCTAssertEqual(refusals, Array(repeating: .badKey, count: 30), "each caller hears it; stopping is the caller's")
        XCTAssertEqual(tally.most, 1, "never more than one out with a key that never worked")
        // A new key: tried alone, then the lanes open.
        var right = endpoint
        right.apiKey = "test-key-2"
        let fixed = right
        let first = Gate()
        let rest = Gate()
        let after = Tally()
        let answers = try await withThrowingTaskGroup(of: String.self) { group -> [String] in
            for number in 0..<30 {
                group.addTask {
                    try await throttle.ask(fixed, .background) {
                        let arrival = after.arrive()
                        await (arrival == 1 ? first : rest).pass()
                        after.leave()
                        return "answer \(number)"
                    }
                }
            }
            await eventually("one out, the rest in line") {
                let line = await throttle.lanes(of: fixed)?.line.count
                return after.out == 1 && line == 29
            }
            await first.open()
            await eventually("eighteen out once it answered") { after.out == 18 }
            await rest.open()
            var all: [String] = []
            for try await answer in group { all.append(answer) }
            return all
        }
        XCTAssertEqual(answers.count, 30)
        XCTAssertEqual(after.most, 18)
    }

    func testASlowDownIsWaitedOutAndTheRequestGoesAgainAsItWas() async throws {
        let time = FakeTime(start)
        let throttle = throttle(time)
        let tally = Tally()
        let refusal = limited(["Retry-After": "20"])
        let answer = try await throttle.ask(endpoint, .background) {
            if tally.arrive() == 1 { throw refusal }
            return "kind"
        }
        XCTAssertEqual(answer, "kind")
        XCTAssertEqual(tally.sent, 2, "sent again, not failed")
        // The pause the service asked for (and a moment), then a part of a fifth of it.
        XCTAssertEqual(time.waits.count, 2)
        XCTAssertEqual(time.waits.first ?? 0, 20.05, accuracy: 0.001)
        XCTAssertEqual(time.waits.last ?? 0, 2, accuracy: 0.001)
        let lanes = await throttle.lanes(of: endpoint)
        XCTAssertEqual(lanes?.lanes, 10, "half the lanes")
    }

    func testWithNoWaitNamedItIsTenSecondsAndDoubles() async throws {
        let time = FakeTime(start)
        let throttle = throttle(time)
        let tally = Tally()
        let refusal = limited()
        let answer = try await throttle.ask(endpoint, .background) {
            if tally.arrive() <= 3 { throw refusal }
            return "kind"
        }
        XCTAssertEqual(answer, "kind")
        let pauses = time.waits.filter { $0 >= 10 }
        XCTAssertEqual(pauses.count, 3)
        for (pause, expected) in zip(pauses, [10.05, 20.05, 40.05]) {
            XCTAssertEqual(pause, expected, accuracy: 0.001)
        }
        let lanes = await throttle.lanes(of: endpoint)
        XCTAssertEqual(lanes?.lanes, 2, "20, 10, 5, 2")
    }

    func testTroubleAtTheServicesEndIsTriedThreeMoreTimesThenTheCallerHears() async throws {
        let time = FakeTime(start)
        let throttle = throttle(time)
        let tally = Tally()
        let trouble = AIFailure.http(status: 500, body: Data())
        do {
            _ = try await throttle.ask(endpoint, .background) {
                tally.arrive()
                throw trouble
            }
            XCTFail("the caller hears of it in the end")
        } catch let failure as AIFailure {
            XCTAssertEqual(failure.kind, .serverError)
        }
        XCTAssertEqual(tally.sent, 4)
        XCTAssertEqual(time.waits, [2.25, 4.5, 9], "2, 4 and 8 seconds and an eighth more")
        let lanes = await throttle.lanes(of: endpoint)
        XCTAssertEqual(lanes?.lanes, 20, "the service's trouble is no word on the pace")
        XCTAssertEqual(lanes?.background, 0)
        // Twice in trouble, then an answer.
        let again = Tally()
        let answer = try await throttle.ask(endpoint, .background) {
            if again.arrive() <= 2 { throw AIFailure(.timedOut) }
            return "kind"
        }
        XCTAssertEqual(answer, "kind")
        XCTAssertEqual(again.sent, 3)
    }

    func testWhatOnlyThePersonCanPutRightComesStraightBack() async throws {
        let time = FakeTime(start)
        let throttle = throttle(time)
        let tally = Tally()
        for failure in [AIFailure.http(status: 401, body: Data()), AIFailure.http(status: 402, body: Data()), AIFailure(.refused), AIFailure(.offline)] {
            do {
                _ = try await throttle.ask(endpoint, .background) {
                    tally.arrive()
                    throw failure
                }
                XCTFail("\(failure.kind) goes back to the caller")
            } catch let thrown as AIFailure {
                XCTAssertEqual(thrown.kind, failure.kind)
            }
        }
        XCTAssertEqual(tally.sent, 4, "each sent once")
        XCTAssertEqual(time.waits, [])
        let lanes = await throttle.lanes(of: endpoint)
        XCTAssertEqual(lanes?.lanes, 20)
    }

    func testAWaitLongerThanAQuarterOfAnHourIsLeftForLater() async throws {
        let time = FakeTime(start)
        let throttle = throttle(time)
        let tally = Tally()
        let refusal = limited(["Retry-After": "3600"])
        do {
            _ = try await throttle.ask(endpoint, .background) {
                tally.arrive()
                throw refusal
            }
            XCTFail("an hour is not waited for")
        } catch let failure as AIFailure {
            XCTAssertEqual(failure.retryAfter, 3600)
        }
        // While that pause lasts, background requests meet it at once.
        do {
            _ = try await throttle.ask(endpoint, .background) {
                tally.arrive()
                return "kind"
            }
            XCTFail("the service asked for an hour")
        } catch let failure as AIFailure {
            XCTAssertEqual(failure.kind, .rateLimited)
        }
        XCTAssertEqual(tally.sent, 1)
        // A person's request still goes.
        let now = try await throttle.ask(endpoint, .person) { tally.arrive(); return "for the person" }
        XCTAssertEqual(now, "for the person")
        // Once the pause is over, background work goes again.
        time.advance(3601)
        let later = try await throttle.ask(endpoint, .background) { tally.arrive(); return "kind" }
        XCTAssertEqual(later, "kind")
    }

    func testAPersonsRequestNeverWaitsAndIsNeverSentAgain() async throws {
        let time = FakeTime(start)
        let throttle = throttle(time)
        let tally = Tally()
        let refusal = limited(["Retry-After": "30"])
        do {
            _ = try await throttle.ask(endpoint, .person) {
                tally.arrive()
                throw refusal
            }
            XCTFail("the person hears of it at once")
        } catch let failure as AIFailure {
            XCTAssertEqual(failure.kind, .rateLimited)
        }
        XCTAssertEqual(tally.sent, 1)
        XCTAssertEqual(time.waits, [])
        let lanes = await throttle.lanes(of: endpoint)
        XCTAssertEqual(lanes?.lanes, 10, "what the service said counts for everyone")
        XCTAssertEqual(lanes?.pausedUntil, start.addingTimeInterval(30))
        // Paused for background work, not for a person.
        let now = try await throttle.ask(endpoint, .person) { tally.arrive(); return "for the person" }
        XCTAssertEqual(now, "for the person")
        XCTAssertEqual(time.waits, [])
    }

    func testCancelledWorkSendsNothingMoreAndNothingIsAnsweredTwice() async throws {
        let time = FakeTime(start)
        let throttle = throttle(time)
        try await prove(throttle)
        let endpoint = endpoint
        let tally = Tally()
        let gate = Gate()
        let outcomes = await withTaskGroup(of: Result<String, Error>.self) { group -> [Result<String, Error>] in
            for number in 0..<50 {
                group.addTask {
                    do {
                        return .success(try await throttle.ask(endpoint, .background) {
                            tally.arrive()
                            await gate.pass()
                            tally.leave()
                            return "answer \(number)"
                        })
                    } catch {
                        return .failure(error)
                    }
                }
            }
            await eventually("eighteen out") {
                let line = await throttle.lanes(of: endpoint)?.line.count
                return tally.out == 18 && line == 32
            }
            group.cancelAll()
            await eventually("the line empty") { await throttle.lanes(of: endpoint)?.line.isEmpty == true }
            await gate.open()
            var all: [Result<String, Error>] = []
            for await outcome in group { all.append(outcome) }
            return all
        }
        let answered = outcomes.compactMap { try? $0.get() }
        XCTAssertEqual(answered.count, 18, "what was out comes back")
        XCTAssertEqual(Set(answered).count, 18)
        XCTAssertEqual(outcomes.filter { if case .failure(let error) = $0 { return error is CancellationError } else { return false } }.count, 32)
        XCTAssertEqual(tally.sent, 18, "nothing more was sent")
        let lanes = await throttle.lanes(of: endpoint)
        XCTAssertEqual(lanes?.background, 0)
    }

    func testARequestItsCallerNoLongerWantsGivesItsLaneBack() async throws {
        let time = FakeTime(start)
        let throttle = throttle(time)
        do {
            _ = try await throttle.ask(endpoint, .background) { throw NotWanted() }
            XCTFail("the caller's own error comes back")
        } catch is NotWanted {}
        let lanes = await throttle.lanes(of: endpoint)
        XCTAssertEqual(lanes?.background, 0)
        XCTAssertEqual(lanes?.lanes, 20)
        let answer = try await throttle.ask(endpoint, .background) { "kind" }
        XCTAssertEqual(answer, "kind")
    }

    func testLanesLearnedAreKeptForADayAndANewSetupStartsOver() async throws {
        let kept = KeptLanes()
        let id = AIThrottle.service(of: endpoint)
        let first = FakeTime(start)
        let throttle = throttle(first, memory: kept.memory)
        let tally = Tally()
        let refusal = limited(["Retry-After": "1"])
        _ = try await throttle.ask(endpoint, .background) {
            if tally.arrive() == 1 { throw refusal }
            return "kind"
        }
        XCTAssertEqual(kept.all[id]?.lanes, 10)
        XCTAssertFalse(id.contains("test-key-1"), "the key is never kept")
        // The next launch, an hour later: from what was learned.
        let hourLater = FakeTime(start.addingTimeInterval(3600))
        let next = self.throttle(hourLater, memory: kept.memory)
        _ = try await next.ask(endpoint, .background) { "kind" }
        let learned = await next.lanes(of: endpoint)
        XCTAssertEqual(learned?.lanes, 10)
        // A day later: from the start.
        let dayLater = FakeTime(start.addingTimeInterval(25 * 3600))
        let fresh = self.throttle(dayLater, memory: kept.memory)
        _ = try await fresh.ask(endpoint, .background) { "kind" }
        let started = await fresh.lanes(of: endpoint)
        XCTAssertEqual(started?.lanes, 20)
        // A new key starts over too, and so does a changed setup.
        var newKey = endpoint
        newKey.apiKey = "test-key-2"
        _ = try await next.ask(newKey, .background) { "kind" }
        let afterKey = await next.lanes(of: endpoint)
        XCTAssertEqual(afterKey?.lanes, 20)
        await throttle.forget()
        let forgotten = await throttle.lanes(of: endpoint)
        XCTAssertEqual(forgotten?.lanes, 20)
        XCTAssertTrue(kept.all.isEmpty)
    }

    func testTheLanesAreKeptInTheSettingsGiven() throws {
        let suite = "MomentsCoreTests.AIThrottle.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = AIThrottle.Memory.defaults(defaults, key: "lanes")
        let old = "https://old.example.test/v1/chat/completions old-model"
        let service = AIThrottle.service(of: endpoint)
        memory.save(old, 7, start)
        memory.save(service, 12, start.addingTimeInterval(25 * 3600))
        XCTAssertEqual(memory.load(service)?.lanes, 12)
        XCTAssertEqual(memory.load(service)?.at, start.addingTimeInterval(25 * 3600))
        XCTAssertNil(memory.load(old), "only a day's lanes are kept")
        let written = try XCTUnwrap(defaults.dictionary(forKey: "lanes"))
        XCTAssertEqual(written.count, 1)
        XCTAssertFalse(written.keys.contains { $0.contains("example") || $0.contains("model") }, "the address is not written down again")
        memory.forgetAll()
        XCTAssertNil(memory.load(service))
    }

    func testThePageHearsOfAWaitOnlyWhenEverythingWaitsTenSecondsOrMore() async throws {
        let time = FakeTime(start)
        let throttle = throttle(time)
        let heard = Heard()
        await throttle.observe { _, status in heard.add(status) }
        let tally = Tally()
        let refusal = limited(["Retry-After": "20"])
        _ = try await throttle.ask(endpoint, .background) {
            if tally.arrive() == 1 { throw refusal }
            return "kind"
        }
        let waits = heard.all.compactMap(\.waitingUntil)
        XCTAssertEqual(waits, [start.addingTimeInterval(20)])
        XCTAssertEqual(heard.all.last, AIThrottleStatus(), "and that it goes on")
        let brief = Tally()
        let short = limited(["Retry-After": "5"])
        let before = heard.all.count
        _ = try await throttle.ask(endpoint, .background) {
            if brief.arrive() == 1 { throw short }
            return "kind"
        }
        XCTAssertEqual(heard.all.count, before, "five seconds: nothing to say")
    }

    func testAPageThatStartsListeningLateIsToldAtOnce() async throws {
        let time = FakeTime(start)
        let throttle = throttle(time)
        try await prove(throttle)
        let heard = Heard()
        await throttle.observe { _, status in heard.add(status) }
        XCTAssertEqual(heard.all, [AIThrottleStatus()], "the service asked so far, as it stands")
    }

    func testARequestInLineHearsAtOnceOfAWaitLongerThanAQuarterOfAnHour() async throws {
        let time = FakeTime(start)
        let throttle = throttle(time)
        let endpoint = endpoint
        let tally = Tally()
        let gate = Gate()
        let refusal = limited(["Retry-After": "3600"])
        // Not answered yet, so one at a time: the second waits in line.
        async let first: String = throttle.ask(endpoint, .background) {
            tally.arrive()
            await gate.pass()
            throw refusal
        }
        await eventually("the first out") { tally.sent == 1 }
        async let second: String = throttle.ask(endpoint, .background) {
            tally.arrive()
            return "kind"
        }
        await eventually("the second in line") { await throttle.lanes(of: endpoint)?.line.count == 1 }
        await gate.open()
        do {
            _ = try await first
            XCTFail("an hour is not waited for")
        } catch let failure as AIFailure {
            XCTAssertEqual(failure.retryAfter, 3600)
        }
        do {
            _ = try await second
            XCTFail("the one in line waited for the hour")
        } catch let failure as AIFailure {
            XCTAssertEqual(failure.kind, .rateLimited)
            XCTAssertEqual(failure.retryAfter, 3600, "the wait still to go")
        }
        XCTAssertEqual(tally.sent, 1, "the one in line was never sent")
        XCTAssertFalse(time.waits.contains { $0 >= 3600 }, "something waited for the hour")
        let lanes = await throttle.lanes(of: endpoint)
        XCTAssertEqual(lanes?.line, [])
    }

    func testAPersonsRefusalForAnHourHoldsBackBackgroundWorkToo() async throws {
        let time = FakeTime(start)
        let throttle = throttle(time)
        let tally = Tally()
        let refusal = limited(["Retry-After": "3600"])
        do {
            _ = try await throttle.ask(endpoint, .person) {
                tally.arrive()
                throw refusal
            }
            XCTFail("the person hears it")
        } catch let failure as AIFailure {
            XCTAssertEqual(failure.retryAfter, 3600)
        }
        // Ten minutes on, background work meets the rest of the wait at once.
        time.advance(600)
        do {
            _ = try await throttle.ask(endpoint, .background) {
                tally.arrive()
                return "kind"
            }
            XCTFail("background work waited for the hour")
        } catch let failure as AIFailure {
            XCTAssertEqual(failure.kind, .rateLimited)
            XCTAssertEqual(failure.retryAfter ?? 0, 3000, accuracy: 0.001, "the wait still to go")
        }
        XCTAssertEqual(tally.sent, 1)
        XCTAssertEqual(time.waits, [])
        // A quarter of an hour before the end, it waits in line for it.
        time.advance(2100)
        let later = try await throttle.ask(endpoint, .background) {
            tally.arrive()
            return "kind"
        }
        XCTAssertEqual(later, "kind")
        XCTAssertEqual(time.waits.first ?? 0, 900.05, accuracy: 0.001)
    }

    func testARequestAskedWithAReplacedKeyProvesNothingOfTheNewOne() async throws {
        let time = FakeTime(start)
        let throttle = throttle(time)
        let old = endpoint
        var replaced = endpoint
        replaced.apiKey = "test-key-2"
        let new = replaced
        let tally = Tally()
        let oldGate = Gate()
        let newGate = Gate()
        // Not answered yet, so one at a time: the first holds the lane, the
        // second waits in line with the old key.
        async let first: String = throttle.ask(old, .background) {
            tally.arrive()
            await oldGate.pass()
            return "old 1"
        }
        await eventually("the first out") { tally.sent == 1 }
        async let second: String = throttle.ask(old, .background) {
            tally.arrive()
            return "old 2"
        }
        await eventually("the second in line") { await throttle.lanes(of: old)?.line.count == 1 }
        // The key changes: a request with the new one starts the service over.
        async let third: String = throttle.ask(new, .background) {
            tally.arrive()
            await newGate.pass()
            return "new"
        }
        await eventually("the third in line too") { await throttle.lanes(of: new)?.line.count == 2 }
        await oldGate.open()
        // Both old-key requests are answered, the second sent after the change.
        let oldAnswers = try await [first, second]
        XCTAssertEqual(oldAnswers, ["old 1", "old 2"])
        await eventually("the new key's request out") { tally.sent == 3 }
        let lanes = await throttle.lanes(of: new)
        XCTAssertEqual(lanes?.proven, false, "an answer to the old key proved the new one")
        await newGate.open()
        let newAnswer = try await third
        XCTAssertEqual(newAnswer, "new")
        let proven = await throttle.lanes(of: new)?.proven
        XCTAssertEqual(proven, true)
    }

    func testAnOldKeyThatComesAgainDoesNotStartTheServiceOver() async throws {
        let time = FakeTime(start)
        let throttle = throttle(time)
        let old = endpoint
        var replaced = endpoint
        replaced.apiKey = "test-key-2"
        let new = replaced
        _ = try await throttle.ask(old, .background) { "old" }
        // The new key works, and the service asks to slow down.
        let tally = Tally()
        let refusal = limited(["Retry-After": "60"])
        _ = try await throttle.ask(new, .background) {
            if tally.arrive() == 1 { throw refusal }
            return "new"
        }
        let halved = await throttle.lanes(of: new)
        XCTAssertEqual(halved?.lanes, 10)
        // Something made before the change asks with the old key: it goes as
        // asked, and the service keeps what it learned.
        let late = try await throttle.ask(old, .background) { "old again" }
        XCTAssertEqual(late, "old again")
        let kept = await throttle.lanes(of: new)
        XCTAssertEqual(kept?.lanes, 10, "the old key started the service over")
        XCTAssertEqual(kept?.proven, true)
        // The person sets the old key up again in Settings: it is the setup now.
        await throttle.forget(setUp: old)
        _ = try await throttle.ask(old, .background) { "old, set up again" }
        let again = await throttle.lanes(of: old)
        XCTAssertEqual(again?.proven, true, "the old key, set up again, was taken for a request made before")
    }

    func testTheKeySettingsSetUpStaysTheKeyWhateverOldRequestsCome() async throws {
        let time = FakeTime(start)
        let throttle = throttle(time)
        let old = endpoint
        var replaced = endpoint
        replaced.apiKey = "test-key-2"
        let new = replaced
        _ = try await throttle.ask(old, .background) { "old" }
        // Settings: the key changed and was tested, then another field was
        // edited and tested again.
        await throttle.forget(setUp: new)
        _ = try await throttle.ask(new, .person) { "test" }
        await throttle.forget(setUp: new)
        _ = try await throttle.ask(new, .person) { "test" }
        // A page that read the key before the change asks once more with it:
        // the old key was taken back, which is why it was replaced.
        let tally = Tally()
        do {
            _ = try await throttle.ask(old, .background) {
                tally.arrive()
                throw AIFailure.http(status: 401, body: Data(#"{"error":{"message":"Incorrect API key provided"}}"#.utf8))
            }
            XCTFail("the old key was taken")
        } catch let failure as AIFailure {
            XCTAssertEqual(failure.kind, .badKey)
        }
        XCTAssertEqual(tally.sent, 1)
        let lanes = await throttle.lanes(of: new)
        XCTAssertEqual(lanes?.proven, true, "the old key's refusal closed the lanes of the key set up now")
        // The setup's own work goes many at once, and its slow-down halves the lanes.
        let refusal = limited(["Retry-After": "1"])
        let work = Tally()
        _ = try await throttle.ask(new, .background) {
            if work.arrive() == 1 { throw refusal }
            return "kind"
        }
        let halved = await throttle.lanes(of: new)
        XCTAssertEqual(halved?.lanes, 10)
    }

    func testARequestWithAnOldKeyGoesOnceAndItsLongWaitHoldsNothingOfTheNewKey() async throws {
        let time = FakeTime(start)
        let throttle = throttle(time)
        let old = endpoint
        var replaced = endpoint
        replaced.apiKey = "test-key-2"
        let new = replaced
        _ = try await throttle.ask(old, .background) { "old" }
        await throttle.forget(setUp: new)
        _ = try await throttle.ask(new, .person) { "test" }
        // The old account's daily limit is used up: an hour to wait.
        let tally = Tally()
        do {
            _ = try await throttle.ask(old, .background) {
                tally.arrive()
                throw AIFailure.http(status: 429, headers: ["Retry-After": "3600"], body: Data(#"{"error":{"message":"Too fast","code":"rate_limit_exceeded"}}"#.utf8))
            }
            XCTFail("an hour is not waited for")
        } catch let failure as AIFailure {
            XCTAssertEqual(failure.kind, .rateLimited)
        }
        // Not sent again with the old key, and not a word to the new one.
        let busy = Tally()
        do {
            _ = try await throttle.ask(old, .background) {
                busy.arrive()
                throw AIFailure.http(status: 503, body: Data())
            }
            XCTFail("a server error with the old key went back to its caller")
        } catch let failure as AIFailure {
            XCTAssertEqual(failure.kind, .overloaded)
        }
        XCTAssertEqual(tally.sent, 1)
        XCTAssertEqual(busy.sent, 1)
        let answer = try await throttle.ask(new, .background) { "new" }
        XCTAssertEqual(answer, "new")
        let lanes = await throttle.lanes(of: new)
        XCTAssertNil(lanes?.pausedUntil)
        XCTAssertEqual(lanes?.lanes, 20)
        XCTAssertEqual(time.waits, [])
    }

    func testTheFirstRequestADayOnProvesTheServiceAgain() async throws {
        let time = FakeTime(start)
        let throttle = throttle(time)
        let tally = Tally()
        let refusal = limited(["Retry-After": "1"])
        _ = try await throttle.ask(endpoint, .background) {
            if tally.arrive() == 1 { throw refusal }
            return "kind"
        }
        let learned = await throttle.lanes(of: endpoint)
        XCTAssertNotNil(learned?.learnedAt)
        XCTAssertEqual(learned?.lanes, 10)
        // A day on: from the start, tried alone, and its answer proves it.
        time.advance(AILanes.kept + 60)
        _ = try await throttle.ask(endpoint, .background) { "a day on" }
        let lanes = await throttle.lanes(of: endpoint)
        XCTAssertEqual(lanes?.lanes, 20)
        XCTAssertEqual(lanes?.proven, true, "the first answer a day on proved nothing")
    }

    func testSettingsSettingUpTheSameAgainKeepsCountingWhatIsOut() async throws {
        let time = FakeTime(start)
        let throttle = throttle(time)
        await throttle.forget(setUp: endpoint)
        try await prove(throttle)
        let before = await throttle.lanes(of: endpoint)
        // A chapter question is out when Settings sets the same up again
        // (AI turned off and on, say).
        let gate = Gate()
        let tally = Tally()
        let refusal = limited(["Retry-After": "1"])
        let question = Task {
            try await throttle.ask(self.endpoint, .background) {
                guard tally.arrive() > 1 else {
                    await gate.pass()
                    throw refusal
                }
                return "kind"
            }
        }
        await eventually("the question is out") { tally.sent == 1 }
        await throttle.forget(setUp: endpoint)
        let again = await throttle.lanes(of: endpoint)
        XCTAssertEqual(again?.setup, before?.setup, "the same setup")
        XCTAssertEqual(again?.proven, false, "its pace starts over")
        await gate.open()
        // Its slow-down still counts: waited out, and sent again as it was.
        let answer = try await question.value
        XCTAssertEqual(answer, "kind")
        XCTAssertEqual(tally.sent, 2)
        let after = await throttle.lanes(of: endpoint)
        XCTAssertEqual(after?.lanes, 10, "the slow-down halved the lanes")
        XCTAssertEqual(after?.proven, true)
        // Another key set up starts the service over: what is out then is old.
        var replaced = endpoint
        replaced.apiKey = "test-key-2"
        await throttle.forget(setUp: replaced)
        let changed = await throttle.lanes(of: endpoint)
        XCTAssertEqual(changed.map { $0.setup }, before.map { $0.setup + 1 })
    }

    func testTheLineWakesAtTheEndOfAShorterPauseSetAfterALongerOne() async throws {
        let time = FakeTime(start)
        let wakeUps = WakeUps(time)
        let throttle = AIThrottle(now: { time.now }, sleep: { seconds in try await wakeUps.sleep(seconds) }, random: { 0.5 })
        try await prove(throttle)
        // A chapter question is asked to wait ten minutes.
        let first = Tally()
        let tenMinutes = limited(["Retry-After": "600"])
        let longer = Task {
            try await throttle.ask(self.endpoint, .background) {
                if first.arrive() == 1 { throw tenMinutes }
                return "first"
            }
        }
        await eventually("a wake-up in ten minutes") { wakeUps.waiting.contains { abs($0 - 600.05) < 0.01 } }
        // A new key starts the service over, with no pause; its first
        // question is asked to wait five seconds.
        var replaced = endpoint
        replaced.apiKey = "test-key-2"
        let new = replaced
        let second = Tally()
        let fiveSeconds = limited(["Retry-After": "5"])
        let shorter = Task {
            try await throttle.ask(new, .background) {
                if second.arrive() == 1 { throw fiveSeconds }
                return "second"
            }
        }
        await eventually("a wake-up in five seconds") { wakeUps.waiting.contains { abs($0 - 5.05) < 0.01 } }
        defer { wakeUps.wakeAll() }
        guard wakeUps.waiting.contains(where: { abs($0 - 5.05) < 0.01 }) else {
            shorter.cancel()
            longer.cancel()
            return
        }
        // Five seconds on, the line wakes: not ten minutes on.
        time.advance(6)
        wakeUps.wake(5.05)
        let answer = try await shorter.value
        XCTAssertEqual(answer, "second")
        XCTAssertEqual(second.sent, 2)
        XCTAssertEqual(first.sent, 2, "the old key's question went once more, as asked")
        _ = try? await longer.value
    }

    func testEveryLaneBusyForAMinuteGivesAQuarterMore() async throws {
        let time = FakeTime(start)
        let throttle = throttle(time)
        try await prove(throttle)
        let endpoint = endpoint
        let tally = Tally()
        let one = Gate()
        let rest = Gate()
        let answers = try await withThrowingTaskGroup(of: String.self) { group -> [String] in
            for number in 0..<40 {
                group.addTask {
                    try await throttle.ask(endpoint, .background) {
                        let arrival = tally.arrive()
                        await (arrival == 1 ? one : rest).pass()
                        tally.leave()
                        return "answer \(number)"
                    }
                }
            }
            await eventually("eighteen out, the rest in line") {
                let line = await throttle.lanes(of: endpoint)?.line.count
                return tally.out == 18 && line == 22
            }
            // A minute with every lane busy, then an answer: a quarter more
            // lanes, so five more out.
            time.advance(61)
            await one.open()
            await eventually("twenty-three out") { tally.out == 23 }
            let lanes = await throttle.lanes(of: endpoint)
            XCTAssertEqual(lanes?.lanes, 25)
            await rest.open()
            var all: [String] = []
            for try await answer in group { all.append(answer) }
            return all
        }
        XCTAssertEqual(answers.count, 40)
        XCTAssertEqual(tally.most, 23)
    }
}

private final class Heard: @unchecked Sendable {
    private let lock = NSLock()
    private var statuses: [AIThrottleStatus] = []
    var all: [AIThrottleStatus] { lock.lock(); defer { lock.unlock() }; return statuses }
    func add(_ status: AIThrottleStatus) { lock.lock(); statuses.append(status); lock.unlock() }
}
