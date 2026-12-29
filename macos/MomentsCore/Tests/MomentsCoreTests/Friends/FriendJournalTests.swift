import Foundation
import XCTest
@testable import MomentsCore

@MainActor
final class FriendJournalTests: XCTestCase {
    private typealias Trouble = FriendJournal.Trouble
    private let anna = "_anna", starter = "_starter"
    private let zone = FriendChapterZone(
        zoneName: "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE", zoneOwnerName: "_starter", database: .sharedDatabase
    )!
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("FriendJournalTests-\(UUID().uuidString)")
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    /// A new one each time, as after the app was killed.
    private func journal(_ account: String? = nil, disk: MyWritingDisk = .live) -> FriendJournal {
        FriendJournal(root: root, accountID: account ?? anna, disk: disk)
    }

    private func action(_ kind: FriendAction.Kind, period: String? = "p", person: String? = nil, clearing: [String]? = nil) -> FriendAction {
        FriendAction(kind, in: zone, person: person ?? anna, period: period, records: ["r"],
                     writer: .init(systemFields: Data([1]), writing: .admitted()), clearing: clearing)
    }

    private func assert(_ trouble: Trouble, line: UInt = #line, _ work: () throws -> Void) {
        XCTAssertThrowsError(try work(), line: line) { XCTAssertEqual($0 as? Trouble, trouble, line: line) }
    }

    private func file(of action: FriendAction) -> URL {
        SyncStateStore.accountFolder(root: root, accountID: anna).appendingPathComponent(action.id + ".json")
    }

    // MARK: What is kept

    func testAnUnfinishedActionIsThereAfterARestart() async throws {
        let used = try XCTUnwrap(FriendWriting.admitted().after(.post, by: anna, writer: anna, starter: starter))
        let words = ["a", "b"].map { FriendAction.Words(record: $0, entryID: "e-\($0)", submissionID: "s-\($0)") }
        let post = FriendAction(.post, in: zone, person: anna, period: used.period, records: ["a", "b", "photo"],
                                writer: .init(systemFields: Data([7]), writing: used), words: words)
        try journal().begin(post)
        XCTAssertEqual(try journal().contents(), .init(actions: [post], unreadable: 0))
        let found = try XCTUnwrap(journal().contents().actions.first)
        XCTAssertEqual(found.zone, zone)
        XCTAssertEqual(found.writer?.writing, used, "Also that this stay was used")
        XCTAssertEqual(found.words, words)
        let settled = try journal().advance(post, to: .settled)
        XCTAssertEqual(try journal().contents().actions, [settled])
        try journal().end(settled)
        XCTAssertEqual(try journal().contents(), .init(actions: [], unreadable: 0))
    }

    func testAnActionBeginsOnceAndInItsFirstPhase() async throws {
        let journal = journal()
        for wrong in [action(.takeOut), action(.takeOut, clearing: []), action(.post, clearing: ["x"]),
                      FriendAction(.post, in: zone, person: anna, period: "p", records: ["r"])] {
            assert(.wrongPhase) { try journal.begin(wrong) }
        }
        let takeOut = action(.takeOut, clearing: ["x", "y"])
        try journal.begin(takeOut)
        let later = try journal.advance(takeOut, to: .clearing(["y"]))
        assert(.busy) { try journal.begin(takeOut) }
        XCTAssertEqual(try journal.contents().actions, [later])
        assert(.wrongPhase) { try journal.end(later) }
        try journal.giveUp(later)
        XCTAssertEqual(try journal.contents().actions, [])
    }

    func testOnlyOnePostAtATimeAndNoneWhileLeaving() async throws {
        let journal = journal()
        try journal.begin(action(.post))
        assert(.busy) { try journal.begin(action(.post)) }
        try journal.begin(action(.post, period: "a later stay"))
        try journal.begin(action(.post, person: "_ben"))
        let leave = action(.leave)
        try journal.begin(leave)
        assert(.busy) { try journal.begin(action(.leave)) }
        try journal.begin(action(.takeOut, clearing: ["x"]))
        try journal.begin(action(.takeOut, clearing: ["y"]))
        try journal.begin(action(.stop, period: nil))
        assert(.busy) { try journal.begin(action(.approve, period: nil, person: "_carl")) }
    }

