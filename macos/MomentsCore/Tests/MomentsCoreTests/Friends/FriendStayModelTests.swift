import XCTest
@testable import MomentsCore

/// Leaving takes exactly what was named, never without a yes, and says that
/// the person is out only when iCloud did.
@MainActor
final class FriendStayModelTests: FriendPeopleTestCase {
    private var guest: FriendTestCloud!
    private var mine: MyWriting!
    private var notes: FriendJournal!
    private var stay: FriendStayModel!
    private var page: FriendReadingModel!
    /// What the share says of its people. Nil: it can't be had.
    private var told: FriendList?

    override func setUp() async throws {
        try await super.setUp()
        guest = FriendTestCloud(server, me: anna)
        start()
    }

    /// Anna's app starts.
    private func start() {
        notes = journal(anna, "guest")
        mine = MyWriting(root: root.appendingPathComponent("guest"), accountID: anna, memory: MyWritingMemory())
        let zone = zone(anna)
        stay = FriendStayModel(
            door: FriendDeparture(zone: zone, account: anna, journal: notes, source: guest, sink: guest),
            words: FriendSender(zone: zone, account: anna, journal: notes, writing: mine, source: guest, sink: guest)
        )
    }

    /// She opens the chapter, and it is read.
    private func openPage() async throws {
        let zone = zone(anna)
        let sender = FriendSender(zone: zone, account: anna, journal: notes!, writing: mine!, source: guest!, sink: guest!)
        page = FriendReadingModel(
            card: FriendShelfCard(zone: zone, title: "Card", photos: 1, cover: nil, people: [], isMine: false, someoneAsks: false),
            tools: FriendReadingTools(
                read: { [guest, stay, anna] in
                    let chapter = try await FriendChapterReader(zone: zone, account: anna, source: guest!).read()
                    stay!.saw(chapter)
                    return chapter.reading
                }, names: { [:] }, picture: { _ in nil }, keepOnly: { _ in }, close: {}, sender: sender, stay: stay, list: { [weak self] in self?.told }
            )
        )
        await page.refresh()
        try await rest()
    }

    private func rest() async throws { try await wait(until: "it has done its work") { !self.stay.isWorking && !self.page.isReading } }

    /// - Parameter elsewhere: on another device of hers.
    private func write(_ text: String, elsewhere: Bool = false) async throws {
        let cloud = elsewhere ? FriendTestCloud(server, me: anna) : guest!
        let sender = FriendSender(
            zone: zone(anna), account: anna, journal: elsewhere ? journal(anna, "elsewhere") : notes, writing: mine, source: cloud, sink: cloud
        )
        let outcome = try await sender.post(FriendPost(photos: [], words: [.init(writingID: UUID().uuidString, text: text, target: .newInChapter)]), seen: try await sender.read())
        guard case .added = outcome else { return XCTFail("\(outcome)") }
    }

    private var texts: [String] { server.contents.values.filter { $0.record.type == "Memory" }.compactMap { $0.record.fields["text"]?.stringValue } }

    private func asked() async throws -> FriendStayModel.Question {
        await stay.askToLeave()
        return try XCTUnwrap(stay.question)
    }

    /// She went in with the link on this device.
    private func goIn() throws {
        server.add(anna)
        try notes.begin(FriendAction(.enter, in: zone(anna), person: anna), insteadOf: try notes.contents().actions)
    }

    // MARK: Leaving

    func testLeavingTakesThePhotosAndLeavesTheWords() async throws {
        try await post(anna, photos: 2)
        try await post(starter, photos: 1)
        try await write("Hello")
        try await openPage()
        let question = try await asked()
        XCTAssertEqual(question.kind, .leave(photos: 2, words: 1))
        XCTAssertEqual(server.members, [anna], "Not before the yes")
        await stay.leave(question, withWords: false)?.value
        XCTAssertNil(stay.leave(question, withWords: true), "It counts once")
        XCTAssertEqual(server.members, [])
        XCTAssertEqual([photos(of: anna), photos(of: starter)], [0, 1])
        XCTAssertEqual(texts, ["Hello"])
        XCTAssertTrue(stay.hasLeft)
        XCTAssertTrue(page.isGone && page.isEndedHere)
        XCTAssertNil(page.page)
        XCTAssertEqual(try notes.contents().actions, [])
        XCTAssertNil(mine.deletion(in: zone.zoneName))
    }

