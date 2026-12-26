import Foundation
import XCTest
@testable import MomentsCore

/// What the page sees and may do, with an AI that answers what the test wrote.
@MainActor
final class DrawnFilmMakerTests: XCTestCase {
    private var library: URL!
    private var ended: [DrawnFilmStatus.Phase] = []
    private var endpoint: AIEndpoint? = .anthropic(apiKey: "test-key", model: "claude-opus-5-6")
    private let suite = "drawn-film-maker-tests"
    private var shelf: DrawnFilmShelf { DrawnFilmShelf(library: library) }
    private let trip = "synthetic-trip"

    override func setUp() async throws {
        library = FileManager.default.temporaryDirectory.appendingPathComponent("maker-\(UUID().uuidString)", isDirectory: true)
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: library)
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    private static func shot(_ index: Int, _ code: String) -> String { "//# shot {\"name\":\"S\",\"start\":\(index * 3),\"end\":\(index * 3 + 3)}\n\(code)\n" }
    private static let film = "//# film {\"title\":\"Snow\"}\n//# cast\nconst RED = 1;\n" + shot(0, "a();") + shot(1, "b();")

    /// - Parameter holds: while true, a request is sent and never answered.
    private func maker(_ service: FakeAI, holds: @escaping @Sendable () -> Bool = { false }) -> DrawnFilmMaker {
        let clock = Clock()
        var tools = service.tools
        let ask = tools.ask
        tools.ask = { request, used, text in
            if holds() { try await Task.sleep(for: .seconds(60)) }
            return try await ask(request, used, text)
        }
        return DrawnFilmMaker(shelf: shelf, app: DrawnFilmMaker.App(
            endpoint: { [unowned self] in self.endpoint }, packet: { _ in try await service.tools.gather(nil).packet },
            tools: { [tools] _, _ in tools }, ended: { [unowned self] in self.ended.append($1.phase) }, defaults: UserDefaults(suiteName: suite)!
        ), now: { clock.tick() })
    }

    /// Waits for the run to end, by its own word.
    private func settle(_ maker: DrawnFilmMaker) async throws {
        for _ in 0..<400 {
            switch maker.status(for: trip).phase {
            case .thinking, .drawing, .revising: try await Task.sleep(for: .milliseconds(5))
            default: return
            }
        }
        XCTFail("never ended")
    }

    private func codes(_ maker: DrawnFilmMaker) throws -> [String] {
        let shown = try XCTUnwrap(shelf.shown(for: trip))
        let folder = DrawnFilmFolder(url: shelf.folder(chapterID: trip, filmID: shown.filmID))
        return try folder.open().film.segments.map { try folder.code(of: $0) }
    }

    func testAFilmFromTheFirstPressToAChangeTakenBack() async throws {
        let service = FakeAI([.text(Self.film), .text("可以。"), .text(Self.shot(1, "red();"))])
        let maker = maker(service)
        XCTAssertEqual(maker.status(for: trip), DrawnFilmStatus())
        maker.start(trip)
        XCTAssertEqual(maker.status(for: trip).phase, .thinking)
        maker.start(trip)
        try await settle(maker)
        XCTAssertEqual(maker.status(for: trip).phase, .done)
        XCTAssertTrue(maker.status(for: trip).isWhole)
        XCTAssertFalse(maker.status(for: trip).canUndo)
        XCTAssertEqual(service.requests.count, 2, "a second press asks nobody")

        maker.revise(trip, saying: " 红一点 ")
        XCTAssertEqual(maker.status(for: trip).phase, .revising([]))
        XCTAssertTrue(maker.status(for: trip).isWhole)
        try await settle(maker)
        XCTAssertEqual(try codes(maker), ["a();\n", "red();\n"])
        XCTAssertTrue(maker.status(for: trip).canUndo)

        maker.undoRevision(trip)
        XCTAssertEqual(try codes(maker), ["a();\n", "b();\n"])
        XCTAssertFalse(maker.status(for: trip).canUndo)
        maker.setStyle(trip, to: "chalk")
        XCTAssertEqual(maker.status(for: trip).style, "chalk")
        XCTAssertEqual(service.requests.count, 3, "neither asks the AI")
        XCTAssertEqual(ended, [.done, .done])
    }

