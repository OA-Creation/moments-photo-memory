import Foundation
import XCTest
@testable import MomentsCore

/// Whatever a person typed is on their device before it is sent and after
/// anything that can go wrong; the page says only what is known; nothing goes
/// out twice.
@MainActor
final class FriendWritingModelTests: XCTestCase {
    private typealias Server = FriendTestServer
    private static let zoneName = "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE"
    private let anna = "_anna", starter = "_starter"
    private var root: URL!
    private var server: Server!
    private var cloud: FriendTestCloud!
    private var senders: [String: FriendSender<FriendTestCloud, FriendTestCloud>] = [:]
    private var isDiskFull = false
    /// The journal can't end a note.
    private var isJournalStuck = false
    /// What the app holds until it ends.
    private var memory = MyWritingMemory()
    private var isPageOffline = false
    private var photo: FriendPhotoID!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("FriendWritingModelTests-\(UUID().uuidString)")
        server = Server(owner: starter, members: [anna])
        for person in [starter, anna] {
            server.send(.init(sender: starter, saves: [
                .init(type: "Trip", name: FriendRecordName.writer(account: person, zoneName: Self.zoneName), tag: nil,
                      fields: ["name": .string(FriendWriting.admitted().stored)])
            ]))
        }
        cloud = FriendTestCloud(server, me: anna)
        photo = try await addPhoto(by: starter)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    // MARK: Helpers

    private func zone(_ person: String) -> FriendChapterZone {
        FriendChapterZone(zoneName: Self.zoneName, zoneOwnerName: starter, database: person == starter ? .privateDatabase : .sharedDatabase)!
    }

    private func words(_ device: String, _ person: String, memory: MyWritingMemory? = nil) -> MyWriting {
        var disk = MyWritingDisk.live
        let write = disk.write
        disk.write = { [weak self] data, file in
            if MainActor.assumeIsolated({ self?.isDiskFull == true }) { throw CocoaError(.fileWriteOutOfSpace) }
            try write(data, file)
        }
        return MyWriting(root: root.appendingPathComponent("words-\(device)"), accountID: person, disk: disk, memory: memory ?? self.memory)
    }

    /// One in each app, as in the host.
    private func sender(_ person: String, device: String = "phone") -> FriendSender<FriendTestCloud, FriendTestCloud> {
        if let known = senders[person + device] { return known }
        let cloud = person == anna && device == "phone" ? cloud! : FriendTestCloud(server, me: person)
        var disk = MyWritingDisk.live
        let remove = disk.remove
        disk.remove = { [weak self] file in
            if MainActor.assumeIsolated({ self?.isJournalStuck == true }) { throw CocoaError(.fileWriteOutOfSpace) }
            try remove(file)
        }
        let made = FriendSender(
            zone: zone(person), account: person,
            journal: FriendJournal(root: root.appendingPathComponent("journal-\(device)"), accountID: person, disk: disk),
            writing: words(device, person), source: cloud, sink: cloud
        )
        senders[person + device] = made
        return made
    }

    /// The app was closed or killed, and is opened again.
    private func restart() {
        senders = [:]
        memory = MyWritingMemory()
    }

    private func open(_ person: String? = nil, device: String = "phone") async -> FriendReadingModel {
        let person = person ?? anna
        let sender = sender(person, device: device)
        let model = FriendReadingModel(
            card: FriendShelfCard(zone: zone(person), title: "Card", photos: 1, cover: nil, people: [], isMine: false, someoneAsks: false),
            tools: FriendReadingTools(
                read: {
                    if self.isPageOffline { throw FriendReadFailure.wait(seconds: 0) }
                    return try await sender.read().reading
                }, names: { [:] }, picture: { _ in nil }, keepOnly: { _ in }, close: {}, sender: sender
            )
        )
        await model.refresh()
        await rest(model)
        return model
    }

    private func rest(_ model: FriendReadingModel) async {
        try? await wait(until: "the page has done its work") { model.writing?.isWorking != true }
    }

    private func addPhoto(by person: String) async throws -> FriendPhotoID {
        let sender = sender(person, device: "other")
        let seen = try await sender.read()
        let id = FriendPhotoID.newGroup([.taken("20261129T101200")], period: seen.reading.writers[person]!.period)[0]
        let picture = SyncAssetRef(sha256: "a", byteCount: 1, pixelWidth: 1, pixelHeight: 1)
        guard case .added = try await sender.post(FriendPost(photos: [.init(id: id, picture: picture)], words: []), seen: seen) else {
            throw CocoaError(.featureUnsupported)
        }
        return id
    }

    /// Another device, or another person, writes, changes or takes out.
    private func elsewhere(_ person: String, _ text: String, _ target: FriendPost.Words.Target) async throws {
        let sender = sender(person, device: "other")
        let outcome = try await sender.post(
            FriendPost(photos: [], words: [.init(writingID: UUID().uuidString, text: text, target: target)]), seen: try await sender.read()
        )
        XCTAssertEqual(outcome, .added(notThereNow: []))
    }

    private func takeOutElsewhere(_ person: String, _ name: String) async throws {
        let sender = sender(person, device: "other")
        let outcome = try await sender.takeOut([name], seen: try await sender.read())
        XCTAssertEqual(outcome, .takenOut)
    }

    private func texts(_ model: FriendReadingModel) -> [String] {
        ((model.page?.opening ?? []) + (model.page?.days.flatMap(\.photos).flatMap(\.words) ?? [])).map(\.text)
    }

    private func onServer() async throws -> [String] { try await sender(starter, device: "look").read().reading.entries.map(\.text) }

    /// On the disk: what is there if the app ends now.
    private func kept(device: String = "phone") throws -> [MyWriting.Entry] {
        try words(device, anna, memory: MyWritingMemory()).contents().entries
    }

    /// Opens the field, types and sends.
    @discardableResult
    private func write(_ text: String, in model: FriendReadingModel, at photo: FriendPhotoID?) async throws -> FriendWordsEditor {
        model.writing?.write(at: photo)
        let editor = try XCTUnwrap(model.writing?.editor)
        editor.text = text
        await editor.send()?.value
        await rest(model)
        return editor
    }

    private func mine(_ model: FriendReadingModel) throws -> FriendChapterPage.Words {
        try XCTUnwrap(((model.page?.opening ?? []) + (model.page?.days.flatMap(\.photos).flatMap(\.words) ?? [])).first { $0.writer == .me })
    }

    // MARK: Writing

    func testNewWordsStandAtTheirPlaceAndTheFieldCloses() async throws {
        let model = await open()
        XCTAssertEqual(model.writing?.mayWrite, true)
        let editor = try await write("Red leaves", in: model, at: photo)
        XCTAssertTrue(editor.isDone)
        XCTAssertNil(model.writing?.editor)
        try await write("Autumn", in: model, at: nil)
        XCTAssertEqual(model.page?.opening.map(\.text), ["Autumn"])
        XCTAssertEqual(texts(model), ["Autumn", "Red leaves"])
        XCTAssertEqual(model.writing?.unsent, [])
        XCTAssertEqual(try kept().map { $0.submissions.map(\.outcome) }, [[.added], [.added]])
        XCTAssertNil(try kept().first { $0.draft != nil })
    }

    func testADraftSurvivesClosingAndAKilledAppAtItsPlace() async throws {
        var model = await open()
        model.writing?.write(at: photo)
        model.writing?.editor?.text = "Half a sen"
        // Typed, and the app was killed: only the pause while typing saved it.
        try await wait(until: "a draft is on the disk") { (try? kept().first?.draft) != nil }
        restart()
        model = await open()
        XCTAssertEqual(model.writing?.unsent, [], "Nobody asked to add it")
        model.writing?.write(at: nil)
        XCTAssertEqual(model.writing?.editor?.text, "")
        model.writing?.closeEditor()
        model.writing?.write(at: photo)
        XCTAssertEqual(model.writing?.editor?.text, "Half a sen")
        model.writing?.editor?.text = "Half a sentence"
        // The whole page closes, at once.
        model.close()
        restart()
        model = await open()
        model.writing?.write(at: photo)
        XCTAssertEqual(model.writing?.editor?.text, "Half a sentence")
        XCTAssertEqual(try kept().count, 1)
        let sent = try await onServer()
        XCTAssertEqual(sent, [])
    }

    func testAnEmptiedFieldLetsTheDraftGoAndAPendingSaveBringsNothingBack() async throws {
        let model = await open()
        model.writing?.write(at: photo)
        let editor = try XCTUnwrap(model.writing?.editor)
        editor.text = "Oh"
        editor.keep()
        editor.text = ""
        model.writing?.closeEditor()
        XCTAssertEqual(try kept(), [])
        try await write("Sent", in: model, at: photo)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertNil(try kept().first?.draft, "The save came after sending")
    }

    func testAnotherAccountLeavesTheDraftWithItsOwn() async throws {
        let model = await open()
        model.writing?.write(at: photo)
        model.writing?.editor?.text = "Anna's words"
        sender(anna).writing.close()
        model.close(forgetting: true)
        XCTAssertEqual(try words("phone", starter).contents().entries, [])
        XCTAssertEqual(try words("phone", anna).contents().entries.first?.draft?.text, "Anna's words")
    }

    // MARK: Not sent

    func testOfflineTheWordsStayAndGoOnlyWhenAsked() async throws {
        var model = await open()
        server.isReachable = false
        try await write("Later", in: model, at: photo)
        XCTAssertEqual(model.writing?.unsent.map(\.state), [.notAdded])
        XCTAssertEqual(model.writing?.unsent(at: photo).map(\.text), ["Later"])
        XCTAssertEqual(cloud.sent.count, 0)
        server.isReachable = true
        restart()
        model = await open()
        XCTAssertEqual(model.writing?.unsent.map(\.text), ["Later"], "It was lost with the app")
        var sent = try await onServer()
        XCTAssertEqual(sent, [], "It went by itself")
        let words = try XCTUnwrap(model.writing?.unsent.first)
        await model.writing?.tryAgain(words)
        XCTAssertNil(model.writing?.editor)
        XCTAssertEqual(texts(model), ["Later"])
        XCTAssertEqual(model.writing?.unsent, [])
        sent = try await onServer()
        XCTAssertEqual(sent, ["Later"])
    }

    func testOnAPageSeenBeforeOnlyWithoutANetworkOneCanStillWrite() async throws {
        let before = await open()
        server.isReachable = false
        let sender = sender(anna)
        let model = FriendReadingModel(card: before.card, tools: FriendReadingTools(
            read: { try await sender.read().reading }, names: { [:] }, picture: { _ in nil }, keepOnly: { _ in }, close: {}, sender: sender
        ), earlier: before.seen)
        await model.refresh()
        XCTAssertEqual(model.writing?.mayWrite, true)
        try await write("Offline", in: model, at: photo)
        XCTAssertEqual(model.writing?.unsent.map(\.text), ["Offline"])
    }

    func testAFullDiskSendsNothingAndKeepsTheWordsInTheField() async throws {
        let model = await open()
        isDiskFull = true
        let editor = try await write("Precious", in: model, at: photo)
        XCTAssertTrue(editor.isNotKept)
        XCTAssertEqual(editor.text, "Precious")
        XCTAssertNotNil(model.writing?.editor)
        XCTAssertEqual(cloud.sent.count, 0)
        model.writing?.closeEditor()
        model.writing?.write(at: photo)
        XCTAssertEqual(model.writing?.editor?.text, "Precious")
        isDiskFull = false
        await model.writing?.editor?.send()?.value
        XCTAssertEqual(texts(model), ["Precious"])
    }

    func testClosingThePageStopsWhatWasNotSentYet() async throws {
        let model = await open()
        model.writing?.write(at: photo)
        let editor = try XCTUnwrap(model.writing?.editor)
        editor.text = "Stop"
        let sending = editor.send()
        model.close()
        await sending?.value
        XCTAssertEqual(cloud.sent.count, 0)
        restart()
        let next = await open()
        XCTAssertEqual(next.writing?.unsent.map(\.text), ["Stop"])
        XCTAssertEqual(next.writing?.unsent.map(\.state), [.notAdded])
    }

    // MARK: Not known

    func testALostAnswerIsLookedAfterAndNeverSentAgain() async throws {
        var model = await open()
        cloud.deliveries = [.answerLost, .never]
        try await write("Did it?", in: model, at: photo)
        XCTAssertEqual(model.writing?.unsent.map(\.state), [.unanswered])
        XCTAssertFalse(model.writing!.mayTryAgain(model.writing!.unsent[0]))
        restart()
        // The page looks by itself what became of it.
        model = await open()
        XCTAssertEqual(model.writing?.unsent, [])
        XCTAssertEqual(texts(model), ["Did it?"])
        let sent = try await onServer()
        XCTAssertEqual(sent, ["Did it?"])
        XCTAssertEqual(cloud.sent.filter { $0.contains { $0.type == "Memory" } }.count, 1)
    }

