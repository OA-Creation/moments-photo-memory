import Foundation
import XCTest
@testable import MomentsCore

/// Words from a notification are always in the small file, the library or a
/// notice, and only their own person sees them. A file where the folder
/// should be stands for a disk that takes nothing.
@MainActor
final class UnsentRepliesTests: XCTestCase {
    /// The notification center: what it shows, and what it was asked.
    @MainActor
    private final class Center: UnsentReplyNotices {
        var shown: [String: NotificationReply] = [:]
        var plain = false
        var posts: [NotificationReply?] = []
        var refuses = false
        var whilePosting: (() -> Void)?

        func post(_ carrying: NotificationReply?) async {
            posts.append(carrying)
            whilePosting?()
            guard !refuses else { return }
            if let carrying { shown[carrying.id] = carrying } else { plain = true }
        }
        func withdraw(carrying id: String) { shown[id] = nil }
        func withdrawPlain() { plain = false }
        func carried() async -> [NotificationReply] { Array(shown.values) }
    }

    private var folder = URL(fileURLWithPath: "/")
    private var center = Center()
    private var owner: String? = "a"
    private var signedIn = "a"
    private var outcome = NotificationReplyInbox.Outcome.targetGone
    private var filed: [String] = []
    private let start = Date(timeIntervalSince1970: 1_000_000)
    private var inbox: NotificationReplyInbox { NotificationReplyInbox(folder: folder) }

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("UnsentRepliesTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func fillDisk() throws { try Data().write(to: folder) }
    private func freeDisk() throws { try FileManager.default.removeItem(at: folder) }

    /// A launch of the app: nothing but the disk and the notices is left of the last one.
    private func launch() -> UnsentReplies {
        UnsentReplies(
            notices: center, inbox: { [unowned self] in inbox },
            library: { [unowned self] in owner }, mayShow: { [unowned self] in owner == nil || owner == signedIn }
        )
    }

    private func pass(_ replies: UnsentReplies, at now: Date? = nil, whileWaiting: () -> Void = {}) async {
        await replies.pass(now: { now ?? self.start }, waitUntilReady: { whileWaiting() }, file: { reply in
            if self.outcome == .filed { self.filed.append(reply.text) }
            return self.outcome
        })
    }

    private func words(_ text: String, library: String? = "a", after seconds: Double = 0) throws -> NotificationReply {
        try XCTUnwrap(NotificationReplyInbox.reply(
            text, for: .memory(id: "m"), notification: text, library: library, now: start + seconds
        ))
    }

    /// Everything that would still be there if the app were stopped now.
    private var outliving: Set<String> { Set(inbox.all().map(\.text) + center.shown.values.map(\.text)) }

    // MARK: Never lost

    func testWordsTheDiskRefusesAreInANoticeFromTheStartAndUntilLetGo() async throws {
        try fillDisk()
        let reply = try words("Lovely")
        await UnsentReplies.putAway(reply, in: inbox, notices: center)
        XCTAssertEqual(outliving, ["Lovely"], "stopped before the library opened")

        let replies = launch()
        await pass(replies)
        XCTAssertEqual(replies.shown?.text, "Lovely")
        XCTAssertEqual(replies.shown?.state, .undeliverable(.targetGone), "the true reason")
        XCTAssertEqual(outliving, ["Lovely"], "stopped while the sheet is open")
        replies.close()
        XCTAssertEqual(outliving, ["Lovely"])

        // The next launch shows it again; going through it once more says nothing new.
        let next = launch()
        let posts = center.posts.count
        await pass(next)
        await pass(next)
        XCTAssertEqual(center.posts.count, posts)
        next.letGo(try XCTUnwrap(next.shown))
        XCTAssertEqual(outliving, [])
        await pass(next)
        XCTAssertNil(next.shown)
    }

    func testATappedNoticeIsPutBackBeforeAnythingElse() async throws {
        try fillDisk()
        let reply = try words("Lovely")
        // The system took the tapped notice away, and the library never opens.
        await UnsentReplies.putAway(reply, in: inbox, notices: center)
        XCTAssertEqual(outliving, ["Lovely"])
        try freeDisk()
        await UnsentReplies.putAway(reply, in: inbox, notices: center)
        XCTAssertEqual(inbox.all(), [reply])
        XCTAssertEqual(center.shown, [:], "one place is enough")
    }

    func testASecondNoticeTappedWhileTheFirstIsOnShowLosesNeither() async throws {
        try fillDisk()
        let first = try words("First"), second = try words("Second", after: 1)
        for reply in [first, second] { await UnsentReplies.putAway(reply, in: inbox, notices: center) }
        let replies = launch()
        await pass(replies)
        XCTAssertEqual(replies.shown?.text, "First")
        replies.show(second.id)
        XCTAssertEqual(replies.shown?.text, "Second")
        XCTAssertEqual(outliving, ["First", "Second"])
        replies.letGo(try XCTUnwrap(replies.shown))
        replies.offer()
        XCTAssertEqual(replies.shown?.text, "First")
    }

    func testWordsMoveToTheDiskOnceItHasRoomAndThePlainNoticeTakesOver() async throws {
        try fillDisk()
        await UnsentReplies.putAway(try words("Lovely"), in: inbox, notices: center)
        await pass(launch())
        try freeDisk()
        let next = launch()
        await pass(next)
        XCTAssertEqual(inbox.all().map(\.text), ["Lovely"])
        XCTAssertEqual(center.shown, [:])
        XCTAssertTrue(center.plain)
        next.letGo(try XCTUnwrap(next.shown))
        XCTAssertFalse(center.plain)
        XCTAssertEqual(inbox.all(), [])
    }

    func testAWaitingReplyWithRoomAgainWaitsOnTheDiskInsteadOfBeingGivenUp() async throws {
        try fillDisk()
        await UnsentReplies.putAway(try words("Lovely"), in: inbox, notices: center)
        try freeDisk()
        outcome = .notYet
        let replies = launch()
        await pass(replies)
        XCTAssertNil(replies.shown)
        XCTAssertEqual(inbox.all().map(\.state), [.waiting])
        outcome = .filed
        await pass(replies)
        XCTAssertEqual(filed, ["Lovely"])
    }

    func testWordsTheDiskRefusesGoStraightIntoTheLibraryOnce() async throws {
        try fillDisk()
        await UnsentReplies.putAway(try words("Lovely"), in: inbox, notices: center)
        outcome = .filed
        let replies = launch()
        await pass(replies)
        await pass(replies)
        XCTAssertEqual(filed, ["Lovely"])
        XCTAssertNil(replies.shown)
        XCTAssertEqual(center.shown, [:])
        XCTAssertEqual(center.posts.count, 1)
    }

    func testARefusedNoticeLeavesTheWordsForTheNextPass() async throws {
        try fillDisk()
        center.refuses = true
        let reply = try words("Lovely")
        let replies = launch()
        await UnsentReplies.putAway(reply, in: inbox, notices: center)
        replies.hold(reply)
        await pass(replies)
        XCTAssertEqual(replies.shown?.text, "Lovely")
        replies.close()
        replies.cameBackLater()
        try freeDisk()
        await pass(replies)
        XCTAssertEqual(outliving, ["Lovely"])
        XCTAssertEqual(replies.shown?.text, "Lovely")
    }

    func testLetGoWhileItsNoticeIsOnTheWayLeavesNoNotice() async throws {
        try fillDisk()
        let replies = launch()
        replies.hold(try words("Lovely"))
        center.whilePosting = { [unowned replies] in
            if let shown = replies.shown { replies.letGo(shown) }
        }
        await pass(replies)
        XCTAssertEqual(outliving, [])
        XCTAssertNil(replies.shown)
    }

    // MARK: A disk that keeps the old state

    /// Files can be read and deleted, but nothing new is written.
    private func withoutRoom(_ body: () async -> Void) async {
        signal(SIGXFSZ, SIG_IGN)
        #if canImport(Glibc)
        let resource = __rlimit_resource_t(RLIMIT_FSIZE.rawValue)
        #else
        let resource = RLIMIT_FSIZE
        #endif
        var old = rlimit()
        getrlimit(resource, &old)
        var none = rlimit(rlim_cur: 0, rlim_max: old.rlim_max)
        setrlimit(resource, &none)
        await body()
        setrlimit(resource, &old)
    }

    func testAFullDiskTellsOnceAndASheetClosesWhenTheWordsAreSentAfterAll() async throws {
        try inbox.keep("Lovely", for: .memory(id: "m"), notification: "n", library: "a", now: start)
        let replies = launch()
        outcome = .notSaved
        await withoutRoom {
            await pass(replies)
            await pass(replies, at: start + 3600)
        }
        XCTAssertEqual(inbox.all().map(\.state), [.waiting])
        XCTAssertEqual(center.posts, [nil], "told once")
        XCTAssertEqual(replies.shown?.text, "Lovely")

        outcome = .filed
        await pass(replies, at: start + 7200)
        XCTAssertEqual(filed, ["Lovely"])
        XCTAssertNil(replies.shown, "copied now, it would arrive twice")
        XCTAssertFalse(center.plain)
    }

    // MARK: Only for their own person

    func testAnotherAccountSeesNothingAndDeletesNothing() async throws {
        for text in ["One", "Two"] { XCTAssertTrue(inbox.restore(try words(text))) }
        let replies = launch()
        await pass(replies)
        let shown = try XCTUnwrap(replies.shown)

        signedIn = "b"
        XCTAssertNil(replies.shown, "the open sheet goes")
        replies.letGo(shown)
        replies.offer()
        replies.show(shown.id)
        await pass(replies)
        XCTAssertNil(replies.shown)
        XCTAssertEqual(outliving, ["One", "Two"])

        signedIn = "a"
        XCTAssertNotNil(replies.shown)
    }

    func testAccountSwitchedWhileWaitingForAnAnswerFilesNothing() async throws {
        try inbox.keep("Lovely", for: .memory(id: "m"), notification: "n", library: "a", now: start)
        outcome = .filed
        await pass(launch(), whileWaiting: { self.signedIn = "b" })
        XCTAssertEqual(filed, [])
        XCTAssertEqual(inbox.all().map(\.text), ["Lovely"])
    }

    func testCarriedWordsNeverReachAnotherPersonsLibrary() async throws {
        try fillDisk()
        await UnsentReplies.putAway(try words("For A"), in: inbox, notices: center)
        (owner, signedIn, outcome) = ("b", "b", .filed)
        let replies = launch()
        await pass(replies)
        try freeDisk()
        await pass(replies)
        XCTAssertEqual(filed, [])
        XCTAssertNil(replies.shown)
        XCTAssertEqual(inbox.all().map(\.library), ["a"], "kept for them")
        XCTAssertFalse(center.plain)
    }

    func testCarriedWordsWithoutAMarkStayWithTheFirstLibraryThatHasOne() async throws {
        try fillDisk()
        await UnsentReplies.putAway(try words("For A", library: nil), in: inbox, notices: center)
        await pass(launch())
        XCTAssertEqual(center.shown.values.map(\.library), ["a"])
        (owner, signedIn) = ("b", "b")
        let other = launch()
        await pass(other)
        XCTAssertNil(other.shown)
        XCTAssertEqual(outliving, ["For A"])
    }

    // MARK: Which one is on show

    func testClosedItComesBackOnTheNextVisitOrWhenTheNoticeIsTapped() async throws {
        XCTAssertTrue(inbox.restore(try words("One")))
        let replies = launch()
        await pass(replies)
        replies.close()
        await pass(replies)
        XCTAssertNil(replies.shown)
        replies.show(nil)
        XCTAssertEqual(replies.shown?.text, "One")
        replies.close()
        replies.cameBackLater()
        await pass(replies)
        XCTAssertEqual(replies.shown?.text, "One")
    }
}
