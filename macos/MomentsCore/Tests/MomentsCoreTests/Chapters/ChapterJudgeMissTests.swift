import Foundation
import XCTest
@testable import MomentsCore

/// A chapter the model was asked about and didn't answer (12-05 review,
/// item 7): the rules' verdict is kept and marked, the chapter is asked
/// again when that can help, and the mark goes once the model or the
/// person answers. All dates and words are made up.
final class ChapterJudgeMissTests: XCTestCase {
    /// Friday 2026-01-02 12:00 UTC.
    private let friday = Date(timeIntervalSince1970: 1_767_355_200)
    private let rules = ChapterVerdict(kind: .businessTrip, confidence: .high, source: .rules)
    private let model = ChapterVerdict(kind: .trip, confidence: .high, source: .model)

    private func minutes(_ count: Double) -> Date {
        friday.addingTimeInterval(count * 60)
    }

    func testAWrongKeyKeepsTheRulesVerdictAndIsAskedAgainOnceTheSetupWorks() throws {
        var book = ChapterJudgeBook()
        book.record(rules, for: "c", signature: "s", now: friday, missed: AIFailure.http(status: 401))
        // The rules' kind shows, and the chapter counts as judged for its photos.
        XCTAssertEqual(book.shownKind(for: "c"), .businessTrip)
        XCTAssertFalse(book.needsJudging("c", signature: "s"))
        let miss = try XCTUnwrap(book.verdicts["c"]?.modelMiss)
        XCTAssertEqual(miss.failure.kind, .badKey)
        XCTAssertEqual(miss.count, 1)

        // Only the person can put a key right: Settings finding the setup
        // working brings it back at once, otherwise a try now and then.
        XCTAssertFalse(book.asksAgain("c", now: minutes(5), setupWorksAt: nil))
        XCTAssertFalse(book.asksAgain("c", now: minutes(5), setupWorksAt: minutes(-1)), "a setup that worked before the miss changes nothing")
        XCTAssertTrue(book.asksAgain("c", now: minutes(5), setupWorksAt: minutes(4)))
        XCTAssertTrue(book.asksAgain("c", now: minutes(10), setupWorksAt: nil))

        // Missed again: the next try waits longer, and longer still.
        book.record(rules, for: "c", signature: "s", now: minutes(10), missed: AIFailure.http(status: 401))
        XCTAssertEqual(book.verdicts["c"]?.modelMiss?.count, 2)
        XCTAssertFalse(book.asksAgain("c", now: minutes(39), setupWorksAt: nil))
        XCTAssertTrue(book.asksAgain("c", now: minutes(40), setupWorksAt: nil))
        book.record(rules, for: "c", signature: "s", now: minutes(40), missed: AIFailure.http(status: 401))
        book.record(rules, for: "c", signature: "s", now: minutes(100), missed: AIFailure.http(status: 401))
        XCTAssertEqual(book.verdicts["c"]?.modelMiss?.askAgainAt, minutes(100 + 6 * 60))
    }

    func testMissesThatComeRightByThemselvesAreAskedAgainAfterAPause() {
        var book = ChapterJudgeBook()
        book.record(rules, for: "slow", signature: "s", now: friday, missed: AIFailure(.timedOut, waited: 60))
        XCTAssertFalse(book.asksAgain("slow", now: minutes(0.5), setupWorksAt: nil))
        XCTAssertTrue(book.asksAgain("slow", now: minutes(1), setupWorksAt: nil))
        book.record(rules, for: "slow", signature: "s", now: minutes(1), missed: AIFailure(.timedOut, waited: 60))
        XCTAssertFalse(book.asksAgain("slow", now: minutes(5), setupWorksAt: nil))
        XCTAssertTrue(book.asksAgain("slow", now: minutes(6), setupWorksAt: nil))

        // A short wait the service asked for doesn't make it sooner: a page
        // left open would start a pass every few seconds.
        book.record(rules, for: "busy", signature: "s", now: friday, missed: AIFailure.http(status: 429, headers: ["Retry-After": "20"]))
        XCTAssertEqual(book.verdicts["busy"]?.modelMiss?.failure.kind, .rateLimited)
        XCTAssertFalse(book.asksAgain("busy", now: friday.addingTimeInterval(20), setupWorksAt: nil))
        XCTAssertFalse(book.asksAgain("busy", now: friday.addingTimeInterval(59), setupWorksAt: nil))
        XCTAssertTrue(book.asksAgain("busy", now: minutes(1), setupWorksAt: nil))
        book.record(rules, for: "busy", signature: "s", now: minutes(1), missed: AIFailure.http(status: 503, headers: ["Retry-After": "5"]))
        XCTAssertEqual(book.verdicts["busy"]?.modelMiss?.askAgainAt, minutes(6))
        // A longer one is kept to.
        book.record(rules, for: "later", signature: "s", now: friday, missed: AIFailure.http(status: 429, headers: ["Retry-After": "600"]))
        XCTAssertEqual(book.verdicts["later"]?.modelMiss?.askAgainAt, minutes(10))
    }