    func testRecordsToDeleteAreFixedAndAllMustBeGone() async throws {
        let journal = journal()
        var leave = action(.leave)
        try journal.begin(leave)
        assert(.wrongPhase) { _ = try journal.advance(leave, to: .settled) }
        leave = try journal.advance(leave, to: .clearing(["a", "b"]))
        for wrong in [FriendAction.Phase.clearing(["a", "c"]), .ending, .unanswered, .settled] {
            assert(.wrongPhase) { _ = try journal.advance(leave, to: wrong) }
        }
        assert(.wrongPhase) { try journal.end(leave) }
        leave = try journal.advance(leave, to: .clearing(["b"]))
        leave = try journal.advance(leave, to: .clearing([]))
        assert(.wrongPhase) { try journal.end(leave) }
        leave = try journal.advance(leave, to: .ending)
        try journal.end(leave)

        let takeOut = action(.takeOut, clearing: ["a"])
        try journal.begin(takeOut)
        assert(.wrongPhase) { try journal.end(takeOut) }
        try journal.end(journal.advance(takeOut, to: .clearing([])))
    }

    func testAnOlderResultChangesNothing() async throws {
        let journal = journal()
        let post = action(.post)
        try journal.begin(post)
        let settled = try journal.advance(post, to: .settled)
        assert(.changed) { _ = try journal.advance(post, to: .settled) }
        assert(.changed) { try journal.end(post) }
        try journal.end(settled)
        assert(.changed) { try journal.end(settled) }
    }

    // MARK: The disk

    func testDamagedAndNewerFilesAreCountedAndKept() async throws {
        let journal = journal()
        let good = action(.post), bad = action(.takeOut, clearing: ["x"]), newer = action(.takeOut, clearing: ["y"])
        for each in [good, bad, newer] { try journal.begin(each) }
        try Data("{".utf8).write(to: file(of: bad))
        var text = try String(contentsOf: file(of: newer), encoding: .utf8)
        text = text.replacingOccurrences(of: "\"version\":1", with: "\"version\":2")
        try Data(text.utf8).write(to: file(of: newer))
        XCTAssertEqual(try journal.contents(), .init(actions: [good], unreadable: 2))
        assert(.changed) { try journal.end(bad) }
        XCTAssertEqual(try String(contentsOf: file(of: newer), encoding: .utf8), text)
    }

    func testALockedOrFullDiskStopsBeforeSending() async throws {
        let locked = NSError(domain: NSCocoaErrorDomain, code: CocoaError.Code.fileReadNoPermission.rawValue)
        let full = NSError(domain: NSCocoaErrorDomain, code: CocoaError.Code.fileWriteOutOfSpace.rawValue)
        let post = action(.post)
        var disk = MyWritingDisk.live
        disk.write = { _, _ in throw full }
        assert(.disk(.diskFull)) { try journal(disk: disk).begin(post) }
        // The write reports a failure after the file was replaced.
        disk.write = { try MyWritingDisk.live.write($0, $1); throw full }
        assert(.disk(.diskFull)) { try journal(disk: disk).begin(post) }
        XCTAssertEqual(try journal().contents().actions, [], "Nothing was sent, so nothing is unfinished")
        try journal().begin(post)
        disk.read = { _ in throw locked }
        assert(.disk(.locked)) { _ = try journal(disk: disk).contents() }
        assert(.disk(.locked)) { try journal(disk: disk).begin(action(.takeOut, clearing: ["x"])) }
        XCTAssertEqual(try journal().contents().actions, [post])
    }

    // MARK: Waiting

    func testAnotherAccountNeverGetsAResultAndTheFirstFindsItsActionAgain() async throws {
        let first = journal()
        let post = action(.post)
        try first.begin(post)
        for fails in [false, true] {
            let open = journal()
            do {
                _ = try await open.waiting(for: post) {
                    await Task.yield()
                    open.close()
                    if fails { throw URLError(.timedOut) }
                    return "Anna's"
                }
                XCTFail("The result came through")
            } catch { XCTAssertEqual(error as? Trouble, .closed) }
            assert(.closed) { _ = try open.advance(post, to: .settled) }
            assert(.closed) { try open.end(post) }
            assert(.closed) { try open.begin(action(.takeOut, clearing: ["x"])) }
            assert(.closed) { _ = try open.contents() }
        }
        XCTAssertEqual(try journal("_ben").contents().actions, [])
        assert(.changed) { try journal("_ben").end(post) }
        XCTAssertEqual(try journal().contents().actions, [post])
    }

