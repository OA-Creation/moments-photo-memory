import Foundation
import XCTest
@testable import MomentsCore

/// The page of all that a person wrote: whatever is kept on the device is
/// seen there, it says only what is known, it sends no words, and only the
/// words the person let go of are gone.
@MainActor
final class MyWordsModelTests: XCTestCase {
    private static let zoneName = "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE"
    private let anna = "_anna", starter = "_starter"
    private var root: URL!
    private var server: FriendTestServer!
    private var cloud: FriendTestCloud!
    private var memory = MyWritingMemory()
    private var writing: MyWriting!
    private var journal: FriendJournal!
    private var sender: FriendSender<FriendTestCloud, FriendTestCloud>!
    private var shelf: FriendChaptersModel!
    private var reading: FriendReadingModel?
    private var isDiskFull = false
    private var isLocked = false
    private var isInChapter = true

    private var zone: FriendChapterZone { FriendChapterZone(zoneName: Self.zoneName, zoneOwnerName: starter, database: .sharedDatabase)! }
    private var place: MyWriting.Place { MyWriting.Place(chapterID: Self.zoneName) }
    private var card: FriendShelfCard {
        FriendShelfCard(zone: zone, title: "Autumn", photos: 1, cover: nil, people: [], isMine: false, someoneAsks: false)
    }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("MyWordsModelTests-\(UUID().uuidString)")
        server = FriendTestServer(owner: starter, members: [anna])
        for person in [starter, anna] {
            server.send(.init(sender: starter, saves: [
                .init(type: "Trip", name: FriendRecordName.writer(account: person, zoneName: Self.zoneName), tag: nil,
                      fields: ["name": .string(FriendWriting.admitted().stored)])
            ]))
        }
        cloud = FriendTestCloud(server, me: anna)
        shelf = FriendChaptersModel()
        shelf.use(FriendChaptersTools(
            canAsk: false,
            read: { [unowned self] _ in FriendShelfRead(cards: self.isInChapter ? [self.card] : [], isWhole: true) },
            requests: { [] }, forget: { _ in }, open: { _ in .somethingElse }, accept: { _ in .somethingElse },
            ask: { _ in .outdated }, picture: { _, _ in nil }
        ))
        await shelf.refresh()
        start()
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    // MARK: Helpers

    /// The app starts, also after it was killed.
    private func start() {
        reading = nil
        memory = MyWritingMemory()
        var disk = MyWritingDisk.live
        let (write, read, remove) = (disk.write, disk.read, disk.remove)
        disk.write = { [weak self] data, file in
            if MainActor.assumeIsolated({ self?.isDiskFull == true }) { throw CocoaError(.fileWriteOutOfSpace) }
            try write(data, file)
        }
        disk.remove = { [weak self] file in
            if MainActor.assumeIsolated({ self?.isDiskFull == true }) { throw CocoaError(.fileWriteOutOfSpace) }
            try remove(file)
        }
        disk.read = { [weak self] file in
            if MainActor.assumeIsolated({ self?.isLocked == true }) { throw CocoaError(.fileReadNoPermission) }
            return try read(file)
        }
        writing = MyWriting(root: root.appendingPathComponent("words"), accountID: anna, disk: disk, memory: memory)
        journal = FriendJournal(root: root.appendingPathComponent("journal"), accountID: anna)
        sender = FriendSender(zone: zone, account: anna, journal: journal, writing: writing, source: cloud, sink: cloud)
    }

    private func open() -> MyWordsModel {
        MyWordsModel(
            tools: MyWordsTools(writing: writing, journal: journal, sender: { [unowned self] zone in zone == self.zone ? self.sender : nil }),
            shelf: shelf, page: { [unowned self] in self.reading }
        )
    }

    private func openChapter() async throws -> FriendReadingModel {
        let sender = sender!
        let model = FriendReadingModel(card: card, tools: FriendReadingTools(
            read: { try await sender.read().reading }, names: { [:] }, picture: { _ in nil }, keepOnly: { _ in }, close: {}, sender: sender
        ))
        reading = model
        await model.refresh()
        try await rest(model)
        return model
    }

