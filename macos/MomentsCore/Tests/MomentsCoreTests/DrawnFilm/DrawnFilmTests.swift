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
            ("line break in an id", { $0.segments[0].id = "s01\n" }),
            ("line break in a photo", { $0.photos = ["p1\n"] }),
            ("same id twice", { $0.segments[1].id = "s01" }),
            ("too long", { $0.segments[2].end = 22 }),
            ("not a number", { $0.segments[0].end = .nan }),
            ("a gap", { $0.segments[1].start = 3.5 }),
            ("backwards", { $0.segments[2].end = 5 }),
            ("ready without code", { $0.segments[0].state = .ready }),
            ("a version no other can follow", { film in
                film.segments[0].state = .ready
                film.segments[0].rev = .max
                film.segments[0].sha256 = "0"
            }),
            ("a cast like that", { $0.cast = DrawnFilm.Code(rev: .max, sha256: "0") }),
            ("photo by path", { $0.photos = ["IMG_1.jpg"] }),
        ]
        XCTAssertNil(fault { try film().check() })
        for (name, change) in changes {
            var film = film()
            change(&film)
            XCTAssertEqual(fault { try film.check() }, .badManifest, name)
        }
        XCTAssertNil(fault { try film(60).check() })
        var short = film(1)
        short.segments[0].end = 1.8
        short.segments.append(DrawnFilm.Segment(id: "s02", title: "", start: 1.8, end: 2.3))
        XCTAssertNil(fault { try short.check() })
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

    func testTheFlagIsOnUntilTurnedOff() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "drawn-film-\(UUID().uuidString)"))
        XCTAssertTrue(DrawnFilmFlag.isEnabled(in: defaults))
        defaults.set(false, forKey: DrawnFilmFlag.defaultsKey)
        XCTAssertFalse(DrawnFilmFlag.isEnabled(in: defaults))
        // As a launch argument writes it.
        defaults.set("NO", forKey: DrawnFilmFlag.defaultsKey)
        XCTAssertFalse(DrawnFilmFlag.isEnabled(in: defaults))
        defaults.set(true, forKey: DrawnFilmFlag.defaultsKey)
        XCTAssertTrue(DrawnFilmFlag.isEnabled(in: defaults))
    }
}
