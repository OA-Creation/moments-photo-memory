import Foundation
import XCTest
@testable import MomentsCore

/// Photos go into a chapter only when the person says so, once; the page says
/// only what is known, and whoever was interrupted learns what became of it.
@MainActor
final class FriendAddFlowTests: XCTestCase {
    private typealias Server = FriendTestServer
    private static let zoneName = "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE"
    private let anna = "_anna", starter = "_starter"
    private var root: URL!
    private var server: Server!
    private var cloud: FriendTestCloud!
    private var sender: FriendSender<FriendTestCloud, FriendTestCloud>!
    private var memory = MyWritingMemory()
    private var isPageOffline = false
    /// By place in the selection; without an entry it can't be loaded.
    private var copies: [Int: FriendAddTools.Copy] = [:]
    private var prepared: [[Int]] = []
    /// Runs while the copies are made.
    private var meanwhile: () async -> Void = {}
    /// Handed over as files, and how often they were taken back.
    private var lent: [[Int]] = [], returned = 0

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("FriendAddFlowTests-\(UUID().uuidString)")
        server = Server(owner: starter, members: [anna])
        for person in [starter, anna] { write(.admitted(), of: person) }
        cloud = FriendTestCloud(server, me: anna)
        restart()
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    // MARK: Helpers

    private func write(_ writing: FriendWriting, of person: String) {
        let name = FriendRecordName.writer(account: person, zoneName: Self.zoneName)
        server.send(.init(sender: starter, saves: [
            .init(type: "Trip", name: name, tag: server.contents[name]?.tag, fields: ["name": .string(writing.stored)])
        ]))
    }

    /// Also as if the app was ended and opened again.
    private func restart(as person: String? = nil) {
        let person = person ?? cloud.me
        cloud.me = person
        memory = MyWritingMemory()
        sender = FriendSender(
            zone: FriendChapterZone(
                zoneName: Self.zoneName, zoneOwnerName: starter, database: person == starter ? .privateDatabase : .sharedDatabase
            )!,
            account: person, journal: FriendJournal(root: root.appendingPathComponent("journal"), accountID: person),
            writing: MyWriting(root: root.appendingPathComponent("words"), accountID: person, memory: memory), source: cloud, sink: cloud
        )
    }

    private func open() async throws -> FriendReadingModel {
        let sender = sender!
        let model = FriendReadingModel(
            card: FriendShelfCard(zone: sender.zone, title: "Card", photos: 1, cover: nil, people: [], isMine: false, someoneAsks: false),
            tools: FriendReadingTools(
                read: {
                    if self.isPageOffline { throw FriendReadFailure.wait(seconds: 0) }
                    return try await sender.read().reading
                }, names: { [:] }, picture: { _ in nil }, keepOnly: { _ in }, close: {}, sender: sender
            )
        )
        await model.refresh()
        try await rest(model)
        return model
    }

    private func rest(_ model: FriendReadingModel) async throws {
        try await wait(until: "the page has done its work") {
            model.writing?.isWorking != true && model.adding?.isWorking != true && !model.isReading
        }
    }

    private func pick(_ model: FriendReadingModel, _ times: [String?], bytes: Int = 1_000_000) async throws -> FriendAddFlow {
        copies = Dictionary(uniqueKeysWithValues: times.enumerated().map {
            ($0.offset, .init(bytes: bytes, time: $0.element.map(FriendPhotoTime.taken) ?? .undated(added: "20261229T100000")))
        })
        return try await start(model, times.count)
    }

    private func start(_ model: FriendReadingModel, _ count: Int) async throws -> FriendAddFlow {
        model.startAdding(count, tools: tools)
        let flow = try XCTUnwrap(model.adding)
        try await wait(until: "the copies are made") { if case .preparing = flow.page { flow.isDone } else { !flow.isWorking } }
        return flow
    }

    private var tools: FriendAddTools {
        FriendAddTools(
            prepare: { wanted, progress in
                self.prepared.append(wanted)
                progress(1)
                await self.meanwhile()
                try Task.checkCancellation()
                return self.copies.filter { wanted.contains($0.key) }
            },
            lend: { photos, work in
                self.lent.append(photos)
                defer { self.returned += 1 }
                return try await work(photos.map {
                    let copy = self.copies[$0]!
                    return .init(libraryID: nil, time: copy.time, picture: .init(sha256: "\($0)", byteCount: copy.bytes, pixelWidth: 1, pixelHeight: 1))
                })
            }
        )
    }

