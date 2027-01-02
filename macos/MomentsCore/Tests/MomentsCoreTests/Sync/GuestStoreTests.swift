import Foundation
import XCTest
@testable import MomentsCore

/// Cases of a guest's store and the projection that random days meet too
/// seldom, or can't tell apart.
final class GuestStoreTests: XCTestCase {
    private typealias F = SyncFixtures
    private let accounts = SyncAccountMap(currentAccountID: SyncFixtures.ownerAccount, partnerAccountID: SyncFixtures.partnerAccount)
    private let naming = GuestNaming(
        seal: { $0.type.rawValue + "/" + $0.id },
        open: { name in
            let parts = name.split(separator: "/", maxSplits: 1).map(String.init)
            return SyncRecordType(rawValue: parts[0]).map { SyncRecordKey($0, parts[1]) }
        }
    )
    private var folder: URL!

    override func setUp() { folder = F.temporaryFolder() }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func store(owner: Bool = true) throws -> GuestStore {
        try GuestStore(folder: folder, account: owner ? "me" : "x", zone: "z", naming: owner ? naming : nil)
    }

    /// A shared chapter with one photo and words on it.
    private func ownZone() -> ConfirmedOwnZone {
        var own = ConfirmedOwnZone()
        var chapters = GuestChapters()
        chapters.set("t1", shared: true, at: F.t0)
        own.chapters["z"] = chapters
        own.confirm(.init(F.trip("t1")))
        var photo: SyncRecord = F.media("m1", trip: "t1", place: "p1")
        photo["ownerAccountID"] = .string(SyncAccountMap.localAlias)
        own.confirm(.init(photo))
        own.confirm(.init(F.place("p1", name: "Place")))
        confirm(F.memory("w1", media: "m1", text: "words"), in: &own)
        return own
    }

    private func confirm(_ record: SyncRecord, in own: inout ConfirmedOwnZone) {
        let rows = own.rows
        own.confirm(.init(record, mark: OnMineMark.written(record, .typed, before: nil, accounts: accounts) { rows[$0] }))
    }

    private func projection(_ own: ConfirmedOwnZone) -> Projection? { Projection(of: own, for: "z", accounts: accounts, naming: naming) }

    private func name(_ type: SyncRecordType, _ id: String) -> GuestName { naming.name(SyncRecordKey(type, id)) }

    /// Sends and takes out all of a plan.
    private func carryOut(_ plan: GuestStore.Plan, _ store: GuestStore) {
        plan.takeOut.forEach(store.tookOut)
        for row in plan.send { store.sent(row.record, tag: Data("1".utf8)) }
    }

    func testAMissingRecordIsAskedForAndNeverTakenOut() throws {
        let store = try store()
        let own: ConfirmedOwnZone = ownZone()
        carryOut(store.plan(projection(own)), store)
        XCTAssertEqual(store.records.count, 5)

        var damaged = ConfirmedOwnZone()
        damaged.chapters = own.chapters
        for row in own.rows.values where row.record.type != .mediaItem { damaged.confirm(row) }
        let plan: GuestStore.Plan = store.plan(projection(damaged))
        XCTAssertEqual(plan.takeOut, [])
        XCTAssertEqual(plan.ask, [SyncRecordKey(.mediaItem, "m1")])

        damaged.confirmGone(SyncRecordKey(.mediaItem, "m1"))
        XCTAssertEqual(Set(store.plan(projection(damaged)).takeOut), Set([
            name(.mediaItem, "m1"), name(.previewAsset, "m1"), name(.memory, "w1"), name(.place, "p1")
        ]))
    }

    func testTheZoneWaitsWhileTheOwnZoneCantAnswerButHandTakeOutsGo() throws {
        let store = try store()
        var own: ConfirmedOwnZone = ownZone()
        carryOut(store.plan(projection(own)), store)
        own.isBeingRebuilt = true
        XCTAssertNil(projection(own))
        XCTAssertEqual(store.plan(nil), GuestStore.Plan())
        store.noteDeleted(SyncRecordKey(.mediaItem, "m1"))
        XCTAssertEqual(store.plan(nil).takeOut.count, 3, "photo, picture, words")
        own.isBeingRebuilt = false
        own.chapters = [:]
        XCTAssertNil(projection(own), "chapters not known")
    }

    func testNothingOfAPhotoTakenOutByHandIsSentNotEvenItsPlace() throws {
        let store = try store()
        store.noteDeleted(SyncRecordKey(.mediaItem, "m1"))
        XCTAssertEqual(store.plan(projection(ownZone())).send.map(\.record.name), [name(.trip, "t1")])
    }