    func testAResultForAnActionThatMovedOnIsDropped() async throws {
        let journal = journal()
        let post = action(.post)
        try journal.begin(post)
        do {
            try await journal.waiting(for: post) { _ = try journal.advance(post, to: .settled) }
            XCTFail("An old result came through")
        } catch { XCTAssertEqual(error as? Trouble, .changed) }
        let value = try await journal.waiting(for: XCTUnwrap(journal.contents().actions.first)) { 7 }
        XCTAssertEqual(value, 7)
    }

    // MARK: Killed at every step

    private struct Killed: Error {}

    /// Posts and then recovers, killed once after step `kill`, against a
    /// server that treats the first request as `delivery` says. Whatever
    /// happens: one whole post or none, and never one after "it isn't there".
    func testAPostKilledAtAnyStepEndsWholeOrNotAtAll() async throws {
        for delivery in [FriendTestServer.Delivery.now, .answerLost, .held, .never] {
            for kill in 0...6 {
                try? FileManager.default.removeItem(at: root)
                let server = FriendTestServer(owner: starter, members: [anna])
                let name = FriendRecordName.writer(account: anna, zoneName: zone.zoneName)
                let open = FriendWriting.admitted()
                func writing(_ value: FriendWriting, _ tag: Int?, by account: String) -> FriendTestServer.Request {
                    .init(sender: account, saves: [.init(type: "Trip", name: name, tag: tag, fields: ["name": .string(value.stored)])])
                }
                server.send(writing(open, nil, by: starter))
                let tag = try XCTUnwrap(server.contents[name]?.tag)
                var step = 0, ticket: Int?, told: Bool?
                func survive() throws { defer { step += 1 }; if step == kill { throw Killed() } }

                func post() throws {
                    let photos = FriendPhotoID.newGroup([.taken("20261129T080000"), .taken("20261129T080001")], period: open.period)
                    let action = FriendAction(.post, in: zone, person: anna, period: open.period, records: photos.map(\.name),
                                              writer: .init(systemFields: Data(String(tag).utf8), writing: open))
                    try survive()
                    try journal().begin(action)
                    try survive()
                    var request = writing(open.after(.post, by: anna, writer: anna, starter: starter)!, tag, by: anna)
                    request.saves += photos.map { .init(type: "PreviewAsset", name: $0.name, tag: nil, fields: [:]) }
                    let sent = server.send(request, delivery)
                    ticket = sent.ticket
                    try survive()
                    if case .done = sent.answer { try journal().end(action); told = true }
                }
                func recover() throws {
                    for var action in try journal().contents().actions {
                        if action.phase == .unanswered {
                            // Only the journal is left after a kill.
                            let before = try XCTUnwrap(action.writer), was = try XCTUnwrap(before.writing)
                            let old = Int(String(decoding: before.systemFields, as: UTF8.self))
                            let answer = server.send(writing(was.after(.settle, by: anna, writer: anna, starter: starter)!, old, by: anna)).answer
                            XCTAssertNotEqual(answer, .unknown)
                            try survive()
                            action = try journal().advance(action, to: .settled)
                        }
                        try survive()
                        let there = action.records.filter { server.contents[$0] != nil }
                        XCTAssertTrue(there.isEmpty || there.count == action.records.count)
                        told = !there.isEmpty
                        try journal().end(action)
                        try survive()
                    }
                }
                do { try post() } catch is Killed {}
                do { try recover() } catch is Killed { try recover() }
                if let ticket { server.arrive(ticket) }
                let photos = server.contents.values.filter { $0.record.type == "PreviewAsset" }.count
                XCTAssertEqual(photos, told == true ? 2 : 0, "\(delivery) \(kill)")
                XCTAssertEqual(try journal().contents().actions, [], "\(delivery) \(kill)")
            }
        }
    }
}
