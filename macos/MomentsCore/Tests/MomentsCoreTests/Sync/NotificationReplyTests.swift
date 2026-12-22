import Foundation
import XCTest
@testable import MomentsCore

final class NotificationReplyTests: XCTestCase {
    private var folder: URL!
    private var inbox: NotificationReplyInbox { NotificationReplyInbox(folder: folder) }
    private let start = Date(timeIntervalSince1970: 1_000_000)
    private let memory = NotificationReplyTarget.memory(id: "mem-1")

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotificationReplyTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func target(_ arrival: SyncArrival) -> NotificationReplyTarget? {
        NotificationReplyTarget(notice: .single(arrival))
    }

    // MARK: What can be answered

    func testOffByDefault() throws {
        let name = "NotificationReplyTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertFalse(NotificationReplyFlag.isEnabled(in: defaults))
        defaults.set(true, forKey: NotificationReplyFlag.defaultsKey)
        XCTAssertTrue(NotificationReplyFlag.isEnabled(in: defaults))
    }

    func testTheLaunchArgumentStaysForLaunchesWithoutOne() throws {
        let name = "NotificationReplyTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        NotificationReplyFlag.rememberLaunchArgument([NotificationReplyFlag.defaultsKey: "YES"], in: defaults)
        NotificationReplyFlag.rememberLaunchArgument([:], in: defaults)
        XCTAssertTrue(NotificationReplyFlag.isEnabled(in: defaults))
        NotificationReplyFlag.rememberLaunchArgument([NotificationReplyFlag.defaultsKey: "NO"], in: defaults)
        XCTAssertFalse(NotificationReplyFlag.isEnabled(in: defaults))
    }

    func testWordsGoUnderWhatTheNotificationIsAbout() {
        XCTAssertEqual(target(SyncArrival(kind: .memory, recordID: "m", memoryID: "m", text: "Hi")), .memory(id: "m"))
        XCTAssertEqual(
            target(SyncArrival(kind: .comment, recordID: "c", memoryID: "m", text: "Hi")),
            .comment(id: "c", memoryID: "m")
        )
        XCTAssertEqual(
            target(SyncArrival(kind: .reply, recordID: "r", memoryID: "m", text: "Hi")),
            .comment(id: "r", memoryID: "m")
        )
        XCTAssertEqual(
            target(SyncArrival(kind: .dailyMoment, recordID: "d", memoryID: nil, text: "", dailyMomentID: "d")),
            .dailyMoment(id: "d")
        )
        XCTAssertEqual(
            target(SyncArrival(
                kind: .dailyReply, recordID: "x", memoryID: nil, text: "Hi", dailyMomentID: "d", circleName: "Friends"
            )),
            .dailyMoment(id: "d")
        )
    }

    func testSealedVoiceAndSummariesCannotBeAnswered() {
        XCTAssertNil(target(SyncArrival(kind: .memory, recordID: "m", memoryID: "m", text: "Secret", isSealed: true)))
        XCTAssertNil(target(SyncArrival(
            kind: .dailyMoment, recordID: "d", memoryID: nil, text: "Secret", isSealed: true, dailyMomentID: "d"
        )))
        XCTAssertNil(target(SyncArrival(kind: .voiceMemory, recordID: "v", memoryID: "m", text: "Hi")))
        XCTAssertNil(NotificationReplyTarget(notice: .summary(count: 4)))
        XCTAssertNil(NotificationReplyTarget(notice: .dailySummary(count: 4)))
        // Nothing to write under.
        XCTAssertNil(target(SyncArrival(kind: .reply, recordID: "r", memoryID: nil, text: "Hi")))
        XCTAssertNil(target(SyncArrival(kind: .dailyReply, recordID: "x", memoryID: nil, text: "Hi")))
    }

    func testTheNotificationCarriesItsTarget() {
        for target: NotificationReplyTarget in [memory, .comment(id: "c", memoryID: "m"), .dailyMoment(id: "d")] {
            XCTAssertEqual(NotificationReplyTarget(notification: target.userInfo), target)
        }
        // One that can only be opened, and damaged ones.
        XCTAssertNil(NotificationReplyTarget(notification: [PageLink.notificationMemoryKey: "m"]))
        XCTAssertNil(NotificationReplyTarget(notification: [NotificationReplyTarget.commentKey: "c"]))
        XCTAssertNil(NotificationReplyTarget(notification: [
            NotificationReplyTarget.memoryKey: "m", NotificationReplyTarget.commentKey: "",
        ]))
        XCTAssertNil(NotificationReplyTarget(notification: [NotificationReplyTarget.dailyMomentKey: "../d"]))
    }

