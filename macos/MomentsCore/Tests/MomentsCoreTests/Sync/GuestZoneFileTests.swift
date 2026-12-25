import XCTest
@testable import MomentsCore

/// Whose picture and voice a guest zone brings, asked before a file is written.
final class GuestZoneFileTests: XCTestCase {
    private let library = InMemorySyncLocalStore()
    private var folder: URL!

    override func setUp() { folder = SyncFixtures.temporaryFolder() }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func photo(_ id: String, of owner: String?) -> SyncRecord {
        var photo = SyncFixtures.media(id, trip: "t")
        photo.set("ownerAccountID", owner)
        return photo
    }

    private func preview(_ photo: String, _ sha: String) -> SyncRecord {
        var record = SyncRecord(type: .previewAsset, id: "preview:" + photo)
        record.setReference("mediaID", photo)
        record["preview"] = .asset(SyncAssetRef(sha256: sha, byteCount: 9, pixelWidth: 0, pixelHeight: 0))
        record.set("updatedAt", Date(timeIntervalSince1970: 0))
        return record
    }

    private func zone(_ state: SyncStateStore, _ store: SyncLocalStore? = nil) -> (view: GuestZoneView, sync: SyncCoordinator) {
        let view = GuestZoneView(library: store ?? library, side: .owner, currentAccountID: "acct-me", otherAccountID: "acct-x")
        view.zoneVersion = { state.base(for: $0) }
        let sync = SyncCoordinator(
            accounts: SyncAccountMap(currentAccountID: "acct-me", partnerAccountID: "acct-x"),
            state: state, database: .privateDatabase, local: view)
        sync.zoneIsComplete = true
        return (view, sync)
    }

    func testOnlyTheGuestsOwnPhotoGetsTheirPicture() throws {
        let (view, _) = zone(try SyncStateStore(folder: folder))
        XCTAssertEqual(view.previewAnswer(photo: "theirs"), .wait, "Nobody knows yet whose it is")
        library.write(photo("theirs", of: "acct-x"))
        library.write(photo("mine", of: nil))
        library.write(photo("partners", of: "acct-partner"))
        library.write(photo("other-guests", of: "acct-y"))
        XCTAssertEqual(view.previewAnswer(photo: "theirs"), .write)
        for id in ["mine", "partners", "other-guests"] { XCTAssertEqual(view.previewAnswer(photo: id), .leave, id) }
    }

    func testAPhotoOnlyTheZoneHasSaysWhoseItIs() throws {
        let state = try SyncStateStore(folder: folder)
        let (view, _) = zone(state)
        state.setBase(photo("mine", of: SyncAccountMap.localAlias), recordName: "mine", systemFields: nil)
        state.setBase(photo("theirs", of: "acct-x"), recordName: "theirs", systemFields: nil)
        XCTAssertEqual(view.previewAnswer(photo: "mine"), .leave)
        XCTAssertEqual(view.previewAnswer(photo: "theirs"), .wait)
    }

    func testAVoiceIsTakenOnlyWhereItsRecordIs() throws {
        let (view, _) = zone(try SyncStateStore(folder: folder))
        func voice(_ id: String, of author: String?, on photo: String) -> SyncRecord {
            var record = SyncRecord(type: .voiceMemory, id: id)
            record.setReference("mediaID", photo)
            record.set("authorAccountID", author)
            return record
        }
        library.write(photo("mine", of: nil))
        library.write(photo("theirs", of: "acct-x"))
        library.write(voice("known", of: SyncAccountMap.localAlias, on: "mine"))
        library.write(voice("partners", of: "acct-partner", on: "mine"))
        XCTAssertTrue(view.takes(voice("new", of: "acct-x", on: "mine")))
        XCTAssertTrue(view.takes(voice("from-my-phone", of: SyncAccountMap.localAlias, on: "theirs")))
        XCTAssertFalse(view.takes(voice("strangers", of: "acct-y", on: "mine")))
        XCTAssertFalse(view.takes(voice("known", of: "acct-x", on: "mine")), "An ID of this person's")
        XCTAssertFalse(view.takes(voice("partners", of: "acct-x", on: "mine")), "An ID of somebody else's")
        XCTAssertFalse(view.takes(voice("mine-on-mine", of: SyncAccountMap.localAlias, on: "mine")), "The own zone brings it")
    }