    func testOnlyTroubleWithTheSetupOrTheServiceHoldsUpTheChaptersAfterIt() {
        // What can be one chapter's alone: the chapters after it are still asked.
        let thisChaptersOwn: Set<AIFailure.Kind> = [.badRequest, .badAnswer, .refused, .other]
        for kind in AIFailure.Kind.allCases {
            XCTAssertEqual(ModelMiss.holdsUpThePass(AIFailure(kind)), !thisChaptersOwn.contains(kind), "\(kind)")
        }
        XCTAssertTrue(ModelMiss.holdsUpThePass(AIFailure.http(status: 401)))
        XCTAssertTrue(ModelMiss.holdsUpThePass(AIFailure.http(status: 429, headers: ["Retry-After": "20"])))
        XCTAssertFalse(ModelMiss.holdsUpThePass(AIFailure.http(status: 422)))

        // The same way twice in a row: the setup's after all (a provider that
        // takes no such request, a model that never answers in the form).
        for kind: AIFailure.Kind in [.badRequest, .badAnswer, .other] {
            XCTAssertTrue(ModelMiss.holdsUpThePass(AIFailure(kind), after: AIFailure(kind)), "\(kind)")
            XCTAssertFalse(ModelMiss.holdsUpThePass(AIFailure(kind), after: AIFailure(.refused)), "\(kind)")
        }
        XCTAssertFalse(ModelMiss.holdsUpThePass(AIFailure(.badAnswer), after: AIFailure(.other)))
        // Refusals are each chapter's own.
        XCTAssertFalse(ModelMiss.holdsUpThePass(AIFailure(.refused), after: AIFailure(.refused)))
    }

    func testAPassMarksItsMissesWithOneTimeAndAsksAgainWhatCameDueWhileItRan() {
        var book = ChapterJudgeBook()
        book.record(rules, for: "a", signature: "s", now: minutes(1), missed: AIFailure(.offline), missedAt: friday)
        book.record(rules, for: "b", signature: "s", now: minutes(3), missed: AIFailure(.offline), missedAt: friday)
        XCTAssertEqual(book.verdicts["a"]?.modelMiss?.at, friday)
        XCTAssertEqual(book.verdicts["b"]?.judgedAt, minutes(3), "the verdict keeps its own time")
        XCTAssertEqual(book.askAgainTimes(among: ["a", "b"]), [minutes(1)])
        // A pass from 0:30 to 1:30 saw them come due; one from 1:30 on was
        // started after, and asked them itself.
        XCTAssertTrue(book.cameDue(among: ["a", "b"], after: minutes(0.5), by: minutes(1.5)))
        XCTAssertFalse(book.cameDue(among: ["a", "b"], after: minutes(1.5), by: minutes(2)))
        XCTAssertFalse(book.cameDue(among: ["a", "b"], after: minutes(0), by: minutes(0.9)))
    }

    func testAChapterTheModelDeclinedWaitsForTheSetup() {
        var book = ChapterJudgeBook()
        book.record(rules, for: "c", signature: "s", now: friday, missed: AIFailure(.refused))
        XCTAssertNil(book.verdicts["c"]?.modelMiss?.askAgainAt)
        XCTAssertFalse(book.asksAgain("c", now: minutes(60 * 24 * 30), setupWorksAt: nil))
        XCTAssertTrue(book.asksAgain("c", now: minutes(2), setupWorksAt: minutes(1)))
        XCTAssertNil(book.nextAskAgain(among: ["c"], after: friday))
    }

