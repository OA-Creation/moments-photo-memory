import AVFoundation
import MomentsCore
import SwiftData
import XCTest
#if os(iOS)
@testable import MomentsPhone
#else
@testable import Moments
#endif

/// A chapter's film from "Start drawing" to the saved video, on both apps:
/// the page, the maker, the files, the shut-in code and the player are the
/// real ones; only the AI is a text (`DrawnFilmTrial`).
@MainActor
final class DrawnFilmWiringTests: XCTestCase {
    private var library: URL!
    private var container: ModelContainer!

    private let answer = """
    //# film {"title":"Two suns","story":"One sun becomes two."}
    //# cast
    function sun(x, colour) { circ(x, 270, 60, colour); }
    //# shot {"name":"One","start":0,"end":0.6}
    sky('#88bbee', '#ffffff'); sun(200 + u * 500, '#d13f34');
    //# shot {"name":"Two","start":0.6,"end":1.2}
    sky('#ffffff', '#88bbee'); sun(700, '#d13f34'); sun(200, '#f3c9a6'); photo('p1', 480, 200, 200);
    """

    override func setUp() async throws {
        library = FileManager.default.temporaryDirectory.appendingPathComponent("drawn-film-\(UUID().uuidString)", isDirectory: true)
        container = try MomentsPersistence.makeContainer(inMemory: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: library) }

    func testAChapterIsDrawnPlayedAndSaved() async throws {
        try await fromStartToEnd(answer, shots: 2)
    }

    /// The same with a film an AI wrote, which is not in the repository.
    func testATrialFilmIsDrawnPlayedAndSaved() async throws {
        guard let path = ProcessInfo.processInfo.environment["DRAWN_FILM_TRIAL"] else { throw XCTSkip("set DRAWN_FILM_TRIAL") }
        let text = try String(contentsOfFile: path, encoding: .utf8)
        try await fromStartToEnd(text, shots: text.components(separatedBy: "\n//# shot ").count - 1)
    }

    private func fromStartToEnd(_ answer: String, shots: Int) async throws {
        let shelf = DrawnFilmShelf(library: library)
        let maker: DrawnFilmMaker = DrawnFilmTrial.maker(answer: answer, photos: (1...12).map { "photo-\($0)" }, shelf: shelf, pace: .zero)
        let desk = DrawnFilmDesk()
        desk.open(maker: maker, shelf: shelf, container: container)
        let screening = try XCTUnwrap(desk.screening?("chapter"))
        let player = try XCTUnwrap(screening.player as? DrawnFilmPlayer)
        defer { player.close() }
        await player.refresh()
        XCTAssertEqual(player.timeline.seconds, 0, "there is no film yet")

        maker.start("chapter")
        try await until("it is drawn", 120) { maker.status(for: "chapter").phase == .done }
        let parts: [DrawnFilm.Segment] = maker.status(for: "chapter").parts
        XCTAssertEqual(parts.filter { $0.state == .ready }.count, shots)

        maker.setStyle("chapter", to: "paper")
        await player.refresh()
        XCTAssertEqual(player.timeline.spans.count, shots)
        player.play()
        try await until("it plays to the end", 120) { !player.isPlaying }
        XCTAssertEqual(player.time, parts.last?.end ?? 0, accuracy: 0.01)
        XCTAssertEqual(player.timeline.spans.count, shots, "no shot was left out")
        let small = await player.picture(part: "s01", style: "chalk", width: 240)
        XCTAssertEqual(small?.width, 240)

        let url: URL = try await screening.player.saveVideo { _ in }
        defer { try? FileManager.default.removeItem(at: url) }
        let seconds: Double = try await AVURLAsset(url: url).load(.duration).seconds
        XCTAssertEqual(seconds, player.timeline.seconds, accuracy: 0.1)
    }

    /// Its code can be damaged later, when nobody is drawing any more.
    func testAFinishedFilmPassesOverADamagedShot() async throws {
        let shelf = DrawnFilmShelf(library: library)
        let third = "\n//# shot {\"name\":\"Three\",\"start\":1.2,\"end\":1.8}\nsky('#88bbee', '#ffffff');"
        let maker: DrawnFilmMaker = DrawnFilmTrial.maker(answer: answer + third, photos: ["photo-1"], shelf: shelf, pace: .zero)
        maker.start("chapter")
        try await until("it is drawn", 120) { maker.status(for: "chapter").phase == .done }
        let making = try XCTUnwrap(shelf.shown(for: "chapter"))
        let folder: URL = shelf.folder(chapterID: "chapter", filmID: making.filmID)
        let names: [String] = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        for name in names where name.hasPrefix("seg-s02") {
            try Data("broken".utf8).write(to: folder.appendingPathComponent(name))
        }

        let desk = DrawnFilmDesk()
        desk.open(maker: maker, shelf: shelf, container: container)
        let player = try XCTUnwrap(desk.screening?("chapter").player as? DrawnFilmPlayer)
        defer { player.close() }
        await player.refresh()
        XCTAssertEqual(player.timeline.spans.map(\.segment.id), ["s01", "s03"])
        player.play()
        try await until("it plays to the end", 60) { !player.isPlaying }
        XCTAssertEqual(player.time, 1.2, accuracy: 0.01)
        XCTAssertFalse(player.isWaiting)
    }

    private func until(_ what: String, _ seconds: Int, _ isTrue: () -> Bool) async throws {
        for _ in 0..<(seconds * 10) {
            if isTrue() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("waited \(seconds) s: \(what)")
    }
}
