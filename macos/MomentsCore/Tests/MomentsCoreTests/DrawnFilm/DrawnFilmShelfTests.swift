import Foundation
import XCTest
@testable import MomentsCore

final class DrawnFilmShelfTests: XCTestCase {
    private var library: URL!
    private var shelf: DrawnFilmShelf!

    override func setUpWithError() throws {
        library = FileManager.default.temporaryDirectory.appendingPathComponent("drawn-films-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        shelf = DrawnFilmShelf(library: library)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: library) }

    @discardableResult
    private func film(_ chapter: String = "trip.a", started: Double, finished: Double? = nil) throws -> DrawnFilmShelf.Making {
        let making = DrawnFilmShelf.Making(
            chapterID: chapter, filmID: UUID(), startedAt: Date(timeIntervalSince1970: started),
            finishedAt: finished.map { Date(timeIntervalSince1970: $0) }, photoIDs: ["p1": "photo-1"], model: "test-film-model", usage: AIUsage(input: 5, output: 7)
        )
        try shelf.save(making)
        try write("film.json", "{}", in: making)
        try write("seg-s01-r1.js", "sky('#ffffff');", in: making)
        return making
    }

    private func write(_ name: String, _ text: String, in making: DrawnFilmShelf.Making) throws {
        try Data(text.utf8).write(to: shelf.folder(chapterID: making.chapterID, filmID: making.filmID).appendingPathComponent(name))
    }

    func testANewFilmTakesTheOldOnesPlaceOnlyOnceItIsWhole() throws {
        let old = try film(started: 100, finished: 200)
        try film("trip_a", started: 900, finished: 950)
        var new = try film(started: 300)
        XCTAssertEqual(shelf.shown(for: "trip.a"), old)
        XCTAssertEqual(shelf.unfinished(for: "trip.a"), new)
        new.finishedAt = Date(timeIntervalSince1970: 400)
        try shelf.save(new)
        XCTAssertEqual(shelf.shown(for: "trip.a"), new)
        XCTAssertNil(shelf.unfinished(for: "trip.a"))
        XCTAssertNil(shelf.shown(for: "trip.none"))
    }

    func testTidyKeepsTheFilmBeforeAndTheOneBeingDrawn() throws {
        try film(started: 1, finished: 2)
        try film(started: 3)
        let before = try film(started: 5, finished: 6), shown = try film(started: 7, finished: 8), drawing = try film(started: 9)
        shelf.tidy("trip.a")
        XCTAssertEqual(shelf.films(of: "trip.a"), [drawing, shown, before])
    }

    /// What an older app wrote opens; what a newer one wrote, or what is
    /// broken, is not shown and not touched.
    func testOlderFilesOpenAndNewerOrBrokenOnesAreLeftAlone() throws {
        let id = UUID()
        let folder = shelf.folder(chapterID: "trip.a", filmID: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("making.json")
        let first = #"{"format":1,"chapterID":"trip.a","filmID":"\#(id.uuidString)","startedAt":1000,"photoIDs":{"p1":"x"},"model":"m","usage":{"input":1,"output":2}}"#
        try Data(first.utf8).write(to: file)
        XCTAssertEqual(shelf.shown(for: "trip.a")?.photoIDs, ["p1": "x"])
        for text in [first.replacingOccurrences(of: #""format":1"#, with: #""format":2"#), "{"] {
            try Data(text.utf8).write(to: file)
            XCTAssertNil(shelf.shown(for: "trip.a"))
            shelf.tidy("trip.a")
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), text)
        }
    }

    func testACopyHasEachFilmWholeAndNeverWritesOverOne() throws {
        let kept = try film(started: 1, finished: 2), changed = try film(started: 3, finished: 4)
        try write("picture.jpg", "not a film's file", in: kept)
        let copy = library.appendingPathComponent("copy", isDirectory: true)
        try DrawnFilmShelf.copyFilms(from: shelf.root, to: copy)
        XCTAssertGreaterThan(DrawnFilmShelf.size(of: shelf.root), 0)
        XCTAssertEqual(DrawnFilmShelf.size(of: copy), DrawnFilmShelf.size(of: shelf.root))

        shelf.remove(kept)
        try write("seg-s01-r2.js", "sky('#000000');", in: changed)
        try write("film.json", "{\"newer\":1}", in: changed)
        try DrawnFilmShelf.copyFilms(from: copy, to: shelf.root)
        XCTAssertEqual(shelf.films(of: "trip.a"), [changed, kept])
        func names(_ film: DrawnFilmShelf.Making) throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: shelf.folder(chapterID: "trip.a", filmID: film.filmID).path).sorted()
        }
        XCTAssertEqual(try names(kept), ["film.json", "making.json", "seg-s01-r1.js"])
        XCTAssertEqual(try names(changed), ["film.json", "making.json", "seg-s01-r1.js", "seg-s01-r2.js"])
        let list = shelf.folder(chapterID: "trip.a", filmID: changed.filmID).appendingPathComponent("film.json")
        XCTAssertEqual(try String(contentsOf: list, encoding: .utf8), "{\"newer\":1}")
    }

