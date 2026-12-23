import Foundation
import XCTest
@testable import MomentsCore

final class DrawnFilmTests: XCTestCase {
    private func film(_ count: Int = 3) -> DrawnFilm {
        let segments: [DrawnFilm.Segment] = (0..<count).map { index in
            DrawnFilm.Segment(id: String(format: "s%02d", index + 1), title: "Shot", start: Double(index) * 3, end: Double(index + 1) * 3)
        }
        return DrawnFilm(title: "Three days", photos: ["p1", "p2"], segments: segments)
    }

    private func fault(_ body: () throws -> Void) -> DrawnFilmFault.Code? {
        do { try body(); return nil } catch { return (error as? DrawnFilmFault)?.code }
    }

    func testWhatCannotBeReadIsRefusedByName() {
        XCTAssertEqual(fault { _ = try DrawnFilm.read(Data("{\"format\":1".utf8)) }, .badManifest)
        XCTAssertEqual(fault { _ = try DrawnFilm.read(Data("{\"format\":2,\"kit\":1,\"new\":true}".utf8)) }, .tooNew)
        XCTAssertEqual(fault { _ = try DrawnFilm.read(Data("{\"format\":1,\"kit\":2}".utf8)) }, .tooNew)
        XCTAssertEqual(fault { _ = try DrawnFilm.read(Data(count: DrawnFilmLimits.manifestBytes + 1)) }, .badManifest)
    }

    func testTheLimitsHold() {
        let changes: [(String, (inout DrawnFilm) -> Void)] = [
            ("path in an id", { $0.segments[0].id = "../s1" }),
            ("same id twice", { $0.segments[1].id = "s01" }),
            ("too long", { $0.segments[2].end = 22 }),
            ("not a number", { $0.segments[0].end = .nan }),
            ("a gap", { $0.segments[1].start = 3.5 }),
            ("backwards", { $0.segments[2].end = 5 }),
            ("ready without code", { $0.segments[0].state = .ready }),
            ("photo by path", { $0.photos = ["IMG_1.jpg"] }),
        ]
        XCTAssertNil(fault { try film().check() })
        for (name, change) in changes {
            var film = film()
            change(&film)
            XCTAssertEqual(fault { try film.check() }, .badManifest, name)
        }
        XCTAssertNil(fault { try film(60).check() })
        XCTAssertEqual(fault { try film(61).check() }, .badManifest)
    }

    func testTheTimelineGrowsAndSkipsWhatCannotBeDrawn() {
        var film = film(4)
        for index in [0, 1, 3] { film.segments[index].state = .ready }
        let growing = DrawnFilmTimeline(film)
        XCTAssertEqual(growing.spans.map(\.segment.id), ["s01", "s02"])
        XCTAssertTrue(growing.isGrowing)
        XCTAssertEqual(growing.span(at: 3)?.segment.id, "s02")
        XCTAssertEqual(growing.span(at: 99)?.segment.id, "s02")
        XCTAssertEqual(growing.span(at: -1)?.segment.id, "s01")

        film.segments[2].state = .ready
        film.state = .done
        let whole = DrawnFilmTimeline(film, leavingOut: ["s02"])
        XCTAssertFalse(whole.isGrowing)
        XCTAssertEqual(whole.spans.map(\.start), [0, 3, 6])
        XCTAssertEqual(whole.seconds, 9)
        // The code still gets the film's own seconds.
        XCTAssertEqual(whole.span(at: 4)?.filmTime(at: 4), 7)
        XCTAssertEqual(whole.span(at: 99)?.filmTime(at: 99), 12)
    }

    private let answer = """
    Here is the film:
    ```
    //# film {"title":"Snow","story":"A scarf turns into a cable car"}
    //# cast
    const RED = '#d13f34';
    // # not a dividing line
    //# shot {"name":"Scarf","start":0,"end":3.2,"in":"a","out":"b"}
    sky('#fff');
    //# shot {"name":"Car","start":3.2,"end":6}
    circ(t, u, 3, RED);
    ```
    """

    func testAnAnswerIsTakenApartWhereverItIsCut() throws {
        let expected: [DrawnFilmReader.Part] = [
            .film(title: "Snow", story: "A scarf turns into a cable car"),
            .cast("const RED = '#d13f34';\n// # not a dividing line\n"),
            .shot(title: "Scarf", start: 0, end: 3.2, code: "sky('#fff');\n"),
            .shot(title: "Car", start: 3.2, end: 6, code: "circ(t, u, 3, RED);\n"),
        ]
        for size in [1, 2, 7, 50, 10_000] {
            var reader = DrawnFilmReader()
            var parts: [DrawnFilmReader.Part] = []
            var rest = Substring(answer)
            while !rest.isEmpty {
                parts += try reader.take(String(rest.prefix(size)))
                rest = rest.dropFirst(size)
            }
            // The first shot can already be played, the last is not known to be whole.
            XCTAssertEqual(parts.count, 3)
            XCTAssertEqual(parts + (try reader.finish()), expected, "pieces of \(size)")
        }
    }

    func testDraftsInTheThinkingAreNotTheFilmAndAnAnswerMayBeginAtAShot() throws {
        let shot = "//# shot {\"name\":\"Car\",\"start\":3,\"end\":6}\nsky('#fff');"
        for thinking in ["", "<think>\n//# cast\ndraft\n//# shot {broken\n</think>\n", "<think>short</think>"] {
            var reader = DrawnFilmReader()
            let parts: [DrawnFilmReader.Part] = try reader.take(thinking + shot) + reader.finish()
            XCTAssertEqual(parts, [.shot(title: "Car", start: 3, end: 6, code: "sky('#fff');\n")])
        }
    }

    func testAnAnswerThatIsNotAFilmIsRefused() {
        for line in ["//# shot {\"name\":\"x\",\"start\":0}", "//# shot {broken", "//# scene {}"] {
            XCTAssertEqual(fault { var reader = DrawnFilmReader(); _ = try reader.take(line + "\nx();\n"); _ = try reader.finish() }, .badManifest, line)
        }
        XCTAssertEqual(fault { var reader = DrawnFilmReader(); _ = try reader.take(String(repeating: "x", count: DrawnFilmLimits.filmBytes + 1)) }, .tooHeavy)
    }

    func testTheFlagIsOffUntilTurnedOn() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "drawn-film-\(UUID().uuidString)"))
        XCTAssertFalse(DrawnFilmFlag.isEnabled(in: defaults))
        defaults.set(true, forKey: DrawnFilmFlag.defaultsKey)
        XCTAssertTrue(DrawnFilmFlag.isEnabled(in: defaults))
    }
}
