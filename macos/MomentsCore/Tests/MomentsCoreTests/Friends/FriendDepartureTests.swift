import XCTest
@testable import MomentsCore

/// A stay ends in one order: no more posts, then its photos, then the person.
/// Nothing of another stay or another person goes, whatever arrives when.
@MainActor
final class FriendDepartureTests: XCTestCase {
    private typealias Server = FriendTestServer
    private let anna = "_anna", ben = "_ben", starter = "_starter"
    private let zoneName = "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE"
    private var root: URL!
    private var server: Server!
    private var clouds: [String: FriendTestCloud] = [:]
    private var journals: [String: FriendJournal] = [:]

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("FriendDepartureTests-\(UUID().uuidString)")
        server = Server(owner: starter, members: [anna, ben])
        for person in [starter, anna, ben] {
            put(person, FriendWriting.admitted())
            clouds[person] = FriendTestCloud(server, me: person)
            open(person)
        }
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    // MARK: Helpers

    private func recordName(_ person: String) -> String { FriendRecordName.writer(account: person, zoneName: zoneName) }

    private func put(_ person: String, _ writing: FriendWriting?) {
        let name = recordName(person)
        server.send(.init(sender: starter, saves: [
            .init(type: "Trip", name: name, tag: server.contents[name]?.tag, fields: ["name": .string(writing?.stored ?? "damaged")])
        ]))
    }

    private func writing(_ person: String) -> FriendWriting? {
        guard let text = server.contents[recordName(person)]?.record.fields["name"]?.stringValue,
              case .known(let writing) = FriendWriting.read(text) else { return nil }
        return writing
    }

    /// Also again, as after the app was killed.
    private func open(_ person: String) {
        journals[person] = FriendJournal(root: root.appendingPathComponent("journal"), accountID: person)
    }

    private func zone(_ person: String) -> FriendChapterZone {
        FriendChapterZone(zoneName: zoneName, zoneOwnerName: starter, database: person == starter ? .privateDatabase : .sharedDatabase)!
    }

    private func departure(_ person: String) -> FriendDeparture<FriendTestCloud, FriendTestCloud> {
        FriendDeparture(zone: zone(person), account: person, journal: journals[person]!, source: clouds[person]!, sink: clouds[person]!)
    }

    private func door() -> FriendDoor<FriendTestCloud, FriendTestCloud> {
        FriendDoor(zone: zone(starter), account: starter, journal: journals[starter]!, source: clouds[starter]!, cloud: clouds[starter]!)
    }

    private func seen(_ person: String) async throws -> FriendWholeChapter {
        try await FriendChapterReader(zone: zone(person), account: person, source: clouds[person]!).read(others: [anna, ben, starter])
    }

    /// Another device of the same person has its own folder.
    private func sender(_ person: String, device: String = "phone") -> FriendSender<FriendTestCloud, FriendTestCloud> {
        FriendSender(
            zone: zone(person), account: person, journal: FriendJournal(root: root.appendingPathComponent(device), accountID: person),
            writing: MyWriting(root: root.appendingPathComponent("words-\(device)"), accountID: person),
            source: clouds[person]!, sink: clouds[person]!
        )
    }

    @discardableResult
    private func post(_ person: String, photos: Int, words: String? = nil, seen: FriendWholeChapter? = nil) async throws -> FriendPostOutcome {
        let chapter: FriendWholeChapter
        if let seen { chapter = seen } else { chapter = try await self.seen(person) }
        let ids = FriendPhotoID.newGroup(
            Array(repeating: .undated(added: nil), count: photos), period: try XCTUnwrap(chapter.reading.writers[person]?.period)
        )
        let picture = SyncAssetRef(sha256: "h", byteCount: 1, pixelWidth: 1, pixelHeight: 1)
        let texts = words.map { [FriendPost.Words(writingID: "w", text: $0, target: .newInChapter)] } ?? []
        return try await sender(person).post(FriendPost(photos: ids.map { .init(id: $0, picture: picture) }, words: texts), seen: chapter)
    }

    private func leave(_ person: String) async throws -> FriendDepartureOutcome {
        try await departure(person).leave(seen: seen(person))
    }

    private func remove(_ person: String) async throws -> FriendDepartureOutcome {
        let door = door(), view = try await door.look()
        let member = try XCTUnwrap(view.people.members.first { $0.account == person })
        return try await door.remove(member, seen: view, then: departure(starter))
    }

