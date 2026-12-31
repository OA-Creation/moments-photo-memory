import XCTest
@testable import MomentsCore

/// What the starter's page of people says and does: only what they said yes
/// to, and nothing as done that iCloud didn't confirm.
@MainActor
final class FriendPeopleModelTests: FriendPeopleTestCase {
    // MARK: Letting in

    func testTheListAndAYes() async throws {
        try await post(anna, photos: 2)
        server.ask(ben)
        await model.refresh()
        XCTAssertEqual(model.people.map(\.id), [starter, anna])
        XCTAssertEqual(model.people.map(\.photos), [0, 2])
        XCTAssertEqual(try asker.name, "Name of _ben")
        cloud.sent = []
        await model.approve(try asker)
        XCTAssertEqual(server.members, [anna, ben])
        XCTAssertEqual(model.askers, [])
        XCTAssertEqual(model.people.map(\.id), [starter, anna, ben])
        XCTAssertEqual(try person(ben).name, "Name of _ben", "As they called themselves when they asked")
        XCTAssertNil(model.notice)
        XCTAssertEqual(model.cards, [])
        XCTAssertEqual(cloud.sent.count, 1)
    }

    func testANoLetsNobodyIn() async throws {
        server.ask(ben)
        await model.refresh()
        await model.refuse(try asker)
        XCTAssertEqual(server.members, [anna])
        XCTAssertEqual(model.askers, [])
        XCTAssertNil(model.notice)
        // They may ask again.
        server.ask(ben)
        await model.refresh()
        XCTAssertEqual(model.askers.count, 1)
    }

    /// Two at once: each answer needs a look of its own.
    func testTwoRequestsOneAfterTheOther() async throws {
        server.ask(ben)
        server.ask("_cleo")
        await model.refresh()
        let both = model.askers
        async let first: Void = model.approve(both[0])
        async let second: Void = model.approve(both[1])
        _ = await (first, second)
        XCTAssertEqual(server.members.count, 2, "The second tap came while the page was working")
        XCTAssertEqual(model.askers.count, 1)
        await model.approve(try asker)
        XCTAssertEqual(server.members, [anna, ben, "_cleo"])
    }

    /// The list changed after the starter saw it: nothing of the answer counts.
    func testAChangeMeanwhileIsSaidAndAskedAgain() async throws {
        server.ask(ben)
        await model.refresh()
        let shown = try asker
        server.ask("_cleo")
        await model.approve(shown)
        XCTAssertEqual(server.members, [anna])
        XCTAssertEqual(model.notice, .failed)
        await model.approve(try XCTUnwrap(model.askers.first { $0.account == ben }))
        XCTAssertEqual(server.members, [anna, ben])
        XCTAssertNil(model.notice)
    }

    /// Another device said yes first: nothing went wrong.
    func testAnsweredElsewhere() async throws {
        server.ask(ben)
        await model.refresh()
        let shown = try asker
        let other = FriendTestCloud(server, me: starter), door = door(other, device: "phone")
        let look = try await door.look()
        _ = try await door.approve(look.askers[0], seen: look)
        await model.approve(shown)
        XCTAssertNil(model.notice)
        XCTAssertEqual(model.people.map(\.id), [starter, anna, ben])
    }

