import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// The chapter judge's passes when the model gives no answer (12-05 review,
/// item 7). With the switch on, one request a pass finds out about trouble
/// with the setup or the service, the rules' verdicts are kept and marked,
/// and the chapters are asked again once the setup works or a pause is
/// over; a failure that can be one chapter's own holds up no other; with
/// the switch off, every chapter is asked and nothing is marked, as before.
/// The model is a stand-in, the book lives in a throwaway suite and the
/// photos in an in-memory store. The newer chapter is asked first. Most
/// tests ask one chapter at a time, so the order is the test's; the last
/// ones ask a cloud model many at once (the 12-06 throttling plan).
@MainActor
final class ChapterJudgeRunnerTests: XCTestCase {
    private var container: ModelContainer?
    private var defaults: UserDefaults!
    private var suiteName = ""

    /// What the stand-in model was asked, and how it answers now.
    private var calls = 0
    private var reply: (JudgePrompt) throws -> String = { (_: JudgePrompt) throws -> String in throw AIFailure.http(status: 401) }
    /// An answer that takes its time, used instead of `reply` when set.
    private var replyLater: ((JudgePrompt) async throws -> String)?
    private var engine: ChapterJudgeEngine = .cloud
    private var setupWorksAt: Date?
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    /// Whether every chapter is shared; nil while that is not known.
    private var isShared: Bool? = false
    /// What happens while a question waits for its turn.
    private var inLine: (() -> Void)?

    private let answer = #"{"kind":"trip","confidence":"high","reason":"Synthetic: a few days away."}"#

    override func setUp() {
        super.setUp()
        suiteName = "ChapterJudgeRunnerTests-\(UUID().uuidString)"
        defaults = temporaryDefaults(suiteName)
    }

    override func tearDown() {
        container = nil
        super.tearDown()
    }

    /// Synthetic chapters a week apart (two unless asked), three photos
    /// each one a day unless `photos` says otherwise, no places; the last
    /// is the newest.
    private func chapters(_ count: Int = 2, photos: [Int] = []) throws -> [Trip] {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext
        var made: [Trip] = []
        for index in 0..<count {
            let start: Double = 1_700_000_000 + Double(index) * 604_800
            let photoCount: Int = index < photos.count ? photos[index] : 3
            // The dates the grouping gives a chapter: the runner asks the
            // newest first by them.
            let trip = Trip(id: "synthetic-trip-\(index)", name: "Synthetic trip \(index)",
                            startDate: Date(timeIntervalSince1970: start),
                            endDate: Date(timeIntervalSince1970: start + Double(max(photoCount - 1, 0)) * 86_400))
            context.insert(trip)
            for photo in 0..<photoCount {
                let date = Date(timeIntervalSince1970: start + Double(photo) * 86_400)
                context.insert(MediaItem(id: "synthetic-\(index)-\(photo)", captureDate: date, kind: .photo, trip: trip))
            }
            made.append(trip)
        }
        try context.save()
        return made
    }

    /// One at a time unless `manyAtOnce`, as a cloud model is asked.
    private func runner(asksAgain: Bool, manyAtOnce: Bool = false) -> ChapterJudgeRunner {
        var tools = ChapterJudgeRunner.Tools()
        tools.engine = { [unowned self] in self.engine }
        tools.answer = { [unowned self] (prompt: JudgePrompt, _: ChapterJudgeEngine, beforeSending: @escaping @MainActor @Sendable () async throws -> Void) async throws -> String in
            self.inLine?()
            try await beforeSending()
            self.calls += 1
            if let later = self.replyLater { return try await later(prompt) }
            return try self.reply(prompt)
        }
        if !manyAtOnce {
            tools.oneAtATime = { (_: ChapterJudgeEngine) -> Bool in true }
        }
        let defaults: UserDefaults = self.defaults
        tools.decisions = { defaults }
        tools.asksAgain = { asksAgain }
        tools.setupWorksAt = { [unowned self] in self.setupWorksAt }
        tools.now = { [unowned self] in self.clock }
        tools.sharing = { [unowned self] (_: ModelContext) -> (String) -> Bool? in
            let shared: Bool? = self.isShared
            return { (_: String) -> Bool? in shared }
        }
        return ChapterJudgeRunner(tools: tools)
    }

    private var book: ChapterJudgeBook { ChapterJudgeStore.book(defaults: defaults) }

    /// How many photos the question says the chapter has ("- Photos: 3 on ...").
    private func photoCount(in prompt: JudgePrompt) -> Int? {
        let line: String? = prompt.user.components(separatedBy: "\n").first { (line: String) -> Bool in line.hasPrefix("- Photos: ") }
        guard let line else { return nil }
        return Int(line.dropFirst("- Photos: ".count).prefix { (character: Character) -> Bool in character.isNumber })
    }

    private func pass(_ runner: ChapterJudgeRunner, _ trips: [Trip]) async {
        await runner.run(trips: trips, places: KnownPlaceBook(), found: [])
    }