    private func rest(_ model: FriendReadingModel) async throws {
        try await wait(until: "the page has done its work") { model.writing?.isWorking != true }
    }

    /// Typed in the chapter, and "Add" was pressed.
    private func send(_ text: String, _ deliveries: [FriendTestServer.Delivery] = [], in model: FriendReadingModel) async throws {
        model.writing?.write(at: nil)
        cloud.deliveries = deliveries
        let editor = try XCTUnwrap(model.writing?.editor)
        editor.text = text
        await editor.send()?.value
        try await rest(model)
        model.writing?.closeEditor()
    }

    private func keep(_ text: String, _ outcome: Bool?, id: String = UUID().uuidString, in chapter: String? = nil, at time: Double = 0) throws {
        let submission = UUID().uuidString
        try writing.keepSubmission(
            text, submissionID: submission, id: id, place: .init(chapterID: chapter ?? Self.zoneName), now: Date(timeIntervalSince1970: time)
        )
        if let outcome { try writing.settle(submissionID: submission, id: id, wasAdded: outcome) }
    }

    private var onServer: [String] {
        server.contents.values.filter { $0.record.type == "Memory" }.compactMap { $0.record.fields["text"]?.stringValue }.sorted()
    }

    /// If the app ended now.
    private func onDisk() throws -> [String] {
        try MyWriting(root: root.appendingPathComponent("words"), accountID: anna, memory: MyWritingMemory())
            .contents().entries.flatMap { $0.submissions.map(\.text) + [$0.draft?.text].compactMap { $0 } }.sorted()
    }

    private func files() throws -> [URL] {
        try FileManager.default.subpathsOfDirectory(atPath: root.appendingPathComponent("words").path)
            .map { root.appendingPathComponent("words").appendingPathComponent($0) }.filter { !$0.hasDirectoryPath && !$0.pathExtension.isEmpty }
    }

    private func row(_ text: String, in model: MyWordsModel) throws -> MyWordsModel.Row {
        try XCTUnwrap((model.open + model.added + model.kept).first { $0.text == text }, text)
    }

    // MARK: What it shows

    func testEveryWordingStandsWhereItBelongs() async throws {
        let chapter = try await openChapter()
        try await send("Red leaves", in: chapter)
        chapter.writing?.write(at: nil)
        chapter.writing?.editor?.text = "Half a sen"
        chapter.writing?.closeEditor()
        try keep("Tried", false)
        let model = open()
        XCTAssertEqual(Set(model.open.map(\.text)), ["Half a sen", "Tried"])
        XCTAssertEqual(try row("Half a sen", in: model).state, .draft)
        XCTAssertEqual(try row("Tried", in: model).state, .notAdded)
        XCTAssertEqual(model.added.map(\.text), ["Red leaves"])
        XCTAssertEqual(model.kept, [])
        XCTAssertEqual(model.chapter(of: model.added[0])?.title, "Autumn")
        XCTAssertFalse(model.isUnread || model.mayMissSome || model.isEmpty)
    }

    func testBothVersionsOfAChangeAreThereLastWrittenFirst() throws {
        try keep("First", true, id: "a", at: 1)
        try keep("Second", true, id: "a", at: 2)
        try keep("Elsewhere", true, at: 3)
        XCTAssertEqual(open().added.map(\.text), ["Elsewhere", "Second", "First"])
    }

    func testWordsSetAsideAndACopyFromADeletionStay() async throws {
        try keep("Set aside", false, id: "a")
        try writing.keepUnsent(id: "a", isSetAside: true)
        try writing.keepCopy("Deleted there", place: place, record: "r", writtenAt: Date())
        let model = open()
        XCTAssertEqual(model.open, [])
        XCTAssertEqual(model.kept.map(\.text), ["Set aside"])
        XCTAssertEqual(model.added.map(\.text), ["Deleted there"])
    }