    /// Nothing goes out by itself after the app was opened again.
    func testAfterTheAppWasClosedItWaitsForThePerson() async throws {
        let service = FakeAI([.lost(Self.film + Self.shot(2, "c();")), .text(Self.shot(2, "c();")), .text("可以。")])
        let first = maker(service)
        first.start(trip)
        try await settle(first)
        XCTAssertEqual(first.status(for: trip).phase, .stopped(.offline))

        let second = maker(service)
        XCTAssertEqual(second.status(for: trip).phase, .stopped(.offline))
        XCTAssertEqual(second.status(for: trip).parts.count, 2)
        XCTAssertFalse(second.status(for: trip).isWhole)
        XCTAssertEqual(service.requests.count, 1)
        second.resume(trip)
        XCTAssertEqual(second.status(for: trip).phase, .drawing)
        try await settle(second)
        XCTAssertEqual(try codes(second).count, 3)
    }

    func testStoppingBeforeAnythingIsDrawnLeavesNothing() async throws {
        let service = FakeAI([.stopped("//# film {\"title\":\"S\"}\n//# cast\nconst A = 1;\n")])
        let maker = maker(service)
        maker.start(trip)
        try await settle(maker)
        XCTAssertEqual(maker.status(for: trip), DrawnFilmStatus())
        XCTAssertEqual(ended, [], "the person knows")
        XCTAssertEqual(shelf.films(of: trip), [])
    }

