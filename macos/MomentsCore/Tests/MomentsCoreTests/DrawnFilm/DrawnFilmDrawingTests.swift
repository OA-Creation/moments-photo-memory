import Foundation
import XCTest
@testable import MomentsCore

/// A drawn film from the first request to the last, with answers written by
/// hand: no service is asked.
final class DrawnFilmDrawingTests: XCTestCase {
    private var library: URL!
    private var shelf: DrawnFilmShelf { DrawnFilmShelf(library: library) }

    override func setUpWithError() throws {
        library = FileManager.default.temporaryDirectory.appendingPathComponent("drawing-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: library) }

    private static let head = "//# film {\"title\":\"Snow\",\"story\":\"s\"}\n//# cast\nconst RED = '#d13f34';\n"
    private static func shot(_ index: Int, _ code: String? = nil) -> String {
        "//# shot {\"name\":\"Shot \(index)\",\"start\":\(index * 3),\"end\":\(index * 3 + 3)}\n\(code ?? "draw\(index)();")\n"
    }
    private static let film = head + shot(0) + shot(1) + shot(2)

    private func begin(_ service: FakeAI) throws -> (DrawnFilmDrawing, DrawnFilmShelf.Making) {
        let drawing = DrawnFilmDrawing(shelf: shelf, tools: service.tools, now: { Date(timeIntervalSince1970: 1_000) })
        return (drawing, try drawing.begin("synthetic-trip", model: "test-film-model"))
    }

    private func code(_ making: DrawnFilmShelf.Making) throws -> [String] {
        let folder = DrawnFilmFolder(url: shelf.folder(chapterID: making.chapterID, filmID: making.filmID))
        return try folder.open().film.segments.map { try folder.code(of: $0) }
    }

    private func film(_ making: DrawnFilmShelf.Making) throws -> DrawnFilm {
        try DrawnFilmFolder(url: shelf.folder(chapterID: making.chapterID, filmID: making.filmID)).open().film
    }

    // MARK: A new film

    func testAFilmIsDrawnLookedAtAndKept() async throws {
        let service = FakeAI([.text(Self.film), .text("可以。")])
        let (drawing, making) = try begin(service)
        let stop = try await drawing.run(making, style: "chalk")
        XCTAssertNil(stop)
        XCTAssertEqual(try code(making), ["draw0();\n", "draw1();\n", "draw2();\n"])
        let film = try film(making)
        XCTAssertEqual([film.title, film.state.rawValue, film.style.base], ["Snow", "done", "chalk"])
        XCTAssertEqual(film.photos, ["p1", "p2"])
        let kept = try XCTUnwrap(shelf.shown(for: "synthetic-trip"))
        XCTAssertNotNil(kept.finishedAt)
        XCTAssertEqual(kept.photoIDs, ["p1": "photo-1", "p2": "photo-2"])
        XCTAssertEqual(kept.usage, AIUsage(input: 20, output: 10), "both requests are counted")
        XCTAssertEqual(service.requests.map { $0.pictures }, [2, 1], "the second look has the drawn picture, not the photos again")
        XCTAssertEqual(service.seen.map(\.count), [0, 0, 1, 2, 3, 3], "the film, its cast, then each shot as soon as it is written")
    }

    /// Cut off, with the app closed in between: only what is missing is asked for.
    func testGoingOnAsksOnlyForWhatIsMissing() async throws {
        let service = FakeAI([.lost(Self.head + Self.shot(0) + Self.shot(1) + "//# shot {\"start\":6"), .text(Self.shot(1) + Self.shot(2)), .text("可以。")])
        let (drawing, making) = try begin(service)
        let stop = try await drawing.run(making)
        XCTAssertEqual(stop, .offline)
        XCTAssertEqual(service.requests.count, 1, "nothing is asked again by itself once text came")
        XCTAssertEqual(try code(making).count, 1, "a shot is whole when the next begins")

        let resumed = try XCTUnwrap(shelf.unfinished(for: "synthetic-trip"))
        let end = try await drawing.run(resumed)
        XCTAssertNil(end)
        XCTAssertEqual(try code(making), ["draw0();\n", "draw1();\n", "draw2();\n"])
        XCTAssertTrue(service.requests[1].model.contains("draw0();"))
        XCTAssertTrue(service.requests[1].person.contains("请从下一行接着写"))
    }

    /// Some services and proxies close a lost answer without an error.
    func testAnAnswerThatJustEndsWaitsForThePersonToo() async throws {
        let service = FakeAI([.ended(Self.head + Self.shot(0) + Self.shot(1)), .text(Self.shot(1) + Self.shot(2)), .text("可以。")])
        let (drawing, making) = try begin(service)
        let stop = try await drawing.run(making)
        XCTAssertEqual(stop, .offline)
        XCTAssertEqual(service.requests.count, 1, "going on would be paid for without asking")
        let end = try await drawing.run(try XCTUnwrap(shelf.unfinished(for: "synthetic-trip")))
        XCTAssertNil(end)
        XCTAssertEqual(try code(making), ["draw0();\n", "draw1();\n", "draw2();\n"])
    }

    /// The same when the film is looked at, mended or changed: one request, then the person.
    func testNoLaterAnswerThatJustEndsIsAskedForAgain() async throws {
        let whole = Self.head + Self.shot(0) + Self.shot(1, "broken();")
        // The look, with a shot still broken; then the mend after a look.
        for (answers, asked) in [([FakeAI.Answer.text(whole), .ended(Self.shot(1, "good();"))], 2), ([.text(whole), .text("可以。"), .ended(Self.shot(1, "good();"))], 3)] {
            let service = FakeAI(answers + [.text(Self.shot(1, "good();")), .text("可以。")])
            let (drawing, making) = try begin(service)
            let stop = try await drawing.run(making)
            XCTAssertEqual(stop, .offline)
            XCTAssertEqual(service.requests.count, asked)
            let end = try await drawing.run(try XCTUnwrap(shelf.unfinished(for: "synthetic-trip")))
            XCTAssertNil(end)
            XCTAssertEqual(try code(making), ["draw0();\n", "good();\n"])
            try FileManager.default.removeItem(at: library)
        }

        // A redraw and a change, whose new cast breaks another shot: the film stays as it was.
        let service = FakeAI([.text(Self.film), .text("可以。"), .ended(Self.shot(1, "good();")), .ended("//# cast\nbreakall();\n" + Self.shot(0, "red0();"))])
        let (drawing, making) = try begin(service)
        _ = try await drawing.run(making)
        let film = try XCTUnwrap(shelf.shown(for: "synthetic-trip"))
        let redrawn = try await drawing.redraw("s02", of: film)
        XCTAssertEqual(redrawn, .offline)
        XCTAssertEqual(service.requests.count, 3)
        let change = try shelf.copy(film, saying: "all red", now: Date(timeIntervalSince1970: 2_000))
        let changed = try await drawing.run(change)
        XCTAssertEqual(changed, .offline)
        XCTAssertEqual(service.requests.count, 4)
        XCTAssertEqual(try code(making), ["draw0();\n", "draw1();\n", "draw2();\n"])
    }

    /// A new cast that breaks other shots goes back also when the rest of the answer is lost.
    func testABreakingCastIsTakenBackAlsoWhenTheAnswerIsLost() async throws {
        let bad = "//# cast\nbreakall();\n" + Self.shot(0, "red0();")
        for cut in [FakeAI.Answer.ended(bad), .lost(bad)] {
            // A look, with one shot broken.
            let service = FakeAI([.text(Self.head + Self.shot(0) + Self.shot(1, "broken();")), cut, .text(Self.shot(1, "good();"))])
            let (drawing, making) = try begin(service)
            let stop = try await drawing.run(making)
            XCTAssertEqual(stop, .offline)
            XCTAssertEqual(service.requests.count, 2)
            let end = try await drawing.run(try XCTUnwrap(shelf.unfinished(for: "synthetic-trip")))
            XCTAssertNil(end)
            XCTAssertEqual(try code(making), ["draw0();\n", "good();\n"])

            // A change.
            service.answers = [cut, .text(Self.shot(0, "red0();"))]
            let change = try shelf.copy(try XCTUnwrap(shelf.shown(for: "synthetic-trip")), saying: "all red", now: Date(timeIntervalSince1970: 2_000))
            let changed = try await drawing.run(change)
            XCTAssertEqual(changed, .offline)
            let done = try await drawing.run(try XCTUnwrap(shelf.unfinished(for: "synthetic-trip")))
            XCTAssertNil(done)
            XCTAssertEqual(service.requests.count, 5)
            XCTAssertEqual(try code(change), ["red0();\n", "good();\n"])
            for film in [making, change] {
                let folder = DrawnFilmFolder(url: shelf.folder(chapterID: film.chapterID, filmID: film.filmID))
                XCTAssertFalse(try folder.castCode(of: folder.open().film).contains("breakall"))
            }
            try FileManager.default.removeItem(at: library)
        }
    }

    // MARK: What one press may cost

    private let opus = AIEndpoint.anthropic(apiKey: "test-key", model: "claude-opus-5-6")

    /// Opus, first film: the page says up to $1.6, and even answers as long
    /// as they are allowed to get stay below that.
    func testOnePressCostsAtMostWhatThePageSaid() async throws {
        let longest = Self.head + Self.shot(0) + Self.shot(1)
        let service = FakeAI([.long(longest), .text(Self.shot(1) + Self.shot(2)), .text("可以。")])
        service.output = { $0 }
        let drawing = DrawnFilmDrawing(shelf: shelf, tools: service.tools, allowance: DrawnFilmAllowance(endpoint: opus, films: []))
        let making = try drawing.begin("synthetic-trip", model: opus.model)
        let stop = try await drawing.run(making)
        XCTAssertEqual(stop, .allowance)
        XCTAssertEqual(service.longest, [64_000], "a second one could cost more than was said")
        XCTAssertEqual(try code(making).count, 1, "what is drawn is kept")
        // Another press, another allowance.
        let next = DrawnFilmDrawing(shelf: shelf, tools: service.tools, allowance: DrawnFilmAllowance(endpoint: opus, films: []))
        service.output = { _ in 9_000 }
        let end = try await next.run(try XCTUnwrap(shelf.unfinished(for: "synthetic-trip")))
        XCTAssertNil(end)
        XCTAssertEqual(service.requests.count, 3)
        XCTAssertEqual(try code(making).count, 3)
    }

    /// Whatever the answers take, the sum stays within the page's number.
    func testTheLongestAnswersTogetherStayWithinTheNumber() throws {
        for model in ["claude-opus-5-6", "claude-sonnet-5-5", "claude-haiku-5-5"] {
            let endpoint = AIEndpoint.anthropic(apiKey: "test-key", model: model)
            var film = DrawnFilmShelf.Making(chapterID: "synthetic-trip", filmID: UUID(), startedAt: Date(timeIntervalSince1970: 1), photoIDs: [:], model: model, usage: AIUsage(input: 20_000, output: 9_000))
            film.finishedAt = Date(timeIntervalSince1970: 2)
            for films in [[], [film]] {
                let most = try XCTUnwrap(DrawnFilmPrice.range(endpoint: endpoint, films: films)).upperBound
                for output in [2_000, 20_000, 64_000] {
                    let allowance = DrawnFilmAllowance(endpoint: endpoint, films: films)
                    var spent = 0.0
                    var asked = 0
                    var request = DrawnFilmRequest(system: String(repeating: "s", count: 12_000), turns: [.person([.text(String(repeating: "字", count: 10_000))])])
                    while let longest = allowance.longestAnswer(to: request, atLeast: DrawnFilmAllowance.leastDrawing) {
                        request.longest = longest
                        let used = AIUsage(input: DrawnFilmAllowance.tokens(in: request), output: min(output, longest))
                        allowance.spend(request, used: used, isCounted: true)
                        spent += try XCTUnwrap(DrawnFilmPrice.dollars(used, endpoint: endpoint))
                        asked += 1
                    }
                    XCTAssertGreaterThan(asked, 0, "one whole film always fits")
                    XCTAssertLessThanOrEqual(spent, most, model)
                }
            }
        }
    }

    /// An answer that broke off never says what it cost: it counts in full.
    func testABrokenOffAnswerCountsInFull() throws {
        let allowance = DrawnFilmAllowance(endpoint: opus, films: [])
        let request = DrawnFilmRequest(system: "s", turns: [.person([.text("t")])])
        allowance.spend(request, used: AIUsage(input: 10, output: 1), isCounted: false)
        XCTAssertNil(allowance.longestAnswer(to: request, atLeast: DrawnFilmAllowance.leastDrawing))
    }

    /// Nobody knows the price: the number of requests is the limit.
    func testAServiceWithoutAPriceGetsOnlySoManyRequests() async throws {
        let other = AIEndpoint(style: .openAICompatible, url: URL(string: "https://ai.invalid/v1/chat/completions")!, apiKey: "test-key", model: "some-model")
        let long = (0..<8).map { FakeAI.Answer.long(($0 == 0 ? Self.head : "") + Self.shot($0)) }
        let service = FakeAI(long)
        let drawing = DrawnFilmDrawing(shelf: shelf, tools: service.tools, allowance: DrawnFilmAllowance(endpoint: other, films: []))
        let stop = try await drawing.run(try drawing.begin("synthetic-trip", model: other.model))
        XCTAssertEqual(stop, .allowance)
        XCTAssertEqual(service.requests.count, DrawnFilmAllowance.requests)
    }

    /// It thinks for minutes and then breaks, without a word on what that cost.
    func testWithoutAPriceARequestTurnedDownCountsToo() async throws {
        let other = AIEndpoint(style: .openAICompatible, url: URL(string: "https://ai.invalid/v1/chat/completions")!, apiKey: "test-key", model: "some-model")
        let busy = FakeAI.Answer.fails(AIFailure(.overloaded))
        let service = FakeAI([busy, busy, .long(Self.head + Self.shot(0)), busy, busy, busy])
        let drawing = DrawnFilmDrawing(shelf: shelf, tools: service.tools, allowance: DrawnFilmAllowance(endpoint: other, films: []))
        let stop = try await drawing.run(try drawing.begin("synthetic-trip", model: other.model))
        XCTAssertEqual(stop, .allowance)
        XCTAssertEqual(service.requests.count, DrawnFilmAllowance.requests)
    }

    /// $4.05 is written as $4 on the page.
    func testTheAllowanceIsNeverRoundedUp() throws {
        let fable = AIEndpoint.anthropic(apiKey: "test-key", model: "claude-fable-5")
        let request = DrawnFilmRequest(system: "", turns: [])
        let allowance = DrawnFilmAllowance(endpoint: fable, films: [])
        allowance.spend(request, used: AIUsage(input: 0, output: 64_000), isCounted: true)
        // $4.00 - $3.20 - $0.001 for the next question, at $50 for a million.
        XCTAssertEqual(try XCTUnwrap(allowance.longestAnswer(to: request, atLeast: 1)), 15_980, accuracy: 1)
    }

    /// The second look is a bonus: without money for it the film is done.
    func testAWholeFilmIsNotStoppedForItsSecondLook() async throws {
        let service = FakeAI([.text(Self.film), .text("可以。")])
        service.output = { $0 }
        let drawing = DrawnFilmDrawing(shelf: shelf, tools: service.tools, allowance: DrawnFilmAllowance(endpoint: opus, films: []))
        let stop = try await drawing.run(try drawing.begin("synthetic-trip", model: opus.model))
        XCTAssertNil(stop)
        XCTAssertNotNil(shelf.shown(for: "synthetic-trip")?.finishedAt)
        XCTAssertLessThanOrEqual(service.requests.count, 2)
    }

    /// The one switch in case the owner wants no stills sent.
    func testWithoutStillsNoneAreSentAndTheFilmIsDone() async throws {
        let service = FakeAI([.text(Self.film)])
        let drawing = DrawnFilmDrawing(shelf: shelf, tools: service.tools, showsStills: false)
        let stop = try await drawing.run(try drawing.begin("synthetic-trip", model: "test-film-model"))
        XCTAssertNil(stop)
        XCTAssertEqual(service.requests.count, 1)

        // One that does not run is still mended, told in words.
        shelf.removeAll(of: "synthetic-trip")
        service.answers = [.text(Self.head + Self.shot(0) + Self.shot(1, "broken();")), .text(Self.shot(1, "good();"))]
        let mended = try await drawing.run(try drawing.begin("synthetic-trip", model: "test-film-model"))
        XCTAssertNil(mended)
        XCTAssertEqual(service.requests.count, 3)
        XCTAssertEqual(service.requests.last?.pictures, 0)
    }

    /// At its longest answer the film goes on by itself.
    func testALongFilmGoesOnByItself() async throws {
        let service = FakeAI([.long(Self.head + Self.shot(0) + Self.shot(1)), .text(Self.shot(1) + Self.shot(2)), .text("可以。")])
        let (drawing, making) = try begin(service)
        let stop = try await drawing.run(making)
        XCTAssertNil(stop)
        XCTAssertEqual(try code(making).count, 3)
    }

    /// The cast can be nine tenths of the writing: what came of it is paid for.
    func testAPartThatBrokeOffGoesOnFromItsLastWholeLine() async throws {
        let first = "//# film {\"title\":\"Snow\"}\n//# cast\nconst RED = 1;\nconst BLU"
        let service = FakeAI([.lost(first), .long("```js\nconst BLUE = 2;\n" + Self.shot(0) + "//# shot {\"start\":3,\"end\":6}\nhalf();\nhal"), .text("whole();"), .text("可以。")])
        let (drawing, making) = try begin(service)
        let stop = try await drawing.run(making)
        XCTAssertEqual(stop, .offline)
        let end = try await drawing.run(try XCTUnwrap(shelf.unfinished(for: "synthetic-trip")))
        XCTAssertNil(end)
        XCTAssertTrue(service.requests[1].model.hasSuffix("//# cast\nconst RED = 1;\n"))
        XCTAssertTrue(service.requests[2].model.hasSuffix("half();\n"))
        let folder = DrawnFilmFolder(url: shelf.folder(chapterID: making.chapterID, filmID: making.filmID))
        XCTAssertEqual(try folder.castCode(of: folder.open().film), "const RED = 1;\nconst BLUE = 2;\n")
        XCTAssertEqual(try code(making), ["draw0();\n", "half();\nwhole();\n"])
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: folder.url.path).contains("unfinished.txt"))
    }

