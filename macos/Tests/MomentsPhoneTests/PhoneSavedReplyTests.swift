import Foundation
import MomentsCore
import SwiftData
import UserNotifications
import XCTest
@testable import MomentsPhone

/// The quiet notice that a line written on a notification is saved (A5), and
/// "Not synced yet" under it (A6). Nothing reaches the notification center.
@MainActor
final class PhoneSavedReplyTests: XCTestCase {
    private var folder = URL(fileURLWithPath: "/")
    private var defaults: UserDefaults = .standard
    private var posted: [SavedReplyNotice] = []
    private var onTheWay = RepliesOnTheWay()
    private var withdrawn: [SyncRecordKey] = []

    @MainActor
    private struct NoUnsentNotices: UnsentReplyNotices {
        func post(_ carrying: NotificationReply?) async {}
        func withdraw(carrying id: String) {}
        func withdrawPlain() {}
        func carried() async -> [NotificationReply] { [] }
    }

    override func setUp() async throws {
        let name = "PhoneSavedReplyTests-\(UUID().uuidString)"
        folder = FileManager.default.temporaryDirectory.appending(path: name, directoryHint: .isDirectory)
        defaults = try XCTUnwrap(temporaryDefaults(name))
        onTheWay = RepliesOnTheWay(defaults: defaults)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// An app whose session is the demo library, or one that cannot open.
    private func makeApp(opens: Bool = true) async throws -> PhoneApp {
        let library = PhoneLibrary(folder: folder)
        let session: PhoneSession? = opens ? try PhoneSession.openInMemory(
            scenario: .threeChapters, dailyDefaults: defaults, dailyCirclesEnabled: { true }
        ) : nil
        session?.notificationReplies = NotificationReplyInbox(library: library)
        let launch = PhoneLaunch(library: .own, scenario: nil, link: nil, isUnitTestHost: true)
        let app = PhoneApp(launch: launch, replyLibrary: library, openSession: { _ in
            guard let session else { throw CocoaError(.fileReadNoPermission) }
            return session
        })
        app.replyNotices = NoUnsentNotices()
        app.savedReplies.notices = SavedReplyNotices(
            post: { [weak self] in self?.posted.append($0) },
            withdraw: { [weak self] in self?.withdrawn += $0 }
        )
        app.savedReplies.onTheWay = onTheWay
        await app.start()
        return app
    }

    private func answer(_ target: NotificationReplyTarget) -> PhoneNotificationDelegate.Answer {
        PhoneNotificationDelegate.Answer(text: "Yes", target: target, notification: "n")
    }

    private func kept() throws -> NotificationReply {
        try XCTUnwrap(NotificationReplyInbox(library: PhoneLibrary(folder: folder)).all().first)
    }

    func testTheNoticeIsQuietAndNamesTheRecipientButNotTheWords() {
        let notice = SavedReplyNotice(key: SyncRecordKey(.comment, "c"), recipient: "Lin").request
        XCTAssertEqual(notice.content.title, String(localized: "Your words are saved", table: "Recent"))
        XCTAssertTrue(notice.content.body.contains("Lin"))
        XCTAssertNil(notice.content.sound)
        XCTAssertEqual(notice.content.interruptionLevel, .passive)
        XCTAssertEqual(SavedReplyNotice(key: SyncRecordKey(.dailyReply, "d"), recipient: nil).request.content.body, "")
    }

    func testWordsThatAreNotOutYetAreAnnounced() async throws {
        let app = try await makeApp()
        await app.holdingOnToAnswer(answer(.memory(id: "demo-memory-D0017-partner")))
        let reply = try kept()
        XCTAssertNotEqual(reply.state, .waiting, "it is in the library")
        XCTAssertEqual(posted, [SavedReplyNotice(key: SyncRecordKey(.comment, reply.id), recipient: AuthorNames.label(isOwn: false))])
        XCTAssertEqual(RepliesOnTheWay(defaults: defaults).commentIDs, [reply.id], "the mark outlives this launch")
    }

    func testADailyAnswerNamesTheSmallGroup() async throws {
        let app = try await makeApp()
        let context = try XCTUnwrap(app.session).container.mainContext
        let momentID = DemoSeeder.demoOwnDailyMomentID
        let moment = try XCTUnwrap(SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == momentID }, in: context))
        context.insert(DailyCircle(id: "group", zoneName: "moments-circle-group", name: "Sunday Hikers"))
        moment.circleID = "group"
        try context.save()
        XCTAssertEqual(app.session?.recipient(of: .dailyMoment(id: momentID)), "Sunday Hikers")
        XCTAssertNil(app.session?.recipient(of: .dailyMoment(id: "unknown")))
    }

    func testWordsWaitingForALibraryThatCannotOpenAreAnnounced() async throws {
        let app = try await makeApp(opens: false)
        await app.holdingOnToAnswer(answer(.dailyMoment(id: DemoSeeder.demoOwnDailyMomentID)))
        XCTAssertEqual(posted, [SavedReplyNotice(key: SyncRecordKey(.dailyReply, try kept().id), recipient: nil)])
    }

    func testWordsThatWillNotGoOutAreNotAnnounced() async throws {
        let app = try await makeApp()
        await app.holdingOnToAnswer(answer(.memory(id: "gone")))
        XCTAssertEqual(try kept().state, .undeliverable(.targetGone))
        XCTAssertEqual(posted, [])
    }

    func testANoticeStaysUntilItsWordsAreOutOrDeleted() async throws {
        let app = try await makeApp()
        await app.holdingOnToAnswer(answer(.memory(id: "demo-memory-D0017-partner")))
        let reply = try kept()
        await app.followUpReplies()
        XCTAssertEqual(withdrawn, [], "saved, not sent")

        let context = try XCTUnwrap(app.session).container.mainContext
        let id = reply.id
        context.delete(try XCTUnwrap(SyncModelCoding.find(Comment.self, #Predicate { $0.id == id }, in: context)))
        try context.save()
        await app.followUpReplies()
        XCTAssertEqual(withdrawn, [reply.recordKey])
        XCTAssertEqual(onTheWay.keys, [])

        // The system handing the same answer over again brings nothing back.
        posted = []
        await app.tellSaved(answer(.memory(id: "demo-memory-D0017-partner")))
        XCTAssertEqual(posted, [])
    }

    /// The other person takes the memory away while the answer waits for a
    /// network: the comment stays here, but can never go out.
    func testANoticeLeavesWhenTheMemoryIsTakenAway() async throws {
        let app = try await makeApp()
        let memoryID = "demo-memory-D0017-partner"
        await app.holdingOnToAnswer(answer(.memory(id: memoryID)))
        let reply = try kept()
        XCTAssertEqual(posted.count, 1)

        let context = try XCTUnwrap(app.session).container.mainContext
        context.delete(try XCTUnwrap(SyncModelCoding.find(Memory.self, #Predicate { $0.id == memoryID }, in: context)))
        try context.save()
        let id = reply.id
        XCTAssertNotNil(try SyncModelCoding.find(Comment.self, #Predicate { $0.id == id }, in: context))
        await app.followUpReplies()
        XCTAssertEqual(withdrawn, [reply.recordKey])
        XCTAssertEqual(onTheWay.keys, [])
    }

    func testOnlyUnsentCommentsAreMarked() {
        let status = PhoneStatus(fixed: SyncStatusFacts(account: .signedIn), unsentCommentIDs: ["a"])
        XCTAssertEqual(status.unsentCommentIDs, ["a"])
        XCTAssertEqual(PhoneStatus(fixed: SyncStatusFacts(account: .signedIn)).unsentCommentIDs, [])
    }
}