    /// Waits, in real time, until `condition` holds (at most 10 seconds).
    private func eventually(_ what: String, _ condition: () -> Bool) async {
        for _ in 0..<2_000 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("never: \(what)")
    }

    func testTheSwitchIsOnUnlessSetOff() {
        XCTAssertTrue(ChapterJudgeMisses.isEnabled(in: defaults), "Not set, the switch is off")
        // A launch argument comes as text: `-MomentsChapterJudgeAsksAgain NO`.
        defaults.set("NO", forKey: ChapterJudgeMisses.key)
        XCTAssertFalse(ChapterJudgeMisses.isEnabled(in: defaults), "-MomentsChapterJudgeAsksAgain NO left it on")
        defaults.set("YES", forKey: ChapterJudgeMisses.key)
        XCTAssertTrue(ChapterJudgeMisses.isEnabled(in: defaults), "-MomentsChapterJudgeAsksAgain YES left it off")
        defaults.set(false, forKey: ChapterJudgeMisses.key)
        XCTAssertFalse(ChapterJudgeMisses.isEnabled(in: defaults), "Set off, it is on")
        defaults.set(true, forKey: ChapterJudgeMisses.key)
        XCTAssertTrue(ChapterJudgeMisses.isEnabled(in: defaults), "Set on, it is off")
    }

    func testAWrongKeyCostsOneRequestAndTheChaptersAreAskedAgainOnceTheSetupWorks() async throws {
        let trips = try chapters()
        let ids: [String] = trips.map(\.id)
        let runner = runner(asksAgain: true)
        await pass(runner, trips)
        XCTAssertEqual(calls, 1, "after the first chapter was turned down, the other was still asked")
        XCTAssertEqual(Set(book.misses(among: ids).keys), Set(ids))
        XCTAssertEqual(book.misses(among: ids)[ids[0]]?.failure.kind, .badKey)
        XCTAssertEqual(book.verdict(for: ids[0])?.source, .rules)

        // A minute later: the key is still wrong as far as anyone knows.
        clock = clock.addingTimeInterval(60)
        await pass(runner, trips)
        XCTAssertEqual(calls, 1)

        // Settings found the setup working: both are asked, and answered.
        setupWorksAt = clock
        clock = clock.addingTimeInterval(1)
        let answer = self.answer
        reply = { (_: JudgePrompt) throws -> String in answer }
        await pass(runner, trips)
        XCTAssertEqual(calls, 3)
        XCTAssertTrue(book.misses(among: ids).isEmpty)
        XCTAssertEqual(book.verdict(for: ids[0])?.source, .model)
        XCTAssertEqual(book.shownKind(for: ids[1]), .trip)

        // Answered: not asked again.
        clock = clock.addingTimeInterval(3_600)
        await pass(runner, trips)
        XCTAssertEqual(calls, 3)
    }

    func testAServiceThatComesRightByItselfIsAskedAgainAfterThePause() async throws {
        let trips = try chapters()
        let ids: [String] = trips.map(\.id)
        reply = { (_: JudgePrompt) throws -> String in throw AIFailure.http(status: 500) }
        let runner = runner(asksAgain: true)
        await pass(runner, trips)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(book.misses(among: ids)[ids[1]]?.failure.kind, .serverError)

        clock = clock.addingTimeInterval(30)
        await pass(runner, trips)
        XCTAssertEqual(calls, 1, "asked again before the pause was over")

        clock = clock.addingTimeInterval(31)
        let answer = self.answer
        reply = { (_: JudgePrompt) throws -> String in answer }
        await pass(runner, trips)
        XCTAssertEqual(calls, 3)
        XCTAssertTrue(book.misses(among: ids).isEmpty)
    }

    func testAnAnswerThatIsNoVerdictIsAMissThatHoldsUpNoOtherChapter() async throws {
        let trips = try chapters()
        reply = { (_: JudgePrompt) throws -> String in "Sure! These look like lovely days." }
        await pass(runner(asksAgain: true), trips)
        XCTAssertEqual(calls, 2, "an answer in the wrong form can be this chapter's own: the other is still asked")
        let misses = book.misses(among: trips.map(\.id))
        XCTAssertEqual(misses[trips[0].id]?.failure.kind, .badAnswer)
        XCTAssertEqual(misses[trips[1].id]?.failure.kind, .badAnswer)
    }

    func testAnAnswerInTheWrongFormTwiceInARowIsTakenForTheSetups() async throws {
        let trips = try chapters(3)
        let ids: [String] = trips.map(\.id)
        reply = { (_: JudgePrompt) throws -> String in "Sure! These look like lovely days." }
        await pass(runner(asksAgain: true), trips)
        XCTAssertEqual(calls, 2, "after two chapters in a row failed the same way, the third was still asked")
        XCTAssertEqual(book.misses(among: ids).count, 3)
        XCTAssertEqual(book.misses(among: ids)[ids[0]]?.failure.kind, .badAnswer)
    }