    // MARK: Keeping the words

    func testBlankWordsAreNotKept() throws {
        XCTAssertNil(try inbox.keep(" \n ", for: memory, notification: "n", library: "a"))
        XCTAssertEqual(inbox.all(), [])
    }

    func testWordsOutliveARestartAndAreWrittenOnceInOrder() throws {
        try inbox.keep("Second", for: memory, notification: "n2", library: "a", now: start + 5)
        try inbox.keep("  First ", for: memory, notification: "n1", library: "a", now: start)

        // A new value reads what the stopped app left on disk.
        var written: [String] = []
        let changed = inbox.replay(library: "a", now: start + 10) { reply in
            written.append(reply.text)
            return .filed
        }
        XCTAssertEqual(written, ["First", "Second"])
        XCTAssertEqual(changed.map(\.state), [.filed(at: start + 10), .filed(at: start + 10)])
        XCTAssertEqual(inbox.all().map(\.text), ["", ""], "The words are in the library now, not here")

        inbox.replay(library: "a", now: start + 20) { _ in
            XCTFail("Filed replies are not handed over again")
            return .filed
        }
        inbox.replay(library: "a", now: start + 10 + NotificationReplyInbox.rememberFiled + 1) { _ in .filed }
        XCTAssertEqual(inbox.all(), [])
    }

    func testStoppedBetweenTheLibraryAndTheFileKeepsTheSameID() throws {
        let kept = try XCTUnwrap(inbox.keep("Hello", for: memory, notification: "n", library: "a", now: start))
        let file = folder.appendingPathComponent(kept.id + ".json")
        let before = try Data(contentsOf: file)
        var rows: Set<String> = []
        inbox.replay(library: "a", now: start) { rows.insert($0.id); return .filed }
        // The app was stopped before the file said so.
        try before.write(to: file)
        inbox.replay(library: "a", now: start) { rows.insert($0.id); return .filed }
        XCTAssertEqual(rows, [kept.id])
    }

    func testTheSameAnswerHandedOverTwiceIsOne() throws {
        let first = try XCTUnwrap(inbox.keep("Yes", for: memory, notification: "n", library: "a", now: start))
        XCTAssertEqual(try inbox.keep("Yes ", for: memory, notification: "n", library: "a", now: start)?.id, first.id)
        inbox.replay(library: "a", now: start) { _ in .filed }
        // Also once it is in the library.
        XCTAssertEqual(try inbox.keep("Yes", for: memory, notification: "n", library: "a", now: start + 1)?.id, first.id)
        XCTAssertEqual(inbox.all().count, 1)
        // Other words, or the same words for another notification, are not.
        try inbox.keep("Yes!", for: memory, notification: "n", library: "a", now: start + 2)
        try inbox.keep("Yes", for: memory, notification: "n-later", library: "a", now: start + 3)
        XCTAssertEqual(inbox.all().count, 3)
    }

    func testTwoDevicesAnsweringWriteTwoComments() throws {
        let other = NotificationReplyInbox(folder: folder.appendingPathComponent("other", isDirectory: true))
        let here = try inbox.keep("Yes", for: memory, notification: "n", library: "a", now: start)
        let there = try other.keep("Yes", for: memory, notification: "n", library: "a", now: start)
        XCTAssertNotEqual(here?.id, there?.id)
    }

    // MARK: When it cannot be written

    func testAGoneTargetKeepsTheWordsUntilTheyAreLetGo() throws {
        let kept = try XCTUnwrap(inbox.keep("Lovely", for: memory, notification: "n", library: "a", now: start))
        let changed = inbox.replay(library: "a") { _ in .targetGone }
        XCTAssertEqual(changed.map(\.state), [.undeliverable(.targetGone)])
        inbox.replay(library: "a") { _ in
            XCTFail("Never written elsewhere later")
            return .filed
        }
        XCTAssertEqual(inbox.all().map(\.text), ["Lovely"])
        inbox.discard(id: kept.id)
        XCTAssertEqual(inbox.all(), [])
    }