    func testAfterLeavingTheWordsStayWithoutAName() async throws {
        try keep("Red leaves", true)
        try keep("Tried", false)
        isInChapter = false
        await shelf.refresh()
        let model = open()
        XCTAssertNil(model.chapter(of: model.added[0]))
        XCTAssertFalse(model.mayGoOn(try row("Tried", in: model)))
        XCTAssertTrue(model.mayDiscard(try row("Tried", in: model)))
    }

    func testDamagedFilesAreCountedAndStay() throws {
        try keep("Fine", true)
        try keep("Broken", true)
        let broken = try XCTUnwrap(files().first { try String(contentsOf: $0, encoding: .utf8).contains("Broken") })
        try Data("{".utf8).write(to: broken)
        let model = open()
        XCTAssertEqual(model.damaged, 1)
        XCTAssertEqual(model.added.map(\.text), ["Fine"])
        XCTAssertEqual(try Data(contentsOf: broken), Data("{".utf8))
        XCTAssertTrue(writing.hasAnything)
    }

    func testWhatCannotBeReadIsNotCalledEmpty() throws {
        XCTAssertFalse(writing.hasAnything)
        XCTAssertFalse(open().isUnread)
        try keep("Fine", true)
        isLocked = true
        let model = open()
        XCTAssertTrue(model.isUnread)
        XCTAssertTrue(writing.hasAnything)
        XCTAssertThrowsError(try model.exportText { _ in "" })
        XCTAssertEqual(model.notice, .failed)
        isLocked = false
        model.load()
        XCTAssertFalse(model.isUnread)
        isLocked = true
        model.load()
        XCTAssertEqual(model.added.map(\.text), ["Fine"], "What was shown stays")
    }

    func testVeryManyAndVeryLong() throws {
        let long = String(repeating: "Long. ", count: 20_000)
        try keep(long, true, id: "long", at: 1_000)
        for index in 0 ..< 300 { try keep("Words \(index)", true, id: "n\(index)", at: Double(index)) }
        let model = open()
        XCTAssertEqual(model.added.count, 301)
        XCTAssertEqual(model.added.first?.text, long)
        XCTAssertTrue(try model.exportText { _ in "" }.contains(long))
    }

    func testNothingOfAnAccountStaysAfterItsPageClosed() throws {
        try keep("Hers", true)
        let model = open()
        model.close()
        writing.close()
        model.load()
        XCTAssertTrue(model.isEmpty)
        XCTAssertFalse(writing.hasAnything)
        XCTAssertEqual(try onDisk(), ["Hers"])
    }

    // MARK: Letting go

    func testOnlyTheChosenWordsGoForGood() throws {
        try keep("There", true, id: "a", at: 1)
        try keep("Changed", false, id: "a", at: 2)
        try writing.keepDraft("Newest", id: "a", place: place)
        try keep("Other", false)
        let model = open()
        model.discard(try row("Newest", in: model))
        XCTAssertEqual(try onDisk(), ["Changed", "Other", "There"])
        model.discard(try row("Changed", in: model))
        XCTAssertEqual(try onDisk(), ["Other", "There"])
        XCTAssertNil(model.notice)
        start()
        XCTAssertEqual(open().open.map(\.text), ["Other"], "They came back")
    }

    func testAnOlderWordingDoesNotAskInstead() throws {
        try keep("First try", false, id: "a", at: 1)
        try keep("Second try", false, id: "a", at: 2)
        try writing.keepDraft("Third", id: "a", place: place)
        let model = open()
        XCTAssertEqual(model.open.map(\.text), ["Third"])
        model.discard(model.open[0])
        XCTAssertEqual(model.open, [])
        XCTAssertEqual(model.kept.map(\.text), ["Second try", "First try"])
        // Letting go of an older one leaves the newest as it is.
        try keep("Fourth", false, id: "a", at: 4)
        model.load()
        model.discard(try row("First try", in: model))
        XCTAssertEqual(model.open.map(\.text), ["Fourth"])
        XCTAssertEqual(model.kept.map(\.text), ["Second try"])
    }

