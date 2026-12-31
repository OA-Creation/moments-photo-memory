import XCTest
@testable import MomentsCore

/// A chapter is deleted once, after a yes that named what is in it.
@MainActor
final class FriendStopModelTests: FriendPeopleTestCase {
    private var stop: FriendStopModel!
    private var page: FriendReadingModel!
    private var notes: FriendJournal!

    override func setUp() async throws {
        try await super.setUp()
        try await post(anna, photos: 2)
        await start()
    }

    /// The Mac's app starts, and the chapter is opened.
    private func start() async {
        open()
        let journal = journal(starter, "mac"), writing = writing!, cloud = cloud!, zone = zone, starter = starter
        notes = journal
        let chapter = FriendOwnChapter(
            zone: zone, account: starter, journal: journal, source: { _ in cloud }, host: { _ in cloud },
            sender: { FriendSender(zone: $0, account: starter, journal: journal, writing: writing, source: cloud, sink: cloud) }, link: { _ in nil }
        )!
        stop = FriendStopModel(zone: zone, door: chapter, writing: writing)
        page = FriendReadingModel(
            card: FriendShelfCard(zone: zone, title: "Card", photos: 1, cover: nil, people: [], isMine: true, someoneAsks: false),
            tools: FriendReadingTools(
                read: { try await FriendChapterReader(zone: zone, account: starter, source: cloud).read().reading },
                names: { [:] }, picture: { _ in nil }, keepOnly: { _ in }, close: {}, stop: stop
            )
        )
        await page.refresh()
    }

    private func asked() async throws -> FriendStopModel.Question {
        await stop.ask()
        return try XCTUnwrap(stop.question)
    }

    func testStopping() async throws {
        let question = try await asked()
        XCTAssertEqual(question.photos, 2)
        XCTAssertFalse(server.isStopped)
        stop.hide(question)
        await stop.stop(question)?.value
        XCTAssertNil(stop.stop(question))
        XCTAssertTrue(server.isStopped)
        XCTAssertTrue(page.isGone && page.isEndedHere)
        XCTAssertEqual(try notes.contents().actions, [])
        XCTAssertNil(writing.deletion(in: zone.zoneName))
    }

    func testCancelAndMorePhotosStopNothing() async throws {
        let first = try await asked()
        stop.cancel(first)
        XCTAssertNil(stop.stop(first))
        let second = try await asked()
        try await post(anna, photos: 1)
        await stop.stop(second)?.value
        XCTAssertFalse(server.isStopped)
        XCTAssertEqual(stop.question?.photos, 3)
        writing.setDeletion(MyWritingDeletion(name: "x"), in: zone.zoneName)
        await stop.stop(try XCTUnwrap(stop.question))?.value
        XCTAssertFalse(server.isStopped)
        XCTAssertEqual(stop.notice, .failed)
    }

    func testALostStopIsOnlyLookedAfter() async throws {
        for delivery in [Server.Delivery.answerLost, .never] {
            for restarts in [false, true] {
                let label = "\(delivery) \(restarts)"
                try await tearDown()
                try await setUp()
                let question = try await asked()
                cloud.deliveries = [delivery]
                await stop.stop(question)?.value
                XCTAssertTrue(stop.isUnknown, label)
                XCTAssertFalse(page.isGone, label)
                let steps = cloud.steps
                if restarts { await start() }
                if delivery == .never { XCTAssertTrue(stop.isUnknown, label) }
                if !page.isGone { await stop.check() }
                XCTAssertEqual(cloud.steps, steps, label)
                guard delivery == .never else {
                    XCTAssertTrue(page.isGone && page.isEndedHere, label)
                    XCTAssertEqual(try notes.contents().actions, [], label)
                    continue
                }
                XCTAssertFalse(page.isGone, label)
                let again = try XCTUnwrap(stop.question, label)
                if restarts {
                    await stop.stop(again)?.value
                    XCTAssertTrue(server.isStopped, label)
                } else {
                    stop.cancel(again)
                    XCTAssertFalse(stop.isUnknown, label)
                    XCTAssertEqual(try notes.contents().actions, [], "The chapter goes on, \(label)")
                }
            }
        }
    }

    /// While words or a photo are being taken out of the chapter "Check" can't
    /// look. The page says so, and the next press works.
    func testCheckNeverDoesNothing() async throws {
        let question = try await asked()
        cloud.deliveries = [.answerLost]
        await stop.stop(question)?.value
        XCTAssertTrue(stop.isUnknown)
        writing.setDeletion(MyWritingDeletion(name: "x"), in: zone.zoneName)
        await stop.check()
        XCTAssertTrue(stop.isUnknown)
        XCTAssertEqual(stop.notice, .failed)
        writing.setDeletion(nil, in: zone.zoneName)
        await stop.check()
        XCTAssertTrue(page.isGone && page.isEndedHere)
        XCTAssertNil(stop.notice)
    }

    /// Another Mac stopped it: here it just closed.
    func testStoppedElsewhere() async throws {
        let question = try await asked()
        server.stop()
        await stop.stop(question)?.value
        try await wait(until: "the page knows") { self.page.isGone }
        XCTAssertFalse(page.isEndedHere)
    }

    func testOfflineSendsNothing() async throws {
        server.isReachable = false
        await stop.ask()
        XCTAssertNil(stop.question)
        XCTAssertEqual(stop.notice, .offline)
        XCTAssertFalse(stop.isUnknown)
    }
}
