import XCTest
@testable import MomentsCore

/// Words are offered only if iCloud was asked just now and agrees.
final class FriendWordsReadTests: XCTestCase {
    private typealias Zone = FriendWordsRead.Zone
    private let words = SyncRecordKey(.memory, "words"), note = SyncRecordKey(.photoNote, "note")

    private func state(_ zones: [Zone], on others: [SyncRecordKey] = []) -> FriendChapterWords.State {
        // Each zone has the words as they are here, unless a test says otherwise.
        let filled = zones.map { (zone: Zone) -> Zone in
            var zone = zone
            if zone.texts.isEmpty { zone.texts = [words: "mine"] }
            return zone
        }
        return FriendWordsRead(zones: filled, isSharing: false).state(of: words, text: "mine", on: others)
    }

    func testEveryZoneMustHaveBeenRead() {
        let own = Zone(isOwn: true, isComplete: true, records: [words: .same])
        XCTAssertEqual(state([own]), .clear)
        XCTAssertEqual(state([own, Zone(isOwn: false, isComplete: true)]), .clear)
        XCTAssertEqual(state([own, Zone(isOwn: false, isComplete: false)]), .unread)
        XCTAssertEqual(state([Zone(isOwn: true, isComplete: false, records: [words: .same])]), .unread)
        XCTAssertEqual(state([]), .unread)
        XCTAssertEqual(state([Zone(isOwn: false, isComplete: true, records: [words: .same])]), .unread, "The own zone wasn't asked")
    }

    /// The partner's zone is there, but its engine isn't running just now.
    func testAMissingPartnerZoneIsNoRead() {
        let own = Zone(isOwn: true, isComplete: true, records: [words: .same])
        XCTAssertFalse(FriendWordsRead(zones: [own], isSharing: true).isComplete)
        XCTAssertTrue(FriendWordsRead(zones: [own, Zone(isOwn: false, isComplete: true)], isSharing: true).isComplete)
    }

    /// Typed and saved here, and the sync has not queued it yet.
    func testWordsOtherThanICloudsAreNotOffered() {
        var own = Zone(isOwn: true, isComplete: true, records: [words: .same], texts: [words: "min"])
        XCTAssertEqual(state([own]), .unresolved)
        own.texts = [words: "mine"]
        let shared = Zone(isOwn: false, isComplete: true, records: [words: .same], texts: [words: "older"])
        XCTAssertEqual(state([own, shared]), .unresolved)
        XCTAssertEqual(state([own]), .clear)
    }

    /// Another device deletes the words; the shared zone hasn't heard of it
    /// yet, so the library keeps them.
    func testWordsDeletedInTheOwnZoneOnlyAreGone() throws {
        typealias F = SyncFixtures
        let memory = SyncRecordKey(.memory, "m")
        let local = InMemorySyncLocalStore([F.trip("a"), F.media("p", trip: "a"), F.memory("m", media: "p", text: "mine", at: 10)])
        let accounts = SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount)
        let server = InMemorySyncServer()
        let own = SyncCoordinator(accounts: accounts, state: try SyncStateStore(folder: F.temporaryFolder()),
                                  database: .privateDatabase, space: .own, local: local)
        own.otherZonesHold = { _ in true }
        let link = InMemorySyncDriver(coordinator: own, server: server)
        own.reconcile(localRecords: Array(local.records.values))
        link.send()
        link.fetch()
        XCTAssertEqual(own.friendWordsZone([memory], answers: [memory: .same], isComplete: true).texts, [memory: "mine"])
        let name = try XCTUnwrap(own.state.baseRecordName(for: memory))

