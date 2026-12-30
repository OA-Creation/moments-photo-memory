import XCTest
@testable import MomentsCore

/// A chapter stands only once it was read back, a setup never goes on by
/// itself, and a stop is never undone by what arrives late.
@MainActor
final class FriendChapterMakerTests: XCTestCase {
    private let starter = "_starter", anna = "_anna"
    private var zone = FriendChapterZone(zoneOwnerName: "_starter")!
    private var root: URL!
    private var server: FriendTestServer!
    private var cloud: FriendTestCloud!
    private var journal: FriendJournal!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("FriendChapterMakerTests-\(UUID().uuidString)")
        server = FriendTestServer(owner: starter)
        cloud = FriendTestCloud(server, me: starter)
        open()
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    /// Also again, as after the app was killed.
    private func open() { journal = FriendJournal(root: root, accountID: starter) }

    private func maker(_ zone: FriendChapterZone? = nil) -> FriendChapterMaker<FriendTestCloud, FriendTestCloud> {
        FriendChapterMaker(zone: zone ?? self.zone, account: starter, journal: journal, source: cloud, host: cloud)
    }

    /// Of a new chapter, which is `zone` from now on.
    private func newMaker() -> FriendChapterMaker<FriendTestCloud, FriendTestCloud> {
        let maker = FriendChapterMaker(newChapterOf: starter, journal: journal, source: { _ in cloud }, host: { _ in cloud })!
        zone = maker.zone
        return maker
    }

    private var kinds: [FriendAction.Kind] { get throws { try journal.contents().actions.map(\.kind) } }

    private func makeReady() async throws -> FriendWholeChapter {
        guard case .ready(let chapter) = try await newMaker().create(name: "Lisbon") else { throw FriendNotMade.notNew }
        return chapter
    }

    private func assertNotMade(_ expected: FriendNotMade, name: String = "Lisbon", line: UInt = #line) async throws {
        do {
            _ = try await newMaker().create(name: name)
            XCTFail("It was made", line: line)
        } catch { XCTAssertEqual(error as? FriendNotMade, expected, line: line) }
        XCTAssertEqual(cloud.steps, [], line: line)
        XCTAssertEqual(try kinds, [], line: line)
    }

    // MARK: Setting up

    func testANewChapterHoldsItsNameAndTheStartersOwnRecord() async throws {
        let chapter = try await newMaker().create(name: " Lisbon\n")
        guard case .ready(let whole) = chapter else { return XCTFail("\(chapter)") }
        XCTAssertEqual(whole.reading.title, "Lisbon")
        XCTAssertEqual(whole.reading.writers.keys.sorted(), [starter])
        XCTAssertEqual(whole.reading.writers[starter]?.state, .open)
        XCTAssertEqual(whole.reading.writers[starter]?.isUsed, false)
        XCTAssertEqual(server.contents.count, 3)
        XCTAssertEqual(cloud.steps, ["zone", "share", "requests"])
        XCTAssertTrue(server.takesRequests)
        XCTAssertEqual(server.members, [])
        XCTAssertEqual(try kinds, [])
    }

    func testNothingIsSentForAnOldSystemWithoutANameOrForAnotherAccount() async throws {
        try await assertNotMade(.noName, name: " \n")
        cloud.canTakeRequests = false
        try await assertNotMade(.needsNewerSystem)
        cloud.canTakeRequests = true
        cloud.me = anna
        try await assertNotMade(.wrongAccount)
    }

    func testNothingIsSentIfItCannotBeNoted() async throws {
        journal.close()
        do {
            _ = try await newMaker().create(name: "Lisbon")
            XCTFail("It was made")
        } catch { XCTAssertEqual(error as? FriendJournal.Trouble, .closed) }
        XCTAssertEqual(cloud.steps, [])
    }

