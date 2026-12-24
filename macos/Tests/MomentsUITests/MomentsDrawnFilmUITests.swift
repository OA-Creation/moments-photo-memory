import XCTest

/// Films drawn with the person's own AI, on the stand-in maker and player:
/// nothing reaches an AI, a network or the Keychain.
final class MomentsDrawnFilmUITests: XCTestCase {
    private let timeout: TimeInterval = 30
    private var app = XCUIApplication()

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testAChapterBecomesAFilmAndOneSentenceChangesIt() {
        openFilm(scene: "fresh")
        tap("drawnFilm.start")
        XCTAssertTrue(exists("drawnFilm.part.s01"), "The first part did not come while the rest is drawn")
        XCTAssertTrue(exists("drawnFilm.save"), "The finished film cannot be saved")

        tap("drawnFilm.wish")
        app.typeText("rounder cat\r")
        tap("drawnFilm.undo")
        tap("drawnFilm.style.pixel")
        tap("drawnFilm.close")
        tap("drawnFilm.button")
        XCTAssertTrue(exists("drawnFilm.save"), "The film is gone after closing the sheet")
        app.terminate()
    }

    func testWithoutAnAIItLeadsToSettingsAndTheEarlierWayIsUnderMore() {
        openFilm(scene: "first")
        XCTAssertTrue(exists("drawnFilm.obstacle"))
        tap("drawnFilm.settings")
        XCTAssertTrue(exists("settings.page"), "Settings did not open")
        app.terminate()

        openFilm(scene: "done")
        tap("drawnFilm.close")
        tap("trips.more")
        XCTAssertTrue(exists("trips.more.relayFilm"), "The earlier way to make films is gone")
        app.terminate()
    }

    private func openFilm(scene: String) {
        app = XCUIApplication()
        app.launchArguments = ["-MomentsUITesting", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
                               "-MomentsDrawnFilm", "YES", "-MomentsDrawnFilmStandIn", scene]
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: timeout), "Moments is not the frontmost app")
        tap("sidebar.trips")
        tap("trips.card.journeyA")
        tap("drawnFilm.button")
    }

    private func exists(_ identifier: String) -> Bool {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch.waitForExistence(timeout: timeout)
    }

    private func tap(_ identifier: String) {
        XCTAssertTrue(exists(identifier), "\(identifier) never appeared")
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch.click()
    }
}
