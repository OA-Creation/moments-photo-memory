import XCTest
@testable import MomentsCore

/// Whoever comes back decides about their old photos; nothing goes by itself.
@MainActor
final class FriendReturnTests: XCTestCase {
    private typealias Server = FriendTestServer
    private let anna = "_anna", ben = "_ben", starter = "_starter"
    private let zoneName = "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE"
    private var root: URL!
    private var server: Server!
    private var clouds: [String: FriendTestCloud] = [:]
    private var journals: [String: FriendJournal] = [:]

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("FriendReturnTests-\(UUID().uuidString)")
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

    /// Went in with the old link on this device.
    private func enter(_ person: String) throws {
        server.add(person)
        try journals[person]!.begin(FriendAction(.enter, in: zone(person), person: person))
    }

    private func standing(_ person: String) async throws -> FriendStanding { try departure(person).standing(in: await seen(person)) }

    private func comeBack(_ person: String, keepingPhotos: Bool = false) async throws -> FriendDepartureOutcome {
        try await departure(person).comeBack(keepingPhotos: keepingPhotos, seen: seen(person))
    }

    private func gone() async throws -> [FriendGone] {
        let door = door()
        return try await door.gone(in: door.look())
    }

    // MARK: After leaving in the app

    func testComingBackBeginsANewStay() async throws {
        try await post(anna, photos: 2, words: "Before")
        let old = try XCTUnwrap(writing(anna))
        _ = try await leave(anna)
        try enter(anna)
        let standing = try await standing(anna)
        XCTAssertEqual(standing, .hasLeft)
        let outcome = try await comeBack(anna)
        XCTAssertEqual(outcome, .back(unclear: 0))
        XCTAssertEqual(writing(anna)?.state, .open)
        XCTAssertNotEqual(writing(anna)?.period, old.period)
        XCTAssertEqual(try unfinished(anna), [])
        let after = try await self.standing(anna)
        XCTAssertEqual(after, .mayPost)
        try await post(anna, photos: 1)
        XCTAssertEqual(photos(of: anna).count, 1)
        XCTAssertEqual(texts, ["Before"])
        XCTAssertEqual(server.members, [anna, ben])
    }

    /// An upload held since before the leave lands after the return.
    func testAnOldUploadNeverJoinsTheNewStay() async throws {
        let old = try await seen(anna)
        clouds[anna]!.deliveries = [.held, .never]
        try await post(anna, photos: 2, seen: old)
        let ticket = try XCTUnwrap(clouds[anna]!.tickets.dropLast().last)
        _ = try await departure(anna).leave(seen: old)
        try enter(anna)
        _ = try await comeBack(anna)
        server.arrive(ticket)
        XCTAssertEqual(photos(of: anna), [])
    }

    func testComingBackIsFinishedAfterAnyInterruption() async throws {
        for delivery in [Server.Delivery.answerLost, .never] {
            for step in 0..<3 {
                try await tearDown()
                try await setUp()
                try await post(anna, photos: 2)
                try await post(ben, photos: 1)
                try enter(anna)
                clouds[anna]!.deliveries = Array(repeating: .now, count: step) + [delivery]
                let first = try await comeBack(anna)
                if case .back = first {} else {
                    guard case .notKnown = first else { return XCTFail("\(first) \(step)") }
                    open(anna)
                    let note = try XCTUnwrap(unfinished(anna).first { $0.kind == .comeBack })
                    var outcome = await departure(anna).finish(note)
                    if (delivery, step) == (.never, 0) {
                        XCTAssertEqual(outcome, .changed)
                        XCTAssertEqual(photos(of: anna).count, 2)
                        outcome = try await comeBack(anna)
                    }
                    XCTAssertEqual(outcome, .back(unclear: 0), "\(delivery) \(step)")
                }
                XCTAssertEqual([anna, ben].map { photos(of: $0).count }, [0, 1])
                XCTAssertEqual(writing(anna)?.state, .open)
                XCTAssertEqual(server.members, [anna, ben])
                XCTAssertEqual(try unfinished(anna), [])
            }
        }
    }

    /// The leave stopped after its first step; then they changed their mind.
    func testAnUnfinishedLeaveIsReplaced() async throws {
        try await post(anna, photos: 1)
        clouds[anna]!.deliveries = [.now, .never]
        _ = try await leave(anna)
        let note = try XCTUnwrap(unfinished(anna).first)
        let standing = try await standing(anna)
        XCTAssertEqual(standing, .isLeaving(photos: 1))
        do { _ = try await comeBack(anna, keepingPhotos: true); XCTFail("Kept") } catch {
            XCTAssertEqual(error as? FriendNotLeft, .nothingToDo)
        }
        let outcome = try await comeBack(anna)
        XCTAssertEqual(outcome, .back(unclear: 0))
        XCTAssertEqual(photos(of: anna), [])
        let old = await departure(anna).finish(note)
        XCTAssertEqual(old, .outdated)
        XCTAssertEqual(server.members, [anna, ben])
    }