    func testAPostThatNeverCameIsSaidAfterACheck() async throws {
        let model = await open()
        cloud.deliveries = [.never, .never]
        try await write("Lost", in: model, at: photo)
        let words = try XCTUnwrap(model.writing?.unsent.first)
        XCTAssertEqual(words.state, .unanswered)
        await model.writing?.check(words)
        XCTAssertEqual(model.writing?.unsent.map(\.state), [.notAdded])
        XCTAssertEqual(texts(model), [])
    }

    func testAnotherDeviceWritingAtTheSameTimeIsNotCalledNeverAdded() async throws {
        let model = await open()
        cloud.beforePage = {}
        let other = sender(anna, device: "other")
        // Between the look and the request.
        var isFirst = true
        cloud.answering = nil
        let place = photo!
        model.writing?.write(at: place)
        let editor = try XCTUnwrap(model.writing?.editor)
        editor.text = "From the phone"
        let seen = try await other.read()
        cloud.beforeSend = {
            guard isFirst else { return }
            isFirst = false
            _ = try? await other.post(
                FriendPost(photos: [], words: [.init(writingID: "x", text: "From the Mac", target: .newUnder(place))]), seen: seen
            )
        }
        await editor.send()?.value
        XCTAssertEqual(texts(model), ["From the Mac"])
        XCTAssertEqual(model.writing?.unsent.map(\.state), [.notThere])
        let words = try XCTUnwrap(model.writing?.unsent.first)
        await model.writing?.tryAgain(words)
        XCTAssertEqual(texts(model).sorted(), ["From the Mac", "From the phone"])
        XCTAssertEqual(model.writing?.unsent, [])
    }

    func testAFullICloudSaysSoAndKeepsTheWords() async throws {
        let model = await open()
        server.isStorageFull = true
        let editor = try await write("No room", in: model, at: photo)
        guard case .full = editor.stage else { return XCTFail("\(editor.stage)") }
        XCTAssertNotNil(model.writing?.editor)
        model.writing?.closeEditor()
        XCTAssertEqual(model.writing?.unsent.map(\.text), ["No room"])
        XCTAssertNil(try kept().first?.draft)
        server.isStorageFull = false
        await model.writing?.check(try XCTUnwrap(model.writing?.unsent.first))
        let words = try XCTUnwrap(model.writing?.unsent.first)
        await model.writing?.tryAgain(words)
        XCTAssertEqual(texts(model), ["No room"])
    }

    // MARK: One piece of writing in two places

    /// Words that surely weren't added, and iCloud can be reached again.
    private func notAdded(_ text: String, in model: FriendReadingModel) async throws -> FriendWritingModel.Unsent {
        server.isReachable = false
        try await write(text, in: model, at: photo)
        server.isReachable = true
        return try XCTUnwrap(model.writing?.unsent.first)
    }

    func testThePencilWhileATryIsRunningAddsNothingTwice() async throws {
        let model = await open(), writing = try XCTUnwrap(model.writing)
        let words = try await notAdded("Later", in: model)
        async let again: Void = writing.tryAgain(words)
        await Task.yield()
        writing.open(words)
        await again
        await writing.editor?.send()?.value
        await rest(model)
        let there = try await onServer()
        XCTAssertEqual(there, ["Later"])
    }

    func testTwoTriesAtTheSameTimeAddThemOnce() async throws {
        let model = await open(), writing = try XCTUnwrap(model.writing)
        let words = try await notAdded("Later", in: model)
        async let one: Void = writing.tryAgain(words)
        async let two: Void = writing.tryAgain(words)
        _ = await (one, two)
        await rest(model)
        let there = try await onServer()
        XCTAssertEqual(there, ["Later"])
    }

    /// The field beside a photo on the Mac.
    func testWordsInAFieldThatStaysAreNotOfferedASecondTime() async throws {
        let model = await open(), writing = try XCTUnwrap(model.writing)
        server.isStorageFull = true
        let field = writing.newWords(at: photo)
        field.text = "Big"
        await field.send()?.value
        await rest(model)
        guard case .full = field.stage else { return XCTFail("\(field.stage)") }
        XCTAssertEqual(writing.unsent, [], "They stand in the field")
        server.isStorageFull = false
        XCTAssertTrue(field.mayCheck)
        await field.check()
        XCTAssertEqual(field.stage, .full(.notAdded))
        await field.send()?.value
        await rest(model)
        XCTAssertTrue(field.isDone)
        let there = try await onServer()
        XCTAssertEqual(there, ["Big"])
    }

    func testAFieldLeftWhileSendingComesBackEmpty() async throws {
        let model = await open(), writing = try XCTUnwrap(model.writing)
        let field = writing.newWords(at: photo)
        field.text = "Once"
        let sending = field.send()
        field.leave()
        let next = writing.newWords(at: photo)
        XCTAssertEqual(next.text, "", "The same words stand in two fields")
        await sending?.value
        await rest(model)
        if let words = writing.unsent.first { await writing.tryAgain(words) }
        await next.send()?.value
        await rest(model)
        let there = try await onServer()
        XCTAssertEqual(there, ["Once"])
    }

    /// They got there, but the look what became of them met a full iCloud.
    private func addedUnknown(_ text: String, in field: FriendWordsEditor) async {
        cloud.deliveries = [.answerLost]
        cloud.meanwhile = { [server] in server?.isStorageFull = true }
        field.text = text
        await field.send()?.value
        cloud.meanwhile = {}
        XCTAssertEqual(field.stage, .full(.unanswered))
    }

    func testWordsThatGotThereDoNotComeBackIntoTheField() async throws {
        let model = await open(), writing = try XCTUnwrap(model.writing)
        for isInline in [true, false] {
            server.isStorageFull = false
            if !isInline { writing.write(at: photo) }
            let field = try isInline ? writing.newWords(at: photo) : XCTUnwrap(writing.editor)
            await addedUnknown("Big \(isInline)", in: field)
            // The app goes to the background, or the person presses Close.
            XCTAssertTrue(field.keep())
            server.isStorageFull = false
            await field.check()
            await rest(model)
            XCTAssertTrue(field.isDone)
            XCTAssertEqual(try kept().compactMap(\.draft), [])
            XCTAssertEqual(writing.newWords(at: photo).text, "")
        }
        XCTAssertEqual(texts(model), ["Big true", "Big false"])
    }

    func testALastCorrectionStaysWhenICloudIsFull() async throws {
        let model = await open(), writing = try XCTUnwrap(model.writing)
        for answer in [FriendTestServer.Delivery.now, .answerLost] {
            let field = writing.newWords(at: photo)
            field.text = "See you tomorow"
            cloud.deliveries = [answer]
            if case .now = answer { server.isStorageFull = true }
            cloud.beforeSend = { field.text = "See you tomorrow" }
            cloud.meanwhile = { [server] in server?.isStorageFull = true }
            await field.send()?.value
            guard case .full = field.stage else { return XCTFail("\(field.stage)") }
            field.leave()
            cloud.beforeSend = {}
            cloud.meanwhile = {}
            XCTAssertTrue(try kept().contains { $0.draft?.text == "See you tomorrow" })
            server.isStorageFull = false
            if let words = writing.unsent.first { await writing.check(words) }
            for entry in try kept() { try sender(anna).writing.discardDraft(id: entry.id) }
        }
    }

    /// Without closing the field first; the app may also end there.
    func testALastCorrectionStaysWhenTheFieldItselfLooks() async throws {
        let model = await open(), writing = try XCTUnwrap(model.writing)
        let field = writing.newWords(at: photo)
        cloud.beforeSend = { field.text = "See you tomorrow" }
        await addedUnknown("See you tomorow", in: field)
        cloud.beforeSend = {}
        XCTAssertEqual(try kept().first?.draft?.text, "See you tomorrow", "A crash would lose it")
        server.isStorageFull = false
        await field.check()
        await rest(model)
        XCTAssertEqual(texts(model), ["See you tomorow"])
        XCTAssertEqual(writing.unsent, [])
        writing.edit(try mine(model))
        XCTAssertEqual(writing.editor?.text, "See you tomorrow")
    }

    /// The look says that they are there, and then the page can't be read.
    func testACorrectionOfWordsThatGotThereIsNotCalledNotAdded() async throws {
        let model = await open(), writing = try XCTUnwrap(model.writing)
        writing.write(at: photo)
        let editor = try XCTUnwrap(writing.editor)
        editor.text = "See you tomorow"
        cloud.deliveries = [.answerLost]
        cloud.beforeSend = { editor.text = "See you tomorrow" }
        cloud.meanwhile = { [server] in server?.isReachable = false }
        await editor.send()?.value
        await rest(model)
        cloud.beforeSend = {}
        cloud.meanwhile = {}
        server.isReachable = true
        isPageOffline = true
        await writing.check(try XCTUnwrap(writing.unsent.first))
        XCTAssertEqual(writing.unsent, [])
    }

    func testWordsOnTheirWayWithoutAFieldAreSeen() async throws {
        let model = await open(), writing = try XCTUnwrap(model.writing)
        let field = writing.newWords(at: photo)
        field.text = "On their way"
        cloud.meanwhile = {
            field.leave(stopsSending: false)
            XCTAssertEqual(writing.unsent.map(\.state), [.unanswered])
            XCTAssertTrue(writing.unsent.allSatisfy(writing.isBusy))
        }
        await field.send()?.value
        await rest(model)
        XCTAssertEqual(writing.unsent, [])
    }

    /// The next photo came while the words were on their way.
    func testAFieldThatOnlyMakesRoomLetsItsWordsGoOn() async throws {
        let model = await open(), writing = try XCTUnwrap(model.writing)
        let field = writing.newWords(at: photo)
        field.text = "On their way"
        let sending = field.send()
        field.leave(stopsSending: false)
        await sending?.value
        await rest(model)
        XCTAssertEqual(texts(model), ["On their way"])
        XCTAssertEqual(writing.unsent, [])
    }

    /// Begun over a photo that is closed by now: the page still asks, and
    /// nothing on it is dead.
    func testATryThatNeedsAnAnswerShowsWhereThePersonIsNow() async throws {
        let model = await open(), writing = try XCTUnwrap(model.writing)
        writing.photoOpened()
        let words = try await notAdded("Later", in: model)
        server.isStorageFull = true
        cloud.meanwhile = { writing.photoClosed() }
        await writing.tryAgain(words)
        XCTAssertFalse(writing.isPhotoOpen)
        XCTAssertNotNil(writing.editor)
        writing.closeEditor()
        XCTAssertEqual(writing.unsent.map(\.text), ["Later"])
        writing.write(at: nil)
        XCTAssertNotNil(writing.editor)
        // Another field opened while the words were on their way.
        writing.closeEditor()
        server.isStorageFull = false
        await writing.check(try XCTUnwrap(writing.unsent.first))
        server.isStorageFull = true
        cloud.meanwhile = { writing.write(at: nil) }
        await writing.tryAgain(try XCTUnwrap(writing.unsent.first))
        await rest(model)
        XCTAssertNil(writing.editor?.photo)
        XCTAssertEqual(writing.unsent.map(\.text), ["Later"], "They wait in their row")
        XCTAssertFalse(writing.isBusy(try XCTUnwrap(writing.unsent.first)))
    }

    func testADraftBehindWordsThatWereAddedIsOfferedAgain() async throws {
        let model = await open(), writing = try XCTUnwrap(model.writing)
        try await write("Later", in: model, at: photo)
        let entry = try XCTUnwrap(try kept().first)
        try sender(anna).writing.keepDraft("Much more", id: entry.id, place: try XCTUnwrap(entry.submissions.last?.place))
        writing.write(at: photo)
        XCTAssertEqual(writing.editor?.text, "Much more")
        await writing.editor?.send()?.value
        await rest(model)
        let there = try await onServer()
        XCTAssertEqual(Set(there), ["Later", "Much more"])
        XCTAssertNil(try kept().first { $0.draft != nil })
    }

    /// An input method finishes a word after the button was pressed.
    func testALastCorrectionStaysWhenTheAnswerIsLost() async throws {
        let model = await open(), writing = try XCTUnwrap(model.writing)
        writing.write(at: photo)
        let editor = try XCTUnwrap(writing.editor)
        editor.text = "See you tomorow"
        cloud.deliveries = [.answerLost]
        cloud.beforeSend = { [server] in
            editor.text = "See you tomorrow"
            server?.isReachable = true
        }
        cloud.meanwhile = { [server] in server?.isReachable = false }
        await editor.send()?.value
        await rest(model)
        cloud.beforeSend = {}
        cloud.meanwhile = {}
        XCTAssertEqual(writing.unsent.map(\.state), [.unanswered])
        XCTAssertTrue(try kept().contains { $0.draft?.text == "See you tomorrow" }, "The correction is gone")
        server.isReachable = true
        await writing.check(try XCTUnwrap(writing.unsent.first))
        writing.edit(try mine(model))
        XCTAssertEqual(writing.editor?.text, "See you tomorrow")
    }