    /// Two devices of the owner's made a picture each. The first in the zone
    /// stays, whichever comes to it later, and neither sends again.
    func testTheFirstPictureStays() throws {
        let state = try SyncStateStore(folder: folder)
        let (view, sync) = zone(state)
        library.write(SyncFixtures.trip("t"))
        library.write(photo("p", of: nil))
        library.write(preview("p", "made-here"))
        let first = preview("p", "made-on-the-other-mac")
        let before = library.records
        sync.fetched(first, recordName: SyncRecordName.make(type: .previewAsset, id: first.id), systemFields: nil)
        XCTAssertEqual(library.records, before)
        XCTAssertEqual(view.record(for: first.key)?["preview"], first["preview"])
        let seen = view.visible(Array(library.records.values))
        sync.reconcileSharedSnapshot(seen, keys: Set(seen.map(\.key)), memoryChanges: nil)
        XCTAssertFalse(sync.pending.keys(for: .save).contains(first.key))
        XCTAssertTrue(sync.pending.keys(for: .save).contains(SyncRecordKey(.mediaItem, "p")))
        // Queued before the other one came: it does not replace it either.
        sync.localRecordChanged(first.key)
        sync.fetched(first, recordName: SyncRecordName.make(type: .previewAsset, id: first.id), systemFields: nil)
        XCTAssertFalse(sync.pending.keys(for: .save).contains(first.key))
    }

    /// The same file imported here too stays as this person's when the guest
    /// takes theirs back, but not with the guest's picture.
    func testAKeptCopyDoesNotKeepTheGuestsPicture() throws {
        let (view, _) = zone(try SyncStateStore(folder: folder))
        library.write(photo("p", of: "acct-x"))
        library.write(photo("only-theirs", of: "acct-x"))
        library.write(preview("p", "theirs"))
        library.ownImports = ["p"]
        view.applyDeletion(SyncRecordKey(.mediaItem, "p"))
        view.applyDeletion(SyncRecordKey(.mediaItem, "only-theirs"))
        XCTAssertNotNil(library.record(for: SyncRecordKey(.mediaItem, "p")))
        XCTAssertNil(library.record(for: SyncRecordKey(.previewAsset, "preview:p")))
        XCTAssertNil(library.record(for: SyncRecordKey(.mediaItem, "only-theirs")))
    }

    /// A preview before its photo stays known as the zone's, and this device
    /// does not take it out while it waits.
    func testAPreviewBeforeItsPhotoIsNotForgotten() throws {
        let state = try SyncStateStore(folder: folder)
        let (view, sync) = zone(state, WithoutPreviews(library))
        library.write(SyncFixtures.trip("t"))
        let early = preview("later", "theirs")
        sync.fetched(early, recordName: SyncRecordName.make(type: .previewAsset, id: early.id), systemFields: nil)
        XCTAssertTrue(state.hasBase(for: early.key))
        let seen = view.visible(Array(library.records.values)) + [try XCTUnwrap(state.base(for: early.key))]
        sync.reconcileSharedSnapshot(seen, keys: Set(seen.map(\.key)), memoryChanges: nil)
        XCTAssertNil(sync.pending.pending(early.key))
        XCTAssertTrue(state.hasBase(for: early.key))
    }
}

/// The app's library: a preview is there only once its file is.
private final class WithoutPreviews: SyncLocalStore {
    private let library: InMemorySyncLocalStore
    init(_ library: InMemorySyncLocalStore) { self.library = library }
    func record(for key: SyncRecordKey) -> SyncRecord? { library.record(for: key) }
    func apply(_ record: SyncRecord) { if record.type != .previewAsset { library.apply(record) } }
    func applyDeletion(_ key: SyncRecordKey) -> Set<SyncRecordKey> { library.applyDeletion(key) }
}