    func testAPendingSaveDoesNotBringThemBack() async throws {
        final class Field: MyWritingField { var isInUse = true }
        let field = Field()
        writing.take("one", for: field)
        _ = writing.type("Away", id: "one", by: field, place: place, record: nil, replacing: nil, follows: nil)
        field.isInUse = false
        XCTAssertEqual(try onDisk(), [], "Nothing has saved them yet")
        let model = open()
        model.discard(try row("Away", in: model))
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(try onDisk(), [])
        XCTAssertTrue(model.isEmpty)
    }

    func testAddedWordsAreNeverLetGo() throws {
        try keep("There", true)
        let model = open()
        XCTAssertFalse(model.mayDiscard(model.added[0]))
        model.discard(model.added[0])
        try writing.discard("There", id: model.added[0].entryID)
        XCTAssertEqual(try onDisk(), ["There"])
    }

    func testWordsInAFieldOrChangedMeanwhileStay() async throws {
        let chapter = try await openChapter()
        chapter.writing?.write(at: nil)
        let editor = try XCTUnwrap(chapter.writing?.editor)
        editor.text = "Being written"
        let model = open()
        let shown = try row("Being written", in: model)
        XCTAssertFalse(model.mayDiscard(shown) || model.mayGoOn(shown))
        model.discard(shown)
        editor.text = "Being written now"
        chapter.writing?.closeEditor()
        model.discard(shown)
        XCTAssertEqual(model.open.map(\.text), ["Being written now"])
        XCTAssertEqual(try onDisk(), ["Being written now"])
    }

    func testAFullDiskLetsNothingGo() throws {
        try keep("Tried", false)
        let model = open()
        isDiskFull = true
        model.discard(model.open[0])
        XCTAssertEqual(model.notice, .failed)
        XCTAssertEqual(model.open.map(\.text), ["Tried"])
        isDiskFull = false
        model.discard(model.open[0])
        XCTAssertNil(model.notice)
        XCTAssertTrue(model.isEmpty)
    }

    func testTheOpenChapterAndASecondPageFollow() async throws {
        try keep("Tried", false)
        let chapter = try await openChapter()
        XCTAssertEqual(chapter.writing?.unsent.map(\.text), ["Tried"])
        let model = open(), second = open()
        model.discard(model.open[0])
        XCTAssertEqual(chapter.writing?.unsent, [])
        XCTAssertTrue(second.isEmpty)
        // The other one still held its row.
        second.discard(MyWordsModel.Row(
            entryID: "gone", text: "Tried", place: place, state: .notAdded, writtenAt: Date(), isSettled: false, mayGoOn: true
        ))
        XCTAssertNil(second.notice)
    }

    // MARK: Finding out

    func testCheckingTellsThatTheyAreThere() async throws {
        try await send("Red leaves", [.answerLost, .never], in: try await openChapter())
        start()
        let model = open()
        let shown = try row("Red leaves", in: model)
        XCTAssertEqual(shown.state, .unanswered)
        XCTAssertFalse(model.mayDiscard(shown) || model.mayGoOn(shown))
        server.isReachable = false
        await model.check(shown)
        XCTAssertEqual(model.notice, .offline)
        XCTAssertEqual(try row("Red leaves", in: model).state, .unanswered)
        server.isReachable = true
        await model.check(shown)
        XCTAssertNil(model.notice)
        XCTAssertEqual(model.added.map(\.text), ["Red leaves"])
        XCTAssertEqual(onServer, ["Red leaves"])
    }

    func testCheckingTellsThatTheyNeverCameAndSendsNothing() async throws {
        let chapter = try await openChapter()
        try await send("Red leaves", [.never, .never], in: chapter)
        let model = open()
        XCTAssertEqual(try row("Red leaves", in: model).state, .unanswered)
        // The chapter is open under the page and shows it, too.
        await model.check(try row("Red leaves", in: model))
        XCTAssertEqual(try row("Red leaves", in: model).state, .notAdded)
        XCTAssertEqual(chapter.writing?.unsent.map(\.state), [.notAdded])
        XCTAssertEqual(onServer, [])
    }

