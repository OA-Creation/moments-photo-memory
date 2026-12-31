import Observation
import XCTest
@testable import MomentsCore

/// The list never calls a chapter gone, or a list empty, that it couldn't
/// read; and a tap asks once at most.
@MainActor
final class FriendShelfTests: XCTestCase {
    private let me = "_anna", bea = "_bea"
    private let mineZone = "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE"
    private let herZone = "moments-friends-v1-11234567-89AB-4CDE-8012-3456789ABCDE"
    private let link = FriendChapterLink(pasted: "https://www.icloud.com/share/0a1B-2c3_D4")!
    private var root: URL!
    private var notes: FriendRequestNotes!
    private let cloud = Cloud()

    private struct Source: FriendChapterSource {
        let me: String
        let result: Result<[FriendStoredRecord], FriendReadFailure>
        func account() async throws -> String { me }
        func page(after token: Int?, withPictures: Bool, check: () throws -> Void) async throws -> FriendReadPage<Int> {
            XCTAssertFalse(withPictures, "The list loads no pictures of whole chapters")
            return FriendReadPage(
                items: try result.get().map { .init(record: $0, systemFields: nil) }, deleted: [], members: nil, token: 1, moreComing: false
            )
        }
    }

    @MainActor
    private final class Cloud: FriendShelfCloud {
        var me = "_anna"
        var zones: Result<[FriendChapterZone], FriendReadFailure> = .success([])
        var records: [FriendChapterZone: Result<[FriendStoredRecord], FriendReadFailure>] = [:]
        var shares: [FriendChapterZone: FriendShelfShare] = [:]
        var meanwhile: () -> Void = {}

        func account() async throws -> String { me }
        func zones(account: String) async throws -> [FriendChapterZone] { try zones.get() }
        func share(of zone: FriendChapterZone) async throws -> FriendShelfShare {
            meanwhile()
            guard let share = shares[zone] else { throw FriendSendTrouble.gone }
            return share
        }
        func source(of zone: FriendChapterZone) -> Source { Source(me: "_anna", result: records[zone] ?? .failure(.notThere)) }
    }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("FriendShelfTests-\(UUID().uuidString)")
        notes = FriendRequestNotes(root: root, accountID: me)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private var mine: FriendChapterZone { FriendChapterZone(zoneName: mineZone, zoneOwnerName: me, database: .privateDatabase)! }
    private var hers: FriendChapterZone { FriendChapterZone(zoneName: herZone, zoneOwnerName: bea, database: .sharedDatabase)! }

    private func shelf() -> FriendShelf<Cloud> { FriendShelf(account: me, notes: notes, cloud: cloud) }

    private func heading(_ title: String, by account: String) -> FriendStoredRecord {
        FriendStoredRecord(type: "Trip", name: "chapter1", creator: account, modifier: account, created: Date(), fields: ["name": .string(title)])
    }

    private func photos(_ days: [Int], by account: String) -> [FriendStoredRecord] {
        let utc = TimeZone(secondsFromGMT: 0)!
        let times = days.map { FriendPhotoTime(captured: Date(timeIntervalSince1970: Double($0) * 86400), in: utc, addedAt: Date()) }
        return FriendPhotoID.newGroup(times, period: String(repeating: "a", count: 32)).map {
            FriendStoredRecord(type: "PreviewAsset", name: $0.name, creator: account, modifier: account, created: Date(), fields: [:])
        }
    }

    private func fill() {
        cloud.zones = .success([mine, hers])
        cloud.records = [
            mine: .success([heading("Sea", by: me)] + photos([19_000, 19_001], by: me)),
            hers: .success([heading("Kyoto", by: bea)] + photos([20_000], by: bea)),
        ]
        cloud.shares = [
            mine: FriendShelfShare(link: nil, starter: nil, others: [nil], someoneAsks: true),
            hers: FriendShelfShare(link: link, starter: "Bea", others: ["Jo"], someoneAsks: true),
        ]
    }

    func testCardsSayWhoIsInAndOnlyTheStarterHearsOfRequests() async throws {
        fill()
        let read = try await shelf().read()
        XCTAssertTrue(read.isWhole)
        XCTAssertEqual(read.cards.map(\.title), ["Kyoto", "Sea"], "The latest days come first")
        XCTAssertEqual(read.cards.map(\.photos), [1, 2])
        XCTAssertEqual(read.cards.map(\.isMine), [false, true])
        XCTAssertEqual(read.cards.map(\.someoneAsks), [false, true])
        XCTAssertEqual(read.cards[0].people, [.init(name: "Bea", isMe: false), .init(name: "Jo", isMe: false), .init(name: nil, isMe: true)])
        XCTAssertEqual(read.cards[1].people, [.init(name: nil, isMe: false), .init(name: nil, isMe: true)])
        XCTAssertNotNil(read.cards[0].cover)
    }

