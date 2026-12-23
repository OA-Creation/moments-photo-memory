import XCTest
@testable import MomentsCore

final class DrawnFilmScreenTests: XCTestCase {
    private let id = "chapter"

    @MainActor
    func testAFilmIsDrawnPartByPartAndThenCanBeChangedAndSaved() async throws {
        let maker = DrawnFilmStandIn()
        XCTAssertNil(DrawnFilmScreen(maker.status(for: id)), "no film yet: the page before Start drawing")

        maker.start(id)
        XCTAssertEqual(DrawnFilmScreen(maker.status(for: id))?.line, .thinking)
        maker.step(id)
        XCTAssertEqual(DrawnFilmScreen(maker.status(for: id))?.line, .thinking, "drawing, but no part has come yet")
        maker.step(id)
        var screen = try XCTUnwrap(DrawnFilmScreen(maker.status(for: id)))
        XCTAssertEqual(screen.line, .drawing(ready: 1))
        XCTAssertTrue(screen.canStop)
        XCTAssertFalse(screen.canSave)
        XCTAssertFalse(screen.canRevise)

        while maker.step(id) {}
        screen = try XCTUnwrap(DrawnFilmScreen(maker.status(for: id)))
        XCTAssertEqual(screen.line, .done)
        XCTAssertTrue(screen.canSave)
        XCTAssertTrue(screen.canRevise)
        XCTAssertFalse(screen.canUndo)
        XCTAssertFalse(screen.canStop)
    }

    @MainActor
    func testAChangeRedrawsOnlySomePartsAndCanBeTakenBack() async throws {
        let maker = DrawnFilmStandIn(.done)
        maker.revise(id, saying: "猫再胖一点")
        XCTAssertEqual(DrawnFilmScreen(maker.status(for: id))?.line, .redrawing(nil))
        maker.step(id)
        var screen = try XCTUnwrap(DrawnFilmScreen(maker.status(for: id)))
        XCTAssertEqual(screen.line, .redrawing(2))
        XCTAssertEqual(screen.redrawing, ["s02", "s04"])
        XCTAssertFalse(screen.canSave)
        maker.step(id)
        screen = try XCTUnwrap(DrawnFilmScreen(maker.status(for: id)))
        XCTAssertTrue(screen.canUndo)
        maker.undoRevision(id)
        XCTAssertEqual(DrawnFilmScreen(maker.status(for: id))?.canUndo, false)
    }

    @MainActor
    func testEveryStopCanGoOnAndOnlyTheAccountOnesPointToSettings() async throws {
        for reason in DrawnFilmStop.allCases {
            let maker = DrawnFilmStandIn(.stopped(reason))
            let screen = try XCTUnwrap(DrawnFilmScreen(maker.status(for: id)))
            XCTAssertEqual(screen.line, .stopped(reason))
            XCTAssertTrue(screen.canResume, "\(reason)")
            XCTAssertEqual(screen.offersSettings, [.badKey, .noAI, .blindModel, .outOfCredit].contains(reason), "\(reason)")
            XCTAssertFalse(screen.canSave, "half a film is not saved")
            maker.resume(id)
            XCTAssertEqual(DrawnFilmScreen(maker.status(for: id))?.line, .drawing(ready: 3), "the drawn parts stay")
        }
    }

    @MainActor
    func testAChangeThatStopsLeavesTheWholeFilmUsable() async throws {
        let maker = DrawnFilmStandIn(.revising)
        maker.halt(id, for: .offline)
        let screen = try XCTUnwrap(DrawnFilmScreen(maker.status(for: id)))
        XCTAssertTrue(screen.canSave)
        XCTAssertTrue(screen.canRevise)
        XCTAssertTrue(screen.canResume)
        maker.resume(id)
        XCTAssertEqual(DrawnFilmScreen(maker.status(for: id))?.line, .redrawing(2), "it goes on with the change")
    }

    @MainActor
    func testAPartThatCameOutBrokenIsDrawnAgainAlone() async throws {
        let maker = DrawnFilmStandIn(.broken)
        var screen = try XCTUnwrap(DrawnFilmScreen(maker.status(for: id)))
        XCTAssertEqual(screen.broken, ["s04"])
        XCTAssertTrue(screen.canSave, "the rest of the film plays and can be kept")
        maker.redraw(id, part: "s04")
        screen = try XCTUnwrap(DrawnFilmScreen(maker.status(for: id)))
        XCTAssertEqual(screen.redrawing, ["s04"])
        XCTAssertEqual(screen.broken, [], "it is being drawn, so it is not offered again")
        maker.step(id)
        XCTAssertEqual(DrawnFilmScreen(maker.status(for: id))?.broken, [])
    }

    @MainActor
    func testAFilmThatWasThereAlreadyTakesANewLookFirstThing() async {
        let maker = DrawnFilmStandIn(.done)
        maker.setStyle(id, to: "pixel")
        XCTAssertEqual(maker.status(for: id).style, "pixel")
        let other = DrawnFilmStandIn(.done)
        other.undoRevision(id)
        XCTAssertEqual(other.status(for: id).phase, .done)
    }

    @MainActor
    func testStoppingBeforeTheFirstPartGoesBackToTheStart() async {
        let maker = DrawnFilmStandIn(.thinking)
        maker.stop(id)
        XCTAssertNil(DrawnFilmScreen(maker.status(for: id)))
    }

    @MainActor
    func testTheSceneNamesTheAppIsStartedWith() async {
        XCTAssertEqual(DrawnFilmStandIn.Scene("first"), .first)
        XCTAssertEqual(DrawnFilmStandIn.Scene("stopped-offline"), .stopped(.offline))
        XCTAssertNil(DrawnFilmStandIn.Scene("stopped-"))
        XCTAssertNil(DrawnFilmStandIn.Scene("nonsense"))
    }
}
