import XCTest
@testable import MomentsCore

/// Asking with a link says no more than is known, and leaves only a date.
@MainActor
final class FriendAskingTests: XCTestCase {
    private static let zoneName = "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE"
    private let anna = "_anna"
    private let link = FriendChapterLink(pasted: "https://www.icloud.com/share/0a1B-2c3_D4")!
    private let day = Date(timeIntervalSince1970: 1_800_000_000)
    private var root: URL!
    private var notes: FriendRequestNotes!
    private let cloud = Cloud()

    @MainActor
    private final class Cloud: FriendLinkCloud {
        var canAsk = true
        var me = "_anna"
        var meaning: Result<FriendLinkMeaning, FriendSendTrouble> = .success(.canAsk)
        var answer: Result<Void, FriendSendTrouble> = .success(())
        var meanwhile: () -> Void = {}
        var asked = 0

        func account() async throws -> String { me }
        func look(at link: FriendChapterLink, account: String) async throws -> (meaning: FriendLinkMeaning, invitation: Void) {
            (try meaning.get(), ())
        }
        func accept(_ invitation: Void) async throws { XCTFail("Asking accepts nothing") }
        func ask(with link: FriendChapterLink) async throws {
            asked += 1
            meanwhile()
            try answer.get()
        }
    }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("FriendAskingTests-\(UUID().uuidString)")
        notes = FriendRequestNotes(root: root, accountID: anna)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func asking() -> FriendAsking<Cloud> {
        FriendAsking(account: anna, notes: notes, cloud: cloud, now: { [day] in day })
    }

    private func assertNotAsked(_ expected: FriendNotAsked, line: UInt = #line) async {
        do {
            let outcome = try await asking().ask(with: link)
            XCTFail("\(outcome)", line: line)
        } catch { XCTAssertEqual(error as? FriendNotAsked, expected, line: line) }
        XCTAssertEqual(cloud.asked, 0, line: line)
        XCTAssertEqual((try? notes.all())?.count ?? 0, 0, line: line)
    }

    func testOnlyOneICloudShareLinkIsTaken() {
        XCTAssertEqual(link.url.absoluteString, "https://www.icloud.com/share/0a1B-2c3_D4")
        for text in ["  https://www.icloud.com/share/0a1B-2c3_D4#Moments\n",
                     "Join us: https://www.icloud.com/share/0a1B-2c3_D4 https://example.invalid/x"] {
            XCTAssertEqual(FriendChapterLink(pasted: text), link, text)
        }
        for text in ["", "hello", "http://www.icloud.com/share/abc", "https://www.icloud.com.example.invalid/share/abc",
                     "https://x@www.icloud.com/share/abc", "https://www.icloud.com/share/abc https://www.icloud.com/share/def"] {
            XCTAssertNil(FriendChapterLink(pasted: text), text)
        }
        XCTAssertFalse("\(link) \(String(reflecting: link))".contains("0a1B"))
    }

    func testWhatALinkMeans() {
        func meaning(_ zone: String, _ owner: String, _ standing: FriendLinkMeaning.Standing, other: Bool = false) -> FriendLinkMeaning {
            FriendLinkMeaning(zoneName: zone, ownerName: owner, standing: standing, isOtherApp: other, account: anna)
        }
        let theirs = FriendChapterZone(zoneName: Self.zoneName, zoneOwnerName: "_starter", database: .sharedDatabase)!
        let mine = FriendChapterZone(zoneName: Self.zoneName, zoneOwnerName: anna, database: .privateDatabase)!
        XCTAssertEqual(meaning("", "", .none), .canAsk, "All that a stranger is told")
        XCTAssertEqual(meaning("", "", .none, other: true), .somethingElse)
        XCTAssertEqual(meaning("", "", .pending), .somethingElse)
        XCTAssertEqual(meaning(Self.zoneName, "", .accepted), .somethingElse)
        XCTAssertEqual(meaning(Self.zoneName, "_starter", .none), .canAsk)
        XCTAssertEqual(meaning(Self.zoneName, "_starter", .pending), .invited(theirs))
        XCTAssertEqual(meaning(Self.zoneName, "_starter", .accepted), .isIn(theirs))
        XCTAssertEqual(meaning(Self.zoneName, anna, .accepted), .own(mine))
        XCTAssertEqual(meaning(Self.zoneName, "__defaultOwner__", .none), .own(mine))
        XCTAssertEqual(meaning("moments-shared", "_starter", .pending), .somethingElse)
        XCTAssertEqual(meaning(Self.zoneName.replacingOccurrences(of: "v1", with: "v2"), "_starter", .accepted), .newerVersion)
    }

