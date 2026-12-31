import XCTest
@testable import MomentsCore

/// A chapter on the test server, and the starter's page of its people.
@MainActor
class FriendPeopleTestCase: XCTestCase {
    typealias Server = FriendTestServer
    let starter = "_starter", anna = "_anna", ben = "_ben"
    let zone = FriendChapterZone(zoneOwnerName: "_starter")!
    var root: URL!
    var server: Server!
    var cloud: FriendTestCloud!
    var memory = MyWritingMemory()
    var writing: MyWriting!
    var model: FriendPeopleModel!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("FriendPeopleModelTests-\(UUID().uuidString)")
        server = Server(owner: starter, members: [anna])
        put(starter, .admitted())
        put(anna, .admitted())
        server.allowRequests()
        cloud = FriendTestCloud(server, me: starter)
        open()
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    // MARK: Helpers

    func journal(_ person: String, _ device: String) -> FriendJournal {
        FriendJournal(root: root.appendingPathComponent(device), accountID: person)
    }

    func door(_ cloud: FriendTestCloud, device: String) -> FriendStarterCloudDoor<FriendTestCloud, FriendTestCloud, FriendTestCloud> {
        FriendStarterCloudDoor(zone: zone, account: starter, journal: journal(starter, device), source: cloud, cloud: cloud, sink: cloud)
    }

    /// The app starts.
    func open() {
        memory = MyWritingMemory()
        writing = MyWriting(root: root.appendingPathComponent("words"), accountID: starter, memory: memory)
        model = FriendPeopleModel(zone: zone, account: starter, door: door(cloud, device: "mac"), writing: writing)
    }

    func recordName(_ person: String) -> String { FriendRecordName.writer(account: person, zoneName: zone.zoneName) }

    func put(_ person: String, _ writing: FriendWriting?) {
        let name = recordName(person)
        server.send(.init(sender: starter, saves: [
            .init(type: "Trip", name: name, tag: server.contents[name]?.tag, fields: ["name": .string(writing?.stored ?? "damaged")])
        ]))
    }

    func state(_ person: String) -> FriendWriting.State? {
        guard let text = server.contents[recordName(person)]?.record.fields["name"]?.stringValue,
              case .known(let writing) = FriendWriting.read(text) else { return nil }
        return writing.state
    }

    func zone(_ person: String) -> FriendChapterZone {
        FriendChapterZone(
            zoneName: zone.zoneName, zoneOwnerName: starter, database: person == starter ? .privateDatabase : .sharedDatabase
        )!
    }

    func post(_ person: String, photos: Int) async throws {
        let cloud = FriendTestCloud(server, me: person)
        let sender = FriendSender(
            zone: zone(person), account: person, journal: journal(person, "theirs"),
            writing: MyWriting(root: root.appendingPathComponent("theirs"), accountID: person, memory: MyWritingMemory()), source: cloud, sink: cloud
        )
        let seen = try await sender.read()
        let ids = FriendPhotoID.newGroup(
            Array(repeating: .undated(added: nil), count: photos), period: try XCTUnwrap(seen.reading.writers[person]?.period)
        )
        let picture = SyncAssetRef(sha256: "h", byteCount: 1, pixelWidth: 1, pixelHeight: 1)
        let outcome = try await sender.post(FriendPost(photos: ids.map { .init(id: $0, picture: picture) }, words: []), seen: seen)
        guard case .added = outcome else { return XCTFail("\(outcome)") }
    }

    func photos(of person: String) -> Int {
        server.contents.values.count { $0.record.type == "PreviewAsset" && $0.record.creator == person }
    }

    var asker: FriendAsker { get throws { try XCTUnwrap(model.askers.first) } }
    func person(_ account: String) throws -> FriendPeopleModel.Person { try XCTUnwrap(model.people.first { $0.id == account }) }

    func remove(_ account: String) async throws {
        model.askToRemove(try person(account))
        await model.confirm(try XCTUnwrap(model.question))
    }
}