    func testAShotThatDoesNotFitIsAskedForAgain() async throws {
        let gap = Self.shot(5)
        let service = FakeAI([.text(Self.head + Self.shot(0) + gap + Self.shot(6)), .text(Self.shot(1)), .text("可以。")])
        let (drawing, making) = try begin(service)
        let stop = try await drawing.run(making)
        XCTAssertNil(stop)
        XCTAssertEqual(try code(making), ["draw0();\n", "draw1();\n"])
        XCTAssertTrue(service.requests[1].person.contains("each shot starts when the one before it ends"))
    }

    func testAnAIThatNeverGetsOnIsNotPaidForever() async throws {
        let service = FakeAI([.long(Self.head + Self.shot(0) + Self.shot(1)), .long("//# shot {\"start\":3")])
        let (drawing, making) = try begin(service)
        let stop = try await drawing.run(making)
        XCTAssertEqual(stop, .badDrawing)
        XCTAssertEqual(service.requests.count, 2)
    }

    // MARK: What may no longer go

    /// Before every request the chapter is read again.
    func testWhatWasTakenAwayIsNotSentAgain() async throws {
        let quoted = Self.head + Self.shot(0, "say('雪落在围巾上', 1);") + Self.shot(1)
        let service = FakeAI([.lost(quoted), .text(Self.shot(1)), .text("可以。")])
        let (drawing, making) = try begin(service)
        _ = try await drawing.run(making)
        XCTAssertTrue(service.requests[0].person.contains("雪落在围巾上"))

        service.takeAway()
        _ = try await drawing.run(try XCTUnwrap(shelf.unfinished(for: "synthetic-trip")))
        XCTAssertEqual(service.requests[1].pictures, 1)
        for request in service.requests.dropFirst() {
            XCTAssertFalse((request.person + request.model).contains("雪落在围巾上"))
        }
        XCTAssertTrue(service.requests[1].model.contains("say('…', 1);"))
        XCTAssertTrue(try code(making)[0].contains("雪落在围巾上"), "the film on the device stays as it was drawn")
        XCTAssertEqual(service.known, [nil, ["p1": "photo-1", "p2": "photo-2"], ["p1": "photo-1", "p2": "photo-2"]])
    }

