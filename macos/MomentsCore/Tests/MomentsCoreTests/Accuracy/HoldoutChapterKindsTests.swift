import Foundation
import XCTest
@testable import MomentsCore

/// The hold-out exam (E5, see `HoldoutExam`) extended to chapter kinds, for
/// review item 7's switch (`MomentsChapterJudgeAsksAgain`).
///
/// Each E5 library is segmented by `TripSegmenter`, and each resulting chapter
/// gets synthetic scene evidence and a ground-truth `ChapterKind` (derived from
/// a separate RNG so `HoldoutExamLibrary` itself never moves). A stand-in model
/// reads each chapter's `JudgePrompt` and answers with JSON parsed through
/// `JudgePrompt.parse` and merged with `RuleJudge.combine`, exactly as
/// `ChapterJudgeRunner` does.
///
/// Three runs are compared across all 240 E5 libraries (`exam` and `check`):
/// 1. **Always healthy**: the stand-in model answers on the first pass.
/// 2. **Fail then recover (switch off)**: the model fails on pass 1 (leaving
///    unmarked rules verdicts, as before #418) and recovers on pass 2.
/// 3. **Fail then recover (switch on)**: the model fails on pass 1 (marking
///    misses and holding up the pass on setup/service trouble across five
///    failure regimes), then recovers on pass 2 once the setup works or the
///    pause ends.
///
/// The gate requires the recovered verdicts, shown kinds, actions and removals
/// with the switch on to match the always-healthy run 100%, with zero drop in
/// chapter-kind accuracy and zero lingering misses.
final class HoldoutChapterKindsTests: XCTestCase {
    func testFailingThenRecoveringMatchesAlwaysHealthyAcrossHoldoutExam() {
        let sets: [(label: String, seeds: [UInt64])] = [
            ("exam", HoldoutExam.examSeeds),
            ("check", HoldoutExam.checkSeeds),
        ]
        for set in sets {
            var healthy = KindScoreTotals()
            var switchOff = KindScoreTotals()
            var switchOn = KindScoreTotals()
            var chaptersTotal = 0
            var librariesTotal = 0
            var sameVerdict = 0
            var sameShownKind = 0
            var sameAction = 0
            var sameRemovals = 0
            var remainingMisses = 0
            var holdUpLibraries = 0
            var holdUpPass1Requests = 0
            var removedWhileMissed = 0

            for seed in set.seeds {
                for (index, library) in HoldoutExam.libraries(seed: seed).enumerated() {
                    let cases: [ChapterCase] = ChapterCase.make(from: library, seed: seed)
                    guard !cases.isEmpty else { continue }
                    librariesTotal += 1
                    chaptersTotal += cases.count

                    let regime = FailureRegime.allCases[index % FailureRegime.allCases.count]
                    let baseline = JudgeSimulation.runHealthy(cases)
                    let off = JudgeSimulation.runFailThenRecover(cases, regime: regime, asksAgain: false)
                    let on = JudgeSimulation.runFailThenRecover(cases, regime: regime, asksAgain: true)

                    healthy.add(cases: cases, book: baseline.book)
                    switchOff.add(cases: cases, book: off.book)
                    switchOn.add(cases: cases, book: on.book)

                    let ids: [String] = cases.map(\.id)
                    removedWhileMissed += on.removedWhileMissed
                    remainingMisses += on.book.misses(among: ids).count
                    if regime.holdsUpPass {
                        holdUpLibraries += 1
                        holdUpPass1Requests += on.pass1Requests
                    }

                    for item in cases {
                        if on.book.verdict(for: item.id) == baseline.book.verdict(for: item.id) {
                            sameVerdict += 1
                        }
                        if on.book.shownKind(for: item.id) == baseline.book.shownKind(for: item.id) {
                            sameShownKind += 1
                        }
                        if on.book.action(for: item.id) == baseline.book.action(for: item.id) {
                            sameAction += 1
                        }
                    }
                    if on.book.removals(among: ids) == baseline.book.removals(among: ids) {
                        sameRemovals += 1
                    }
                }
            }

            print(String(
                format: "SCORE holdout-kinds %@ chapters=%d healthy=%.4f switch-off=%.4f switch-on=%.4f same-verdict=%d/%d same-shown=%d/%d same-action=%d/%d same-removals=%d/%d misses-left=%d holdup-req=%d/%d",
                set.label, chaptersTotal, healthy.accuracy, switchOff.accuracy, switchOn.accuracy,
                sameVerdict, chaptersTotal, sameShownKind, chaptersTotal, sameAction, chaptersTotal,
                sameRemovals, librariesTotal, remainingMisses, holdUpPass1Requests, holdUpLibraries
            ))

            XCTAssertGreaterThan(chaptersTotal, 0, "\(set.label): no chapters evaluated")
            XCTAssertEqual(removedWhileMissed, 0, "\(set.label): rules alone removed a chapter while its model verdict was missed")
            XCTAssertEqual(remainingMisses, 0, "\(set.label): misses remained after recovery")
            XCTAssertEqual(sameVerdict, chaptersTotal, "\(set.label): recovered verdicts differed from always-healthy")
            XCTAssertEqual(sameShownKind, chaptersTotal, "\(set.label): recovered shown kinds differed from always-healthy")
            XCTAssertEqual(sameAction, chaptersTotal, "\(set.label): recovered actions differed from always-healthy")
            XCTAssertEqual(sameRemovals, librariesTotal, "\(set.label): recovered removals differed from always-healthy")
            XCTAssertGreaterThanOrEqual(switchOn.accuracy, healthy.accuracy, "\(set.label): recovery lowered accuracy")
            XCTAssertGreaterThan(switchOn.accuracy, switchOff.accuracy, "\(set.label): exam did not separate switch-on recovery from switch-off")
            XCTAssertEqual(holdUpPass1Requests, holdUpLibraries, "\(set.label): hold-up failures asked more than one chapter per pass")
        }
    }
}