    // MARK: Changing one's own words

    func testAChangeReplacesThemAndKeepsBothVersionsHere() async throws {
        let model = await open()
        try await write("One", in: model, at: photo)
        model.writing?.edit(try mine(model))
        let editor = try XCTUnwrap(model.writing?.editor)
        XCTAssertEqual(editor.text, "One")
        editor.text = "Two"
        await editor.send()?.value
        XCTAssertEqual(texts(model), ["Two"])
        let sent = try await onServer()
        XCTAssertEqual(sent, ["Two"])
        XCTAssertEqual(try kept().map { $0.submissions.map(\.text) }, [["One", "Two"]])
        XCTAssertNil(try kept().first?.draft)
    }

    func testAnUnchangedOneClosesAndKeepsNothing() async throws {
        try await elsewhere(anna, "Mine", .newUnder(photo))
        let model = await open()
        model.writing?.edit(try mine(model))
        XCTAssertNil(model.writing?.editor?.send())
        XCTAssertNil(model.writing?.editor)
        XCTAssertEqual(try kept(), [])
        XCTAssertEqual(cloud.sent.count, 0)
    }

    func testOthersWordsCanNotBeChanged() async throws {
        try await elsewhere(starter, "Theirs", .newUnder(photo))
        let model = await open()
        let theirs = try XCTUnwrap(model.page?.days.first?.photos.first?.words.first)
        XCTAssertFalse(model.writing!.mayEdit(theirs))
        model.writing?.edit(theirs)
        XCTAssertNil(model.writing?.editor)
        XCTAssertFalse(model.writing!.mayTakeOut(try XCTUnwrap(model.page?.days.first?.photos.first)))
    }

    func testChangedElsewhereBothAreShownAndThePersonChooses() async throws {
        try await elsewhere(anna, "Old", .newUnder(photo))
        for choosesMine in [true, false] {
            let model = await open()
            let words = try mine(model)
            model.writing?.edit(words)
            let editor = try XCTUnwrap(model.writing?.editor)
            editor.text = "Mine \(choosesMine)"
            try await elsewhere(anna, "Theirs \(choosesMine)", .edit(words.id))
            await editor.send()?.value
            XCTAssertEqual(editor.stage, .compare(inChapter: "Theirs \(choosesMine)"))
            XCTAssertNotNil(model.writing?.editor)
            var sent = try await onServer()
            XCTAssertEqual(sent, ["Theirs \(choosesMine)"], "It was overwritten without a word")
            if choosesMine { editor.useMine() } else { editor.keepTheirs() }
            await rest(model)
            XCTAssertNil(model.writing?.editor)
            sent = try await onServer()
            XCTAssertEqual(sent, [choosesMine ? "Mine true" : "Theirs false"])
            XCTAssertEqual(model.writing?.unsent, [])
            XCTAssertTrue(try kept().flatMap(\.submissions).contains { $0.text == "Mine \(choosesMine)" }, "The person's version is gone")
            model.close()
        }
    }

    /// The sheet showed the newer words of the chapter: however it closes, the
    /// page behind it doesn't show older ones, also if it reads nothing more.
    func testThePageIsNotOlderThanWhatTheSheetShowed() async throws {
        try await elsewhere(anna, "Old", .newUnder(photo))
        for (n, way) in ["keeps theirs", "closed", "closed, changed in the same moment"].enumerated() {
            let model = await open(), words = try mine(model)
            model.writing?.edit(words)
            let editor = try XCTUnwrap(model.writing?.editor)
            editor.text = "Mine \(n)"
            let change = { try? await self.elsewhere(self.anna, "Theirs \(n)", .edit(words.id)) }
            if way == "closed, changed in the same moment" {
                cloud.beforeSend = {
                    self.cloud.beforeSend = {}
                    await change()
                }
            } else {
                await change()
            }
            await editor.send()?.value
            XCTAssertEqual(editor.stage, .compare(inChapter: "Theirs \(n)"), way)
            isPageOffline = true
            if way == "keeps theirs" { editor.keepTheirs() } else { model.writing?.closeEditor() }
            await rest(model)
            XCTAssertEqual(texts(model), ["Theirs \(n)"], way)
            isPageOffline = false
            if way != "keeps theirs" {
                // What was typed waits behind the pencil, beside the newer words.
                model.writing?.edit(try mine(model))
                XCTAssertEqual(model.writing?.editor?.text, "Mine \(n)", way)
                XCTAssertEqual(model.writing?.editor?.stage, .compare(inChapter: "Theirs \(n)"), way)
                model.writing?.editor?.keepTheirs()
            }
            model.close()
        }
    }

    func testChangedElsewhereInTheSameMomentAlsoAsks() async throws {
        try await elsewhere(anna, "Old", .newUnder(photo))
        let model = await open()
        let words = try mine(model)
        model.writing?.edit(words)
        let editor = try XCTUnwrap(model.writing?.editor)
        editor.text = "Mine"
        cloud.beforeSend = { [cloud] in
            cloud?.beforeSend = {}
            try? await self.elsewhere(self.anna, "Theirs", .edit(words.id))
        }
        await editor.send()?.value
        XCTAssertEqual(editor.stage, .compare(inChapter: "Theirs"))
        // Left without an answer: the pencil shows both again.
        model.writing?.closeEditor()
        let next = await open()
        next.writing?.edit(try mine(next))
        XCTAssertEqual(next.writing?.editor?.text, "Mine")
        XCTAssertEqual(next.writing?.editor?.stage, .compare(inChapter: "Theirs"))
    }

    func testADraftOfAChangeWaitsBehindThePencil() async throws {
        try await elsewhere(anna, "Old", .newUnder(photo))
        var model = await open()
        model.writing?.edit(try mine(model))
        model.writing?.editor?.text = "Old and new"
        model.writing?.closeEditor()
        restart()
        model = await open()
        XCTAssertEqual(texts(model), ["Old"])
        model.writing?.edit(try mine(model))
        XCTAssertEqual(model.writing?.editor?.text, "Old and new")
        XCTAssertEqual(model.writing?.editor?.stage, .writing)
    }

    func testWordsTakenOutWhileTheyWereChangedStayHere() async throws {
        try await elsewhere(anna, "Old", .newUnder(photo))
        let model = await open()
        let words = try mine(model)
        model.writing?.edit(words)
        let editor = try XCTUnwrap(model.writing?.editor)
        editor.text = "New"
        try await takeOutElsewhere(starter, words.id)
        await editor.send()?.value
        XCTAssertEqual(texts(model), [])
        XCTAssertEqual(model.writing?.unsent(at: photo).map(\.text), ["New"])
        // Not by one press: the person sees first that they would be new words.
        await model.writing?.tryAgain(try XCTUnwrap(model.writing?.unsent.first))
        XCTAssertNil(try XCTUnwrap(model.writing?.editor).record)
        let sent = try await onServer()
        XCTAssertEqual(sent, [])
    }

    // MARK: The photo went

    func testThePhotoWentBeforeTheyWereSent() async throws {
        let model = await open()
        model.writing?.write(at: photo)
        let editor = try XCTUnwrap(model.writing?.editor)
        editor.text = "Under it"
        try await takeOutElsewhere(starter, photo.name)
        await editor.send()?.value
        XCTAssertTrue(editor.isDone)
        XCTAssertEqual(model.page?.days.first?.photos.map(\.look), [.removed], "Its words have no place")
        XCTAssertEqual(model.writing?.unsent(at: photo).map(\.text), ["Under it"])
        XCTAssertEqual(model.writing?.removedMeanwhile(photo), false)
        XCTAssertFalse(model.writing!.mayTryAgain(model.writing!.unsent[0]))
        XCTAssertEqual(cloud.sent.count, 0)
    }

    func testThePhotoWentRightAfterTheyWereAdded() async throws {
        let model = await open()
        model.writing?.write(at: photo)
        let editor = try XCTUnwrap(model.writing?.editor)
        editor.text = "Under it"
        cloud.meanwhile = { [cloud] in
            cloud?.meanwhile = {}
            try? await self.takeOutElsewhere(self.starter, self.photo.name)
        }
        await editor.send()?.value
        XCTAssertEqual(texts(model), ["Under it"])
        XCTAssertEqual(model.page?.days.first?.photos.map(\.look), [.removed])
        XCTAssertEqual(model.writing?.removedMeanwhile(photo), true)
    }

    func testADraftWhosePhotoWentIsShownInItsPlace() async throws {
        var model = await open()
        model.writing?.write(at: photo)
        model.writing?.editor?.text = "Half"
        model.close()
        try await takeOutElsewhere(starter, photo.name)
        restart()
        model = await open()
        XCTAssertEqual(model.writing?.unsent(at: photo).map(\.text), ["Half"])
        XCTAssertEqual(model.page?.days.first?.photos.map(\.look), [.removed])
        XCTAssertEqual(model.page?.photoCount, 0)
    }

    /// Not added, and then their photo was taken out.
    private func withoutPhoto(_ text: String) async throws -> FriendReadingModel {
        let model = await open()
        _ = try await notAdded(text, in: model)
        try await takeOutElsewhere(starter, photo.name)
        await model.refresh()
        await rest(model)
        return model
    }

    /// 33-1: the same piece, once, at the start of the chapter.
    func testWordsWithoutTheirPhotoGoToTheStartWhenAsked() async throws {
        let model = try await withoutPhoto("Under it"), writing = try XCTUnwrap(model.writing)
        let words = try XCTUnwrap(writing.unsent(at: photo).first)
        XCTAssertFalse(writing.mayTryAgain(words))
        XCTAssertTrue(writing.mayMoveToStart(words))
        XCTAssertEqual(cloud.sent.count, 0, "Only when they press")
        async let first: Void = writing.moveToStart(words)
        async let second: Void = writing.moveToStart(words)
        _ = await (first, second)
        await rest(model)
        XCTAssertEqual(model.page?.opening.map(\.text), ["Under it"])
        XCTAssertEqual(writing.unsent, [])
        let there = try await onServer()
        XCTAssertEqual(there, ["Under it"])
        let entry = try XCTUnwrap(try kept().first)
        XCTAssertEqual(try kept().count, 1)
        XCTAssertNil(entry.draft)
        XCTAssertEqual(entry.submissions.last?.outcome, .added)
        restart()
        let again = await open()
        XCTAssertEqual(again.writing?.unsent, [])
        XCTAssertEqual(texts(again), ["Under it"])
    }

    func testWordsOnTheirWayToTheStartAreNeverLostOrDoubled() async throws {
        var model = try await withoutPhoto("Under it")
        server.isReachable = false
        await model.writing?.moveToStart(try XCTUnwrap(model.writing?.unsent.first))
        await rest(model)
        XCTAssertEqual(model.writing?.unsent(at: nil).map(\.text), ["Under it"], "It stays where they put it")
        XCTAssertEqual(model.writing?.unsent.map(\.state), [.notAdded])
        XCTAssertEqual(try kept().compactMap(\.submissions.last?.text), ["Under it"])
        server.isReachable = true
        restart()
        model = await open()
        let words = try XCTUnwrap(model.writing?.unsent.first)
        XCTAssertNil(words.photo)
        XCTAssertFalse(model.writing!.mayMoveToStart(words))
        // Its answer is lost: from then on it is only looked after.
        cloud.deliveries = [.answerLost, .never]
        await model.writing?.tryAgain(words)
        await rest(model)
        XCTAssertEqual(model.writing?.unsent.map(\.state), [.unanswered])
        await model.writing?.check()
        XCTAssertEqual(model.writing?.unsent, [])
        let there = try await onServer()
        XCTAssertEqual(there, ["Under it"])
    }

    func testOnAFullDiskNothingGoesToTheStartAndTheWordsShow() async throws {
        let model = try await withoutPhoto("Under it")
        isDiskFull = true
        await model.writing?.moveToStart(try XCTUnwrap(model.writing?.unsent.first))
        XCTAssertEqual(cloud.sent.count, 0)
        XCTAssertEqual(model.writing?.editor?.text, "Under it")
        XCTAssertEqual(model.writing?.editor?.isNotKept, true)
        isDiskFull = false
        model.writing?.closeEditor()
        XCTAssertEqual(try kept().map { $0.draft?.text ?? $0.submissions.last?.text }, ["Under it"])
        XCTAssertEqual(model.writing?.unsent.map(\.text), ["Under it"])
    }

