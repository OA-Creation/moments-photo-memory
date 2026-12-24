import Foundation
import MomentsCore
import SwiftData
import UserNotifications
import XCTest
@testable import Moments

/// A line written on a Mac notification reaches the library once, and the
/// person hears that it is saved only while it is not out. An in-memory
/// library and temporary folders; nothing reaches iCloud or the
/// notification center.
@MainActor
final class MacNotificationReplyTests: XCTestCase {
    private final class Center: UnsentReplyNotices {
        var carrying: [NotificationReply] = []
        var hasPlain = false
        func post(_ reply: NotificationReply?) async {
            guard let reply else { return hasPlain = true }
            withdraw(carrying: reply.id)
            carrying.append(reply)
        }
        func withdraw(carrying id: String) { carrying.removeAll { $0.id == id } }
        func withdrawPlain() { hasPlain = false }
        func carried() async -> [NotificationReply] { carrying }
    }

    private var center = Center()
    private var folder = URL(fileURLWithPath: "/")
    private var defaults: UserDefaults = .standard
    private var container: ModelContainer?
    private var posted: [SavedReplyNotice] = []
    private var withdrawn: [SyncRecordKey] = []
    private var delivered: Set<SyncRecordKey> = []

    override func setUp() async throws {
        let name = "MacNotificationReplyTests-\(UUID().uuidString)"
        folder = FileManager.default.temporaryDirectory.appending(path: name, directoryHint: .isDirectory)
        defaults = try XCTUnwrap(temporaryDefaults(name))
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let photo = MediaItem(id: "photo", captureDate: Date(timeIntervalSince1970: 1_790_000_000))
        container.mainContext.insert(photo)
        container.mainContext.insert(Memory(id: "mem", text: "Hi", author: .partner, authorAccountID: "partner", mediaItem: photo))
        try container.mainContext.save()
        self.container = container
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// Offline, so nothing waits for the 20 seconds.
    private func makeReplies(opens: Bool = true) throws -> MacNotificationReplies {
        let replies = MacNotificationReplies()
        replies.inbox = NotificationReplyInbox(folder: folder)
        replies.sharing = { nil }
        replies.isOnline = { false }
        replies.share = { .unknown }
        replies.hasDelivered = { [weak self] in self?.delivered.contains($0) == true }
        replies.saved.notices = SavedReplyNotices(
            post: { [weak self] in self?.posted.append($0) },
            withdraw: { [weak self] in self?.withdrawn += $0 }
        )
        replies.unsent.notices = center
        replies.saved.onTheWay = RepliesOnTheWay(defaults: defaults)
        if opens { try open(replies) }
        return replies
    }

    /// What the library's opening starts ends before the settings are taken
    /// away (blocks run last in, first out): a look still waiting for sharing
    /// would write into them after the test.
    private func open(_ replies: MacNotificationReplies, startSharing: @escaping @MainActor () -> Void = {}) throws {
        let first: Task<Void, Never>? = replies.open(try XCTUnwrap(container), startSharing: startSharing)
        addTeardownBlock { await first?.value }
    }

    private func comments() throws -> [Comment] {
        try ModelContext(XCTUnwrap(container)).fetch(FetchDescriptor<Comment>())
    }

    func testAnAnswerGoesUnderTheMemoryOnceAndIsAnnouncedWhileOffline() async throws {
        let replies = try makeReplies()
        await replies.answer("Lovely", to: .memory(id: "mem"), notification: "n")?.value
        await replies.answer("Lovely", to: .memory(id: "mem"), notification: "n")?.value
        let written = try XCTUnwrap(comments().first)
        XCTAssertEqual(try comments().count, 1)
        XCTAssertEqual(written.text, "Lovely")
        XCTAssertEqual(written.memoryID, "mem")
        XCTAssertTrue(AuthorNames.isLocal(written.authorAccountID))
        let notice = SavedReplyNotice(key: SyncRecordKey(.comment, written.id), recipient: AuthorNames.label(isOwn: false))
        XCTAssertEqual(posted, [notice, notice], "the same identifier, so one notice")

        delivered = [notice.key]
        await replies.lookAgain()
        XCTAssertEqual(withdrawn, [notice.key])
        XCTAssertEqual(replies.saved.onTheWay.keys, [])
    }

    func testAnAnswerThatIsOutBringsNoNotice() async throws {
        let replies = try makeReplies()
        replies.hasDelivered = { _ in true }
        await replies.answer("Lovely", to: .memory(id: "mem"), notification: "n")?.value
        XCTAssertEqual(try comments().count, 1)
        XCTAssertEqual(posted, [])
    }

    func testWordsWrittenBeforeTheLibraryOpensGoInOnceItDoes() async throws {
        let replies = try makeReplies(opens: false)
        await replies.answer("Later", to: .memory(id: "mem"), notification: "n")?.value
        XCTAssertEqual(try comments().count, 0)
        XCTAssertEqual(posted.map(\.recipient), [nil], "no promise about a network")
        try open(replies)
        await replies.lookAgain()
        XCTAssertEqual(try comments().map(\.text), ["Later"])
    }

    func testANoticeLeavesWhenTheMemoryIsTakenAway() async throws {
        let replies = try makeReplies()
        await replies.answer("Lovely", to: .memory(id: "mem"), notification: "n")?.value
        let context = try XCTUnwrap(container).mainContext
        for memory in try context.fetch(FetchDescriptor<Memory>()) { context.delete(memory) }
        try context.save()
        await replies.lookAgain()
        XCTAssertEqual(withdrawn.count, 1)
        XCTAssertEqual(replies.saved.onTheWay.keys, [])
    }

    /// The invited person answers under a photo of their own; then the other
    /// one takes the only shared chapter out and stays connected.
    func testAnInvitedPersonHearsThatTheLastChapterWasTakenOut() async throws {
        let container = try XCTUnwrap(container)
        let own = MediaItem(id: "own", captureDate: Date(timeIntervalSince1970: 1_790_000_000))
        own.ownerAccountID = MomentsAccount.localID
        own.tripID = "trip"
        container.mainContext.insert(own)
        container.mainContext.insert(Memory(id: "theirs", text: "Hi", author: .partner, authorAccountID: "partner", mediaItem: own))
        try container.mainContext.save()
        let sharing = SharingController()
        sharing.configureForPrivateChapterNameTests(container: container, isOwner: false, syncedSharedTripIDs: ["trip"])
        let replies = try makeReplies()
        replies.share = { MacNotificationReplies.readShare(sharing) }
        await replies.answer("Lovely", to: .memory(id: "theirs"), notification: "n")?.value
        XCTAssertEqual(posted.count, 1)

        // Not read yet since launch: an empty list proves nothing.
        sharing.testSetSyncedSharedTripIDs([])
        sharing.testSetSharedZone(photoIDs: [], hasRead: false)
        XCTAssertFalse(sharing.knowsSharedChapters)
        await replies.lookAgain()
        XCTAssertEqual(withdrawn, [])

        sharing.testSetSharedZone(photoIDs: [], hasRead: true)
        XCTAssertTrue(sharing.knowsSharedChapters)
        await replies.lookAgain()
        XCTAssertEqual(withdrawn, posted.map(\.key))
        XCTAssertEqual(replies.saved.onTheWay.keys, [])

        // The list has not caught up with the zone.
        sharing.testSetSyncedSharedTripIDs(["trip"])
        XCTAssertFalse(sharing.knowsSharedChapters)
    }

    /// The pass that would bring the memory fails: that does not make it gone.
    func testAnAnswerWaitsForItsMemoryWhenThePassFails() async throws {
        let container = try XCTUnwrap(container)
        let sharing = SharingController()
        sharing.configureForPrivateChapterNameTests(container: container, isOwner: false, syncedSharedTripIDs: ["trip"])
        let replies = try makeReplies()
        replies.sharing = { sharing }
        replies.share = { MacNotificationReplies.readShare(sharing) }
        sharing.testSetSharedZone(photoIDs: [], hasRead: false)
        sharing.testEndPass()
        await replies.answer("Lovely", to: .memory(id: "later"), notification: "n")?.value
        XCTAssertEqual(replies.inbox?.all().map(\.state), [.waiting])

        // Read earlier in this launch; the pass that brought the notification
        // broke off, in this zone or in a circle.
        sharing.testSetSharedZone(photoIDs: [], hasRead: true, readAt: Date().addingTimeInterval(-60))
        await replies.lookAgain()
        XCTAssertEqual(replies.inbox?.all().map(\.state), [.waiting])
        XCTAssertNil(replies.unsent.shown)

        let photo = try XCTUnwrap(container.mainContext.fetch(FetchDescriptor<MediaItem>()).first)
        photo.ownerAccountID = "partner"
        container.mainContext.insert(Memory(id: "later", text: "Hi", author: .partner, authorAccountID: "partner", mediaItem: photo))
        try container.mainContext.save()
        await replies.lookAgain()
        await replies.lookAgain()
        XCTAssertEqual(try comments().map(\.text), ["Lovely"])

        await replies.answer("Too late", to: .memory(id: "gone"), notification: "m")?.value
        XCTAssertEqual(replies.inbox?.all().last?.state, .waiting)
        // The next launch reads everything.
        sharing.testSetSharedZone(photoIDs: [], hasRead: true)
        await replies.lookAgain()
        XCTAssertEqual(replies.inbox?.all().last?.state, .undeliverable(.targetGone))
        XCTAssertEqual(replies.unsent.shown?.text, "Too late")
    }

    /// An answer that launches the app: whether the photo is still shared is
    /// known only a moment later.
    func testAnAnswerWaitsToHearThatSharingEndedAndKeepsItsWords() async throws {
        let replies = try makeReplies(opens: false)
        var isSharingStarted = false
        var asked = 0
        replies.isOnline = { true }
        replies.sharingLimit = .seconds(3)
        replies.share = {
            asked += 1
            return isSharingStarted ? .ended : nil
        }
        try open(replies) { isSharingStarted = true }
        await replies.answer("Too late", to: .memory(id: "mem"), notification: "n")?.value
        XCTAssertTrue(isSharingStarted, "started without a window")
        XCTAssertGreaterThan(asked, 1)
        XCTAssertEqual(try comments().count, 0)
        XCTAssertEqual(replies.inbox?.all().map(\.state), [.undeliverable(.targetGone)])
        XCTAssertEqual(replies.inbox?.all().map(\.text), ["Too late"])
        XCTAssertEqual(posted, [])

        let shown = try XCTUnwrap(replies.unsent.shown)
        XCTAssertEqual(shown.text, "Too late")
        XCTAssertTrue(center.hasPlain)
        replies.unsent.close()
        await replies.lookAgain()
        XCTAssertNil(replies.unsent.shown, "closed, not asked again on this visit")
        XCTAssertEqual(replies.inbox?.all().map(\.text), ["Too late"], "closing keeps the words")
        await replies.unsentNotice(nil, opens: true)
        XCTAssertEqual(replies.unsent.shown?.id, shown.id)
        replies.unsent.letGo(shown)
        XCTAssertEqual(replies.inbox?.all(), [])
        XCTAssertFalse(center.hasPlain)
    }

    /// Answered without a network, then quit. The next launch has no window,
    /// and nothing waits for the library any more.
    func testTheNextLaunchStartsSharingForALineAlreadyInTheLibrary() async throws {
        let before = try makeReplies()
        await before.answer("Lovely", to: .memory(id: "mem"), notification: "n")?.value
        let key = try XCTUnwrap(posted.first).key
        XCTAssertEqual(RepliesOnTheWay(defaults: defaults).keys, [key])

        for isOnline in [true, false] {
            let next = try makeReplies(opens: false)
            var isSharingStarted = false
            next.isOnline = { isOnline }
            next.sharingLimit = .milliseconds(600)
            next.share = { isSharingStarted ? .chapters([], isComplete: false) : nil }
            try open(next) { isSharingStarted = true }
            await next.lookAgain()
            XCTAssertTrue(isSharingStarted, "online: \(isOnline)")
            XCTAssertEqual(next.saved.onTheWay.keys, [key], "not out yet")
        }
        XCTAssertEqual(withdrawn, [])
        let last = try makeReplies()
        delivered = [key]
        await last.lookAgain()
        XCTAssertEqual(Set(withdrawn), [key])
        XCTAssertEqual(last.saved.onTheWay.keys, [])
    }

    /// Closed once, the sheet stays away on this visit, so the notice about
    /// the next line has to reach Notification Center.
    func testALineThatFailsAfterTheSheetWasClosedIsStillAnnounced() async throws {
        let replies = try makeReplies()
        replies.share = { .ended }
        await replies.answer("First", to: .memory(id: "mem"), notification: "1")?.value
        XCTAssertEqual(replies.unsent.shown?.text, "First")
        replies.unsent.close()
        center.hasPlain = false
        await replies.answer("Second", to: .memory(id: "mem"), notification: "2")?.value
        XCTAssertNil(replies.unsent.shown)
        XCTAssertTrue(center.hasPlain)
        let plain: [AnyHashable: Any] = UnsentReplyNotice.request(carrying: nil).content.userInfo
        XCTAssertEqual(FilmNotificationHandler.presentation(of: plain), .list)
        XCTAssertEqual(FilmNotificationHandler.presentation(of: ["filmJob": "job"]), [])
    }

    /// The disk makes no folder and takes no small file: the words travel in
    /// a notice until the library is open.
    func testWordsTheDiskRefusesAreCarriedAndStillGoIn() async throws {
        let replies = try makeReplies(opens: false)
        try Data().write(to: folder)
        replies.inbox = NotificationReplyInbox(folder: folder.appending(path: NotificationReplyInbox.folderName))
        _ = await replies.answer("Lovely", to: .memory(id: "mem"), notification: "n")
        XCTAssertEqual(center.carrying.map(\.text), ["Lovely"])

        // Quit and started again: only the notice has them.
        let next = try makeReplies()
        await next.lookAgain()
        XCTAssertEqual(try comments().map(\.text), ["Lovely"])
        XCTAssertEqual(center.carrying, [])
        XCTAssertNil(next.unsent.shown)
    }

    func testAClearedNoticePutsItsWordsBackAndOpensNothing() async throws {
        let reply = try XCTUnwrap(NotificationReplyInbox.reply("Hi", for: .memory(id: "gone"), notification: "n", library: nil))
        try Data().write(to: folder)
        let replies = try makeReplies(opens: false)
        await replies.unsentNotice(reply, opens: false)
        XCTAssertEqual(center.carrying, [reply], "a new notice while the disk still refuses")
        XCTAssertNil(replies.unsent.shown)

        try FileManager.default.removeItem(at: folder)
        await replies.unsentNotice(reply, opens: false)
        XCTAssertEqual(replies.inbox?.all(), [reply])
        XCTAssertEqual(center.carrying, [])
    }

    func testWhatIsNotHereYetWaitsWithItsWords() async throws {
        let replies = try makeReplies()
        await replies.answer("Hello", to: .memory(id: "not here"), notification: "n")?.value
        XCTAssertEqual(try comments().count, 0)
        let kept = try XCTUnwrap(replies.inbox?.all().first)
        XCTAssertEqual(kept.text, "Hello")
        XCTAssertEqual(kept.state, .waiting)
    }

    func testTheMacKnowsTheReplyButtonBesideTheFilmButtons() throws {
        var last: Set<UNNotificationCategory> = []
        let film = UNNotificationCategory(identifier: FilmNotifier.askCategory, actions: [], intentIdentifiers: [])
        NotificationCategories.add([film] + NotificationCategories.partnerCategories()) { last = $0 }
        let reply = try XCTUnwrap(last.first { $0.identifier == NotificationCategories.reply })
        XCTAssertTrue(reply.actions.first is UNTextInputNotificationAction)
        XCTAssertTrue(last.contains { $0.identifier == FilmNotifier.askCategory })
    }
}