        own.fetchedDeletion(type: .memory, recordName: name)
        XCTAssertNotNil(local.record(for: memory), "Kept for the shared zone")
        let shared = Zone(isOwn: false, isComplete: true, records: [memory: .same], texts: [memory: "mine"])
        for isSettled in [false, true] {
            if isSettled { own.settleDroppedAfterFetch { (_: SyncRecord) -> Bool in false } }
            let zone = own.friendWordsZone([memory], answers: [:], isComplete: true)
            let read = FriendWordsRead(zones: [zone, shared], isSharing: true)
            XCTAssertEqual(read.state(of: memory, text: "mine"), .pendingDeletion)
        }
    }

    /// Words on the partner's photo are only in the shared zone, and words on
    /// one's own may be in both. One that disagrees is enough.
    func testTheWorstAnswerCounts() {
        let own = Zone(isOwn: true, isComplete: true)
        for (answer, expected) in [
            (FriendWordsRead.Answer.same, FriendChapterWords.State.clear), (.changed, .unresolved),
            (.gone, .pendingDeletion), (.unread, .unread)
        ] {
            let shared = Zone(isOwn: false, isComplete: true, records: [words: answer])
            XCTAssertEqual(state([own, shared]), expected)
            XCTAssertEqual(state([Zone(isOwn: true, isComplete: true, records: [words: .same]), shared]), expected)
        }
        XCTAssertEqual(state([own]), .unresolved, "No zone has them")
    }

    func testWhatIsStillOnItsWayIsNotOffered() {
        var zone = Zone(isOwn: true, isComplete: true, records: [words: .same, note: .same])
        zone.waitingSaves = [words]
        XCTAssertEqual(state([zone]), .unresolved)
        zone.waitingDeletes = [words]
        XCTAssertEqual(state([zone]), .pendingDeletion)
        // Something to send about the note takes nothing back.
        zone = Zone(isOwn: true, isComplete: true, records: [words: .same, note: .same], waitingSaves: [note])
        XCTAssertEqual(state([zone], on: [note]), .clear)
        zone.waitingDeletes = [note]
        XCTAssertEqual(state([zone], on: [note]), .pendingDeletion)
        zone = Zone(isOwn: true, isComplete: true, records: [words: .same, note: .changed])
        XCTAssertEqual(state([zone], on: [note]), .unresolved)
    }

    // MARK: Whose library

    private func withRoot(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LibraryAccounts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    private func use(_ account: String, _ root: URL) throws {
        try FileManager.default.createDirectory(
            at: SyncStateStore.accountFolder(root: root, accountID: account), withIntermediateDirectories: true
        )
    }

    private func history(_ root: URL, _ account: String = "_anna", restoredAt: Date? = nil) -> FriendChapterWords.AccountHistory {
        LibraryAccounts.history(root: root, accountID: account, restoredAt: restoredAt)
    }

    func testOnlyOneAccountEverIsAYes() throws {
        try withRoot { root in
            XCTAssertEqual(history(root), .unknown, "No folder")
            try use("_ben", root)
            XCTAssertEqual(history(root), .unknown, "Not this account's")
            try use("_anna", root)
            XCTAssertEqual(history(root), .no)
        }
        try withRoot { root in
            try use("_anna", root)
            try Data().write(to: root.appendingPathComponent("own-photos-of"))
            XCTAssertEqual(history(root), .yes)
            // A backup has no such folders: a restored library may be anybody's.
            XCTAssertEqual(history(root, restoredAt: Date()), .unknown)
        }
    }

    func testAnAnswerHoldsForWhatWasAsked() throws {
        try withRoot { root in
            try use("_anna", root)
            try use("_ben", root)
            let restored = Date(timeIntervalSinceReferenceDate: 756_000_000.123_456)
            try LibraryAccounts.keepAnswer(true, root: root, accountID: "_anna", restoredAt: restored)
            XCTAssertEqual(history(root, restoredAt: restored), .yes)
            XCTAssertEqual(history(root), .no, "Another restore")
            XCTAssertEqual(history(root, "_ben", restoredAt: restored), .no, "Another person")
            try use("_carl", root)
            XCTAssertEqual(history(root, restoredAt: restored), .no, "Somebody else came since")
            try LibraryAccounts.keepAnswer(false, root: root, accountID: "_anna", restoredAt: nil)
            XCTAssertEqual(history(root), .no)
        }
        try withRoot { root in
            try use("_anna", root)
            try LibraryAccounts.keepAnswer(false, root: root, accountID: "_anna", restoredAt: nil)
            XCTAssertEqual(history(root), .no, "They said so themselves")
            XCTAssertThrowsError(try LibraryAccounts.keepAnswer(true, root: root, accountID: "_ben", restoredAt: nil))
        }
    }

    /// Once for each account that came and for each restore, and it says why.
    func testTheyAreAskedOnceAndToldWhy() throws {
        try withRoot { root in
            func mustAsk(_ restoredAt: Date? = nil) -> LibraryAccounts.Doubt? {
                LibraryAccounts.mustAsk(root: root, accountID: "_anna", restoredAt: restoredAt)
            }
            func answer(_ isMine: Bool, _ restoredAt: Date?) throws {
                try LibraryAccounts.keepAnswer(isMine, root: root, accountID: "_anna", restoredAt: restoredAt)
                XCTAssertNil(mustAsk(restoredAt))
                XCTAssertEqual(history(root, restoredAt: restoredAt), isMine ? .yes : .no)
            }
            let restored = Date(timeIntervalSinceReferenceDate: 756_000_000.123_456)
            XCTAssertNil(mustAsk(restored), "Not this account's: the words stay out")
            try use("_anna", root)
            XCTAssertNil(mustAsk())
            XCTAssertEqual(mustAsk(restored), .backup)
            try answer(true, restored)
            try answer(false, restored)
            XCTAssertEqual(mustAsk(restored.addingTimeInterval(1)), .backup, "Another restore")
            try use("_ben", root)
            XCTAssertEqual(mustAsk(restored), .otherAccount, "Somebody else came since")
            try answer(true, nil)
            try answer(false, nil)
            XCTAssertEqual(mustAsk(restored), .otherAccount, "Another library since")
            try use("_carl", root)
            XCTAssertEqual(mustAsk(), .otherAccount, "Somebody else came since")
        }
    }
}