    func testAChapterThatCannotBeReadKeepsItsCardAndTheListSaysSo() async throws {
        fill()
        let before = try await shelf().read().cards
        cloud.records[hers] = .failure(.wait(seconds: 3))
        var read = try await shelf().read(before: before)
        XCTAssertFalse(read.isWhole)
        XCTAssertEqual(Set(read.cards.map(\.title)), ["Kyoto", "Sea"])
        // Never seen on this device: no made-up card, but no silence either.
        read = try await shelf().read()
        XCTAssertFalse(read.isWhole)
        XCTAssertEqual(read.cards.map(\.title), ["Sea"])
    }

    func testARecordThatWasNotReadMakesTheListIncomplete() async throws {
        fill()
        var records = try cloud.records[hers]!.get()
        records[1].isRead = false
        cloud.records[hers] = .success(records)
        let read = try await shelf().read()
        XCTAssertFalse(read.isWhole)
        XCTAssertEqual(read.cards.first { $0.title == "Kyoto" }?.photos, 1, "It is there, only not read")
    }

    func testTheReminderGoesOnlyOnceTheChapterIsThere() async throws {
        fill()
        try notes.save(FriendRequestNote(id: link.fingerprint, askedAt: Date(), isConfirmed: true))
        cloud.records[hers] = .failure(.wait(seconds: 3))
        _ = try await shelf().read()
        XCTAssertEqual(try notes.all().count, 1)
        fill()
        _ = try await shelf().read()
        XCTAssertEqual(try notes.all().count, 0)
    }

    func testNothingIsToldAfterTheAccountChanged() async throws {
        fill()
        cloud.meanwhile = { [cloud] in cloud.me = "_carl" }
        do {
            let read = try await shelf().read()
            XCTFail("\(read)")
        } catch { XCTAssertEqual(error as? FriendReadFailure, .wrongAccount) }
    }

    // MARK: The pages

    private func tools(
        read: @escaping ([FriendShelfCard]) async throws -> FriendShelfRead = { _ in FriendShelfRead(cards: [], isWhole: true) },
        open: @escaping (FriendChapterLink) async -> FriendEntry = { _ in .canAsk },
        ask: @escaping (FriendChapterLink) async throws -> FriendAskOutcome = { _ in throw FriendNotAsked.leadsNowhere }
    ) -> FriendChaptersTools {
        FriendChaptersTools(
            canAsk: true, read: read, requests: { [notes] in try notes!.all() }, forget: { [notes] in try notes!.forget($0) },
            open: open, accept: open, ask: ask, picture: { _, _ in nil }
        )
    }

    private var card: FriendShelfCard {
        FriendShelfCard(zone: hers, title: "Kyoto", photos: 1, cover: nil, people: [], isMine: false, someoneAsks: false)
    }

    func testAFailedReadIsNotAnEmptyList() async {
        let model = FriendChaptersModel()
        var answer: Result<FriendShelfRead, FriendReadFailure> = .success(FriendShelfRead(cards: [card], isWhole: true))
        model.use(tools(read: { _ in try answer.get() }))
        XCTAssertFalse(model.isWhole)
        XCTAssertFalse(model.mayMissSome, "Nothing was read yet")
        await model.refresh()
        XCTAssertTrue(model.isWhole)
        answer = .failure(.wait(seconds: 1))
        await model.refresh()
        XCTAssertEqual(model.cards.map(\.title), ["Kyoto"])
        XCTAssertTrue(model.mayMissSome)
        XCTAssertFalse(model.isWhole)
    }

