import XCTest
@testable import MomentsCore

/// A link lets nobody in by itself, and what it said before a yes counts for
/// nothing after it.
@MainActor
final class FriendEnteringTests: XCTestCase {
    private static let zoneName = "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE"
    private let link = FriendChapterLink(pasted: "https://www.icloud.com/share/0a1B-2c3_D4")!
    private let zone = FriendChapterZone(zoneName: zoneName, zoneOwnerName: "_starter", database: .sharedDatabase)!
    private var server: FriendTestServer!
    private var cloud: Cloud!
    private var journal: FriendJournal!
    private var root: URL!

    /// A link as iCloud answers for it, person by person.
    @MainActor
    private final class Cloud: FriendLinkCloud {
        enum Answer { case works, lost, fails }

        let server: FriendTestServer
        var canAsk = true
        var me = "_anna"
        /// Let in or left before, and hasn't accepted.
        var isPending = false
        var answer = Answer.works
        var accepted = 0
        var meanwhile: () -> Void = {}

        init(_ server: FriendTestServer) { self.server = server }

        func account() async throws -> String { me }

        func look(at link: FriendChapterLink, account: String) async throws -> (meaning: FriendLinkMeaning, invitation: Bool) {
            meanwhile()
            guard server.isReachable else { throw FriendSendTrouble.wait(seconds: 0) }
            guard !server.isStopped else { throw FriendSendTrouble.gone }
            let isIn = server.members.contains(me) || me == server.owner
            let isTold = isIn || isPending
            return (FriendLinkMeaning(
                zoneName: isTold ? FriendEnteringTests.zoneName : "", ownerName: isTold ? server.owner : "",
                standing: isIn ? .accepted : isPending ? .pending : .none, isOtherApp: false, account: account
            ), isPending)
        }

        func accept(_ invitation: Bool) async throws {
            accepted += 1
            XCTAssertTrue(invitation, "CloudKit refuses that, or worse")
            if answer != .fails {
                isPending = false
                server.add(me)
            }
            if answer != .works { throw FriendSendTrouble.wait(seconds: 0) }
        }

        func ask(with link: FriendChapterLink) async throws { XCTFail("Entering asks nobody") }
    }

    override func setUp() async throws {
        server = FriendTestServer(owner: "_starter", members: [])
        server.send(.init(sender: "_starter", saves: [
            .init(type: "Trip", name: FriendRecordName.heading, tag: nil, fields: ["name": .string("Lisbon")])
        ]))
        cloud = Cloud(server)
        root = FileManager.default.temporaryDirectory.appendingPathComponent("FriendEnteringTests-\(UUID().uuidString)")
        journal = FriendJournal(root: root, accountID: "_anna")
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private var notes: [FriendAction] { get throws { try journal.contents().actions } }

    private func entering() -> FriendEntering<Cloud, FriendTestCloud> {
        FriendEntering(account: "_anna", journal: journal, cloud: cloud) { [server] _ in FriendTestCloud(server!, me: "_anna") }
    }

    private func assertIn(_ entry: FriendEntry, line: UInt = #line) {
        guard case .isIn(let zone, let chapter) = entry else { return XCTFail("\(entry)", line: line) }
        XCTAssertEqual(zone, self.zone, line: line)
        XCTAssertEqual(chapter.reading.title, "Lisbon", line: line)
    }

    func testAStrangerCanOnlyAsk() async {
        let opened = await entering().open(link)
        XCTAssertEqual(opened, .canAsk)
        let accepted = await entering().accept(link)
        XCTAssertEqual(accepted, .canAsk)
        XCTAssertEqual(cloud.accepted, 0)
    }

    /// Measured: after the starter's yes the person is in at once.
    func testAMemberGoesStraightIn() async {
        server.add("_anna")
        assertIn(await entering().open(link))
        assertIn(await entering().accept(link))
        XCTAssertEqual(cloud.accepted, 0)
        XCTAssertEqual(try notes, [])
    }

    func testWhoeverMayComeBackIsAskedFirst() async {
        cloud.isPending = true
        let opened = await entering().open(link)
        XCTAssertEqual(opened, .mayAccept(zone))
        XCTAssertEqual(cloud.accepted, 0)
        XCTAssertEqual(try notes, [])
        assertIn(await entering().accept(link))
        XCTAssertEqual(cloud.accepted, 1)
        XCTAssertEqual(try notes.map(\.kind), [.enter])
    }

    func testALostAnswerToAcceptingIsLookedUp() async {
        cloud.isPending = true
        cloud.answer = .fails
        let failed = await entering().accept(link)
        XCTAssertEqual(failed, .notKnown(why: .wait(seconds: 0)))
        cloud.answer = .lost
        assertIn(await entering().accept(link))
        XCTAssertEqual(try notes.count, 1)
    }

    func testTheStartersOwnLinkOpensTheirChapter() async {
        cloud.me = "_starter"
        let entry = await FriendEntering(account: "_starter", journal: FriendJournal(root: root, accountID: "_starter"), cloud: cloud) { [server] _ in FriendTestCloud(server!, me: "_starter") }
            .accept(link)
        XCTAssertEqual(entry, .own(FriendChapterZone(zoneName: Self.zoneName, zoneOwnerName: "_starter", database: .privateDatabase)!))
        XCTAssertEqual(cloud.accepted, 0)
    }

    func testAnotherAccountNeverAccepts() async {
        cloud.isPending = true
        cloud.me = "_ben"
        let wrong = await entering().accept(link)
        XCTAssertEqual(wrong, .notKnown(why: .wrongAccount))
        // It changes while the link is looked at.
        cloud.me = "_anna"
        cloud.meanwhile = { [cloud] in cloud?.me = "_ben" }
        let changed = await entering().accept(link)
        XCTAssertEqual(changed, .notKnown(why: .wrongAccount))
        cloud.me = "_anna"
        let entering = entering()
        cloud.meanwhile = { entering.close() }
        let closed = await entering.accept(link)
        XCTAssertEqual(closed, .outdated)
        XCTAssertEqual(cloud.accepted, 0)
    }

    func testAStoppedChapterAndNoNetworkAreToldApart() async {
        server.isReachable = false
        let offline = await entering().open(link)
        XCTAssertEqual(offline, .notKnown(why: .wait(seconds: 0)))
        server.isReachable = true
        server.stop()
        let stopped = await entering().open(link)
        XCTAssertEqual(stopped, .leadsNowhere)
    }

    /// They are out already, and now they want in.
    func testGoingInEndsAnOlderWishToLeave() async throws {
        let writer = FriendAction.Writer(systemFields: Data(), writing: .admitted())
        for kind in [FriendAction.Kind.leave, .comeBack] {
            try journal.begin(FriendAction(kind, in: zone, person: "_anna", period: writer.writing?.period, writer: writer))
        }
        cloud.isPending = true
        assertIn(await entering().accept(link))
        XCTAssertEqual(try notes.map(\.kind), [.enter])
    }
}
