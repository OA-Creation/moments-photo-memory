import Foundation
import XCTest
@testable import MomentsCore

/// "Change it" and "change back": the note a revise run carries, where each
/// shot sits in the film, and the versions a chapter keeps.
final class FilmRevisionTests: XCTestCase {
    private let script = #"""
    {"format": "moments-film-script/1", "title": "雨城三日", "style": "flat", "bpm": 120, "seconds": 4.5,
     "shots": [
       {"id": "s01", "part": "opening", "seconds": 1, "draw": "伞", "subtitles": [], "photos": []},
       {"id": "s05", "part": "day", "day": 1, "seconds": 2, "draw": "码头", "subtitles": [], "photos": []},
       {"id": "s06", "part": "day", "day": 1, "seconds": 1.5, "draw": "长队", "subtitles": [], "photos": []}
     ]}
    """#
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("film-revision-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testTheNoteIsTheSentenceThenThePickedShotsInFilmOrder() throws {
        let script = try FilmScript(data: Data(script.utf8))
        XCTAssertEqual(FilmRevision.note(wish: "  猫再胖一点。\n", shots: [], in: script), "猫再胖一点。")
        XCTAssertEqual(FilmRevision.note(wish: "猫再胖一点。", shots: ["s06", "s01"], in: script),
                       "猫再胖一点。\n\nOnly the shots: s01, s06")
        // A shot no longer in the script is not named.
        XCTAssertEqual(FilmRevision.note(wish: "猫", shots: ["s99"], in: script), "猫")
    }

    func testEachShotsStillIsTakenJustAfterItsCut() throws {
        let moments = FilmRevision.moments(try FilmScript(data: Data(script.utf8)))
        XCTAssertEqual(moments.map(\.id), ["s01", "s05", "s06"])
        XCTAssertEqual(moments.map(\.start), [0, 1, 3])
        XCTAssertEqual(moments.map(\.still), [0.4, 1.4, 3.4])
    }

    func testVersionsAreNumberedAndAnEarlierOneCanBeShown() throws {
        let folder = FilmFolder(root: root)
        var record = FilmChapterRecord(chapterID: "trip-1", title: "雨城三日", style: "flat")
        for index in 1...4 {
            let version = FilmChapterRecord.Version(id: "job\(index)", style: index == 4 ? "water" : "flat", madeAt: Date(timeIntervalSince1970: Double(index)))
            record = try folder.addVersion(version, files: ["film.mp4": Data([UInt8(index)]), "source.zip": Data([9])], to: record)
            if index == 2 { record.shown = "job1" }
        }
        // Only three are kept, but the numbers go on counting.
        XCTAssertEqual(record.versions.map(\.number), [4, 3, 2])
        // A new film is shown as it comes in.
        XCTAssertNil(record.shown)
        XCTAssertEqual(record.shownVersion?.id, "job4")
        record.shown = "job2"
        XCTAssertEqual(record.shownVersion?.number, 2)
        try folder.save(record)
        XCTAssertEqual(folder.record("trip-1")?.shownVersion?.id, "job2")
        XCTAssertEqual(try Data(contentsOf: folder.sourceURL("trip-1", version: "job2")), Data([9]))
        // A version no longer kept falls back to the newest.
        record.shown = "job1"
        XCTAssertEqual(record.shownVersion?.id, "job4")
    }

    func testARecordFromBeforeVersionNumbersStillReads() throws {
        let old = #"{"chapterID":"trip-1","title":"t","style":"flat","byPartner":false,"scriptReady":false,"photos":{},"versions":[{"id":"j1","style":"flat","madeAt":0}]}"#
        let record = try JSONDecoder().decode(FilmChapterRecord.self, from: Data(old.utf8))
        XCTAssertNil(record.shown)
        XCTAssertNil(record.versions.first?.number)
        XCTAssertEqual(record.shownVersion?.id, "j1")
    }
}