    /// Only if she said so, and a copy stays with her.
    func testLeavingWithTheWords() async throws {
        try await write("Hello")
        try await openPage()
        let question = try await asked()
        XCTAssertEqual(question.kind, .leave(photos: 0, words: 1))
        await stay.leave(question, withWords: true)?.value
        XCTAssertEqual(texts, [])
        XCTAssertTrue(stay.hasLeft)
        XCTAssertTrue(try mine.contents().entries.contains { $0.submissions.contains { $0.text == "Hello" } })
    }

    /// The words may still be there: then she stays, or nobody could delete
    /// them any more.
    func testNobodyLeavesBeforeTheWordsAreGone() async throws {
        try await write("Hello")
        try await openPage()
        let question = try await asked()
        guest.deliveries = [.never]
        guest.meanwhile = { [server] in server!.isReachable = false }
        await stay.leave(question, withWords: true)?.value
        guest.meanwhile = {}
        server.isReachable = true
        XCTAssertFalse(stay.hasLeft)
        XCTAssertNotNil(stay.notice)
        XCTAssertEqual(server.members, [anna])
        XCTAssertEqual(state(anna), .open)
        await stay.leave(try await asked(), withWords: true)?.value
        XCTAssertTrue(stay.hasLeft)
        XCTAssertEqual(texts, [])
    }

    /// Another device of hers added something after the question.
    func testMoreThanWasNamedIsAskedAgain() async throws {
        try await post(anna, photos: 1)
        try await openPage()
        let question = try await asked()
        try await post(anna, photos: 1)
        await stay.leave(question, withWords: false)?.value
        XCTAssertFalse(stay.hasLeft)
        XCTAssertEqual(photos(of: anna), 2)
        XCTAssertEqual(stay.question?.kind, .leave(photos: 2, words: 0))
        XCTAssertNil(stay.notice)
    }

    /// Whoever is out can't delete them any more.
    func testWordsWrittenWhileTheOthersAreDeletedKeepHerIn() async throws {
        try await write("Hello")
        try await openPage()
        let question = try await asked()
        var isWritten = false
        guest.meanwhile = {
            guard !isWritten else { return }
            isWritten = true
            do { try await self.write("Late", elsewhere: true) } catch { XCTFail("\(error)") }
        }
        await stay.leave(question, withWords: true)?.value
        XCTAssertEqual(texts, ["Late"])
        XCTAssertFalse(stay.hasLeft)
        XCTAssertEqual(state(anna), .open)
        let again = try XCTUnwrap(stay.question)
        XCTAssertEqual(again.kind, .leave(photos: 0, words: 1))
        await stay.leave(again, withWords: true)?.value
        XCTAssertEqual(texts, [])
        XCTAssertTrue(stay.hasLeft)
    }

    /// Words that couldn't be read this time may be hers.
    func testNobodyLeavesWithoutWordsThatWereNotRead() async throws {
        for hasOthers in [true, false] {
            for namesNobody in [true, false] {
                try await tearDown()
                try await setUp()
                try await write("Hello")
                let unread = try XCTUnwrap(server.contents.values.first { $0.record.type == "Memory" }).record.name
                if hasOthers { try await write("Read") }
                guest.unread = [unread]
                guest.unreadHaveNoCreator = namesNobody
                try await openPage()
                let question = try await asked()
                XCTAssertTrue(question.mayDeleteWords)
                await stay.leave(question, withWords: true)?.value
                XCTAssertFalse(stay.hasLeft)
                XCTAssertEqual(stay.notice, .failed)
                XCTAssertEqual(texts.count, hasOthers ? 2 : 1, "Nothing goes before all can")
                guest.unread = []
                await stay.leave(try await asked(), withWords: true)?.value
                XCTAssertTrue(stay.hasLeft)
                XCTAssertEqual(texts, [])
            }
        }
    }

