import XCTest
@testable import MomentsCore

final class SlideshowPileTests: XCTestCase {
    private let next = SlideshowTurn(goesBack: false, leftAt: 1, leftNumber: 12, leftCount: 30)
    private let back = SlideshowTurn(goesBack: true, leftAt: 0.5)

    private func places(_ pile: SlideshowPile) -> [String] {
        pile.prints.map { "\($0.id) \($0.place)" }
    }

    func testTheNextPhotoLiesUnderTheOneDrawnAway() {
        var pile = SlideshowPile(showing: "a")
        pile.show("b", turn: next)
        XCTAssertEqual(places(pile), ["a out", "b on"])
        XCTAssertEqual(pile.prints[1].start, .under)
        XCTAssertEqual(pile.prints[0].held, next, "its own number, whatever is selected now")
        XCTAssertNil(pile.prints[1].held)
        pile.landed("b")
        XCTAssertEqual(places(pile), ["a out", "b on"])
        pile.landed("a")
        XCTAssertEqual(places(pile), ["b on"])
    }

    func testThePhotoBeforeComesBackOnTop() {
        var pile = SlideshowPile(showing: "b")
        pile.show("a", turn: back)
        XCTAssertEqual(places(pile), ["a on", "b under"])
        XCTAssertEqual(pile.prints[0].start, .out)
        pile.landed("b")
        XCTAssertEqual(pile.prints.count, 2, "b stays until a covers it")
        pile.landed("a")
        XCTAssertEqual(places(pile), ["a on"])
    }

    func testTurningAroundUsesTheSamePrints() {
        var pile = SlideshowPile(showing: "a")
        pile.show("b", turn: next)
        pile.show("a", turn: back)
        XCTAssertEqual(places(pile), ["a on", "b under"])
        XCTAssertNil(pile.prints[0].held)
        pile.show("b", turn: next)
        XCTAssertEqual(places(pile), ["a out", "b on"])
        XCTAssertEqual(pile.shownID, "b")
    }

    func testQuickTapsDrawPrintsAwayOneAfterAnother() {
        var pile = SlideshowPile(showing: "a")
        for id in ["b", "c", "d", "e", "f"] { pile.show(id, turn: next) }
        XCTAssertEqual(places(pile), ["c out", "d out", "e out", "f on"])
        pile.show("e", turn: back)
        pile.show("b", turn: back)
        XCTAssertEqual(places(pile), ["c out", "d out", "b on", "e under", "f under"])
        pile.landed("b")
        XCTAssertEqual(pile.shownID, "b")
    }

    func testNoEdgePeeksOutFromUnderANarrowerPrint() {
        XCTAssertEqual(SlideshowPile.underScale(width: 400, covers: [400]), 0.95, accuracy: 0.0001)
        XCTAssertEqual(SlideshowPile.underScale(width: 300, covers: [400]), 0.95, accuracy: 0.0001)
        // The middle one is as wide, but still growing from under the narrow one.
        let last = SlideshowPile.underScale(width: 520, covers: [380, 520])
        XCTAssertEqual(last * 520, 0.95 * 380, accuracy: 0.0001)
        XCTAssertEqual(SlideshowPile.underScale(width: 0, covers: []), 0.95, accuracy: 0.0001)
    }

    func testAnotherSelectionLeavesNothingUnderneath() {
        var pile = SlideshowPile(showing: "b")
        pile.show("a", turn: back)
        pile.show("z", turn: next)
        XCTAssertEqual(places(pile), ["a out", "z on"])
    }

    func testTheSamePhotoAgainMovesNothing() {
        var pile = SlideshowPile(showing: "a")
        pile.show("a", turn: next)
        XCTAssertEqual(pile, SlideshowPile(showing: "a"))
        var empty = SlideshowPile()
        empty.show("a", turn: next)
        XCTAssertEqual(empty.shownID, "a")
        empty.landed("gone")
        XCTAssertEqual(empty.prints.count, 1)
    }
}