    func testWhatAnotherDeviceTookOutWaitsForANewerVersion() throws {
        let store = try store()
        var own: ConfirmedOwnZone = ownZone()
        carryOut(store.plan(projection(own)), store)
        store.receive([.gone(name(.memory, "w1"))], token: nil)
        XCTAssertEqual(store.plan(projection(own)).send, [])
        try store.save()
        XCTAssertEqual(try self.store().plan(projection(own)).send, [], "after a relaunch too")
        confirm(F.memory("w1", media: "m1", text: "new words", at: 9), in: &own)
        XCTAssertEqual(store.plan(projection(own)).send.map(\.record.name), [name(.memory, "w1")])
    }

    func testAnUnreadableFileIsKeptAndNeverReadAsEmpty() throws {
        let first = try store()
        carryOut(first.plan(projection(ownZone())), first)
        try first.save()
        let file: URL = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
        try Data("not a store".utf8).write(to: file)
        let second = try store()
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(second.setAside)), Data("not a store".utf8))
        XCTAssertNil(second.token, "the zone is read from its beginning")
    }

    func testAStoreTakesOnlyWhatBelongsInItsZone() throws {
        let store = try store()
        carryOut(store.plan(projection(ownZone())), store)
        let photo: GuestName = name(.mediaItem, "m1")
        XCTAssertThrowsError(try store.write(.words(photo: photo, text: "mine", writtenAt: nil), id: "1", at: F.t0)) {
            XCTAssertEqual($0 as? GuestStore.Refusal, .belongsInTheLibrary)
        }
        XCTAssertThrowsError(try store.write(.words(photo: GuestName(.made, "elsewhere"), text: "", writtenAt: nil), id: "1", at: F.t0)) {
            XCTAssertEqual($0 as? GuestStore.Refusal, .notInThisZone)
        }
        let theirs = GuestRecord(name: GuestName(.made, "2"), content: .words(photo: photo, text: "theirs", writtenAt: nil), made: .init(by: "x", at: F.t0))
        store.receive([.saved(theirs, tag: Data("2".utf8))], token: nil)
        XCTAssertThrowsError(try store.delete(theirs.name)) { XCTAssertEqual($0 as? GuestStore.Refusal, .notOnesOwn) }
        try store.write(.reply(words: theirs.name, parent: nil, text: "to theirs", writtenAt: nil), id: "3", at: F.t0)
        store.close()
        XCTAssertEqual(store.plan(projection(ownZone())), GuestStore.Plan())
    }

    func testWhenTwoOwnDevicesChangeTheSameWordsTheEarlierOnesAreKept() throws {
        let store = try store(owner: false)
        let chapter = GuestRecord(name: GuestName(.owner, "t"), content: .chapter(name: "", start: nil, end: nil), made: nil)
        store.receive([.saved(chapter, tag: Data())], token: nil)
        let photo = try store.write(.photo(GuestPhoto(chapter: chapter.name)), id: "p", at: F.t0)
        store.sent(photo, tag: Data())
        let here = try store.write(.words(photo: photo.name, text: "here", writtenAt: nil), id: "w", at: F.at(1))
        let there = GuestRecord(name: here.name, content: .words(photo: photo.name, text: "there", writtenAt: nil), made: .init(by: "x", at: F.at(2)))
        store.receive([.saved(there, tag: Data())], token: nil)
        XCTAssertEqual(store.records[here.name], there)
        XCTAssertEqual(store.older, [here])
        XCTAssertEqual(store.plan(nil).send, [])
    }

    func testLongAndCircularRepliesComeToAnEnd() throws {
        var own: ConfirmedOwnZone = ownZone()
        for index in 0 ..< 3_000 {
            confirm(F.comment("c\(index)", memory: "w1", parent: index == 0 ? nil : "c\(index - 1)", text: "\(index)"), in: &own)
        }
        XCTAssertEqual(projection(own)?.records.count, 3_005)
        let marks = own.rows
        for (id, parent) in [("a", "b"), ("b", "a")] {
            let reply: SyncRecord = F.comment(id, memory: "w1", parent: parent, text: id)
            let mark = OnMineMark.written(reply, .typed, before: nil, accounts: accounts) { $0.type == .comment ? marks[SyncRecordKey(.comment, "c0")] : marks[$0] }
            XCTAssertNotNil(mark)
            own.confirm(.init(reply, mark: mark))
        }
        XCTAssertEqual(projection(own)?.records.count, 3_005)
    }
}