    /// She answers it while the chapter is still being read again.
    func testAnAnsweredQuestionDoesNotComeBack() async throws {
        try await post(anna, photos: 1)
        try await openPage()
        let question = try await asked()
        try await post(anna, photos: 1)
        var again: FriendStayModel.Question?
        guest.onPage = {
            guard again == nil, let now = self.stay.question else { return }
            again = now
            self.stay.cancel(now)
        }
        await stay.leave(question, withWords: false)?.value
        XCTAssertNotNil(again)
        XCTAssertNil(stay.question)
        XCTAssertFalse(stay.hasLeft)
    }

    /// The page went away while the question was still being read.
    func testAQuestionForAPageThatIsGoneIsNotKept() async throws {
        try await post(anna, photos: 1)
        try await openPage()
        guest.onPage = { self.stay.hideLeaving() }
        await stay.askToLeave()
        XCTAssertNil(stay.question)
    }

    /// Her wish can't land any more, so a chapter that is gone wasn't left.
    func testAnOldWishDoesNotExplainWhyAChapterIsGone() async throws {
        try await post(anna, photos: 1)
        try await openPage()
        let question = try await asked()
        guest.deliveries = [.never]
        guest.meanwhile = { [server] in server!.isReachable = false }
        await stay.leave(question, withWords: false)?.value
        guest.meanwhile = {}
        server.isReachable = true
        try await write("Still here", elsewhere: true)
        await page.refresh()
        XCTAssertNil(stay.card)
        server.stop()
        await page.refresh()
        XCTAssertTrue(page.isGone)
        XCTAssertFalse(page.isEndedHere || stay.hasLeft)
    }

    /// Photos that couldn't be read may still be there.
    func testNobodyIsToldThatAllPhotosAreGoneWhenOneWasNotRead() async throws {
        try await post(anna, photos: 1)
        try await openPage()
        let question = try await asked()
        guest.deliveries = [.now, .never]
        var count = 0
        guest.meanwhile = { [server] in
            count += 1
            if count == 2 { server!.isReachable = false }
        }
        await stay.leave(question, withWords: false)?.value
        guest.meanwhile = {}
        server.isReachable = true
        guest.unread = Set(server.contents.values.map(\.record).filter { $0.type == "PreviewAsset" }.map(\.name))
        guest.unreadHaveNoCreator = true
        await page.refresh()
        XCTAssertEqual(stay.card, .notSettled)
    }

    func testCancelSendsNothing() async throws {
        try await post(anna, photos: 1)
        try await openPage()
        let question = try await asked()
        let sent = guest.sent.count
        await stay.cancel(question)?.value
        XCTAssertNil(stay.question)
        XCTAssertNil(stay.leave(question, withWords: false))
        XCTAssertEqual(guest.sent.count, sent)
        XCTAssertEqual(server.members, [anna])
    }

    /// Lost after each request, with and without a restart. What is left is
    /// said, only looked at, and goes on after another yes.
    func testAnInterruptedLeavingWaitsForAnotherYes() async throws {
        for delivery in [Server.Delivery.answerLost, .never, .held] {
            for step in 0..<4 {
                let label = "\(delivery) \(step)"
                try await tearDown()
                try await setUp()
                try await post(anna, photos: 2)
                try await openPage()
                let question = try await asked()
                guest.deliveries = Array(repeating: .now, count: step) + [delivery]
                var count = 0
                guest.meanwhile = { [server] in
                    count += 1
                    if count == step + 1 { server!.isReachable = false }
                }
                await stay.leave(question, withWords: false)?.value
                guest.meanwhile = {}
                guest.deliveries = []
                server.isReachable = true
                start()
                let sent = guest.sent.count
                try await openPage()
                if stay.hasLeft {
                    XCTAssertEqual(server.members, [], label)
                    XCTAssertTrue(page.isEndedHere, label)
                    XCTAssertEqual(try notes.contents().actions, [], label)
                    continue
                }
                XCTAssertNotNil(stay.card, label)
                await stay.goOn()
                XCTAssertEqual(guest.sent.count, sent, "It only looks, \(label)")
                guard !stay.hasLeft else { continue }
                await stay.leave(try XCTUnwrap(stay.question, label), withWords: false)?.value
                XCTAssertTrue(stay.hasLeft, label)
                XCTAssertEqual(server.members, [], label)
                XCTAssertEqual(photos(of: anna), 0, label)
                XCTAssertEqual(try notes.contents().actions, [], label)
            }
        }
    }

