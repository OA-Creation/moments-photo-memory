import XCTest
@testable import MomentsCore

/// The throttle's rules, told the time (the 12-06 plan the owner chose).
final class AILanesTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    /// Puts `count` requests in line, numbered from `first`, and returns those let go.
    private func line(_ lanes: inout AILanes, _ count: Int, from first: AILanes.Ticket = 1, at time: TimeInterval = 0) -> [AILanes.Ticket] {
        var going: [AILanes.Ticket] = []
        for offset in 0..<AILanes.Ticket(count) {
            lanes.enter(first + offset, now: at(time))
            going += lanes.serve(now: at(time)).tickets
        }
        return going
    }

    /// A service that has answered once: its lanes are open.
    private func proven(_ lanes: AILanes) -> AILanes {
        var lanes = lanes
        lanes.enter(0, now: start)
        XCTAssertEqual(lanes.serve(now: start).tickets, [0])
        lanes.ended(.background, sentAt: start, outcome: .answered, now: start)
        return lanes
    }

    func testUntilTheServiceAnswersOnceOneRequestGoesAtATime() {
        var lanes = AILanes(now: start)
        XCTAssertFalse(lanes.proven)
        XCTAssertEqual(line(&lanes, 30), [1], "one request tries the service first")
        // A wrong key: the next goes alone too, so a wrong key costs one request at a time.
        lanes.ended(.background, sentAt: start, outcome: .setupTrouble, now: at(1))
        XCTAssertEqual(lanes.serve(now: at(1)).tickets, [2])
        // Trouble at the service's end proves nothing either.
        lanes.ended(.background, sentAt: at(1), outcome: .other, now: at(2))
        XCTAssertEqual(lanes.serve(now: at(2)).tickets, [3])
        // An answer opens the lanes.
        lanes.ended(.background, sentAt: at(2), outcome: .answered, now: at(3))
        XCTAssertTrue(lanes.proven)
        XCTAssertEqual(lanes.serve(now: at(3)).tickets, Array(4...21))
        // A key that stops working (revoked, the balance gone): what is out
        // comes back, and then one at a time again.
        lanes.ended(.background, sentAt: at(3), outcome: .setupTrouble, now: at(4))
        XCTAssertFalse(lanes.proven)
        XCTAssertEqual(lanes.serve(now: at(4)).tickets, [], "seventeen still out")
        for _ in 0..<17 { lanes.ended(.background, sentAt: at(3), outcome: .setupTrouble, now: at(5)) }
        XCTAssertEqual(lanes.serve(now: at(5)).tickets, [22])
        XCTAssertEqual(lanes.lanes, 20, "the setup's trouble says nothing of the pace")
        // A slow-down proves the setup: only the pace was wrong.
        lanes.ended(.background, sentAt: at(5), outcome: .slowDown(wait: 1), now: at(6))
        XCTAssertTrue(lanes.proven)
        XCTAssertEqual(lanes.serve(now: at(7)).tickets.count, 8, "half the lanes, all open")
        // A person's request proves it too.
        var other = AILanes(now: start)
        other.personStarted(now: start)
        other.ended(.person, sentAt: start, outcome: .answered, now: at(1))
        XCTAssertTrue(other.proven)
    }

    func testTwentyLanesToStartAndTwoOfThemLeftForAPerson() {
        var lanes = proven(AILanes(now: start))
        XCTAssertEqual(lanes.lanes, 20)
        XCTAssertEqual(lanes.backgroundLanes, 18)
        XCTAssertEqual(line(&lanes, 30), Array(1...18))
        XCTAssertEqual(lanes.line.count, 12)
        // A person's request never waits, not even with the line full.
        lanes.personStarted(now: start)
        lanes.personStarted(now: start)
        lanes.personStarted(now: start)
        XCTAssertEqual(lanes.person, 3)
        // One back: the next in line goes, oldest first.
        lanes.ended(.background, sentAt: start, outcome: .answered, now: at(3))
        XCTAssertEqual(lanes.serve(now: at(3)).tickets, [19])
        lanes.ended(.person, sentAt: start, outcome: .answered, now: at(3))
        XCTAssertEqual(lanes.serve(now: at(3)).tickets, [], "a person's lane is not background work's")
        // A request cancelled in line leaves it.
        lanes.leave(20)
        lanes.ended(.background, sentAt: start, outcome: .answered, now: at(4))
        XCTAssertEqual(lanes.serve(now: at(4)).tickets, [21])
    }

    func testASlowDownHalvesTheLanesOnceForTheRequestsOutTogether() {
        var lanes = proven(AILanes(now: start))
        _ = line(&lanes, 30)
        // All 18 come back refused, naming no wait.
        for _ in 0..<18 {
            lanes.ended(.background, sentAt: start, outcome: .slowDown(wait: nil), now: at(1))
        }
        XCTAssertEqual(lanes.lanes, 10, "once for all that were out together")
        XCTAssertEqual(lanes.slowDowns, 1)
        XCTAssertEqual(lanes.pausedUntil, at(11), "10 seconds when the service named none")
        XCTAssertEqual(lanes.serve(now: at(10.9)).tickets, [], "nothing goes while paused")
        // After the pause, half the lanes go, spread over 2 seconds (a fifth of the pause).
        let after = lanes.serve(now: at(11))
        XCTAssertEqual(after.tickets, Array(19...26))
        XCTAssertEqual(after.spread, 2)
        XCTAssertNil(lanes.pausedUntil)
        // Refused again: half again, and the wait doubles.
        lanes.ended(.background, sentAt: at(11), outcome: .slowDown(wait: nil), now: at(12))
        XCTAssertEqual(lanes.lanes, 5)
        XCTAssertEqual(lanes.pausedUntil, at(32))
        // The others sent with it say the same: counted once.
        lanes.ended(.background, sentAt: at(11), outcome: .slowDown(wait: nil), now: at(12.5))
        XCTAssertEqual(lanes.lanes, 5)
        XCTAssertEqual(lanes.pausedUntil, at(32.5), "a stale refusal still waits, from when it came")
    }

    func testDownToOneLaneAndRefusedAgainSaysSoUntilAnAnswer() {
        var lanes = proven(AILanes(now: start, learned: 2, learnedAt: start))
        XCTAssertEqual(lanes.backgroundLanes, 1, "never no lane for background work")
        _ = line(&lanes, 3)
        lanes.ended(.background, sentAt: start, outcome: .slowDown(wait: 1), now: at(1))
        XCTAssertEqual(lanes.lanes, 1)
        XCTAssertFalse(lanes.refusedAtOneLane)
        XCTAssertEqual(lanes.serve(now: at(2)).tickets, [2])
        lanes.ended(.background, sentAt: at(2), outcome: .slowDown(wait: 1), now: at(3))
        XCTAssertEqual(lanes.lanes, 1, "at least one lane")
        XCTAssertTrue(lanes.refusedAtOneLane)
        XCTAssertEqual(lanes.serve(now: at(4)).tickets, [3])
        lanes.ended(.background, sentAt: at(4), outcome: .answered, now: at(5))
        XCTAssertFalse(lanes.refusedAtOneLane)
        XCTAssertEqual(lanes.slowDowns, 0)
    }

    func testTheWaitTheServiceNamesIsKeptAndAPauseNeverShortens() {
        var lanes = proven(AILanes(now: start))
        _ = line(&lanes, 3)
        XCTAssertEqual(lanes.ended(.background, sentAt: start, outcome: .slowDown(wait: 20), now: at(1)), 20)
        XCTAssertEqual(lanes.pausedUntil, at(21))
        lanes.ended(.background, sentAt: start, outcome: .slowDown(wait: 5), now: at(2))
        XCTAssertEqual(lanes.pausedUntil, at(21), "a shorter wait doesn't shorten the pause")
        lanes.ended(.background, sentAt: start, outcome: .slowDown(wait: 60), now: at(3))
        XCTAssertEqual(lanes.pausedUntil, at(63), "a longer one lengthens it")
        XCTAssertEqual(lanes.lastPause, 60)
        // A person's request refused pauses background work too.
        var other = AILanes(now: start)
        other.personStarted(now: start)
        other.ended(.person, sentAt: start, outcome: .slowDown(wait: 30), now: at(1))
        XCTAssertEqual(other.pausedUntil, at(31))
        XCTAssertEqual(other.lanes, 10)
    }

    func testWithNoWaitNamedItIsTenSecondsDoublingToFiveMinutes() {
        XCTAssertEqual((1...8).map(AILanes.quietWait(after:)), [10, 20, 40, 80, 160, 300, 300, 300])
        XCTAssertEqual(AILanes.quietWait(after: 0), 10)
    }

    func testMoreLanesOnlyAfterEveryLaneWasBusyForAMinute() {
        var lanes = proven(AILanes(now: start))
        var next: AILanes.Ticket = 1
        func refill(at time: TimeInterval) {
            // Work keeps coming: someone always waits in line.
            repeat {
                while lanes.line.count < 5 {
                    lanes.enter(next, now: at(time))
                    next += 1
                }
                _ = lanes.serve(now: at(time))
            } while lanes.line.count < 5
        }
        func answer(at time: TimeInterval) {
            lanes.ended(.background, sentAt: at(time - 3), outcome: .answered, now: at(time))
            refill(at: time)
        }
        refill(at: 0)
        XCTAssertEqual(lanes.background, 18)
        answer(at: 30)
        XCTAssertEqual(lanes.lanes, 20, "busy for only half a minute")
        answer(at: 60)
        XCTAssertEqual(lanes.lanes, 25, "a quarter more after a full minute")
        XCTAssertEqual(lanes.background, 23, "and the line goes in them at once")
        answer(at: 90)
        XCTAssertEqual(lanes.lanes, 25, "at most once a minute")
        answer(at: 120)
        XCTAssertEqual(lanes.lanes, 31)
        // A slow-down: half, and nothing more for a minute after it.
        lanes.ended(.background, sentAt: at(125), outcome: .slowDown(wait: 1), now: at(126))
        XCTAssertEqual(lanes.lanes, 15)
        refill(at: 127)
        answer(at: 180)
        XCTAssertEqual(lanes.lanes, 15, "a slow-down 54 seconds ago")
        answer(at: 187)
        XCTAssertEqual(lanes.lanes, 18, "a minute after the slow-down, busy all along")
    }

    func testNoMoreLanesWhenTheWorkDoesNotFillThem() {
        var lanes = proven(AILanes(now: start))
        _ = line(&lanes, 10)
        for second in stride(from: 10.0, through: 300, by: 10) {
            lanes.ended(.background, sentAt: at(second - 5), outcome: .answered, now: at(second))
            lanes.enter(AILanes.Ticket(100 + second), now: at(second))
            _ = lanes.serve(now: at(second))
        }
        XCTAssertEqual(lanes.lanes, 20, "ten out of eighteen lanes: the service is never sent more")
    }

    func testAQuarterMoreAtLeastOneUpToSixtyFour() {
        func steps(from first: Int) -> [Int] {
            var lanes = proven(AILanes(now: start, learned: first, learnedAt: start))
            var seen = [lanes.lanes]
            var time: TimeInterval = 0
            var next: AILanes.Ticket = 1
            for _ in 0..<9 {
                while lanes.line.count < 80 {
                    lanes.enter(next, now: at(time))
                    next += 1
                }
                _ = lanes.serve(now: at(time))
                time += 61
                lanes.ended(.background, sentAt: at(time - 1), outcome: .answered, now: at(time))
                _ = lanes.serve(now: at(time))
                seen.append(lanes.lanes)
            }
            return seen
        }
        XCTAssertEqual(steps(from: 20), [20, 25, 31, 38, 47, 58, 64, 64, 64, 64])
        XCTAssertEqual(steps(from: 1), [1, 2, 3, 4, 5, 6, 7, 8, 10, 12])
    }

    func testWhatWasLearnedIsUsedForADay() {
        XCTAssertEqual(AILanes(now: at(23 * 3600), learned: 7, learnedAt: start).lanes, 7)
        XCTAssertEqual(AILanes(now: at(24 * 3600), learned: 7, learnedAt: start).lanes, 20, "a day old: start over")
        XCTAssertEqual(AILanes(now: start, learned: 100, learnedAt: start).lanes, 64)
        XCTAssertEqual(AILanes(now: start, learned: 0, learnedAt: start).lanes, 1)
        XCTAssertEqual(AILanes(now: start, learned: 7).lanes, 20, "no time, nothing learned")
        // Learned while running: a day later, with nothing out, it starts over.
        var lanes = AILanes(now: start)
        lanes.personStarted(now: start)
        lanes.ended(.person, sentAt: start, outcome: .slowDown(wait: 1), now: at(1))
        XCTAssertEqual(lanes.lanes, 10)
        XCTAssertEqual(lanes.learnedAt, at(1))
        lanes.enter(1, now: at(3600))
        XCTAssertEqual(lanes.lanes, 10)
        _ = lanes.serve(now: at(3600))
        lanes.ended(.background, sentAt: at(3600), outcome: .answered, now: at(3601))
        lanes.enter(2, now: at(25 * 3600))
        XCTAssertEqual(lanes.lanes, 20)
        XCTAssertNil(lanes.learnedAt)
    }

    func testStartingOverKeepsWhatIsOutAndDropsThePause() {
        var lanes = proven(AILanes(now: start))
        _ = line(&lanes, 20)
        lanes.ended(.background, sentAt: start, outcome: .slowDown(wait: 600), now: at(1))
        XCTAssertEqual(lanes.lanes, 10)
        let old = lanes.setup
        lanes.startOver(now: at(2))
        XCTAssertEqual(lanes.setup, old + 1)
        XCTAssertEqual(lanes.lanes, 20)
        XCTAssertNil(lanes.pausedUntil)
        XCTAssertEqual(lanes.background, 17)
        XCTAssertFalse(lanes.proven)
        XCTAssertEqual(lanes.serve(now: at(2)).tickets, [], "the new setup is tried alone")
        // What was asked under the old setup says nothing of the new one,
        // even when it comes back from a request sent after the change: an
        // answer doesn't prove it, a slow-down neither halves nor pauses.
        for _ in 0..<16 { lanes.ended(.background, sentAt: at(3), setup: old, outcome: .answered, now: at(3)) }
        XCTAssertFalse(lanes.proven)
        let oldWait = lanes.ended(.background, sentAt: at(3), setup: old, outcome: .slowDown(wait: 600), now: at(3))
        XCTAssertNil(oldWait)
        XCTAssertEqual(lanes.lanes, 20)
        XCTAssertNil(lanes.pausedUntil)
        XCTAssertEqual(lanes.serve(now: at(3)).tickets, [19], "one request tries the new setup")
        lanes.ended(.background, sentAt: at(3), setup: lanes.setup, outcome: .answered, now: at(4))
        XCTAssertTrue(lanes.proven)
        XCTAssertEqual(lanes.serve(now: at(4)).tickets, [20])
    }

    func testStartingThePaceOverKeepsTheSetupAndWhatIsOut() {
        var lanes = proven(AILanes(now: start))
        _ = line(&lanes, 20)
        lanes.ended(.background, sentAt: start, outcome: .slowDown(wait: 600), now: at(1))
        XCTAssertEqual(lanes.lanes, 10)
        let setup = lanes.setup
        // Settings set up the same again: from the start, the setup kept.
        lanes.startPaceOver()
        XCTAssertEqual(lanes.setup, setup)
        XCTAssertEqual(lanes.lanes, 20)
        XCTAssertNil(lanes.pausedUntil)
        XCTAssertEqual(lanes.background, 17)
        XCTAssertFalse(lanes.proven)
        XCTAssertEqual(lanes.serve(now: at(2)).tickets, [], "tried alone again")
        // What is out still counts: its slow-down halves and pauses once,
        // its answer proves the service.
        let wait = lanes.ended(.background, sentAt: start, setup: setup, outcome: .slowDown(wait: 5), now: at(3))
        XCTAssertEqual(wait, 5)
        XCTAssertEqual(lanes.lanes, 10)
        XCTAssertEqual(lanes.pausedUntil, at(8))
        lanes.ended(.background, sentAt: start, setup: setup, outcome: .slowDown(wait: 5), now: at(3))
        XCTAssertEqual(lanes.lanes, 10, "once for the requests out together")
        lanes.ended(.background, sentAt: start, setup: setup, outcome: .answered, now: at(4))
        XCTAssertTrue(lanes.proven)
        XCTAssertEqual(lanes.background, 14)
        // Down to 8 open lanes: the line goes on once fewer are out and the pause is over.
        for _ in 0..<7 { lanes.ended(.background, sentAt: start, setup: setup, outcome: .answered, now: at(5)) }
        XCTAssertEqual(lanes.serve(now: at(7)).tickets, [], "still paused")
        XCTAssertEqual(lanes.serve(now: at(8)).tickets, [19])
    }

    func testTheChaptersPageHearsOfAWaitOnlyWhenEverythingWaitsTenSecondsOrMore() {
        var lanes = proven(AILanes(now: start))
        _ = line(&lanes, 2)
        lanes.ended(.background, sentAt: start, outcome: .slowDown(wait: 20), now: at(1))
        XCTAssertNil(lanes.waitingUntil(now: at(1)), "one request is still out")
        lanes.enter(1, now: at(1))
        lanes.ended(.background, sentAt: start, outcome: .slowDown(wait: 20), now: at(2))
        lanes.enter(2, now: at(2))
        XCTAssertEqual(lanes.waitingUntil(now: at(2)), at(22))
        XCTAssertEqual(lanes.waitingUntil(now: at(12)), at(22))
        XCTAssertNil(lanes.waitingUntil(now: at(13)), "under ten seconds to go")
        var brief = AILanes(now: start)
        _ = line(&brief, 1)
        brief.ended(.background, sentAt: start, outcome: .slowDown(wait: 5), now: at(1))
        brief.enter(1, now: at(1))
        XCTAssertNil(brief.waitingUntil(now: at(1)), "a five-second wait says nothing")
    }

    /// The plan's case: a service that takes seven requests at once and
    /// refuses the rest, two seconds an answer, 200 chapters asked at once.
    /// The lanes come down below seven after the first refusals, and the
    /// service then refuses seldom: only when the lanes reach past it again.
    func testAServiceThatTakesSevenAtOnceIsFoundAndSeldomRefusedAfter() {
        struct Out { let ticket: AILanes.Ticket; let sentAt: Double; let back: Double; let refused: Bool }
        var lanes = AILanes(now: start)
        var time = 0.0
        var out: [Out] = []
        var sending: [(at: Double, ticket: AILanes.Ticket)] = []
        var answered = Set<AILanes.Ticket>()
        var refusals: [Double] = []
        var most = 0
        for ticket in 1...200 as ClosedRange<AILanes.Ticket> { lanes.enter(ticket, now: at(0)) }
        func serve() {
            let served = lanes.serve(now: at(time))
            for (index, ticket) in served.tickets.enumerated() {
                // Spread as the throttle does, here evenly.
                let delay = served.spread * Double(index) / Double(max(1, served.tickets.count))
                sending.append((time + delay, ticket))
            }
        }
        serve()
        var guardSteps = 0
        while answered.count < 200 {
            guardSteps += 1
            if guardSteps > 100_000 { return XCTFail("the work never finished") }
            sending.sort { $0.at < $1.at }
            let nextSend = sending.first?.at ?? .infinity
            let nextBack = out.map(\.back).min() ?? .infinity
            // A moment past the pause's end, as the throttle wakes.
            let nextWake = lanes.pausedUntil.map { $0.timeIntervalSince(start) + 0.001 } ?? .infinity
            time = min(nextSend, nextBack, nextWake)
            XCTAssertLessThan(time, .infinity, "something must happen")
            if nextSend == time {
                let (_, ticket) = sending.removeFirst()
                let busy = out.filter { !$0.refused }.count
                let refused = busy >= 7
                out.append(Out(ticket: ticket, sentAt: time, back: time + (refused ? 0.2 : 2), refused: refused))
                most = max(most, out.count)
            } else if nextBack == time {
                let index = out.firstIndex { $0.back == time }!
                let done = out.remove(at: index)
                if done.refused {
                    refusals.append(time)
                    lanes.ended(.background, sentAt: at(done.sentAt), outcome: .slowDown(wait: nil), now: at(time))
                    lanes.enter(done.ticket, now: at(time))
                } else {
                    XCTAssertTrue(answered.insert(done.ticket).inserted, "each chapter answered once")
                    lanes.ended(.background, sentAt: at(done.sentAt), outcome: .answered, now: at(time))
                }
                serve()
            } else {
                serve()
            }
        }
        XCTAssertLessThanOrEqual(most, 18, "never more than eighteen out")
        XCTAssertLessThanOrEqual(refusals.count, 16, "refusals: \(refusals.count)")
        let later = refusals.filter { $0 > 30 }
        XCTAssertLessThanOrEqual(later.count, 3, "after the first half minute only when reaching past seven again: \(later)")
        XCTAssertLessThan(time, 200, "200 answers of two seconds in \(time) s")
    }
}