    /// The photos that iCloud has.
    private var there: Int { server.contents.values.count { $0.record.type == "PreviewAsset" } }

    /// Requests with photos in them.
    private var posts: Int { cloud.sent.count { $0.contains { $0.type == "PreviewAsset" } } }

    private func shown(_ model: FriendReadingModel) -> Int { model.page?.photoCount ?? -1 }

    // MARK: What goes

    func testNothingGoesBeforeThePersonSaysSo() async throws {
        let model = try await open()
        XCTAssertEqual(model.writing?.mayAddPhotos, true)
        let flow = try await pick(model, ["20261130T100000", nil, "20261129T233000"])
        XCTAssertEqual(flow.page, .confirm)
        XCTAssertEqual(flow.round?.photos, [0, 1, 2])
        XCTAssertEqual(flow.round?.bytes, 3_000_000)
        XCTAssertEqual(flow.round?.days?.count, 2)
        XCTAssertEqual(flow.round?.undated, 1)
        XCTAssertEqual(model.writing?.mayAddPhotos, false, "Never two of them")
        XCTAssertEqual(cloud.sent.count, 0)

        await flow.add()
        try await rest(model)
        XCTAssertEqual(there, 3)
        XCTAssertNil(model.adding)
        XCTAssertTrue(flow.isDone)
        XCTAssertEqual(shown(model), 3)
        XCTAssertEqual(model.arrived?.time, .taken("20261129T233000"), "The first as the chapter orders them")
        XCTAssertEqual(returned, lent.count)
        let sent = try XCTUnwrap(cloud.sent.first)
        for save in sent where save.type == "PreviewAsset" { XCTAssertEqual(Array(save.fields.keys), ["preview"]) }
    }

    func testAddedPhotosShowWithoutAnotherRead() async throws {
        let model = try await open()
        let flow = try await pick(model, ["20261130T100000"])
        isPageOffline = true
        await flow.add()
        try await rest(model)
        XCTAssertEqual(shown(model), 1)
        XCTAssertNil(model.adding)
    }

    func testMoreThanOneStepHoldsWaitsForAnotherYes() async throws {
        let model = try await open()
        let flow = try await pick(model, Array(repeating: "20261130T100000", count: 5), bytes: 15_000_000)
        XCTAssertEqual(flow.round?.photos, [0, 1])
        XCTAssertEqual(flow.left, 3)
        await flow.add()
        XCTAssertEqual(flow.page, .confirm)
        XCTAssertTrue(flow.hasLanded)
        XCTAssertEqual(flow.round?.photos, [2, 3])
        XCTAssertEqual(flow.left, 1)
        try await rest(model)
        XCTAssertEqual(there, 2, "The next round went by itself")
        flow.cancel()
        XCTAssertNil(model.adding)
        XCTAssertNotNil(model.arrived)
        XCTAssertEqual(there, 2)
    }

    func testPhotosThatCannotBeLoadedStayOutAndAreCounted() async throws {
        let model = try await open()
        copies = [1: .init(bytes: 1, time: .taken("20261130T100000"))]
        var flow = try await start(model, 3)
        XCTAssertEqual(flow.failed, [0, 2])
        XCTAssertEqual(flow.round?.photos, [1])
        flow.cancel()

        copies = [:]
        flow = try await start(model, 2)
        XCTAssertEqual(flow.page, .notAdded)
        XCTAssertNil(flow.round)
        XCTAssertTrue(flow.mayTryAgain)
        copies = [0: .init(bytes: 1, time: .taken("20261130T100000"))]
        await flow.tryAgain()
        XCTAssertEqual(flow.page, .confirm)
        XCTAssertEqual(cloud.sent.count, 0)
    }