    private func finish(_ person: String) async throws -> FriendDepartureOutcome {
        open(person)
        return await departure(person).finish(try XCTUnwrap(unfinished(person).first))
    }

    private func unfinished(_ person: String) throws -> [FriendAction] { try journals[person]!.contents().actions }

    private func photos(of person: String) -> Set<String> {
        Set(server.contents.values.filter { $0.record.type == "PreviewAsset" && $0.record.creator == person }.map(\.record.name))
    }

    private var texts: [String] {
        server.contents.values.compactMap { $0.record.type == "Memory" ? $0.record.fields["text"]?.stringValue : nil }.sorted()
    }

    // MARK: Leaving

    func testLeavingTakesOutExactlyThePhotosOfThatStay() async throws {
        try await post(anna, photos: 3, words: "Anna")
        try await post(ben, photos: 2, words: "Ben")
        try await post(starter, photos: 1)
        clouds[anna]!.sent = []
        let outcome = try await leave(anna)
        XCTAssertEqual(outcome, .done(unclear: 0))
        XCTAssertEqual([anna, ben, starter].map { photos(of: $0).count }, [0, 2, 1])
        XCTAssertEqual(texts, ["Anna", "Ben"])
        XCTAssertEqual(server.members, [ben])
        XCTAssertEqual(writing(anna)?.state, .closed(.left))
        XCTAssertEqual(try unfinished(anna), [])
        // The end of posts, the photos, the end of the stay, the way out.
        XCTAssertEqual(clouds[anna]!.sent.map(\.count), [1, 3, 1, 1])
        XCTAssertEqual(clouds[anna]!.sent.last?.map(\.name), [Server.shareName])
    }

    func testLeavingWithoutPhotosOrWithoutARecord() async throws {
        let empty = try await leave(anna)
        XCTAssertEqual(empty, .done(unclear: 0))
        server.send(.init(sender: starter, deletes: [recordName(ben)]))
        let none = try await leave(ben)
        XCTAssertEqual(none, .out)
        XCTAssertEqual(server.members, [])
    }

    func testTheStarterCannotLeaveAndAnUnreadableRecordStopsIt() async throws {
        do { _ = try await leave(starter); XCTFail("Left") } catch { XCTAssertEqual(error as? FriendNotLeft, .isStarter) }
        put(anna, nil)
        do { _ = try await leave(anna); XCTFail("Left") } catch { XCTAssertEqual(error as? FriendNotLeft, .recordUnclear) }
        XCTAssertEqual(server.members, [anna, ben])
        XCTAssertEqual(try unfinished(anna), [])
    }

    /// The other device's post was under way when this one asked to leave.
    func testAPostThatLandsFirstStopsTheLeave() async throws {
        let old = try await seen(anna)
        try await post(anna, photos: 1)
        let outcome = try await departure(anna).leave(seen: old)
        XCTAssertEqual(outcome, .changed)
        XCTAssertEqual(photos(of: anna).count, 1)
        XCTAssertEqual(writing(anna)?.state, .open)
        XCTAssertEqual(try unfinished(anna), [])
        // Asked again, with that photo in view.
        let again = try await leave(anna)
        XCTAssertEqual(again, .done(unclear: 0))
        XCTAssertEqual(photos(of: anna), [])
    }

    /// The other order: the end lands first, the upload whenever it likes.
    func testAnUploadAfterTheEndIsRefused() async throws {
        for checksAccess in [true, false] {
            server.facts.accessIsCheckedOnArrival = checksAccess
            let old = try await seen(anna)
            clouds[anna]!.deliveries = [.held, .never]
            try await post(anna, photos: 2, seen: old)
            let ticket = try XCTUnwrap(clouds[anna]!.tickets.dropLast().last)
            // It lands between the end of posts and the photos.
            var isFirst = true
            clouds[anna]!.meanwhile = { [server] in
                if isFirst { server!.arrive(ticket) }
                isFirst = false
            }
            let outcome = try await departure(anna).leave(seen: old)
            XCTAssertEqual(outcome, .done(unclear: 0))
            clouds[anna]!.meanwhile = {}
            server.arrive(ticket)
            XCTAssertEqual(photos(of: anna), [])
            // Back in for the next round, in a new stay: the old one is still refused.
            server.add(anna)
            put(anna, .admitted())
            server.arrive(ticket)
            XCTAssertEqual(photos(of: anna), [])
        }
    }

    // MARK: Interruptions

