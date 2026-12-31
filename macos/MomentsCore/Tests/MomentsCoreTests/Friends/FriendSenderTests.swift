import XCTest
@testable import MomentsCore

/// Whatever happens to a request, the person hears only what is certain, and
/// nothing goes out twice.
@MainActor
final class FriendSenderTests: XCTestCase {
    private typealias Server = FriendTestServer
    private typealias Target = FriendPost.Words.Target
    private static let zoneName = "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE"
    private let anna = "_anna", starter = "_starter"
    private let zone = FriendChapterZone(zoneName: zoneName, zoneOwnerName: "_starter", database: .sharedDatabase)!
    private var annasRecord: String { FriendRecordName.writer(account: anna, zoneName: Self.zoneName) }
    private var root: URL!
    private var server: Server!
    private var cloud: Cloud!
    private var journal: FriendJournal!
    private var writing: MyWriting!

    /// The test server as Anna's device reaches it.
    @MainActor
    private final class Cloud: FriendChapterSource, FriendChapterSink {
        let server: Server
        var me = "_anna"
        /// How the next requests travel; `.now` once it is empty.
        var deliveries: [Server.Delivery] = []
        /// Changes the next answer on its way.
        var answering: ((FriendAnswer) -> FriendAnswer)?
        /// Runs while a request is under way.
        var meanwhile: () async -> Void = {}
        var unread: Set<String> = []
        var sent: [[FriendSave]] = []
        var tickets: [Int] = []
        var reads = 0

        init(_ server: Server) { self.server = server }

        func account() async throws -> String { me }

        func page(after token: Int?, withPictures: Bool, check: () throws -> Void) async throws -> FriendReadPage<Int> {
            reads += 1
            let page: Server.Page
            do { page = try server.page(for: me, after: token ?? 0, limit: 2) } catch {
                throw error as? Server.ReadFailure == .offline ? FriendReadFailure.wait(seconds: 0) : .notThere
            }
            try check()
            let items = page.records.map { version in
                var record = version.record
                record.isRead = !unread.contains(record.name)
                return FriendReadPage<Int>.Item(record: record, systemFields: Data("\(version.tag)".utf8))
            }
            return FriendReadPage(items: items, deleted: page.deleted, members: nil, token: page.token, moreComing: page.moreComing)
        }

        func request(_ saves: [FriendSave]) throws -> [FriendSave] { saves }