    func testTwoChaptersFailingOnTheirOwnDoNotKeepTheOthersFromBeingAsked() async throws {
        // The oldest chapter (four photos) is answered; the two newer ones
        // never are, as a prompt too long for the on-device model.
        let trips = try chapters(3, photos: [4])
        let ids: [String] = trips.map(\.id)
        let answer = self.answer
        reply = { (prompt: JudgePrompt) throws -> String in
            guard prompt.user.contains("Photos: 4 on") else { throw NSError(domain: "SyntheticModelError", code: 7) }
            return answer
        }
        let runner = runner(asksAgain: true)
        await pass(runner, trips)
        XCTAssertEqual(calls, 2, "two failures alike in a row hold up the rest")
        XCTAssertEqual(book.verdicts[ids[0]]?.modelMiss?.heldUp, true)
        XCTAssertEqual(book.verdicts[ids[1]]?.modelMiss?.heldUp, false)

        // Asked again: the chapter held up goes first, and is answered.
        clock = clock.addingTimeInterval(10 * 60)
        await pass(runner, trips)
        XCTAssertEqual(calls, 5)
        XCTAssertEqual(book.verdict(for: ids[0])?.source, .model)
        XCTAssertEqual(book.misses(among: ids).keys.sorted(), [ids[1], ids[2]])
    }

    func testAHoldUpCountsTheServicesWaitFromWhenItAsked() async throws {
        let trips = try chapters(3)
        let ids: [String] = trips.map(\.id)
        let start = clock
        // The newest chapter's answer is in the wrong form; the service
        // then takes 500 s to say it is busy and asks for ten minutes.
        reply = { [unowned self] (_: JudgePrompt) throws -> String in
            if self.calls == 1 { return "Sure! These look like lovely days." }
            self.clock = self.clock.addingTimeInterval(500)
            throw AIFailure.http(status: 429, headers: ["Retry-After": "600"])
        }
        await pass(runner(asksAgain: true), trips)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(book.verdicts[ids[2]]?.modelMiss?.at, start)
        XCTAssertEqual(book.verdicts[ids[1]]?.modelMiss?.at, start.addingTimeInterval(500))
        XCTAssertEqual(book.verdicts[ids[0]]?.modelMiss?.at, start.addingTimeInterval(500))
        XCTAssertEqual(book.verdicts[ids[0]]?.modelMiss?.askAgainAt, start.addingTimeInterval(1_100))
    }

    func testChangedPhotosComeFirstThenTheChaptersHeldUpThenTheOnesThatFailed() async throws {
        let trips = try chapters(3, photos: [2, 4, 5])
        let ids: [String] = trips.map(\.id)
        let runner = runner(asksAgain: true)
        await pass(runner, trips)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(book.verdicts[ids[2]]?.modelMiss?.heldUp, false)
        XCTAssertEqual(book.verdicts[ids[1]]?.modelMiss?.heldUp, true)

        // A photo joins the oldest chapter; then Settings finds the setup working.
        let context = try XCTUnwrap(container?.mainContext)
        context.insert(MediaItem(id: "synthetic-0-2", captureDate: Date(timeIntervalSince1970: 1_700_000_000 + 2 * 86_400), kind: .photo, trip: trips[0]))
        try context.save()
        clock = clock.addingTimeInterval(60)
        setupWorksAt = clock
        clock = clock.addingTimeInterval(1)
        var order: [Int] = []
        let answer = self.answer
        reply = { [unowned self] (prompt: JudgePrompt) throws -> String in
            order.append(self.photoCount(in: prompt) ?? 0)
            return answer
        }
        await pass(runner, trips)
        XCTAssertEqual(order, [3, 4, 5], "asked in the wrong order")
        XCTAssertTrue(book.misses(among: ids).isEmpty)
    }

    func testAllAPassMissedCarryOneTimeAndAreAskedAgainTogether() async throws {
        let trips = try chapters()
        let ids: [String] = trips.map(\.id)
        let start = clock
        // Each question takes the service half a minute to turn down.
        reply = { [unowned self] (_: JudgePrompt) throws -> String in
            self.clock = self.clock.addingTimeInterval(30)
            throw AIFailure.http(status: 422)
        }
        await pass(runner(asksAgain: true), trips)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(book.verdicts[ids[0]]?.modelMiss?.at, start.addingTimeInterval(30))
        XCTAssertEqual(book.verdicts[ids[1]]?.modelMiss?.at, start.addingTimeInterval(30))
        XCTAssertEqual(book.askAgainTimes(among: ids).count, 1)
        XCTAssertEqual(book.verdicts[ids[0]]?.judgedAt, start.addingTimeInterval(60), "the verdict keeps its own time")
    }