    func testDeletingAChapterAlsoRemovesWhatCannotBeRead() throws {
        func put(_ text: String, _ name: String = UUID().uuidString, in chapter: String) throws -> URL {
            let folder = shelf.folder(chapterID: chapter, filmID: UUID()).deletingLastPathComponent().appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: folder.appendingPathComponent("making.json"))
            return folder
        }
        try film("trip-b", started: 1, finished: 2)
        let newer = try put(#"{"format":2,"chapterID":"trip-b"}"#, in: "trip-b")
        let broken = try put("{", in: "trip-b"), half = try put("{", ".incoming-1", in: "trip-b")
        shelf.removeAll(of: "trip-b")
        for folder in [newer, broken, half] { XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path)) }
        XCTAssertEqual(shelf.films(of: "trip-b"), [])

        // "trip.a" and "trip_a" share a folder: whose the broken one is cannot be told.
        try film("trip.a", started: 1)
        let other = try film("trip_a", started: 2), unknown = try put("{", in: "trip.a")
        shelf.removeAll(of: "trip.a")
        XCTAssertEqual(shelf.films(of: "trip.a"), [])
        XCTAssertEqual(shelf.films(of: "trip_a"), [other])
        XCTAssertTrue(FileManager.default.fileExists(atPath: unknown.path))
    }

    private func sweep(_ present: Set<String>, day: Double) -> [String] {
        shelf.removeFilms(ofChaptersNotIn: present, goneFor: 30 * 86_400, now: Date(timeIntervalSince1970: day * 86_400))
    }

    func testFilmsGoOnlyOnceTheirChapterHasBeenGoneLongEnough() throws {
        XCTAssertEqual(sweep(["trip.a"], day: 1), [], "a library without films")
        let staying = try film("trip.a", started: 1, finished: 2), gone = try film("trip.b", started: 1, finished: 2)
        for day in 40...69 { XCTAssertEqual(sweep(["trip.a"], day: Double(day)), []) }
        XCTAssertEqual(sweep([], day: 70), [], "a library that is not there yet says nothing")
        XCTAssertEqual(sweep(["trip.a", "trip.b"], day: 70), [], "it was undone")
        for day in 71...100 { XCTAssertEqual(sweep(["trip.a"], day: Double(day)), [], "counted from the second time") }
        XCTAssertEqual(shelf.films(of: "trip.b"), [gone])
        XCTAssertEqual(sweep(["trip.a"], day: 101), ["trip.b"])
        XCTAssertEqual(shelf.films(of: "trip.b"), [])
        XCTAssertEqual(shelf.films(of: "trip.a"), [staying])
        XCTAssertEqual(sweep(["trip.a"], day: 200), [])
    }

    /// Nobody looked in between: the chapter may have been there all the time.
    func testALongTimeWithoutLookingCountsForLittle() throws {
        let gone = try film("trip.b", started: 1, finished: 2)
        for day in [0.0, 60, 120, 180] { XCTAssertEqual(sweep(["trip.a"], day: day), []) }
        XCTAssertEqual(shelf.films(of: "trip.b"), [gone])
        for day in 1...6 { XCTAssertEqual(sweep(["trip.a"], day: 180 + Double(day) * 7), []) }
        XCTAssertEqual(sweep(["trip.a"], day: 400), ["trip.b"], "but ten looks are enough")
    }

    func testAClockThatWasAheadOrALostListRemovesNothing() throws {
        let gone = try film("trip.b", started: 1, finished: 2)
        XCTAssertEqual(sweep(["trip.a"], day: 9_000), [])
        for day in 1...29 { XCTAssertEqual(sweep(["trip.a"], day: Double(day)), []) }
        try Data("broken".utf8).write(to: shelf.root.appendingPathComponent(".missed.json"))
        for day in 30...59 { XCTAssertEqual(sweep(["trip.a"], day: Double(day)), []) }
        XCTAssertEqual(shelf.films(of: "trip.b"), [gone])
        XCTAssertEqual(sweep(["trip.a"], day: 60), ["trip.b"])
    }

    func testOneFilmThatCannotBeCopiedDoesNotKeepTheOthers() throws {
        let films = try [film(started: 1), film(started: 2), film(started: 3)].sorted { $0.filmID.uuidString < $1.filmID.uuidString }
        let copy = library.appendingPathComponent("copy", isDirectory: true)
        // A file stands where the first chapter's films would go.
        try film("a-first", started: 1)
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        try Data().write(to: copy.appendingPathComponent("a-first"))
        XCTAssertThrowsError(try DrawnFilmShelf.copyFilms(from: shelf.root, to: copy))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: copy.appendingPathComponent("trip_a").path).sorted(), films.map(\.filmID.uuidString))
    }

    func testAFilmWithoutItsListIsNotCopied() throws {
        let making = try film(started: 1)
        let list = shelf.folder(chapterID: "trip.a", filmID: making.filmID).appendingPathComponent("film.json")
        try FileManager.default.removeItem(at: list)
        let copy = library.appendingPathComponent("copy", isDirectory: true)
        try DrawnFilmShelf.copyFilms(from: shelf.root, to: copy)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: copy.appendingPathComponent("trip_a").path), [])
    }

    func testCopyingFromALibraryWithoutFilmsDoesNothing() throws {
        let copy = library.appendingPathComponent("copy", isDirectory: true)
        try DrawnFilmShelf.copyFilms(from: shelf.root, to: copy)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
    }

    func testACopyToChangeLeavesTheFilmAlone() throws {
        var making = DrawnFilmShelf.Making(chapterID: "trip.a", filmID: UUID(), startedAt: Date(timeIntervalSince1970: 1), photoIDs: ["p1": "photo-1"], model: "m")
        making.finishedAt = Date(timeIntervalSince1970: 2)
        making.photoWay = 3
        try shelf.save(making)
        let folder = DrawnFilmFolder(url: shelf.folder(chapterID: "trip.a", filmID: making.filmID))
        var film = DrawnFilm(id: making.filmID, title: "Snow")
        try folder.save(film)
        film = try folder.append("snow();", title: "One", start: 0, end: 3, to: film)

        let copy = try shelf.copy(making, saying: "make the cat rounder", now: Date(timeIntervalSince1970: 9))
        XCTAssertEqual([copy.revises, copy.finishedAt == nil ? making.filmID : nil], [making.filmID, making.filmID])
        XCTAssertEqual([copy.saying, copy.photoWay.map(String.init)], ["make the cat rounder", "3"])
        XCTAssertEqual(shelf.shown(for: "trip.a"), making)
        XCTAssertEqual(Set(shelf.all().map(\.filmID)), [making.filmID, copy.filmID])
        let new = DrawnFilmFolder(url: shelf.folder(chapterID: "trip.a", filmID: copy.filmID))
        let opened = try new.open()
        XCTAssertEqual(opened.film.id, copy.filmID)
        XCTAssertEqual(opened.faults, [])
        _ = try new.put("rain();", segment: opened.film.segments[0].id, in: opened.film)
        XCTAssertEqual(try folder.code(of: folder.open().film.segments[0]), "snow();")
    }
}
