import XCTest
@testable import MomentsCore

/// Exactly what was chosen goes, and it counts as gone only when it is.
@MainActor
final class FriendTakeOutTests: XCTestCase {
    private typealias Server = FriendTestServer
    private static let zoneName = "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE"
    private let anna = "_anna", starter = "_starter"
    private var root: URL!
    private var server: Server!
    private var clouds: [String: FriendTestCloud] = [:]
    private var journals: [String: FriendJournal] = [:]

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("FriendTakeOutTests-\(UUID().uuidString)")
        server = Server(owner: starter, members: [anna])
        for person in [starter, anna] {
            server.send(.init(sender: starter, saves: [
                .init(type: "Trip", name: FriendRecordName.writer(account: person, zoneName: Self.zoneName), tag: nil,
                      fields: ["name": .string(FriendWriting.admitted().stored)])
            ]))
            clouds[person] = FriendTestCloud(server, me: person)
            open(person)
        }
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    /// Also again, as after the app was killed.
    private func open(_ person: String) {
        journals[person] = FriendJournal(root: root.appendingPathComponent("journal"), accountID: person)
    }

    private func writing(_ person: String) -> MyWriting {
        MyWriting(root: root.appendingPathComponent("words"), accountID: person)
    }

    private func zone(_ person: String) -> FriendChapterZone {
        FriendChapterZone(zoneName: Self.zoneName, zoneOwnerName: starter, database: person == starter ? .privateDatabase : .sharedDatabase)!
    }

    private func sender(_ person: String) -> FriendSender<FriendTestCloud, FriendTestCloud> {
        FriendSender(zone: zone(person), account: person, journal: journals[person]!, writing: writing(person),
                     source: clouds[person]!, sink: clouds[person]!)
    }

    private func seen(_ person: String) async throws -> FriendWholeChapter {
        try await FriendChapterReader(zone: zone(person), account: person, source: clouds[person]!).read()
    }

    private func unfinished(_ person: String) throws -> [FriendAction] { try journals[person]!.contents().actions }

    /// Photos of one person, the first with words under it.
    @discardableResult
    private func post(_ person: String, photos: Int, words: String? = nil) async throws -> [FriendPhotoID] {
        let seen = try await seen(person)
        let ids = FriendPhotoID.newGroup(
            Array(repeating: .undated(added: nil), count: photos), period: try XCTUnwrap(seen.reading.writers[person]?.period)
        )
        let picture = SyncAssetRef(sha256: "h", byteCount: 1, pixelWidth: 1, pixelHeight: 1)
        let texts = words.map { [FriendPost.Words(writingID: "w", text: $0, target: ids.first.map { .newUnder($0) } ?? .newInChapter)] } ?? []
        let outcome = try await sender(person).post(FriendPost(photos: ids.map { .init(id: $0, picture: picture) }, words: texts), seen: seen)
        XCTAssertEqual(outcome, .added(notThereNow: []))
        return ids
    }

    private func takeOut(_ names: [String], as person: String) async throws -> FriendTakeOutOutcome {
        try await sender(person).takeOut(Set(names), seen: seen(person))
    }

    private func assertRefused(_ names: [String], as person: String, _ expected: FriendNotTakenOut, line: UInt = #line) async {
        let before = server.contents.count
        do {
            let outcome = try await takeOut(names, as: person)
            XCTFail("\(outcome)", line: line)
        } catch { XCTAssertEqual(error as? FriendNotTakenOut, expected, line: line) }
        XCTAssertEqual(server.contents.count, before, line: line)
        XCTAssertEqual(try unfinished(person), [], line: line)
    }

    func testAPhotoGoesAndItsWordsStay() async throws {
        let ids = try await post(anna, photos: 2, words: "Hello")
        let outcome = try await takeOut([ids[0].name], as: anna)
        XCTAssertEqual(outcome, .takenOut)
        let chapter = try await seen(starter).reading
        XCTAssertEqual(chapter.photos.map(\.id), [ids[1]])
        XCTAssertEqual(chapter.entries.map(\.text), ["Hello"])
        XCTAssertEqual(chapter.entries.map(\.place), [.photo(ids[0])])
        XCTAssertEqual(chapter.state(of: ids[0]), .removed)
        XCTAssertEqual(try unfinished(anna), [])
    }

    /// Somebody writes under the photo while it goes.
    func testWordsThatLandWhileThePhotoGoesStay() async throws {
        let id = try await post(anna, photos: 1)[0]
        let old = try await seen(starter)
        _ = try await takeOut([id.name], as: anna)
        let outcome = try await sender(starter).post(
            FriendPost(words: [.init(writingID: "s", text: "Lovely", target: .newUnder(id))]), seen: old
        )
        XCTAssertEqual(outcome, .added(notThereNow: []))
        let chapter = try await seen(anna).reading
        XCTAssertEqual(chapter.entries.map(\.text), ["Lovely"])
        XCTAssertEqual(chapter.state(of: id), .removed)
    }