    /// A wish that never arrived, and she changes her mind: what is late can't
    /// put her out any more.
    func testCheckNeverDoesNothing() async throws {
        try await post(anna, photos: 1)
        try await openPage()
        let question = try await asked()
        guest.deliveries = [.never]
        await stay.leave(question, withWords: false)?.value
        XCTAssertNotNil(stay.card)
        mine.setDeletion(MyWritingDeletion(name: "x"), in: zone.zoneName)
        await stay.goOn()
        XCTAssertNotNil(stay.card)
        XCTAssertNil(stay.question)
        XCTAssertEqual(stay.notice, .failed)
        mine.setDeletion(nil, in: zone.zoneName)
        await stay.goOn()
        XCTAssertNotNil(stay.question)
        XCTAssertNil(stay.notice)
    }

    func testStayingAfterALeavingThatDidNotArrive() async throws {
        try await post(anna, photos: 1)
        try await openPage()
        let question = try await asked()
        guest.deliveries = [.held]
        guest.meanwhile = { [server] in server!.isReachable = false }
        await stay.leave(question, withWords: false)?.value
        guest.meanwhile = {}
        server.isReachable = true
        let ticket = try XCTUnwrap(guest.tickets.last)
        await page.refresh()
        XCTAssertEqual(stay.card, .notSettled)
        await stay.goOn()
        await stay.cancel(try XCTUnwrap(stay.question))?.value
        XCTAssertNil(stay.card)
        XCTAssertEqual(try notes.contents().actions, [])
        server.arrive(ticket)
        await page.refresh()
        XCTAssertNil(stay.card)
        XCTAssertEqual(state(anna), .open)
        XCTAssertEqual(photos(of: anna), 1)
    }

    /// The starter stopped the chapter: she didn't leave.
    func testAStoppedChapterIsNotCalledLeft() async throws {
        try await openPage()
        let question = try await asked()
        server.stop()
        await stay.leave(question, withWords: false)?.value
        try await wait(until: "the page knows") { self.page.isGone }
        XCTAssertFalse(stay.hasLeft || page.isEndedHere)
    }

    func testNoLeavingWhileAPageDeletes() async throws {
        try await openPage()
        let question = try await asked()
        mine.setDeletion(MyWritingDeletion(name: "x"), in: zone.zoneName)
        XCTAssertFalse(stay.mayLeave)
        await stay.leave(question, withWords: false)?.value
        XCTAssertEqual(stay.notice, .failed)
        XCTAssertEqual(server.members, [anna])
        XCTAssertNotNil(mine.deletion(in: zone.zoneName))
    }

    /// p25: the starter first, she last, and only who is in.
    func testTheListOfAGuest() async throws {
        try await post(anna, photos: 2)
        try await openPage()
        await page.loadPeople()
        XCTAssertNil(page.list)
        XCTAssertTrue(page.listFailed)
        told = FriendList(starter: "Mia", members: [
            FriendMember(id: 0, account: anna, name: nil, isIn: true), FriendMember(id: 1, account: "_ben", name: "Ben", isIn: true),
            FriendMember(id: 2, account: nil, name: nil, isIn: true), FriendMember(id: 3, account: "_out", name: "Out", isIn: false),
        ])
        await page.loadPeople()
        let list = try XCTUnwrap(page.list)
        XCTAssertEqual(list.map(\.name), ["Mia", "Ben", nil, nil])
        XCTAssertEqual(list.map(\.photos), [0, 0, nil, 2])
        XCTAssertEqual(list.map(\.isStarter), [true, false, false, false])
        XCTAssertEqual(list.map(\.isMe), [false, false, false, true])
        // Without an answer what was told stays, and the photos are counted anew.
        try await post(anna, photos: 1)
        told = nil
        await page.refresh()
        await page.loadPeople()
        XCTAssertEqual(page.list?.last?.photos, 3)
        XCTAssertTrue(page.listFailed)
        XCTAssertTrue(list.allSatisfy { !$0.mayBeRemoved })
    }

