import XCTest
@testable import MomentsCore

/// Starting a chapter: what is offered and ticked, what goes out in which
/// round, and what stands in iCloud when it is called off on the way.
@MainActor
final class FriendStartFlowTests: XCTestCase {
    private typealias Chapter = FriendOwnChapter<FriendTestCloud, FriendTestCloud, FriendTestCloud>

    private let me = "_starter"
    private var root: URL!
    private var server: FriendTestServer!
    private var cloud: FriendTestCloud!
    private var journal: FriendJournal!
    private var writing: MyWriting!
    private var chapters: [Chapter] = []

    // The library.
    private var photos: [String] = []
    private var texts: [String: String] = [:]
    private var history = FriendChapterWords.AccountHistory.yes
    private var isReadable = true
    private var mustAsk = false
    private var answers: [Bool] = []
    /// Bytes of each copy; nil for one that can't be loaded.
    private var size: (String) -> Int? = { _ in 1_000 }
    private var prepared: [[String]] = []
    private var whilePreparing: () async -> Void = {}
    private var whileAsked: () async -> Void = {}

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("FriendStartFlowTests-\(UUID().uuidString)")
        server = FriendTestServer(owner: me)
        cloud = FriendTestCloud(server, me: me)
        journal = FriendJournal(root: root.appendingPathComponent("journal"), accountID: me)
        writing = MyWriting(root: root.appendingPathComponent("words"), accountID: me)
        photos = ["p1", "p2", "p3"]
        texts = ["p1": "First", "p2": "Second", "c": "About all of it"]
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func offer(_ ids: [String]) -> FriendChapterWords? {
        isReadable ? FriendChapterWords.made(photos: ids, texts: texts, history: history) : nil
    }

    private func flow() -> FriendStartFlow {
        let tools = FriendStartTools(
            mustAsk: { self.mustAsk ? .backup : nil },
            keepAnswer: { self.answers.append($0); self.history = $0 ? .yes : .no },
            offer: { self.offer($0) },
            isStill: { offer in
                await self.whileAsked()
                return self.offer(offer.photos.map(\.photo.id)) == offer
            },
            prepare: { ids, progress in
                self.prepared.append(ids)
                await self.whilePreparing()
                progress(ids.count)
                return Dictionary(uniqueKeysWithValues: ids.compactMap { id in self.size(id).map { (id, $0) } })
            },
            lend: { ids, work in
                try await work(ids.map { id in
                    FriendStep.Photo(
                        libraryID: id, time: .undated(added: "20261230T100000"),
                        picture: SyncAssetRef(sha256: id, byteCount: self.size(id) ?? 0, pixelWidth: 1, pixelHeight: 1)
                    )
                })
            },
            newChapter: {
                let chapter = Chapter(
                    zone: nil, account: self.me, journal: self.journal, source: { _ in self.cloud }, host: { _ in self.cloud },
                    sender: { zone in
                        FriendSender(
                            zone: zone, account: self.me, journal: self.journal, writing: self.writing, source: self.cloud, sink: self.cloud
                        )
                    }, link: { _ in URL(string: "https://example.com/link") }
                )
                if let chapter { self.chapters.append(chapter) }
                return chapter
            }
        )
        return FriendStartFlow(items: photos.map { .init(id: $0, isVideo: false) }, name: "Lisbon", tools: tools)
    }

    private func reading() async throws -> FriendChapterReading {
        try await FriendChapterReader(zone: XCTUnwrap(chapters.last).zone, account: me, source: cloud).read().reading
    }

    private func confirmed() async -> FriendStartFlow {
        let flow = flow()
        await flow.begin()
        await flow.next()
        XCTAssertEqual(flow.page, .confirm)
        return flow
    }

    private func assertNothingWasSent(line: UInt = #line) {
        XCTAssertEqual(cloud.steps, [], line: line)
        XCTAssertEqual(cloud.sent.count, 0, line: line)
        XCTAssertEqual(try journal.contents().actions, [], line: line)
    }

    // MARK: Choosing