    func testAChapterTheModelDeclinesHoldsUpNoOtherAndWaitsForTheSetup() async throws {
        let trips = try chapters()
        let ids: [String] = trips.map(\.id)
        let answer = self.answer
        // The newer chapter is declined.
        reply = { [unowned self] (_: JudgePrompt) throws -> String in
            if self.calls == 1 { throw AIFailure(.refused) }
            return answer
        }
        let runner = runner(asksAgain: true)
        await pass(runner, trips)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(book.misses(among: ids).keys.sorted(), [ids[1]])
        XCTAssertEqual(book.misses(among: ids)[ids[1]]?.failure.kind, .refused)
        XCTAssertEqual(book.verdict(for: ids[0])?.source, .model)

        // Declined: not asked again by itself, however long.
        clock = clock.addingTimeInterval(30 * 86_400)
        await pass(runner, trips)
        XCTAssertEqual(calls, 2)
        // Settings found the setup working (another model, say): asked again.
        setupWorksAt = clock
        clock = clock.addingTimeInterval(1)
        await pass(runner, trips)
        XCTAssertEqual(calls, 3)
        XCTAssertTrue(book.misses(among: ids).isEmpty)
    }

    func testAnErrorNoServiceNamedHoldsUpNoOtherChapter() async throws {
        let trips = try chapters()
        let ids: [String] = trips.map(\.id)
        let answer = self.answer
        // As the on-device model's own errors (a guardrail, a context too long).
        reply = { [unowned self] (_: JudgePrompt) throws -> String in
            if self.calls == 1 { throw NSError(domain: "SyntheticModelError", code: 7) }
            return answer
        }
        await pass(runner(asksAgain: true), trips)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(book.misses(among: ids)[ids[1]]?.failure.kind, .other)
        XCTAssertNil(book.misses(among: ids)[ids[0]])
        XCTAssertEqual(book.verdict(for: ids[0])?.source, .model)
    }

    func testAShortWaitTheServiceAsksForBringsNoPassSooner() async throws {
        let trips = try chapters()
        let ids: [String] = trips.map(\.id)
        reply = { (_: JudgePrompt) throws -> String in throw AIFailure.http(status: 429, headers: ["Retry-After": "5"]) }
        let runner = runner(asksAgain: true)
        await pass(runner, trips)
        XCTAssertEqual(calls, 1, "a busy service holds up the pass")
        XCTAssertEqual(book.misses(among: ids)[ids[0]]?.failure.kind, .rateLimited)

        // The service said five seconds; the page asks after a minute at the soonest.
        clock = clock.addingTimeInterval(10)
        await pass(runner, trips)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(book.nextAskAgain(among: ids, after: clock), clock.addingTimeInterval(50))

        // Due: the chapter held up last time is asked first and fails the
        // same way; the other is marked again as it was, without being
        // asked, and both wait longer now.
        clock = clock.addingTimeInterval(50)
        await pass(runner, trips)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(book.verdicts[ids[0]]?.modelMiss?.count, 2)
        XCTAssertEqual(book.verdicts[ids[1]]?.modelMiss?.count, 2)
        XCTAssertEqual(book.nextAskAgain(among: ids, after: clock), clock.addingTimeInterval(5 * 60))
        XCTAssertEqual(book.verdict(for: ids[0])?.source, .rules)
    }

    func testARequestStoppedWithoutAReasonLeavesTheChapterAsItWas() async throws {
        let trips = try chapters()
        let ids: [String] = trips.map(\.id)
        // Its session went away while the pass goes on.
        reply = { (_: JudgePrompt) throws -> String in throw URLError(.cancelled) }
        let runner = runner(asksAgain: true)
        await pass(runner, trips)
        XCTAssertEqual(calls, 2)
        XCTAssertNil(book.verdict(for: ids[0]), "a chapter no model answered was kept as judged")
        XCTAssertNil(book.verdict(for: ids[1]))

        let answer = self.answer
        reply = { (_: JudgePrompt) throws -> String in answer }
        await pass(runner, trips)
        XCTAssertEqual(calls, 4)
        XCTAssertEqual(book.verdict(for: ids[0])?.source, .model)
    }

    func testWithTheSwitchOffARequestStoppedWithoutAReasonKeepsTheRulesVerdictAsBefore() async throws {
        let trips = try chapters()
        reply = { (_: JudgePrompt) throws -> String in throw URLError(.cancelled) }
        await pass(runner(asksAgain: false), trips)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(book.verdict(for: trips[0].id)?.source, .rules)
        XCTAssertTrue(book.misses(among: trips.map(\.id)).isEmpty)
    }