    func testARequestLeavesOnlyItsDate() async throws {
        let outcome = try await asking().ask(with: link)
        let note = FriendRequestNote(id: link.fingerprint, askedAt: day, isConfirmed: true)
        XCTAssertEqual(outcome, .submitted(note))
        XCTAssertEqual(try notes.all(), [note])
        XCTAssertEqual(try notes.note(for: link), note)
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)!.allObjects as! [URL]
        let texts = try files.filter { $0.pathExtension == "json" }.map { String(decoding: try Data(contentsOf: $0), as: UTF8.self) }
        XCTAssertEqual(texts.count, 1)
        XCTAssertFalse(texts[0].contains("0a1B") || texts[0].contains("icloud.com"))
        try notes.forget(note.id)
        try notes.forget(note.id)
        XCTAssertEqual(try notes.all(), [])
    }

    func testALostAnswerIsNotConfirmedAndCanBeTriedAgain() async throws {
        cloud.answer = .failure(.wait(seconds: 0))
        let outcome = try await asking().ask(with: link)
        let note = FriendRequestNote(id: link.fingerprint, askedAt: day, isConfirmed: false)
        XCTAssertEqual(outcome, .notConfirmed(note, why: .wait(seconds: 0)))
        XCTAssertEqual(FriendRequestNotes(root: root, accountID: anna).allForTest, [note])
        cloud.answer = .success(())
        _ = try await asking().ask(with: link)
        XCTAssertEqual(try notes.all().map(\.isConfirmed), [true])
    }

    func testNothingIsAskedWithoutReason() async throws {
        let zone = FriendChapterZone(zoneName: Self.zoneName, zoneOwnerName: "_starter", database: .sharedDatabase)!
        for meaning in [FriendLinkMeaning.isIn(zone), .invited(zone), .own(zone), .newerVersion, .somethingElse] {
            cloud.meaning = .success(meaning)
            await assertNotAsked(.meaning(meaning))
        }
        cloud.meaning = .failure(.gone)
        await assertNotAsked(.leadsNowhere)
        cloud.meaning = .success(.canAsk)
        cloud.me = "_ben"
        await assertNotAsked(.wrongAccount)
        cloud.me = anna
        cloud.canAsk = false
        await assertNotAsked(.needsNewerSystem)
        cloud.canAsk = true
        notes.close()
        await assertNotAsked(.wrongAccount)
    }

    func testNothingIsAskedIfItCannotBeNoted() async throws {
        var disk = MyWritingDisk.live
        disk.write = { _, _ in throw MyWriting.Trouble.diskFull }
        notes = FriendRequestNotes(root: root, accountID: anna, disk: disk)
        do {
            _ = try await asking().ask(with: link)
            XCTFail("It was asked")
        } catch { XCTAssertEqual(error as? FriendJournal.Trouble, .disk(.diskFull)) }
        XCTAssertEqual(cloud.asked, 0)
    }

    func testTheReminderGoesOnceThePersonIsIn() async throws {
        _ = try await asking().ask(with: link)
        cloud.meaning = .success(.isIn(FriendChapterZone(zoneName: Self.zoneName, zoneOwnerName: "_starter", database: .sharedDatabase)!))
        _ = try await asking().look(at: link)
        XCTAssertEqual(try notes.all(), [])
    }

    func testAnotherAccountHearsNothing() async throws {
        cloud.meanwhile = { [weak self] in self?.notes.close() }
        let outcome = try await asking().ask(with: link)
        XCTAssertEqual(outcome, .outdated)
    }
}

private extension FriendRequestNotes {
    var allForTest: [FriendRequestNote] { (try? all()) ?? [] }
}
