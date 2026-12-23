import Foundation
import XCTest
@testable import MomentsCore

final class DrawnFilmFolderTests: XCTestCase {
    private var folder: DrawnFilmFolder!

    override func setUp() {
        folder = DrawnFilmFolder(url: FileManager.default.temporaryDirectory.appendingPathComponent("drawn-film-\(UUID().uuidString)"))
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder.url) }

    private func fault(_ body: () throws -> Void) -> DrawnFilmFault.Code? {
        do { try body(); return nil } catch { return (error as? DrawnFilmFault)?.code }
    }

    private func drawn(_ codes: [String]) throws -> DrawnFilm {
        var film = try folder.putCast("const RED = 1", in: DrawnFilm(title: "Three days"))
        for code in codes {
            let start = film.segments.last?.end ?? 0
            film = try folder.append(code, title: "Shot", start: start, end: start + 3, to: film)
        }
        return film
    }

    func testAnInterruptedFilmGoesOnWhereItStopped() throws {
        var film = try drawn(["one"])
        // Written, but the power went before the list named it.
        try Data("half".utf8).write(to: folder.url.appendingPathComponent("seg-s02-r1.js"))

        let opened = try folder.open()
        XCTAssertEqual(opened.film, film)
        XCTAssertEqual(opened.faults, [])
        film = try folder.append("two", title: "Shot", start: 3, end: 6, to: opened.film)
        XCTAssertEqual(film.segments.map(\.id), ["s01", "s02"])
        XCTAssertEqual(try folder.code(of: film.segments[1]), "two")
        XCTAssertEqual(try folder.castCode(of: film), "const RED = 1")
        film.state = .done
        try folder.save(film)
        XCTAssertEqual(try folder.open().film, film)
    }

    func testOnlyTheLostOrChangedSegmentIsDrawnAgain() throws {
        _ = try drawn(["one", "two", "three"])
        try FileManager.default.removeItem(at: folder.url.appendingPathComponent("seg-s01-r1.js"))
        try Data("other".utf8).write(to: folder.url.appendingPathComponent("seg-s03-r1.js"))

        let opened = try folder.open()
        XCTAssertEqual(opened.faults.map(\.code), [.missing, .damaged])
        XCTAssertEqual(opened.faults.map(\.segment), ["s01", "s03"])
        XCTAssertEqual(opened.film.segments.map(\.state), [.planned, .ready, .planned])
        XCTAssertEqual(try folder.put("one again", segment: "s01", in: opened.film).segments.map(\.state), [.ready, .ready, .planned])
    }

    func testAChangeCanBeTakenBackAndTakenAgain() throws {
        var film = try folder.put("two", segment: "s01", in: drawn(["one"]))
        film = try folder.restore(rev: 1, segment: "s01", in: film)
        XCTAssertEqual(try folder.code(of: film.segments[0]), "one")
        film = try folder.put("three", segment: "s01", in: film)
        XCTAssertEqual(film.segments[0].rev, 3)
        // The one before stays, the oldest goes.
        XCTAssertEqual(fault { _ = try folder.restore(rev: 1, segment: "s01", in: film) }, .missing)
        XCTAssertEqual(try folder.restore(rev: 2, segment: "s01", in: film).segments[0].rev, 2)
    }

    func testALinkIsNotFollowedOutOfTheFolder() throws {
        let film = try drawn(["inside"])
        let file = folder.url.appendingPathComponent("seg-s01-r1.js")
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("outside-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: outside) }
        try Data("inside".utf8).write(to: outside)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: outside)
        XCTAssertEqual(fault { _ = try folder.code(of: film.segments[0]) }, .missing)
    }

    func testWhatCannotBeKeptIsRefusedAndChangesNothing() throws {
        XCTAssertEqual(fault { _ = try folder.open() }, .missing)
        let film = try drawn(["one"])
        XCTAssertEqual(fault { _ = try folder.append("two", title: "", start: 4, end: 6, to: film) }, .badManifest)
        XCTAssertEqual(fault { _ = try folder.append("", title: "", start: 3, end: 6, to: film) }, .badCode)
        let long = String(repeating: "x", count: DrawnFilmLimits.segmentBytes + 1)
        XCTAssertEqual(fault { _ = try folder.put(long, segment: "s01", in: film) }, .tooHeavy)
        XCTAssertEqual(try folder.open().film, film)
    }
}
