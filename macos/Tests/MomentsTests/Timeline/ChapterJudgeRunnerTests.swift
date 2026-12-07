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
/// photos in an in-memory store. The newer chapter is asked first.
@MainActor
final class ChapterJudgeRunnerTests: XCTestCase {
    private var container: ModelContainer?
    private var defaults: UserDefaults!
    private var suiteName = ""

    /// What the stand-in model was asked, and how it answers now.
    private var calls = 0
    private var reply: (JudgePrompt) throws -> String = { (_: JudgePrompt) throws -> String in throw AIFailure.http(status: 401) }
    private var engine: ChapterJudgeEngine = .cloud
    private var setupWorksAt: Date?
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)

    private let answer = #"{"kind":"trip","confidence":"high","reason":"Synthetic: a few days away."}"#

    override func setUp() {
        super.setUp()
        suiteName = "ChapterJudgeRunnerTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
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

    private func runner(asksAgain: Bool) -> ChapterJudgeRunner {
        var tools = ChapterJudgeRunner.Tools()
        tools.engine = { [unowned self] in self.engine }
        tools.answer = { [unowned self] (prompt: JudgePrompt, _: ChapterJudgeEngine) async throws -> String in
            self.calls += 1
            return try self.reply(prompt)
        }
        let defaults: UserDefaults = self.defaults
        tools.decisions = { defaults }
        tools.asksAgain = { asksAgain }
        tools.setupWorksAt = { [unowned self] in self.setupWorksAt }
        tools.now = { [unowned self] in self.clock }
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
}