    /// They are drawn into the stills of the film as well.
    func testWhatWasTakenAwayIsNotSentAsAPicture() async throws {
        for isBroken in [false, true] {
            let service = FakeAI([.lost(Self.head + Self.shot(0, "say('雪落在围巾上', 1);")), .text(Self.shot(1, isBroken ? "broken();" : "good();")), .text(Self.shot(1, "good();"))])
            let (drawing, making) = try begin(service)
            _ = try await drawing.run(making)
            service.takeAway()
            let stop = try await drawing.run(try XCTUnwrap(shelf.unfinished(for: "synthetic-trip")))
            XCTAssertNil(stop)
            XCTAssertEqual(service.requests.count, isBroken ? 3 : 2, "with nothing to mend and nothing to show nobody is asked")
            XCTAssertEqual(service.requests.dropFirst(2).map(\.pictures), isBroken ? [0] : [])
            XCTAssertEqual(try code(making)[1], "good();\n")
            shelf.removeAll(of: "synthetic-trip")
        }
    }

    /// A line the AI got wrong is quoted to it, and quotes the chapter.
    func testTroubleDoesNotBringTakenAwayWordsBack() async throws {
        let bad = "//# shot {\"name\":\"雪落在围巾上\",\"start\":3\ndraw();\n"
        let service = FakeAI([.text(Self.head + Self.shot(0) + bad + Self.shot(1)), .text(Self.shot(1)), .text("可以。")])
        service.takesAwayAfterFirst = true
        let (drawing, making) = try begin(service)
        _ = try await drawing.run(making)
        XCTAssertTrue(service.requests[1].person.contains("上次停下的原因"))
        XCTAssertFalse(service.requests[1].person.contains("雪落在围巾上"))
        XCTAssertEqual(shelf.shown(for: "synthetic-trip")?.told, [], "nothing of the chapter is quoted")
    }

