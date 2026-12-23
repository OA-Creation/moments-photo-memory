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

    private func maker(_ service: FakeAI) -> DrawnFilmMaker {
        let clock = Clock()
        return DrawnFilmMaker(shelf: shelf, app: DrawnFilmMaker.App(
            endpoint: { [unowned self] in self.endpoint }, packet: { _ in try? await service.tools.gather(nil).packet },
            tools: { _, _ in service.tools }, ended: { [unowned self] in self.ended.append($1.phase) }, defaults: UserDefaults(suiteName: suite)!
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