    /// "No approval seen yet" is said only by a whole read that was asked for.
    func testNoApprovalIsOnlySaidAfterAWholeRead() async throws {
        let note = FriendRequestNote(id: "a", askedAt: Date(timeIntervalSince1970: 1000), isConfirmed: true)
        try notes.save(note)
        let model = FriendChaptersModel()
        var answer: Result<FriendShelfRead, FriendReadFailure> = .success(FriendShelfRead(cards: [], isWhole: true))
        model.use(tools(read: { _ in try answer.get() }))
        await model.refresh()
        XCTAssertFalse(model.isUnapproved(note), "Nobody asked")
        for failed in [.failure(.wait(seconds: 1)), .success(FriendShelfRead(cards: [], isWhole: false))] as [Result<FriendShelfRead, FriendReadFailure>] {
            answer = failed
            await model.check(note)
            XCTAssertFalse(model.isUnapproved(note), "\(failed)")
        }
        answer = .success(FriendShelfRead(cards: [], isWhole: true))
        await model.check(note)
        XCTAssertTrue(model.isUnapproved(note))
        await model.refresh()
        XCTAssertTrue(model.isUnapproved(note), "Still true after another look")
        // The same link, asked again.
        XCTAssertFalse(model.isUnapproved(FriendRequestNote(id: "a", askedAt: Date(timeIntervalSince1970: 2000), isConfirmed: true)))
        answer = .failure(.wait(seconds: 1))
        await model.refresh()
        XCTAssertFalse(model.isUnapproved(note), "The last read saw nothing")
        answer = .success(FriendShelfRead(cards: [], isWhole: true))
        await model.check(note)
        model.use(tools())
        XCTAssertFalse(model.isUnapproved(note), "Of another account")
    }

    func testNothingOfTheLastAccountArrives() async {
        let model = FriendChaptersModel()
        model.use(tools(read: { [card] _ in
            model.use(nil)
            return FriendShelfRead(cards: [card], isWhole: true)
        }))
        await model.refresh()
        XCTAssertEqual(model.cards, [])
        XCTAssertFalse(model.isReady)
        XCTAssertFalse(model.isReading)
    }

    /// The pages show nothing until the model is ready: they have to hear of it.
    func testThePagesHearThatSomebodyIsSignedIn() {
        let model = FriendChaptersModel()
        nonisolated(unsafe) var heard = 0
        withObservationTracking { _ = model.isReady } onChange: { heard += 1 }
        model.use(tools())
        XCTAssertEqual(heard, 1)
        XCTAssertTrue(model.isReady)
    }

    func testWhatIsNotALinkIsNeverSent() async {
        let model = FriendChaptersModel()
        model.use(tools(ask: { _ in XCTFail("Sent"); return .outdated }))
        let step = await model.askToJoin("https://example.com/abc")
        XCTAssertEqual(step, .stay)
        XCTAssertEqual(model.notice, .notALink)
    }

    func testASecondTapSendsNothing() async {
        let model = FriendChaptersModel()
        let text = link.url.absoluteString
        var asked = 0
        model.use(tools(ask: { _ in
            asked += 1
            if asked == 1 {
                let second = await model.askToJoin(text)
                XCTAssertEqual(second, .stay)
            }
            return .submitted(FriendRequestNote(id: "a", askedAt: Date(), isConfirmed: true))
        }))
        let step = await model.askToJoin(text)
        XCTAssertEqual(step, .asked)
        XCTAssertEqual(asked, 1)
        XCTAssertFalse(model.isJoining)
    }

    func testEveryAnswerHasItsOwnStep() async {
        let model = FriendChaptersModel()
        let cases: [(any Error, FriendChaptersModel.JoinStep, FriendChaptersModel.JoinNotice?)] = [
            (FriendNotAsked.meaning(.isIn(hers)), .isIn, nil),
            (FriendNotAsked.meaning(.own(mine)), .isIn, nil),
            (FriendNotAsked.meaning(.invited(hers)), .mayAccept(link), nil),
            (FriendNotAsked.meaning(.newerVersion), .stay, .newerVersion),
            (FriendNotAsked.meaning(.somethingElse), .stay, .notALink),
            (FriendNotAsked.leadsNowhere, .stay, .leadsNowhere),
            (FriendSendTrouble.wait(seconds: 1), .stay, .offline),
            (FriendNotAsked.wrongAccount, .stay, .failed),
        ]
        for (error, step, notice) in cases {
            model.use(tools(ask: { _ in throw error }))
            let told = await model.askToJoin(link.url.absoluteString)
            XCTAssertEqual(told, step, "\(error)")
            XCTAssertEqual(model.notice, notice, "\(error)")
        }
        for (entry, step, notice) in [
            (FriendEntry.canAsk, .stay, nil), (.mayAccept(hers), .mayAccept(link), nil), (.own(mine), .isIn, nil),
            (.leadsNowhere, .stay, .leadsNowhere), (.notKnown(why: nil), .stay, .failed), (.notKnown(why: .wait(seconds: 1)), .stay, .offline),
        ] as [(FriendEntry, FriendChaptersModel.JoinStep, FriendChaptersModel.JoinNotice?)] {
            model.use(tools(open: { _ in entry }))
            let told = await model.look(at: link)
            XCTAssertEqual(told, step, "\(entry)")
            XCTAssertEqual(model.notice, notice, "\(entry)")
        }
    }
}