    func testCancelWhileGettingReadyGoesBackToTheChapter() async throws {
        let model = try await open()
        copies = [0: .init(bytes: 1, time: .taken("20261130T100000"))]
        meanwhile = { model.adding?.cancel() }
        model.startAdding(1, tools: tools)
        try await wait(until: "the page is gone") { model.adding == nil }
        XCTAssertEqual(model.writing?.mayAddPhotos, true)
        XCTAssertEqual(cloud.sent.count, 0)
        XCTAssertNil(model.writing?.photoNotice)
    }

    // MARK: What can go wrong

    func testOfflineNothingWasSentAndTheSamePhotosCanGoAgain() async throws {
        let model = try await open()
        let flow = try await pick(model, ["20261130T100000"])
        server.isReachable = false
        await flow.add()
        XCTAssertEqual(flow.page, .notAdded)
        XCTAssertTrue(flow.wasNever)
        XCTAssertEqual(flow.trouble, .wait(seconds: 0))
        XCTAssertEqual(posts, 0)
        server.isReachable = true
        try await rest(model)
        XCTAssertTrue(flow.mayTryAgain)
        await flow.tryAgain()
        XCTAssertEqual(there, 1)
        XCTAssertEqual(prepared.count, 1)
        XCTAssertNil(model.adding)
    }

    func testAFullICloudIsSaidAndThePhotosStaySelected() async throws {
        let model = try await open()
        let flow = try await pick(model, ["20261130T100000", "20261130T110000"])
        cloud.answering = { _ in
            var answer = FriendAnswer(records: [:], whole: nil)
            for save in self.cloud.sent.last ?? [] { answer.records[save.name] = .refused(.storageFull) }
            return answer
        }
        cloud.deliveries = [.never]
        await flow.add()
        XCTAssertEqual(flow.page, .notAdded)
        XCTAssertEqual(flow.trouble, .storageFull)
        XCTAssertEqual(flow.round?.photos.count, 2)
        XCTAssertNil(model.writing?.photoNotice, "The open page says it")
    }

    func testWithoutAnAnswerItLooksAndNeverSendsTwice() async throws {
        let model = try await open()
        let flow = try await pick(model, ["20261130T100000"])
        cloud.deliveries = [.answerLost]
        cloud.meanwhile = { self.server.isReachable = false }
        await flow.add()
        XCTAssertEqual(flow.page, .notKnown)
        XCTAssertFalse(flow.mayTryAgain)
        try await rest(model)
        await flow.tryAgain()
        XCTAssertEqual(posts, 1)
        cloud.meanwhile = {}
        await flow.check()
        XCTAssertEqual(flow.page, .notKnown)
        server.isReachable = true
        await flow.check()
        XCTAssertNil(model.adding)
        XCTAssertEqual(posts, 1)
        try await rest(model)
        XCTAssertEqual(shown(model), 1)
    }

    func testCalledOffItSaysWhatBecameOfIt() async throws {
        let model = try await open()
        var flow = try await pick(model, ["20261130T100000"])
        cloud.deliveries = [.never]
        cloud.meanwhile = { [flow] in if flow.page == .sending { flow.cancel() }; self.cloud.meanwhile = {} }
        await flow.add()
        XCTAssertEqual(flow.page, .confirm, "None of it is there, and it can go again")
        XCTAssertEqual(there, 0)
        flow.cancel()

        flow = try await pick(model, ["20261130T100000"])
        cloud.deliveries = [.answerLost]
        cloud.meanwhile = { [flow] in flow.cancel(); self.cloud.meanwhile = {} }
        await flow.add()
        XCTAssertNil(model.adding, "It was there already")
        try await rest(model)
        XCTAssertEqual(shown(model), 1)
        XCTAssertNil(model.writing?.photoNotice)
    }

    func testWhoeverLeavesWhileItIsCalledOffFindsItInTheChapter() async throws {
        let model = try await open()
        let flow = try await pick(model, ["20261130T100000", "20261130T110000"])
        cloud.deliveries = [.never]
        cloud.meanwhile = { [flow] in flow.cancel(); flow.cancel(); self.cloud.meanwhile = {} }
        await flow.add()
        XCTAssertNil(model.adding)
        try await rest(model)
        XCTAssertEqual(model.writing?.photoNotice, .init(count: 2, state: .notAdded))
        XCTAssertEqual(model.writing?.mayAddPhotos, true)
        model.writing?.hidePhotoNotice()
        XCTAssertNil(model.writing?.photoNotice)
    }