/// Failure modes exercised on pass 1 before the stand-in model recovers on pass 2.
private enum FailureRegime: CaseIterable {
    /// Setup error (401): holds up the rest of the pass; Settings test brings it back.
    case badKey
    /// Transient service error (503): holds up the pass; pause expires.
    case serverError
    /// Rate limit (429 with Retry-After): holds up the pass; service wait expires.
    case rateLimited
    /// One chapter gets invalid JSON (`.badAnswer`), rest succeed; pause expires.
    case singleBadAnswer
    /// One chapter is declined (`.refused`), rest succeed; Settings test brings it back.
    case singleRefused

    var holdsUpPass: Bool {
        switch self {
        case .badKey, .serverError, .rateLimited: return true
        case .singleBadAnswer, .singleRefused: return false
        }
    }

    var recoversViaSetupWorks: Bool {
        switch self {
        case .badKey, .singleRefused: return true
        case .serverError, .rateLimited, .singleBadAnswer: return false
        }
    }
}

/// One segmented E5 chapter paired with its synthetic scene evidence and truth kind.
private struct ChapterCase {
    let id: String
    let evidence: SegmentEvidence
    let signature: String
    let truth: ChapterKind
    let start: Date
    /// What the stand-in model replies when healthy.
    let modelAnswerJSON: String