    /// The AI writes them into the film as well.
    func testNamesAndTownsCountAsTold() {
        let source = DrawnFilmSource(title: "", isShared: true, photos: [
            DrawnFilmSource.Photo(id: "photo-1", dayKey: "2026-01-02", coordinate: GeoPoint(latitude: 0.1, longitude: 0.1), town: "Snowtown", people: [.friend(id: "f", name: "小雪人")]),
        ])
        XCTAssertEqual(Set(DrawnFilmPacket.make(source).facts.texts), ["小雪人", "Snowtown"])
    }

    // MARK: Broken shots

    /// What it changed before it was lost was never tried out.
    func testALostLookLeavesTheFilmAsItWas() async throws {
        let service = FakeAI([.text(Self.film), .lost("//# cast\nbreakall();\n" + Self.shot(0, "broken();") + Self.shot(1))])
        let (drawing, making) = try begin(service)
        let stop = try await drawing.run(making)
        XCTAssertNil(stop)
        XCTAssertEqual(try code(making), ["draw0();\n", "draw1();\n", "draw2();\n"])
        let folder = DrawnFilmFolder(url: shelf.folder(chapterID: making.chapterID, filmID: making.filmID))
        XCTAssertEqual(try folder.castCode(of: folder.open().film), "const RED = '#d13f34';\n")
    }