    func testThePersonsAnswerWhileTheModelIsAskedStaysTheirs() async throws {
        let trips = try chapters()
        let ids: [String] = trips.map(\.id)
        let defaults: UserDefaults = self.defaults
        let evidence = SegmentEvidence(start: Date(timeIntervalSince1970: 1_700_604_800), end: Date(timeIntervalSince1970: 1_700_777_600),
                                       dayCount: 3, weekendDayCount: 0, photoCount: 3, photoDayCount: 3, workHourShare: 0.2)
        // The person answers about the newer chapter while the model is asked about it.
        reply = { [unowned self] (_: JudgePrompt) throws -> String in
            if self.calls == 1 {
                ChapterJudgeStore.change(defaults: defaults) { (book: inout ChapterJudgeBook) in
                    _ = book.decide(.homeVisit, for: ids[1], title: "Synthetic trip 1", evidence: evidence, now: self.clock)
                }
            }
            throw AIFailure.http(status: 401)
        }
        let runner = runner(asksAgain: true)
        await pass(runner, trips)
        XCTAssertEqual(book.verdict(for: ids[1])?.source, .person)
        XCTAssertEqual(book.shownKind(for: ids[1]), .homeVisit)
        XCTAssertNil(book.verdicts[ids[1]]?.modelMiss)
        XCTAssertEqual(book.misses(among: ids).keys.sorted(), [ids[0]])

        // Settings found the setup working: only the other chapter is asked.
        clock = clock.addingTimeInterval(60)
        setupWorksAt = clock
        clock = clock.addingTimeInterval(1)
        let answer = self.answer
        reply = { (_: JudgePrompt) throws -> String in answer }
        await pass(runner, trips)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(book.shownKind(for: ids[1]), .homeVisit)
        XCTAssertEqual(book.verdict(for: ids[0])?.source, .model)
    }

    func testWithNoModelTheRulesAloneTakeTheMarksOff() async throws {
        let trips = try chapters()
        let ids: [String] = trips.map(\.id)
        let runner = runner(asksAgain: true)
        await pass(runner, trips)
        XCTAssertEqual(book.misses(among: ids).count, 2)

        // AI turned off, or no model can run: judged by the rules alone.
        engine = .rules
        clock = clock.addingTimeInterval(60)
        await pass(runner, trips)
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(book.misses(among: ids).isEmpty)
        XCTAssertEqual(book.verdict(for: ids[0])?.source, .rules)
    }

    func testMarksLeftByARunWithTheSwitchOnGoOnceItIsOff() async throws {
        let trips = try chapters()
        let ids: [String] = trips.map(\.id)
        await pass(runner(asksAgain: true), trips)
        XCTAssertEqual(book.misses(among: ids).count, 2)

        // Off: each marked chapter is judged again once, as before, unmarked.
        let off = runner(asksAgain: false)
        await pass(off, trips)
        XCTAssertEqual(calls, 3)
        XCTAssertTrue(book.misses(among: ids).isEmpty)
        XCTAssertEqual(book.verdict(for: ids[0])?.source, .rules)
        clock = clock.addingTimeInterval(86_400)
        await pass(off, trips)
        XCTAssertEqual(calls, 3)
    }

    func testWithTheSwitchOffEveryChapterIsAskedAndNothingIsMarked() async throws {
        let trips = try chapters()
        let ids: [String] = trips.map(\.id)
        let runner = runner(asksAgain: false)
        await pass(runner, trips)
        XCTAssertEqual(calls, 2, "each chapter is asked, as before")
        XCTAssertTrue(book.misses(among: ids).isEmpty)
        XCTAssertEqual(book.verdict(for: ids[0])?.source, .rules)

        // Judged: not asked again, even once the setup works.
        setupWorksAt = clock.addingTimeInterval(10)
        clock = clock.addingTimeInterval(3_600)
        let answer = self.answer
        reply = { (_: JudgePrompt) throws -> String in answer }
        await pass(runner, trips)
        XCTAssertEqual(calls, 2)
    }

    // MARK: - Many at once

    func testACloudModelIsAskedManyAtOnceOnceTheFirstIsAnswered() async throws {
        let trips = try chapters(8, photos: [1, 2, 3, 4, 5, 6, 7, 8])
        let ids: [String] = trips.map(\.id)
        let gate = Gate()
        var out = 0
        var most = 0
        var outAtArrival: [Int] = []
        let answer = self.answer
        replyLater = { [unowned self] (prompt: JudgePrompt) async throws -> String in
            out += 1
            most = max(most, out)
            outAtArrival.append(out)
            defer { out -= 1 }
            // The newest is answered at once; the rest wait to be let go.
            if self.photoCount(in: prompt) != 8 { await gate.pass() }
            return answer
        }
        let runner = runner(asksAgain: true, manyAtOnce: true)
        let run = Task { await self.pass(runner, trips) }
        await eventually("the other seven asked together") { out == 7 }
        XCTAssertEqual(runner.total, 8)
        XCTAssertEqual(runner.done, 1)
        XCTAssertTrue(runner.isRunning)
        gate.open()
        await run.value
        XCTAssertEqual(calls, 8)
        XCTAssertEqual(outAtArrival.first, 1, "the first went alone")
        XCTAssertEqual(most, 7)
        for id in ids {
            XCTAssertEqual(book.verdict(for: id)?.source, .model)
        }
        XCTAssertFalse(runner.isRunning)
        XCTAssertEqual(runner.total, 0)
    }