    func testRefusedSavesAreTriedAgainLaterThenTold() throws {
        try inbox.keep("Lovely", for: memory, notification: "n", library: "a", now: start)
        // Opening the app goes through it several times: one refusal.
        for second in 0..<5 {
            XCTAssertEqual(inbox.replay(library: "a", now: start.addingTimeInterval(Double(second))) { _ in .notSaved }, [])
        }
        XCTAssertEqual(inbox.all().map(\.state), [.waiting])
        let later = start.addingTimeInterval(3600)
        XCTAssertEqual(inbox.replay(library: "a", now: later) { _ in .notSaved }.map(\.state), [.undeliverable(.notSaved)])
        XCTAssertEqual(inbox.all().map(\.text), ["Lovely"])
    }

    func testARefusedReplyStillGoesInWhenTheNextTrySucceeds() throws {
        try inbox.keep("Lovely", for: memory, notification: "n", library: "a", now: start)
        inbox.replay(library: "a", now: start) { _ in .notSaved }
        XCTAssertEqual(inbox.replay(library: "a", now: start.addingTimeInterval(1)) { _ in .filed }.map(\.text), [""])
    }

    func testUnsentWordsAreShownToTheirOwnPersonOnly() throws {
        for (words, library) in [("Mine", "a"), ("Theirs", "b"), ("Before anyone", nil)] as [(String, String?)] {
            let reply = try XCTUnwrap(inbox.keep(words, for: memory, notification: words, library: library, now: start))
            XCTAssertTrue(inbox.giveUp(reply, .targetGone).isOnDisk)
        }
        // Words from before there was an account go to the first one.
        inbox.replay(library: "a") { _ in
            XCTFail("Given up already")
            return .filed
        }
        XCTAssertEqual(Set(inbox.unsent(library: "a").map(\.text)), ["Mine", "Before anyone"])
        XCTAssertEqual(inbox.unsent(library: "b").map(\.text), ["Theirs"])
        XCTAssertEqual(inbox.unsent(library: nil), [])
    }

    func testADiskThatRefusesLeavesTheWordsInHand() throws {
        // A file where the folder should be: nothing can be written.
        try Data().write(to: folder)
        XCTAssertThrowsError(try inbox.keep("Lovely", for: memory, notification: "n", library: "a"))
        let reply = try XCTUnwrap(NotificationReplyInbox.reply("  Lovely ", for: memory, notification: "n", library: "a"))
        let given = inbox.giveUp(reply, .notSaved)
        XCTAssertFalse(given.isOnDisk)
        XCTAssertEqual(given.reply.text, "Lovely")
        XCTAssertEqual(given.reply.state, .undeliverable(.notSaved))
        XCTAssertNil(NotificationReplyInbox.reply("  ", for: memory, notification: "n", library: "a"))
    }

    func testALibraryStillFillingNeverGivesUp() throws {
        try inbox.keep("Lovely", for: memory, notification: "n", library: "a", now: start)
        for _ in 0..<10 { XCTAssertEqual(inbox.replay(library: "a") { _ in .notYet }, []) }
        XCTAssertEqual(inbox.replay(library: "a") { _ in .filed }.count, 1)
    }

    func testAnotherPersonsLibraryNeverGetsTheWords() throws {
        try inbox.keep("For A", for: memory, notification: "n", library: "a", now: start)
        for other in ["b", nil] {
            inbox.replay(library: other) { _ in
                XCTFail("Written into another library")
                return .filed
            }
        }
        XCTAssertEqual(inbox.replay(library: "a") { _ in .filed }.count, 1)
    }

    func testWordsWithoutAMarkStayWithTheFirstLibraryThatHasOne() throws {
        try inbox.keep("For A", for: memory, notification: "n", library: nil, now: start)
        inbox.replay(library: "a") { _ in .notYet }
        inbox.replay(library: "b") { _ in
            XCTFail("Written into another library")
            return .filed
        }
        // Handed over again by the system once the mark is known.
        try inbox.keep("For A", for: memory, notification: "n", library: "a", now: start)
        XCTAssertEqual(inbox.all().map(\.library), ["a"])
        XCTAssertEqual(inbox.replay(library: "a") { _ in .filed }.map(\.text), [""])
    }

    func testADamagedFileStaysAndDoesNotStopTheOthers() throws {
        try inbox.keep("Fine", for: memory, notification: "n", library: "a", now: start)
        let damaged = folder.appendingPathComponent("damaged.json")
        try Data("{".utf8).write(to: damaged)
        XCTAssertEqual(inbox.replay(library: "a") { _ in .filed }.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: damaged.path))
    }

    func testWordsTheDiskRefusesAreNotReportedAsKept() throws {
        try FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: folder)   // A file where the folder should be.
        XCTAssertThrowsError(try inbox.keep("Lost?", for: memory, notification: "n", library: "a"))
    }
}
