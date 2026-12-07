import Foundation
import XCTest
@testable import MomentsCore

/// Reading a film's script and the edits the two people make before it is drawn.
final class FilmScriptTests: XCTestCase {
    /// The fictional example from the film studio's PACKAGE.md, plus a field this version does not know.
    private let sample = #"""
    {
      "format": "moments-film-script/1", "title": "雨城三日", "style": "flat", "bpm": 120, "seconds": 4.5,
      "people": {"A": "我", "B": "恋人"},
      "days": [{"day": 1, "date": "2026-04-03", "card": "到了"}],
      "mood": "rainy",
      "shots": [
        {"id": "s01", "part": "opening", "day": null, "seconds": 1, "draw": "伞被风掀翻", "subtitles": [], "sticker": null, "photos": ["p004"]},
        {"id": "s05", "part": "day", "day": 1, "seconds": 2, "draw": "码头自拍角度",
         "subtitles": [{"by": "A", "quote": "m1", "text": "五分钟就到"}], "sticker": {"place": "码头", "time": "11:20"}, "photos": ["p001"], "camera": "handheld"},
        {"id": "s06", "part": "day", "day": 1, "seconds": 1.5, "draw": "长队快进",
         "subtitles": [{"by": "B", "quote": "m1c1", "text": "你的五分钟从来不是五分钟。"}], "sticker": {"place": "老街面馆", "time": "12:40"}, "photos": ["p002"]}
      ]
    }
    """#

    func testTheScriptIsRead() throws {
        let script = try FilmScript(data: Data(sample.utf8))
        XCTAssertEqual(script.title, "雨城三日")
        XCTAssertEqual(script.shots.map(\.id), ["s01", "s05", "s06"])
        XCTAssertEqual(script.people["B"], "恋人")
        XCTAssertEqual(script.days.first?.card, "到了")
        let shot = script.shots[1]
        XCTAssertEqual(shot.day, 1)
        XCTAssertEqual(shot.stickerPlace, "码头")
        XCTAssertEqual(shot.subtitles.first?.quote, "m1")
        XCTAssertEqual(shot.photos, ["p001"])
        XCTAssertNil(script.shots[0].day)
    }

    func testAnotherFormatIsRefused() {
        XCTAssertThrowsError(try FilmScript(data: Data(#"{"format":"moments-film-script/9","shots":[]}"#.utf8))) { error in
            XCTAssertEqual(error as? FilmScript.Problem, .unknownFormat("moments-film-script/9"))
        }
        XCTAssertThrowsError(try FilmScript(data: Data("[]".utf8)))
    }

    func testATypedSubtitleIsKeptAsTypedAndIsNoLongerAQuote() throws {
        var script = try FilmScript(data: Data(sample.utf8))
        script.setSubtitle(shot: "s05", index: 0, text: " 说好的五分钟 ")
        XCTAssertEqual(script.shots[1].subtitles.first?.text, "说好的五分钟")
        XCTAssertNil(script.shots[1].subtitles.first?.quote)
        XCTAssertEqual(script.shots[1].subtitles.first?.by, "A")
        script.setSubtitle(shot: "s06", index: 0, text: "你的五分钟从来不是五分钟。")
        XCTAssertEqual(script.shots[2].subtitles.first?.quote, "m1c1", "unchanged text stays a quote")
    }

    func testDeletingAndMovingShotsRecomputeTheLength() throws {
        var script = try FilmScript(data: Data(sample.utf8))
        script.moveShots(from: [2], to: 0)
        XCTAssertEqual(script.shots.map(\.id), ["s06", "s01", "s05"])
        script.moveShots(from: [0], to: 3)
        XCTAssertEqual(script.shots.map(\.id), ["s01", "s05", "s06"])
        script.deleteShot("s01")
        let back = try FilmJSON.decode(script.data())
        XCTAssertEqual(back["seconds"]?.number, 3.5)
        XCTAssertEqual(back["shots"]?.array?.count, 2)
    }

    func testFieldsThisVersionDoesNotKnowAreKept() throws {
        var script = try FilmScript(data: Data(sample.utf8))
        script.setSubtitle(shot: "s05", index: 0, text: "改过")
        let back = try FilmJSON.decode(script.data())
        XCTAssertEqual(back["mood"]?.string, "rainy")
        XCTAssertEqual(back["bpm"], .number(120))
        XCTAssertEqual(back["shots"]?.array?.first(where: { $0["id"]?.string == "s05" })?["camera"]?.string, "handheld")
        XCTAssertTrue(String(decoding: try script.data(), as: UTF8.self).contains("\"bpm\" : 120"), "whole numbers stay whole")
    }

    func testShotLengthsLandOnTheBeat() {
        XCTAssertEqual(FilmScript.onBeat(1.26), 1.5)
        XCTAssertEqual(FilmScript.onBeat(0.1), 0.5)
        XCTAssertEqual(FilmScript.onBeat(2), 2)
    }
}