    func testAskedManyAtOnceTheVerdictsAreTheSameAsOneAtATime() async throws {
        // Twelve chapters, each its own kind of answer; one is declined.
        let trips = try chapters(12, photos: Array(1...12))
        let ids: [String] = trips.map(\.id)
        let keys = ["trip", "businessTrip", "homeVisit", "daily"]
        let confidences = ["high", "medium", "low"]
        func answer(_ photos: Int) throws -> String {
            if photos == 5 { throw AIFailure(.refused) }
            return #"{"kind":"\#(keys[photos % keys.count])","confidence":"\#(confidences[photos % confidences.count])","reason":"Synthetic answer \#(photos)."}"#
        }
        reply = { [unowned self] (prompt: JudgePrompt) throws -> String in try answer(self.photoCount(in: prompt) ?? 0) }
        await pass(runner(asksAgain: true), trips)
        let oneAtATime = book.verdicts
        XCTAssertEqual(oneAtATime.count, 12)
        XCTAssertEqual(calls, 12)

        // Again from a clean book, many at once, answers coming back in
        // another order than asked: the newest last.
        defaults.removeObject(forKey: ChapterJudgeStore.key)
        calls = 0
        replyLater = { [unowned self] (prompt: JudgePrompt) async throws -> String in
            let photos = self.photoCount(in: prompt) ?? 0
            if photos != 12 { try await Task.sleep(nanoseconds: UInt64(13 - photos) * 3_000_000) }
            return try answer(photos)
        }
        await pass(runner(asksAgain: true, manyAtOnce: true), trips)
        XCTAssertEqual(calls, 12)
        XCTAssertEqual(book.verdicts, oneAtATime)
        XCTAssertEqual(book.misses(among: ids).keys.sorted(), [ids[4]])
    }

    func testAWrongKeyCostsOneRequestWhenManyCouldGoAtOnce() async throws {
        let trips = try chapters(6)
        let ids: [String] = trips.map(\.id)
        replyLater = { (_: JudgePrompt) async throws -> String in
            // Slow to say no: the others would have gone meanwhile.
            try await Task.sleep(nanoseconds: 50_000_000)
            throw AIFailure.http(status: 401)
        }
        await pass(runner(asksAgain: true, manyAtOnce: true), trips)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(book.misses(among: ids).count, 6)
        XCTAssertEqual(book.verdicts[ids[5]]?.modelMiss?.heldUp, false)
        for id in ids.dropLast() {
            XCTAssertEqual(book.verdicts[id]?.modelMiss?.heldUp, true)
            XCTAssertEqual(book.verdicts[id]?.modelMiss?.failure.kind, .badKey)
        }
    }

    func testAnswersInTheWrongFormCostTwoRequestsWhenManyCouldGoAtOnce() async throws {
        // A model that ignores the form: its first answer opens nothing, and
        // a second alike holds up the rest, as one at a time.
        let trips = try chapters(6)
        let ids: [String] = trips.map(\.id)
        replyLater = { (_: JudgePrompt) async throws -> String in
            // Slow to answer: the others would have gone meanwhile.
            try await Task.sleep(nanoseconds: 50_000_000)
            return "Sure! These look like lovely days."
        }
        await pass(runner(asksAgain: true, manyAtOnce: true), trips)
        XCTAssertEqual(calls, 2, "an answer in the wrong form let the others go at once")
        XCTAssertEqual(book.misses(among: ids).count, 6)
        XCTAssertEqual(book.misses(among: ids)[ids[5]]?.failure.kind, .badAnswer)
        XCTAssertEqual(book.verdicts[ids[0]]?.modelMiss?.heldUp, true)
    }

    func testWhatWasAskedBeforeAHoldUpIsTakenAsItComesBack() async throws {
        // Photos 1 to 6: the newest (six photos) is asked first.
        let trips = try chapters(6, photos: Array(1...6))
        let ids: [String] = trips.map(\.id)
        let gate = Gate()
        var asked: Set<Int> = []
        let answer = self.answer
        replyLater = { [unowned self] (prompt: JudgePrompt) async throws -> String in
            let photos = self.photoCount(in: prompt) ?? 0
            asked.insert(photos)
            switch photos {
            case 6: return answer
            // The key stops working: this one hears it at once.
            case 4: throw AIFailure.http(status: 401)
            default:
                await gate.pass()
                return answer
            }
        }
        let runner = runner(asksAgain: true, manyAtOnce: true)
        let run = Task { await self.pass(runner, trips) }
        // The chapters not asked are marked while those asked still wait.
        await eventually("the held-up chapters marked") {
            ids.filter { (id: String) -> Bool in self.book.verdicts[id]?.modelMiss?.heldUp == true }.count == 6 - asked.count
        }
        gate.open()
        await run.value
        XCTAssertEqual(calls, asked.count)
        XCTAssertTrue(asked.isSuperset(of: [6, 5, 4]), "the one let go with the first answer was asked")
        for photos in 1...6 {
            let id = ids[photos - 1]
            if photos == 4 {
                XCTAssertEqual(book.verdicts[id]?.modelMiss?.failure.kind, .badKey)
                XCTAssertEqual(book.verdicts[id]?.modelMiss?.heldUp, false)
            } else if asked.contains(photos) {
                XCTAssertEqual(book.verdict(for: id)?.source, .model, "asked before the hold-up, answered after it")
                XCTAssertNil(book.verdicts[id]?.modelMiss)
            } else {
                XCTAssertEqual(book.verdicts[id]?.modelMiss?.failure.kind, .badKey)
                XCTAssertEqual(book.verdicts[id]?.modelMiss?.heldUp, true)
            }
        }
    }