    func testRemovedMeanwhileNothingGoesAndNoOtherTryIsOffered() async throws {
        let model = try await open()
        let flow = try await pick(model, ["20261130T100000"])
        let name = FriendRecordName.writer(account: anna, zoneName: Self.zoneName)
        let open = FriendWriting.admitted()
        write(open.after(.remove, by: starter, writer: anna, starter: starter) ?? open, of: anna)
        XCTAssertNotNil(server.contents[name])
        await flow.add()
        try await rest(model)
        XCTAssertEqual(posts, 0)
        XCTAssertEqual(flow.page, .notAdded)
        XCTAssertFalse(flow.mayTryAgain)
    }

    func testAChapterThatClosedTakesThePageAlong() async throws {
        let model = try await open()
        let flow = try await pick(model, ["20261130T100000"])
        server.stop()
        await flow.add()
        try await wait(until: "the chapter is gone") { model.isGone }
        XCTAssertEqual(posts, 0)
        // As the host does.
        model.close()
        XCTAssertNil(model.adding)
        XCTAssertTrue(flow.isDone)
        model.startAdding(1, tools: tools)
        XCTAssertNil(model.adding)
    }

    func testAnotherAccountMeanwhileGetsNothing() async throws {
        let model = try await open()
        let flow = try await pick(model, ["20261130T100000"])
        cloud.me = starter
        await flow.add()
        XCTAssertEqual(posts, 0)
        XCTAssertEqual(flow.page, .notAdded)
    }

    // MARK: Interrupted

    /// The app ends while the photos are on their way.
    private func interrupt(_ delivery: Server.Delivery, photos: Int = 2) async throws {
        let model = try await open()
        let flow = try await pick(model, Array(repeating: "20261130T100000", count: photos))
        cloud.deliveries = [delivery]
        cloud.meanwhile = { self.server.isReachable = false }
        await flow.add()
        XCTAssertEqual(flow.page, .notKnown)
        cloud.meanwhile = {}
        model.close()
        restart()
    }

    func testAfterARestartPhotosThatArrivedAreJustThere() async throws {
        try await interrupt(.answerLost)
        server.isReachable = true
        let model = try await open()
        XCTAssertEqual(shown(model), 2)
        XCTAssertNil(model.writing?.photoNotice)
        XCTAssertEqual(model.writing?.mayAddPhotos, true)
        XCTAssertEqual(posts, 1)
    }

    func testAfterARestartPhotosThatDidNotArriveAreNamedUntilHidden() async throws {
        try await interrupt(.never)
        server.isReachable = true
        var model = try await open()
        XCTAssertEqual(model.writing?.photoNotice, .init(count: 2, state: .notAdded))
        XCTAssertEqual(posts, 1, "Nothing goes by itself")
        model.close()
        model = try await open()
        XCTAssertEqual(model.writing?.photoNotice?.count, 2, "Closing the chapter doesn't hide it")
        model.writing?.hidePhotoNotice()
        XCTAssertNil(model.writing?.photoNotice)
    }

    func testAfterARestartOfflineItIsNotKnownAndNoMoreCanBeAdded() async throws {
        try await interrupt(.answerLost)
        isPageOffline = true
        let model = try await open()
        XCTAssertNil(model.page)
        XCTAssertEqual(model.writing?.photoNotice, .init(count: 2, state: .unanswered))
        XCTAssertEqual(model.writing?.mayAddPhotos, false)
        isPageOffline = false
        await model.refresh()
        try await rest(model)
        XCTAssertEqual(model.writing?.photoNotice, .init(count: 2, state: .unanswered))
        XCTAssertEqual(model.writing?.mayAddPhotos, false, "They could be added twice")
        server.isReachable = true
        await model.writing?.check()
        XCTAssertNil(model.writing?.photoNotice)
        XCTAssertEqual(shown(model), 2)
        XCTAssertEqual(posts, 1)
    }

