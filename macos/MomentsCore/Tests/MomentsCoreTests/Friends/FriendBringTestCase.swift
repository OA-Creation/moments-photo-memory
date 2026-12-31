import Foundation
import XCTest
@testable import MomentsCore

/// Anna brings what she wrote and took into Ben's chapter.
@MainActor
class FriendBringTestCase: XCTestCase {
    typealias Look = FriendPhotoMatcher.Look
    typealias Server = FriendTestServer
    static let zoneName = "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE"
    let anna = "_anna", ben = "_ben"
    /// Hashes that look nothing like each other.
    let house = "00ff00ff00ff00ff", tree = "0f0f0f0f0f0f0f0f", lake = "3333333333333333", hers = "00000fffff00000f", bens = "f0000fffff0000f0"
    var root: URL!
    var server: Server!
    var cloud: FriendTestCloud!
    var sender: FriendSender<FriendTestCloud, FriendTestCloud>!
    /// Ben's house, tree and lake.
    var there: [FriendPhotoID] = []

    // Her library.
    var library: [FriendPhotoMatcher.Own] = []
    var texts: [String: String] = [:]
    var partners: Set<String> = ["bens"]
    var videos: Set<String> = []
    var hasChapter = true
    var history = FriendChapterWords.AccountHistory.yes
    var mustAsk = false
    var isReadable = true
    var canSee = true
    var size: (String) -> Int? = { _ in 1_000 }
    var prepared: [[String]] = []
    var whilePreparing: () async -> Void = {}
    var whileAsked: () async -> Void = {}

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("FriendBringTests-\(UUID().uuidString)")
        server = Server(owner: ben, members: [anna])
        there = FriendPhotoID.newGroup([time(10), time(20), time(30)], period: FriendRecordName.newRandom())
        server.send(.init(sender: ben, saves: there.map { .init(type: "PreviewAsset", name: $0.name, tag: nil, fields: [:]) }))
        for person in [ben, anna] { admit(.admitted(), person) }
        cloud = FriendTestCloud(server, me: anna)
        library = [own("house", 10, house), own("tree", 21, tree), own("mine", 40, hers), own("bens", 50, bens)]
        texts = ["house": "Our house", "tree": "That tree", "mine": "Only mine", "bens": "His photo", "c": "All of it"]
        restart()
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    // MARK: Helpers

    func time(_ second: Int) -> FriendPhotoTime { .taken("20261129T0800\(second)") }

    func own(_ id: String, _ second: Int, _ hash: String?) -> FriendPhotoMatcher.Own {
        .init(libraryID: id, time: time(second), look: Look(hash: hash, width: 4, height: 3))
    }

    func admit(_ writing: FriendWriting, _ person: String) {
        let name = FriendRecordName.writer(account: person, zoneName: Self.zoneName)
        server.send(.init(sender: ben, saves: [
            .init(type: "Trip", name: name, tag: server.contents[name]?.tag, fields: ["name": .string(writing.stored)])
        ]))
    }

    /// Also as if the app was ended and opened again.
    func restart() {
        sender = FriendSender(
            zone: FriendChapterZone(zoneName: Self.zoneName, zoneOwnerName: ben, database: .sharedDatabase)!, account: anna,
            journal: FriendJournal(root: root.appendingPathComponent("journal"), accountID: anna),
            writing: MyWriting(root: root.appendingPathComponent("words"), accountID: anna, memory: MyWritingMemory()), source: cloud, sink: cloud
        )
    }

    func open() async throws -> FriendReadingModel {
        let sender = sender!
        let model = FriendReadingModel(
            card: FriendShelfCard(zone: sender.zone, title: "Card", photos: 1, cover: nil, people: [], isMine: false, someoneAsks: false),
            tools: FriendReadingTools(
                read: { try await sender.read().reading }, names: { [:] }, picture: { _ in nil }, keepOnly: { _ in }, close: {}, sender: sender
            )
        )
        await model.refresh()
        try await rest(model)
        return model
    }

    func rest(_ model: FriendReadingModel) async throws {
        try await wait(until: "the page has done its work") {
            model.writing?.isWorking != true && model.bringing?.isWorking != true && !model.isReading
        }
    }

    func offer() -> FriendChapterWords? {
        isReadable ? .made(photos: library.map(\.libraryID), texts: texts, partners: [], history: history, others: partners) : nil
    }

    var tools: FriendBringTools {
        FriendBringTools(
            mustAsk: { self.mustAsk ? .otherAccount : nil }, keepAnswer: { self.history = $0 ? .yes : .no },
            chapters: {
                self.hasChapter ? [
                    .init(id: "c", title: "Hers", items: self.library.map { .init(id: $0.libraryID, isVideo: self.videos.contains($0.libraryID)) }),
                    .init(id: "other", title: "Other", items: [.init(id: "else", isVideo: false)])
                ] : []
            },
            offer: { $0.id == "c" ? self.offer() : .made(photos: ["else"], texts: [:], others: ["else"]) },
            isStill: { _, offer in
                await self.whileAsked()
                return self.offer() == offer
            },
            own: { ids in self.library.filter { ids.contains($0.libraryID) } + (ids == ["else"] ? [self.own("else", 59, self.bens)] : []) },
            looks: { ids in
                let known = Dictionary(uniqueKeysWithValues: zip(self.there, [self.house, self.tree, self.lake]))
                return self.canSee ? known.filter { ids.contains($0.key) }.mapValues { Look(hash: $0, width: 4, height: 3) } : [:]
            },
            prepare: { ids, progress in
                if !ids.isEmpty { self.prepared.append(ids) }
                await self.whilePreparing()
                progress(ids.count)
                return Dictionary(uniqueKeysWithValues: ids.compactMap { id in self.size(id).map { (id, $0) } })
            },
            lend: { ids, work in
                try await work(ids.map { id in
                    .init(
                        libraryID: id, time: self.library.first { $0.libraryID == id }!.time,
                        picture: .init(sha256: id, byteCount: self.size(id) ?? 0, pixelWidth: 4, pixelHeight: 3)
                    )
                })
            }
        )
    }

    func start(_ model: FriendReadingModel) async throws -> FriendBringFlow {
        model.startBringing(tools)
        let flow = try XCTUnwrap(model.bringing)
        if flow.page == .asking { return flow }
        try await wait(until: "the chapters are listed") { flow.hasListed }
        await flow.pick("c")
        return flow
    }

    func row(_ flow: FriendBringFlow, _ id: String) -> FriendBringChoice.Row? { flow.choice?.rows.first { $0.id == id } }

    func line(_ flow: FriendBringFlow, _ id: String) -> FriendBringChoice.Line? {
        ((flow.choice?.rows.flatMap(\.lines) ?? []) + (flow.choice?.chapterLines ?? [])).first { $0.id == "w-" + id }
    }

    func reading() async throws -> FriendChapterReading { try await sender.read().reading }

    /// How many iCloud has.
    var photos: Int { server.contents.values.count { $0.record.type == "PreviewAsset" } }
    var words: [String] { server.contents.values.filter { $0.record.type == "Memory" }.compactMap { $0.record.fields["text"]?.stringValue } }

    /// Her words in the chapter, by the photo of Ben's they stand under.
    func said() async throws -> [String: FriendChapterReading.Entry.Place] {
        Dictionary(uniqueKeysWithValues: try await reading().entries.filter { $0.writer == anna }.map { ($0.text, $0.place) })
    }
}