    func testUnansweredWordsOfAClosedChapterCanGo() async throws {
        try await send("Red leaves", [.never, .never], in: try await openChapter())
        start()
        let model = open()
        isInChapter = false
        await shelf.refresh()
        let shown = try row("Red leaves", in: model)
        XCTAssertEqual(shown.state, .unanswered)
        XCTAssertTrue(model.mayDiscard(shown))
        model.discard(shown)
        XCTAssertTrue(model.isEmpty)
        XCTAssertEqual(try onDisk(), [])
        // They came back by the link: nothing is stuck, nothing appears.
        let chapter = try await openChapter()
        XCTAssertEqual(chapter.writing?.unsent, [])
        try await send("New", in: chapter)
        XCTAssertEqual(onServer, ["New"])
    }

    /// A change of words: that its record stands there proves nothing, and
    /// nobody has the words to compare any more.
    func testAnUnansweredChangeOfAClosedChapterCanGo() async throws {
        let first = try await openChapter()
        try await send("Red leaves", in: first)
        first.writing?.edit(try XCTUnwrap(first.page?.opening.first))
        cloud.deliveries = [.never, .never]
        let editor = try XCTUnwrap(first.writing?.editor)
        editor.text = "Yellow leaves"
        await editor.send()?.value
        try await rest(first)
        start()
        let model = open()
        isInChapter = false
        await shelf.refresh()
        model.discard(try row("Yellow leaves", in: model))
        XCTAssertEqual(try onDisk(), ["Red leaves"])
        // A damaged file of some other words changes nothing about that.
        let folder = try XCTUnwrap(files().first).deletingLastPathComponent()
        try Data("{".utf8).write(to: folder.appendingPathComponent("other.json"))
        // They came back by the link.
        let chapter = try await openChapter()
        try await send("New", in: chapter)
        XCTAssertEqual(onServer, ["New", "Red leaves"])
        XCTAssertEqual(try journal.contents().actions, [])
    }

    /// "Red" was there, then "Blue"; going back to "Red" didn't work.
    func testATryWithAnEarlierWordingIsNotSettled() async throws {
        try keep("Red", true, id: "one", at: 1)
        try keep("Blue", true, id: "one", at: 2)
        try keep("Red", false, id: "one", at: 3)
        let model = open()
        XCTAssertEqual(model.open.map(\.text), ["Red"])
        XCTAssertEqual(model.open.map(\.state), [.notAdded])
        XCTAssertEqual(model.added.map(\.text), ["Blue"])
        XCTAssertTrue(model.mayGoOn(model.open[0]) && model.mayDiscard(model.open[0]))
        model.discard(model.open[0])
        XCTAssertEqual(try onDisk(), ["Blue", "Red"], "What was added stays")
        XCTAssertEqual(model.open, [])
    }

    /// A late word is let go while the words before it are on their way.
    func testLettingALateWordGoLeavesTheUnansweredOnes() throws {
        try writing.keepDraft("Red leaves now", id: "one", place: place)
        try writing.keepSubmission("Red leaves", submissionID: "sent", id: "one", place: place)
        let model = open()
        model.discard(try row("Red leaves now", in: model))
        try writing.settle(submissionID: "sent", id: "one", wasAdded: false)
        XCTAssertEqual(open().open.map(\.text), ["Red leaves"], "The person never left it at that")
    }

    func testLookingOverTheOpenChapterSaysThatItIsOffline() async throws {
        try await send("Red leaves", [.never, .never], in: try await openChapter())
        server.isReachable = false
        let model = open()
        await model.check(try row("Red leaves", in: model))
        XCTAssertEqual(model.notice, .offline)
    }

