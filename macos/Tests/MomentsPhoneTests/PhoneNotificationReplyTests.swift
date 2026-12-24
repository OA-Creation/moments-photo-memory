import Foundation
import MomentsCore
import SwiftData
import UserNotifications
import XCTest
@testable import MomentsPhone

/// A line written on a notification: what the system is told, what it hands
/// back, and how the words reach the library once and only once. Temporary
/// folders and defaults; nothing reaches iCloud or the notification center.
@MainActor
final class PhoneNotificationReplyTests: XCTestCase {
    private var folder = URL(fileURLWithPath: "/")
    private var defaults: UserDefaults = .standard
    /// Every notice that words were not sent, with those it carried.
    private var told: [NotificationReply?] { center.posts }
    private var center = Center()
    private let writtenAt = Date(timeIntervalSince1970: 1_790_000_000)

    @MainActor
    private final class Center: UnsentReplyNotices {
        var posts: [NotificationReply?] = []
        var shown: [String: NotificationReply] = [:]
        func post(_ carrying: NotificationReply?) async {
            posts.append(carrying)
            if let carrying { shown[carrying.id] = carrying }
        }
        func withdraw(carrying id: String) { shown[id] = nil }
        func withdrawPlain() {}
        func carried() async -> [NotificationReply] { Array(shown.values) }
    }