    func testWordsTakenOutStayWithTheirWriterAndAnEditDoesNotBringThemBack() async throws {
        try await post(anna, photos: 0, words: "Hello")
        let old = try await seen(anna)
        let name = try XCTUnwrap(old.reading.entries.first?.name)
        let outcome = try await takeOut([name], as: anna)
        XCTAssertEqual(outcome, .takenOut)
        let edit = try await sender(anna).post(FriendPost(words: [.init(writingID: "w", text: "Again", target: .edit(name))]), seen: old)
        XCTAssertEqual(edit, .notThere(wasNever: true, why: .gone))
        let entries = try await seen(anna).reading.entries
        XCTAssertEqual(entries, [])
        XCTAssertEqual(try writing(anna).contents().entries.flatMap(\.submissions).map(\.text), ["Hello", "Again"])
    }

    func testOnlyTheStarterTakesOutWhatOthersAdded() async throws {
        let theirs = try await post(starter, photos: 1)[0].name
        let hers = try await post(anna, photos: 1)[0].name
        await assertRefused([theirs], as: anna, .notYours)
        await assertRefused([hers, theirs], as: anna, .notYours)
        let outcome = try await takeOut([hers, theirs], as: starter)
        XCTAssertEqual(outcome, .takenOut)
    }

    func testOnlyPhotosAndEntriesThatWereSeen() async throws {
        await assertRefused([], as: starter, .empty)
        await assertRefused(["entry1_0123456789abcdef0123456789abcdef"], as: starter, .notThere)
        await assertRefused([FriendRecordName.writer(account: anna, zoneName: Self.zoneName)], as: starter, .notThere)
        await assertRefused([Server.shareName], as: starter, .notThere)
    }

    func testALostAnswerIsLookedUp() async throws {
        let ids = try await post(anna, photos: 2).map(\.name)
        clouds[anna]!.deliveries = [.answerLost]
        let found = try await takeOut([ids[0]], as: anna)
        XCTAssertEqual(found, .takenOut)

        clouds[anna]!.deliveries = [.never]
        let lost = try await takeOut([ids[1]], as: anna)
        XCTAssertEqual(lost, .notKnown(left: [ids[1]], why: .wait(seconds: 0)))
        open(anna)
        let note = try XCTUnwrap(unfinished(anna).first)
        let outcome = await sender(anna).finishTakingOut(note)
        XCTAssertEqual(outcome, .takenOut)
        XCTAssertEqual(server.contents.keys.filter { $0.hasPrefix("photo") }, [])
        XCTAssertEqual(try unfinished(anna), [])
    }

    func testWhatIsGoneAlreadyCountsAsTakenOut() async throws {
        server.facts.deletingTwiceIsFine = false
        let ids = try await post(anna, photos: 2).map(\.name)
        let old = try await seen(anna)
        _ = try await takeOut([ids[0]], as: starter)
        let outcome = try await sender(anna).takeOut(Set(ids), seen: old)
        // iCloud refuses the whole request for the one that was gone.
        XCTAssertEqual(outcome, .takenOut)
        XCTAssertNil(server.contents[ids[1]])
        XCTAssertEqual(try unfinished(anna), [])
    }

    func testManyGoInSeveralRequestsAndOnlyTheRestIsLeft() async throws {
        // 401, in posts of the size that may go out.
        var ids: [String] = []
        for count in Array(repeating: 60, count: 6) + [41] { ids += try await post(anna, photos: count).map(\.name) }
        clouds[anna]!.sent = []
        clouds[anna]!.deliveries = [.now, .never]
        let outcome = try await takeOut(ids, as: anna)
        let last = try XCTUnwrap(ids.max())
        XCTAssertEqual(outcome, .notKnown(left: [last], why: .wait(seconds: 0)))
        XCTAssertEqual(clouds[anna]!.sent.map(\.count), [400, 1])
        XCTAssertEqual(try unfinished(anna).map(\.phase), [.clearing([last])])
    }

    func testWithoutAccessNothingIsCalledGone() async throws {
        let id = try await post(anna, photos: 1)[0].name
        let old = try await seen(anna)
        server.remove(anna)
        let outcome = try await sender(anna).takeOut([id], seen: old)
        XCTAssertEqual(outcome, .notKnown(left: [id], why: .noAccess))
        XCTAssertNotNil(server.contents[id])
    }