    func testOfTwoDevicesOnlyOneBeginsTheStay() async throws {
        _ = try await leave(anna)
        try enter(anna)
        let old = try await seen(anna)
        _ = try await comeBack(anna)
        let first = writing(anna)
        try await post(anna, photos: 1)
        let second = try await departure(anna).comeBack(keepingPhotos: false, seen: old)
        XCTAssertEqual(second, .back(unclear: 0))
        XCTAssertEqual(writing(anna)?.period, first?.period)
        XCTAssertEqual(photos(of: anna).count, 1)
    }

    // MARK: Without having left in the app

    func testTheirPhotosFromBeforeAreAskedAbout() async throws {
        try await post(anna, photos: 2, words: "Hello")
        server.remove(anna)
        try enter(anna)
        // Also after a restart, and nothing goes by itself.
        open(anna)
        for _ in 0..<2 {
            let standing = try await standing(anna)
            XCTAssertEqual(standing, .cameBack(photos: 2))
        }
        let period = writing(anna)?.period
        let kept = try await comeBack(anna, keepingPhotos: true)
        XCTAssertEqual(kept, .back(unclear: 0))
        XCTAssertEqual(photos(of: anna).count, 2)
        XCTAssertEqual(writing(anna)?.period, period)
        XCTAssertEqual(try unfinished(anna), [])
        let after = try await standing(anna)
        XCTAssertEqual(after, .mayPost)
        // They still go with a later leave.
        _ = try await leave(anna)
        XCTAssertEqual(photos(of: anna), [])
        XCTAssertEqual(texts, ["Hello"])
    }

    /// Accepted on two devices: the other one posted since the question.
    func testAPhotoPostedSinceTheQuestionIsNotTakenOut() async throws {
        try await post(anna, photos: 1)
        try enter(anna)
        let old = try await seen(anna)
        try await post(anna, photos: 1)
        for keeping in [false, true] {
            let outcome = try await departure(anna).comeBack(keepingPhotos: keeping, seen: old)
            XCTAssertEqual(outcome, .changed)
        }
        XCTAssertEqual(photos(of: anna).count, 2)
        let standing = try await standing(anna)
        XCTAssertEqual(standing, .cameBack(photos: 2))
    }

    func testKeepingThatIsNotConfirmedIsAskedAgain() async throws {
        try await post(anna, photos: 1)
        try enter(anna)
        clouds[anna]!.deliveries = [.never]
        let lost = try await comeBack(anna, keepingPhotos: true)
        XCTAssertEqual(lost, .notKnown(.asked, why: .wait(seconds: 0)))
        let standing = try await standing(anna)
        XCTAssertEqual(standing, .cameBack(photos: 1))
        clouds[anna]!.deliveries = [.answerLost]
        let found = try await comeBack(anna, keepingPhotos: true)
        XCTAssertEqual(found, .back(unclear: 0))
    }

    func testWhoeverIsNewIsAskedNothing() async throws {
        try enter(anna)
        let new = try await standing(anna)
        XCTAssertEqual(new, .mayPost)
        try await post(anna, photos: 1)
        let later = try await standing(anna)
        XCTAssertEqual(later, .mayPost)
        let other = try await standing(ben)
        XCTAssertEqual(other, .mayPost)
    }

    // MARK: After a removal

    func testARemovedPersonCannotBeginAStay() async throws {
        try await post(anna, photos: 1)
        _ = try await remove(anna)
        // Even if iCloud let them in.
        server.add(anna)
        let standing = try await standing(anna)
        XCTAssertEqual(standing, .needsStarter)
        do { _ = try await comeBack(anna); XCTFail("Came back") } catch { XCTAssertEqual(error as? FriendNotLeft, .needsStarter) }
        XCTAssertEqual(writing(anna)?.state, .closed(.removed))
    }

    func testARemovalDuringTheReturnWins() async throws {
        try await post(anna, photos: 1)
        try enter(anna)
        clouds[anna]!.deliveries = [.now, .never]
        _ = try await comeBack(anna)
        _ = try await remove(anna)
        open(anna)
        let note = try XCTUnwrap(unfinished(anna).first { $0.kind == .comeBack })
        let out = await departure(anna).finish(note)
        XCTAssertEqual(out, .out)
        XCTAssertEqual(writing(anna)?.state, .closed(.removed))
    }

    // MARK: The starter is asked