    func testAnAnswerOrThePersonEndsTheMiss() {
        var book = ChapterJudgeBook()
        book.record(rules, for: "c", signature: "s", now: friday, missed: AIFailure(.offline))
        book.record(rules, for: "c", signature: "s", now: minutes(1), missed: AIFailure(.offline))
        XCTAssertEqual(book.verdicts["c"]?.modelMiss?.count, 2)
        // The model answered: its verdict, and no mark.
        book.record(model, for: "c", signature: "s", now: minutes(6))
        XCTAssertNil(book.verdicts["c"]?.modelMiss)
        XCTAssertEqual(book.shownKind(for: "c"), .trip)
        XCTAssertFalse(book.asksAgain("c", now: minutes(600), setupWorksAt: minutes(500)))
        // A miss after an answer starts counting again.
        book.record(rules, for: "c", signature: "t", now: minutes(700), missed: AIFailure(.offline))
        XCTAssertEqual(book.verdicts["c"]?.modelMiss?.count, 1)

        // The person's answer is theirs: never marked, never asked again.
        let evidence = SyntheticSegments.library()[0].evidence
        book.decide(.homeVisit, for: "c", title: "Hill", evidence: evidence, now: minutes(701))
        XCTAssertNil(book.verdicts["c"]?.modelMiss)
        XCTAssertTrue(book.misses(among: ["c"]).isEmpty)
        XCTAssertFalse(book.asksAgain("c", now: minutes(9_000), setupWorksAt: minutes(8_000)))
    }

    func testTheRulesAloneNeverRemoveAChapterTheModelMissed() {
        var book = ChapterJudgeBook()
        let ordinary = ChapterVerdict(kind: .daily, confidence: .high, source: .rules)
        book.record(ordinary, for: "c", signature: "s", now: friday, missed: AIFailure.http(status: 402))
        XCTAssertTrue(book.removals(among: ["c"]).isEmpty)
        // The model's say, with the rules sure: removed as before.
        let both = RuleJudge.combine(rules: ordinary, model: ChapterVerdict(kind: .daily, confidence: .high, source: .model),
                                     evidence: SyntheticSegments.library()[0].evidence, book: book)
        book.record(both, for: "c", signature: "s", now: minutes(10))
        XCTAssertEqual(book.removals(among: ["c"]), ["c"])
    }

    func testThePageReadsWhichChaptersWereMissedAndWhenTheNextTryIs() {
        var book = ChapterJudgeBook()
        book.record(rules, for: "a", signature: "s", now: friday, missed: AIFailure.http(status: 401))
        book.record(rules, for: "b", signature: "s", now: minutes(2), missed: AIFailure(.serverError, status: 500))
        book.record(model, for: "c", signature: "s", now: friday)
        XCTAssertEqual(Set(book.misses(among: ["a", "b", "c", "gone"]).keys), ["a", "b"])
        XCTAssertEqual(Set(book.misses(among: ["b"]).keys), ["b"])
        XCTAssertEqual(book.nextAskAgain(among: ["a", "b", "c"], after: friday), minutes(3))
        XCTAssertEqual(book.nextAskAgain(among: ["a"], after: friday), minutes(10))
        XCTAssertNil(book.nextAskAgain(among: ["c"], after: friday))
        XCTAssertEqual(book.askAgainTimes(among: ["a", "b", "c"]), [minutes(3), minutes(10)])
        // One already due (a pass that didn't get to it) doesn't hide the next.
        XCTAssertEqual(book.nextAskAgain(among: ["a", "b", "c"], after: minutes(4)), minutes(10))
        XCTAssertNil(book.nextAskAgain(among: ["a", "b"], after: minutes(10)))
        // A judge turned off shows nothing.
        var off = book
        off.enabled = false
        XCTAssertTrue(off.misses(among: ["a", "b"]).isEmpty)
    }

    func testAMarkTravelsWithItsChapterAndOnlyTheJudgesVerdictsCarryOne() {
        var book = ChapterJudgeBook()
        book.record(rules, for: "a", signature: "s", now: friday, missed: AIFailure.http(status: 401))
        book.record(model, for: "m", signature: "s", now: friday)
        XCTAssertTrue(book.hasMiss("a"))
        XCTAssertFalse(book.hasMiss("m"))
        XCTAssertFalse(book.hasMiss("gone"))
        let before = book.entries(for: ["a"])

        // The person moved its photos to another chapter id.
        book.rename("a", to: "b")
        XCTAssertFalse(book.hasMiss("a"))
        XCTAssertTrue(book.hasMiss("b"))
        XCTAssertEqual(book.verdicts["b"]?.modelMiss?.failure.kind, .badKey)
        book.prune(keeping: ["b", "m"])
        XCTAssertTrue(book.hasMiss("b"))
        // Undo puts the mark back with the verdict.
        book.restore(before)
        XCTAssertTrue(book.hasMiss("a"))
        XCTAssertEqual(book.verdicts["a"]?.modelMiss, before.verdicts["a"]?.modelMiss)
    }