    /// Killed or offline after each step in turn, then opened again.
    func testEveryInterruptionIsFinishedLater() async throws {
        for delivery in [Server.Delivery.answerLost, .never] {
            for step in 0..<4 {
                try await tearDown()
                try await setUp()
                try await post(anna, photos: 2)
                try await post(ben, photos: 1)
                clouds[anna]!.deliveries = Array(repeating: .now, count: step) + [delivery]
                let first = try await leave(anna)
                if case .done = first {} else {
                    guard case .notKnown = first else { return XCTFail("\(first) \(step)") }
                    var outcome = try await finish(anna)
                    // Nothing had happened yet: an old wish isn't sent again.
                    if (delivery, step) == (.never, 0) {
                        XCTAssertEqual(outcome, .changed)
                        XCTAssertEqual(photos(of: anna).count, 2)
                        outcome = try await leave(anna)
                    }
                    // With the record closed it can't tell whether they came
                    // back, so they are asked once more.
                    if (delivery, step) == (.answerLost, 2) || (delivery, step) == (.never, 3) {
                        XCTAssertEqual(outcome, .stillIn(unclear: 0))
                        outcome = try await leave(anna)
                    }
                    XCTAssertEqual(outcome, .done(unclear: 0), "\(delivery) \(step)")
                }
                XCTAssertEqual(photos(of: anna), [])
                XCTAssertEqual(photos(of: ben).count, 1)
                XCTAssertEqual(server.members, [ben])
                XCTAssertEqual(writing(anna)?.state, .closed(.left))
                XCTAssertEqual(try unfinished(anna), [])
            }
        }
    }

    func testOnlyTheRestIsSentAgain() async throws {
        // 401, in posts of the size that may go out.
        for count in Array(repeating: 60, count: 6) + [41] { try await post(anna, photos: count) }
        clouds[anna]!.deliveries = [.now, .now, .never]
        let outcome = try await leave(anna)
        XCTAssertEqual(outcome, .notKnown(.clearing(left: 1), why: .wait(seconds: 0)))
        clouds[anna]!.sent = []
        let end = try await finish(anna)
        XCTAssertEqual(end, .done(unclear: 0))
        XCTAssertEqual(clouds[anna]!.sent.map(\.count), [1, 1, 1])
    }

    /// Left, came back with the old link and posted: the note from before
    /// must not touch the new stay.
    func testAnOldNoteLeavesANewStayAlone() async throws {
        for step in 1..<4 {
            try await tearDown()
            try await setUp()
            try await post(anna, photos: 1)
            clouds[anna]!.deliveries = Array(repeating: .now, count: step) + [.never]
            _ = try await leave(anna)
            put(anna, .admitted())
            try await post(anna, photos: 2)
            let old = photos(of: anna).count
            let outcome = try await finish(anna)
            XCTAssertEqual(outcome, .changed, "\(step)")
            XCTAssertEqual(server.members, [anna, ben])
            XCTAssertEqual(writing(anna)?.state, .open)
            // Only the photo of the first stay, if it was still there.
            XCTAssertEqual(photos(of: anna).count, 2, "\(old)")
            XCTAssertEqual(try unfinished(anna), [])
        }
    }

    func testAPhotoThatCouldNotBeReadIsWaitedFor() async throws {
        try await post(anna, photos: 2)
        clouds[anna]!.unread = [try XCTUnwrap(photos(of: anna).first)]
        clouds[anna]!.unreadHaveNoCreator = true
        let outcome = try await leave(anna)
        XCTAssertEqual(outcome, .notKnown(.clearing(left: nil), why: nil))
        XCTAssertEqual(photos(of: anna).count, 2)
        // With a creator, its name says enough.
        clouds[anna]!.unreadHaveNoCreator = false
        let end = try await finish(anna)
        XCTAssertEqual(end, .done(unclear: 0))
        XCTAssertEqual(photos(of: anna), [])
    }

    func testAReadThatMissesTheLatestEndsNothingTooEarly() async throws {
        try await post(anna, photos: 2)
        let old = try await seen(anna)
        server.facts.readsMissLatest = 1
        let outcome = try await departure(anna).leave(seen: old)
        XCTAssertEqual(outcome, .notKnown(.asked, why: nil))
        XCTAssertEqual(photos(of: anna).count, 2)
        server.facts.readsMissLatest = 0
        let end = try await finish(anna)
        XCTAssertEqual(end, .done(unclear: 0))
        XCTAssertEqual(photos(of: anna), [])
    }