    func testEverythingIsTickedAndOnlyWhatStaysTickedArrives() async throws {
        let flow = flow()
        await flow.begin()
        XCTAssertEqual(flow.page, .choose)
        XCTAssertEqual(flow.choice.chosenPhotos, ["p1", "p2", "p3"])
        XCTAssertEqual(flow.choice.chosenWords.map(\.text), ["About all of it", "First", "Second"])
        flow.toggle(photo: "p2")
        flow.toggle(word: "w-c")
        XCTAssertEqual(flow.choice.chosenWords.map(\.text), ["First"], "Words go only with their photo")
        await flow.next()
        XCTAssertEqual(flow.round, .init(photos: ["p1", "p3"], words: ["w-p1"], bytes: 2_000))
        assertNothingWasSent()
        flow.toggle(photo: "p2")
        XCTAssertEqual(flow.choice.chosenPhotos, ["p1", "p3"], "Nothing changes behind the confirmation")
        flow.name = " Our Lisbon "
        await flow.create()
        XCTAssertEqual(flow.page, .ready)
        XCTAssertEqual(flow.link, URL(string: "https://example.com/link"))
        XCTAssertEqual(flow.left, 0)
        let chapter = try await reading()
        XCTAssertEqual(chapter.title, "Our Lisbon")
        XCTAssertEqual(chapter.photos.count, 2)
        XCTAssertEqual(chapter.entries.map(\.text), ["First"])
        XCTAssertEqual(try journal.contents().actions, [])
    }

    /// As somebody clicks who is quicker than the task that showed the page.
    func testAPageThatShowsTakesAClickAtOnce() async throws {
        let flow = flow()
        let opening = Task { await flow.begin() }
        try await wait(until: "photos can be chosen") { flow.page == .choose }
        XCTAssertTrue(flow.mayGoOn)
        await flow.next()
        XCTAssertEqual(flow.page, .confirm)
        flow.back()
        let going = Task { await flow.next() }
        try await wait(until: "the confirmation shows") { flow.page == .confirm }
        flow.back()
        XCTAssertEqual(flow.page, .choose)
        await opening.value
        await going.value
    }

    func testNothingIsOfferedBeforeTheyAnswered() async {
        (mustAsk, history) = (true, .no)
        for allMine in [false, true] {
            let flow = flow()
            await flow.begin()
            XCTAssertEqual(flow.page, .asking)
            XCTAssertEqual(flow.doubt, .backup)
            XCTAssertNil(flow.choice.offer)
            flow.answer(allMine: allMine)
            await flow.begin()
            XCTAssertEqual(flow.page, .choose)
            XCTAssertEqual(flow.choice.chosenWords.isEmpty, !allMine)
            XCTAssertEqual(flow.choice.chosenPhotos.isEmpty, !allMine, "Whose photos these are isn't known either")
        }
        XCTAssertEqual(answers, [false, true])
    }

    func testAnUnreadLibraryOffersNothing() async {
        isReadable = false
        let flow = flow()
        await flow.begin()
        XCTAssertEqual(flow.page, .unread)
        XCTAssertFalse(flow.mayGoOn)
        isReadable = true
        await flow.read()
        XCTAssertEqual(flow.page, .choose)
        XCTAssertEqual(flow.choice.chosenPhotos.count, 3)
    }

    // MARK: The library changes

    func testAChangeAfterwardsSendsNothingAndKeepsWhatWasTakenOut() async {
        let flow = flow()
        await flow.begin()
        flow.toggle(word: "w-p1")
        flow.toggle(photo: "p3")
        await flow.next()
        texts["p2"] = "Second, better"
        await flow.create()
        XCTAssertEqual(flow.page, .choose)
        XCTAssertTrue(flow.hasNewWords)
        XCTAssertNil(flow.round)
        XCTAssertEqual(flow.choice.chosenPhotos, ["p1", "p2"])
        XCTAssertEqual(flow.choice.chosenWords.map(\.text), ["About all of it", "Second, better"])
        assertNothingWasSent()
    }

