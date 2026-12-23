import Foundation
import XCTest
@testable import MomentsCore

/// What the AI is told, and what is taken out of its own code before it goes back.
final class DrawnFilmBriefTests: XCTestCase {
    func testOnlyWithdrawnWordsAreBlottedOut() {
        let told = ["我们第一次一起看雪", "热可可", "晚安"]
        XCTAssertEqual(DrawnFilmBrief.blot("a('第一次一起看雪'); b('热可可'); c('晚安')", told: told, now: ["热可可"]), "a('…'); b('热可可'); c('…')")
        XCTAssertEqual(DrawnFilmBrief.blot("const A = 1;", told: told, now: told), "const A = 1;")
    }

    func testTheWayPhotosComeInChangesFromFilmToFilm() {
        var films: [DrawnFilmShelf.Making] = []
        for index in DrawnFilmBrief.photoWays.indices {
            var film = DrawnFilmShelf.Making(chapterID: "trip-\(index)", filmID: UUID(), startedAt: Date(timeIntervalSince1970: Double(index)), photoIDs: [:], model: "m")
            film.photoWay = DrawnFilmBrief.photoWay(after: films)
            films.append(film)
        }
        XCTAssertEqual(Set(films.compactMap(\.photoWay)).count, DrawnFilmBrief.photoWays.count)
        XCTAssertEqual(DrawnFilmBrief.photoWay(after: films), films[0].photoWay, "then from the first again")
        XCTAssertFalse(DrawnFilmBrief.rules(photoWay: 0).contains("{照片办法}"))
    }

    /// Given back as its own words, the film reads the same.
    func testAFilmGivenBackReadsAsItWas() throws {
        let folder = DrawnFilmFolder(url: FileManager.default.temporaryDirectory.appendingPathComponent("brief-\(UUID().uuidString)", isDirectory: true))
        defer { try? FileManager.default.removeItem(at: folder.url) }
        var film = DrawnFilm(title: "Snow \"at\" last")
        try folder.save(film)
        film = try folder.putCast("function cat() {}\n", in: film)
        film = try folder.append("cat();\n", title: "One", start: 0, end: 2.5, to: film)
        var reader = DrawnFilmReader()
        let parts = try reader.take(DrawnFilmBrief.film(film, in: folder)) + reader.finish()
        XCTAssertEqual(parts.count, 3)
        guard case .film(let title, _) = parts[0] else { return XCTFail("no title") }
        XCTAssertEqual(title, "Snow \"at\" last")
        XCTAssertEqual(parts[1], .cast("function cat() {}\n\n"), "a blank line more changes nothing")
        XCTAssertEqual(parts[2], .shot(title: "One", start: 0, end: 2.5, code: "cat();\n"))
    }
}