        func send(_ saves: [FriendSave]) async -> FriendAnswer {
            sent.append(saves)
            let result = server.send(.init(sender: me, saves: saves.map { save in
                .init(type: save.type, name: save.name, tag: save.systemFields.flatMap { Int(String(decoding: $0, as: UTF8.self)) },
                      fields: save.fields)
            }), deliveries.isEmpty ? .now : deliveries.removeFirst())
            tickets.append(result.ticket)
            var answer = FriendAnswer(records: [:], whole: nil)
            switch result.answer {
            case .done: for save in saves { answer.records[save.name] = .saved }
            case .unknown: answer.whole = .wait(seconds: 0)
            case .refused(let why):
                for save in saves {
                    let trouble: FriendSendTrouble = switch why[save.name] {
                    case .conflict: .conflict
                    case .gone: .gone
                    case .storageFull: .storageFull
                    case .notAllowed, .zoneGone: .noAccess
                    case .tooMany: .tooLarge
                    case nil: .together
                    default: .other("\(String(describing: why[save.name]))")
                    }
                    answer.records[save.name] = .refused(trouble)
                }
            }
            if let change = answering { answer = change(answer); answering = nil }
            await meanwhile()
            return answer
        }
    }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("FriendSenderTests-\(UUID().uuidString)")
        server = Server(owner: starter, members: [anna])
        server.send(.init(sender: starter, saves: [
            .init(type: "Trip", name: annasRecord, tag: nil, fields: ["name": .string(FriendWriting.admitted().stored)])
        ]))
        cloud = Cloud(server)
        open()
    }

    override func tearDown() async throws {
        let contents = cloud.sent.flatMap { $0 }.filter { $0.type != "Trip" && $0.systemFields == nil }.map(\.name)
        XCTAssertEqual(contents.count, Set(contents).count, "Something was sent twice")
        try? FileManager.default.removeItem(at: root)
    }

    /// Also again, as after the app was killed.
    private func open(journalDisk: MyWritingDisk = .live, wordsDisk: MyWritingDisk = .live) {
        journal = FriendJournal(root: root.appendingPathComponent("journal"), accountID: anna, disk: journalDisk)
        writing = MyWriting(root: root.appendingPathComponent("words"), accountID: anna, disk: wordsDisk)
    }

    private func sender() -> FriendSender<Cloud, Cloud> {
        FriendSender(zone: zone, account: anna, journal: journal, writing: writing, source: cloud, sink: cloud)
    }

    private func seen() async throws -> FriendWholeChapter {
        try await FriendChapterReader(zone: zone, account: anna, source: cloud).read()
    }

    private func words(_ text: String, _ target: Target = .newInChapter, id: String = "w") -> FriendPost {
        FriendPost(words: [.init(writingID: id, text: text, target: target)])
    }

    private func post(_ text: String = "One", _ target: Target = .newInChapter) async throws -> FriendPostOutcome {
        try await sender().post(words(text, target), seen: seen())
    }

    private var unfinished: [FriendAction] { get throws { try journal.contents().actions } }
    private var outcomes: [MyWriting.Submission.Outcome] {
        get throws { try writing.contents().entries.flatMap(\.submissions).map(\.outcome) }
    }

    private func texts() async throws -> [String] { try await seen().reading.entries.map(\.text) }

    private func assertEnded(_ expected: [MyWriting.Submission.Outcome], line: UInt = #line) throws {
        XCTAssertEqual(try unfinished, [], line: line)
        XCTAssertEqual(try outcomes, expected, line: line)
    }

    // MARK: Every way a request can travel

    func testPhotosAndTheirWordsGoInOneRequest() async throws {
        let seen = try await seen()
        let period = try XCTUnwrap(seen.reading.writers[anna]?.period)
        let ids = FriendPhotoID.newGroup([.taken("20261129T080000"), .undated(added: nil)], period: period)
        let picture = SyncAssetRef(sha256: "h", byteCount: 1, pixelWidth: 1, pixelHeight: 1)
        let outcome = try await sender().post(FriendPost(
            photos: ids.map { .init(id: $0, picture: picture) },
            words: [.init(writingID: "w", text: "Hello", target: .newUnder(ids[0]))]
        ), seen: seen)
        XCTAssertEqual(outcome, .added(notThereNow: []))
        XCTAssertEqual(cloud.sent.map(\.count), [4])
        let chapter = try await self.seen().reading
        XCTAssertEqual(chapter.photos.map(\.id), ids)
        XCTAssertEqual(chapter.entries.map(\.place), [.photo(ids[0])])
        XCTAssertEqual(chapter.writers[anna]?.isUsed, true)
        try assertEnded([.added])
    }

    func testAnUnansweredPostThatLandedIsFound() async throws {
        cloud.deliveries = [.answerLost]
        let outcome = try await post()
        XCTAssertEqual(outcome, .added(notThereNow: []))
        XCTAssertEqual(cloud.sent.map(\.count), [2, 1], "Settling sends no words")
        try assertEnded([.added])
    }

    func testAnUnansweredPostThatDidNotLandNeverWill() async throws {
        for delivery in [Server.Delivery.held, .never] {
            cloud.deliveries = [delivery]
            let outcome = try await post()
            XCTAssertEqual(outcome, .notThere(wasNever: true, why: .wait(seconds: 0)))
            for ticket in cloud.tickets { server.arrive(ticket) }
            let texts = try await texts()
            XCTAssertEqual(texts, [])
            XCTAssertEqual(try unfinished, [])
        }
        XCTAssertEqual(try outcomes, [.notAdded, .notAdded])
    }

    /// Measured on iCloud: the whole says yes, every record no.
    func testOnlyTheRecordsCount() async throws {
        let seen = try await seen()
        server.remove(anna)
        let gone = try await sender().post(words("One"), seen: seen)
        XCTAssertEqual(gone, .notKnown(mayStillAppear: true, why: .noAccess))
        server.add(anna)

        // Saved, but one record's answer is missing: not yet a yes.
        let action = try XCTUnwrap(unfinished.first)
        _ = await sender().finish(action)
        cloud.sent = []
        cloud.answering = { answer in
            FriendAnswer(records: answer.records.filter { $0.key == self.annasRecord }, whole: nil)
        }
        let outcome = try await post("Two")
        XCTAssertEqual(outcome, .added(notThereNow: []))
        XCTAssertEqual(cloud.sent.count, 2)
    }

    func testOfTwoDevicesTheLaterOneHearsThatItIsNotThere() async throws {
        let both = try await seen()
        _ = try await sender().post(words("Mac", id: "a"), seen: both)
        let outcome = try await sender().post(words("iPhone", id: "b"), seen: both)
        XCTAssertEqual(outcome, .notThere(wasNever: false, why: .conflict))
        XCTAssertEqual(cloud.sent.count, 2, "The old version is used up already")
        let texts = try await texts()
        XCTAssertEqual(texts, ["Mac"])
        XCTAssertEqual(try unfinished, [])
        XCTAssertEqual(Set(try writing.contents().entries.flatMap(\.submissions).map(\.text)), ["Mac", "iPhone"])
    }

    /// A second tap on a screen that wasn't read again.
    func testAPhotoFromAnEarlierPostProvesNothingAboutNewWords() async throws {
        let old = try await seen()
        let id = FriendPhotoID.newGroup([.undated(added: nil)], period: try XCTUnwrap(old.reading.writers[anna]?.period))[0]
        let photo = FriendPost.Photo(id: id, picture: SyncAssetRef(sha256: "h", byteCount: 1, pixelWidth: 1, pixelHeight: 1))
        _ = try await sender().post(FriendPost(photos: [photo], words: words("A", id: "a").words), seen: old)
        let again = try await sender().post(FriendPost(photos: [photo], words: words("B", id: "b").words), seen: old)
        XCTAssertEqual(again, .notThere(wasNever: false, why: .conflict))
        let second = try writing.contents().entries.first { $0.id == "b" }
        XCTAssertEqual(second?.submissions.map(\.outcome), [.notKnown])
        cloud.sent.removeLast() // The same photo on purpose.
    }

    func testAPostThatLandedAndWasTakenOutIsNotCalledUnsent() async throws {
        cloud.deliveries = [.answerLost]
        cloud.meanwhile = { [server, cloud, starter] in
            guard cloud?.sent.count == 1, let entry = cloud?.sent[0][0].name else { return }
            server?.send(.init(sender: starter, deletes: [entry]))
        }
        let outcome = try await post()
        XCTAssertEqual(outcome, .added(notThereNow: [cloud.sent[0][0].name]))
        try assertEnded([.added])
    }

    func testWordsChangedSinceDontCountAsStandingThere() async throws {
        cloud.deliveries = [.answerLost]
        cloud.meanwhile = { [server, cloud, anna] in
            guard cloud?.sent.count == 1, let entry = cloud?.sent[0][0].name else { return }
            server?.send(.init(sender: anna, saves: [
                .init(type: "Memory", name: entry, tag: server?.contents[entry]?.tag, fields: ["text": .string("Changed")])
            ]))
        }
        let outcome = try await post()
        XCTAssertEqual(outcome, .added(notThereNow: [cloud.sent[0][0].name]))
        try assertEnded([.added])
    }

    // MARK: Going on later

    /// The old post belongs to a stay that is over.
    func testAnOldPostEndsAfterLeavingAndComingBack() async throws {
        cloud.deliveries = [.held, .never]
        _ = try await post()
        for step in [FriendWriting.Step.leave, .finish, .reopen] {
            let now = try XCTUnwrap(server.contents[annasRecord])
            guard case .known(let old) = FriendWriting.read(now.record.fields["name"]?.stringValue ?? "") else { return XCTFail("record") }
            let next = try XCTUnwrap(old.after(step, by: anna, writer: anna, starter: starter))
            server.send(.init(sender: anna, saves: [
                .init(type: "Trip", name: annasRecord, tag: now.tag, fields: ["name": .string(next.stored)])
            ]))
        }
        let action = try XCTUnwrap(unfinished.first)
        let outcome = await sender().finish(action)
        XCTAssertEqual(outcome, .notThere(wasNever: false, why: nil))
        server.arrive(cloud.tickets[0])
        let texts = try await texts()
        XCTAssertEqual(texts, [])
    }

    func testASettlementWithoutAnAnswerGoesOnAfterARestart() async throws {
        cloud.deliveries = [.held, .answerLost]
        let first = try await post()
        XCTAssertEqual(first, .notKnown(mayStillAppear: true, why: .wait(seconds: 0)))
        XCTAssertEqual(try outcomes, [.notKnown])
        open()
        let action = try XCTUnwrap(unfinished.first)
        // Its own first try used the version up.
        let second = await sender().finish(action)
        XCTAssertEqual(second, .notThere(wasNever: false, why: nil))
        server.arrive(cloud.tickets[0])
        let texts = try await texts()
        XCTAssertEqual(texts, [])
        try assertEnded([.notKnown])
    }

    func testAReadThatFailsAfterSettlingIsOnlyReadAgain() async throws {
        cloud.deliveries = [.answerLost]
        cloud.meanwhile = { [server, cloud] in if cloud?.sent.count == 2 { server?.isReachable = false } }
        let first = try await post()
        XCTAssertEqual(first, .notKnown(mayStillAppear: false, why: .wait(seconds: 0)))
        server.isReachable = true
        open()
        let action = try XCTUnwrap(unfinished.first)
        XCTAssertEqual(action.phase, .settled)
        let second = await sender().finish(action)
        XCTAssertEqual(second, .added(notThereNow: []))
        XCTAssertEqual(cloud.sent.count, 2)
        try assertEnded([.added])
    }

    func testAFullStorageIsSaidAndTheNoteStays() async throws {
        let seen = try await seen()
        server.isStorageFull = true
        let outcome = try await sender().post(words("One"), seen: seen)
        XCTAssertEqual(outcome, .notKnown(mayStillAppear: true, why: .storageFull))
        server.isStorageFull = false
        let action = try XCTUnwrap(unfinished.first)
        let later = await sender().finish(action)
        XCTAssertEqual(later, .notThere(wasNever: true, why: nil))
        try assertEnded([.notAdded])
    }

    func testAWritersRecordThatIsGoneSettlesNothing() async throws {
        let seen = try await seen()
        server.send(.init(sender: starter, deletes: [annasRecord]))
        let outcome = try await sender().post(words("One"), seen: seen)
        XCTAssertEqual(outcome, .notKnown(mayStillAppear: true, why: .gone))
        XCTAssertEqual(try unfinished.count, 1)
    }

    // MARK: Editing

    func testAnEditIsJudgedByItsTextNotByItsName() async throws {
        _ = try await post("One")
        let first = try await seen()
        let entry = try XCTUnwrap(first.reading.entries.first?.name)
        cloud.deliveries = [.answerLost]
        let landed = try await post("Two", .edit(entry))
        XCTAssertEqual(landed, .added(notThereNow: []))
        cloud.deliveries = [.never]
        let lost = try await post("Three", .edit(entry))
        XCTAssertEqual(lost, .notThere(wasNever: true, why: .wait(seconds: 0)))
        let texts = try await texts()
        XCTAssertEqual(texts, ["Two"])
        try assertEnded([.added, .added, .notAdded])

        // It is there and can't be read: neither yes nor no.
        cloud.deliveries = [.answerLost]
        let seen = try await seen()
        cloud.unread = [entry]
        let unread = try await sender().post(words("Four", .edit(entry)), seen: seen)
        XCTAssertEqual(unread, .notKnown(mayStillAppear: false, why: .wait(seconds: 0)))
        cloud.unread = []
        let action = try XCTUnwrap(unfinished.first)
        let later = await sender().finish(action)
        XCTAssertEqual(later, .added(notThereNow: []))
    }

    /// Both devices made the same correction; only one request landed.
    func testTheSameEditFromAnotherDeviceIsWhatWasWanted() async throws {
        _ = try await post("One")
        let both = try await seen()
        let entry = try XCTUnwrap(both.reading.entries.first?.name)
        _ = try await sender().post(words("Two", .edit(entry)), seen: both)
        let same = try await sender().post(words("Two", .edit(entry)), seen: both)
        XCTAssertEqual(same, .added(notThereNow: []))
        let other = try await sender().post(words("Three", .edit(entry)), seen: both)
        XCTAssertEqual(other, .notThere(wasNever: false, why: .conflict))
    }

    func testAnEditDoesNotBringDeletedWordsBack() async throws {
        _ = try await post("One")
        let seen = try await seen()
        let entry = try XCTUnwrap(seen.reading.entries.first?.name)
        server.send(.init(sender: starter, deletes: [entry]))
        let outcome = try await sender().post(words("Two", .edit(entry)), seen: seen)
        XCTAssertEqual(outcome, .notThere(wasNever: true, why: .gone))
        XCTAssertNil(server.contents[entry])
    }

    // MARK: Account, cancel, files

    func testAfterAnAccountChangeNothingIsSaidOrNoted() async throws {
        let seen = try await seen()
        cloud.me = starter
        await assertNotSent(words("One"), seen) { $0 as? FriendNotSent == .wrongAccount }
        cloud.me = anna
        for delivery in [Server.Delivery.now, .held] {
            open()
            cloud.sent = []
            cloud.deliveries = [delivery]
            cloud.meanwhile = { [journal, writing] in journal?.close(); writing?.close() }
            let outcome = try await sender().post(words("One"), seen: self.seen())
            XCTAssertEqual(outcome, .outdated)
            XCTAssertEqual(cloud.sent.count, 1, "Nothing more is sent")
            cloud.meanwhile = {}
            open()
            XCTAssertEqual(try unfinished.count, 1)
            XCTAssertEqual(try outcomes.last, .notKnown)
            for action in try unfinished { _ = await sender().finish(action) }
        }
    }

    func testAnotherAccountInICloudSettlesNothing() async throws {
        cloud.deliveries = [.held]
        cloud.meanwhile = { [cloud, starter] in cloud?.me = starter }
        let outcome = try await post()
        XCTAssertEqual(outcome, .notKnown(mayStillAppear: true, why: .wrongAccount))
        XCTAssertEqual(cloud.sent.count, 1)
    }

    func testCallingOffSaysNotKnownUntilItIsFinished() async throws {
        let seen = try await seen()
        cloud.deliveries = [.held]
        cloud.meanwhile = { withUnsafeCurrentTask { $0?.cancel() } }
        let sender = sender(), post = words("One")
        let outcome = try await Task { try await sender.post(post, seen: seen) }.value
        XCTAssertEqual(outcome, .notKnown(mayStillAppear: true, why: .wait(seconds: 0)))
        XCTAssertEqual(cloud.sent.count, 1)
        cloud.meanwhile = {}
        let action = try XCTUnwrap(unfinished.first)
        let later = await sender.finish(action)
        XCTAssertEqual(later, .notThere(wasNever: true, why: nil))
    }

    func testAPostUnderWayIsNotSettledFromTheSide() async throws {
        let sender = sender()
        var beside: FriendPostOutcome?
        cloud.meanwhile = { [journal] in
            guard let action = try? journal?.contents().actions.first else { return XCTFail("no note") }
            beside = await sender.finish(action)
        }
        let outcome = try await sender.post(words("One"), seen: seen())
        XCTAssertEqual(outcome, .added(notThereNow: []))
        XCTAssertEqual(beside, .notKnown(mayStillAppear: true, why: nil))
        XCTAssertEqual(cloud.sent.count, 1)
    }

    func testWithoutItsFilesNothingIsSent() async throws {
        let seen = try await seen()
        var full = MyWritingDisk.live
        full.write = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        open(journalDisk: full)
        await assertNotSent(words("One"), seen) { $0 as? FriendJournal.Trouble == .disk(.diskFull) }
        open(wordsDisk: full)
        await assertNotSent(words("One"), seen) { $0 as? MyWriting.Trouble == .diskFull }
        XCTAssertEqual(try unfinished, [])
    }

    func testWordsKeptInPartBeforeTheDiskWasFullAreNotForgotten() async throws {
        final class Disk: @unchecked Sendable { var left = 1 }
        let state = Disk()
        var disk = MyWritingDisk.live
        disk.write = { data, file in
            guard state.left > 0 else { throw CocoaError(.fileWriteOutOfSpace) }
            state.left -= 1
            try MyWritingDisk.live.write(data, file)
        }
        let seen = try await seen()
        open(wordsDisk: disk)
        let two = FriendPost(words: ["a", "b"].map { .init(writingID: $0, text: $0, target: .newInChapter) })
        await assertNotSent(two, seen) { $0 as? MyWriting.Trouble == .diskFull }
        XCTAssertEqual(try outcomes, [.notKnown])
        state.left = 9
        let action = try XCTUnwrap(unfinished.first)
        let later = await sender().finish(action)
        XCTAssertEqual(later, .notThere(wasNever: true, why: nil))
        try assertEnded([.notAdded])
    }

    func testAnEndThatCantBeNotedIsFoundAgain() async throws {
        let seen = try await seen()
        final class Disk: @unchecked Sendable { var isFull = false }
        let state = Disk()
        var disk = MyWritingDisk.live
        disk.write = { data, file in
            if state.isFull { throw CocoaError(.fileWriteOutOfSpace) }
            try MyWritingDisk.live.write(data, file)
        }
        open(wordsDisk: disk)
        cloud.meanwhile = { state.isFull = true }
        let outcome = try await sender().post(words("One"), seen: seen)
        XCTAssertEqual(outcome, .added(notThereNow: []))
        cloud.meanwhile = {}
        open()
        XCTAssertEqual(try outcomes, [.notKnown])
        let action = try XCTUnwrap(unfinished.first)
        let later = await sender().finish(action)
        XCTAssertEqual(later, .added(notThereNow: []))
        try assertEnded([.added])
    }

    // MARK: What isn't sent at all

    private func assertNotSent(
        _ post: FriendPost, _ seen: FriendWholeChapter, line: UInt = #line, _ isExpected: (any Error) -> Bool
    ) async {
        let before = cloud.sent.count
        do {
            _ = try await sender().post(post, seen: seen)
            XCTFail("sent", line: line)
        } catch { XCTAssertTrue(isExpected(error), "\(error)", line: line) }
        XCTAssertEqual(cloud.sent.count, before, line: line)
    }

    func testWhatCannotBeSent() async throws {
        let picture = SyncAssetRef(sha256: "h", byteCount: 1, pixelWidth: 1, pixelHeight: 1)
        server.send(.init(sender: starter, saves: [
            .init(type: "Memory", name: "entry1_starter", tag: nil, fields: ["text": .string("Hers")])
        ]))
        let before = try await seen()
        let there = FriendPhotoID.newGroup([.undated(added: nil)], period: try XCTUnwrap(before.reading.writers[anna]?.period))[0]
        server.send(.init(sender: anna, saves: [
            .init(type: "PreviewAsset", name: there.name, tag: nil, fields: [:]),
            .init(type: "Memory", name: "entry1_mine", tag: nil, fields: ["text": .string("Mine")])
        ]))
        let seen = try await seen()
        let old = FriendPhotoID.newGroup([.undated(added: nil)], period: FriendRecordName.newRandom())[0]
        let mine = FriendPhotoID.newGroup([.undated(added: nil)], period: try XCTUnwrap(seen.reading.writers[anna]?.period))[0]
        let many = FriendPost(words: (0..<400).map { .init(writingID: "w\($0)", text: "x", target: .newInChapter) })
        let photo = FriendPost.Photo(id: mine, picture: picture)
        for (post, expected) in [
            (FriendPost(), FriendNotSent.empty), (words(" \n"), .empty), (many, .tooMany), (words("x", .newUnder(old)), .photoGone),
            (words("x", .edit("entry1_starter")), .entryGone), (words("x", .edit("entry1_none")), .entryGone),
            (FriendPost(photos: [.init(id: old, picture: picture)]), .oldPhotoNames), (FriendPost(photos: [photo, photo]), .sameTwice),
            (FriendPost(photos: [.init(id: there, picture: picture)]), .sameTwice),
            (FriendPost(photos: [photo], words: words("x", .edit("entry1_mine")).words), .editNotAlone),
            (FriendPost(words: words("x", .edit("entry1_mine")).words + words("y").words), .editNotAlone)
        ] {
            await assertNotSent(post, seen) { $0 as? FriendNotSent == expected }
        }
        // The stay is closing.
        let version = try XCTUnwrap(server.contents[annasRecord])
        let closing = try XCTUnwrap(seen.reading.writers[anna]?.after(.leave, by: anna, writer: anna, starter: starter))
        server.send(.init(sender: anna, saves: [
            .init(type: "Trip", name: annasRecord, tag: version.tag, fields: ["name": .string(closing.stored)])
        ]))
        let closed = try await self.seen()
        await assertNotSent(words("One"), closed) { $0 as? FriendNotSent == .notOpen }
        XCTAssertEqual(try unfinished, [])
        XCTAssertEqual(try outcomes, [])
    }
}
