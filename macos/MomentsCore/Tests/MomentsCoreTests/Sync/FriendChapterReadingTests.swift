import Foundation
import XCTest
@testable import MomentsCore

final class FriendChapterReadingTests: XCTestCase {
    private let zone = "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE"
    private let starter = "_starter", anna = "_anna", ben = "_ben"
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let asset = SyncValue.asset(SyncAssetRef(sha256: "h", byteCount: 1, pixelWidth: 1, pixelHeight: 1))

    private func record(
        _ type: String, _ name: String, by creator: String?, changedBy modifier: String? = nil,
        at seconds: TimeInterval = 0, _ fields: [String: SyncValue]
    ) -> FriendStoredRecord {
        FriendStoredRecord(type: type, name: name, creator: creator, modifier: modifier ?? creator,
                           created: t0.addingTimeInterval(seconds), fields: fields)
    }

    private func writer(_ account: String, _ writing: String, by creator: String? = "_starter", changedBy: String? = nil) -> FriendStoredRecord {
        record("Trip", FriendRecordName.writer(account: account, zoneName: zone), by: creator, changedBy: changedBy,
               ["name": .string(writing)])
    }

    private func photo(_ id: FriendPhotoID, by creator: String?, changedBy: String? = nil) -> FriendStoredRecord {
        record("PreviewAsset", id.name, by: creator, changedBy: changedBy, ["preview": asset])
    }

    private func entry(_ name: String, by creator: String?, changedBy: String? = nil, at seconds: TimeInterval = 0,
                       _ text: String, under photo: String? = nil) -> FriendStoredRecord {
        var fields = ["text": SyncValue.string(text)]
        fields["mediaID"] = photo.map(SyncValue.reference)
        return record("Memory", "entry1_\(name)", by: creator, changedBy: changedBy, at: seconds, fields)
    }

    private func read(_ records: [FriendStoredRecord], me: String? = nil, others: Set<String> = []) -> FriendChapterReading {
        FriendChapterReading(records: records, zoneName: zone, me: me ?? anna, starter: starter, others: others)
    }

    private func newPhotos(_ count: Int, period: String) -> [FriendPhotoID] {
        FriendPhotoID.newGroup((1...count).map { .taken("2026112\($0)T080000") }, period: period)
    }

    func testAWholeChapterInItsOrder() throws {
        let writing = FriendWriting.admitted()
        let ids = newPhotos(3, period: writing.period)
        let result = read([
            entry("b", by: ben, at: 20, "Second", under: ids[0].name), photo(ids[2], by: anna), photo(ids[0], by: anna),
            entry("a", by: anna, at: 10, "First"), writer(anna, writing.stored),
            record("Trip", "chapter1", by: starter, ["name": .string("Porto")]), photo(ids[1], by: anna)
        ].shuffled())
        XCTAssertEqual(result.title, "Porto")
        XCTAssertEqual(result.photos.map(\.id), ids)
        XCTAssertEqual(result.entries.map(\.text), ["First", "Second"])
        XCTAssertEqual(result.entries.map(\.place), [.chapter, .photo(ids[0])])
        XCTAssertEqual(result.entries.map(\.writer), [anna, ben])
        XCTAssertEqual(result.writers, [anna: writing])
        XCTAssertTrue(result.unavailable.isEmpty)
    }

    /// iCloud names the signed-in account by a placeholder, so the starter's
    /// device and a guest's see other creators for the same record.
    func testEveryDeviceReadsTheSameAuthors() {
        let id = newPhotos(1, period: FriendWriting.admitted().period)[0]
        let mine = FriendWriting.currentUser
        let writing = FriendWriting.admitted().stored
        let onAnnas = read([photo(id, by: mine, changedBy: anna), writer(anna, writing, changedBy: mine)], me: anna)
        let onStarters = FriendChapterReading(
            records: [photo(id, by: anna), writer(anna, writing, by: mine, changedBy: anna)],
            zoneName: zone, me: starter, starter: mine
        )
        XCTAssertEqual(onAnnas.photos, onStarters.photos)
        XCTAssertEqual(onAnnas.writers, onStarters.writers)
        XCTAssertEqual(onAnnas.writers.keys.sorted(), [anna])
        XCTAssertEqual(onStarters.starter, starter)
        XCTAssertEqual(onAnnas.photosToTakeOut(of: mine, period: id.period).names, [id.name])
        XCTAssertEqual(onAnnas.photos.map(\.writer), [anna])
    }

    func testWhatAnotherPersonChangedIsUnavailableNotGone() {
        let id = newPhotos(1, period: FriendWriting.admitted().period)[0]
        let result = read([
            photo(id, by: anna, changedBy: starter), entry("a", by: anna, changedBy: ben, "Not Anna's words"),
            entry("b", by: nil, "Whose?"), record("Trip", "chapter1", by: ben, ["name": .string("Fake")])
        ])
        XCTAssertNil(result.title)
        XCTAssertTrue(result.photos.isEmpty)
        XCTAssertTrue(result.entries.isEmpty)
        XCTAssertEqual(result.unavailable.map(\.reason), [.altered, .altered, .unknownAuthor, .altered])
        XCTAssertEqual(result.state(of: id), .unavailable)
    }

