import XCTest
@testable import MomentsCore

/// Nobody gets in but whom the starter chose, against exactly what they saw.
@MainActor
final class FriendDoorTests: XCTestCase {
    private typealias Door = FriendDoor<FriendTestCloud, FriendTestCloud>
    private let starter = "_starter", anna = "_anna", ben = "_ben"
    private let zone = FriendChapterZone(zoneOwnerName: "_starter")!
    private var root: URL!
    private var server: FriendTestServer!
    private var cloud: FriendTestCloud!
    private var journal: FriendJournal!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("FriendDoorTests-\(UUID().uuidString)")
        server = FriendTestServer(owner: starter, members: [])
        put(starter, .admitted())
        server.allowRequests()
        server.ask(anna)
        cloud = FriendTestCloud(server, me: starter)
        open()
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func open() { journal = FriendJournal(root: root, accountID: starter) }
    private func door() -> Door { Door(zone: zone, account: starter, journal: journal, source: cloud, cloud: cloud) }
    private func recordName(_ person: String) -> String { FriendRecordName.writer(account: person, zoneName: zone.zoneName) }

    /// Writes somebody's record as if it had come about that way.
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

    private func asker(_ person: String, in view: Door.View) throws -> FriendAsker {
        try XCTUnwrap(view.people.askers.first { $0.name == "Name of \(person)" })
    }

    private func approve(_ person: String) async throws -> FriendDoorOutcome {
        let door = door(), view = try await door.look()
        return try await door.approve(asker(person, in: view), seen: view)
    }

    private func assertNotAnswered(
        _ expected: FriendNotAnswered, line: UInt = #line, _ work: () async throws -> FriendDoorOutcome
    ) async {
        let sent = cloud.sent.count
        do {
            let outcome = try await work()
            XCTFail("\(outcome)", line: line)
        } catch { XCTAssertEqual(error as? FriendNotAnswered, expected, line: line) }
        XCTAssertEqual(cloud.sent.count, sent, line: line)
    }

    private var unfinished: [FriendAction] { get throws { try journal.contents().actions } }

    func testAYesLetsOnePersonInWithTheirRecordInOneRequest() async throws {
        server.ask(ben)
        let outcome = try await approve(anna)
        XCTAssertEqual(outcome, .done)
        XCTAssertEqual(server.members, [anna])
        XCTAssertEqual(writing(anna)?.state, .open)
        XCTAssertNil(writing(ben))
        XCTAssertEqual(cloud.sent.map(\.count), [2])
        XCTAssertEqual(try unfinished, [])
        // Ben still asks.
        let view = try await door().look()
        XCTAssertEqual(view.people.askers.map(\.account), [ben])
        XCTAssertEqual(view.people.members.map(\.account), [anna])
    }

    func testANoLetsNobodyInAndTheyMayAskAgain() async throws {
        let door = door()
        for _ in 0..<2 {
            let view = try await door.look()
            let outcome = try await door.refuse(asker(anna, in: view), seen: view)
            XCTAssertEqual(outcome, .done)
            let after = try await door.look()
            XCTAssertEqual(after.people.askers, [])
            XCTAssertEqual(server.members, [])
            XCTAssertNil(writing(anna))
            server.ask(anna)
        }
    }

    /// Ben asks, or the other Mac answers, while the starter looks at Anna.
    func testWhatWasNotSeenIsNeverOverwritten() async throws {
        let door = door()
        let old = try await door.look()
        server.ask(ben)
        let outcome = try await door.approve(asker(anna, in: old), seen: old)
        XCTAssertEqual(outcome, .notDone(why: .conflict))
        XCTAssertEqual(server.members, [])
        XCTAssertNil(writing(anna))
        XCTAssertEqual(try unfinished, [])
        let next = try await door.look()
        XCTAssertEqual(next.people.askers.map(\.account), [anna, ben])
        server.remove(anna)
        let refusal = try await door.refuse(asker(ben, in: next), seen: next)
        XCTAssertEqual(refusal, .notDone(why: .conflict))
    }

    func testOneLookIsForOneAnswer() async throws {
        server.ask(ben)
        let door = door(), view = try await door.look()
        _ = try await door.approve(asker(anna, in: view), seen: view)
        await assertNotAnswered(.lookAgain) { try await door.approve(asker(ben, in: view), seen: view) }
        await assertNotAnswered(.lookAgain) { try await door.refuse(asker(ben, in: view), seen: view) }
    }

    /// CloudKit's share is changed in place before it is sent.
    func testALookThatFailedIsNotUsedForSomebodyElse() async throws {
        server.ask(ben)
        let door = door(), view = try await door.look()
        cloud.me = anna
        await assertNotAnswered(.wrongAccount) { try await door.approve(asker(anna, in: view), seen: view) }
        cloud.me = starter
        await assertNotAnswered(.lookAgain) { try await door.approve(asker(ben, in: view), seen: view) }
        await assertNotAnswered(.lookAgain) { try await door.refuse(asker(anna, in: view), seen: view) }
    }