    func testTheListOfChaptersPassesOnWhatItFoundOut() async throws {
        restart(as: starter)
        try await interrupt(.never)
        server.isReachable = true
        let sender = sender!, cloud = cloud!
        let own = try XCTUnwrap(FriendOwnChapter(
            zone: sender.zone, account: starter, journal: sender.journal, source: { _ in cloud }, host: { _ in cloud },
            sender: { _ in sender }, link: { _ in nil }
        ))
        await own.finishInterrupted()
        XCTAssertEqual(try sender.notes(), [])
        restart(as: starter)
        let model = try await open()
        XCTAssertEqual(model.writing?.photoNotice, .init(count: 2, state: .notAdded))
    }

    /// The chapter's own look settles it while the page still says that it
    /// isn't known.
    func testWhatTheChapterFindsOutBehindTheOpenPageIsTold() async throws {
        let model = try await open()
        let flow = try await pick(model, ["20261130T100000"])
        cloud.deliveries = [.never]
        cloud.meanwhile = { self.server.isReachable = false }
        await flow.add()
        XCTAssertEqual(flow.page, .notKnown)
        try await rest(model)
        cloud.meanwhile = {}
        server.isReachable = true
        await model.writing?.check()
        XCTAssertEqual(try sender.notes(), [])
        flow.cancel()
        XCTAssertNil(model.adding)
        XCTAssertEqual(model.writing?.photoNotice, .init(count: 1, state: .notAdded))
    }

    func testWhatThePageSaidItselfIsNotToldAgain() async throws {
        let model = try await open()
        let flow = try await pick(model, ["20261130T100000"])
        cloud.deliveries = [.never]
        await flow.add()
        XCTAssertEqual(flow.page, .notAdded)
        await flow.tryAgain()
        XCTAssertNil(model.adding)
        try await rest(model)
        XCTAssertEqual(there, 1)
        XCTAssertNil(model.writing?.photoNotice)

        let second = try await pick(model, ["20261130T100000"])
        cloud.deliveries = [.never]
        await second.add()
        XCTAssertEqual(second.page, .notAdded)
        second.cancel()
        XCTAssertNil(model.writing?.photoNotice)
    }

    func testOtherPhotosDoNotHideThoseThatDidNotArrive() async throws {
        try await interrupt(.never)
        server.isReachable = true
        let model = try await open()
        let flow = try await pick(model, ["20261201T100000"])
        await flow.add()
        XCTAssertNil(model.adding)
        try await rest(model)
        XCTAssertEqual(there, 1)
        XCTAssertEqual(model.writing?.photoNotice, .init(count: 2, state: .notAdded))
    }

    func testPhotosThatDidNotArriveAreStillNamedAfterAnotherRestart() async throws {
        try await interrupt(.never)
        server.isReachable = true
        var model = try await open()
        XCTAssertEqual(model.writing?.photoNotice, .init(count: 2, state: .notAdded))
        model.close()
        restart()
        model = try await open()
        XCTAssertEqual(model.writing?.photoNotice, .init(count: 2, state: .notAdded))
        model.writing?.hidePhotoNotice()
        model.close()
        restart()
        model = try await open()
        XCTAssertNil(model.writing?.photoNotice)
    }

    func testLeavingInTheMiddleIsStillToldAfterARestart() async throws {
        var model = try await open()
        let flow = try await pick(model, ["20261130T100000", "20261130T110000"])
        cloud.deliveries = [.never]
        cloud.meanwhile = { [flow] in flow.cancel(); flow.cancel(); self.cloud.meanwhile = {} }
        await flow.add()
        try await rest(model)
        model.close()
        restart()
        model = try await open()
        XCTAssertEqual(model.writing?.photoNotice, .init(count: 2, state: .notAdded))
    }

    func testWordsAreNotMixedUpWithPhotos() async throws {
        let model = try await open()
        let field = try XCTUnwrap(model.writing?.newWords(at: nil))
        field.text = "Hello"
        let sending = field.send()
        let flow = try await pick(model, ["20261130T100000"])
        await flow.add()
        await sending?.value
        try await rest(model)
        XCTAssertEqual(there, 1)
        XCTAssertEqual(model.page?.opening.map(\.text), ["Hello"])
        XCTAssertNil(model.adding)
        XCTAssertNil(model.writing?.photoNotice)
    }
}