    func testAPassStoppedHalfwayLeavesTheRestForTheNextAndAsksNothingWrittenAgain() async throws {
        // Photos 1 to 10: the four newest are answered at once, the rest
        // wait until the app quits (the pass is cancelled).
        let trips = try chapters(10, photos: Array(1...10))
        let ids: [String] = trips.map(\.id)
        var asked: [Int] = []
        var waiting = true
        let answer = self.answer
        replyLater = { [unowned self] (prompt: JudgePrompt) async throws -> String in
            let photos = self.photoCount(in: prompt) ?? 0
            asked.append(photos)
            if photos <= 6 {
                while waiting { try await Task.sleep(nanoseconds: 5_000_000) }
            }
            return answer
        }
        let runner = runner(asksAgain: true, manyAtOnce: true)
        let first = Task { await self.pass(runner, trips) }
        await eventually("the four newest answered and the rest asked") {
            asked.count == 10 && ids.filter { (id: String) -> Bool in self.book.verdict(for: id)?.source == .model }.count == 4
        }
        first.cancel()
        await first.value
        XCTAssertFalse(runner.isRunning)
        let written: [String] = ids.filter { (id: String) -> Bool in book.verdict(for: id) != nil }
        XCTAssertEqual(written, Array(ids[6...]), "only what was answered is written")
        XCTAssertTrue(book.misses(among: ids).isEmpty, "a question the app stopped is no miss")

        // Opened again: the rest are asked, each once; nothing written is asked again.
        waiting = false
        asked = []
        await pass(runner, trips)
        XCTAssertEqual(asked.sorted(), Array(1...6))
        for id in ids {
            XCTAssertEqual(book.verdict(for: id)?.source, .model)
        }
    }

    // MARK: The words written on a chapter

    /// Writes on a chapter's first photo, as one of the two.
    private func write(_ text: String, on trip: Trip, partner: Bool = false) throws {
        let item: MediaItem = try XCTUnwrap(trip.orderedItems.first)
        let context: ModelContext = try XCTUnwrap(trip.modelContext)
        context.insert(Memory(text: text, author: partner ? .partner : .me,
                              authorAccountID: partner ? "partner" : MomentsAccount.localID, mediaItem: item))
        try context.save()
    }

    /// Answers every question with a trip, and keeps what was asked.
    private func answerAll(_ asked: @escaping (String) -> Void) {
        let answer: String = self.answer
        reply = { (prompt: JudgePrompt) throws -> String in
            asked(prompt.user)
            return answer
        }
    }

    func testThePartnersWordsGoOnlyFromASharedChapter() async throws {
        for (shared, theirs) in [(true, true), (false, false), (nil, false)] as [(Bool?, Bool)] {
            defaults.removeObject(forKey: ChapterJudgeStore.key)
            isShared = shared
            let trips = try chapters(1)
            try write("A synthetic week off", on: trips[0])
            try write("Synthetic partner line", on: trips[0], partner: true)
            var sheet = ""
            answerAll { sheet = $0 }
            await pass(runner(asksAgain: true), trips)
            XCTAssertTrue(sheet.contains("the person: \"A synthetic week off\""), "\(String(describing: shared))")
            XCTAssertEqual(sheet.contains("Synthetic partner line"), theirs, "\(String(describing: shared))")
        }
    }

