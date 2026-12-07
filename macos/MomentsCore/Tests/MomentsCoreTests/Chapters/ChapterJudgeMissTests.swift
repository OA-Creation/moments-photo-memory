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

        // The wait the service asked for.
        book.record(rules, for: "busy", signature: "s", now: friday, missed: AIFailure.http(status: 429, headers: ["Retry-After": "20"]))
        XCTAssertEqual(book.verdicts["busy"]?.modelMiss?.failure.kind, .rateLimited)
        XCTAssertFalse(book.asksAgain("busy", now: friday.addingTimeInterval(19), setupWorksAt: nil))
        XCTAssertTrue(book.asksAgain("busy", now: friday.addingTimeInterval(20), setupWorksAt: nil))
    }

    func testAChapterTheModelDeclinedWaitsForTheSetup() {
        var book = ChapterJudgeBook()
        book.record(rules, for: "c", signature: "s", now: friday, missed: AIFailure(.refused))
        XCTAssertNil(book.verdicts["c"]?.modelMiss?.askAgainAt)
        XCTAssertFalse(book.asksAgain("c", now: minutes(60 * 24 * 30), setupWorksAt: nil))
        XCTAssertTrue(book.asksAgain("c", now: minutes(2), setupWorksAt: minutes(1)))
        XCTAssertNil(book.nextAskAgain(among: ["c"]))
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
        XCTAssertEqual(book.nextAskAgain(among: ["a", "b", "c"]), minutes(3))
        XCTAssertEqual(book.nextAskAgain(among: ["a"]), minutes(10))
        XCTAssertNil(book.nextAskAgain(among: ["c"]))
        // A judge turned off shows nothing.
        var off = book
        off.enabled = false
        XCTAssertTrue(off.misses(among: ["a", "b"]).isEmpty)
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

        // A miss written by a newer version keeps its verdict.
        let newer = stored.replacingOccurrences(of: #""kind":"badKey""#, with: #""kind":"somethingNew""#)
        XCTAssertNotEqual(newer, stored)
        let read = ChapterJudgeBook.decode(newer)
        XCTAssertEqual(read.verdict(for: "c"), book.verdict(for: "c"))
        XCTAssertNil(read.verdicts["c"]?.modelMiss)
    }
}