    /// Whichever answer is lost, nothing goes on until the person says so.
    func testALostAnswerNeverGoesOnByItself() async throws {
        for (lost, isWhole) in [(0, false), (1, false), (2, true)] {
            server.stop()
            cloud.steps = []
            cloud.deliveries = Array(repeating: .now, count: lost) + [.answerLost]
            let outcome = try await newMaker().create(name: "Lisbon")
            XCTAssertEqual(outcome, .unfinished(why: .wait(seconds: 0)))
            XCTAssertEqual(cloud.steps.count, lost + 1)
            XCTAssertEqual(try kinds, [.create])

            open()
            let found = await maker().look()
            XCTAssertEqual(cloud.steps.count, lost + 1, "Looking sends nothing")
            if isWhole {
                guard case .ready = found else { return XCTFail("\(found)") }
            } else {
                XCTAssertEqual(found, .unfinished(why: nil))
                let removed = await maker().remove()
                XCTAssertEqual(removed, .notThere)
                XCTAssertTrue(server.isStopped)
            }
            XCTAssertEqual(try kinds, [])
        }
    }

    /// A deletion that is still under way would end the second one.
    func testTheSameZoneIsNeverUsedTwice() async throws {
        func assertUsed(_ maker: FriendChapterMaker<FriendTestCloud, FriendTestCloud>, line: UInt = #line) async {
            let before = cloud.steps
            do {
                _ = try await maker.create(name: "Again")
                XCTFail("It was made", line: line)
            } catch { XCTAssertEqual(error as? FriendNotMade, .notNew, line: line) }
            XCTAssertEqual(cloud.steps, before, line: line)
        }
        let removed = newMaker()
        cloud.deliveries = [.answerLost]
        _ = try await removed.create(name: "Lisbon")
        await assertUsed(removed)
        _ = await removed.remove()
        await assertUsed(removed)
        await assertUsed(maker())

        server.stop()
        let stopped = newMaker()
        _ = try await stopped.create(name: "Lisbon")
        _ = try await stopped.stop()
        await assertUsed(stopped)
    }

    func testNotThereForAnotherAccountKeepsTheNote() async throws {
        cloud.deliveries = [.now, .now, .answerLost]
        _ = try await newMaker().create(name: "Lisbon")
        cloud.beforePage = { [cloud, anna] in
            cloud?.me = anna
            cloud?.isElsewhere = true
        }
        let look = await maker().look()
        XCTAssertEqual(look, .unfinished(why: .wrongAccount))
        cloud.me = starter
        let remove = await maker().remove()
        XCTAssertEqual(remove, .unfinished(why: .wrongAccount))
        XCTAssertEqual(try kinds, [.create])
        XCTAssertFalse(server.isStopped)
    }

    func testAPostUnderWayIsNotRemovedWithTheChapter() async throws {
        let chapter = try await makeReady()
        let writer = FriendAction.Writer(systemFields: Data("1".utf8), writing: .admitted())
        let post = FriendAction(.post, in: zone, person: starter, period: chapter.reading.writers[starter]?.period, writer: writer)
        cloud.beforePage = { [journal] in try? journal?.begin(post) }
        let outcome = await maker().remove()
        XCTAssertEqual(outcome, .notEmpty)
        XCTAssertFalse(server.isStopped)
    }

    func testAZoneThatArrivesLateIsEmptyAndCanBeRemoved() async throws {
        cloud.deliveries = [.held]
        let outcome = try await newMaker().create(name: "Lisbon")
        XCTAssertEqual(outcome, .unfinished(why: .wait(seconds: 0)))
        let look = await maker().look()
        XCTAssertEqual(look, .unfinished(why: nil), "It may still arrive")
        let removed = await maker().remove()
        XCTAssertEqual(removed, .notThere)
        XCTAssertEqual(cloud.steps, ["zone"])

        server.createZone()
        let late = await maker().remove()
        XCTAssertEqual(late, .notThere)
        XCTAssertTrue(server.isStopped)
    }

    func testTheAccountIsCheckedBeforeEveryStep() async throws {
        cloud.meanwhile = { [cloud, anna] in cloud?.me = anna }
        let outcome = try await newMaker().create(name: "Lisbon")
        XCTAssertEqual(outcome, .unfinished(why: .wrongAccount))
        XCTAssertEqual(cloud.steps, ["zone"])
    }

    func testAClosedJournalEndsASetupSilently() async throws {
        cloud.meanwhile = { [weak self] in self?.journal.close() }
        let outcome = try await newMaker().create(name: "Lisbon")
        XCTAssertEqual(outcome, .outdated)
        XCTAssertEqual(cloud.steps, ["zone"])
        open()
        XCTAssertEqual(try kinds, [.create])
    }