    func testAFineShotGoesBackAlsoWhenItWasWrittenTwice() async throws {
        let service = FakeAI([.text(Self.film), .text(Self.shot(0, "broken1();") + Self.shot(0, "broken2();"))])
        let (drawing, making) = try begin(service)
        let stop = try await drawing.run(making)
        XCTAssertNil(stop)
        XCTAssertEqual(try code(making), ["draw0();\n", "draw1();\n", "draw2();\n"])
    }

    func testABrokenShotIsDrawnAgainAndAFineOneNeverGetsWorse() async throws {
        let service = FakeAI([.text(Self.head + Self.shot(0) + Self.shot(1, "broken1();")), .text(Self.shot(0, "broken0();") + Self.shot(1, "good1();"))])
        let (drawing, making) = try begin(service)
        let stop = try await drawing.run(making)
        XCTAssertNil(stop)
        XCTAssertEqual(try code(making), ["draw0();\n", "good1();\n"])
        XCTAssertTrue(service.requests[1].person.contains("badCode"))
    }

    func testAShotThatStaysBrokenIsMarkedAndTheRestStays() async throws {
        let service = FakeAI([.text(Self.head + Self.shot(0) + Self.shot(1, "broken();"))] + Array(repeating: .text(Self.shot(1, "broken();")), count: 9))
        let (drawing, making) = try begin(service)
        let stop = try await drawing.run(making)
        XCTAssertNil(stop)
        XCTAssertEqual(try film(making).segments.map(\.state), [.ready, .failed])
        XCTAssertEqual(service.requests.count, 4, "the film, the look and two more tries")

        service.answers = [.text(Self.shot(1, "good();"))]
        let again = try await drawing.redraw("s02", of: try XCTUnwrap(shelf.shown(for: "synthetic-trip")))
        XCTAssertNil(again)
        XCTAssertEqual(try code(making), ["draw0();\n", "good();\n"])
    }

    /// This device's web page does not open: no shot is drawn again for that.
    func testADeviceThatCannotTryTheFilmOutPaysForNothingMore() async throws {
        let service = FakeAI([.text(Self.film), .text(Self.shot(0, "again();"))])
        service.cannotLook = true
        let (drawing, making) = try begin(service)
        let stop = try await drawing.run(making)
        XCTAssertNil(stop)
        XCTAssertEqual(service.requests.count, 1)
        XCTAssertEqual(try code(making), ["draw0();\n", "draw1();\n", "draw2();\n"])
        XCTAssertEqual(try film(making).segments.map(\.state), [.ready, .ready, .ready])

        // The person asks for it: that is another matter.
        let again = try await drawing.redraw("s01", of: try XCTUnwrap(shelf.shown(for: "synthetic-trip")))
        XCTAssertNil(again)
        XCTAssertEqual(try code(making).first, "again();\n")
        XCTAssertFalse(service.requests[1].person.contains("engine"))
    }

    // MARK: A change