    func testThePageStartsAPassAtOnceBetweenPassesAndAfterTheOneUnderWay() {
        var pacing = JudgePassPacing()
        // Between passes: at once.
        XCTAssertTrue(pacing.ask())

        // During a pass: after it, if it ends done.
        pacing.started(at: friday)
        XCTAssertFalse(pacing.ask())
        XCTAssertTrue(pacing.ended(startedAt: friday, finished: true, cameDue: false))
        XCTAssertNil(pacing.passStart)
        XCTAssertFalse(pacing.waiting)

        // Nothing asked for: one more only for a chapter that came due meanwhile.
        pacing.started(at: minutes(1))
        XCTAssertFalse(pacing.ended(startedAt: minutes(1), finished: true, cameDue: false))
        pacing.started(at: minutes(2))
        XCTAssertTrue(pacing.ended(startedAt: minutes(2), finished: true, cameDue: true))

        // Cancelled because the page went away: nothing more.
        pacing.started(at: minutes(3))
        XCTAssertFalse(pacing.ask())
        XCTAssertFalse(pacing.ended(startedAt: minutes(3), finished: false, cameDue: true))
        XCTAssertTrue(pacing.ask())

        // A newer pass started (it asks what is due itself); the older one,
        // cancelled, ends late and changes nothing.
        pacing.started(at: minutes(4))
        XCTAssertFalse(pacing.ask())
        pacing.started(at: minutes(5))
        XCTAssertFalse(pacing.waiting)
        XCTAssertFalse(pacing.ended(startedAt: minutes(4), finished: false, cameDue: false))
        XCTAssertEqual(pacing.passStart, minutes(5))
        XCTAssertFalse(pacing.ask())
        XCTAssertTrue(pacing.ended(startedAt: minutes(5), finished: true, cameDue: false))
    }

    func testAMissKeepsNoServiceWordsAndReadsBack() throws {
        var book = ChapterJudgeBook()
        let failure = AIFailure(.badKey, status: 401, model: "made-up-model", waited: 2, detail: "Incorrect API key provided: abc•••. Synthetic words.")
        book.record(rules, for: "c", signature: "s", now: friday, missed: failure)
        let stored = book.encoded()
        XCTAssertFalse(stored.contains("Incorrect"))
        XCTAssertFalse(stored.contains("made-up-model"))
        XCTAssertEqual(ChapterJudgeBook.decode(stored), book)
        XCTAssertEqual(ChapterJudgeBook.decode(stored).verdicts["c"]?.modelMiss?.failure.status, 401)

        // A book from before the mark reads with none.
        var plain = ChapterJudgeBook()
        plain.record(rules, for: "c", signature: "s", now: friday)
        XCTAssertFalse(plain.encoded().contains("modelMiss"))
        XCTAssertNil(ChapterJudgeBook.decode(plain.encoded()).verdicts["c"]?.modelMiss)

        // Held up: kept; a mark without it reads as asked itself.
        var held = ChapterJudgeBook()
        held.record(rules, for: "h", signature: "s", now: friday, missed: AIFailure(.offline), heldUp: true)
        XCTAssertEqual(ChapterJudgeBook.decode(held.encoded()).verdicts["h"]?.modelMiss?.heldUp, true)
        let withoutHeld = held.encoded().replacingOccurrences(of: #","heldUp":true"#, with: "")
        XCTAssertNotEqual(withoutHeld, held.encoded())
        XCTAssertEqual(ChapterJudgeBook.decode(withoutHeld).verdicts["h"]?.modelMiss?.heldUp, false)

        // A miss written by a newer version keeps its verdict.
        let newer = stored.replacingOccurrences(of: #""kind":"badKey""#, with: #""kind":"somethingNew""#)
        XCTAssertNotEqual(newer, stored)
        let read = ChapterJudgeBook.decode(newer)
        XCTAssertEqual(read.verdict(for: "c"), book.verdict(for: "c"))
        XCTAssertNil(read.verdicts["c"]?.modelMiss)
    }
}
