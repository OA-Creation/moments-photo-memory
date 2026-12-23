import Foundation
import XCTest
@testable import MomentsCore

/// The whole way of a line from a notification, across launches: it has a
/// "saved" notice while it is on its way, and none once it is over.
@MainActor
final class SavedRepliesTests: XCTestCase {
    private var folder = URL(fileURLWithPath: "/")
    private var suite = ""
    private var defaults = UserDefaults.standard
    /// The notices on the device, with who they name.
    private var shown: [SyncRecordKey: String?] = [:]
    private var whilePosting: (() async -> Void)?
    private var owner: String? = "a"
    private var delivered: Set<String> = []
    /// Comments in the library whose target is there and shared.
    private var sendable: Set<String> = []
    private let start = Date(timeIntervalSince1970: 1_000_000)
    private var inbox: NotificationReplyInbox { NotificationReplyInbox(folder: folder) }

    override func setUp() async throws {
        suite = "SavedRepliesTests-\(UUID().uuidString)"
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    private func launch() -> SavedReplies {
        SavedReplies(
            notices: SavedReplyNotices(
                post: { [unowned self] in
                    await whilePosting?()
                    shown[$0.key] = .some($0.recipient)
                },
                withdraw: { [unowned self] in for key in $0 { shown[key] = nil } }
            ),
            onTheWay: RepliesOnTheWay(defaults: defaults),
            inbox: { [unowned self] in inbox }, library: { [unowned self] in owner },
            hasDelivered: { [unowned self] in delivered.contains($0.id) },
            stillGoesOut: { [unowned self] in sendable.contains($0.id) }, recipient: { _ in "Lin" }
        )
    }

    private func keep(_ text: String = "Lovely") throws -> NotificationReply {
        try XCTUnwrap(inbox.keep(text, for: .memory(id: "m"), notification: "n", library: "a", now: start))
    }

    private func file(_ reply: NotificationReply, _ outcome: NotificationReplyInbox.Outcome = .filed) {
        inbox.replay(library: "a", now: start) { _ in outcome }
        if case .filed = outcome { sendable.insert(reply.id) }
    }

    func testEveryStageAfterARestart() async throws {
        let reply = try keep()
        await launch().tell { $0.id == reply.id }
        XCTAssertEqual(shown, [reply.recordKey: nil], "waits: no promise about a network")
        var app = launch()
        XCTAssertTrue(app.hasWork)
        await app.look()
        XCTAssertEqual(shown.count, 1)

        file(reply)
        app = launch()
        XCTAssertTrue(app.hasWork, "nothing waits for the library, but it still has to go out")
        XCTAssertFalse(app.hasWaiting)
        await app.look()
        await app.tell { $0.id == reply.id }
        XCTAssertEqual(shown, [reply.recordKey: "Lin"])

        delivered = [reply.id]
        app = launch()
        await app.look()
        XCTAssertEqual(shown, [:])
        XCTAssertFalse(app.hasWork)
        XCTAssertFalse(launch().hasWork)
    }

    func testEveryWayItCanEndTakesTheNoticeAway() async throws {
        let ends: [(String, (NotificationReply) -> Void)] = [
            ("delivered", { self.delivered.insert($0.id) }),
            ("deleted, its memory taken away, or no longer shared", { self.sendable.remove($0.id) }),
            ("forgotten by the small file, then delivered", { self.inbox.discard(id: $0.id); self.delivered.insert($0.id) }),
        ]
        for (name, end) in ends {
            let reply = try keep(name)
            file(reply)
            await launch().tell { $0.id == reply.id }
            XCTAssertEqual(shown.count, 1, name)
            end(reply)
            await launch().look()
            XCTAssertEqual(shown, [:], name)
            XCTAssertEqual(launch().onTheWay.keys, [], name)
        }
    }

    func testGivenUpAfterItWasSaidToBeSaved() async throws {
        let reply = try keep()
        let app = launch()
        await app.tell { $0.id == reply.id }
        file(reply, .targetGone)
        await app.look()
        XCTAssertEqual(shown, [:], "the notice that it was not sent takes over")
        XCTAssertFalse(app.hasWork)
        await app.tell { $0.id == reply.id }
        XCTAssertEqual(shown, [:])
    }

    func testAWaitingLineIsWorkBeforeAnyoneWasTold() throws {
        let reply = try keep()
        XCTAssertTrue(launch().hasWork)
        XCTAssertTrue(launch().hasWaiting)
        file(reply)
        XCTAssertFalse(launch().hasWork)
    }

    func testAnotherAccountKeepsTheWordsButNotTheNotice() async throws {
        let reply = try keep()
        await launch().tell { $0.id == reply.id }
        owner = "b"
        let app = launch()
        await app.look()
        XCTAssertEqual(shown, [:])
        XCTAssertFalse(app.hasWork, "nothing this library could do")
        XCTAssertEqual(inbox.all().map(\.text), ["Lovely"])
    }

    func testOutWhileItsNoticeIsOnTheWayToTheSystem() async throws {
        let reply = try keep()
        file(reply)
        let app = launch()
        whilePosting = {
            self.delivered = [reply.id]
            await app.look()
        }
        await app.tell { $0.id == reply.id }
        XCTAssertEqual(shown, [:])
        XCTAssertFalse(app.hasWork)
    }
}