    override func setUp() async throws {
        let name = "PhoneNotificationReplyTests-\(UUID().uuidString)"
        folder = FileManager.default.temporaryDirectory.appending(path: name, directoryHint: .isDirectory)
        defaults = try XCTUnwrap(temporaryDefaults(name))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: What the system is told

    func testCategoriesFromSeveralPlacesAreAllRegistered() throws {
        var last: Set<UNNotificationCategory> = []
        let other = UNNotificationCategory(identifier: "test.other", actions: [], intentIdentifiers: [])
        NotificationCategories.add(NotificationCategories.partnerCategories()) { last = $0 }
        NotificationCategories.add([other]) { last = $0 }
        XCTAssertTrue(last.map(\.identifier).contains("moments.reply"))
        XCTAssertTrue(last.map(\.identifier).contains("test.other"))

        let reply = try XCTUnwrap(last.first { $0.identifier == NotificationCategories.reply })
        let action = try XCTUnwrap(reply.actions.first as? UNTextInputNotificationAction)
        XCTAssertEqual(reply.actions.count, 1)
        XCTAssertEqual(action.options, [.authenticationRequired], "unlocking comes first, and no page opens")
        let words = try XCTUnwrap(last.first { $0.identifier == NotificationCategories.words })
        XCTAssertTrue(words.actions.isEmpty)
        for category in [reply, words] {
            XCTAssertFalse(category.hiddenPreviewsBodyPlaceholder.isEmpty)
            XCTAssertFalse(category.options.contains(.hiddenPreviewsShowTitle), "the title has a name in it")
        }
    }

    func testOnlyWhatCanBeAnsweredGetsTheButton() {
        let open = SyncArrival(kind: .memory, recordID: "m", memoryID: "m", text: "Hi")
        let sealed = SyncArrival(kind: .memory, recordID: "m", memoryID: "m", text: "Hi", isSealed: true)
        func category(_ notice: SyncArrivalNotices.Notice, enabled: Bool = true) -> UNMutableNotificationContent {
            let note = UNMutableNotificationContent()
            note.userInfo = [PageLink.notificationMemoryKey: "m"]
            NotificationCategories.apply(to: note, for: notice, repliesEnabled: enabled)
            return note
        }
        XCTAssertEqual(category(.single(open)).categoryIdentifier, "moments.reply")
        XCTAssertEqual(NotificationReplyTarget(notification: category(.single(open)).userInfo), .memory(id: "m"))
        XCTAssertEqual(PageLink(notification: category(.single(open)).userInfo), .memory("m"), "a tap still opens the photo")
        XCTAssertEqual(category(.single(sealed)).categoryIdentifier, "moments.words")
        XCTAssertNil(NotificationReplyTarget(notification: category(.single(sealed)).userInfo))
        XCTAssertEqual(category(.summary(count: 5)).categoryIdentifier, "moments.words")
        XCTAssertEqual(category(.single(open), enabled: false).categoryIdentifier, "", "off: as before")
    }

    func testATapOpensAndAnAnswerDoesNot() {
        let target = NotificationReplyTarget.memory(id: "m")
        var info: [AnyHashable: Any] = [PageLink.notificationMemoryKey: "m"]
        for (key, value) in target.userInfo { info[key] = value }
        XCTAssertEqual(
            PhoneNotificationDelegate.reading(action: UNNotificationDefaultActionIdentifier, text: nil, userInfo: info, notification: "n"),
            .open(.memory("m"))
        )
        XCTAssertEqual(
            PhoneNotificationDelegate.reading(action: "moments.reply.write", text: "Yes", userInfo: info, notification: "n"),
            .answer(.init(text: "Yes", target: target, notification: "n"))
        )
        XCTAssertNil(PhoneNotificationDelegate.reading(action: "moments.reply.write", text: "Yes", userInfo: [:], notification: "n"))
    }

    // MARK: Into the library

    /// The three demo chapters in memory, with an inbox beside them.
    private func makeSession(saved: @escaping (Set<SyncRecordKey>) -> Void = { _ in }) throws -> PhoneSession {
        let session = try PhoneSession.openInMemory(
            scenario: .threeChapters, onLocalSave: { keys, _ in saved(keys) },
            dailyDefaults: defaults, dailyCirclesEnabled: { true }
        )
        session.notificationReplies = NotificationReplyInbox(folder: folder)
        session.unsentReplies.notices = center
        return session
    }

    private func keep(_ text: String, _ target: NotificationReplyTarget, in session: PhoneSession, notification: String = "n") throws -> NotificationReply {
        try XCTUnwrap(session.notificationReplies?.keep(text, for: target, notification: notification, library: nil, now: writtenAt))
    }

    private let memoryID = "demo-memory-D0031-me"

    func testAnAnswerToACommentIsAReplyAndLeavesTheDraftAlone() async throws {
        var saved: Set<SyncRecordKey> = []
        let session = try makeSession { saved.formUnion($0) }
        let partners = try XCTUnwrap(session.actions.comments(for: memoryID).first)
        session.actions.setCommentDraft("Half a thought", for: memoryID, parentCommentID: partners.id)
        let kept = try keep("Next time", .comment(id: partners.id, memoryID: memoryID), in: session)

        await session.fileNotificationReplies()
        await session.fileNotificationReplies()

        let thread = try XCTUnwrap(session.actions.commentThreads(for: memoryID).first { $0.root.id == partners.id })
        XCTAssertEqual(thread.replies.map(\.id), [kept.id])
        XCTAssertEqual(thread.replies.map(\.text), ["Next time"])
        XCTAssertEqual(thread.replies.map(\.createdAt), [writtenAt])
        XCTAssertEqual(saved, [SyncRecordKey(.comment, kept.id)])
        XCTAssertEqual(session.actions.commentDraft(for: memoryID, parentCommentID: partners.id), "Half a thought")
    }

    func testAnAnswerToAMemoryIsAComment() async throws {
        let session = try makeSession()
        let kept = try keep("Lovely", .memory(id: memoryID), in: session)
        await session.fileNotificationReplies()
        let comment = try XCTUnwrap(session.actions.comments(for: memoryID).first { $0.id == kept.id })
        XCTAssertNil(comment.parentCommentID)
    }

    func testWordsWaitWhileTheMemoryIsSealedAndGoInOnceBothHaveWritten() async throws {
        let session = try makeSession()
        let context = session.container.mainContext
        let photo = MediaItem(id: "sealed-photo", captureDate: writtenAt)
        context.insert(photo)
        context.insert(Memory(
            id: "sealed", text: "Hidden", author: .partner, authorAccountID: DemoSeeder.demoPartnerAccountID,
            mediaItem: photo, sealedUntilBothWritten: true
        ))
        try context.save()
        let kept = try keep("Lovely", .memory(id: "sealed"), in: session)
        await session.fileNotificationReplies()
        XCTAssertEqual(session.actions.comments(for: "sealed"), [])
        XCTAssertEqual(session.notificationReplies?.all().map(\.state), [.waiting])

        context.insert(Memory(id: "mine", text: "Mine", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: photo))
        try context.save()
        await session.fileNotificationReplies()
        XCTAssertEqual(session.actions.comments(for: "sealed").map(\.id), [kept.id])
    }

    func testStoppedAfterTheLibrarySavedWritesNoSecondRow() async throws {
        let session = try makeSession()
        let kept = try keep("Lovely", .memory(id: memoryID), in: session)
        // The library has it, the file still says it is waiting.
        XCTAssertEqual(session.file(kept), .filed)
        await session.fileNotificationReplies()
        XCTAssertEqual(session.actions.comments(for: memoryID).filter { $0.id == kept.id }.count, 1)
    }

    func testAGoneMemoryCommentOrPhotoKeepsTheWords() async throws {
        let session = try makeSession()
        _ = try keep("One", .memory(id: "no-such-memory"), in: session, notification: "1")
        _ = try keep("Two", .comment(id: "no-such-comment", memoryID: memoryID), in: session, notification: "2")
        _ = try keep("Three", .dailyMoment(id: "no-such-photo"), in: session, notification: "3")
        let before = session.actions.commentCount(for: memoryID)
        await session.fileNotificationReplies()
        let replies = try XCTUnwrap(session.notificationReplies).all()
        XCTAssertEqual(Set(replies.map(\.text)), ["One", "Two", "Three"])
        XCTAssertTrue(replies.allSatisfy { $0.state == .undeliverable(.targetGone) })
        XCTAssertEqual(session.actions.commentCount(for: memoryID), before)
        XCTAssertEqual(told, [nil], "one notice for all of them")
    }

    // MARK: Words that were not sent

    func testUnsentWordsStayUntilCopiedOrLetGo() async throws {
        let session = try makeSession()
        _ = try keep("One", .memory(id: "gone"), in: session, notification: "1")
        await session.fileNotificationReplies()
        XCTAssertEqual(session.unsentReplies.shown?.text, "One")

        // Only closed: not again on this visit, back on the next one.
        session.unsentReplies.close()
        session.unsentReplies.offer()
        XCTAssertNil(session.unsentReplies.shown)
        session.unsentReplies.cameBackLater()
        await session.fileNotificationReplies()
        XCTAssertEqual(told, [nil], "told once")

        let shown = try XCTUnwrap(session.unsentReplies.shown)
        session.unsentReplies.letGo(shown)
        session.unsentReplies.offer()
        XCTAssertNil(session.unsentReplies.shown)
        XCTAssertEqual(session.notificationReplies?.all(), [])
    }

    func testTheNoticeShowsNoWordsAndCarriesThemOnlyWhenTheDiskRefused() throws {
        let plain = UnsentReplyNotice.request(carrying: nil)
        XCTAssertEqual(plain.content.body, "")
        XCTAssertEqual(read(plain), .unsent(nil))

        let inHand = try XCTUnwrap(NotificationReplyInbox.reply("Lovely", for: .memory(id: "m"), notification: "n", library: nil))
        let carrying = UnsentReplyNotice.request(carrying: inHand)
        XCTAssertFalse((carrying.content.title + carrying.content.subtitle + carrying.content.body).contains("Lovely"))
        XCTAssertNotEqual(carrying.identifier, plain.identifier)
        XCTAssertEqual(read(carrying), .unsent(inHand))
    }

    private func read(_ notice: UNNotificationRequest) -> PhoneNotificationDelegate.Response? {
        PhoneNotificationDelegate.reading(
            action: UNNotificationDefaultActionIdentifier, text: nil, userInfo: notice.content.userInfo, notification: "n"
        )
    }

    func testANoticeWithWordsIsListedWhileTheAppIsOpenAndNotLostWhenCleared() throws {
        let inHand = try XCTUnwrap(NotificationReplyInbox.reply("Lovely", for: .memory(id: "m"), notification: "n", library: nil))
        let carrying: [AnyHashable: Any] = UnsentReplyNotice.request(carrying: inHand).content.userInfo
        let plain: [AnyHashable: Any] = UnsentReplyNotice.request(carrying: nil).content.userInfo
        XCTAssertEqual(PhoneNotificationDelegate.presentation(of: carrying), .list, "the system drops what is not presented")
        XCTAssertEqual(PhoneNotificationDelegate.presentation(of: plain), [])
        XCTAssertEqual(PhoneNotificationDelegate.presentation(of: [PageLink.notificationMemoryKey: "m"]), [], "as before")

        func cleared(_ info: [AnyHashable: Any]) -> PhoneNotificationDelegate.Response? {
            PhoneNotificationDelegate.reading(action: UNNotificationDismissActionIdentifier, text: nil, userInfo: info, notification: "n")
        }
        XCTAssertTrue(UnsentReplyNotice.category.options.contains(.customDismissAction))
        XCTAssertEqual(UnsentReplyNotice.request(carrying: inHand).content.categoryIdentifier, UnsentReplyNotice.category.identifier)
        XCTAssertEqual(cleared(carrying), .cleared(inHand))
        XCTAssertNil(cleared(plain))
        XCTAssertNil(cleared([PageLink.notificationMemoryKey: "m"]), "clearing a notification opens nothing")
    }

    func testWordsTheDiskRefusedGoStraightIntoTheLibraryAndTheirNoticeGoes() async throws {
        let session = try makeSession()
        // A file where the folder should be: nothing can be written there.
        try Data().write(to: folder)
        let reply = try XCTUnwrap(NotificationReplyInbox.reply("Lovely", for: .memory(id: memoryID), notification: "n", library: nil))
        await center.post(reply)
        await session.fileNotificationReplies()
        XCTAssertTrue(session.actions.comments(for: memoryID).contains { $0.id == reply.id })
        XCTAssertEqual(center.shown, [:])
        XCTAssertNil(session.unsentReplies.shown)
    }

    func testWordsStayWhenNeitherTheDiskNorTheLibraryTakesThem() async throws {
        // A library that cannot open, on a disk where nothing can be written.
        try Data().write(to: folder)
        let app = PhoneApp(
            launch: PhoneLaunch(library: .own, scenario: nil, link: nil, isUnitTestHost: true),
            replyLibrary: PhoneLibrary(folder: folder), openSession: { _ in throw CocoaError(.fileWriteOutOfSpace) }
        )
        app.replyNotices = center
        await app.answer(.init(text: "Yes", target: .memory(id: "mem"), notification: "n"))
        let carried = try XCTUnwrap(center.shown.values.first)
        XCTAssertEqual(carried.text, "Yes")
        for opens in [true, false] {
            // Tapped or cleared, the system takes the notice away.
            center.shown = [:]
            await app.unsentNotice(carried, opens: opens)
            XCTAssertEqual(center.shown.values.map(\.text), ["Yes"])
        }
        // With room again the words are on disk before the library opens.
        try FileManager.default.removeItem(at: folder)
        await app.unsentNotice(carried, opens: true)
        XCTAssertNil(app.session)
        XCTAssertEqual(NotificationReplyInbox(library: PhoneLibrary(folder: folder)).all().map(\.text), ["Yes"])
        XCTAssertEqual(center.shown, [:])
    }

    func testAnotherAccountSignedInHidesTheOpenSheet() async throws {
        let library = PhoneLibrary(folder: folder)
        try library.prepare()
        try library.mark(owner: "a")
        defaults.set("a", forKey: PhoneAccount.lastSeenKey)
        let session = try await PhoneSession.openOwn(library: library, defaults: defaults, lookUp: { .unknown })
        session.unsentReplies.notices = center
        let inbox = NotificationReplyInbox(library: library)
        for text in ["One", "Two"] {
            let reply = try XCTUnwrap(inbox.keep(text, for: .memory(id: "gone"), notification: text, library: "a", now: writtenAt))
            XCTAssertTrue(inbox.giveUp(reply, .targetGone).isOnDisk)
        }
        await session.fileNotificationReplies()
        let shown = try XCTUnwrap(session.unsentReplies.shown)

        session.handleForeignAccountDetected(mark: "b")
        XCTAssertNil(session.unsentReplies.shown)
        session.unsentReplies.letGo(shown)
        session.unsentReplies.offer()
        XCTAssertNil(session.unsentReplies.shown)
        XCTAssertEqual(Set(inbox.all().map(\.text)), ["One", "Two"])
    }

    func testNothingIsWrittenUnderAMemoryWithoutItsPhoto() async throws {
        let session = try makeSession()
        session.container.mainContext.insert(Memory(id: "alone", text: "Hi", author: .partner, authorAccountID: "partner"))
        try session.container.mainContext.save()
        let kept = try keep("Lovely", .memory(id: "alone"), in: session)
        await session.fileNotificationReplies()
        XCTAssertEqual(session.actions.comments(for: "alone"), [])
        XCTAssertEqual(session.notificationReplies?.all().first { $0.id == kept.id }?.text, "Lovely")
    }

    func testADailyAnswerGoesUnderThePhotoAndADeletedOneTakesNone() async throws {
        let session = try makeSession()
        let momentID = DemoSeeder.demoOwnDailyMomentID
        let kept = try keep("See you", .dailyMoment(id: momentID), in: session)
        await session.fileNotificationReplies()
        XCTAssertTrue(try XCTUnwrap(session.daily.moment(id: momentID)).replies.contains { $0.id == kept.id && $0.text == "See you" })

        let context = session.container.mainContext
        let moment = try XCTUnwrap(SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == momentID }, in: context))
        moment.deletedAt = writtenAt
        try context.save()
        let late = try keep("Too late", .dailyMoment(id: momentID), in: session)
        await session.fileNotificationReplies()
        XCTAssertEqual(session.notificationReplies?.all().first { $0.id == late.id }?.state, .undeliverable(.targetGone))
    }

    // MARK: A launch made for the answer

    func testTheWordsAreKeptBeforeALibraryThatCannotOpenAndFiledAtTheNextLaunch() async throws {
        let library = PhoneLibrary(folder: folder)
        let defaults: UserDefaults = defaults
        let seeded = try await PhoneSession.openOwn(library: library, defaults: defaults, lookUp: { .noICloudInThisBuild })
        let photo = MediaItem(id: "photo", captureDate: writtenAt)
        seeded.container.mainContext.insert(photo)
        seeded.container.mainContext.insert(Memory(id: "mem", text: "Hi", author: .partner, authorAccountID: "partner", mediaItem: photo))
        try seeded.container.mainContext.save()

        let launch = PhoneLaunch(library: .own, scenario: nil, link: nil, isUnitTestHost: true)
        let answer = PhoneNotificationDelegate.Answer(text: "Yes", target: .memory(id: "mem"), notification: "n")
        let stopped = PhoneApp(launch: launch, replyLibrary: library, openSession: { _ in throw CocoaError(.fileReadNoPermission) })
        await stopped.answer(answer)
        XCTAssertNil(stopped.session)
        XCTAssertEqual(NotificationReplyInbox(library: library).all().map(\.text), ["Yes"])

        // The next launch, and the system handing the same answer over again.
        let next = PhoneApp(launch: launch, replyLibrary: library, openSession: { _ in
            try await PhoneSession.openOwn(library: library, defaults: defaults, lookUp: { .noICloudInThisBuild })
        })
        await next.answer(answer)
        await next.answer(answer)
        let session = try XCTUnwrap(next.session)
        XCTAssertEqual(session.actions.comments(for: "mem").map(\.text), ["Yes"])
    }

    // MARK: What the system calls

    /// A response as the system hands it over. Its classes have no public
    /// initializer, so their stored values are filled in by name.
    private nonisolated static func response(action: String, text: String?, userInfo: [AnyHashable: Any]) throws -> UNNotificationResponse {
        func empty<T: NSObject>(_ type: T.Type) throws -> T { try XCTUnwrap(class_createInstance(type, 0) as? T) }
        let content = UNMutableNotificationContent()
        content.userInfo = userInfo
        let notification: UNNotification = try empty(UNNotification.self)
        notification.setValue(UNNotificationRequest(identifier: "n", content: content, trigger: nil), forKey: "request")
        notification.setValue(Date(timeIntervalSince1970: 1_790_000_000), forKey: "date")
        let response: UNNotificationResponse
        if text == nil {
            response = try empty(UNNotificationResponse.self)
        } else {
            response = try empty(UNTextInputNotificationResponse.self)
        }
        response.setValue(notification, forKey: "notification")
        response.setValue(action, forKey: "actionIdentifier")
        if let text { response.setValue(text, forKey: "userText") }
        return response
    }

    /// The system stops the app when its handler is called off the main thread.
    func testTheSystemsHandlerIsCalledOnTheMainThreadWhereverItAskedFrom() async throws {
        let target = NotificationReplyTarget.memory(id: "m")
        var info: [AnyHashable: Any] = [PageLink.notificationMemoryKey: "m"]
        for (key, value) in target.userInfo { info[key] = value }
        var seen: [String] = []
        let delegate = PhoneNotificationDelegate(
            open: { _ in seen.append("open") },
            answer: { answer in
                // Work that goes on elsewhere in between, as a sync does.
                await Task.detached { try? await Task.sleep(for: .milliseconds(20)) }.value
                seen.append(answer.text)
            },
            unsent: { _, opens in seen.append(opens ? "unsent opened" : "unsent cleared") }
        )
        let center = UNUserNotificationCenter.current()
        let answered = try Self.response(action: NotificationCategories.replyAction, text: "Yes", userInfo: info)
        let tapped = try Self.response(action: UNNotificationDefaultActionIdentifier, text: nil, userInfo: info)
        let words = try XCTUnwrap(NotificationReplyInbox.reply("Lovely", for: target, notification: "n", library: nil))
        let unsent: [AnyHashable: Any] = UnsentReplyNotice.request(carrying: words).content.userInfo
        let opened = try Self.response(action: UNNotificationDefaultActionIdentifier, text: nil, userInfo: unsent)
        let cleared = try Self.response(action: UNNotificationDismissActionIdentifier, text: nil, userInfo: unsent)
        for response in [answered, tapped, opened, cleared] {
            for queue in [DispatchQueue.main, DispatchQueue.global()] {
                let called = expectation(description: "handler")
                queue.async {
                    delegate.userNotificationCenter(center, didReceive: response) {
                        XCTAssertTrue(Thread.isMainThread)
                        called.fulfill()
                    }
                }
                await fulfillment(of: [called], timeout: 10)
            }
        }
        XCTAssertEqual(seen, ["Yes", "Yes", "open", "open", "unsent opened", "unsent opened", "unsent cleared", "unsent cleared"], "called once the work is done")
        let shown = expectation(description: "presentation")
        DispatchQueue.global().async {
            delegate.userNotificationCenter(center, willPresent: tapped.notification) { options in
                XCTAssertTrue(Thread.isMainThread)
                XCTAssertEqual(options, [])
                shown.fulfill()
            }
        }
        await fulfillment(of: [shown], timeout: 10)
    }

    func testTheWordsAreOnDiskBeforeTheSystemGetsControlBack() async throws {
        let library = PhoneLibrary(folder: folder)
        let app = PhoneApp(
            launch: PhoneLaunch(library: .own, scenario: nil, link: nil, isUnitTestHost: true),
            replyLibrary: library, openSession: { _ in throw CocoaError(.fileReadNoPermission) }
        )
        app.savedReplies.notices = SavedReplyNotices(post: { _ in }, withdraw: { _ in })
        app.savedReplies.onTheWay = RepliesOnTheWay(defaults: defaults)
        let delegate = PhoneNotificationDelegate(open: { _ in }, answer: { await app.holdingOnToAnswer($0) }, unsent: { _, _ in })
        let response = try Self.response(
            action: NotificationCategories.replyAction, text: "Yes", userInfo: NotificationReplyTarget.memory(id: "m").userInfo
        )
        let called = expectation(description: "handler")
        delegate.userNotificationCenter(.current(), didReceive: response) { called.fulfill() }
        XCTAssertEqual(NotificationReplyInbox(library: library).all().map(\.text), ["Yes"])
        await fulfillment(of: [called], timeout: 30)
    }
}
