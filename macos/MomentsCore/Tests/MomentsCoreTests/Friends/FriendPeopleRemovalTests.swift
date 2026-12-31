import XCTest
@testable import MomentsCore

/// Putting somebody out: exactly the photos that were said go, once, and what
/// isn't finished is said and waits for a tap.
@MainActor
final class FriendPeopleRemovalTests: FriendPeopleTestCase {
    func testARemovalTakesThePhotosThatWereSaid() async throws {
        try await post(anna, photos: 3)
        try await post(starter, photos: 1)
        await model.refresh()
        model.askToRemove(try person(anna))
        XCTAssertEqual(model.question?.kind, .remove(photos: 3))
        XCTAssertEqual(server.members, [anna], "Not before the yes")
        await model.confirm(try XCTUnwrap(model.question))
        XCTAssertEqual(server.members, [])
        XCTAssertEqual([photos(of: anna), photos(of: starter)], [0, 1])
        XCTAssertEqual(model.people.map(\.id), [starter])
        XCTAssertEqual(model.cards, [])
        XCTAssertNil(model.notice)
        XCTAssertNil(writing.deletion(in: zone.zoneName))
    }

    /// They added something after the question was shown.
    func testAPhotoMeanwhileStopsTheRemoval() async throws {
        try await post(anna, photos: 1)
        await model.refresh()
        model.askToRemove(try person(anna))
        try await post(anna, photos: 1)
        await model.confirm(try XCTUnwrap(model.question))
        XCTAssertEqual(server.members, [anna])
        XCTAssertEqual(photos(of: anna), 2)
        XCTAssertEqual(model.cards.map(\.kind), [.stillIn])
        try await remove(anna)
        XCTAssertEqual(photos(of: anna), 0)
        XCTAssertEqual(model.cards, [])
    }

    /// Killed or offline after each step: it says how far it got, also after a
    /// restart, and goes on only with a tap.
    func testAnInterruptedRemovalWaitsForATap() async throws {
        for delivery in [Server.Delivery.answerLost, .never] {
            for step in 0..<3 {
                try await tearDown()
                try await setUp()
                try await post(anna, photos: 2)
                await model.refresh()
                cloud.deliveries = Array(repeating: .now, count: step) + [delivery]
                try await remove(anna)
                open()
                let sent = cloud.sent.count
                await model.refresh()
                XCTAssertEqual(cloud.sent.count, sent, "\(delivery) \(step)")
                if let card = model.cards.first {
                    await model.goOn(with: card)
                    if (delivery, step) == (.never, 0) {
                        XCTAssertEqual(model.cards.map(\.kind), [.notSettled], "It may still land")
                        XCTAssertEqual(photos(of: anna), 2)
                        try await remove(anna)
                    }
                }
                XCTAssertEqual(model.cards, [], "\(delivery) \(step)")
                XCTAssertEqual(server.members, [])
                XCTAssertEqual(photos(of: anna), 0, "\(delivery) \(step)")
            }
        }
    }

    func testWhatIsLeftIsCounted() async throws {
        try await post(anna, photos: 2)
        await model.refresh()
        cloud.deliveries = [.now, .never]
        try await remove(anna)
        XCTAssertEqual(model.cards.map(\.kind), [.photosLeft(2, wasRemoved: true)])
        XCTAssertNil(model.notice, "The card says it")
        XCTAssertEqual(server.members, [])
        cloud.deliveries = [.never]
        await model.goOn(with: model.cards[0])
        XCTAssertEqual(model.notice, .offline)
        XCTAssertEqual(model.cards.map(\.kind), [.photosLeft(2, wasRemoved: true)])
        await model.goOn(with: model.cards[0])
        XCTAssertEqual(model.cards, [])
        XCTAssertNil(model.notice)
        XCTAssertEqual(photos(of: anna), 0)
    }

    /// Nobody can tell which photos are theirs: they are out, and that is all
    /// that is said.
    func testSomebodyWhoseRecordCannotBeRead() async throws {
        try await post(anna, photos: 1)
        put(anna, nil)
        await model.refresh()
        model.askToRemove(try person(anna))
        XCTAssertEqual(model.question?.kind, .remove(photos: nil))
        await model.confirm(try XCTUnwrap(model.question))
        XCTAssertEqual(server.members, [])
        XCTAssertEqual(model.cards.map(\.kind), [.photosLeft(nil, wasRemoved: true)])
        XCTAssertEqual(photos(of: anna), 1)
        await model.refresh()
        XCTAssertEqual(model.cards, [], "Said once")
    }

    /// Two Macs of the starter: the other one stopped halfway.
    func testARemovalOfAnotherDeviceCanBeFinishedHere() async throws {
        try await post(anna, photos: 2)
        let other = FriendTestCloud(server, me: starter), door = door(other, device: "phone")
        let look = try await door.look()
        other.deliveries = [.now, .never]
        _ = try await door.remove(look.members[0], seen: look)
        await model.refresh()
        XCTAssertEqual(model.cards.map(\.kind), [.photosLeft(2, wasRemoved: true)])
        await model.goOn(with: model.cards[0])
        XCTAssertEqual(model.cards, [])
        XCTAssertEqual(photos(of: anna), 0)
    }

    /// Stopped on another device meanwhile.
    func testAStoppedChapterSaysNothingIsDone() async throws {
        try await post(anna, photos: 1)
        await model.refresh()
        model.askToRemove(try person(anna))
        server.stop()
        await model.confirm(try XCTUnwrap(model.question))
        XCTAssertNotNil(model.notice)
        XCTAssertFalse(model.mayAnswer)
    }

    // MARK: Gone without the app

    func testPhotosOfSomebodyWhoLeftWithoutTheApp() async throws {
        try await post(anna, photos: 2)
        server.remove(anna)
        await model.refresh()
        XCTAssertEqual(model.cards.map(\.kind), [.gone(photos: 2)])
        model.keepForNow(model.cards[0])
        XCTAssertEqual(model.cards, [])
        await model.refresh()
        XCTAssertEqual(model.cards, [], "Not twice while the app runs")
        open()
        await model.refresh()
        await model.goOn(with: model.cards[0])
        XCTAssertEqual(photos(of: anna), 0)
        XCTAssertEqual(state(anna), .closed(.left))
        XCTAssertEqual(model.cards, [])
    }

    /// p47: they went in again before the yes.
    func testWhoeverIsBackLosesNothing() async throws {
        try await post(anna, photos: 2)
        server.remove(anna)
        await model.refresh()
        let card = model.cards[0]
        server.add(anna)
        await model.goOn(with: card)
        XCTAssertEqual(photos(of: anna), 2)
        XCTAssertEqual(model.cards.map(\.kind), [.stillIn])
        XCTAssertNil(model.notice)
        await model.refresh()
        XCTAssertEqual(model.cards, [])
    }

    // MARK: One at a time

    func testNoRemovalWhileAPageDeletes() async throws {
        try await post(anna, photos: 1)
        await model.refresh()
        writing.setDeletion(MyWritingDeletion(name: "x"), in: zone.zoneName)
        XCTAssertFalse(model.mayRemove)
        model.askToRemove(try person(anna))
        XCTAssertNil(model.question)
        writing.setDeletion(nil, in: zone.zoneName)
        var wasBlocked = false
        cloud.beforeSend = { [writing, zone] in wasBlocked = writing!.deletion(in: zone.zoneName) != nil }
        try await remove(anna)
        XCTAssertTrue(wasBlocked)
    }
}