    func testAChangeKeepsTheOldFilmUntilItIsWhole() async throws {
        let service = FakeAI([.text(Self.film), .text("可以。"), .lost(Self.shot(0, "red0();") + Self.shot(2, "red2();")), .text("//# cast\nconst BLUE = 1;\n" + Self.shot(2, "red2();"))])
        let (drawing, old) = try begin(service)
        _ = try await drawing.run(old)
        let shown = try XCTUnwrap(shelf.shown(for: "synthetic-trip"))
        let change = try shelf.copy(shown, saying: "围巾改成红色", now: Date(timeIntervalSince1970: 2_000))
        let stop = try await drawing.run(change)
        XCTAssertEqual(stop, .offline)
        XCTAssertEqual(shelf.shown(for: "synthetic-trip")?.filmID, old.filmID)
        XCTAssertTrue(service.requests[2].person.contains("围巾改成红色"))

        let half = try XCTUnwrap(shelf.unfinished(for: "synthetic-trip"))
        XCTAssertEqual(half.changed, ["s01"])
        let end = try await drawing.run(half)
        XCTAssertNil(end)
        XCTAssertTrue(service.requests[3].person.contains("0 到 3 秒那段"), "what is changed already is not asked for again")
        let new = try XCTUnwrap(shelf.shown(for: "synthetic-trip"))
        XCTAssertEqual(new.filmID, change.filmID)
        XCTAssertEqual(try code(new), ["red0();\n", "draw1();\n", "red2();\n"])
        let folder = DrawnFilmFolder(url: shelf.folder(chapterID: new.chapterID, filmID: new.filmID))
        XCTAssertEqual(try folder.castCode(of: folder.open().film), "const RED = '#d13f34';\n\nconst BLUE = 1;\n")
        XCTAssertEqual(try code(old), ["draw0();\n", "draw1();\n", "draw2();\n"])
        shelf.remove(new)
        XCTAssertEqual(shelf.shown(for: "synthetic-trip")?.filmID, old.filmID, "taken back without asking the AI")
    }

    /// What is added to the cast can break every shot: then none of it stays.
    func testACastThatBreaksTheOtherShotsIsTakenBack() async throws {
        let service = FakeAI([.text(Self.film), .text("//# cast\nbreakall();\n" + Self.shot(0, "other();"))])
        let (drawing, making) = try begin(service)
        let stop = try await drawing.run(making)
        XCTAssertNil(stop)
        XCTAssertEqual(try code(making), ["draw0();\n", "draw1();\n", "draw2();\n"])

        service.answers = [.text("//# cast\nconst RED = 2;\n" + Self.shot(0, "never();")), .text(Self.shot(0, "red0();"))]
        let change = try shelf.copy(try XCTUnwrap(shelf.shown(for: "synthetic-trip")), saying: "红一点", now: Date(timeIntervalSince1970: 2_000))
        let end = try await drawing.run(change)
        XCTAssertNil(end)
        XCTAssertTrue(service.requests[3].person.contains("RED has already been declared"))
        XCTAssertEqual(try code(change)[0], "red0();\n")
    }

    /// Going on asks the AI again; the broken change is never put on show.
    func testAChangeThatDidNotComeOutIsNotTakenByGoingOn() async throws {
        let bad = FakeAI.Answer.text(Self.shot(0, "broken();"))
        let service = FakeAI([.text(Self.film), .text("可以。"), bad, bad, bad, .text(Self.shot(0, "red0();"))])
        let (drawing, old) = try begin(service)
        _ = try await drawing.run(old)
        let change = try shelf.copy(try XCTUnwrap(shelf.shown(for: "synthetic-trip")), saying: "红一点", now: Date(timeIntervalSince1970: 2_000))
        let stop = try await drawing.run(change)
        XCTAssertEqual(stop, .badDrawing)
        XCTAssertEqual(shelf.shown(for: "synthetic-trip")?.filmID, old.filmID)
        let end = try await drawing.run(try XCTUnwrap(shelf.unfinished(for: "synthetic-trip")))
        XCTAssertNil(end)
        XCTAssertEqual(service.requests.count, 6)
        XCTAssertEqual(try film(change).segments.map(\.state), [.ready, .ready, .ready])
        XCTAssertEqual(try code(change)[0], "red0();\n")
    }

    /// What went wrong with a change quotes the chapter just as well.
    func testTroubleWithAChangeDoesNotBringTakenAwayWordsBack() async throws {
        let service = FakeAI([.text(Self.film), .text("可以。"), .text("//# cast\nbreakall();\n" + Self.shot(0)), .text(Self.shot(0, "red0();"))])
        service.detail = "Unexpected identifier '雪落在围巾上'"
        let (drawing, old) = try begin(service)
        _ = try await drawing.run(old)
        let change = try shelf.copy(try XCTUnwrap(shelf.shown(for: "synthetic-trip")), saying: "红一点", now: Date(timeIntervalSince1970: 2_000))
        service.takesAwayAfterFirst = true
        let stop = try await drawing.run(change)
        XCTAssertNil(stop)
        guard service.requests.count == 4 else { return XCTFail("asked \(service.requests.count) times") }
        XCTAssertTrue(service.requests[2].person.contains("雪落在围巾上"), "it was still there")
        XCTAssertTrue(service.requests[3].person.contains("Unexpected identifier"), "what went wrong is told")
        XCTAssertFalse(service.requests[3].person.contains("雪落在围巾上"))
    }

    /// A redraw sends the whole chapter as well, and ends without `finish`.
    func testARedrawKeepsOnlyQuotedWords() async throws {
        let service = FakeAI([.text(Self.film), .text("可以。"), .text(Self.shot(1, "say('落在围巾');"))])
        let (drawing, making) = try begin(service)
        _ = try await drawing.run(making)
        let stop = try await drawing.redraw("s02", of: try XCTUnwrap(shelf.shown(for: "synthetic-trip")))
        XCTAssertNil(stop)
        XCTAssertEqual(service.requests.count, 3)
        XCTAssertEqual(shelf.shown(for: "synthetic-trip")?.told, ["落在围巾"])
    }