    func testAnotherAccountDeletesNothing() async throws {
        let id = try await post(anna, photos: 1)[0].name
        let old = try await seen(anna)
        clouds[anna]!.me = "_ben"
        do {
            _ = try await sender(anna).takeOut([id], seen: old)
            XCTFail("It was sent")
        } catch { XCTAssertEqual(error as? FriendNotTakenOut, .wrongAccount) }
        clouds[anna]!.me = anna
        clouds[anna]!.meanwhile = { [journals, anna] in journals[anna]?.close() }
        let outcome = try await sender(anna).takeOut([id], seen: old)
        XCTAssertEqual(outcome, .outdated)
        open(anna)
        XCTAssertEqual(try unfinished(anna).map(\.phase), [.clearing([id])])
    }

    // MARK: Taking back a post

    private func unknownPost(_ delivery: Server.Delivery, photos: Int = 0) async throws -> FriendAction {
        let seen = try await seen(anna)
        clouds[anna]!.deliveries = [delivery, .never]
        let picture = SyncAssetRef(sha256: "h", byteCount: 1, pixelWidth: 1, pixelHeight: 1)
        let ids = FriendPhotoID.newGroup(
            Array(repeating: .undated(added: nil), count: photos), period: try XCTUnwrap(seen.reading.writers[anna]?.period)
        )
        let outcome = try await sender(anna).post(FriendPost(photos: ids.map { .init(id: $0, picture: picture) }, words: [.init(writingID: "w", text: "Oh", target: .newInChapter)]), seen: seen)
        XCTAssertEqual(outcome, .notKnown(mayStillAppear: true, why: .wait(seconds: 0)))
        return try XCTUnwrap(unfinished(anna).first)
    }

    func testAPostIsTakenBackWhetherItLandedOrNot() async throws {
        for delivery in [Server.Delivery.answerLost, .held] {
            let action = try await unknownPost(delivery)
            let outcome = try await sender(anna).withdraw(action)
            XCTAssertEqual(outcome, .takenOut)
            for ticket in clouds[anna]!.tickets { server.arrive(ticket) }
            let entries = try await seen(anna).reading.entries
            XCTAssertEqual(entries, [])
            XCTAssertEqual(try unfinished(anna), [])
        }
    }

    func testAPhotoThatCannotBeReadIsTakenBackToo() async throws {
        let action = try await unknownPost(.answerLost, photos: 2)
        let photos = action.records.filter { $0.hasPrefix("photo") }
        clouds[anna]!.unread = Set(photos)
        let outcome = try await sender(anna).withdraw(action)
        XCTAssertEqual(outcome, .takenOut)
        XCTAssertEqual(photos.filter { server.contents[$0] != nil }, [])
    }

    /// The words are gone and another device posted since, so nothing proves
    /// any more that the post landed. Its photos stand there all the same.
    func testPhotosAreTakenBackWhenTheirWordsAreGone() async throws {
        server.facts.deletingTwiceIsFine = false
        let action = try await unknownPost(.answerLost, photos: 2)
        let other = try await seen(anna)
        let elsewhere = FriendSender(
            zone: zone(anna), account: anna, journal: FriendJournal(root: root.appendingPathComponent("mac"), accountID: anna),
            writing: writing(anna), source: clouds[anna]!, sink: clouds[anna]!
        )
        _ = try await elsewhere.post(FriendPost(words: [.init(writingID: "m", text: "Mac", target: .newInChapter)]), seen: other)
        _ = try await takeOut(action.records.filter { $0.hasPrefix("entry") }, as: starter)
        let outcome = try await sender(anna).withdraw(action)
        XCTAssertEqual(outcome, .takenOut)
        let chapter = try await seen(anna).reading
        XCTAssertEqual(chapter.photos, [])
        XCTAssertEqual(chapter.entries.map(\.text), ["Mac"])
    }

    func testAPostThatMayStillAppearIsNotCalledTakenBack() async throws {
        let action = try await unknownPost(.held)
        clouds[anna]!.deliveries = [.never]
        let outcome = try await sender(anna).withdraw(action)
        XCTAssertEqual(outcome, .mayStillAppear(why: .wait(seconds: 0)))
        XCTAssertEqual(try unfinished(anna), [action])
    }

    func testTakingBackAnEditIsNotTakingOutTheWords() async throws {
        try await post(anna, photos: 0, words: "Hello")
        let seen = try await seen(anna), name = try XCTUnwrap(seen.reading.entries.first?.name)
        clouds[anna]!.deliveries = [.answerLost, .never]
        _ = try await sender(anna).post(FriendPost(words: [.init(writingID: "w", text: "Hi", target: .edit(name))]), seen: seen)
        let action = try XCTUnwrap(unfinished(anna).first)
        do {
            _ = try await sender(anna).withdraw(action)
            XCTFail("It was taken out")
        } catch { XCTAssertEqual(error as? FriendNotTakenOut, .isEdit) }
        XCTAssertNotNil(server.contents[name])
    }
}
