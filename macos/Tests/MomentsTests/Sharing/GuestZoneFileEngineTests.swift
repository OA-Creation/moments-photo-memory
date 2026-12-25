import CloudKit
import CoreGraphics
import MomentsCore
import os
import SwiftData
import XCTest
@testable import Moments

/// Where the pictures of a guest zone lie, and that none of them is sent on.
/// All pictures are made here.
@MainActor
final class GuestZoneFileEngineTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let guestID = "0f8fad5b-d9cb-469f-a165-70867728950e"
    private let owner = "_synthetic-owner", partner = "_synthetic-partner", guest = "_synthetic-guest"
    private let sharedZone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
    private let ownZone = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
    private var guestZone: CKRecordZone.ID { .init(zoneName: GuestZone.zoneName(for: guestID), ownerName: CKCurrentUserDefaultName) }
    private let ownKey = Data(repeating: 0x44, count: 32)
    private let clock = OSAllocatedUnfairLock(initialState: Date.now)
    private let made = OSAllocatedUnfairLock<[String]>(initialState: [])
    private var folder: URL!
    private var container: ModelContainer!
    private var previews: SharedPreviewFiles { SharedPreviewFiles(folder: folder.appending(path: "previews")) }
    private var voices: URL { VoiceAudioStore.rootFolder(in: folder.appending(path: "voices", directoryHint: .isDirectory)) }

    override func setUp() async throws {
        folder = try SyntheticAudioFixture.makeVerifiedTempDirectory(name: "GuestZoneFileEngineTests")
        container = try MomentsPersistence.makeContainer(inMemory: true)
        container.mainContext.insert(Trip(id: "chapter", name: "Chapter", updatedAt: t0))
        try container.mainContext.save()
    }

    override func tearDown() async throws {
        container = nil
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: Helpers

    private var registration: CloudSyncEngine.ZoneRegistration {
        .init(kind: .guest(id: guestID), zoneID: guestZone,
              stateFolder: GuestZone.engineFolder(accountFolder: folder, id: guestID, owned: true), isOwner: true)
    }

    private func start(_ fake: FakeCloudSyncBackend, withGuest: Bool = true, withPartner: Bool = true) async throws -> CloudSyncEngine {
        var zones: [CloudSyncEngine.ZoneRegistration] = [
            .init(space: .own, zoneID: ownZone, stateFolder: folder.appending(path: "state/own"), recordNameKey: ownKey)
        ]
        if withPartner {
            zones.append(.init(space: .shared, zoneID: sharedZone, stateFolder: folder.appending(path: "state/shared")))
        }
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase,
            zones: zones,
            accounts: SyncAccountMap(currentAccountID: owner, partnerAccountID: partner),
            previews: previews, voiceAudioRoot: voices, deviceID: "dev-files",
            voiceMemoriesEnabled: { true }, scaleEnabled: { true })
        await engine.testAttachFakeSyncBackend(fake)
        let (clock, made) = (self.clock, self.made)
        await engine.testConfigureDirectRead(now: { clock.withLock { $0 } }, handler: nil)
        await engine.testSetSharedPreviewBatchObserver { (batch: [String]) async -> Void in
            made.withLock { $0.append(contentsOf: batch) }
        }
        await engine.start()
        if withGuest { try await engine.registerGuestSlot(registration) }
        return engine
    }

    private func passes(_ engine: CloudSyncEngine, _ count: Int = 6) async {
        for _ in 0..<count {
            clock.withLock { $0 = $0.addingTimeInterval(20) }
            _ = await engine.reconcile(sharingScope: .selectedTrips(["chapter"]), localChanges: .unknown)
            await engine.waitForSharedPreviewStream()
            _ = await engine.syncNow()
        }
    }

    private func share(_ chapters: [String]) throws {
        var ledger = GuestLedger()
        ledger.join(accountID: guest, at: t0)
        for chapter in chapters { ledger.scope.record(tripID: chapter, shared: true, at: t0) }
        try CrossDeviceSyncKeys.saveGuestLedger(ledger, id: guestID, in: container.mainContext)
        try container.mainContext.save()
    }

    private func picture(_ seed: Int) throws -> Data {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 640, height: 480, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let shade = CGFloat(seed) / 10
        context.setFillColor(CGColor(red: shade, green: 0.5, blue: 1 - shade, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 640, height: 480))
        let image = try XCTUnwrap(context.makeImage())
        return try XCTUnwrap(SharedPreview.render(image)).data
    }

    private func file(_ name: String, _ data: Data) throws -> URL {
        let url = folder.appending(path: name)
        try data.write(to: url)
        return url
    }

    private func addPhoto(_ id: String, chapter: String = "chapter", of account: String = MomentsAccount.localID,
                          preview: Data? = nil, original: Data? = nil) throws {
        let context = container.mainContext
        let trip = try SyncModelCoding.find(Trip.self, #Predicate { $0.id == chapter }, in: context) ?? {
            let new = Trip(id: chapter, name: chapter, updatedAt: t0)
            context.insert(new)
            return new
        }()
        let item = MediaItem(id: id, captureDate: t0, width: 640, height: 480, trip: trip, updatedAt: t0)
        item.ownerAccountID = account
        if account != MomentsAccount.localID { item.sourceRaw = SyncModelCoding.sharedSourceRaw }
        if let original {
            let url = try file("original-\(id).jpg", original)
            item.originalBookmarkData = Data((OriginalMediaBookmark.pathFallbackPrefix + url.path).utf8)
        }
        context.insert(item)
        try context.save()
        if let preview { _ = try previews.write(preview, mediaID: id) }
    }

    private func record(_ type: SyncRecordType, _ id: String, in zone: CKRecordZone.ID,
                        _ fields: [String: SyncValue], file: URL? = nil) throws -> CKRecord {
        var all = fields
        all[SyncSchema.idField] = .string(id)
        all["updatedAt"] = .date(t0)
        let record = SyncRecord(type: type, id: id, fields: all)
        return try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: record, space: .shared, recordName: SyncRecordName.make(type: type, id: id),
            zoneID: zone, systemFields: nil, assetFile: { _ in file }))
    }

    private func photoRecord(_ id: String, of account: String, in zone: CKRecordZone.ID) throws -> CKRecord {
        try record(.mediaItem, id, in: zone, [
            "tripID": .reference("chapter"), "kindRaw": .string("photo"), "width": .int(640), "height": .int(480),
            "ownerAccountID": .string(account), "captureDate": .date(t0), "updatedBy": .string(account)])
    }

    private func previewRecord(_ photo: String, _ data: Data, in zone: CKRecordZone.ID) throws -> CKRecord {
        let ref = SyncAssetRef(sha256: SharedPreview.sha256(data), byteCount: data.count, pixelWidth: 0, pixelHeight: 0)
        return try record(.previewAsset, SharedPreview.recordID(mediaID: photo), in: zone,
                          ["mediaID": .reference(photo), "preview": .asset(ref)],
                          file: try file("incoming-\(UUID().uuidString).jpg", data))
    }

    private func shown(_ photo: String) -> Data? {
        common(photo) ?? ZonePictures.urlForScreensOnly(mediaID: photo, in: previews).flatMap { try? Data(contentsOf: $0) }
    }
    /// The common folder's file: all that is ever sent.
    private func common(_ photo: String) -> Data? { previews.data(mediaID: photo) }
    private var pictures: ZonePictures { ZonePictures(zoneID: guestID, in: previews) }

    /// The checksum of the picture a zone has; nil without one.
    private func held(_ fake: FakeCloudSyncBackend, _ zone: CKRecordZone.ID, _ photo: String) throws -> String? {
        let name = SyncRecordName.make(type: .previewAsset, id: SharedPreview.recordID(mediaID: photo))
        let record = fake.records(in: zone).first { (record: CKRecord) -> Bool in record.recordID.recordName == name }
        guard let url = (record?["preview"] as? CKAsset)?.fileURL else { return nil }
        return SharedPreview.sha256(try Data(contentsOf: url))
    }

    private func previewed(_ fake: FakeCloudSyncBackend, _ zone: CKRecordZone.ID) -> Set<String> {
        let kept = fake.records(in: zone).filter { (record: CKRecord) -> Bool in record.recordType == SyncRecordType.previewAsset.rawValue }
        return Set(kept.map { (record: CKRecord) -> String in record.recordID.recordName })
    }

    private func previewNames(_ photos: [String]) -> Set<String> {
        Set(photos.map { SyncRecordName.make(type: .previewAsset, id: SharedPreview.recordID(mediaID: $0)) })
    }

    private func setShared(_ shared: Bool, at seconds: TimeInterval) throws {
        var ledger = try XCTUnwrap(CrossDeviceSyncKeys.loadGuestLedger(id: guestID, from: container))
        ledger.scope.record(tripID: "chapter", shared: shared, at: t0.addingTimeInterval(seconds))
        try CrossDeviceSyncKeys.saveGuestLedger(ledger, id: guestID, in: container.mainContext)
        try container.mainContext.save()
    }

    // MARK: Tests

    /// The guest's zone brings a picture under the ID of every kind of photo.
    /// Each stays in the zone's folder, and only the one of the guest's own
    /// photo is shown.
    func testAGuestsPictureNeverReplacesAnotherOne() async throws {
        let (mine, partners, theirs, wrong) = (try picture(1), try picture(2), try picture(3), try picture(4))
        try addPhoto("mine", preview: mine)
        try addPhoto("partners", of: partner, preview: partners)
        try share(["chapter"])
        var incoming = [try photoRecord("theirs", of: guest, in: guestZone), try previewRecord("theirs", theirs, in: guestZone),
                        try photoRecord("strangers", of: "_synthetic-stranger", in: guestZone)]
        for id in ["mine", "partners", "strangers", "nobodys"] { incoming.append(try previewRecord(id, wrong, in: guestZone)) }
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone], initialRecords: incoming)
        let engine = try await start(fake)
        await passes(engine)
        XCTAssertEqual(shown("theirs"), theirs)
        XCTAssertNil(common("theirs"))
        for (id, picture) in [("mine", mine), ("partners", partners)] {
            XCTAssertEqual(shown(id), picture)
            XCTAssertEqual(common(id), picture)
        }
        for id in ["strangers", "nobodys"] { XCTAssertNil(shown(id)) }
        XCTAssertEqual(try held(fake, sharedZone, "mine"), SharedPreview.sha256(mine))
        for id in ["theirs", "strangers", "nobodys"] { XCTAssertNil(try held(fake, sharedZone, id)) }
        XCTAssertEqual(try held(fake, guestZone, "mine"), SharedPreview.sha256(wrong), "The first picture in the zone stays")
        await engine.stop()
    }

    /// A picture that came before its photo lies aside, also when the app is
    /// closed in between, and is shown once the photo is known to be the guest's.
    func testAPictureBeforeItsPhotoWaits() async throws {
        let theirs = try picture(3)
        try share([])
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone])
        let first = try await start(fake)
        await passes(first)
        for id in ["later", "never"] {
            let early = try previewRecord(id, theirs, in: guestZone)
            fake.seedRecord(early)
            await first.applyFetched(modifications: [early], deletions: [])
        }
        await passes(first, 2)
        XCTAssertNil(shown("later"))
        XCTAssertEqual(pictures.aside.data(mediaID: "later"), theirs)
        XCTAssertTrue(previewed(fake, guestZone).isSuperset(of: previewNames(["later", "never"])), "Not taken for a deletion")
        await first.stop()

        let second = try await start(fake)
        await passes(second)
        let photos = [try photoRecord("later", of: guest, in: guestZone), try photoRecord("never", of: "_synthetic-stranger", in: guestZone)]
        for photo in photos { fake.seedRecord(photo) }
        await second.applyFetched(modifications: photos, deletions: [])
        XCTAssertEqual(shown("later"), theirs)
        await passes(second, 2)
        XCTAssertEqual(shown("later"), theirs)
        XCTAssertNil(shown("never"))
        await second.stop()
    }

    /// A chapter taken back from the guest takes their photo along; shared
    /// again, the photo has its picture. If this person imports the same file
    /// in between, the guest's picture is neither shown for it nor sent.
    func testAPhotoThatLeftDoesNotLendItsPicture() async throws {
        let theirs = try picture(3), mine = try picture(7)
        try share(["chapter"])
        let fake = FakeCloudSyncBackend(
            initialZones: [sharedZone, ownZone, guestZone],
            initialRecords: [try photoRecord("same", of: guest, in: guestZone), try previewRecord("same", theirs, in: guestZone)])
        var engine = try await start(fake)
        await passes(engine)
        XCTAssertEqual(shown("same"), theirs)
        for (shared, seconds) in [(false, 60.0), (true, 120), (false, 180)] {
            try setShared(shared, at: seconds)
            await engine.refreshGuestSlots()
            await passes(engine, 3)
            XCTAssertEqual(shown("same"), shared ? theirs : nil, "\(seconds)")
        }

        // The original cannot be read: no picture at all, also after a restart.
        try addPhoto("same")
        await passes(engine)
        await engine.stop()
        engine = try await start(fake)
        await passes(engine)
        XCTAssertNil(shown("same"))
        XCTAssertEqual(previewed(fake, sharedZone), [])

        _ = try previews.write(mine, mediaID: "same")
        await passes(engine)
        XCTAssertEqual(shown("same"), mine)
        XCTAssertEqual(try held(fake, sharedZone, "same"), SharedPreview.sha256(mine))
        await engine.stop()
    }

    /// Two guests have the same file: neither gets the other's picture, and
    /// ending one zone leaves the other's.
    func testTwoGuestsWithTheSameFile() async throws {
        let (firsts, seconds) = (try picture(3), try picture(4))
        let secondID = "7c9e6679-7425-40de-944b-e07fc1f90ae7", second = "_synthetic-second"
        let secondZone = CKRecordZone.ID(zoneName: GuestZone.zoneName(for: secondID), ownerName: CKCurrentUserDefaultName)
        try share(["chapter"])
        var other = GuestLedger()
        other.join(accountID: second, at: t0)
        other.scope.record(tripID: "chapter", shared: true, at: t0)
        try CrossDeviceSyncKeys.saveGuestLedger(other, id: secondID, in: container.mainContext)
        try container.mainContext.save()
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone, secondZone], initialRecords: [
            try photoRecord("same", of: guest, in: guestZone), try previewRecord("same", firsts, in: guestZone),
            try photoRecord("same", of: second, in: secondZone), try previewRecord("same", seconds, in: secondZone)])
        let engine = try await start(fake)
        try await engine.registerGuestSlot(.init(
            kind: .guest(id: secondID), zoneID: secondZone,
            stateFolder: GuestZone.engineFolder(accountFolder: folder, id: secondID, owned: true), isOwner: true))
        await passes(engine)
        let item = try XCTUnwrap(SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == "same" }, in: ModelContext(container)))
        XCTAssertEqual(shown("same"), item.ownerAccountID == guest ? firsts : seconds)
        XCTAssertNil(common("same"))
        XCTAssertEqual(try held(fake, guestZone, "same"), SharedPreview.sha256(firsts))
        XCTAssertEqual(try held(fake, secondZone, "same"), SharedPreview.sha256(seconds))
        XCTAssertNil(try held(fake, sharedZone, "same"))

        let theOther = ZonePictures(zoneID: secondID, in: previews)
        _ = try await engine.unregisterGuestSlot(zoneID: guestZone, forgetState: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pictures.shown.folder.path))
        XCTAssertEqual(theOther.shown.data(mediaID: "same") ?? theOther.aside.data(mediaID: "same"), seconds)
        _ = try await engine.unregisterGuestSlot(zoneID: secondZone)
        XCTAssertEqual(theOther.shown.data(mediaID: "same") ?? theOther.aside.data(mediaID: "same"), seconds, "Only paused")
        await engine.stop()
    }

    /// Both have the same file, and this person's picture waits to be sent when
    /// the guest's turns up, fetched or as the server's answer to the save.
    func testAWaitingPictureDoesNotReplaceTheGuests() async throws {
        let ids = (0..<8).map { "same-\($0)" }
        for (index, id) in ids.enumerated() { try addPhoto(id, preview: try picture(index + 1)) }
        try share(["chapter"])
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone])
        let engine = try await start(fake)
        _ = await engine.syncNow()
        for _ in 0..<2 {
            clock.withLock { $0 = $0.addingTimeInterval(20) }
            _ = await engine.reconcile(sharingScope: .selectedTrips(["chapter"]), localChanges: .unknown)
        }
        var theirs: [String: Data] = [:]
        for (index, id) in ids.enumerated() {
            let data = try picture(10 - index) + Data([UInt8(index)])
            theirs[id] = data
            let record = try previewRecord(id, data, in: guestZone)
            fake.seedRecord(record)
            if index % 2 == 0 { await engine.applyFetched(modifications: [record], deletions: []) }
        }
        await passes(engine)
        for id in ids {
            XCTAssertEqual(try held(fake, guestZone, id), SharedPreview.sha256(try XCTUnwrap(theirs[id])), id)
            XCTAssertNotEqual(common(id), theirs[id], id)
        }
        await engine.stop()
    }

    /// The partner's picture does not fill in for one's own photo of the same
    /// file, nor for the guest's, so it does not travel on to the guest.
    func testThePartnersPictureDoesNotGoToAGuest() async throws {
        let partners = try picture(4), theirs = try picture(3)
        try addPhoto("mine")
        try share(["chapter"])
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone], initialRecords: [
            try photoRecord("theirs", of: guest, in: guestZone), try previewRecord("theirs", theirs, in: guestZone)])
        let engine = try await start(fake)
        await passes(engine)
        for photoFirst in [false, true] {
            for id in ["mine", "theirs"] {
                let photo = try photoRecord(id, of: partner, in: sharedZone), preview = try previewRecord(id, partners, in: sharedZone)
                fake.seedRecord(photo)
                fake.seedRecord(preview)
                for record in photoFirst ? [photo, preview] : [preview, photo] {
                    await engine.applyFetched(modifications: [record], deletions: [])
                }
                XCTAssertNil(common(id), "\(id) \(photoFirst)")
            }
        }
        await passes(engine)
        XCTAssertNil(shown("mine"))
        XCTAssertEqual(shown("theirs"), theirs)
        XCTAssertNil(try held(fake, guestZone, "mine"))
        await engine.stop()
    }

    /// Everything that sends, saves or exports asks the common lookup, which
    /// does not find a guest's picture.
    func testOnlyScreensFindAGuestsPicture() async throws {
        let theirs = try picture(3)
        try pictures.write(theirs, mediaID: "theirs", isShown: true)
        let presence = PreviewPresence()
        XCTAssertNil(presence.url(mediaID: "theirs", in: previews))
        XCTAssertNil(presence.validatedURL(mediaID: "theirs", in: previews))
        XCTAssertEqual(shown("theirs"), theirs)
        XCTAssertNotEqual(ZonePictures.thumbnailID("theirs"), "theirs")
    }

    /// The guest takes a picture out: only the zone's own file goes.
    func testADeletedPictureLeavesTheLibrarysAlone() async throws {
        let mine = try picture(1), theirs = try picture(3)
        try addPhoto("mine", preview: mine)
        try share([])
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone], initialRecords: [
            try photoRecord("theirs", of: guest, in: guestZone), try previewRecord("theirs", theirs, in: guestZone),
            try previewRecord("mine", theirs, in: guestZone)])
        let engine = try await start(fake)
        await passes(engine)
        XCTAssertEqual(shown("theirs"), theirs)
        let gone = ["mine", "theirs"].map { (id: String) -> (id: CKRecord.ID, type: CKRecord.RecordType) in
            let name = SyncRecordName.make(type: .previewAsset, id: SharedPreview.recordID(mediaID: id))
            return (CKRecord.ID(recordName: name, zoneID: guestZone), SyncRecordType.previewAsset.rawValue)
        }
        await engine.applyFetched(modifications: [], deletions: gone)
        XCTAssertNil(shown("theirs"))
        XCTAssertNil(pictures.aside.data(mediaID: "mine"))
        XCTAssertEqual(common("mine"), mine)
        await engine.stop()
    }

    /// With no guest zone nothing more goes up than before, each thing once,
    /// and no folder is made.
    func testWithoutAGuestNothingMoreGoesUp() async throws {
        try addPhoto("one", original: try picture(5))
        try addPhoto("two", original: try picture(6))
        try addPhoto("private", chapter: "for-nobody", original: try picture(7))
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone])
        let engine = try await start(fake, withGuest: false)
        await passes(engine, 8)
        let pictures = previewNames(["one", "two"])
        XCTAssertEqual(made.withLock { $0.sorted() }, ["one", "two"])
        XCTAssertEqual(previewed(fake, sharedZone), pictures)
        let photos: Set<String> = [SyncRecordName.make(type: .mediaItem, id: "one"), SyncRecordName.make(type: .mediaItem, id: "two"),
                                   SyncRecordName.make(type: .trip, id: "chapter")]
        let saves = fake.recordSaveCounts(in: sharedZone)
        for name in pictures.union(photos) {
            XCTAssertEqual(saves[CKRecord.ID(recordName: name, zoneID: sharedZone)], 1, name)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: previews.zonesFolder.path))
        await engine.stop()
    }

    /// A file already lies under the ID of a photo that is new here. The one
    /// made from the original replaces it; without a readable original it goes.
    func testAnImportNeverKeepsAPictureOfSomebodyElse() async throws {
        let theirs = try picture(3), original = try file("original.jpg", try picture(7))
        for id in ["readable", "unreadable"] { _ = try previews.write(theirs, mediaID: id) }
        func source(_ id: String, _ path: String) -> SharedPreviewProducer.Source {
            .init(mediaID: id, photosLocalIdentifier: nil, bookmark: Data((OriginalMediaBookmark.pathFallbackPrefix + path).utf8),
                  pixelWidth: 640, pixelHeight: 480)
        }
        let replaced = await SharedPreviewProducer.replaceFilesOfOthers(under: [
            source("readable", original.path), source("unreadable", original.path + ".gone"), source("new", original.path)], in: previews)
        XCTAssertEqual(replaced, ["readable", "unreadable"])
        XCTAssertNotNil(common("readable"))
        XCTAssertNotEqual(common("readable"), theirs)
        XCTAssertNil(common("unreadable"))
        XCTAssertNil(common("new"), "Nothing is made that was not there")
    }
}
