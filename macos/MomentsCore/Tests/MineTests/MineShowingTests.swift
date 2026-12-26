import MinePublisher
import MineStore
import XCTest

final class MineShowingTests: MineCase {
    // MARK: Showing

    func testSharingShowsWhatThePageShowed() {
        found("p")
        XCTAssertEqual(friend, [])
        does(mine.sharing("x", with: "f"))
        XCTAssertEqual(friend, ["x", "p"])
    }

    func testAPhotoFiledByTheMachineInASharedChapterWaitsForAHand() throws {
        does(mine.sharing("x", with: "f"))
        found("p")
        XCTAssertEqual(friend, ["x"])
        XCTAssertEqual(mine.offered(in: "x"), ["p"])
        does(try XCTUnwrap(mine.showing("p")))
        XCTAssertEqual(friend, ["x", "p"])
        XCTAssertEqual(mine.offered(in: "x"), [])
        does(.add(Chapter(id: "y")), .found(Photo(id: "q"), chapter: "y"), mine.filing("q", into: "x"))
        XCTAssertEqual(friend, ["x", "p", "q"], "Filing by hand shows it without asking")
    }

    func testAGrantDoesNotOpenPhotosItsPageNeverShowed() {
        found("p")
        let macPage = mine.sharing("x", with: "f")
        found("q")
        does(macPage, on: "mac")
        XCTAssertEqual(friend, ["x", "p"])
        XCTAssertEqual(mine.offered(in: "x"), ["q"])
    }

    func testAGrantOpensWhatItsOwnDeviceHadNotSentYet() {
        var page = mine
        page.replay(Act(device: "mac", number: 1, kind: .found(Photo(id: "p"), chapter: "x")), state: 0)
        let share = page.sharing("x", with: "f")
        found("other", in: "private")
        found("p", on: "mac")
        does(share, on: "mac")
        XCTAssertEqual(friend, ["x", "p"])
    }

    func testUndoingAnUnshareDoesNotShowWhatTheMachineAddedMeanwhile() throws {
        found("p")
        does(mine.sharing("x", with: "f"))
        let closing = try doesClosing(mine.unsharing("x", with: "f", closing: "c"))
        found("q")
        does(mine.givingBack(closing))
        XCTAssertEqual(friend, ["x", "p"])
    }

    // MARK: Taking out

    func testTheMachineNeverReopensWhatAHandClosed() throws {
        found("q", in: "private")
        does(mine.takingBack("q", closing: "c"))
        found("q", in: "private", on: "mac")
        does(mine.sharing("private", with: "f"))
        XCTAssertEqual(friend, ["private"])
        XCTAssertEqual(mine.offered(in: "private"), [])
        does(mine.filing("q", into: "x"), mine.sharing("x", with: "f"))
        XCTAssertEqual(friend, ["x", "private"], "Closed photos stay closed when moved")
        does(try XCTUnwrap(mine.showing("q")))
        XCTAssertEqual(friend, ["x", "private", "q"])
    }

    func testAnOpeningThatMissedAClosingIsNotCarriedOut() throws {
        found("p")
        does(mine.sharing("x", with: "f"), mine.takingBack("p", closing: "c1"))
        let undo = try XCTUnwrap(mine.showing("p"))
        does(mine.takingBack("p", closing: "c2"), on: "mac")
        does(undo)
        XCTAssertEqual(friend, ["x"])
        let again = mine.sharing("x", with: "f")
        does(mine.unsharing("x", with: "f", closing: "c3"), on: "mac")
        does(again)
        XCTAssertEqual(friend, [])
    }

    func testAYesForAChapterThePhotoLeftOpensNothing() throws {
        does(mine.sharing("x", with: "f"))
        found("p")
        let yes = try XCTUnwrap(mine.showing("p"))
        does(mine.filing("p", into: "private"), on: "mac")
        does(yes)
        XCTAssertEqual(mine.pass("p")?.chapter, "private")
        XCTAssertEqual(friend, ["x"])
    }

    func testNoToAnImportStaysNoUntilUndone() throws {
        does(.connect(Connection(id: "g")), mine.sharing("x", with: "f"))
        found("p")
        does(mine.sharing("x", with: "g"))
        XCTAssertEqual(photos(of: "g"), [], "It waited before this person was chosen")
        let no = try doesClosing(mine.takingBack("p", closing: "c"))
        XCTAssertEqual(mine.offered(in: "x"), [])
        does(mine.givingBack(no))
        XCTAssertEqual(mine.offered(in: "x"), ["p"])
        XCTAssertEqual(friend, ["x"])
        does(mine.filing("p", into: "x"), mine.givingBack(no))
        XCTAssertEqual(friend, ["x", "p"], "No standing closing: filing by hand shows it")
        XCTAssertEqual(mine.filing("p")?.waiting, false)
    }

    func testUndoGivesBackOnlyWhatStillFits() throws {
        found("p")
        does(mine.sharing("x", with: "f"))
        var closing = try doesClosing(mine.takingBack("p", closing: "c1"))
        does(.takeBack(closing))
        does(try XCTUnwrap(mine.showing("p")), .takeBack(closing))
        XCTAssertEqual(friend, ["x", "p"], "The same closing is not carried out twice")
        does(mine.givingBack(closing))
        XCTAssertEqual(mine.pass("p")?.byHand, true, "An undo made elsewhere does not replace a newer yes")
        closing = try doesClosing(mine.takingBack("p", closing: "c2"))
        does(mine.filing("p", into: "private"), mine.givingBack(closing))
        XCTAssertNil(mine.pass("p"))
        closing = try doesClosing(mine.unsharing("x", with: "f", closing: "c3"))
        found("q")
        does(mine.sharing("x", with: "f"), mine.givingBack(closing))
        XCTAssertEqual(friend, ["x", "q"])
    }

    func testThePublisherChecksForItself() throws {
        does(.connect(Connection(id: "g")))
        for id in ["stays", "moved"] { found(id) }
        does(mine.sharing("x", with: "f"), mine.sharing("x", with: "g"))
        XCTAssertEqual(friend, ["x", "stays", "moved"])
        does(mine.sharing("private", with: "f"))
        var filing = try XCTUnwrap(mine.filing("moved"))
        filing.chapter = "private"
        mine.set(.filing(filing))
        mine.remove(.connection("g"))
        XCTAssertEqual(friend, ["x", "stays", "private"])
        XCTAssertEqual(publish(mine, to: "g"), [:])
    }

    func testTheSamePhotoFoundOnBothDevicesIsOne() {
        found("p")
        does(mine.filing("p", into: "private"))
        found("p", on: "mac")
        XCTAssertEqual(mine.filing("p")?.chapter, "private")
    }
}