    func testOnlyAnEmptySetupIsRemoved() async throws {
        let chapter = try await makeReady()
        let mine = FriendRecordName.writer(account: starter, zoneName: zone.zoneName)
        let writing = MyWriting(root: root.appendingPathComponent("words"), accountID: starter)
        let sender = FriendSender(zone: zone, account: starter, journal: journal, writing: writing, source: cloud, sink: cloud)
        _ = try await sender.post(FriendPost(words: [.init(writingID: "w", text: "One", target: .newInChapter)]), seen: chapter)
        let withWords = await maker().remove()
        XCTAssertEqual(withWords, .notEmpty)

        // Somebody was let in and hasn't written anything.
        server.stop()
        server.createZone()
        server.send(.init(sender: starter, saves: [FriendTestServer.share([anna], tag: nil)] + [starter, anna].map {
            .init(type: "Trip", name: FriendRecordName.writer(account: $0, zoneName: zone.zoneName), tag: nil,
                  fields: ["name": .string(FriendWriting.admitted().stored)])
        }))
        let withAnna = await maker().remove()
        XCTAssertEqual(withAnna, .notEmpty)

        // A record that can't be read counts as something.
        cloud.unread = [mine]
        let unread = await maker().remove()
        XCTAssertEqual(unread, .notEmpty)
        XCTAssertFalse(server.isStopped)
    }

    // MARK: Stopping

    func testStoppingDeletesTheZoneAndNothingComesBack() async throws {
        _ = try await makeReady()
        server.add(anna)
        let late = server.send(.init(sender: anna, saves: [
            .init(type: "Memory", name: FriendRecordName.newEntry(), tag: nil, fields: ["text": .string("Late")])
        ]), .held).ticket
        let outcome = try await maker().stop()
        XCTAssertEqual(outcome, .stopped)
        server.arrive(late)
        XCTAssertTrue(server.isStopped)
        XCTAssertEqual(server.contents.count, 0)
        XCTAssertEqual(try kinds, [])
    }

    func testAStopThatWasInterruptedGoesOn() async throws {
        _ = try await makeReady()
        for delivery in [FriendTestServer.Delivery.never, .answerLost] {
            cloud.deliveries = [delivery]
            let outcome = try await maker().stop()
            XCTAssertEqual(outcome, .notKnown(why: .wait(seconds: 0)))
            open()
            XCTAssertEqual(try kinds, [.stop], "One note, however often it is tried")
        }
        let outcome = try await maker().stop()
        XCTAssertEqual(outcome, .stopped)
        XCTAssertEqual(try kinds, [])
    }

    func testAStopBlocksPostsAndEndsWhatWasUnfinished() async throws {
        let chapter = try await makeReady()
        let writer = FriendAction.Writer(systemFields: Data("1".utf8), writing: .admitted())
        let post = FriendAction(.post, in: zone, person: starter, period: chapter.reading.writers[starter]?.period, writer: writer)
        try journal.begin(post)
        cloud.deliveries = [.never]
        _ = try await maker().stop()
        XCTAssertThrowsError(try journal.begin(FriendAction(.post, in: zone, person: starter, period: "p", writer: writer)))
        XCTAssertEqual(Set(try kinds), [.post, .stop])
        _ = try await maker().stop()
        XCTAssertEqual(try kinds, [])
    }

    func testNotThereForAnotherAccountIsNotStopped() async throws {
        _ = try await makeReady()
        cloud.meanwhile = { [cloud, anna] in cloud?.me = anna }
        let outcome = try await maker().stop()
        XCTAssertEqual(outcome, .notKnown(why: .wrongAccount))
        XCTAssertEqual(try kinds, [.stop])
    }

    func testOnlyTheStarterStops() async throws {
        let shared = FriendChapterZone(zoneName: zone.zoneName, zoneOwnerName: anna, database: .sharedDatabase)!
        do {
            _ = try await maker(shared).stop()
            XCTFail("It was sent")
        } catch { XCTAssertEqual(error as? FriendNotMade, .wrongAccount) }
        XCTAssertEqual(cloud.steps, [])
    }
}
