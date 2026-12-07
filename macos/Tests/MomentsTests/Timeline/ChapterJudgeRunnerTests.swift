import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// The chapter judge's passes when the model gives no answer (12-05 review,
/// item 7). With the switch on, one request a pass finds out, the rules'
/// verdicts are kept and marked, and the chapters are asked again once the
/// setup works or a pause is over; with it off, every chapter is asked and
/// nothing is marked, as before. The model is a stand-in, the book lives in
/// a throwaway suite and the photos in an in-memory store.
@MainActor
final class ChapterJudgeRunnerTests: XCTestCase {
    private var container: ModelContainer?
    private var defaults: UserDefaults!
    private var suiteName = ""

    /// What the stand-in model was asked, and how it answers now.
    private var calls = 0
    private var reply: () throws -> String = { throw AIFailure.http(status: 401) }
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

    /// Two synthetic chapters a week apart, three photos each, no places.
    private func chapters() throws -> [Trip] {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext
        var made: [Trip] = []
        for (index, start) in [1_700_000_000.0, 1_700_604_800.0].enumerated() {
            let trip = Trip(id: "synthetic-trip-\(index)", name: "Synthetic trip \(index)")
            context.insert(trip)
            for photo in 0..<3 {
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
        tools.answer = { [unowned self] (_: JudgePrompt, _: ChapterJudgeEngine) async throws -> String in
            self.calls += 1
            return try self.reply()
        }
        let defaults: UserDefaults = self.defaults
        tools.decisions = { defaults }
        tools.asksAgain = { asksAgain }
        tools.setupWorksAt = { [unowned self] in self.setupWorksAt }
        tools.now = { [unowned self] in self.clock }
        return ChapterJudgeRunner(tools: tools)
    }

    private var book: ChapterJudgeBook { ChapterJudgeStore.book(defaults: defaults) }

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
        reply = { answer }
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
        reply = { throw AIFailure.http(status: 500) }
        let runner = runner(asksAgain: true)
        await pass(runner, trips)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(book.misses(among: ids)[ids[1]]?.failure.kind, .serverError)

        clock = clock.addingTimeInterval(30)
        await pass(runner, trips)
        XCTAssertEqual(calls, 1, "asked again before the pause was over")

        clock = clock.addingTimeInterval(31)
        let answer = self.answer
        reply = { answer }
        await pass(runner, trips)
        XCTAssertEqual(calls, 3)
        XCTAssertTrue(book.misses(among: ids).isEmpty)
    }

    func testAnAnswerThatIsNoVerdictIsAMissToo() async throws {
        let trips = try chapters()
        reply = { "Sure! These look like lovely days." }
        await pass(runner(asksAgain: true), trips)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(book.misses(among: trips.map(\.id))[trips[0].id]?.failure.kind, .badAnswer)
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
        reply = { answer }
        await pass(runner, trips)
        XCTAssertEqual(calls, 2)
    }
}