    func testTheNoteOfALostYesStaysIfTheNextCannotBeWritten() async throws {
        cloud.deliveries = [.held]
        _ = try await approve(anna)
        let old = try unfinished
        var disk = MyWritingDisk.live
        disk.write = { _, _ in throw MyWriting.Trouble.diskFull }
        journal = FriendJournal(root: root, accountID: starter, disk: disk)
        do {
            _ = try await approve(anna)
            XCTFail("It was sent")
        } catch { XCTAssertEqual(error as? FriendJournal.Trouble, .disk(.diskFull)) }
        XCTAssertEqual(cloud.sent.count, 1)
        XCTAssertEqual(try unfinished, old)
    }

    func testALostYesThatLandedIsFound() async throws {
        cloud.deliveries = [.answerLost]
        let outcome = try await approve(anna)
        XCTAssertEqual(outcome, .done)
        XCTAssertEqual(try unfinished, [])
    }

    func testAYesThatMayStillLandIsNotKnown() async throws {
        cloud.deliveries = [.held]
        let outcome = try await approve(anna)
        XCTAssertEqual(outcome, .notKnown(why: .wait(seconds: 0)))
        open()
        let action = try XCTUnwrap(unfinished.first)
        let again = await door().finish(action)
        XCTAssertEqual(again, .notKnown(why: nil))

        // Another change of the share used up the version it quotes.
        server.ask(ben)
        let later = await door().finish(action)
        XCTAssertEqual(later, .notDone(why: nil))
        server.arrive(cloud.tickets[0])
        XCTAssertEqual(server.members, [])
        XCTAssertEqual(try unfinished, [])
    }

    func testASecondYesAfterALostOneLetsThemInOnce() async throws {
        cloud.deliveries = [.held]
        _ = try await approve(anna)
        let outcome = try await approve(anna)
        XCTAssertEqual(outcome, .done)
        let before = writing(anna)
        server.arrive(cloud.tickets[0])
        XCTAssertEqual(writing(anna), before)
        XCTAssertEqual(try unfinished, [])
    }

    func testARefusalUsesUpALostYes() async throws {
        cloud.deliveries = [.held]
        _ = try await approve(anna)
        let door = door(), view = try await door.look()
        let refused = try await door.refuse(asker(anna, in: view), seen: view)
        XCTAssertEqual(refused, .done)
        server.arrive(cloud.tickets[0])
        XCTAssertEqual(server.members, [])
        let action = try XCTUnwrap(unfinished.first)
        let end = await door.finish(action)
        XCTAssertEqual(end, .notDone(why: nil))
    }

    func testTheStarterAndWhoeverIsInAreNotLetInAgain() async throws {
        server.ask(starter)
        await assertNotAnswered(.isInAlready) { try await self.approve(self.starter) }
        server.ask(ben)
        server.add(ben)
        await assertNotAnswered(.isInAlready) { try await self.approve(self.ben) }
    }

    /// Their photos from before may still be in the chapter.
    func testAnUnfinishedStayComesFirst() async throws {
        let open = FriendWriting(state: .open, period: FriendRecordName.newRandom(), isUsed: true)
        for old in [open, open.after(.leave, by: anna, writer: anna, starter: starter)!] {
            put(anna, old)
            await assertNotAnswered(.oldStay) { try await self.approve(self.anna) }
        }
        put(anna, nil)
        await assertNotAnswered(.recordUnclear) { try await self.approve(self.anna) }
        XCTAssertEqual(try unfinished, [])
    }

    func testSomebodyRemovedComesBackWithANewStay() async throws {
        for reason in [FriendWriting.Reason.left, .removed] {
            let old = FriendWriting(state: .closed(reason), period: FriendRecordName.newRandom(), isUsed: true)
            put(anna, old)
            server.ask(anna)
            let outcome = try await approve(anna)
            XCTAssertEqual(outcome, .done)
            XCTAssertEqual(writing(anna)?.state, .open)
            XCTAssertNotEqual(writing(anna)?.period, old.period)
            server.remove(anna)
        }
    }

    /// They left without having posted, for example in the system settings.
    func testAnUnusedStayIsReplaced() async throws {
        let old = FriendWriting.admitted()
        put(anna, old)
        let outcome = try await approve(anna)
        XCTAssertEqual(outcome, .done)
        XCTAssertEqual(writing(anna)?.state, .open)
        XCTAssertNotEqual(writing(anna)?.period, old.period)
    }

    func testAMemberGetsTheMissingRecordOnce() async throws {
        cloud.hidesAccounts = true
        _ = try await approve(anna)
        let left = FriendWriting(state: .closed(.left), period: FriendRecordName.newRandom(), isUsed: true)
        put(ben, left)
        server.add(ben)
        let door = door()
        let hidden = try await door.admitMembers(seen: door.look())
        XCTAssertEqual(hidden, .done)
        XCTAssertNil(writing(anna))
        cloud.hidesAccounts = false
        let view = try await door.look()
        let first = try await door.admitMembers(seen: view)
        XCTAssertEqual(first, .done)
        let made = writing(anna)
        XCTAssertEqual(made?.state, .open)
        XCTAssertEqual(writing(ben), left)
        // The other Mac does the same.
        let second = try await door.admitMembers(seen: view)
        XCTAssertEqual(second, .notDone(why: .conflict))
        XCTAssertEqual(writing(anna), made)
    }

