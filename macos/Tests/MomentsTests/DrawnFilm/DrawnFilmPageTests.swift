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
        let page = DrawnFilmPage(chapterID: id, maker: maker, screening: .init(player: player, picture: AnyView(EmptyView())), opening: .zero)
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

    /// Asking may take as long as iCloud does, and the Mac asks again whenever its window comes back.
    func testAnOlderAnswerDoesNotReplaceANewerOne() async throws {
        var asked = 0
        var firstMayAnswer = false
        let source = DrawnFilmSource(title: "", isShared: false, photos: [DrawnFilmSource.Photo(id: "photo-1", dayKey: "2026-01-02")])
        let unused: @MainActor (String, AIEndpoint) -> DrawnFilmDrawing.Tools = { _, _ in fatalError("nothing is drawn") }
        let maker = DrawnFilmMaker(
            shelf: DrawnFilmShelf(library: FileManager.default.temporaryDirectory.appending(path: "page-\(UUID().uuidString)")),
            app: DrawnFilmMaker.App(endpoint: { .anthropic(apiKey: "test-key", model: "test-film-model") }, packet: { _ in
                asked += 1
                guard asked == 1 else { return DrawnFilmPacket.make(source) }
                while !firstMayAnswer { await Task.yield() }
                throw DrawnFilmObstacle(.picturesAway)
            }, tools: unused, ended: { _, _ in }, defaults: try XCTUnwrap(UserDefaults(suiteName: "DrawnFilmPageTests")))
        )
        let page = DrawnFilmPage(chapterID: id, maker: maker, screening: .init(player: Player(), picture: AnyView(EmptyView())), opening: .zero)
        let first = Task { await page.ask() }
        while asked == 0 { await Task.yield() }
        await page.ask()
        XCTAssertEqual(page.offer?.readiness, .ready)
        firstMayAnswer = true
        await first.value
        XCTAssertEqual(page.offer?.readiness, .ready)
    }

    func testPartsNamedOneByOneAreAllCountedAsChanged() {
        let (page, _, player) = open(.done)
        var film: DrawnFilmStatus = page.status
        for phase: DrawnFilmStatus.Phase in [.revising([]), .revising(["s04"]), .revising(["s04", "s02"]), .done] {
            let before: DrawnFilmStatus = film
            film.phase = phase
            page.follow(from: before, to: film, reduceMotion: false)
        }
        XCTAssertEqual(player.time, 3, accuracy: 0.001, "s02 was named last but comes first in the film")
    }

    func testItIsNotPlayingBeforeThereIsAPicture() {
        let (page, _, player) = open(.done)
        player.hasPicture = false
        player.play()
        XCTAssertTrue(page.isOpening)
        XCTAssertFalse(page.isPlaying)
        page.togglePlaying()
        XCTAssertTrue(player.isPlaying, "the button does nothing yet")
        player.pause()
        page.togglePlaying()
        XCTAssertTrue(player.isPlaying, "paused before the picture came, it can be started again")
        player.hasPicture = true
        XCTAssertFalse(page.isOpening)
        XCTAssertTrue(page.isPlaying)
    }

    func testReducedMotionNeverStartsPlayingByItself() {
        let (page, _, player) = open(.done)
        page.appear(reduceMotion: true)
        XCTAssertFalse(player.isPlaying)
        page.togglePlaying()
        XCTAssertTrue(player.isPlaying)
    }

    func testComingBackGoesOnOnlyWithAFilmTheAbsenceStopped() {
        let (away, maker, _) = open(.fresh)
        away.start()
        maker.step(id)
        maker.halt(id, for: .interrupted)
        away.comeBack()
        XCTAssertEqual(away.status.phase, .drawing)
        let (earlier, _, _) = open(.stopped(.interrupted))
        earlier.appear(reduceMotion: true)
        XCTAssertEqual(earlier.status.phase, .stopped(.interrupted), "after the app was closed it waits for the person")
        earlier.resume()
        XCTAssertEqual(earlier.status.phase, .drawing)
        let (stopped, _, _) = open(.stopped(.byPerson))
        stopped.comeBack()
        XCTAssertEqual(stopped.status.phase, .stopped(.byPerson), "what the person stopped stays stopped")
    }

    func testTheScreenStaysOnOnlyWhileItIsDrawnOrAVideoIsMade() async throws {
        for scene: DrawnFilmStandIn.Scene in [.stopped(.byPerson), .stopped(.interrupted), .done] {
            XCTAssertFalse(open(scene).0.needsScreen, "\(scene)")
        }
        let (page, maker, player) = open(.drawing)
        XCTAssertTrue(page.needsScreen)
        page.stop()
        XCTAssertFalse(page.needsScreen)
        page.resume()
        XCTAssertTrue(page.needsScreen)
        while maker.step(id) {}
        XCTAssertFalse(page.needsScreen, "a finished film needs nothing")

        page.appear(reduceMotion: true)
        player.holdsVideo = true
        let task: Task<Void, Never> = try XCTUnwrap(page.save(title: "A"))
        XCTAssertTrue(page.needsScreen)
        player.holdsVideo = false
        _ = try await handout(of: page)
        XCTAssertFalse(page.needsScreen, "the share menu can wait with the screen off")
        page.handedOut(true)
        await task.value
        XCTAssertFalse(page.needsScreen)
    }

    /// Saves, and answers the hand-out as the page on screen would.
    private func save(_ page: DrawnFilmPage, kept: Bool?) async throws -> URL {
        let task: Task<Void, Never> = try XCTUnwrap(page.save(title: "海边/三天:夏"))
        let file: URL = try await handout(of: page)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        page.handedOut(kept)
        await task.value
        return file
    }

    private func handout(of page: DrawnFilmPage) async throws -> URL {
        for _ in 0..<1_000 where page.handout == nil { await Task.yield() }
        return try XCTUnwrap(page.handout).url
    }

    func testSavingSaysHowItWentAndLeavesNoFileBehind() async throws {
        let (page, _, player) = open(.done)
        page.appear(reduceMotion: true)
        let file: URL = try await save(page, kept: true)
        XCTAssertEqual(page.saving, .saved)
        XCTAssertEqual(file.lastPathComponent, "海边-三天-夏.mp4")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path))

        _ = try await save(page, kept: nil)
        XCTAssertEqual(page.saving, .idle, "they closed the share menu")
        _ = try await save(page, kept: false)
        XCTAssertEqual(page.saving, .failed)
        player.failsToSave = true
        await page.save(title: "")?.value
        XCTAssertEqual(page.saving, .failed)
    }

    func testAVideoBeingSavedReachesThePageOpenedAgain() async throws {
        let (page, _, player) = open(.done)
        page.appear(reduceMotion: true)
        player.holdsVideo = true
        let task: Task<Void, Never> = try XCTUnwrap(page.save(title: "A"))
        page.leave()
        page.appear(reduceMotion: true)
        player.holdsVideo = false
        let file: URL = try await handout(of: page)
        page.leave()
        XCTAssertNil(page.handout)
        page.handedOut(true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "the page closed before anyone chose")
        page.appear(reduceMotion: true)
        _ = try await handout(of: page)
        page.handedOut(nil)
        await task.value
        XCTAssertEqual(page.saving, .idle, "offering it again must not leave the button stuck")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    /// Saves, closes the page, and lets the video get ready behind it.
    private func saveBehindAClosedPage(_ page: DrawnFilmPage, _ player: Player) async throws -> Task<Void, Never> {
        page.appear(reduceMotion: true)
        player.holdsVideo = true
        let task: Task<Void, Never> = try XCTUnwrap(page.save(title: "A"))
        for _ in 0..<1_000 where player.videos == 0 { await Task.yield() }
        page.leave()
        player.holdsVideo = false
        for _ in 0..<1_000 { await Task.yield() }
        XCTAssertNotNil(player.file)
        XCTAssertNil(page.handout, "nobody is there to take it")
        return task
    }

    func testAVideoReadyBehindAClosedPageIsOfferedAtTheNextOpening() async throws {
        let (page, _, player) = open(.done)
        let task: Task<Void, Never> = try await saveBehindAClosedPage(page, player)
        XCTAssertTrue(page.isSaving)
        page.appear(reduceMotion: true)
        let file: URL = try await handout(of: page)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        page.handedOut(true)
        await task.value
        XCTAssertEqual(page.saving, .saved)
    }

    func testAChangeDropsAVideoThatWaitedBehindAClosedPage() async throws {
        try? FileManager.default.removeItem(at: DrawnFilmPage.videoFolder)
        let (page, _, player) = open(.done)
        let task: Task<Void, Never> = try await saveBehindAClosedPage(page, player)
        page.setStyle("pixel")
        await task.value
        page.appear(reduceMotion: true)
        for _ in 0..<1_000 { await Task.yield() }
        XCTAssertNil(page.handout)
        XCTAssertEqual(page.saving, .idle)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: DrawnFilmPage.videoFolder.path), [], "no file stays behind")
    }

    func testAnotherLibraryDropsTheVideosOfTheOneBefore() async throws {
        try? FileManager.default.removeItem(at: DrawnFilmPage.videoFolder)
        for isWaiting in [true, false] {
            let desk = DrawnFilmDesk(isOn: { true })
            let player = Player()
            desk.maker = DrawnFilmStandIn(.done)
            desk.screening = { _ in .init(player: player, picture: AnyView(EmptyView())) }
            let page: DrawnFilmPage = try XCTUnwrap(desk.page(for: id))
            player.holdsVideo = !isWaiting
            let task: Task<Void, Never> = try XCTUnwrap(page.save(title: "A"))
            for _ in 0..<1_000 where player.videos == 0 { await Task.yield() }
            if isWaiting { for _ in 0..<1_000 { await Task.yield() } }
            desk.forgetPages()
            player.holdsVideo = false
            await task.value
            XCTAssertEqual(page.saving, .idle)
            if let file = player.file { XCTAssertFalse(FileManager.default.fileExists(atPath: file.path)) }
            let left: [String] = (try? FileManager.default.contentsOfDirectory(atPath: DrawnFilmPage.videoFolder.path)) ?? []
            XCTAssertEqual(left, [], "no file stays behind")
        }
    }

    func testClosingOneOfTwoWindowsStillOffersTheVideoInTheOther() async throws {
        let (page, _, _) = open(.done)
        page.appear(reduceMotion: true)
        page.appear(reduceMotion: true)
        page.leave()
        _ = try await save(page, kept: true)
        XCTAssertEqual(page.saving, .saved)
    }

    func testSavingShowsHowFarItIsAndCanBeStopped() async throws {
        let (page, _, player) = open(.done)
        page.appear(reduceMotion: true)
        player.holdsVideo = true
        let stopped: Task<Void, Never> = try XCTUnwrap(page.save(title: "A"))
        for _ in 0..<1_000 where player.videos == 0 { await Task.yield() }
        player.progress?(0.4)
        XCTAssertEqual(page.savedShare, 0.4)
        page.stopSaving()
        XCTAssertEqual(page.saving, .idle)
        XCTAssertNil(page.savedShare)
        player.holdsVideo = false
        await stopped.value
        XCTAssertNil(page.handout, "a video that was stopped is not offered")

        let again: Task<Void, Never> = try XCTUnwrap(page.save(title: "B"))
        _ = try await handout(of: page)
        XCTAssertNil(page.savedShare, "it is made and only waits for where it goes")
        page.handedOut(true)
        await again.value
        XCTAssertEqual(page.saving, .saved)
    }

    func testAChangeDropsTheVideoOfTheOldFilm() async throws {
        let (page, _, player) = open(.done)
        page.appear(reduceMotion: true)
        player.holdsVideo = true
        let old: Task<Void, Never> = try XCTUnwrap(page.save(title: "A"))
        for _ in 0..<1_000 where player.videos == 0 { await Task.yield() }
        page.setStyle("pixel")
        XCTAssertEqual(page.saving, .idle)
        let new: Task<Void, Never> = try XCTUnwrap(page.save(title: "B"))
        XCTAssertEqual(player.videos, 1, "the second waits for the first to end")
        player.holdsVideo = false
        await old.value
        let file: URL = try await handout(of: page)
        XCTAssertEqual(file.lastPathComponent, "B.mp4")
        page.handedOut(true)
        await new.value
        XCTAssertEqual(page.saving, .saved)
        page.redraw("s02")
        XCTAssertEqual(page.saving, .idle, "the new film was not saved yet")
    }

    func testAChangeThatEndedBehindAClosedPageIsNotJumpedToLater() {
        let (page, maker, player) = open(.revising)
        page.appear(reduceMotion: true)
        page.leave()
        while maker.step(id) {}
        page.appear(reduceMotion: true)
        let before: DrawnFilmStatus = page.status
        page.setStyle("pixel")
        page.follow(from: before, to: page.status, reduceMotion: false)
        XCTAssertEqual(player.time, 0)
        XCTAssertFalse(player.isPlaying)
    }

    func testAFilmThatIsNotFinishedIsNotSaved() {
        let (page, _, _) = open(.drawing)
        XCTAssertNil(page.save(title: "A"))
        XCTAssertEqual(page.saving, .idle)
    }

    private final class Player: DrawnFilmPlaying {
        var time: Double = 0
        var isPlaying = false
        var isWaiting = false
        var hasPicture = true
        var failsToSave = false
        /// Keeps the video from getting ready.
        var holdsVideo = false
        var videos = 0
        var progress: (@MainActor (Double) -> Void)?
        var file: URL?
        func play() { isPlaying = true }
        func pause() { isPlaying = false }
        func seek(to time: Double) { self.time = time }
        func picture(part id: String, style: String, width: Int) async -> CGImage? { nil }
        func saveVideo(progress: @escaping @MainActor (Double) -> Void) async throws -> URL {
            videos += 1
            self.progress = progress
            while holdsVideo { await Task.yield() }
            if failsToSave { throw CocoaError(.fileWriteOutOfSpace) }
            let file: URL = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).mp4")
            try Data().write(to: file)
            self.file = file
            return file
        }
    }
}