    func testAnotherAccountOrNoNetworkEndsNothing() async throws {
        try await post(anna, photos: 1)
        let old = try await seen(anna)
        clouds[anna]!.me = ben
        do { _ = try await departure(anna).leave(seen: old); XCTFail("Left") } catch {
            XCTAssertEqual(error as? FriendNotLeft, .wrongAccount)
        }
        clouds[anna]!.me = anna
        server.isReachable = false
        let offline = try await departure(anna).leave(seen: old)
        XCTAssertEqual(offline, .notKnown(.asked, why: .wait(seconds: 0)))
        server.isReachable = true
        open(anna)
        clouds[anna]!.beforePage = { [journals, anna] in journals[anna]?.close() }
        let outcome = await departure(anna).finish(try XCTUnwrap(unfinished(anna).first))
        XCTAssertEqual(outcome, .outdated)
        XCTAssertEqual(photos(of: anna).count, 1)
    }

    /// Removed while leaving: nobody claims that the photos are gone.
    func testAGuestWhoIsOutAlreadyIsToldOnlyThat() async throws {
        try await post(anna, photos: 1)
        clouds[anna]!.deliveries = [.now, .never]
        _ = try await leave(anna)
        server.remove(anna)
        let outcome = try await finish(anna)
        XCTAssertEqual(outcome, .out)
        XCTAssertEqual(photos(of: anna).count, 1)
        XCTAssertEqual(try unfinished(anna), [])
        // The starter tidies up.
        let tidied = try await departure(starter).tidy(after: anna, seen: seen(starter))
        XCTAssertEqual(tidied, .tidied(unclear: 0))
        XCTAssertEqual(photos(of: anna), [])
        XCTAssertEqual(writing(anna)?.state, .closed(.left))
    }

    // MARK: Removing

    func testRemovingEndsAccessInOneStepAndTakesOutTheirPhotos() async throws {
        try await post(anna, photos: 2, words: "Anna")
        try await post(ben, photos: 1)
        clouds[starter]!.sent = []
        let outcome = try await remove(anna)
        XCTAssertEqual(outcome, .done(unclear: 0))
        XCTAssertEqual(server.members, [ben])
        XCTAssertEqual(writing(anna)?.state, .closed(.removed))
        XCTAssertEqual([anna, ben].map { photos(of: $0).count }, [0, 1])
        XCTAssertEqual(texts, ["Anna"])
        XCTAssertEqual(clouds[starter]!.sent.map(\.count), [2, 2, 1])
        XCTAssertEqual(try unfinished(starter), [])
    }

    func testAPostThatLandsFirstStopsTheRemoval() async throws {
        let door = door(), view = try await door.look()
        try await post(anna, photos: 1)
        let member = try XCTUnwrap(view.people.members.first { $0.account == anna })
        let outcome = try await door.remove(member, seen: view, then: departure(starter))
        XCTAssertEqual(outcome, .changed)
        XCTAssertEqual(server.members, [anna, ben])
        XCTAssertEqual(photos(of: anna).count, 1)
        XCTAssertEqual(try unfinished(starter), [])
    }

    /// Somebody asked to join meanwhile: the share is newer, the record isn't.
    func testAChangedShareStopsTheRemovalAndLeavesNoNote() async throws {
        let door = door(), view = try await door.look()
        server.add("_carl")
        let member = try XCTUnwrap(view.people.members.first { $0.account == anna })
        let outcome = try await door.remove(member, seen: view, then: departure(starter))
        XCTAssertEqual(outcome, .changed)
        XCTAssertEqual(writing(anna)?.state, .open)
        XCTAssertEqual(try unfinished(starter), [])
        do {
            _ = try await door.remove(member, seen: view, then: departure(starter))
            XCTFail("One look, two answers")
        } catch { XCTAssertEqual(error as? FriendNotLeft, .lookAgain) }
    }

    /// iCloud took only the record: they are still in, so nobody says "done"
    /// and no photo goes. The next try puts them out.
    func testHalfARemovalIsNotARemoval() async throws {
        try await post(anna, photos: 1)
        server.facts.isAtomic = false
        let door = door(), view = try await door.look()
        server.add("_carl")
        let member = try XCTUnwrap(view.people.members.first { $0.account == anna })
        let outcome = try await door.remove(member, seen: view, then: departure(starter))
        XCTAssertEqual(outcome, .changed)
        XCTAssertEqual(server.members, [anna, ben, "_carl"])
        XCTAssertEqual(photos(of: anna).count, 1)
        XCTAssertEqual(try unfinished(starter), [])
        let next = try await remove(anna)
        XCTAssertEqual(next, .out)
        XCTAssertEqual(server.members, [ben, "_carl"])
    }