    func testSomebodyWithoutAnAccountGetsInWithoutARecord() async throws {
        cloud.hidesAccounts = true
        let outcome = try await approve(anna)
        XCTAssertEqual(outcome, .done)
        XCTAssertEqual(server.members, [anna])
        XCTAssertNil(writing(anna))
        XCTAssertEqual(try unfinished, [])
    }

    func testOnlyTheStarterAnswersOnANewSystem() async throws {
        let view = try await door().look()
        let anna = try asker(anna, in: view)
        cloud.me = ben
        await assertNotAnswered(.wrongAccount) { try await self.door().approve(anna, seen: view) }
        XCTAssertEqual(try unfinished, [])
        cloud.me = starter
        cloud.canTakeRequests = false
        await assertNotAnswered(.needsNewerSystem) { _ = try await self.door().look(); return .done }
    }

    func testWhoAsksIsNeverPrintedOrStored() async throws {
        let person = FriendAsker(id: 0, account: anna, name: "Anna", contact: "anna@example.invalid")
        XCTAssertFalse("\(person) \(String(reflecting: person))".contains("nna"))
        cloud.deliveries = [.held]
        _ = try await approve(anna)
        for file in FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)!.allObjects as! [URL] {
            guard file.pathExtension == "json" else { continue }
            XCTAssertFalse(String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("Name of"))
        }
    }

    /// They were removed, asked again, and iCloud didn't name them at the yes.
    func testAMemberWhoWasRemovedBeforeGetsANewStay() async throws {
        let old = FriendWriting(state: .closed(.removed), period: FriendRecordName.newRandom(), isUsed: true)
        put(anna, old)
        cloud.hidesAccounts = true
        _ = try await approve(anna)
        cloud.hidesAccounts = false
        let door = door(), view = try await door.look()
        let outcome = try await door.admitMembers(seen: view)
        XCTAssertEqual(outcome, .done)
        XCTAssertEqual(writing(anna)?.state, .open)
        XCTAssertNotEqual(writing(anna)?.period, old.period)
    }

    /// The list is read first: they are in it, and removed a moment later.
    func testARemovalWhileLookingIsNotAYes() async throws {
        put(ben, .admitted())
        server.add(ben)
        var isFirst = true
        cloud.beforePage = { [server, ben, unowned self] in
            guard isFirst else { return }
            isFirst = false
            server!.remove(ben)
            self.put(ben, FriendWriting(state: .closed(.removed), period: FriendRecordName.newRandom(), isUsed: true))
        }
        let door = door(), view = try await door.look()
        XCTAssertEqual(view.chapter.reading.writers[ben]?.state, .closed(.removed))
        let outcome = try await door.admitMembers(seen: view)
        XCTAssertEqual(outcome, .notDone(why: .conflict))
        XCTAssertEqual(writing(ben)?.state, .closed(.removed))
    }

    /// iCloud took one half of a yes, as it did (12-30) with two spellings of
    /// the zone in one request. The list decides whether they are in.
    func testHalfAYesIsToldAsItIs() async throws {
        server.facts.isAtomic = false
        let door = door(), old = try await door.look()
        server.ask(ben)
        let recordOnly = try await door.approve(asker(anna, in: old), seen: old)
        XCTAssertEqual(server.members, [])
        XCTAssertEqual(writing(anna)?.state, .open)
        XCTAssertEqual(recordOnly, .notDone(why: .conflict))
        XCTAssertEqual(try unfinished, [])

        put(ben, .removed())
        let view = try await door.look()
        put(ben, .removed())
        let shareOnly = try await door.approve(asker(ben, in: view), seen: view)
        XCTAssertEqual(server.members, [ben])
        XCTAssertEqual(shareOnly, .done, "They are in; the record is made like any missing one")
        XCTAssertEqual(try unfinished, [])
        _ = try await door.admitMembers(seen: door.look())
        XCTAssertEqual(writing(ben)?.state, .open)
    }

    /// The record alone landed and no answer came: the share is unchanged, so
    /// they can't be in.
    func testAnUnheardHalfIsNotAYes() async throws {
        cloud.deliveries = [.never]
        cloud.meanwhile = { [unowned self] in
            guard case .string(let text)? = cloud.sent[0].last?.fields["name"], case .known(let half) = FriendWriting.read(text) else { return }
            put(anna, half)
        }
        let outcome = try await approve(anna)
        XCTAssertEqual(writing(anna)?.state, .open)
        XCTAssertEqual(outcome, .notKnown(why: .wait(seconds: 0)))
        XCTAssertEqual(try unfinished.count, 1)
    }
}