    func testAnAnswerThatIsLostIsOnlyLookedAfter() async throws {
        for delivery in [Server.Delivery.answerLost, .held, .never] {
            for isYes in [true, false] {
                try await tearDown()
                try await setUp()
                server.ask(ben)
                await model.refresh()
                cloud.deliveries = [delivery]
                if isYes { await model.approve(try asker) } else { await model.refuse(try asker) }
                let sent = cloud.sent.count
                if case .answerLost = delivery {
                    XCTAssertEqual(model.cards, [])
                    XCTAssertEqual(model.askers, [])
                    XCTAssertEqual(server.members, isYes ? [anna, ben] : [anna])
                } else {
                    XCTAssertEqual(model.cards.map(\.kind), [.notSettled])
                    XCTAssertEqual(server.members, [anna])
                    // It arrives after all.
                    if case .held = delivery { _ = server.arrive(try XCTUnwrap(cloud.tickets.last)) }
                    await model.goOn(with: model.cards[0])
                    if case .held = delivery {
                        XCTAssertEqual(model.cards, [])
                        XCTAssertEqual(model.askers, [])
                        XCTAssertEqual(server.members, isYes ? [anna, ben] : [anna])
                    } else { XCTAssertEqual(model.askers.count, 1) }
                }
                XCTAssertEqual(cloud.sent.count, sent, "Checking sends nothing")
            }
        }
    }

    func testOfflineSendsNothingAndSaysSo() async throws {
        server.ask(ben)
        await model.refresh()
        server.isReachable = false
        await model.approve(try asker)
        XCTAssertEqual(model.notice, .offline)
        XCTAssertFalse(model.mayAnswer, "That look was used")
        XCTAssertEqual(model.askers.count, 1, "What was seen stays")
        server.isReachable = true
        await model.refresh()
        XCTAssertNil(model.notice)
        XCTAssertTrue(model.mayAnswer)
    }

    /// iCloud doesn't say who it is: they get in, and their record with the
    /// next look that names them.
    func testSomebodyWithoutAnAccount() async throws {
        server.ask(ben)
        cloud.hidesAccounts = true
        await model.refresh()
        await model.approve(try asker)
        XCTAssertEqual(server.members, [anna, ben])
        XCTAssertNil(state(ben))
        cloud.hidesAccounts = false
        await model.refresh()
        XCTAssertEqual(state(ben), .open)
    }

    /// They were in, left without the app, and ask: their old photos are asked
    /// about first, and go only with a yes.
    func testAnOldStayComesFirst() async throws {
        try await post(anna, photos: 2)
        server.remove(anna)
        server.ask(anna)
        await model.refresh()
        XCTAssertEqual(model.cards.map(\.kind), [.gone(photos: 2)])
        await model.approve(try asker)
        XCTAssertEqual(server.members, [])
        XCTAssertEqual(photos(of: anna), 2)
        guard case .first(let card)? = model.question?.kind else { return XCTFail() }
        XCTAssertEqual(card.kind, .gone(photos: 2))
        model.cancelQuestion()
        XCTAssertEqual(photos(of: anna), 2)
        await model.approve(try asker)
        await model.confirm(try XCTUnwrap(model.question))
        XCTAssertEqual(photos(of: anna), 0)
        XCTAssertEqual(server.members, [], "That was about the photos")
        await model.approve(try asker)
        XCTAssertEqual(server.members, [anna])
        XCTAssertEqual(state(anna), .open)
    }

    func testAnOldStayWithoutPhotosIsClosedOnTheWay() async throws {
        try await post(anna, photos: 1)
        let door = door(FriendTestCloud(server, me: starter), device: "phone"), look = try await door.look()
        let names = look.photos(of: anna)
        server.send(.init(sender: anna, deletes: Array(names)))
        server.remove(anna)
        server.ask(anna)
        await model.refresh()
        XCTAssertEqual(model.cards, [])
        await model.approve(try asker)
        XCTAssertNil(model.question)
        XCTAssertNil(model.notice)
        XCTAssertEqual(server.members, [anna])
    }

    func testAnotherAccountSeesNobody() async throws {
        server.ask(ben)
        await model.refresh()
        model.close()
        XCTAssertEqual(model.people, [])
        XCTAssertEqual(model.askers, [])
        await model.refresh()
        XCTAssertEqual(model.people, [])
    }

    func testAnOlderSystem() async throws {
        cloud.canTakeRequests = false
        await model.refresh()
        XCTAssertTrue(model.needsNewerSystem)
        XCTAssertNil(model.notice)
        XCTAssertFalse(model.mayAnswer)
    }
}