    func testAChangeWhileTheChapterIsMadeLeavesItEmpty() async throws {
        for hasWords in [true, false] {
            texts = hasWords ? ["p1": "First"] : [:]
            var asked = 0
            whileAsked = {
                asked += 1
                if asked == 2 { self.texts["p3"] = "New" }
            }
            let flow = await confirmed()
            await flow.create()
            XCTAssertEqual(flow.page, .choose)
            XCTAssertTrue(flow.stands)
            XCTAssertEqual(cloud.sent.count, 0)
            flow.cancel()
            XCTAssertEqual(flow.page, .notAdded, "An empty chapter isn't left without a word")
            XCTAssertFalse(flow.isDone)
            await flow.remove()
            XCTAssertTrue(flow.isDone)
            XCTAssertTrue(server.isStopped)
        }
    }

    // MARK: Rounds

    func testMoreThanOneStepHoldsWaitsForThePersonEachTime() async throws {
        photos = (1...130).map { "p\($0)" }
        texts = ["p1": "Same", "p61": "Same", "c": "Start"]
        let flow = await confirmed()
        XCTAssertEqual(flow.round?.photos.count, 60)
        XCTAssertEqual(flow.round?.words, ["w-p1", "w-c"])
        await flow.create()
        XCTAssertEqual(flow.page, .ready)
        XCTAssertEqual(flow.left, 70)
        XCTAssertEqual(cloud.sent.count, 1)
        XCTAssertEqual(prepared.count, 1, "Nothing goes on by itself")
        XCTAssertFalse(flow.mayRemove)

        await flow.addMore()
        XCTAssertEqual(flow.page, .confirm)
        XCTAssertEqual(flow.left, 10)
        flow.back()
        XCTAssertEqual(flow.page, .ready)
        XCTAssertEqual(flow.left, 70)
        await flow.addMore()
        await flow.create()
        await flow.addMore()
        await flow.create()
        XCTAssertEqual(flow.page, .ready)
        XCTAssertEqual(flow.left, 0)
        XCTAssertEqual(chapters.count, 1)
        let chapter = try await reading()
        XCTAssertEqual(chapter.photos.count, 130)
        XCTAssertEqual(chapter.entries.map(\.text).sorted(), ["Same", "Same", "Start"])
    }

    func testAPhotoThatCannotBeLoadedStaysOutAndIsNamed() async throws {
        size = { $0 == "p1" ? nil : 1_000 }
        let flow = await confirmed()
        XCTAssertEqual(flow.choice.failed, ["p1"])
        XCTAssertEqual(flow.round?.photos, ["p2", "p3"])
        XCTAssertEqual(flow.round?.words, ["w-c", "w-p2"], "Its words don't go without it")
        await flow.create()
        XCTAssertEqual(flow.left, 1)
        await flow.addMore()
        XCTAssertEqual(flow.page, .ready)
        size = { _ in 1_000 }
        await flow.addMore()
        XCTAssertEqual(flow.choice.failed, [])
        await flow.create()
        let chapter = try await reading()
        XCTAssertEqual(chapter.photos.count, 3)
        XCTAssertEqual(chapter.entries.count, 3)
    }

    // MARK: Calling it off

    func testCancelWhilePreparingGoesBackAndSendsNothing() async {
        let flow = flow()
        await flow.begin()
        whilePreparing = {
            XCTAssertEqual(flow.page, .preparing(done: 0, total: 3))
            flow.cancel()
        }
        await flow.next()
        XCTAssertEqual(flow.page, .choose)
        XCTAssertFalse(flow.isDone)
        flow.cancel()
        XCTAssertTrue(flow.isDone)
        assertNothingWasSent()
    }

    func testClosingThePageStopsWhatWasNotSent() async {
        let flow = await confirmed()
        whileAsked = { flow.close() }
        await flow.create()
        assertNothingWasSent()
        await flow.create()
        assertNothingWasSent()
    }

    func testCancelAfterTheChapterWasMadeSaysSoAndCanGoOnInIt() async throws {
        let flow = await confirmed()
        var asked = 0
        whileAsked = {
            asked += 1
            if asked == 2 { flow.cancel() }
        }
        await flow.create()
        XCTAssertEqual(flow.page, .notAdded)
        XCTAssertTrue(flow.mayRemove)
        XCTAssertEqual(cloud.sent.count, 0)
        flow.tryAgain()
        XCTAssertEqual(flow.page, .confirm)
        await flow.create()
        XCTAssertEqual(flow.page, .ready)
        XCTAssertEqual(chapters.count, 1)
        XCTAssertEqual(server.contents.count, 9)
    }