    func testChangedWordsAskAgainOnceADayAndAFailureKeepsTheVerdict() async throws {
        let trips = try chapters()
        let id: String = trips[0].id
        var sheets: [String] = []
        answerAll { sheets.append($0) }
        let runner = runner(asksAgain: true)
        await pass(runner, trips)
        XCTAssertEqual(calls, 2)

        // Written after it was judged: asked again, that chapter alone. The
        // model fails, and nothing about the chapter changes.
        try write("Synthetic visit to the family", on: trips[0])
        let answering = reply
        reply = { (_: JudgePrompt) throws -> String in throw AIFailure.http(status: 500) }
        await pass(runner, trips)
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(book.verdict(for: id)?.source, .model)
        XCTAssertTrue(book.misses(among: trips.map(\.id)).isEmpty)

        // The same day it is left alone; the next day it is asked once.
        reply = answering
        clock = clock.addingTimeInterval(3_600)
        await pass(runner, trips)
        XCTAssertEqual(calls, 3)
        clock = clock.addingTimeInterval(ChapterJudgeBook.wordsPause)
        await pass(runner, trips)
        XCTAssertEqual(calls, 4)
        XCTAssertTrue(sheets.last?.contains("Synthetic visit to the family") == true)
        clock = clock.addingTimeInterval(ChapterJudgeBook.wordsPause * 2)
        await pass(runner, trips)
        XCTAssertEqual(calls, 4, "asked again though nothing changed")
    }

    func testALibraryFullOfWordsIsAskedAgainTenChaptersADay() async throws {
        let trips = try chapters(12)
        answerAll { _ in }
        let runner = runner(asksAgain: true)
        await pass(runner, trips)
        XCTAssertEqual(calls, 12)
        for trip in trips { try write("Synthetic words", on: trip) }
        await pass(runner, trips)
        await pass(runner, trips)
        XCTAssertEqual(calls, 22)
        clock = clock.addingTimeInterval(ChapterJudgeBook.wordsPause + 1)
        await pass(runner, trips)
        await pass(runner, trips)
        XCTAssertEqual(calls, 24)
    }

    /// At launch iCloud has not said yet what is shared: without the
    /// partner's words the chapter would look changed each time.
    func testNothingIsAskedForItsWordsWhileSharingIsNotKnown() async throws {
        isShared = true
        let trips = try chapters(1)
        try write("Synthetic partner line", on: trips[0], partner: true)
        answerAll { _ in }
        let runner = runner(asksAgain: true)
        await pass(runner, trips)
        isShared = nil
        await pass(runner, trips)
        isShared = true
        await pass(runner, trips)
        XCTAssertEqual(calls, 1)
        isShared = false
        await pass(runner, trips)
        XCTAssertEqual(calls, 2, "no longer shared: judged without the partner's words")
    }

    /// A question can wait in the service's line long after it was made ready.
    func testWordsNoLongerSharedOrDeletedMeanwhileAreNotSent() async throws {
        isShared = true
        let trips = try chapters(1)
        try write("Synthetic partner line", on: trips[0], partner: true)
        var sheets: [String] = []
        answerAll { sheets.append($0) }
        let runner = runner(asksAgain: true)
        inLine = { [unowned self] in self.isShared = false }
        await pass(runner, trips)
        XCTAssertEqual(calls, 0)
        XCTAssertNil(book.verdict(for: trips[0].id), "called off, it waits for the next pass")

        isShared = true
        let memory: Memory = try XCTUnwrap(trips[0].orderedItems.first?.memories.first)
        inLine = {
            memory.modelContext?.delete(memory)
            try? trips[0].modelContext?.save()
        }
        await pass(runner, trips)
        XCTAssertEqual(calls, 0)

        inLine = nil
        await pass(runner, trips)
        XCTAssertEqual(calls, 1)
        XCTAssertFalse(sheets[0].contains("Synthetic partner line"))
        XCTAssertEqual(book.verdict(for: trips[0].id)?.source, .model)
    }

    func testWordsNeverTakeAChapterAwayOrOverruleThePerson() async throws {
        let trips = try chapters(1)
        let id: String = trips[0].id
        answerAll { _ in }
        let runner = runner(asksAgain: true)
        await pass(runner, trips)
        try write("Synthetic ordinary day", on: trips[0])
        reply = { (_: JudgePrompt) throws -> String in #"{"kind":"daily","confidence":"high","reason":"Synthetic."}"# }
        await pass(runner, trips)
        XCTAssertEqual(calls, 2)
        XCTAssertTrue(book.removals(among: [id]).isEmpty)

        // The person answers while the model is asked: their answer stays.
        try write("Synthetic second line", on: trips[0])
        clock = clock.addingTimeInterval(ChapterJudgeBook.wordsPause + 1)
        let evidence: SegmentEvidence = try XCTUnwrap(ChapterJudgeEvidence.evidence(of: trips[0], places: KnownPlaceBook(), found: []))
        let defaults: UserDefaults = self.defaults
        let answer: String = self.answer
        let now: Date = clock
        reply = { (_: JudgePrompt) throws -> String in
            ChapterJudgeStore.change(defaults: defaults) { $0.decide(.homeVisit, for: id, title: "Synthetic", evidence: evidence, now: now) }
            return answer
        }
        await pass(runner, trips)
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(book.verdict(for: id)?.kind, .homeVisit)
        XCTAssertEqual(book.verdict(for: id)?.source, .person)
    }
}

/// Holds the stand-in model's answers until the test lets them go.
@MainActor
private final class Gate {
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
