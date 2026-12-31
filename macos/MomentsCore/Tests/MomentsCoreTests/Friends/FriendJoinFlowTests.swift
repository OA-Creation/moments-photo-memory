import XCTest
@testable import MomentsCore

/// The join page: one tap sends once, a notice belongs to its text, and an
/// older answer never closes a page that is about another link.
@MainActor
final class FriendJoinFlowTests: XCTestCase {
    private let link = FriendChapterLink(pasted: "https://www.icloud.com/share/0a1B-2c3_D4")!
    private let other = FriendChapterLink(pasted: "https://www.icloud.com/share/0zzz")!
    private let zone = FriendChapterZone(zoneOwnerName: "_bea")!
    private let model = FriendChaptersModel()
    private var reads = 0

    private func use(
        canAsk: Bool = true,
        open: @escaping (FriendChapterLink) async -> FriendEntry = { _ in .canAsk },
        accept: @escaping (FriendChapterLink) async -> FriendEntry = { _ in .outdated },
        ask: @escaping (FriendChapterLink) async throws -> FriendAskOutcome = { _ in throw FriendNotAsked.leadsNowhere }
    ) {
        model.use(FriendChaptersTools(
            canAsk: canAsk,
            read: { [weak self] _ in self?.reads += 1; return FriendShelfRead(cards: [], isWhole: true) },
            requests: { [] }, forget: { _ in }, open: open, accept: accept, ask: ask, picture: { _, _ in nil }
        ))
    }

    private var asked: FriendAskOutcome { .submitted(FriendRequestNote(id: "a", askedAt: Date(), isConfirmed: true)) }

    func testAnEmptyFieldOrAnOlderSystemCannotAsk() {
        use()
        let flow = FriendJoinFlow(model: model)
        XCTAssertFalse(flow.mayAsk)
        flow.text = " \n"
        XCTAssertFalse(flow.mayAsk)
        flow.text = "x"
        XCTAssertTrue(flow.mayAsk)
        use(canAsk: false)
        XCTAssertFalse(flow.mayAsk)
    }

    func testANoticeBelongsToItsText() async {
        use()
        let flow = FriendJoinFlow(model: model, text: "https://example.com/abc")
        await flow.ask()
        XCTAssertEqual(flow.notice, .notALink)
        XCTAssertFalse(flow.mayAsk)
        flow.text = link.url.absoluteString
        XCTAssertNil(flow.notice)
        XCTAssertTrue(flow.mayAsk)
        await flow.ask()
        XCTAssertEqual(flow.notice, .leadsNowhere)
        XCTAssertTrue(flow.mayAsk, "Trying again does no harm")
        XCTAssertNil(FriendJoinFlow(model: model).notice, "The next opening starts clean")
    }

    func testARequestClosesThePage() async {
        use(ask: { [asked] _ in asked })
        let flow = FriendJoinFlow(model: model, text: link.url.absoluteString)
        await flow.ask()
        XCTAssertTrue(flow.isDone)
    }

    func testWhoMayGoInIsToldFirstAndGoesInOnlyOnTheirYes() async {
        var accepted = 0
        use(open: { [zone] _ in .mayAccept(zone) }, accept: { [zone] _ in accepted += 1; return .own(zone) })
        let flow = FriendJoinFlow(model: model)
        await flow.look(at: link)
        XCTAssertEqual(flow.text, link.url.absoluteString)
        XCTAssertEqual(flow.page, .beforeGoingIn)
        XCTAssertFalse(flow.isDone)
        XCTAssertEqual(accepted, 0)
        XCTAssertEqual(reads, 0)
        await flow.goIn()
        XCTAssertEqual(accepted, 1)
        XCTAssertTrue(flow.isDone)
        XCTAssertEqual(reads, 1, "The list has to show it")
    }

    func testGoingInThatFailsSaysSoAndStays() async {
        var answer = FriendEntry.notKnown(why: .wait(seconds: 1))
        use(open: { [zone] _ in .mayAccept(zone) }, accept: { _ in answer })
        let flow = FriendJoinFlow(model: model)
        await flow.look(at: link)
        await flow.goIn()
        XCTAssertEqual(flow.page, .beforeGoingIn)
        XCTAssertEqual(flow.notice, .offline)
        answer = .canAsk
        await flow.goIn()
        XCTAssertEqual(flow.page, .paste, "The yes is gone: they have to ask")
        XCTAssertNil(flow.notice)
        XCTAssertFalse(flow.isDone)
    }

    func testALinkOpenedWhileAskingKeepsThePageOpen() async {
        var flow: FriendJoinFlow!
        use(ask: { [other, asked] _ in
            await flow.look(at: other)
            return asked
        })
        flow = FriendJoinFlow(model: model, text: link.url.absoluteString)
        await flow.ask()
        XCTAssertFalse(flow.isDone, "The page is about the other link now")
        XCTAssertEqual(flow.text, other.url.absoluteString)
        XCTAssertTrue(flow.mayAsk)
    }
}