    // MARK: iCloud doesn't answer, or says no

    func testAnUnansweredSetupOffersLookAndRemove() async {
        cloud.deliveries = [.answerLost]
        let flow = await confirmed()
        await flow.create()
        XCTAssertEqual(flow.page, .unfinished)
        XCTAssertEqual(interrupted().map(\.isEmpty), [true])
        let steps = cloud.steps
        await flow.check()
        XCTAssertEqual(flow.page, .unfinished)
        XCTAssertEqual(cloud.steps, steps, "Looking sends nothing")
        await flow.remove()
        XCTAssertTrue(flow.isDone)
        XCTAssertEqual(interrupted(), [])
    }

    func testASetupThatStandsAfterAllWaitsForThePerson() async {
        cloud.deliveries = [.now, .now, .answerLost]
        let flow = await confirmed()
        await flow.create()
        XCTAssertEqual(flow.page, .unfinished)
        await flow.check()
        XCTAssertEqual(flow.page, .confirm)
        XCTAssertTrue(flow.stands)
        XCTAssertEqual(cloud.sent.count, 0)
        await flow.create()
        XCTAssertEqual(flow.page, .ready)
        XCTAssertEqual(chapters.count, 1)
    }

    func testAnUnansweredPostIsNotCalledSentOrLost() async throws {
        cloud.deliveries = [.now, .now, .now, .answerLost]
        cloud.meanwhile = { if self.cloud.sent.count == 2 { self.server.isReachable = false } }
        let flow = await confirmed()
        await flow.create()
        XCTAssertEqual(flow.page, .notKnown)
        XCTAssertFalse(flow.hasLanded)
        XCTAssertEqual(interrupted().map(\.isEmpty), [false])
        await flow.check()
        XCTAssertEqual(flow.page, .notKnown)
        server.isReachable = true
        await flow.check()
        XCTAssertEqual(flow.page, .ready)
        XCTAssertEqual(cloud.sent.count, 2, "The post once, and what settles it")
        let chapter = try await reading()
        XCTAssertEqual(chapter.photos.count, 3)
    }

    /// Nobody knows whether something of the person's is in it by now.
    func testTheChapterIsNotTakenAwayWhileThePostIsNotKnown() async {
        cloud.deliveries = [.now, .now, .now, .never]
        cloud.meanwhile = { if self.cloud.sent.count == 2 { self.server.isReachable = false } }
        let flow = await confirmed()
        await flow.create()
        XCTAssertEqual(flow.page, .notKnown)
        XCTAssertFalse(flow.mayRemove)
        let steps = cloud.steps
        await flow.remove()
        XCTAssertEqual(flow.page, .notKnown)
        XCTAssertFalse(flow.isRemoving)
        XCTAssertFalse(flow.isDone)
        XCTAssertEqual(cloud.steps, steps, "Nothing was asked of iCloud")
        server.isReachable = true
        XCTAssertFalse(server.isStopped)
        await flow.check()
        XCTAssertEqual(flow.page, .notAdded)
        XCTAssertTrue(flow.mayRemove, "The look has shown that nothing is in it")
        await flow.remove()
        XCTAssertTrue(flow.isDone)
        XCTAssertTrue(server.isStopped)
    }

    func testARefusedPostLeavesTheWayOpen() async {
        let flow = await confirmed()
        cloud.answering = { _ in FriendAnswer(records: [:], whole: .storageFull) }
        cloud.deliveries = [.now, .now, .now, .never]
        await flow.create()
        XCTAssertNotEqual(flow.page, .ready)
        XCTAssertEqual(flow.trouble, .storageFull)
        XCTAssertEqual(server.contents.count, 3)
    }

    /// The empty chapter stands by then, so nothing says it wasn't created.
    func testAFullICloudLeavesAChapterThatIsNotDenied() async throws {
        let flow = await confirmed()
        cloud.answering = { _ in FriendAnswer(records: [:], whole: .storageFull) }
        cloud.deliveries = [.now, .now, .now, .never]
        await flow.create()
        XCTAssertEqual(flow.trouble, .storageFull)
        let chapter = try await reading()
        XCTAssertNotNil(chapter.title)
        XCTAssertTrue(flow.isNothingThere)
        XCTAssertFalse(flow.isNotCreated)
        XCTAssertTrue(flow.mayRemove)
    }