    func testOnlyWhoPostedAndIsOutIsAskedAbout() async throws {
        try await post(anna, photos: 2)
        try await post(ben, photos: 1)
        let nobody = try await gone()
        XCTAssertEqual(nobody, [])
        server.remove(anna)
        clouds[starter]!.namelessOutside = 1
        let one = try await gone()
        XCTAssertEqual(one, [FriendGone(account: anna, photos: 2)])
        // Somebody who is in can't be named: it could be her.
        clouds[starter]!.hidesAccounts = true
        let unknown = try await gone()
        XCTAssertEqual(unknown, [])
        XCTAssertEqual(photos(of: anna).count, 2)
    }

    /// The list is read first; she comes in and posts before the chapter is.
    func testSomebodyNewIsNotCalledGone() async throws {
        server.remove(anna)
        let door = door()
        var isFirst = true
        clouds[starter]!.beforePage = { [server, anna, unowned self] in
            guard isFirst else { return }
            isFirst = false
            server!.add(anna)
            self.put(anna, FriendWriting(state: .open, period: FriendRecordName.newRandom(), isUsed: true))
        }
        let view = try await door.look()
        let gone = try await door.gone(in: view)
        XCTAssertEqual(gone, [])
    }

    func testTheStartersYesTakesOutThePhotosAndTheyMayComeBack() async throws {
        try await post(anna, photos: 2, words: "Anna")
        try await post(ben, photos: 1)
        server.remove(anna)
        let door = door(), view = try await door.look(), person = try await door.gone(in: view)[0]
        let outcome = try await door.takeOutPhotos(ofGone: person, seen: view, then: departure(starter))
        XCTAssertEqual(outcome, .tidied(unclear: 0))
        XCTAssertEqual([anna, ben].map { photos(of: $0).count }, [0, 1])
        XCTAssertEqual(texts, ["Anna"])
        XCTAssertEqual(writing(anna)?.state, .closed(.left))
        try enter(anna)
        let back = try await comeBack(anna)
        XCTAssertEqual(back, .back(unclear: 0))
    }

    func testWhoeverIsBackBeforeTheYesLosesNothing() async throws {
        try await post(anna, photos: 1)
        server.remove(anna)
        let door = door(), view = try await door.look(), person = try await door.gone(in: view)[0]
        server.add(anna)
        let outcome = try await door.takeOutPhotos(ofGone: person, seen: view, then: departure(starter))
        XCTAssertEqual(outcome, .changed)
        XCTAssertEqual(photos(of: anna).count, 1)
        XCTAssertEqual(writing(anna)?.state, .open)
    }

    /// The yes never arrived, and she came back before the app went on.
    func testAnOldYesIsNotSentAgain() async throws {
        try await post(anna, photos: 1)
        server.remove(anna)
        let door = door(), view = try await door.look(), person = try await door.gone(in: view)[0]
        clouds[starter]!.deliveries = [.never]
        let lost = try await door.takeOutPhotos(ofGone: person, seen: view, then: departure(starter))
        XCTAssertEqual(lost, .notKnown(.asked, why: .wait(seconds: 0)))
        server.add(anna)
        let outcome = try await finish(starter)
        XCTAssertEqual(outcome, .changed)
        XCTAssertEqual(photos(of: anna).count, 1)
        XCTAssertEqual(try unfinished(starter), [])
    }

    /// A wish from before they left outside the app. They came back on
    /// another device, so this one's journal still has the note.
    func testAnOldWishDeletesNothingAfterAReturn() async throws {
        for isLeave in [true, false] {
            try await tearDown()
            try await setUp()
            try await post(anna, photos: 2)
            clouds[anna]!.deliveries = [.never]
            if isLeave { _ = try await leave(anna) } else { _ = try await comeBack(anna) }
            server.remove(anna)
            server.add(anna)
            let outcome = try await finish(anna)
            XCTAssertEqual(outcome, .changed)
            XCTAssertEqual(photos(of: anna).count, 2)
            XCTAssertEqual(server.members, [anna, ben])
            XCTAssertEqual(try unfinished(anna), [])
        }
    }

    /// Whether coming back changes the share's version isn't measured.
    func testSomebodyBackUnderTheSameVersionIsNotGone() async throws {
        try await post(anna, photos: 1)
        server.remove(anna)
        clouds[starter]!.fixedVersion = "same"
        let door = door(), view = try await door.look(), person = try await door.gone(in: view)[0]
        var isFirst = true
        clouds[starter]!.beforePage = { [server, anna] in
            if isFirst { server!.add(anna) }
            isFirst = false
        }
        let outcome = try await door.takeOutPhotos(ofGone: person, seen: view, then: departure(starter))
        XCTAssertEqual(outcome, .changed)
        XCTAssertEqual(photos(of: anna).count, 1)
        let gone = try await door.gone(in: view)
        XCTAssertEqual(gone, [])
    }
}
