import XCTest
@testable import MomentsCore

final class SlideshowSongTests: XCTestCase {
    private func song(_ id: String, title: String = "Song", at seconds: TimeInterval = 0) -> SlideshowSong {
        SlideshowSong(id: id, title: title, fileName: "\(id).m4a", duration: 60, sha256: id, addedAt: Date(timeIntervalSince1970: seconds))
    }

    func testTitleComesFromMetadataThenFileName() {
        XCTAssertEqual(SlideshowSong.title(metadata: "  Evening\n Breeze ", originalFileName: "01.mp3"), "Evening Breeze")
        XCTAssertEqual(SlideshowSong.title(metadata: " ", originalFileName: "海边 的下午.mp3"), "海边 的下午")
        XCTAssertEqual(SlideshowSong.title(metadata: nil, originalFileName: "a.b.m4a"), "a.b")
    }

    func testRenameTrimsCutsAndRefusesEmptyNames() {
        XCTAssertEqual(song("a").renamed(to: " 晚风 ")?.title, "晚风")
        XCTAssertNil(song("a").renamed(to: " \n "))
        XCTAssertEqual(song("a").renamed(to: String(repeating: "x", count: 200))?.title.count, SlideshowSong.longestTitle)
        XCTAssertEqual(song("a").renamed(to: "b")?.id, "a")
    }

    func testMenuOrderIsOldestFirst() {
        let ordered = SlideshowSong.inMenuOrder([song("c", at: 2), song("b", at: 1), song("a", at: 2)])
        XCTAssertEqual(ordered.map(\.id), ["b", "a", "c"])
    }

    func testPickSurvivesBeingStored() {
        for pick in [SlideshowPick.track(.gentleRain), .song(id: "x:1")] {
            XCTAssertEqual(SlideshowPick(stored: pick.stored), pick)
        }
        for broken in ["", "track:unknown", "song:", "lightPiano"] {
            XCTAssertNil(SlideshowPick(stored: broken), broken)
        }
    }

    func testStartingFallsBackToTheDefaultTrack() {
        let songs = [song("a")]
        func start(_ stored: String?) -> SlideshowPick { .starting(stored: stored, songs: songs, defaultTrack: .gentleRain) }
        XCTAssertEqual(start("song:a"), .song(id: "a"))
        XCTAssertEqual(start("track:lightPiano"), .track(.lightPiano))
        for stored in [nil, "song:removed", "track:none", "???"] {
            XCTAssertEqual(start(stored), .track(.gentleRain))
        }
    }
}