    func testAnUploadAfterTheRemovalIsRefused() async throws {
        for checksAccess in [true, false] {
            server.facts.accessIsCheckedOnArrival = checksAccess
            let old = try await seen(anna)
            clouds[anna]!.deliveries = [.held, .never]
            try await post(anna, photos: 2, seen: old)
            let ticket = try XCTUnwrap(clouds[anna]!.tickets.dropLast().last)
            let outcome = try await remove(anna)
            XCTAssertEqual(outcome, .done(unclear: 0))
            server.arrive(ticket)
            XCTAssertEqual(photos(of: anna), [])
            server.add(anna)
            put(anna, .admitted())
        }
    }

    func testAnInterruptedRemovalIsFinishedOrAskedAgain() async throws {
        try await post(anna, photos: 1)
        // It landed; the answer was lost.
        clouds[starter]!.deliveries = [.answerLost, .never]
        let lost = try await remove(anna)
        XCTAssertEqual(lost, .notKnown(.clearing(left: 1), why: .wait(seconds: 0)))
        XCTAssertEqual(server.members, [ben])
        let outcome = try await finish(starter)
        XCTAssertEqual(outcome, .done(unclear: 0))
        XCTAssertEqual(photos(of: anna), [])

        // It is still on its way: a new decision wins or loses against it.
        try await post(ben, photos: 1)
        clouds[starter]!.deliveries = [.held]
        let held = try await remove(ben)
        XCTAssertEqual(held, .notKnown(.asked, why: nil))
        let ticket = try XCTUnwrap(clouds[starter]!.tickets.last)
        let still = try await finish(starter)
        XCTAssertEqual(still, .notKnown(.asked, why: nil))
        XCTAssertEqual(server.members, [ben])
        let again = try await remove(ben)
        XCTAssertEqual(again, .done(unclear: 0))
        server.arrive(ticket)
        XCTAssertEqual(server.members, [])
        XCTAssertEqual(try unfinished(starter), [])
    }

    /// They were leaving, and the removal didn't land: that they can't post
    /// any more isn't the removal.
    func testARemovalOfSomebodyWhoWasLeavingMustLandItself() async throws {
        try await post(anna, photos: 1)
        clouds[anna]!.deliveries = [.now, .never]
        _ = try await leave(anna)
        clouds[starter]!.deliveries = [.never]
        let lost = try await remove(anna)
        XCTAssertEqual(lost, .notKnown(.asked, why: nil))
        XCTAssertEqual(server.members, [anna, ben])
        let outcome = try await remove(anna)
        XCTAssertEqual(outcome, .done(unclear: 0))
        XCTAssertEqual(writing(anna)?.state, .closed(.removed))
        XCTAssertEqual(server.members, [ben])
        XCTAssertEqual(photos(of: anna), [])
    }

    func testSomebodyNobodyCanNameCanStillBePutOut() async throws {
        try await post(anna, photos: 1)
        put(anna, nil)
        let damaged = try await remove(anna)
        XCTAssertEqual(damaged, .out)
        XCTAssertEqual(server.members, [ben])
        XCTAssertEqual(photos(of: anna).count, 1)
        clouds[starter]!.hidesAccounts = true
        let door = door(), view = try await door.look()
        let hidden = try await door.remove(view.people.members[0], seen: view, then: departure(starter))
        XCTAssertEqual(hidden, .out)
        XCTAssertEqual(server.members, [])
    }

    func testThereIsNothingToTidyAfterSomebodyWhoIsIn() async throws {
        do {
            _ = try await departure(starter).tidy(after: anna, seen: seen(starter))
            XCTFail("Tidied")
        } catch { XCTAssertEqual(error as? FriendNotLeft, .nothingToDo) }
    }

    // MARK: Old looks and notes

    /// They were let in without a record, and got one and posted since.
    func testALookWithoutARecordIsNotBelieved() async throws {
        let posted = try XCTUnwrap(writing(anna))
        server.send(.init(sender: starter, deletes: [recordName(anna)]))
        let old = try await seen(anna), door = door(), view = try await door.look()
        put(anna, posted)
        try await post(anna, photos: 1)

        let left = try await departure(anna).leave(seen: old)
        XCTAssertEqual(left, .changed)
        let member = try XCTUnwrap(view.people.members.first { $0.account == anna })
        let removed = try await door.remove(member, seen: view, then: departure(starter))
        XCTAssertEqual(removed, .changed)
        XCTAssertEqual(server.members, [anna, ben])
        XCTAssertEqual(photos(of: anna).count, 1)
    }