    /// The film on show is the one being redrawn.
    func testARedrawThatBreaksOffLeavesTheFilmAsItWas() async throws {
        let half = "//# cast\nbreakall();\n" + Self.shot(1, "good();")
        for answer in [FakeAI.Answer.lost(half), .stopped(half)] {
            let service = FakeAI([.text(Self.head + Self.shot(0) + Self.shot(1, "broken();")), .text("可以。"), .text("可以。"), .text("可以。"), answer])
            let (drawing, making) = try begin(service)
            _ = try await drawing.run(making)
            let before = try film(making)
            let shown = try XCTUnwrap(shelf.shown(for: "synthetic-trip"))
            _ = await Task { try? await drawing.redraw("s02", of: shown) }.value
            XCTAssertEqual(service.requests.count, 5)
            XCTAssertEqual(try film(making), before)
            shelf.removeAll(of: "synthetic-trip")
        }
    }

    /// The page can call a shot broken that runs: a redraw that does not come
    /// out must not cost the picture that was there.
    func testARedrawThatDoesNotComeOutLeavesTheShotAsItWas() async throws {
        let bad = FakeAI.Answer.text(Self.shot(1, "broken();"))
        for answers in [[bad, bad], [.text("可以。"), .text("可以。")]] {
            let service = FakeAI([.text(Self.film), .text("可以。")] + answers)
            let (drawing, making) = try begin(service)
            _ = try await drawing.run(making)
            let before = try film(making)
            XCTAssertEqual(before.segments.map(\.state), [.ready, .ready, .ready])
            let stop = try await drawing.redraw("s02", of: try XCTUnwrap(shelf.shown(for: "synthetic-trip")))
            XCTAssertEqual(stop, .badDrawing)
            XCTAssertEqual(service.requests.count, 4)
            // Its code may be written again under a new number.
            XCTAssertEqual(try film(making).segments.map(\.state), [.ready, .ready, .ready])
            XCTAssertEqual(try film(making).segments.map(\.sha256), before.segments.map(\.sha256))
            XCTAssertEqual(try code(making), ["draw0();\n", "draw1();\n", "draw2();\n"])
            shelf.removeAll(of: "synthetic-trip")
        }
    }

    /// One that was broken before stays so, and can be asked for again.
    func testABrokenShotStaysBrokenWhenARedrawDoesNotComeOut() async throws {
        let bad = FakeAI.Answer.text(Self.shot(1, "broken();"))
        let service = FakeAI([.text(Self.head + Self.shot(0) + Self.shot(1, "broken();")), .text("可以。"), bad, bad, bad, bad])
        let (drawing, making) = try begin(service)
        _ = try await drawing.run(making)
        let before = try film(making)
        XCTAssertEqual(before.segments.map(\.state), [.ready, .failed])
        let stop = try await drawing.redraw("s02", of: try XCTUnwrap(shelf.shown(for: "synthetic-trip")))
        XCTAssertEqual(stop, .badDrawing)
        XCTAssertEqual(try film(making), before)
    }

    // MARK: Stopping

    func testABusyServiceIsAskedAgainOnlyBeforeItAnswers() async throws {
        let busy = AIFailure(.overloaded, status: 529, retryAfter: 7)
        let service = FakeAI([.fails(busy), .text(Self.film), .text("可以。")])
        let (drawing, making) = try begin(service)
        let stop = try await drawing.run(making)
        XCTAssertNil(stop)
        XCTAssertEqual(service.waits, [7])

        service.answers = [.lost(Self.head + Self.shot(0) + Self.shot(1), busy)]
        let second = try drawing.begin("another-trip", model: "test-film-model")
        let end = try await drawing.run(second)
        XCTAssertEqual(end, .busy)
        XCTAssertEqual(service.requests.count, 4)
    }

    /// Thinking is paid for, also when no word follows.
    func testAServiceThatBrokeOffWhileThinkingIsNotAskedAgain() async throws {
        let service = FakeAI([.thought(AIFailure(.overloaded, status: 529, retryAfter: 1)), .text(Self.film)])
        let (drawing, making) = try begin(service)
        let stop = try await drawing.run(making)
        XCTAssertEqual(stop, .busy)
        XCTAssertEqual(service.requests.count, 1)
    }

    func testWhyItStoppedIsTold() async throws {
        let cases: [(FakeAI.Answer, DrawnFilmStop)] = [
            (.fails(AIFailure(.offline)), .offline), (.fails(AIFailure(.noBalance)), .outOfCredit), (.fails(AIFailure(.badKey)), .badKey), (.fails(AIFailure(.notSetUp)), .noAI),
            (.fails(AIFailure(.badRequest, detail: "this model does not support image input")), .blindModel),
            (.fails(AIFailure(.refused)), .refused), (.text("I cannot draw this."), .refused), (.fails(AIFailure(.badRequest)), .unknown),
        ]
        for (answer, expected) in cases {
            let (drawing, making) = try begin(FakeAI([answer]))
            let stop = try await drawing.run(making)
            XCTAssertEqual(stop, expected)
        }
    }