    func testUnreadableNotesCallNothingSettled() throws {
        try keep("Maybe", nil)
        XCTAssertEqual(open().open.map(\.state), [.notKnown], "No note, so they can't appear any more")
        let notes = root.appendingPathComponent("journal")
        try journal.begin(FriendAction(.stop, in: zone, person: anna))
        for file in try FileManager.default.subpathsOfDirectory(atPath: notes.path) where file.hasSuffix(".json") {
            try Data("{".utf8).write(to: notes.appendingPathComponent(file))
        }
        XCTAssertTrue(open().mayMissSome)
    }

    // MARK: Going on

    func testGoingOnOpensTheFieldAndTheySendOnlyByTheButton() async throws {
        try keep("Tried", false, id: "a")
        try keep("Aside", false, id: "b")
        try writing.keepUnsent(id: "b", isSetAside: true)
        try writing.keepDraft("Draft", id: "c", place: place)
        let model = open()
        for text in ["Tried", "Aside", "Draft"] {
            let shown = try row(text, in: model)
            XCTAssertTrue(model.mayGoOn(shown), text)
            let chapter = try await openChapter()
            chapter.goOn(with: shown)
            let editor = try XCTUnwrap(chapter.writing?.editor, text)
            XCTAssertEqual(editor.text, text)
            XCTAssertFalse(onServer.contains(text))
            await editor.send()?.value
            try await rest(chapter)
            XCTAssertTrue(onServer.contains(text), text)
            chapter.close()
        }
        model.load()
        XCTAssertEqual(Set(model.added.map(\.text)), ["Tried", "Aside", "Draft"])
        XCTAssertEqual(model.open + model.kept, [])
        XCTAssertEqual(onServer.count, 3)
    }

    func testGoingOnWaitsUntilTheChapterWasRead() async throws {
        try keep("Tried", false)
        let shown = open().open[0]
        let chapter = FriendReadingModel(card: card, tools: FriendReadingTools(
            read: { [sender] in try await sender!.read().reading }, names: { [:] }, picture: { _ in nil }, keepOnly: { _ in }, close: {},
            sender: sender
        ))
        chapter.goOn(with: shown)
        XCTAssertNil(chapter.writing?.editor)
        await chapter.refresh()
        XCTAssertEqual(chapter.writing?.editor?.text, "Tried")
        chapter.writing?.closeEditor()
        await chapter.refresh()
        XCTAssertNil(chapter.writing?.editor, "It opened by itself")
    }

    func testWordsLeftHereAreOfferedAgainOnceTheirFieldOpened() async throws {
        try keep("Aside", false, id: "b")
        try writing.keepUnsent(id: "b", isSetAside: true)
        let shown = open().kept[0]
        let chapter = try await openChapter()
        chapter.goOn(with: shown)
        chapter.writing?.closeEditor()
        writing.save()
        start()
        XCTAssertEqual(open().open.map(\.text), ["Aside"])
        XCTAssertEqual(onServer, [])
    }

    func testGoingOnWithWhatChangedMeanwhileOpensNothing() async throws {
        try keep("Tried", false, id: "a")
        let shown = open().open[0]
        try writing.discard("Tried", id: "a")
        let chapter = try await openChapter()
        chapter.goOn(with: shown)
        XCTAssertNil(chapter.writing?.editor)
    }

    // MARK: Taking a copy

    func testTheTextHoldsOnlyOnesOwnWordsAndTheTimes() throws {
        try keep("Second", true, at: 200)
        try keep("First", false, at: 100)
        try keep("No chapter any more", true, in: "moments-friends-v1-gone", at: 300)
        let text = try open().exportText { "at \(Int($0.timeIntervalSince1970))" }
        XCTAssertEqual(text, "at 100\nFirst\n\nat 200\nSecond\n\nat 300\nNo chapter any more\n")
    }

    // MARK: Other unfinished things

    func testOtherUnfinishedThingsAreSaidWhileTheChapterIsThere() async throws {
        try journal.begin(FriendAction(.approve, in: zone, person: starter))
        let model = open()
        XCTAssertEqual(model.unfinished.map(\.kind), [.other])
        isInChapter = false
        await shelf.refresh()
        XCTAssertEqual(model.unfinished, [])
    }
}