    func testSomebodyWithoutARecordIsPutOutWithOne() async throws {
        server.send(.init(sender: starter, deletes: [recordName(anna)]))
        let outcome = try await remove(anna)
        XCTAssertEqual(outcome, .done(unclear: 0))
        XCTAssertEqual(server.members, [ben])
        XCTAssertEqual(writing(anna)?.state, .closed(.removed))
    }

    /// The way out landed unheard, and they came back with the old link,
    /// which leaves their record closed.
    func testAnOldNotePutsNobodyOutWhoCameBack() async throws {
        for phase in [0, 3] {
            try await tearDown()
            try await setUp()
            try await post(anna, photos: 1)
            clouds[anna]!.deliveries = Array(repeating: .now, count: phase) + [.never]
            _ = try await leave(anna)
            put(anna, writing(anna)?.after(.leave, by: anna, writer: anna, starter: starter)?
                .after(.finish, by: anna, writer: anna, starter: starter) ?? writing(anna))
            server.remove(anna)
            server.add(anna)
            let outcome = try await finish(anna)
            XCTAssertEqual(outcome, .stillIn(unclear: 0), "\(phase)")
            XCTAssertEqual(server.members, [anna, ben])
            XCTAssertEqual(try unfinished(anna), [])
        }
    }

    /// The account changes between the check and the page: that account has
    /// no such chapter, which says nothing about this one.
    func testNotThereFromAnotherAccountIsNotTheEnd() async throws {
        for step in [1, 3] {
            try await tearDown()
            try await setUp()
            try await post(anna, photos: 1)
            clouds[anna]!.deliveries = Array(repeating: .now, count: step) + [.never]
            _ = try await leave(anna)
            let cloud = clouds[anna]!
            cloud.beforePage = { cloud.me = "_other"; cloud.isElsewhere = true }
            let outcome = try await finish(anna)
            guard case .notKnown = outcome else { return XCTFail("\(outcome) \(step)") }
            XCTAssertEqual(try unfinished(anna).count, 1)
            XCTAssertEqual(server.members, [anna, ben])
        }
    }

    func testAnOpenStayOfSomebodyWhoIsOutCanBeClosed() async throws {
        try await post(anna, photos: 2)
        clouds[starter]!.hidesAccounts = true
        var door = door(), view = try await door.look()
        let member = view.people.members[0]
        do {
            _ = try await door.close(anna, seen: view, then: departure(starter))
            XCTFail("They may be in it")
        } catch { XCTAssertEqual(error as? FriendNotLeft, .lookAgain) }
        let out = try await door.remove(member, seen: view, then: departure(starter))
        XCTAssertEqual(out, .out)
        XCTAssertEqual(photos(of: anna).count, 2)

        clouds[starter]!.hidesAccounts = false
        door = self.door()
        view = try await door.look()
        let outcome = try await door.close(anna, seen: view, then: departure(starter))
        XCTAssertEqual(outcome, .done(unclear: 0))
        XCTAssertEqual(photos(of: anna), [])
        XCTAssertEqual(writing(anna)?.state, .closed(.removed))
        XCTAssertEqual(server.members, [ben])
    }

    /// Leaving by oneself never turns into having been removed.
    func testCloseIsOnlyForAnOpenStay() async throws {
        _ = try await leave(anna)
        let door = door(), view = try await door.look()
        do {
            _ = try await door.close(anna, seen: view, then: departure(starter))
            XCTFail("Closed")
        } catch { XCTAssertEqual(error as? FriendNotLeft, .nothingToDo) }
        XCTAssertEqual(writing(anna)?.state, .closed(.left))
    }

    /// Out before the app was opened again: it can't look any more.
    func testOutUnheardSaysNothingAboutWhatIsLeft() async throws {
        try await post(anna, photos: 1)
        clouds[anna]!.deliveries = [.now, .now, .now, .never]
        _ = try await leave(anna)
        server.remove(anna)
        let outcome = try await finish(anna)
        XCTAssertEqual(outcome, .out)
        XCTAssertEqual(try unfinished(anna), [])
    }
}