    /// Such as after going back to an older app: its list says nothing of what is drawn.
    func testAnUnfinishedFilmFromANewerAppIsKeptAndNothingIsSent() async throws {
        let service = FakeAI([.lost(Self.film + Self.shot(2, "c();")), .stopped("")])
        let maker = maker(service)
        maker.start(trip)
        try await settle(maker)
        let making = try XCTUnwrap(shelf.unfinished(for: trip))
        let list = shelf.folder(chapterID: trip, filmID: making.filmID).appendingPathComponent("film.json")
        let text = try String(contentsOf: list, encoding: .utf8)
        XCTAssertTrue(text.contains("\"kit\" : 1"))
        try text.replacingOccurrences(of: "\"kit\" : 1", with: "\"kit\" : 2").write(to: list, atomically: true, encoding: .utf8)
        maker.resume(trip)
        try await settle(maker)
        maker.stop(trip)
        XCTAssertEqual(service.requests.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: list.path))
    }

    func testAChangeThatStoppedKeepsTheFilmAndCanGoOn() async throws {
        let service = FakeAI([.text(Self.film), .text("可以。"), .fails(AIFailure(.noBalance)), .text(Self.shot(0, "red();"))])
        let maker = maker(service)
        maker.start(trip)
        try await settle(maker)
        maker.revise(trip, saying: "红一点")
        try await settle(maker)
        XCTAssertEqual(maker.status(for: trip).phase, .stopped(.outOfCredit))
        XCTAssertTrue(maker.status(for: trip).isWhole)
        XCTAssertEqual(try codes(maker), ["a();\n", "b();\n"])
        maker.resume(trip)
        try await settle(maker)
        XCTAssertEqual(try codes(maker), ["red();\n", "b();\n"])
    }

    func testABrokenPartIsDrawnAgainAlone() async throws {
        let service = FakeAI([.text(Self.film.replacingOccurrences(of: "b();", with: "broken();")), .text("可以。"), .text("可以。"), .text("可以。"), .text(Self.shot(1, "good();"))])
        let maker = maker(service)
        maker.start(trip)
        try await settle(maker)
        XCTAssertEqual(maker.status(for: trip).parts.map(\.state), [.ready, .failed])
        maker.redraw(trip, part: "s02")
        XCTAssertEqual(maker.status(for: trip).phase, .revising(["s02"]))
        try await settle(maker)
        XCTAssertEqual(maker.status(for: trip).phase, .done)
        XCTAssertEqual(try codes(maker), ["a();\n", "good();\n"])
    }

    /// The page offers to go on, and nothing on disk says with what.
    func testARedrawThatStoppedCanGoOn() async throws {
        let service = FakeAI([
            .text(Self.film.replacingOccurrences(of: "b();", with: "broken();")), .text("可以。"), .text("可以。"), .text("可以。"),
            .fails(AIFailure(.offline)), .text(Self.shot(1, "good();")),
        ])
        let maker = maker(service)
        maker.start(trip)
        try await settle(maker)
        maker.redraw(trip, part: "s02")
        try await settle(maker)
        XCTAssertEqual(DrawnFilmScreen(maker.status(for: trip))?.canResume, true)
        maker.resume(trip)
        XCTAssertEqual(maker.status(for: trip).phase, .revising(["s02"]))
        try await settle(maker)
        XCTAssertEqual(maker.status(for: trip).phase, .done)
        XCTAssertEqual(try codes(maker), ["a();\n", "good();\n"])
        maker.resume(trip)
        XCTAssertEqual(service.requests.count, 6, "there is nothing left to go on with")
    }

    // MARK: Leaving the app and coming back

    func testOnlyWhatWasBeingDrawnGoesOnByItself() async throws {
        let isHeld = Flag()
        let broken = Self.film.replacingOccurrences(of: "b();", with: "broken();")
        let service = FakeAI([.text(broken), .text("可以。"), .text("可以。"), .text("可以。"), .text(Self.shot(1, "good();")), .text(Self.shot(0, "red();"))])
        let first = maker(service) { isHeld.isSet }
        first.start(trip)
        try await settle(first)
        XCTAssertFalse(first.comeBack(trip), "nothing was going on")

        isHeld.set(true)
        first.revise(trip, saying: "红一点")
        first.interrupt()
        try await settle(first)
        XCTAssertEqual(first.status(for: trip).phase, .stopped(.interrupted))
        isHeld.set(false)
        let asked: Int = service.requests.count

        // Opened anew, with the change left halfway: another tap is no leave to go on with it.
        let second = maker(service) { isHeld.isSet }
        XCTAssertFalse(second.comeBack(trip))
        second.redraw(trip, part: "s02")
        try await settle(second)
        XCTAssertEqual(second.status(for: trip).phase, .stopped(.interrupted))
        XCTAssertFalse(second.comeBack(trip))
        endpoint = nil
        second.revise(trip, saying: "蓝一点")
        endpoint = .anthropic(apiKey: "test-key", model: "claude-opus-5-6")
        XCTAssertFalse(second.comeBack(trip))
        XCTAssertEqual(service.requests.count, asked + 1, "the redraw alone")

        // The one that drew it when the app left goes on, once.
        XCTAssertTrue(first.comeBack(trip))
        XCTAssertFalse(first.comeBack(trip))
        try await settle(first)
        XCTAssertEqual(first.status(for: trip).phase, .done)
    }

    /// The person agreed to one AI: another one gets nothing before they press.
    func testAPausedFilmGoesOnByItselfOnlyWithTheSameAI() async throws {
        let mine = AIEndpoint.anthropic(apiKey: "test-key", model: "claude-opus-5-6")
        let others: [AIEndpoint?] = [
            AIEndpoint(style: .openAICompatible, url: URL(string: "https://other.invalid/v1/chat/completions")!, apiKey: "test-key", model: "claude-opus-5-6"),
            .anthropic(apiKey: "other-key", model: "claude-opus-5-6"), .anthropic(apiKey: "test-key", model: "claude-sonnet-5-6"), nil,
        ]
        for isRedraw in [false, true] {
            for other in others {
                endpoint = mine
                let isHeld = Flag()
                let first: String = isRedraw ? Self.film.replacingOccurrences(of: "b();", with: "broken();") : Self.film
                let looks: [FakeAI.Answer] = isRedraw ? [.text("可以。"), .text("可以。"), .text("可以。")] : [.text("可以。")]
                let service = FakeAI([.text(first)] + looks + [.text(Self.shot(1, "good();"))])
                let maker = maker(service) { isHeld.isSet }
                maker.start(trip)
                try await settle(maker)
                let asked: Int = service.requests.count
                isHeld.set(true)
                if isRedraw { maker.redraw(trip, part: "s02") } else { maker.revise(trip, saying: "红一点") }
                maker.interrupt()
                try await settle(maker)
                isHeld.set(false)

                endpoint = other
                XCTAssertFalse(maker.comeBack(trip))
                XCTAssertEqual(maker.status(for: trip).phase, .stopped(.interrupted))
                XCTAssertEqual(DrawnFilmScreen(maker.status(for: trip))?.canResume, true)
                // Back to the first one: it still waits.
                endpoint = mine
                XCTAssertFalse(maker.comeBack(trip))
                try await Task.sleep(for: .milliseconds(20))
                XCTAssertEqual(service.requests.count, asked, "nothing goes out before the person presses")

                endpoint = other ?? mine
                maker.resume(trip)
                try await settle(maker)
                XCTAssertGreaterThan(service.requests.count, asked)
                XCTAssertEqual(maker.status(for: trip).phase, .done)
                maker.forget(trip)
            }
        }
    }

    /// Leaving and coming back is no press: again and again would cost more than was said.
    func testComingBackGivesNoNewAllowance() async throws {
        let isHeld = Flag()
        isHeld.set(true)
        let service = FakeAI([.text(Self.film), .text("可以。")])
        let maker = maker(service) { isHeld.isSet }
        maker.start(trip)
        try await Task.sleep(for: .milliseconds(50))
        maker.interrupt()
        try await settle(maker)
        XCTAssertEqual(maker.status(for: trip).phase, .stopped(.interrupted))
        isHeld.set(false)
        // The answer that was on its way may have cost all of it.
        XCTAssertTrue(maker.comeBack(trip))
        try await settle(maker)
        XCTAssertEqual(maker.status(for: trip).phase, .stopped(.allowance))
        XCTAssertEqual(service.requests.count, 0)
        maker.resume(trip)
        try await settle(maker)
        XCTAssertEqual(maker.status(for: trip).phase, .done)
    }

    /// Another film got dear while this page was open: its number still holds.
    func testAStartKeepsToTheNumberOnThePage() async throws {
        let service = FakeAI([.long(Self.film), .text(Self.shot(1, "b();"))])
        service.output = { $0 }
        let maker = maker(service)
        let shown = await maker.offer(for: trip).dollars
        var dear = try DrawnFilmDrawing(shelf: shelf, tools: service.tools).begin("another-trip", model: "claude-opus-5-6")
        dear.usage = AIUsage(input: 100_000, output: 180_000)
        dear.finishedAt = Date(timeIntervalSince1970: 9)
        try shelf.save(dear)
        XCTAssertGreaterThan(try XCTUnwrap(DrawnFilmPrice.range(endpoint: XCTUnwrap(endpoint), films: shelf.all())).upperBound, 4)
        XCTAssertLessThan(try XCTUnwrap(shown).upperBound, 2)
        maker.start(trip)
        try await settle(maker)
        XCTAssertEqual(maker.status(for: trip).phase, .stopped(.allowance))
        XCTAssertEqual(service.longest, [64_000])
    }

    func testWhatThePersonStoppedStaysStoppedWhenTheAppLeavesAtOnce() async throws {
        let isHeld = Flag()
        let service = FakeAI([.text(Self.film), .text("可以。")])
        let maker = maker(service) { isHeld.isSet }
        maker.start(trip)
        try await settle(maker)
        isHeld.set(true)
        maker.revise(trip, saying: "红一点")
        maker.stop(trip)
        maker.interrupt()
        try await settle(maker)
        XCTAssertEqual(maker.status(for: trip).phase, .stopped(.byPerson))
        XCTAssertFalse(maker.comeBack(trip))
    }

    func testAForgottenChapterLeavesNothing() async throws {
        let maker = maker(FakeAI([.text(Self.film), .text("可以。")]))
        maker.start(trip)
        try await settle(maker)
        maker.forget(trip)
        XCTAssertEqual(maker.status(for: trip), DrawnFilmStatus())
        XCTAssertEqual(shelf.films(of: trip), [])
    }

    // MARK: Before the start

    func testTheOfferSaysWhatIsMissingAndWhatItCosts() async throws {
        let service = FakeAI([.fails(AIFailure(.badRequest, detail: "image input is not supported"))])
        let maker = maker(service)
        var offer = await maker.offer(for: trip)
        XCTAssertEqual(offer.readiness, .ready)
        XCTAssertEqual([offer.photos, offer.memories], [2, 1])
        XCTAssertEqual(try XCTUnwrap(offer.dollars).lowerBound, 0.96, accuracy: 0.001)
        XCTAssertEqual(service.requests.count, 0)

        maker.start(trip)
        try await settle(maker)
        XCTAssertEqual(maker.status(for: trip).phase, .stopped(.blindModel))
        offer = await maker.offer(for: trip)
        XCTAssertEqual(offer.readiness, .blindModel("claude-opus-5-6"))

        endpoint = AIEndpoint(style: .openAICompatible, url: URL(string: "https://ai.example.org/v1/chat/completions")!, apiKey: "test-key", model: "test-film-model")
        offer = await maker.offer(for: trip)
        XCTAssertEqual(offer.readiness, .ready)
        XCTAssertNil(offer.dollars)
        endpoint = nil
        offer = await maker.offer(for: trip)
        XCTAssertEqual(offer.readiness, .noAI)
    }

    /// The connection may go between the page's count and the press, or after a first try.
    func testAFilmIsNotBegunAndPaidForWithoutPhotos() async throws {
        let service = FakeAI([.fails(AIFailure(.offline)), .text(Self.film), .text("可以。")])
        let maker = maker(service)
        service.hasNoPhotos = true
        maker.start(trip)
        try await settle(maker)
        XCTAssertEqual(service.requests.count, 0)
        XCTAssertEqual(maker.status(for: trip), DrawnFilmStatus(), "back to the page that says what is in the way")

        service.hasNoPhotos = false
        maker.start(trip)
        try await settle(maker)
        XCTAssertEqual(maker.status(for: trip).phase, .stopped(.offline))
        XCTAssertEqual(service.requests.count, 1)
        service.hasNoPhotos = true
        maker.resume(trip)
        try await settle(maker)
        XCTAssertEqual(service.requests.count, 1, "nothing was drawn yet, so this would still be the whole film")
        XCTAssertEqual(maker.status(for: trip), DrawnFilmStatus())
    }

    /// "No photos" is said only of a chapter that has none.
    func testTheOfferSaysTrulyWhyThereIsNothingToDrawFrom() async throws {
        func photo(_ change: (inout DrawnFilmSource.Photo) -> Void = { _ in }) -> DrawnFilmSource.Photo {
            var photo = DrawnFilmSource.Photo(id: UUID().uuidString, dayKey: "2026-01-02")
            change(&photo)
            return photo
        }
        let video = photo { $0.isPicture = false }
        let deleted = photo { $0.isDeleted = true }
        let theirs = photo { $0.isOwn = false }
        let cases: [(photos: [DrawnFilmSource.Photo], isShared: Bool, expected: DrawnFilmOffer.Readiness)] = [
            ([], false, .nothingToDraw), ([video, deleted], true, .nothingToDraw),
            ([theirs, video], false, .onlyTheirs), ([theirs], true, .picturesAway), ([theirs, photo()], false, .picturesAway),
        ]
        func offer(_ packet: @escaping (String) async throws -> DrawnFilmPacket) async -> DrawnFilmOffer {
            let unused: @MainActor (String, AIEndpoint) -> DrawnFilmDrawing.Tools = { _, _ in fatalError("nothing is drawn") }
            let maker = DrawnFilmMaker(shelf: shelf, app: DrawnFilmMaker.App(
                endpoint: { nil }, packet: packet, tools: unused, ended: { _, _ in }, defaults: UserDefaults(suiteName: suite)!
            ))
            return await maker.offer(for: trip)
        }
        for (photos, isShared, expected) in cases {
            let source = DrawnFilmSource(title: "", isShared: isShared, photos: photos)
            let offer = await offer { _ in throw source.obstacle }
            XCTAssertEqual(offer.readiness, expected)
            XCTAssertFalse(offer.readiness.isAboutAI)
        }
        let unread = await offer { _ in throw CocoaError(.fileNoSuchFile) }
        XCTAssertEqual(unread.readiness, .unreadable)
    }

    func testWithoutAnAIAFinishedFilmSaysSoAndStaysAsItIs() async throws {
        let service = FakeAI([.text(Self.film), .text("可以。"), .text(Self.shot(1, "good();"))])
        let maker = maker(service)
        maker.start(trip)
        try await settle(maker)
        let before: DrawnFilmStatus = maker.status(for: trip)
        XCTAssertEqual(before.phase, .done)
        let asked: Int = service.requests.count
        let part: String = try XCTUnwrap(before.parts.first).id
        endpoint = nil
        maker.revise(trip, saying: "红一点")
        XCTAssertEqual(maker.status(for: trip).phase, .stopped(.noAI))
        maker.redraw(trip, part: part)
        XCTAssertEqual(maker.status(for: trip).phase, .stopped(.noAI))
        XCTAssertEqual(maker.status(for: trip).parts, before.parts)
        maker.resume(trip)
        XCTAssertEqual(maker.status(for: trip).phase, .stopped(.noAI))
        XCTAssertEqual(service.requests.count, asked)
        endpoint = .anthropic(apiKey: "test-key", model: "claude-opus-5-6")
        maker.resume(trip)
        XCTAssertEqual(maker.status(for: trip).phase, .revising([part]), "the redraw asked for before goes on")
        try await settle(maker)
    }

    func testThePriceFollowsWhatFilmsReallyUsed() throws {
        let endpoint = try XCTUnwrap(endpoint)
        var film = DrawnFilmShelf.Making(chapterID: trip, filmID: UUID(), startedAt: Date(timeIntervalSince1970: 1), photoIDs: [:], model: endpoint.model, usage: AIUsage(input: 250_000, output: 50_000))
        XCTAssertEqual(try XCTUnwrap(DrawnFilmPrice.range(endpoint: endpoint, films: [film])).upperBound, 1.62, accuracy: 0.001, "not finished: no measure")
        film.finishedAt = Date(timeIntervalSince1970: 2)
        let range = try XCTUnwrap(DrawnFilmPrice.range(endpoint: endpoint, films: [film]))
        XCTAssertEqual(range.lowerBound, 1.6, accuracy: 0.001)
        XCTAssertEqual(range.upperBound, 2.4, accuracy: 0.001)
    }
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var second = 0.0
    func tick() -> Date { lock.withLock { second += 1; return Date(timeIntervalSince1970: second) } }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set(_ new: Bool) { lock.withLock { value = new } }
}
