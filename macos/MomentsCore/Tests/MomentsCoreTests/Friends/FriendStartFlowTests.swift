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
            mustAsk: { self.mustAsk },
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
                    zone: nil, account: self.me, journal: self.journal, writing: self.writing, source: { _ in self.cloud },
                    host: { _ in self.cloud }, sink: { _ in self.cloud }, link: { _ in URL(string: "https://example.com/link") }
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
}
