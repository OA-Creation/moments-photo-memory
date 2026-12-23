import CoreGraphics
import MomentsCore
import SwiftUI
import XCTest
@testable import Moments

@MainActor
final class DrawnFilmPageTests: XCTestCase {
    private let id = "chapter"

    private func open(_ scene: DrawnFilmStandIn.Scene) -> (DrawnFilmPage, DrawnFilmStandIn, Player) {
        let maker = DrawnFilmStandIn(scene)
        let player = Player()
        let page = DrawnFilmPage(chapterID: id, maker: maker, screening: .init(player: player, picture: AnyView(EmptyView())))
        return (page, maker, player)
    }

    func testAChangeKeepsTheWordsUntilTheyCanBeSentThenPlaysFromTheRedrawnPart() {
        let (page, maker, player) = open(.drawing)
        page.wish = "猫再胖一点"
        page.sendWish()
        XCTAssertEqual(page.wish, "猫再胖一点", "words typed while it is drawn must not get lost")

        while maker.step(id) {}
        page.sendWish()
        XCTAssertEqual(page.wish, "")
        var before: DrawnFilmStatus = page.status
        while maker.step(id) {
            page.follow(from: before, to: page.status, reduceMotion: false)
            before = page.status
        }
        XCTAssertEqual(player.time, 3, accuracy: 0.001, "s02, the first redrawn part, starts at 3 seconds")
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(page.screen?.canUndo, true)
    }

    func testReducedMotionNeverStartsPlayingByItself() {
        let (page, _, player) = open(.done)
        page.appear(reduceMotion: true)
        XCTAssertFalse(player.isPlaying)
        page.togglePlaying()
        XCTAssertTrue(player.isPlaying)
    }

    func testComingBackGoesOnOnlyWithAFilmTheAbsenceStopped() {
        let (away, _, _) = open(.stopped(.interrupted))
        away.comeBack()
        XCTAssertEqual(away.status.phase, .drawing)
        let (stopped, _, _) = open(.stopped(.byPerson))
        stopped.comeBack()
        XCTAssertEqual(stopped.status.phase, .stopped(.byPerson), "what the person stopped stays stopped")
    }

    func testSavingSaysHowItWentAndLeavesNoFileBehind() async throws {
        let (page, _, player) = open(.done)
        var handed: URL?
        await page.save { (file: URL) in handed = file; return true }
        XCTAssertEqual(page.saving, .saved)
        let file: URL = try XCTUnwrap(handed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        await page.save { _ in nil }
        XCTAssertEqual(page.saving, .idle, "they closed the share menu")
        player.failsToSave = true
        await page.save { _ in true }
        XCTAssertEqual(page.saving, .failed)
    }

    func testAFilmThatIsNotFinishedIsNotSaved() async {
        let (page, _, _) = open(.drawing)
        await page.save { _ in XCTFail("half a film was handed out"); return true }
        XCTAssertEqual(page.saving, .idle)
    }

    private final class Player: DrawnFilmPlaying {
        var time: Double = 0
        var isPlaying = false
        var isWaiting = false
        var failsToSave = false
        func play() { isPlaying = true }
        func pause() { isPlaying = false }
        func seek(to time: Double) { self.time = time }
        func picture(part id: String, style: String, width: Int) async -> CGImage? { nil }
        func saveVideo(progress: @escaping @MainActor (Double) -> Void) async throws -> URL {
            if failsToSave { throw CocoaError(.fileWriteOutOfSpace) }
            let file: URL = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).mp4")
            try Data().write(to: file)
            return file
        }
    }
}