    static func make(from library: HoldoutExamLibrary, seed: UInt64) -> [ChapterCase] {
        let scenario: SyntheticScenario = library.scenario
        let stops: [PhotoStop] = scenario.photos.map(\.stop)
        let segmented: TripSegmenter.Result = TripSegmenter().segment(stops)
        guard !segmented.trips.isEmpty else { return [] }

        let photoByID: [String: SyntheticPhoto] = Dictionary(uniqueKeysWithValues: scenario.photos.map { ($0.id, $0) })
        var rng = SeededRandom(seed: seed &* 13_337 &+ Self.stableHash(scenario.name))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current

        let homeBases: [EvidenceBase] = library.homes.map { (home: GeoPoint) -> EvidenceBase in
            EvidenceBase(role: .home, centre: home)
        }
        var cases: [ChapterCase] = []

        for (index, tripIDs) in segmented.trips.enumerated() {
            let photos: [SyntheticPhoto] = tripIDs.compactMap { photoByID[$0] }
            let chapterStops: [PhotoStop] = photos.map(\.stop)
            guard !chapterStops.isEmpty else { continue }

            let awayCount: Int = photos.filter { $0.truthTrip != nil }.count
            let mostlyDaily: Bool = awayCount * 2 < photos.count
            let quick: SegmentEvidence? = SegmentEvidence.make(photos: chapterStops, bases: homeBases, calendar: calendar)
            guard let quick else { continue }

            let truth: ChapterKind
            var bases: [EvidenceBase] = homeBases
            let scenes: [[String]]

            if mostlyDaily {
                truth = .daily
                scenes = Self.makeScenes(workCount: 5, leisureCount: 0, total: 6)
            } else if quick.dayCount >= 10 && rng.chance(0.35) {
                truth = .homeVisit
                if let centre: GeoPoint = chapterStops.compactMap(\.coordinate).first {
                    bases.append(EvidenceBase(role: .homeTown, centre: centre))
                }
                scenes = Self.makeScenes(workCount: 0, leisureCount: 2, total: 6)
            } else if quick.weekendDayCount == 0 && quick.dayCount <= 5 && rng.chance(0.55) {
                // Weekday business trip: half the time without scene labels so
                // the rules alone stay less sure and the stand-in model lifts accuracy.
                truth = .businessTrip
                scenes = rng.chance(0.5) ? Self.makeScenes(workCount: 5, leisureCount: 0, total: 6) : []
            } else {
                truth = .trip
                // Weekday holidays with no scene labels lean toward businessTrip
                // under rules alone, so missing the model drops accuracy until re-asked.
                if quick.weekendDayCount == 0 && quick.dayCount <= 5 && rng.chance(0.6) {
                    scenes = []
                } else {
                    scenes = Self.makeScenes(workCount: 0, leisureCount: 5, total: 6)
                }
            }

            guard let evidence = SegmentEvidence.make(
                photos: chapterStops,
                bases: bases,
                scenes: scenes,
                calendar: calendar
            ) else { continue }

            let confidence: String = scenes.isEmpty ? "medium" : "high"
            let json = "{\"kind\":\"\(truth.key)\",\"confidence\":\"\(confidence)\",\"reason\":\"Synthetic holdout verdict.\"}"
            let id = "\(scenario.name)-ch-\(index)"
            cases.append(ChapterCase(
                id: id,
                evidence: evidence,
                signature: quick.signature + "|holdout-standin",
                truth: truth,
                start: evidence.start,
                modelAnswerJSON: json
            ))
        }
        return cases
    }

    private static func stableHash(_ text: String) -> UInt64 {
        var hash: UInt64 = 1_469_598_103_934_665_603
        for byte in text.utf8 {
            hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211
        }
        return hash
    }

    private static func makeScenes(workCount: Int, leisureCount: Int, total: Int) -> [[String]] {
        var result: [[String]] = []
        for _ in 0..<workCount { result.append(["office", "meeting"]) }
        for _ in 0..<leisureCount { result.append(["beach", "landmark"]) }
        while result.count < total { result.append(["sky"]) }
        return result
    }
}

/// Runs the exact `ChapterJudgeBook` + `ModelMiss` + `RuleJudge.combine` pass
/// logic over synthetic E5 chapters (newest first, then held-up before failed).
private enum JudgeSimulation {
    struct RunResult {
        let book: ChapterJudgeBook
        let pass1Requests: Int
        let removedWhileMissed: Int
    }

    private static let baseTime = Date(timeIntervalSince1970: 1_800_000_000)

    static func runHealthy(_ cases: [ChapterCase]) -> RunResult {
        var book = ChapterJudgeBook()
        let requests: Int = runPass(
            cases: cases,
            book: &book,
            asksAgain: true,
            now: baseTime,
            setupWorksAt: nil
        ) { (item: ChapterCase) -> Result<String, AIFailure> in
            .success(item.modelAnswerJSON)
        }
        return RunResult(book: book, pass1Requests: requests, removedWhileMissed: 0)
    }

    static func runFailThenRecover(_ cases: [ChapterCase], regime: FailureRegime, asksAgain: Bool) -> RunResult {
        var book = ChapterJudgeBook()
        // Pass 1: stand-in model fails according to `regime`.
        var askedIndex = 0
        let pass1Requests: Int = runPass(
            cases: cases,
            book: &book,
            asksAgain: asksAgain,
            now: baseTime,
            setupWorksAt: nil
        ) { (item: ChapterCase) -> Result<String, AIFailure> in
            defer { askedIndex += 1 }
            switch regime {
            case .badKey:
                return .failure(AIFailure.http(status: 401))
            case .serverError:
                return .failure(AIFailure.http(status: 503))
            case .rateLimited:
                return .failure(AIFailure.http(status: 429, headers: ["Retry-After": "120"]))
            case .singleBadAnswer:
                return askedIndex == 0 ? .success("not json at all") : .success(item.modelAnswerJSON)
            case .singleRefused:
                return askedIndex == 0 ? .failure(AIFailure(.refused)) : .success(item.modelAnswerJSON)
            }
        }

        // While missed, rules alone must never remove a marked chapter.
        let ids: [String] = cases.map(\.id)
        let missedIDs: Set<String> = Set(book.misses(among: ids).keys)
        let removedWhileMissed: Int = book.removals(among: ids).filter { missedIDs.contains($0) }.count

        // Pass 2: stand-in model recovers (via Settings test or pause expiry).
        let setupWorksAt: Date? = regime.recoversViaSetupWorks ? baseTime.addingTimeInterval(30) : nil
        let pass2Time: Date
        if let soonest = book.askAgainTimes(among: ids).max() {
            pass2Time = soonest.addingTimeInterval(1)
        } else {
            pass2Time = baseTime.addingTimeInterval(600)
        }
        _ = runPass(
            cases: cases,
            book: &book,
            asksAgain: asksAgain,
            now: pass2Time,
            setupWorksAt: setupWorksAt
        ) { (item: ChapterCase) -> Result<String, AIFailure> in
            .success(item.modelAnswerJSON)
        }

        return RunResult(book: book, pass1Requests: pass1Requests, removedWhileMissed: removedWhileMissed)
    }

