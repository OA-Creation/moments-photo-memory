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
}