    /// The words' own photo is still there, or somebody else has them open.
    func testOnlyWordsWithoutTheirPhotoGoToTheStart() async throws {
        let model = await open()
        let words = try await notAdded("Under it", in: model)
        XCTAssertFalse(model.writing!.mayMoveToStart(words))
        await model.writing?.moveToStart(words)
        XCTAssertEqual(cloud.sent.count, 0)
        model.writing?.open(words)
        try await takeOutElsewhere(starter, photo.name)
        await model.refresh()
        await rest(model)
        await model.writing?.moveToStart(words)
        XCTAssertEqual(cloud.sent.count, 0, "It is open in a field")
    }

    // MARK: Taking out

    func testDeletingOnesWordsKeepsACopyAlsoOfThoseFromAnotherDevice() async throws {
        try await elsewhere(anna, "From the Mac", .newUnder(photo))
        try await elsewhere(starter, "Theirs", .newUnder(photo))
        let model = await open()
        model.writing?.edit(try mine(model))
        let editor = try XCTUnwrap(model.writing?.editor)
        editor.text = "From the Mac, longer"
        editor.deleteFromChapter()
        XCTAssertNil(model.writing?.editor)
        await rest(model)
        XCTAssertEqual(texts(model), ["Theirs"])
        XCTAssertEqual(model.writing?.unsent, [])
        XCTAssertEqual(Set(try kept().flatMap(\.submissions).map(\.text)), ["From the Mac", "From the Mac, longer"])
        let sent = try await onServer()
        XCTAssertEqual(sent, ["Theirs"])
    }

    func testWithoutACopyNothingIsDeleted() async throws {
        try await elsewhere(anna, "From the Mac", .newUnder(photo))
        let model = await open()
        model.writing?.edit(try mine(model))
        isDiskFull = true
        model.writing?.editor?.deleteFromChapter()
        await rest(model)
        XCTAssertNotNil(model.writing?.trouble)
        XCTAssertEqual(texts(model), ["From the Mac"])
    }

    func testOnesOwnPhotoGoesAndEverybodysWordsStay() async throws {
        let mine = try await addPhoto(by: anna)
        try await elsewhere(starter, "Lovely", .newUnder(mine))
        let model = await open()
        let shown = try XCTUnwrap(model.page?.pictures.first { $0.photo == mine })
        XCTAssertTrue(model.writing!.mayTakeOut(shown))
        model.writing?.takeOut(mine.name)
        await rest(model)
        XCTAssertEqual(model.page?.pictures.map(\.photo), [photo])
        XCTAssertEqual(texts(model), ["Lovely"])
        XCTAssertNil(model.writing?.trouble)
        XCTAssertNil(model.writing?.removedMeanwhile(mine))
    }

    /// p22, p39: the starter may take out what somebody else added.
    func testTheStarterTakesOutOthersWordsAndPhotos() async throws {
        let theirs = try await addPhoto(by: anna)
        try await elsewhere(anna, "About the chapter", .newInChapter)
        try await elsewhere(anna, "Under it", .newUnder(theirs))
        let guest = await open()
        let start = try XCTUnwrap(guest.page?.pictures.first { $0.photo == photo })
        XCTAssertFalse(guest.writing!.mayTakeOut(start), "Only the starter")
        let model = await open(starter)
        let words = try XCTUnwrap(model.page?.opening.first)
        XCTAssertFalse(model.writing!.mayEdit(words))
        XCTAssertTrue(model.writing!.mayTakeOut(words))
        XCTAssertFalse(guest.writing!.mayTakeOut(words))
        model.writing?.takeOut(words.id)
        await rest(model)
        XCTAssertEqual(texts(model), ["Under it"])
        XCTAssertEqual(try self.words("phone", starter).contents().entries, [], "Not this person's words: no copy")
        XCTAssertTrue(model.writing!.mayTakeOut(try XCTUnwrap(model.page?.pictures.first { $0.photo == theirs })))
        model.writing?.takeOut(theirs.name)
        await rest(model)
        XCTAssertEqual(model.page?.pictures.map(\.photo), [photo])
        XCTAssertEqual(texts(model), ["Under it"])
        XCTAssertNil(model.writing?.trouble)
    }

    /// Their writer changed them after the starter's page was read.
    func testOthersWordsThatChangedAreShownFirst() async throws {
        try await elsewhere(anna, "Old", .newInChapter)
        let model = await open(starter)
        let words = try XCTUnwrap(model.page?.opening.first)
        try await elsewhere(anna, "New", .edit(words.id))
        model.writing?.takeOut(words)
        await rest(model)
        XCTAssertNotNil(model.writing?.trouble)
        XCTAssertEqual(texts(model), ["New"])
        let there = try await onServer()
        XCTAssertEqual(there, ["New"])
        model.writing?.takeOut(words.id)
        await rest(model)
        XCTAssertEqual(texts(model), ["New"], "Trying again is about the old words")
        if let trouble = model.writing?.trouble { model.writing?.callOff(trouble) }
        await rest(model)
        // Asked about before the page showed the new ones.
        model.writing?.takeOut(words)
        await rest(model)
        XCTAssertEqual(texts(model), ["New"])
        XCTAssertEqual(model.writing?.trouble?.mayTryAgain, false)
        if let trouble = model.writing?.trouble { model.writing?.callOff(trouble) }
        await rest(model)
        model.writing?.takeOut(try XCTUnwrap(model.page?.opening.first))
        await rest(model)
        XCTAssertEqual(texts(model), [])
    }

    /// The alert lets go of the trouble before its button is heard.
    func testTryingAgainIsAboutTheWordsThatWereShown() async throws {
        try await elsewhere(anna, "Old", .newInChapter)
        let model = await open(starter)
        let words = try XCTUnwrap(model.page?.opening.first)
        let cloud = sender(starter).sink
        cloud.deliveries = [.never]
        cloud.meanwhile = { self.server.isReachable = false }
        model.writing?.takeOut(words)
        await rest(model)
        cloud.meanwhile = {}
        server.isReachable = true
        let trouble = try XCTUnwrap(model.writing?.trouble)
        XCTAssertTrue(trouble.mayTryAgain)
        try await elsewhere(anna, "New", .edit(words.id))
        await model.refresh()
        XCTAssertEqual(texts(model), ["New"])
        model.writing?.callOff(trouble)
        model.writing?.takeOut(trouble.name)
        await rest(model)
        XCTAssertEqual(texts(model), ["New"])
        let there = try await onServer()
        XCTAssertEqual(there, ["New"])
        XCTAssertEqual(model.writing?.trouble?.mayTryAgain, false)
    }

    func testAPhotoThatMayStillBeThereIsNotCalledRemoved() async throws {
        let mine = try await addPhoto(by: anna)
        var model = await open()
        cloud.deliveries = [.never]
        cloud.beforePage = {}
        cloud.meanwhile = { self.server.isReachable = false }
        model.writing?.takeOut(mine.name)
        await rest(model)
        XCTAssertEqual(model.writing?.trouble?.name, mine.name)
        XCTAssertTrue(model.page!.pictures.contains { $0.photo == mine })
        cloud.meanwhile = {}
        server.isReachable = true
        // The next opening only looks what became of it.
        restart()
        model = await open()
        XCTAssertTrue(model.page!.pictures.contains { $0.photo == mine })
        XCTAssertTrue(model.writing!.mayTakeOut(try XCTUnwrap(model.page?.pictures.first { $0.photo == mine })))
        XCTAssertEqual(try sender(anna).notes(), [])
    }

    func testTheChapterClosedWhileWriting() async throws {
        let model = await open()
        model.writing?.write(at: photo)
        let editor = try XCTUnwrap(model.writing?.editor)
        editor.text = "Still mine"
        server.stop()
        await editor.send()?.value
        XCTAssertTrue(model.isGone)
        XCTAssertTrue(try kept().contains { $0.submissions.last?.text == "Still mine" })
    }

    private func everything() throws -> [String] { try kept().flatMap { $0.submissions.map(\.text) + [$0.draft?.text].compactMap { $0 } } }

    func testRefusedWordsAreSavedOnceTheDiskHasRoomAgain() async throws {
        let model = await open(), writing = try XCTUnwrap(model.writing)
        isDiskFull = true
        let field = writing.newWords(at: photo)
        field.text = "Precious"
        XCTAssertFalse(field.keep())
        field.leave(stopsSending: false)
        isDiskFull = false
        await model.refresh()
        await rest(model)
        model.close()
        restart()
        XCTAssertEqual(try everything(), ["Precious"])
    }