    /// Words alone aren't called photos, also when written later.
    func testAnInterruptedSendSaysWhetherPhotosAreInIt() throws {
        let zone = try XCTUnwrap(FriendChapterZone(zoneOwnerName: "_me"))
        let photo = FriendPhotoID.newGroup([.taken("20261129T101200")], period: String(repeating: "a", count: 32))[0].name
        for name in [photo, FriendRecordName.newEntry()] {
            let note = FriendAction(.post, in: zone, person: "_me", records: [name])
            let start = FriendInterruptedStart.all(in: .init(actions: [note], unreadable: 0))
            XCTAssertEqual(start.map(\.hasPhotos), [name == photo])
            XCTAssertEqual(start.map(\.isEmpty), [false])
        }
    }

    func testAnotherAccountMakesNothing() async {
        cloud.me = "_other"
        let flow = await confirmed()
        await flow.create()
        XCTAssertEqual(flow.page, .notAdded)
        XCTAssertFalse(flow.stands)
        XCTAssertTrue(flow.isNotCreated)
        assertNothingWasSent()
    }

    private func interrupted() -> [FriendInterruptedStart] {
        ((try? journal.contents()).map { FriendInterruptedStart.all(in: $0) }) ?? []
    }

    // MARK: What the first review found

    func testALaterReadThatFailsLosesNothingThatWasChosen() async {
        photos = (1...70).map { "p\($0)" }
        let flow = await confirmed()
        await flow.create()
        await flow.addMore()
        isReadable = false
        await flow.create()
        XCTAssertEqual(flow.page, .unread)
        flow.cancel()
        XCTAssertEqual(flow.page, .ready)
        XCTAssertEqual(flow.left, 10)
        isReadable = true
        await flow.addMore()
        await flow.create()
        XCTAssertEqual(flow.left, 0)
    }

    func testAFailedReadAfterTheChapterWasMadeLeadsBackToTheChoice() async {
        let flow = await confirmed()
        var asked = 0
        whileAsked = {
            asked += 1
            if asked == 2 { self.isReadable = false }
        }
        await flow.create()
        XCTAssertEqual(flow.page, .unread)
        flow.cancel()
        XCTAssertEqual(flow.page, .notAdded)
        flow.tryAgain()
        XCTAssertEqual(flow.page, .choose)
        XCTAssertEqual(flow.choice.chosenPhotos, ["p1", "p2", "p3"])
        XCTAssertTrue(flow.mayGoOn)
    }

    func testNothingAddedIsOnlySaidWhileItIsCertain() async {
        let flow = await confirmed()
        XCTAssertTrue(flow.isNothingThere)
        await flow.create()
        XCTAssertFalse(flow.isNothingThere)
    }

    func testAFailedReadIsNoChange() async {
        let flow = await confirmed()
        isReadable = false
        await flow.create()
        XCTAssertFalse(flow.hasNewWords)
        isReadable = true
        await flow.read()
        XCTAssertEqual(flow.page, .choose)
        XCTAssertFalse(flow.hasNewWords, "Every word is the same")
    }

    func testARemovalWithoutAnAnswerIsNeverLeftWithoutAWord() async {
        for arrives in [true, false] {
            let flow = await confirmed()
            var asked = 0
            whileAsked = {
                asked += 1
                if asked == 2 { flow.cancel() }
            }
            await flow.create()
            XCTAssertEqual(flow.page, .notAdded)
            cloud.deliveries = [arrives ? .answerLost : .never]
            await flow.remove()
            XCTAssertEqual(flow.page, .unfinished)
            XCTAssertFalse(flow.isDone)
            await flow.check()
            XCTAssertEqual(flow.page, .unfinished, "Looking finds no note of it")
            XCTAssertFalse(flow.isDone)
            flow.tryAgain()
            XCTAssertEqual(flow.page, .unfinished, "Nothing goes into a chapter that may still vanish")
            await flow.remove()
            XCTAssertTrue(flow.isDone)
            XCTAssertTrue(server.isStopped)
        }
    }
}