    func testCancellingKeepsWhatIsDrawnAndSendsNothingMore() async throws {
        let service = FakeAI([.stopped(Self.head + Self.shot(0) + Self.shot(1)), .text(Self.film)])
        let (drawing, making) = try begin(service)
        let task = Task { try await drawing.run(making) }
        do {
            _ = try await task.value
            XCTFail("not cancelled")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(service.requests.count, 1)
        XCTAssertEqual(try code(making).count, 1)
        XCTAssertEqual(shelf.unfinished(for: "synthetic-trip")?.usage, AIUsage(input: 10, output: 5), "what was used is still counted")
    }
}

/// An AI that answers what the test wrote, and a chapter read afresh for each request.
final class FakeAI: @unchecked Sendable {
    enum Answer {
        case text(String), long(String), ended(String), lost(String, AIFailure = AIFailure(.offline)), fails(AIFailure), stopped(String), thought(AIFailure)
    }
    struct Request { var person: String; var model: String; var pictures: Int }

    private let lock = NSLock()
    var answers: [Answer]
    private(set) var requests: [Request] = []
    private(set) var longest: [Int] = []
    /// What an answer took, given how long it was allowed to get.
    var output: (Int) -> Int = { _ in 5 }
    private(set) var known: [[String: String]?] = []
    private(set) var waits: [Int] = []
    private(set) var seen: [[String]] = []
    private var isTakenAway = false
    /// No photo can go: its picture did not come, or none is left.
    var hasNoPhotos = false
    var cannotLook = false
    var takesAwayAfterFirst = false
    var detail = "broken is not defined"

    init(_ answers: [Answer]) { self.answers = answers }

    func takeAway() { lock.withLock { isTakenAway = true } }

    private static func picture(_ mark: UInt8) -> DrawnFilmPicture {
        DrawnFilmPicture(cleaning: Data([0xFF, 0xD8, 0xFF, 0xC0, 0, 8, 8, 0, 1, 0, 1, 0, 0xFF, 0xDA, 0, 2, mark, 0xFF, 0xD9]))!
    }

    var tools: DrawnFilmDrawing.Tools {
        DrawnFilmDrawing.Tools(gather: gather, ask: ask, look: look, pause: { seconds in self.lock.withLock { self.waits.append(seconds) } }, changed: { film, _ in
            self.lock.withLock { self.seen.append(film.segments.map(\.id)) }
        })
    }

    @Sendable private func gather(_ codes: [String: String]?) async throws -> DrawnFilmDrawing.Material {
        lock.withLock {
            known.append(codes)
            let source = DrawnFilmSource(title: "Synthetic trip", isShared: true, photos: [
                DrawnFilmSource.Photo(id: "photo-1", isDeleted: isTakenAway, dayKey: "2026-01-02", words: [DrawnFilmSource.Words(isOwn: true, text: "雪落在围巾上")]),
                DrawnFilmSource.Photo(id: "photo-2", dayKey: "2026-01-03"),
            ])
            let unreadable: Set<String> = hasNoPhotos ? ["photo-1", "photo-2"] : []
            return DrawnFilmDrawing.Material(packet: DrawnFilmPacket.make(source, unreadable: unreadable, keeping: codes), pictures: ["p1": Self.picture(1), "p2": Self.picture(2)])
        }
    }

    @Sendable private func ask(_ request: DrawnFilmRequest, _ used: @Sendable (AIUsage) -> Void, _ text: @Sendable (String) throws -> Void) async throws -> AIStreamReader.End {
        let answer = lock.withLock { () -> Answer in
            func words(_ isModel: Bool) -> String {
                request.turns.filter { $0.isModel == isModel }.flatMap(\.parts).map { part in if case .text(let text) = part { text } else { "" } }.joined(separator: "\n")
            }
            let pictures = request.turns.flatMap(\.parts).filter { part in if case .picture = part { true } else { false } }.count
            if takesAwayAfterFirst { isTakenAway = true }
            longest.append(request.longest)
            requests.append(Request(person: words(false), model: words(true), pictures: pictures))
            return answers.isEmpty ? .fails(AIFailure(.other)) : answers.removeFirst()
        }
        func send(_ answer: String) throws {
            used(AIUsage(input: 10, output: 1))
            var rest = Substring(answer)
            while !rest.isEmpty {
                try text(String(rest.prefix(7)))
                rest = rest.dropFirst(7)
            }
            used(AIUsage(input: 10, output: output(request.longest)))
        }
        switch answer {
        case .text(let answer): try send(answer); return .finished
        case .long(let answer): try send(answer); return .length
        case .ended(let answer): try send(answer); return .cut
        case .lost(let answer, let failure): try send(answer); throw failure
        case .fails(let failure): throw failure
        case .thought(let failure): used(AIUsage(input: 10, output: 900)); throw failure
        case .stopped(let answer):
            try send(answer)
            withUnsafeCurrentTask { $0?.cancel() }
            throw CancellationError()
        }
    }

    @Sendable private func look(_ ids: [String], _ film: DrawnFilm, _ folder: DrawnFilmFolder) async throws -> (faults: [DrawnFilmFault], pictures: [DrawnFilmPicture]) {
        if cannotLook { return (ids.map { DrawnFilmFault(.engine, segment: $0) }, []) }
        let isBroken = try folder.castCode(of: film).contains("breakall")
        let faults = try film.segments.filter { ids.contains($0.id) }.compactMap { segment in
            try isBroken || folder.code(of: segment).contains("broken") ? DrawnFilmFault(.badCode, segment: segment.id, detail: detail) : nil
        }
        return (faults, [Self.picture(9)])
    }
}