    func testSteadyTypingIsSaved() async throws {
        let model = await open()
        model.writing?.write(at: photo)
        let editor = try XCTUnwrap(model.writing?.editor)
        for n in 0 ..< 30 { editor.text += "\(n) "; try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertNotEqual(try everything(), [], "3 s of typing, nothing on disk")
    }

    func testLateTextIsOnDiskWhenTheAppGoesToTheBackground() async throws {
        let model = await open()
        model.writing?.write(at: photo)
        let editor = try XCTUnwrap(model.writing?.editor)
        editor.text = "tomorow"
        var onDisk: [String] = []
        cloud.beforeSend = { editor.text = "tomorrow"; editor.keep(); onDisk = (try? self.everything()) ?? [] }
        await editor.send()?.value
        XCTAssertTrue(onDisk.contains("tomorrow"), "\(onDisk)")
    }

    func testDraftsAreSeenWhileOneMayNotWrite() async throws {
        try await elsewhere(anna, "Old", .newUnder(photo))
        let model = await open(), writing = try XCTUnwrap(model.writing)
        writing.write(at: photo); writing.editor?.text = "New draft"; writing.closeEditor()
        writing.edit(try mine(model)); writing.editor?.text = "Old and new"; writing.closeEditor()
        let name = FriendRecordName.writer(account: anna, zoneName: Self.zoneName)
        let seen = try await sender(anna).read()
        var state = seen.reading.writers[anna]!
        for step in [FriendWriting.Step.leave, .finish] {
            state = state.after(step, by: anna, writer: anna, starter: starter)!
            server.send(.init(sender: anna, saves: [.init(type: "Trip", name: name, tag: server.contents[name]!.tag, fields: ["name": .string(state.stored)])]))
        }
        await model.refresh(); await rest(model)
        XCTAssertFalse(writing.mayWrite)
        XCTAssertNotNil(model.page)
        writing.edit(try mine(model)); XCTAssertNil(writing.editor)
        XCTAssertEqual(Set(writing.unsent.map(\.text)), ["New draft", "Old and new"])
    }

    func testADraftUnderAPhotoThatCantBeShown() async throws {
        let model = await open(), writing = try XCTUnwrap(model.writing)
        writing.write(at: photo); writing.editor?.text = "New draft"; writing.closeEditor()
        cloud.unread = [photo.name]
        await model.refresh(); await rest(model)
        XCTAssertEqual(model.page?.pictures.count, 0)
        XCTAssertEqual(writing.unsent.map(\.text), ["New draft"])
    }

    func testLateTextAndTheRecordWentMeanwhile() async throws {
        let model = await open()
        model.writing?.write(at: photo)
        let editor = try XCTUnwrap(model.writing?.editor)
        editor.text = "tomorow"
        var isFirst = true
        cloud.deliveries = [.answerLost]
        cloud.beforeSend = { editor.text = "tomorrow" }
        cloud.meanwhile = {
            guard isFirst else { return }
            isFirst = false
            let entry = try! await self.sender(self.starter, device: "look").read().reading.entries.first!
            try! await self.takeOutElsewhere(self.starter, entry.name)
        }
        await editor.send()?.value
        await rest(model)
        XCTAssertTrue(try everything().contains("tomorrow"))
    }

    func testLateTextAndTheSameChangeElsewhere() async throws {
        try await elsewhere(anna, "Old", .newUnder(photo))
        let model = await open(), words = try mine(model)
        model.writing?.edit(words)
        let editor = try XCTUnwrap(model.writing?.editor)
        editor.text = "tomorow"
        try await elsewhere(anna, "tomorow", .edit(words.id))
        cloud.beforePage = { editor.text = "tomorrow" }
        await editor.send()?.value
        XCTAssertTrue(try everything().contains("tomorrow"))
    }

    func testLateTextEqualToTheWordsBefore() async throws {
        try await elsewhere(anna, "Old", .newUnder(photo))
        let model = await open(), words = try mine(model)
        model.writing?.edit(words)
        let editor = try XCTUnwrap(model.writing?.editor)
        editor.text = "Older"
        cloud.beforeSend = { editor.text = "Old" }
        await editor.send()?.value
        XCTAssertTrue(try everything().contains("Old"))
    }

    func testAPageReopenedWhileTheOldPostEnds() async throws {
        for late in [false, true] {
            let old = await open()
            old.writing?.write(at: photo)
            let editor = try XCTUnwrap(old.writing?.editor)
            editor.text = "Stop \(late)"
            let sending = editor.send()
            if late { editor.text = "Stop! \(late)" }
            old.close()
            let s = sender(anna)
            let next = FriendReadingModel(card: old.card, tools: FriendReadingTools(read: { try await s.read().reading }, names: { [:] }, picture: { _ in nil }, keepOnly: { _ in }, close: {}, sender: s), earlier: old.seen)
            next.writing?.write(at: photo)
            XCTAssertEqual(next.writing?.editor?.text, late ? "Stop! true" : "Stop false", "The newest words")
            next.writing?.editor?.text = "Stop now \(late)"
            next.writing?.closeEditor()
            await sending?.value
            XCTAssertTrue(try everything().contains("Stop now \(late)"))
            await next.refresh(); await rest(next)
            next.close()
        }
    }

    func testLateTextAcrossAnAccountChange() async throws {
        var model = await open()
        model.writing?.write(at: photo)
        let editor = try XCTUnwrap(model.writing?.editor)
        editor.text = "tomorow"
        cloud.beforeSend = { editor.text = "tomorrow" }
        cloud.meanwhile = { let s = self.sender(self.anna); s.journal.close(); s.writing.close(); model.close(forgetting: true) }
        await editor.send()?.value
        cloud.beforeSend = {}; cloud.meanwhile = {}
        restart()
        model = await open()
        model.writing?.edit(try mine(model))
        XCTAssertEqual(model.writing?.editor?.text, "tomorrow", "Behind the pencil of the words it corrects")
        XCTAssertEqual(texts(model), ["tomorow"])
    }

    /// The app was ended, and the chapter can't be read any more.
    func testUnsentWordsAreSeenWithoutThePage() async throws {
        var model = await open()
        model.writing?.write(at: photo)
        model.writing?.editor?.text = "Draft"
        model.writing?.closeEditor()
        model.close()
        restart()
        XCTAssertEqual(model.wordsWithoutPage, [])
        server.isReachable = false
        model = await open()
        XCTAssertNil(model.page)
        XCTAssertEqual(model.wordsWithoutPage.map(\.text), ["Draft"])
        server.isReachable = true
        await model.refresh()
        await rest(model)
        XCTAssertEqual(model.wordsWithoutPage, [])
        XCTAssertEqual(model.writing?.unsent, [], "They wait in their field")
    }

    /// Refused by the disk until after the account signed out.
    func testRefusedWordsAreStillSavedAfterTheSignOut() async throws {
        let model = await open()
        model.writing?.write(at: photo)
        isDiskFull = true
        model.writing?.editor?.text = "Precious"
        sender(anna).writing.close()
        model.close(forgetting: true)
        XCTAssertEqual(try everything(), [])
        isDiskFull = false
        senders = [:]
        let next = await open()
        XCTAssertEqual(try everything(), ["Precious"])
        next.writing?.write(at: photo)
        XCTAssertEqual(next.writing?.editor?.text, "Precious")
    }

    /// The input method is done only after the field was closed, and another
    /// one is open there.
    func testAWordFinishedInAClosedFieldTakesNothingFromTheNextOne() async throws {
        let model = await open(), writing = try XCTUnwrap(model.writing)
        let old = writing.newWords(at: photo)
        old.text = "Onc"
        old.leave()
        let next = writing.newWords(at: photo)
        next.text = "Once more"
        old.text = "Once"
        // It loses nothing either.
        old.text = "On"
        old.text = ""
        XCTAssertEqual(Set(try everything()), ["Once", "Once more"])
        XCTAssertEqual(writing.unsent.map(\.text), ["Once"])
        await next.send()?.value
        await rest(model)
        let there = try await onServer()
        XCTAssertEqual(there, ["Once more"])
    }

    // MARK: Letters an input method is still composing

    /// The system's field: its binding hears late, in part or never of what is
    /// being composed.
    private final class Screen: FriendWordsScreen {
        var isOnScreen = true
        var letters: String? = ""
        var shown: String? { letters }
    }

    /// As traced on a Mac (macOS 27) when the composing ends while a button is
    /// being heard: the letters go and come again, then SwiftUI puts back what
    /// its binding had.
    private func takesBack(_ screen: Screen, _ binding: String, in field: FriendWordsEditor) {
        for now in [binding, screen.letters, binding] {
            screen.letters = now
            field.screenChanged()
        }
        field.text = binding
    }

    private func compose(_ letters: String, binding: String, in field: FriendWordsEditor) -> Screen {
        let screen = Screen()
        field.attach(screen)
        field.text = binding
        screen.letters = letters
        field.screenChanged()
        return screen
    }

    /// Seen on the Mac: the field showed "nihao", the draft held "ni" or
    /// nothing at all.
    func testLettersStillBeingComposedStayWhenTheFieldCloses() async throws {
        for binding in ["", "ni"] {
            let model = await open(), writing = try XCTUnwrap(model.writing)
            writing.write(at: photo)
            let field = try XCTUnwrap(writing.editor), screen = compose("nihao", binding: binding, in: field)
            writing.closeEditor()
            XCTAssertEqual([field.words, field.text], ["nihao", "nihao"])
            takesBack(screen, binding, in: field)
            // The field gives up what it was composing while it goes away.
            screen.letters = ""
            field.screenChanged()
            field.text = "n"
            field.text = ""
            // Or puts them in once more.
            field.text = "nihaonihao"
            model.close()
            restart()
            XCTAssertEqual(try everything(), ["nihao"], "The binding said \"\(binding)\"")
            let next = await open()
            next.writing?.write(at: photo)
            XCTAssertEqual(next.writing?.editor?.text, "nihao")
            // Emptied by the person: let go.
            next.writing?.editor?.text = ""
            next.writing?.closeEditor()
            XCTAssertEqual(try everything(), [])
        }
    }

    /// The field is gone before anybody can ask it, as with the next photo or
    /// a sheet pulled down.
    func testLettersStayWhenTheFieldIsGoneBeforeItIsLeft() async throws {
        let model = await open(), writing = try XCTUnwrap(model.writing)
        let field = writing.newWords(at: photo), screen = compose("Once nihao", binding: "Once ", in: field)
        screen.isOnScreen = false
        screen.letters = ""
        field.screenChanged()
        field.text = "Once"
        field.text = ""
        field.leave(stopsSending: false)
        model.close()
        restart()
        XCTAssertEqual(try everything(), ["Once nihao"])
    }

    /// The chapter closes under it, the app goes to the background or ends.
    func testLettersStayWhateverEndsTheField() async throws {
        for end in ["the page closes", "the app is left"] {
            let model = await open(), writing = try XCTUnwrap(model.writing)
            writing.write(at: photo)
            let field = try XCTUnwrap(writing.editor), screen = Screen()
            field.attach(screen)
            // Nothing told the editor of them.
            screen.letters = end
            if end == "the page closes" { model.close() } else { field.keep() }
            restart()
            XCTAssertTrue(try everything().contains(end))
        }
    }

    func testLettersStillBeingComposedAreSentAsTheyStand() async throws {
        let model = await open(), writing = try XCTUnwrap(model.writing)
        writing.write(at: photo)
        let field = try XCTUnwrap(writing.editor)
        XCTAssertFalse(field.maySend)
        for binding in ["", "ni", "n"] {
            if writing.editor == nil { writing.write(at: photo) }
            let field = try XCTUnwrap(writing.editor), screen = compose("nihao", binding: binding, in: field)
            XCTAssertTrue(field.maySend)
            let task = try XCTUnwrap(field.send(), binding)
            // The field is off now, and gives up more.
            takesBack(screen, binding, in: field)
            XCTAssertEqual(field.words, "nihao", binding)
            cloud.beforeSend = { [unowned self] in takesBack(screen, "", in: field) }
            await task.value
            await rest(model)
            // Also the second and the third in the same start of the app.
            XCTAssertTrue(field.isDone, binding)
            XCTAssertNil(writing.editor, binding)
            XCTAssertNil(try kept().first { $0.draft != nil }, binding)
            cloud.beforeSend = {}
        }
        let there = try await onServer()
        XCTAssertEqual(there, ["nihao", "nihao", "nihao"])
    }

    /// It couldn't be stored: nothing goes out, and the field works again with
    /// all that it showed.
    func testLettersStayWhenTheyCantBeSent() async throws {
        let model = await open(), writing = try XCTUnwrap(model.writing)
        writing.write(at: photo)
        let field = try XCTUnwrap(writing.editor), screen = compose("nihao", binding: "ni", in: field)
        XCTAssertNotNil(field.send())
        takesBack(screen, "ni", in: field)
        isDiskFull = true
        await rest(model)
        XCTAssertEqual(field.stage, .writing)
        XCTAssertTrue(field.isNotKept)
        XCTAssertEqual([field.words, field.text], ["nihao", "nihao"])
        isDiskFull = false
        screen.letters = "nihao!"
        field.screenChanged()
        await field.send()?.value
        await rest(model)
        let there = try await onServer()
        XCTAssertEqual(there, ["nihao!"])
    }

    /// The field is off and shows what the system made of the letters when it
    /// lost the focus. It has to show what "Try again" sends.
    func testWithAFullICloudTheFieldShowsWhatIsSent() async throws {
        let model = await open(), writing = try XCTUnwrap(model.writing)
        writing.write(at: photo)
        let field = try XCTUnwrap(writing.editor), screen = compose("nihao", binding: "ni", in: field)
        server.isStorageFull = true
        cloud.beforeSend = {
            screen.letters = "nihaoma"
            field.text = "nihaoma"
        }
        await field.send()?.value
        await rest(model)
        cloud.beforeSend = {}
        guard case .full = field.stage else { return XCTFail("\(field.stage)") }
        XCTAssertEqual([field.words, field.text], ["nihao", "nihao"])
        server.isStorageFull = false
        if field.mayCheck { await field.check() }
        await rest(model)
        await field.send()?.value
        await rest(model)
        let there = try await onServer()
        XCTAssertEqual(there, ["nihao"])
    }

    func testNothingComesBackAfterDeleting() async throws {
        let model = await open(), writing = try XCTUnwrap(model.writing)
        try await write("Hello", in: model, at: photo)
        writing.edit(try mine(model))
        let field = try XCTUnwrap(writing.editor), screen = Screen()
        screen.letters = "Hello"
        field.attach(screen)
        field.screenChanged()
        field.deleteFromChapter()
        takesBack(screen, "Hello w", in: field)
        await rest(model)
        let there = try await onServer()
        XCTAssertEqual(there, [])
        XCTAssertEqual(writing.unsent.map(\.text), [])
        XCTAssertEqual(try everything(), ["Hello"], "The copy")
    }

    /// The field went a moment before its place did, for example because the
    /// photo was taken out.
    func testLettersStayWhenTheFieldCantBeAskedAnyMore() async throws {
        let model = await open(), writing = try XCTUnwrap(model.writing)
        let field = writing.newWords(at: photo), screen = compose("nihao", binding: "ni", in: field)
        screen.letters = nil
        field.text = "n"
        field.text = ""
        field.leave()
        model.close()
        restart()
        XCTAssertEqual(try everything(), ["nihao"])
    }

    /// As measured on a Mac (macOS 27): whenever SwiftUI draws the field again,
    /// it puts its binding's text into it, also over letters being composed.
    private func drawsAgain(_ screen: Screen, _ field: FriendWordsEditor) {
        guard screen.letters != field.text else { return }
        screen.letters = field.text
        field.screenChanged()
    }

    /// "ni" is finished, "hao" is being composed. The person clicks on the
    /// photo, goes to the next one with the arrow key and comes back.
    func testLettersStayWhenTheNextPhotoComes() async throws {
        for binding in ["", "ni"] {
            let model = await open(), writing = try XCTUnwrap(model.writing)
            let field = writing.newWords(at: photo), screen = compose("nihao", binding: binding, in: field)
            // The focus leaves the field.
            field.keep()
            // The arrow key: the page draws again, then the field is gone.
            drawsAgain(screen, field)
            screen.isOnScreen = false
            field.leave(stopsSending: false)
            XCTAssertEqual(try everything(), ["nihao"], "The binding said \"\(binding)\"")
            let next = writing.newWords(at: photo)
            XCTAssertEqual(next.text, "nihao")
            next.text = ""
            next.leave()
            model.close()
        }
    }

    /// Nobody leaves anything: the field is only drawn again between two
    /// letters, or after the focus went and came back.
    func testLettersStayWhileThePersonGoesOnComposing() async throws {
        let model = await open(), writing = try XCTUnwrap(model.writing)
        let field = writing.newWords(at: photo), screen = compose("ni", binding: "ni", in: field)
        for letters in ["nih", "niha", "nihao"] {
            screen.letters = letters
            field.screenChanged()
            drawsAgain(screen, field)
            XCTAssertEqual([screen.letters, field.words], [letters, letters])
        }
        field.keep()
        drawsAgain(screen, field)
        // Back in the field, they delete two letters.
        screen.letters = "nih"
        field.screenChanged()
        drawsAgain(screen, field)
        field.leave()
        XCTAssertEqual(try everything(), ["nih"])
    }

    /// The binding is written after the field changed, with something else than
    /// it shows: neither letters nor a deletion may be undone by that.
    func testALateBindingIsNotPutIntoTheField() async throws {
        for (shown, late) in [("nihao", "ni"), ("nihao", ""), ("ni", "nihao")] {
            let model = await open(), writing = try XCTUnwrap(model.writing)
            let field = writing.newWords(at: photo), screen = compose("nihao", binding: "ni", in: field)
            screen.letters = shown
            field.screenChanged()
            field.text = late
            XCTAssertEqual(field.text, shown)
            field.keep()
            drawsAgain(screen, field)
            screen.isOnScreen = false
            field.leave(stopsSending: false)
            XCTAssertEqual(try everything(), [shown], "The binding said \"\(late)\"")
            let next = writing.newWords(at: photo)
            next.text = ""
            next.leave()
            model.close()
        }
    }

    /// Escape: the system takes back what was being composed, as in every
    /// field of the Mac.
    func testWhatEscapeTakesBackIsNotKept() async throws {
        let model = await open(), writing = try XCTUnwrap(model.writing)
        writing.write(at: photo)
        let field = try XCTUnwrap(writing.editor), screen = compose("nihao", binding: "ni", in: field)
        screen.letters = "ni"
        field.screenChanged()
        writing.closeEditor()
        XCTAssertEqual(try everything(), ["ni"])
    }

    /// Choosing another word, or none, is typing like any other.
    func testWhatThePersonComposesOverOrDeletesIsNotKept() async throws {
        let model = await open(), writing = try XCTUnwrap(model.writing)
        writing.write(at: photo)
        let field = try XCTUnwrap(writing.editor), screen = compose("nihao", binding: "ni", in: field)
        screen.letters = "你好"
        field.text = "你好"
        field.keep()
        XCTAssertEqual(try everything(), ["你好"])
        screen.letters = "你"
        field.screenChanged()
        writing.closeEditor()
        XCTAssertEqual(try everything(), ["你"])
    }

    /// The field on the page stays there for the next words.
    func testTheNextFieldTakesNothingFromTheOneBefore() async throws {
        let model = await open(), writing = try XCTUnwrap(model.writing)
        let field = writing.newWords(at: photo), screen = compose("Sent", binding: "Sent", in: field)
        await field.send()?.value
        await rest(model)
        let next = writing.newWords(at: photo)
        screen.letters = "Another"
        field.screenChanged()
        screen.letters = nil
        next.attach(screen)
        next.screenChanged()
        next.leave()
        XCTAssertEqual(try everything(), ["Sent"])
    }

    func testWordsThatCantBeReadNowAreNotDeletedWithoutACopy() async throws {
        try await elsewhere(anna, "From the Mac", .newUnder(photo))
        let model = await open()
        let words = try mine(model)
        model.writing?.edit(words)
        cloud.unread = [words.id]
        model.writing?.editor?.deleteFromChapter()
        await rest(model)
        let there = try await onServer()
        XCTAssertEqual(there, ["From the Mac"])
        XCTAssertEqual(model.writing?.trouble?.name, words.id)
        // Once they can be read, the person's next try works.
        cloud.unread = []
        model.writing?.takeOut(words.id)
        await rest(model)
        XCTAssertNil(model.writing?.trouble)
        XCTAssertEqual(try everything(), ["From the Mac"])
        let left = try await onServer()
        XCTAssertEqual(left, [])
    }

    /// As the app's source gives a record it couldn't have: without a creator.
    func testTheStartersOwnWordsThatCantBeReadNow() async throws {
        try await elsewhere(starter, "From my Mac", .newUnder(photo))
        for isGuest in [true, false] {
            let me = isGuest ? anna : starter
            if isGuest { try await elsewhere(anna, "Guest", .newUnder(photo)) }
            let model = await open(me)
            let words = try mine(model)
            model.writing?.edit(words)
            let c = sender(me).source
            c.unread = [words.id]; c.unreadHaveNoCreator = true
            model.writing?.editor?.deleteFromChapter()
            await rest(model)
            c.unread = []
            let mine = try sender(me).writing.contents().entries.flatMap(\.submissions).map(\.text)
            XCTAssertTrue(server.contents[words.id] != nil || mine.contains(words.text))
        }
    }

    /// Should the same chapter ever be open twice: a draft is in one field.
    func testADraftIsInOneFieldOfAllPages() async throws {
        let one = await open(), two = await open()
        one.writing?.write(at: photo)
        one.writing?.editor?.text = "Once"
        two.writing?.write(at: photo)
        XCTAssertEqual(two.writing?.editor?.text, "")
        two.writing?.closeEditor()
        one.writing?.closeEditor()
        two.writing?.write(at: photo)
        XCTAssertEqual(two.writing?.editor?.text, "Once")
        await two.writing?.editor?.send()?.value
        await rest(two)
        one.writing?.write(at: photo)
        XCTAssertEqual(one.writing?.editor?.text, "")
        let there = try await onServer()
        XCTAssertEqual(there, ["Once"])
    }

    /// Two windows: what is closed in one waits in a row of the other, too.
    func testTheOtherPageShowsWhatThisOneChanged() async throws {
        let one = await open(), two = await open()
        one.writing?.write(at: photo)
        let editor = try XCTUnwrap(one.writing?.editor)
        editor.text = "First"
        one.writing?.closeEditor()
        two.writing?.write(at: photo)
        two.writing?.editor?.text = ""
        two.writing?.closeEditor()
        one.writing?.write(at: photo)
        one.writing?.editor?.text = "Second"
        one.writing?.closeEditor()
        editor.text = "First, late"
        XCTAssertEqual(two.writing?.unsent, one.writing?.unsent)
        two.writing?.write(at: photo)
        let seen = [two.writing?.editor?.text].compactMap { $0 } + (two.writing?.unsent.map(\.text) ?? [])
        XCTAssertEqual(Set(seen), ["First, late", "Second"])
    }

    /// Nothing goes on by itself: the page only looks what became of it.
    func testADeletionThatDidNotArriveIsNotSentAgain() async throws {
        for restarts in [false, true] {
            var (page, name) = try await deletionInTrouble([.never])
            let before = deletions()
            if !restarts {
                await page.refresh()
                await rest(page)
                callOff(on: page)
            } else {
                page.close()
                restart()
                page = await open()
            }
            await page.refresh()
            await rest(page)
            let left = try await onServer()
            XCTAssertEqual(left, ["Mine"])
            XCTAssertEqual(deletions(), before)
            XCTAssertEqual(try sender(anna).notes(), [])
            XCTAssertEqual(page.writing?.mayEdit(try mine(page)), true)
            page.close()
        }
    }

    func testTryingATakeOutAgainHasACopyOfWhatItDeletes() async throws {
        try await elsewhere(anna, "First version", .newUnder(photo))
        let model = await open()
        let words = try mine(model)
        model.writing?.edit(words)
        cloud.deliveries = [.never]
        model.writing?.editor?.deleteFromChapter()
        await rest(model)
        try await elsewhere(anna, "Better words from the Mac", .edit(words.id))
        await model.refresh()
        XCTAssertEqual(texts(model), ["Better words from the Mac"])
        model.writing?.takeOut(try XCTUnwrap(model.writing?.trouble).name)
        await rest(model)
        let left = try await onServer()
        let copies = try kept().flatMap(\.submissions).map(\.text)
        XCTAssertTrue(left.contains("Better words from the Mac") || copies.contains("Better words from the Mac"), "Deleted without a copy")
    }

    /// In one window the words are open to be changed, in the other they are
    /// deleted. Whatever becomes of the field, and whenever, its words get a row.
    func testDeletingLeavesWhatAnotherPageWrites() async throws {
        for step in ["Done meanwhile", "closed meanwhile", "Done after", "closed after"] {
            try await elsewhere(anna, "Mine", .newUnder(photo))
            let one = await open(), two = await open(), words = try mine(one)
            two.writing?.edit(words)
            let field = try XCTUnwrap(two.writing?.editor)
            field.text = "Mine, changed"
            let act = { if step.hasPrefix("Done") { _ = field.send() } else { two.writing?.closeEditor() } }
            cloud.beforeSend = {
                self.cloud.beforeSend = {}
                if step.hasSuffix("meanwhile") { act() }
                await self.rest(two)
            }
            one.writing?.takeOut(words.id)
            await rest(one)
            if step.hasSuffix("after") { act() }
            await rest(two)
            let left = try await onServer()
            XCTAssertEqual(left, [], step)
            XCTAssertEqual(two.writing?.unsent.map(\.text), ["Mine, changed"], step)
            two.writing?.open(try XCTUnwrap(two.writing?.unsent.first))
            two.writing?.editor?.text = ""
            two.close()
            one.close()
        }
    }

    /// Already while it reads, before anything is noted or sent.
    func testNothingChangesWordsOnceTheirDeletionIsConfirmed() async throws {
        try await elsewhere(anna, "Mine", .newUnder(photo))
        let one = await open(), two = await open(), words = try mine(one)
        two.writing?.edit(words)
        let field = try XCTUnwrap(two.writing?.editor)
        field.text = "Mine, changed"
        let before = cloud.sent.count
        var offered: [Bool?] = [], sending: Task<Void, Never>?
        cloud.beforePage = {
            self.cloud.beforePage = {}
            offered = [one, two].map { $0.writing?.mayEdit(words) }
            sending = field.send()
        }
        one.writing?.takeOut(words.id)
        await rest(one)
        await sending?.value
        await rest(two)
        XCTAssertEqual(offered, [false, false])
        XCTAssertNotNil(sending)
        XCTAssertEqual(cloud.sent.count, before + 1)
        let left = try await onServer()
        XCTAssertEqual(left, [])
        two.writing?.closeEditor()
        XCTAssertEqual(two.writing?.unsent.map(\.text), ["Mine, changed"])
    }

    /// The copy of what is deleted never goes into the piece that holds an
    /// unsent change of the same words.
    func testTheCopyLeavesUnsentWordsInTheirRow() async throws {
        try await elsewhere(anna, "Mine", .newUnder(photo))
        let one = await open(), two = await open(), words = try mine(one)
        two.writing?.edit(words)
        two.writing?.editor?.text = "Mine, changed"
        server.isReachable = false
        await two.writing?.editor?.send()?.value
        await rest(two)
        XCTAssertEqual(two.writing?.unsent.map(\.text), ["Mine, changed"])
        server.isReachable = true
        try await elsewhere(anna, "From the Mac", .edit(words.id))
        one.writing?.takeOut(words.id)
        await rest(one)
        let left = try await onServer()
        XCTAssertEqual(left, [])
        XCTAssertTrue(try kept().flatMap(\.submissions).contains { $0.text == "From the Mac" })
        for page in [one, two] {
            XCTAssertEqual(page.writing?.unsent.map(\.text), ["Mine, changed"])
            XCTAssertEqual(page.writing?.unsent.map(\.state), [.notAdded])
        }
    }

    /// Left while the deletion is on its way, and back before it is over: no
    /// page offers to change the words.
    func testNoPencilWhileAClosedPageStillDeletes() async throws {
        try await write("Mine", in: await open(), at: photo)
        let old = await open()
        old.writing?.edit(try mine(old))
        var offered: Bool?, opened = false
        cloud.beforeSend = {
            self.cloud.beforeSend = {}
            old.close()
            let page = await self.open()
            guard let words = try? self.mine(page) else { return }
            offered = page.writing?.mayEdit(words)
            page.writing?.edit(words)
            opened = page.writing?.editor != nil
        }
        old.writing?.editor?.deleteFromChapter()
        await rest(old)
        XCTAssertEqual(offered, false)
        XCTAssertFalse(opened)
        let left = try await onServer()
        XCTAssertEqual(left, [])
    }

    /// The answer to new words is lost, and they stand in the chapter: changed
    /// now, they would be two rows, and both could be added.
    func testNewWordsWithoutAnAnswerCantBeChangedYet() async throws {
        let page = await open()
        cloud.deliveries = [.answerLost, .never]
        try await write("Mine", in: page, at: photo)
        await rest(page)
        XCTAssertEqual(texts(page), ["Mine"])
        let row = try XCTUnwrap(page.writing?.unsent.first)
        XCTAssertEqual(row.state, .unanswered)
        XCTAssertEqual(page.writing?.mayEdit(try mine(page)), false)
        await page.writing?.check(row)
        XCTAssertEqual(page.writing?.unsent, [])
        XCTAssertEqual(page.writing?.mayEdit(try mine(page)), true)
    }

    private func deletions() -> Int { cloud.sent.count { $0.contains { $0.type == FriendTestCloud.deletion } } }

    /// "Delete", and it doesn't get there.
    private func deletionInTrouble(_ deliveries: [FriendTestServer.Delivery]) async throws -> (page: FriendReadingModel, name: String) {
        if try await onServer().isEmpty { try await write("Mine", in: await open(), at: photo) }
        let page = await open(), words = try mine(page)
        page.writing?.edit(words)
        cloud.deliveries = deliveries
        server.isReachable = !deliveries.isEmpty
        page.writing?.editor?.deleteFromChapter()
        await rest(page)
        XCTAssertEqual(page.writing?.trouble?.name, words.id)
        return (page, words.id)
    }

    /// "Cancel" before anything went out: nothing is ever sent.
    func testCancelEndsADeletionThatNeverWentOut() async throws {
        let (page, name) = try await deletionInTrouble([])
        callOff(on: page)
        await rest(page)
        XCTAssertNil(page.writing?.trouble)
        XCTAssertEqual(try sender(anna).notes(), [])
        XCTAssertEqual(page.writing?.mayEdit(try mine(page)), true)
        server.isReachable = true
        await page.refresh()
        await rest(page)
        page.close()
        restart()
        let next = await open()
        XCTAssertEqual(texts(next), ["Mine"])
        XCTAssertEqual(next.writing?.mayEdit(try mine(next)), true)
        XCTAssertEqual(next.writing?.unsent, [])
        let left = try await onServer()
        XCTAssertEqual(left, ["Mine"])
        XCTAssertEqual(deletions(), 0)
    }

    /// The alert says "No connection". The network comes back, the app or a
    /// second window reads, and only then the person answers.
    func testNothingIsDeletedWhileTheAlertStillAsks() async throws {
        for tries in [false, true] {
            let (page, name) = try await deletionInTrouble([])
            server.isReachable = true
            await page.refresh()
            await rest(page)
            let second = await open()
            XCTAssertEqual(second.writing?.mayEdit(try mine(second)), false)
            XCTAssertNil(second.writing?.trouble)
            XCTAssertEqual(page.writing?.trouble?.name, name)
            XCTAssertEqual(deletions(), 0)
            if tries { page.writing?.takeOut(name) } else { callOff(on: page) }
            await rest(page)
            await second.refresh()
            await rest(second)
            let left = try await onServer()
            XCTAssertEqual(left, tries ? [] : ["Mine"])
            XCTAssertNil(page.writing?.trouble)
            page.close()
            second.close()
        }
    }

    private func callOff(on page: FriendReadingModel) { if let trouble = page.writing?.trouble { page.writing?.callOff(trouble) } }

    private func two() async throws -> (page: FriendReadingModel, a: FriendChapterPage.Words, b: FriendChapterPage.Words) {
        for text in ["A", "B"] { try await elsewhere(anna, text, .newUnder(photo)) }
        let page = await open()
        let all = page.page?.days.flatMap(\.photos).flatMap(\.words) ?? []
        return (page, try XCTUnwrap(all.first { $0.text == "A" }), try XCTUnwrap(all.first { $0.text == "B" }))
    }

    /// The question for B is open, on this page or another, while A goes: its
    /// yes is refused, and the field stays, until A is answered for.
    func testOneDeletionAtATime() async throws {
        for (inSecond, fails) in [(false, true), (true, true), (true, false)] {
            let (page, a, b) = try await two(), second = await open()
            let asked = inSecond ? second : page
            var offered: [Bool] = []
            func press(_ field: FriendWordsEditor?) {
                offered.append(field?.mayDelete == true)
                field?.deleteFromChapter()
            }
            page.writing?.edit(a)
            let first = page.writing?.editor
            if inSecond { asked.writing?.edit(b) }
            if fails { cloud.deliveries = [.never] }
            cloud.beforeSend = {
                self.cloud.beforeSend = {}
                asked.writing?.edit(b)
                press(asked.writing?.editor)
            }
            first?.deleteFromChapter()
            let field = inSecond ? asked.writing?.editor : nil
            press(field)
            await rest(page)
            let sheet = try XCTUnwrap(asked.writing?.editor)
            XCTAssertEqual(sheet.record, b.id)
            XCTAssertEqual(page.writing?.trouble?.name, fails ? a.id : nil)
            if fails { press(sheet) }
            await rest(page)
            XCTAssertFalse(offered.contains(true))
            XCTAssertFalse(sheet.isDone)
            page.writing?.takeOut(a.id)
            await rest(page)
            await second.refresh()
            await rest(second)
            var left = try await onServer()
            XCTAssertEqual(left, ["B"])
            XCTAssertTrue(sheet.mayDelete)
            sheet.deleteFromChapter()
            await rest(asked)
            left = try await onServer()
            XCTAssertEqual(left, [])
            page.close()
            second.close()
        }
    }

    /// However the first one ends, others can be deleted again, on every page.
    func testDeletingNeverStaysLocked() async throws {
        for way in ["Cancel", "closed", "closed meanwhile", "account", "account meanwhile", "ended", "full disk"] {
            for goesOut in [false, true] {
                var (page, a, b) = try await two()
                var second = await open()
                let leave = { page.close(forgetting: way.hasPrefix("account")) }
                page.writing?.edit(a)
                server.isReachable = goesOut
                if goesOut { cloud.deliveries = [.never] }
                if way == "full disk" { isDiskFull = true }
                cloud.beforeSend = {
                    self.cloud.beforeSend = {}
                    if way.hasSuffix("meanwhile") { leave() }
                }
                page.writing?.editor?.deleteFromChapter()
                if way.hasSuffix("meanwhile"), !goesOut { leave() }
                await rest(page)
                isDiskFull = false
                server.isReachable = true
                switch way {
                case "Cancel", "full disk":
                    XCTAssertEqual(page.writing?.trouble?.name, a.id, way)
                    callOff(on: page)
                case "closed", "account": leave()
                case "ended":
                    restart()
                    second = await open()
                default: break
                }
                await rest(page)
                await rest(second)
                (cloud.beforeSend, cloud.deliveries) = ({}, [])
                second.writing?.edit(b)
                XCTAssertEqual(second.writing?.editor?.mayDelete, true, "\(way), \(goesOut)")
                second.writing?.editor?.deleteFromChapter()
                await rest(second)
                var left = try await onServer()
                XCTAssertEqual(left, ["A"], "\(way), \(goesOut)")
                second.writing?.takeOut(a.id)
                await rest(second)
                left = try await onServer()
                XCTAssertEqual(left, [], "\(way), \(goesOut)")
                second.close()
                page.close()
            }
        }
    }

    /// Let go of without `close`, with and without a field that is still open.
    func testAPageThatIsGoneLocksNothing() async throws {
        for (hasField, fails) in [(false, true), (true, true), (true, false)] {
            var page: FriendReadingModel?
            let a: FriendChapterPage.Words, b: FriendChapterPage.Words
            (page, a, b) = try await two()
            let second = await open()
            page?.writing?.edit(a)
            server.isReachable = false
            page?.writing?.editor?.deleteFromChapter()
            if hasField { page?.writing?.edit(b) }
            weak var gone = page
            if fails {
                await rest(try XCTUnwrap(page))
                XCTAssertEqual(page?.writing?.trouble?.name, a.id)
            }
            page = nil
            try await wait(until: "the page is gone") { gone == nil }
            XCTAssertNil(gone)
            for _ in 0 ..< 1000 { await Task.yield() }
            server.isReachable = true
            await second.refresh()
            await rest(second)
            XCTAssertEqual(second.writing?.mayDelete, true, "\(hasField), \(fails)")
            for (words, rest) in [(b, ["A"]), (a, [])] {
                second.writing?.takeOut(words.id)
                await self.rest(second)
                let left = try await onServer()
                XCTAssertEqual(left, rest, "\(hasField), \(fails)")
            }
            second.close()
        }
    }

    /// The look fails for a moment, and the read right after it works: after
    /// "Cancel", and while the page does something else.
    func testAReadAfterAFailedLookLooksAgain() async throws {
        for writes in [false, true] {
            let (page, name) = try await deletionInTrouble([.never])
            if writes { server.isReachable = false }
            var calls = 0
            if !writes {
                cloud.beforePage = {
                    calls += 1
                    self.server.isReachable = calls > 1
                }
            }
            callOff(on: page)
            await rest(page)
            cloud.beforePage = {}
            if writes {
                XCTAssertEqual(page.writing?.mayDelete, false)
                server.isReachable = true
                try await write("More", in: page, at: photo)
                await rest(page)
            }
            XCTAssertEqual(page.writing?.mayDelete, true, "Writes: \(writes)")
            XCTAssertEqual(try sender(anna).notes(), [])
            page.close()
        }
    }

    /// The refresh works each time, and the look never does.
    func testAFailedLookIsNotRepeatedForEver() async throws {
        let (page, _) = try await deletionInTrouble([.never])
        let before = cloud.reads
        isJournalStuck = true
        callOff(on: page)
        await rest(page)
        XCTAssertEqual(page.writing?.isWorking, false)
        XCTAssertLessThan(cloud.reads, before + 20)
        XCTAssertEqual(page.writing?.mayDelete, false)
        isJournalStuck = false
        await page.refresh()
        await rest(page)
        XCTAssertEqual(page.writing?.mayDelete, true)
    }

    /// The alert goes away late, when "Try again" has already failed, too.
    func testAnOldAlertDoesNotEndTheNextOne() async throws {
        let (page, name) = try await deletionInTrouble([])
        let old = try XCTUnwrap(page.writing?.trouble)
        page.writing?.takeOut(name)
        await rest(page)
        let new = try XCTUnwrap(page.writing?.trouble)
        XCTAssertNotEqual(old, new)
        page.writing?.callOff(old)
        XCTAssertEqual(page.writing?.trouble, new)
        page.writing?.callOff(new)
        XCTAssertNil(page.writing?.trouble)
    }

    /// A request may have gone out, the app ended, and there is no network to
    /// look: until then nothing is deleted, and adding still works as ever.
    func testAfterARestartWithoutANetworkDeletingWaitsForTheLook() async throws {
        let (old, a, b) = try await two(), seen = old.seen
        old.writing?.edit(a)
        cloud.deliveries = [.never]
        old.writing?.editor?.deleteFromChapter()
        await rest(old)
        restart()
        server.isReachable = false
        let page = FriendReadingModel(
            card: old.card, tools: FriendReadingTools(
                read: { [sender = sender(anna)] in try await sender.read().reading }, names: { [:] }, picture: { _ in nil }, keepOnly: { _ in },
                close: {}, sender: sender(anna)
            ), earlier: seen
        )
        await page.refresh()
        await rest(page)
        XCTAssertEqual(texts(page).sorted(), ["A", "B"])
        XCTAssertEqual(page.writing?.mayEdit(a), false)
        page.writing?.edit(b)
        XCTAssertEqual(page.writing?.editor?.maySend, true)
        XCTAssertEqual(page.writing?.editor?.mayDelete, false)
        server.isReachable = true
        await page.refresh()
        await rest(page)
        XCTAssertEqual(page.writing?.editor?.mayDelete, true)
        XCTAssertEqual(page.writing?.mayEdit(a), true)
        XCTAssertEqual(deletions(), 1)
    }

    /// "Try again" while a second window looks after the first try.
    func testTryingAgainWhileAnotherPageLooks() async throws {
        let second = await open()
        let (page, name) = try await deletionInTrouble([.never])
        var answered = false
        cloud.onPage = {
            // Both reads are under way before either goes on.
            if !answered, second.writing?.isWorking == true {
                answered = true
                page.writing?.takeOut(name)
            }
            for _ in 0 ..< 50 { await Task.yield() }
        }
        await second.refresh()
        await rest(second)
        await rest(page)
        XCTAssertTrue(answered)
        let left = try await onServer()
        XCTAssertEqual(left, [])
        XCTAssertNil(page.writing?.trouble)
    }

    /// Two drafts of a change, from two windows. One goes with the words; the
    /// other has a row, which offers nothing until they are gone.
    func testARowDoesNotOfferToChangeWhatIsBeingDeleted() async throws {
        try await write("Mine", in: await open(), at: photo)
        let one = await open(), two = await open(), words = try mine(one)
        one.writing?.edit(words)
        one.writing?.editor?.text = "Mine, one"
        two.writing?.edit(words)
        two.writing?.editor?.text = "Mine, two"
        two.writing?.closeEditor()
        var busy: [Bool?] = []
        cloud.beforeSend = {
            self.cloud.beforeSend = {}
            guard let row = two.writing?.unsent.first else { return }
            busy = [one, two].map { $0.writing?.isBusy(row) }
            two.writing?.open(row)
            XCTAssertNil(two.writing?.editor)
        }
        one.writing?.editor?.deleteFromChapter()
        await rest(one)
        await rest(two)
        XCTAssertEqual(busy, [true, true])
        let row = try XCTUnwrap(two.writing?.unsent.first)
        XCTAssertEqual(row.text, "Mine, two")
        XCTAssertEqual(two.writing?.isBusy(row), false)
    }

    /// What was typed when "Delete" was pressed waits where it was, unless the
    /// words were deleted: then it is set aside with them.
    func testWhatWasTypedStaysIfTheWordsStay() async throws {
        try await write("Mine", in: await open(), at: photo)
        for answer in ["Cancel", "left", "ended", "full disk", "Try again"] {
            var page = await open()
            page.writing?.edit(try mine(page))
            let editor = try XCTUnwrap(page.writing?.editor)
            if editor.text == "Mine" { editor.text = "Mine, changed" }
            XCTAssertEqual(editor.text, "Mine, changed", answer)
            server.isReachable = false
            editor.deleteFromChapter()
            await rest(page)
            let name = try XCTUnwrap(page.writing?.trouble).name
            isDiskFull = answer == "full disk"
            if answer == "Try again" {
                server.isReachable = true
                page.writing?.takeOut(name)
            } else if answer != "left", answer != "ended" {
                callOff(on: page)
            }
            await rest(page)
            isDiskFull = false
            server.isReachable = true
            page.close()
            if answer != "left" { restart() }
            page = await open()
            XCTAssertEqual(texts(page), answer == "Try again" ? [] : ["Mine"], answer)
            XCTAssertEqual(page.writing?.unsent, [], answer)
            page.close()
        }
        XCTAssertEqual(deletions(), 1)
        XCTAssertTrue(try kept().flatMap(\.submissions).contains { $0.text == "Mine, changed" && $0.isSetAside == true })
    }

    /// It may have gone out: "Cancel" only looks. It didn't land.
    func testCancelLooksWhatBecameOfADeletionAndTheWordsStay() async throws {
        let (page, name) = try await deletionInTrouble([.never])
        let before = deletions()
        callOff(on: page)
        await rest(page)
        await page.refresh()
        await rest(page)
        let left = try await onServer()
        XCTAssertEqual(left, ["Mine"])
        XCTAssertEqual(deletions(), before, "Sent again")
        XCTAssertEqual(try sender(anna).notes(), [])
        XCTAssertEqual(page.writing?.mayEdit(try mine(page)), true)
    }

    /// Nor is it sent again if the look has to wait, or the app ends first.
    func testCancelHoldsUntilItCanLook() async throws {
        for ends in [false, true] {
            var (page, name) = try await deletionInTrouble([.never])
            let before = deletions()
            server.isReachable = false
            callOff(on: page)
            await rest(page)
            XCTAssertEqual(page.writing?.mayEdit(try mine(page)), false)
            if ends {
                page.close()
                restart()
            }
            server.isReachable = true
            if ends { page = await open() } else { await page.refresh() }
            await rest(page)
            let left = try await onServer()
            XCTAssertEqual(left, ["Mine"], "Ends: \(ends)")
            XCTAssertEqual(deletions(), before, "Sent again")
            XCTAssertEqual(page.writing?.mayEdit(try mine(page)), true)
            page.close()
        }
    }

    /// It had landed, and only its answer was lost.
    func testCancelComesTooLateForADeletionThatLanded() async throws {
        try await write("Mine", in: await open(), at: photo)
        let page = await open()
        page.writing?.edit(try mine(page))
        cloud.deliveries = [.answerLost]
        cloud.meanwhile = { self.server.isReachable = false }
        page.writing?.editor?.deleteFromChapter()
        await rest(page)
        cloud.meanwhile = {}
        callOff(on: page)
        await rest(page)
        server.isReachable = true
        await page.refresh()
        await rest(page)
        XCTAssertEqual(texts(page), [])
        XCTAssertEqual(try sender(anna).notes(), [])
        XCTAssertTrue(try kept().flatMap(\.submissions).contains { $0.text == "Mine" })
    }

    /// "Cancel" without a network, then "Delete" once more: that is a new yes.
    func testDeletingAgainAfterCancel() async throws {
        let (page, name) = try await deletionInTrouble([.never])
        server.isReachable = false
        callOff(on: page)
        await rest(page)
        server.isReachable = true
        page.writing?.takeOut(name)
        await rest(page)
        let left = try await onServer()
        XCTAssertEqual(left, [])
        XCTAssertNil(page.writing?.trouble)
    }

    /// A read while the field is open couldn't get the text: there would be no
    /// copy, so nothing is deleted, and the person hears it.
    func testDeletingWordsThatCouldNotBeRead() async throws {
        try await write("Mine", in: await open(), at: photo)
        let page = await open(), words = try mine(page)
        page.writing?.edit(words)
        let editor = try XCTUnwrap(page.writing?.editor)
        cloud.unread = [words.id]
        await page.refresh()
        editor.deleteFromChapter()
        await rest(page)
        XCTAssertEqual(page.writing?.trouble?.name, words.id)
        cloud.unread = []
        await page.refresh()
        await rest(page)
        XCTAssertEqual(deletions(), 0)
        page.writing?.takeOut(words.id)
        await rest(page)
        let left = try await onServer()
        XCTAssertEqual(left, [])
        XCTAssertTrue(try kept().flatMap(\.submissions).contains { $0.text == "Mine" })
    }

    /// Back before the deletion of a page that closed is over.
    func testTheReopenedPageDropsWordsTheClosedOneDeleted() async throws {
        try await write("Mine", in: await open(), at: photo)
        let old = await open()
        old.writing?.edit(try mine(old))
        var next: FriendReadingModel?
        cloud.beforeSend = {
            self.cloud.beforeSend = {}
            old.close()
            next = await self.open()
        }
        old.writing?.editor?.deleteFromChapter()
        await rest(old)
        let page = try XCTUnwrap(next)
        await rest(page)
        XCTAssertEqual(texts(page), [])
    }

    /// And if its first read began before the deletion landed.
    func testAnOlderReadDoesNotBringDeletedWordsBack() async throws {
        try await write("Mine", in: await open(), at: photo)
        let old = await open(), sender = sender(anna)
        old.writing?.edit(try mine(old))
        var isHeld = false, go: CheckedContinuation<Void, Never>?
        let next = FriendReadingModel(
            card: old.card, tools: FriendReadingTools(
                read: {
                    let reading = try await sender.read().reading
                    if !isHeld {
                        isHeld = true
                        await withCheckedContinuation { go = $0 }
                    }
                    return reading
                }, names: { [:] }, picture: { _ in nil }, keepOnly: { _ in }, close: {}, sender: sender
            )
        )
        var reading: Task<Void, Never>?
        cloud.beforeSend = {
            self.cloud.beforeSend = {}
            old.close()
            reading = Task { await next.refresh() }
            try? await self.wait(until: "the read is under way") { go != nil }
        }
        old.writing?.editor?.deleteFromChapter()
        await rest(old)
        go?.resume()
        await reading?.value
        await rest(next)
        XCTAssertNotNil(go)
        XCTAssertEqual(texts(next), [])
    }

    /// The page closes before it could say that there is no connection: the
    /// words are there on the next opening, and can be changed or deleted.
    func testADeletionConfirmedOfflineIsNotCarriedOutLater() async throws {
        try await write("Mine", in: await open(), at: photo)
        let old = await open()
        old.writing?.edit(try mine(old))
        server.isReachable = false
        old.writing?.editor?.deleteFromChapter()
        old.close()
        await rest(old)
        restart()
        server.isReachable = true
        let page = await open()
        XCTAssertEqual(texts(page), ["Mine"])
        XCTAssertEqual(page.writing?.mayEdit(try mine(page)), true)
        XCTAssertEqual(deletions(), 0)
        XCTAssertEqual(try sender(anna).notes(), [])
    }

    /// What can't be noted first isn't sent.
    func testADeletionThatCantBeNoted() async throws {
        try await write("Mine", in: await open(), at: photo)
        let page = await open()
        page.writing?.edit(try mine(page))
        page.writing?.editor?.text = "Mine, changed"
        sender(anna).journal.close()
        page.writing?.editor?.deleteFromChapter()
        await rest(page)
        XCTAssertNotNil(page.writing?.trouble)
        XCTAssertEqual(try kept().compactMap(\.draft).map(\.text), ["Mine, changed"])
        XCTAssertEqual(deletions(), 0)
    }

    /// Autosaved, then the disk is full and there is no network: "Add".
    func testNotAddedIsSaidAlsoWithAFullDisk() async throws {
        let model = await open()
        model.writing?.write(at: photo)
        let editor = try XCTUnwrap(model.writing?.editor)
        editor.text = "Precious"
        editor.keep()
        isDiskFull = true
        server.isReachable = false
        await editor.send()?.value
        await rest(model)
        XCTAssertTrue(!editor.isDone || model.writing?.unsent.isEmpty == false, "The field closed as if it were added")
    }

    func testClosingThePageRightAfterDeleting() async throws {
        try await write("Mine", in: await open(), at: photo)
        restart()
        let model = await open()
        model.writing?.edit(try mine(model))
        model.writing?.editor?.deleteFromChapter()
        model.close()
        await rest(model)
        let left = try await onServer()
        XCTAssertEqual(left, [])
    }

    func testDoneThenTheSheetIsSwipedAwayAndChangedElsewhere() async throws {
        try await elsewhere(anna, "First", .newUnder(photo))
        let model = await open()
        let words = try mine(model)
        model.writing?.edit(words)
        let editor = try XCTUnwrap(model.writing?.editor)
        editor.text = "First, by phone"
        try await elsewhere(anna, "First, by Mac", .edit(words.id))
        let sending = editor.send()
        model.writing?.closeEditor()
        await sending?.value
        await rest(model)
        XCTAssertFalse(model.writing?.unsent.isEmpty ?? true, "Nothing says that they weren't added")
    }

    /// The page closes while the words are on their way, and opens again without a network. A word finished late waits.
    func testAPageAsSeenBeforeDoesNotAddTheSameWordsAgain() async throws {
        let before = await open()
        before.writing?.write(at: photo)
        let editor = try XCTUnwrap(before.writing?.editor)
        editor.text = "Red"
        cloud.meanwhile = {
            self.cloud.meanwhile = {}
            editor.text = "Red leaves"
            before.close()
            self.server.isReachable = false
        }
        await editor.send()?.value
        let sender = sender(anna)
        let model = FriendReadingModel(card: before.card, tools: FriendReadingTools(
            read: { try await sender.read().reading }, names: { [:] }, picture: { _ in nil }, keepOnly: { _ in }, close: {}, sender: sender
        ), earlier: before.seen)
        await model.refresh()
        let row = try XCTUnwrap(model.writing?.unsent.first)
        server.isReachable = true
        await model.writing?.tryAgain(row)
        await model.writing?.editor?.send()?.value
        await rest(model)
        let sent = try await onServer()
        XCTAssertEqual(sent, ["Red leaves"], "The same words stand there twice")
    }

    /// Two windows: the second one wasn't read since the first one added the words.
    func testASecondPageDoesNotAddTheSameWordsAgain() async throws {
        let first = await open(), second = await open()
        first.writing?.write(at: photo)
        let editor = try XCTUnwrap(first.writing?.editor)
        editor.text = "Red"
        cloud.meanwhile = {
            self.cloud.meanwhile = {}
            editor.text = "Red leaves"
        }
        await editor.send()?.value
        await rest(first)
        second.writing?.write(at: nil)
        second.writing?.closeEditor()
        let row = try XCTUnwrap(second.writing?.unsent.first)
        await second.writing?.tryAgain(row)
        await second.writing?.editor?.send()?.value
        await rest(second)
        let sent = try await onServer()
        XCTAssertEqual(sent, ["Red leaves"], "The same words stand there twice")
    }

    /// Two windows: the second one still shows what the words said before another device changed them.
    func testAnOldPageDoesNotCallUnsentWordsSettled() async throws {
        try await elsewhere(anna, "Red", .newUnder(photo))
        let old = await open()
        let words = try mine(old)
        try await elsewhere(anna, "Blue", .edit(words.id))
        let model = await open()
        XCTAssertEqual(texts(model), ["Blue"])
        model.writing?.edit(try mine(model))
        let editor = try XCTUnwrap(model.writing?.editor)
        editor.text = "Red"
        server.isReachable = false
        await editor.send()?.value
        await rest(model)
        XCTAssertEqual(model.writing?.unsent.map(\.text), ["Red"])
        old.writing?.write(at: nil)
        old.writing?.closeEditor()
        server.isReachable = true
        await model.refresh()
        await rest(model)
        let sent = try await onServer()
        XCTAssertEqual(model.writing?.unsent.map(\.text), ["Red"], "Not in the chapter, and nothing says so")
    }
}
