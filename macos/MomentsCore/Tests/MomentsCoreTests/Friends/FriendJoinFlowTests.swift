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

    /// Waits like a slow lookup, until the test lets it go.
    @MainActor
    private final class Gate {
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private var isOpen = false
        private(set) var arrived = 0
        func pass() async {
            arrived += 1
            if isOpen { return }
            await withCheckedContinuation { waiting.append($0) }
        }
        func open() { isOpen = true; waiting.forEach { $0.resume() }; waiting = [] }
    }

    func testClosingBeforeTheRequestWentOutSendsNothing() async throws {
        let gate = Gate()
        var sent = 0
        use(ask: { [asked] _ in
            await gate.pass()
            try Task.checkCancellation()
            sent += 1
            return asked
        })
        let flow = FriendJoinFlow(model: model, text: link.url.absoluteString)
        let tap = Task { await flow.ask() }
        try await wait(until: "the lookup is under way") { gate.arrived == 1 }
        flow.close()
        XCTAssertFalse(model.isJoining, "The next opening doesn't wait for this one")
        gate.open()
        await tap.value
        XCTAssertEqual(sent, 0)
        XCTAssertNil(model.notice)
        await flow.ask()
        XCTAssertEqual(gate.arrived, 1, "A closed page asks nobody")
    }

    /// Clicks the moment the page stops waiting, before whoever waited goes on.
    private func clickAgain(
        _ flow: FriendJoinFlow, _ gate: Gate, arrived: Int, _ click: @escaping @MainActor () async -> Void
    ) async throws {
        let first = Task { await click() }
        try await wait(until: "the first click is under way") { gate.arrived == arrived }
        XCTAssertTrue(flow.isWaiting)
        gate.open()
        try await wait(until: "the page waits no more") { !flow.isWaiting }
        await click()
        await first.value
        await click()
    }

    func testASecondClickNeverSendsASecondRequest() async throws {
        let gate = Gate()
        use(ask: { [asked] _ in
            await gate.pass()
            return asked
        })
        let flow = FriendJoinFlow(model: model, text: link.url.absoluteString)
        try await clickAgain(flow, gate, arrived: 1) { await flow.ask() }
        XCTAssertEqual(gate.arrived, 1)
        XCTAssertTrue(flow.isDone)
        XCTAssertFalse(flow.mayAsk)
    }

    func testASecondClickNeverGoesInTwice() async throws {
        let gate = Gate()
        use(open: { [zone] _ in .mayAccept(zone) }, accept: { [zone] _ in
            await gate.pass()
            return .own(zone)
        })
        let flow = FriendJoinFlow(model: model)
        await flow.look(at: link)
        try await clickAgain(flow, gate, arrived: 1) { await flow.goIn() }
        XCTAssertEqual(gate.arrived, 1)
        XCTAssertTrue(flow.isDone)
        XCTAssertEqual(reads, 1)
    }

    func testASecondClickOnAskNeverAsksWhereTheyMayGoIn() async throws {
        let gate = Gate()
        use(ask: { [zone] _ in
            await gate.pass()
            throw FriendNotAsked.meaning(.invited(zone))
        })
        let flow = FriendJoinFlow(model: model, text: link.url.absoluteString)
        try await clickAgain(flow, gate, arrived: 1) { await flow.ask() }
        XCTAssertEqual(gate.arrived, 1)
        XCTAssertEqual(flow.page, .beforeGoingIn)
    }

    /// Both clicks wait in line before the first one's work begins.
    func testADoubleClickIsOneClick() async {
        var sent = 0, entered = 0
        use(open: { [zone] _ in .mayAccept(zone) }, accept: { [zone] _ in entered += 1; return .own(zone) }, ask: { [asked] _ in
            sent += 1
            return asked
        })
        let asking = FriendJoinFlow(model: model, text: link.url.absoluteString)
        let asks = [Task { await asking.ask() }, Task { await asking.ask() }]
        for click in asks { await click.value }
        XCTAssertEqual(sent, 1)
        XCTAssertTrue(asking.isDone)
        let entering = FriendJoinFlow(model: model)
        await entering.look(at: link)
        let joins = [Task { await entering.goIn() }, Task { await entering.goIn() }]
        for click in joins { await click.value }
        XCTAssertEqual(entered, 1)
        XCTAssertTrue(entering.isDone)
    }

    func testALinkRightAfterAClickIsStillLookedAt() async {
        var sent = 0
        use(open: { [zone] _ in .mayAccept(zone) }, ask: { [asked] _ in sent += 1; return asked })
        let flow = FriendJoinFlow(model: model, text: link.url.absoluteString)
        let tap = Task { await flow.ask() }
        let handedOver = Task { await flow.look(at: other) }
        await tap.value
        await handedOver.value
        XCTAssertEqual(flow.text, other.url.absoluteString)
        XCTAssertEqual(flow.page, .beforeGoingIn)
        XCTAssertFalse(flow.isDone)
        XCTAssertFalse(flow.isWaiting)
        XCTAssertEqual(sent, 0, "The page was about the other link before anything went out")
    }

    func testClosingRightAfterAClickSendsNothingAndHoldsNobodyUp() async {
        var sent = 0
        use(ask: { [asked] _ in sent += 1; return asked })
        let flow = FriendJoinFlow(model: model, text: link.url.absoluteString)
        let tap = Task { await flow.ask() }
        let closing = Task { flow.close() }
        await closing.value
        XCTAssertFalse(model.isJoining)
        await tap.value
        XCTAssertEqual(sent, 0)
        let next = FriendJoinFlow(model: model, text: link.url.absoluteString)
        await next.ask()
        XCTAssertEqual(sent, 1)
        XCTAssertTrue(next.isDone)
    }

    func testNotNowBeforeGoingInKeepsThemOut() async throws {
        let gate = Gate()
        var entered = 0
        use(open: { [zone] _ in .mayAccept(zone) }, accept: { [zone] _ in
            await gate.pass()
            if Task.isCancelled { return .outdated }
            entered += 1
            return .own(zone)
        })
        let flow = FriendJoinFlow(model: model)
        await flow.look(at: link)
        let tap = Task { await flow.goIn() }
        try await wait(until: "the lookup is under way") { gate.arrived == 1 }
        flow.close()
        gate.open()
        await tap.value
        XCTAssertEqual(entered, 0)
        XCTAssertEqual(reads, 1, "They may be in all the same: the list looks")
    }

    func testClosingAfterTheRequestWentOutShowsItOnTheList() async throws {
        let gate = Gate()
        var notes: [FriendRequestNote] = []
        model.use(FriendChaptersTools(
            canAsk: true, read: { _ in FriendShelfRead(cards: [], isWhole: true) }, requests: { notes }, forget: { _ in },
            open: { _ in .canAsk }, accept: { _ in .outdated },
            ask: { _ in
                notes = [FriendRequestNote(id: "a", askedAt: Date(), isConfirmed: false)]
                await gate.pass()
                return .notConfirmed(notes[0], why: .stopped)
            },
            picture: { _, _ in nil }
        ))
        let flow = FriendJoinFlow(model: model, text: link.url.absoluteString)
        let tap = Task { await flow.ask() }
        try await wait(until: "the lookup is under way") { gate.arrived == 1 }
        flow.close()
        gate.open()
        await tap.value
        XCTAssertEqual(model.requests, notes)
    }

    func testASecondLinkIsLookedAtWhileTheFirstStillWaits() async throws {
        let gate = Gate()
        use(open: { [link, zone] opened in
            if opened == link { await gate.pass(); return .leadsNowhere }
            return .mayAccept(zone)
        })
        let flow = FriendJoinFlow(model: model)
        let first = Task { await flow.look(at: link) }
        try await wait(until: "the lookup is under way") { gate.arrived == 1 }
        await flow.look(at: other)
        XCTAssertEqual(flow.page, .beforeGoingIn)
        XCTAssertFalse(flow.isWaiting)
        gate.open()
        await first.value
        XCTAssertEqual(flow.page, .beforeGoingIn)
        XCTAssertNil(flow.notice, "The first link's answer says nothing about the second")
    }
}