    /// Mirrors `ChapterJudgeRunner.run` and `ChapterJudgePass`: selects due
    /// chapters, sorts new -> held-up -> failed (newest first within each),
    /// holds up remaining chapters on setup/service failure, parses JSON with
    /// `JudgePrompt.parse`, combines with `RuleJudge.combine` and records in `book`.
    private static func runPass(
        cases: [ChapterCase],
        book: inout ChapterJudgeBook,
        asksAgain: Bool,
        now: Date,
        setupWorksAt: Date?,
        answer: (ChapterCase) -> Result<String, AIFailure>
    ) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current

        var work: [(item: ChapterCase, rank: Int)] = []
        for item in cases {
            let wanted: Bool
            if book.needsJudging(item.id, signature: item.signature) {
                wanted = true
            } else if asksAgain {
                wanted = book.asksAgain(item.id, now: now, setupWorksAt: setupWorksAt)
            } else {
                wanted = book.hasMiss(item.id)
            }
            guard wanted else { continue }
            var rank = 0
            if asksAgain, !book.needsJudging(item.id, signature: item.signature), let miss = book.verdicts[item.id]?.modelMiss {
                rank = miss.heldUp ? 1 : 2
            }
            work.append((item: item, rank: rank))
        }
        work.sort { (lhs: (item: ChapterCase, rank: Int), rhs: (item: ChapterCase, rank: Int)) -> Bool in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            if lhs.item.start != rhs.item.start { return lhs.item.start > rhs.item.start }
            return lhs.item.id < rhs.item.id
        }

        var requests = 0
        var heldUp: AIFailure?
        var previousMiss: AIFailure?

        for entry in work {
            let item: ChapterCase = entry.item
            let rules: ChapterVerdict = RuleJudge.judge(item.evidence, book: book)
            if let hold = heldUp {
                if asksAgain {
                    book.record(rules, for: item.id, signature: item.signature, now: now, missed: hold, missedAt: now, heldUp: true)
                } else {
                    book.record(rules, for: item.id, signature: item.signature, now: now)
                }
                continue
            }

            let prompt: JudgePrompt = JudgePrompt.make(evidence: item.evidence, book: book, language: "English", calendar: calendar)
            requests += 1
            var verdict: ChapterVerdict = rules
            var missed: AIFailure?
            switch answer(item) {
            case .success(let text):
                if let parsed: ChapterVerdict = prompt.parse(text) {
                    verdict = RuleJudge.combine(rules: rules, model: parsed, evidence: item.evidence, book: book)
                } else {
                    missed = AIFailure(.badAnswer)
                }
            case .failure(let failure):
                missed = failure
            }

            if asksAgain {
                if let missed, heldUp == nil, ModelMiss.holdsUpThePass(missed, after: previousMiss) {
                    heldUp = missed
                }
                previousMiss = missed
            }

            if asksAgain, let missed {
                book.record(verdict, for: item.id, signature: item.signature, now: now, missed: missed, missedAt: now, heldUp: false)
            } else {
                book.record(verdict, for: item.id, signature: item.signature, now: now)
            }
        }
        return requests
    }
}

private struct KindScoreTotals {
    private(set) var right = 0
    private(set) var total = 0

    mutating func add(cases: [ChapterCase], book: ChapterJudgeBook) {
        for item in cases {
            total += 1
            if book.verdict(for: item.id)?.kind == item.truth {
                right += 1
            }
        }
    }

    var accuracy: Double { total == 0 ? 0 : Double(right) / Double(total) }
}