    func testAWritingRecordCountsOnlyFromTheStarterOrItsWriter() throws {
        let open = FriendWriting.admitted()
        let removed = try XCTUnwrap(open.after(.remove, by: starter, writer: anna, starter: starter))
        XCTAssertEqual(read([writer(anna, open.stored, changedBy: anna)]).writers, [anna: open])
        XCTAssertEqual(read([writer(anna, removed.stored)]).writers, [anna: removed])
        let bad: [(FriendStoredRecord, FriendChapterReading.Unavailable.Reason)] = [
            (writer(anna, open.stored, by: anna), .altered),
            (writer(anna, open.stored, changedBy: ben), .altered),
            (writer(anna, removed.stored, changedBy: anna), .altered),
            (writer("_stranger", open.stored), .unknownAuthor),
            (writer(anna, "Porto"), .damaged),
            (writer(anna, "2 new"), .newerVersion),
            (record("Memory", writer(anna, "").name, by: starter, ["name": .string(open.stored)]), .damaged)
        ]
        for (stored, reason) in bad {
            let result = read([stored])
            XCTAssertTrue(result.writers.isEmpty)
            XCTAssertEqual(result.unavailable.map(\.reason), [reason])
        }
        let quiet = read([writer(ben, open.stored)], others: [ben])
        XCTAssertEqual(quiet.writers, [ben: open], "Known from the share, wrote nothing yet")
    }

    func testDamagedRecordsHideNoOthers() {
        let id = newPhotos(1, period: FriendWriting.admitted().period)[0]
        let result = read([
            entry("a", by: anna, " \n"), entry("good", by: anna, "Kept"),
            record("Trip", "entry1_c", by: anna, ["text": .string("Wrong type")]),
            FriendStoredRecord(type: "Memory", name: "entry1_d", creator: anna, modifier: anna, created: nil, fields: ["text": .string("x")]),
            record("Memory", "entry2_e", by: anna, [:]), record("Comment", "heart1_f", by: anna, [:]),
            record("Memory", id.name, by: anna, [:]), record("PreviewAsset", "photo1_x", by: anna, ["preview": asset])
        ])
        XCTAssertEqual(result.entries.map(\.text), ["Kept"])
        XCTAssertEqual(result.unavailable.map(\.reason), [
            .damaged, .damaged, .damaged, .newerVersion, .newerVersion, .damaged, .damaged
        ])
        XCTAssertEqual(result.state(of: id), .unavailable)
    }

    func testAPhotoWhosePictureWasNotAskedForIsThere() {
        let id = newPhotos(1, period: FriendWriting.admitted().period)[0]
        let result = read([record("PreviewAsset", id.name, by: anna, [:])])
        XCTAssertEqual(result.state(of: id), .live)
        XCTAssertNil(result.photos.first?.picture)
        let asked = FriendChapterReading(
            records: [record("PreviewAsset", id.name, by: anna, [:])], zoneName: zone, me: anna, starter: starter, withPictures: true
        )
        XCTAssertEqual(asked.state(of: id), .unavailable)
    }

    func testTheShareItselfIsNoUnreadableRecord() {
        XCTAssertTrue(read([record("cloudkit.share", "cloudkit.zoneshare", by: starter, [:])]).unavailable.isEmpty)
    }

    func testWordsStayWithAPhotoThatWasTakenOut() throws {
        let ids = newPhotos(2, period: FriendWriting.admitted().period)
        let result = read([
            photo(ids[1], by: anna), entry("a", by: ben, "Lovely", under: ids[0].name), entry("b", by: ben, "Where?", under: "photo1_x")
        ])
        XCTAssertEqual(result.entries.map(\.place), [.photo(ids[0]), .unreadablePhoto])
        XCTAssertEqual(result.state(of: ids[0]), .removed)
        XCTAssertLessThan(ids[0], ids[1], "Its place in the order is still known")
    }

    func testLeavingTakesOutExactlyThePhotosOfThatStay() throws {
        let old = FriendWriting.admitted().period, new = FriendWriting.admitted().period
        let mine = newPhotos(2, period: old)
        let altered = newPhotos(1, period: old)[0], forged = newPhotos(1, period: old)[0], back = newPhotos(1, period: new)[0]
        let newer = try XCTUnwrap(FriendPhotoID(name: "photo2_\(old)_later"))
        let nobodys = newPhotos(1, period: old)[0]
        let records = [
            photo(mine[0], by: anna), photo(mine[1], by: anna), photo(altered, by: anna, changedBy: ben),
            photo(forged, by: ben), photo(back, by: anna), photo(newer, by: anna), entry("a", by: anna, "Stays", under: mine[0].name)
        ]
        let out = read(records).photosToTakeOut(of: anna, period: old)
        XCTAssertEqual(Set(out.names), Set([mine[0], mine[1], altered, newer].map(\.name)))
        XCTAssertTrue(out.unclear.isEmpty)
        let unsure = read(records + [photo(nobodys, by: nil)]).photosToTakeOut(of: anna, period: old)
        XCTAssertEqual(unsure.unclear, [nobodys.name])
        XCTAssertFalse(unsure.names.contains(nobodys.name))
    }

    /// They can't be deleted by their period, but "all gone" would be untrue.
    func testAPictureWithAnUnreadableNameKeepsTheEndUnclear() {
        let period = FriendWriting.admitted().period
        func odd(_ name: String, by creator: String?) -> FriendStoredRecord {
            record("PreviewAsset", name, by: creator, ["preview": asset])
        }
        for (name, creator) in [("photo1_x", anna), ("photo0_\(period)", anna), ("entry1_x", anna), ("photo1_x", nil)] {
            let out = read([odd(name, by: creator)]).photosToTakeOut(of: anna, period: period)
            XCTAssertEqual(out.names, [], name)
            XCTAssertEqual(out.unclear, [name])
        }
        let bens = read([odd("photo1_x", by: ben)]).photosToTakeOut(of: anna, period: period)
        XCTAssertTrue(bens.names.isEmpty && bens.unclear.isEmpty)
    }
}