    // MARK: Coming back

    func testPhotosFromBeforeAreAskedAbout() async throws {
        for keeps in [true, false] {
            try await tearDown()
            try await setUp()
            try await post(anna, photos: 2)
            try await write("Hello")
            try goIn()
            let sent = guest.sent.count
            try await openPage()
            let question = try XCTUnwrap(stay.question)
            XCTAssertEqual(question.kind, .cameBack(photos: 2))
            XCTAssertEqual(guest.sent.count, sent)
            // The alert closes right before its button is heard.
            stay.hide(question)
            await stay.answer(question, keepsPhotos: keeps)?.value
            XCTAssertEqual(photos(of: anna), keeps ? 2 : 0)
            XCTAssertEqual(texts, ["Hello"])
            XCTAssertEqual(state(anna), .open)
            XCTAssertNil(stay.question)
            XCTAssertNil(stay.card)
            XCTAssertNil(stay.notice)
            XCTAssertEqual(try notes.contents().actions, [])
            XCTAssertEqual(server.members, [anna])
        }
    }

    func testRemovingThemIsLost() async throws {
        for delivery in [Server.Delivery.answerLost, .never] {
            for step in 0..<3 {
                let label = "\(delivery) \(step)"
                try await tearDown()
                try await setUp()
                try await post(anna, photos: 2)
                try goIn()
                try await openPage()
                let question = try XCTUnwrap(stay.question)
                guest.deliveries = Array(repeating: .now, count: step) + [delivery]
                var count = 0
                guest.meanwhile = { [server] in
                    count += 1
                    if count == step + 1 { server!.isReachable = false }
                }
                await stay.answer(question, keepsPhotos: false)?.value
                guest.meanwhile = {}
                guest.deliveries = []
                server.isReachable = true
                start()
                let before = photos(of: anna)
                try await openPage()
                XCTAssertEqual(photos(of: anna), before, "Not by itself, \(label)")
                if let again = stay.question {
                    XCTAssertEqual(again.kind, .cameBack(photos: before), label)
                    await stay.answer(again, keepsPhotos: false)?.value
                } else if stay.card != nil {
                    XCTAssertEqual(stay.card, .photosLeft(before), label)
                    await stay.goOn()
                } else {
                    // The photos are gone: only the new stay is missing.
                    try await wait(until: "it began, \(label)") { self.state(self.anna) == .open }
                    try await rest()
                }
                XCTAssertEqual(photos(of: anna), 0, label)
                XCTAssertEqual(state(anna), .open, label)
                XCTAssertNil(stay.card, label)
                XCTAssertNil(stay.question, label)
                XCTAssertEqual(server.members, [anna], label)
            }
        }
    }

    /// She left for good and went in again: that was her yes to a new stay.
    func testGoingInAgainAfterLeavingBeginsANewStay() async throws {
        try await post(anna, photos: 1)
        try await openPage()
        await stay.leave(try await asked(), withWords: false)?.value
        XCTAssertEqual(state(anna), .closed(.left))
        try goIn()
        try await openPage()
        try await wait(until: "a new stay began") { self.state(self.anna) == .open }
        try await rest()
        XCTAssertFalse(stay.hasLeft)
        XCTAssertNil(stay.card)
        XCTAssertNil(stay.question)
        XCTAssertEqual(try notes.contents().actions, [])
    }

    /// Without having gone in here, nobody is taken in again by itself.
    func testAnEndedStayIsNotOpenedByItself() async throws {
        put(anna, .admitted().after(.leave, by: anna, writer: anna, starter: starter)!.after(.finish, by: anna, writer: anna, starter: starter))
        try await openPage()
        XCTAssertEqual(stay.card, .leaving)
        XCTAssertEqual(guest.sent.count, 0)
        await stay.goOn()
        XCTAssertEqual(stay.question?.kind, .leave(photos: 0, words: 0))
        await stay.leave(try XCTUnwrap(stay.question), withWords: false)?.value
        XCTAssertTrue(stay.hasLeft)
        XCTAssertEqual(server.members, [])
    }
}
