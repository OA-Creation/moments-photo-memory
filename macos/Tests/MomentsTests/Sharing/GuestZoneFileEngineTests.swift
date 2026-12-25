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
            await engine.waitForGuestPictures()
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

    private func voiceRecord(_ id: String, of account: String, on photo: String, hertz: Double,
                             in zone: CKRecordZone.ID? = nil) throws -> CKRecord {
        let url = folder.appending(path: "incoming-\(id)-\(Int(hertz)).m4a")
        let data = try SyntheticAudioFixture.writeM4A(to: url, durationSeconds: 0.8, frequencyHz: hertz)
        let sha = VoiceMemoryRules.sha256Hex(of: data)
        return try record(.voiceMemory, id, in: zone ?? guestZone, [
            "mediaID": .reference(photo), "authorAccountID": .string(account), "durationSeconds": .double(0.8),
            "codecRaw": .string(VoiceMemoryRules.defaultCodecRaw), "byteCount": .int(data.count), "audioSHA256": .string(sha),
            "waveformBins": .data(WaveformBins.silent), "createdAt": .date(t0),
            "audio": .asset(SyncAssetRef(sha256: sha, byteCount: data.count, pixelWidth: 0, pixelHeight: 0))], file: url)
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
        try share(["chapter"])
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
        try share([])
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone])
        let engine = try await start(fake)
        await passes(engine)
        for (index, id) in ids.enumerated() { try addPhoto(id, preview: try picture(index + 1), original: try picture(index + 1)) }
        try setShared(true, at: 30)
        await engine.refreshGuestSlots()
        for _ in 0..<2 {
            clock.withLock { $0 = $0.addingTimeInterval(20) }
            _ = await engine.reconcile(sharingScope: .selectedTrips(["chapter"]), localChanges: .unknown)
            await engine.waitForGuestPictures()
        }
        XCTAssertEqual(waiting.count, ids.count)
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

    /// The partner has the same files. What comes from them lies in the common
    /// folder, as ever, and does not travel on to the guest.
    func testThePartnersPictureDoesNotGoToAGuest() async throws {
        let partners = try picture(4), theirs = try picture(3)
        try addPhoto("mine")
        try share(["chapter"])
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone], initialRecords: [
            try photoRecord("theirs", of: guest, in: guestZone), try previewRecord("theirs", theirs, in: guestZone)])
        let engine = try await start(fake)
        await passes(engine)
        for id in ["mine", "theirs"] {
            for record in [try previewRecord(id, partners, in: sharedZone), try photoRecord(id, of: partner, in: sharedZone)] {
                fake.seedRecord(record)
                await engine.applyFetched(modifications: [record], deletions: [])
            }
        }
        await passes(engine)
        XCTAssertNil(try held(fake, guestZone, "mine"))
        XCTAssertEqual(try held(fake, guestZone, "theirs"), SharedPreview.sha256(theirs))
        XCTAssertEqual(pictures.shown.data(mediaID: "theirs") ?? pictures.aside.data(mediaID: "theirs"), theirs)
        await engine.stop()
    }

    /// A guest gets the picture made from the original, else the one from the
    /// own zone, and none where neither is certainly this person's.
    func testAGuestGetsOnlyPicturesMadeForThem() async throws {
        let common = try picture(9), fromOwnZone = try picture(8)
        try addPhoto("original", preview: common, original: try picture(5))
        try addPhoto("elsewhere", preview: common)
        try addPhoto("nowhere", preview: common)
        try addPhoto("partners", of: partner, preview: common)
        try addPhoto("kept-daily", preview: common)
        let daily = try XCTUnwrap(SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == "kept-daily" }, in: container.mainContext))
        daily.dailySourceJSON = "{}"
        try container.mainContext.save()
        try share(["chapter"])
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone])
        let engine = try await start(fake)
        let asked = OSAllocatedUnfairLock<Set<String>>(initialState: [])
        await engine.setOwnPreviewFetch { (id: String) async -> Data? in
            asked.withLock { _ = $0.insert(id) }
            return id == "nowhere" ? nil : fromOwnZone
        }
        await passes(engine)
        XCTAssertEqual(previewed(fake, guestZone), previewNames(["original", "elsewhere"]))
        XCTAssertNotEqual(try held(fake, guestZone, "original"), SharedPreview.sha256(common))
        XCTAssertEqual(try held(fake, guestZone, "elsewhere"), SharedPreview.sha256(fromOwnZone))
        XCTAssertEqual(asked.withLock { $0 }, ["elsewhere", "nowhere"])
        for id in ["original", "elsewhere", "nowhere"] {
            XCTAssertEqual(self.common(id), common, "Nothing here is replaced")
            XCTAssertEqual(try held(fake, sharedZone, id), SharedPreview.sha256(common))
        }
        XCTAssertEqual(waiting, [], "The zone has them now")
        let saves = fake.recordSaveCounts(in: guestZone)
        for name in previewNames(["original", "elsewhere"]) {
            XCTAssertEqual(saves[CKRecord.ID(recordName: name, zoneID: guestZone)], 1)
        }
        await engine.stop()
    }

    /// Pictures are ready while the library cannot be saved: what the zone's
    /// state says on disk stays behind the library, so that after a crash a
    /// record that never got saved is not taken for one deleted here.
    func testPicturesDoNotWriteStateAheadOfTheLibrary() async throws {
        try share([])
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone])
        let engine = try await start(fake)
        await passes(engine)
        try addPhoto("mine")
        try setShared(true, at: 30)
        await engine.refreshGuestSlots()
        let ready = try picture(8)
        let (gate, open) = AsyncStream<Void>.makeStream()
        await engine.setOwnPreviewFetch { (_: String) async -> Data? in
            for await _ in gate { break }
            return ready
        }
        _ = await engine.reconcile(sharingScope: .selectedTrips(["chapter"]), localChanges: .unknown)
        await engine.testSetInjectSaveError { NSError(domain: "SyntheticSave", code: 8) }
        let theirs = try photoRecord("theirs", of: guest, in: guestZone)
        fake.seedRecord(theirs)
        await engine.testApplyFetched(modifications: [theirs])
        open.yield(())
        await engine.waitForGuestPictures()
        XCTAssertEqual(waiting.count, 1, "The picture was kept")
        let key = SyncRecordKey(.mediaItem, "theirs")
        XCTAssertFalse(try SyncStateStore(folder: registration.stateFolder).hasBase(for: key))
        await engine.testSetInjectSaveError(nil)
        await passes(engine)
        XCTAssertTrue(try SyncStateStore(folder: registration.stateFolder).hasBase(for: key))
        await engine.stop()
    }

    /// The files that wait for the guest's zone.
    private var waiting: [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: previews.madeFolder.appending(path: guestID).path)) ?? []
    }

    /// A picture that was made and is not sent yet goes when its photo is not
    /// to be shared any more, was deleted, or the zone is forgotten.
    func testAMadePictureGoesWithItsReason() async throws {
        try share([])
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone])
        let engine = try await start(fake)
        await passes(engine)
        try addPhoto("deleted", original: try picture(5))
        try addPhoto("kept", original: try picture(6))
        try setShared(true, at: 30)
        await engine.refreshGuestSlots()
        func pass() async {
            _ = await engine.reconcile(sharingScope: .selectedTrips(["chapter"]), localChanges: .unknown)
            await engine.waitForGuestPictures()
        }
        await pass()
        await pass()
        XCTAssertEqual(waiting.count, 2)
        let item = try XCTUnwrap(SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == "deleted" }, in: container.mainContext))
        item.deletedAt = t0
        try container.mainContext.save()
        await pass()
        XCTAssertEqual(waiting.count, 1)
        try setShared(false, at: 60)
        await engine.refreshGuestSlots()
        await pass()
        XCTAssertEqual(waiting, [])
        try setShared(true, at: 120)
        await engine.refreshGuestSlots()
        await pass()
        XCTAssertEqual(waiting.count, 1)
        try await engine.stopAndForget()
        XCTAssertEqual(waiting, [])
        XCTAssertEqual(previewed(fake, guestZone), [])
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
        try share(["chapter"])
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

    /// The same file lies in both libraries. Once this person stops sharing the
    /// photo, the picture the guest sent for it stays neither there nor here.
    func testAPictureTakenOutHereLeavesNoFile() async throws {
        try await takeOutAPicture(isGoneAlready: false, isTold: false)
    }

    /// The deletion landed and its answer was lost.
    func testAPictureTakenOutWithoutAnAnswerLeavesNoFile() async throws {
        try await takeOutAPicture(isGoneAlready: true, isTold: false)
    }

    /// Another device of this person's was faster.
    func testAPictureTakenOutByAnotherDeviceLeavesNoFile() async throws {
        try await takeOutAPicture(isGoneAlready: true, isTold: true)
    }

    private func takeOutAPicture(isGoneAlready: Bool, isTold: Bool) async throws {
        let mine = try picture(1), theirs = try picture(3)
        try addPhoto("mine", preview: mine)
        try share(["chapter"])
        let fake = FakeCloudSyncBackend(
            initialZones: [sharedZone, ownZone, guestZone], initialRecords: [try previewRecord("mine", theirs, in: guestZone)])
        let engine = try await start(fake)
        await passes(engine)
        XCTAssertEqual(pictures.aside.data(mediaID: "mine"), theirs)
        try setShared(false, at: 60)
        await engine.refreshGuestSlots()
        if isGoneAlready {
            _ = await engine.reconcile(sharingScope: .selectedTrips(["chapter"]), localChanges: .unknown)
            let name = SyncRecordName.make(type: .previewAsset, id: SharedPreview.recordID(mediaID: "mine"))
            let gone: (id: CKRecord.ID, type: CKRecord.RecordType) = (
                CKRecord.ID(recordName: name, zoneID: guestZone), SyncRecordType.previewAsset.rawValue)
            fake.removeSeededRecord(gone.id)
            if isTold { await engine.applyFetched(modifications: [], deletions: [gone]) }
        }
        await passes(engine)
        XCTAssertEqual(previewed(fake, guestZone), [])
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
        // A new tag says who made it, one from before does not.
        let context = container.mainContext
        let one = try XCTUnwrap(SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == "one" }, in: context))
        let new = try Tag.lookupOrCreate(displayName: "sea", in: context), old = Tag(id: "old-tag", displayName: "harbour")
        context.insert(old)
        one.addTag(new, context: context)
        context.insert(MediaTag(id: "one:old-tag", mediaID: "one", tagID: "old-tag", mediaItem: one, tag: old))
        try context.save()
        let tags: [(SyncRecordType, String)] = [
            (.tag, new.id), (.tag, old.id), (.mediaTag, "one:" + new.id), (.mediaTag, "one:" + old.id)]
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
        let ownSaves = fake.recordSaveCounts(in: ownZone)
        for (type, id) in tags {
            let shared = CKRecord.ID(recordName: SyncRecordName.make(type: type, id: id), zoneID: sharedZone)
            let own = CKRecord.ID(recordName: OwnZoneRecordName.make(type: type, wireID: id, key: ownKey), zoneID: ownZone)
            XCTAssertEqual(saves[shared], 1, id)
            XCTAssertEqual(ownSaves[own], 1, id)
        }
        XCTAssertEqual(try SyncModelCoding.find(Tag.self, #Predicate { $0.id == "old-tag" }, in: ModelContext(container))?.updatedBy, nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: previews.zonesFolder.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: previews.madeFolder.path))
        await engine.stop()
    }

    func testOnlyTheGuestsOwnVoiceIsKept() async throws {
        try addPhoto("mine", preview: try picture(1))
        let url = folder.appending(path: "own.m4a")
        try SyntheticAudioFixture.writeM4A(to: url, durationSeconds: 0.8, frequencyHz: 440)
        for (id, account) in [("my-voice", MomentsAccount.localID), ("partners-voice", partner)] {
            let kept = try VoiceAudioStore.storeSyncedAudio(from: url, voiceID: id, bucket: .own, in: voices)
            container.mainContext.insert(VoiceMemory(
                id: id, mediaID: "mine", authorAccountID: account, durationSeconds: 0.8, byteCount: kept.byteCount,
                audioSHA256: kept.sha256, createdAt: t0, updatedAt: t0))
        }
        try share(["chapter"])
        let before = try Data(contentsOf: url)
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone], initialRecords: [
            try voiceRecord("from-guest", of: guest, on: "mine", hertz: 520),
            try voiceRecord("from-stranger", of: "_synthetic-stranger", on: "mine", hertz: 560),
            try voiceRecord("my-voice", of: guest, on: "mine", hertz: 600),
            try voiceRecord("partners-voice", of: guest, on: "mine", hertz: 640),
            // The same file name as "my-voice", once trimmed.
            try voiceRecord(" my-voice", of: owner, on: "theirs", hertz: 680)])
        let engine = try await start(fake)
        await passes(engine)
        XCTAssertNotNil(VoiceAudioStore.existingAudioFileURL(for: "from-guest", in: voices))
        XCTAssertNil(VoiceAudioStore.existingAudioFileURL(for: "from-stranger", in: voices))
        // Taking them out again takes no file but the guest's.
        let gone = ["from-guest", "my-voice", "partners-voice", " my-voice"].map { (id: String) -> (id: CKRecord.ID, type: CKRecord.RecordType) in
            (CKRecord.ID(recordName: SyncRecordName.make(type: .voiceMemory, id: id), zoneID: guestZone), SyncRecordType.voiceMemory.rawValue)
        }
        // The first try cannot be saved, so the file waits for the second.
        await engine.testSetInjectSaveError { NSError(domain: "SyntheticSave", code: 8) }
        await engine.applyFetched(modifications: [], deletions: gone)
        XCTAssertNotNil(VoiceAudioStore.existingAudioFileURL(for: "from-guest", in: voices))
        await engine.testSetInjectSaveError(nil)
        await engine.applyFetched(modifications: [], deletions: gone)
        XCTAssertNil(VoiceAudioStore.existingAudioFileURL(for: "from-guest", in: voices))
        for id in ["my-voice", "partners-voice"] {
            let kept = try XCTUnwrap(VoiceAudioStore.existingAudioFileURL(for: id, in: voices))
            XCTAssertEqual(try Data(contentsOf: kept.url), before, id)
        }
        let sent = Set(fake.records(in: sharedZone).map { (record: CKRecord) -> String in record.recordID.recordName })
        XCTAssertFalse(sent.contains(SyncRecordName.make(type: .voiceMemory, id: "from-guest")))
        await engine.stop()
    }

    /// The voice comes first and its photo later, with passes in between,
    /// whoever of the two said it: record and file stay, here and in the zone.
    func testAVoiceBeforeItsPhotoIsKept() async throws {
        try share(["chapter"])
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone])
        let engine = try await start(fake)
        await passes(engine)
        let ids = ["from-guest", "from-my-phone"]
        for (id, account) in zip(ids, [guest, owner]) {
            let record = try voiceRecord(id, of: account, on: "theirs", hertz: 520)
            fake.seedRecord(record)
            await engine.testApplyFetched(modifications: [record])
            await passes(engine, 2)
        }
        let photo = try photoRecord("theirs", of: guest, in: guestZone)
        fake.seedRecord(photo)
        await engine.testApplyFetched(modifications: [photo])
        await passes(engine, 2)
        let rows = try ModelContext(container).fetch(FetchDescriptor<VoiceMemory>())
        XCTAssertEqual(Set(rows.map(\.id)), Set(ids))
        let held = Set(fake.records(in: guestZone).map { (record: CKRecord) -> String in record.recordID.recordName })
        for id in ids {
            XCTAssertNotNil(VoiceAudioStore.existingAudioFileURL(for: id, in: voices), id)
            XCTAssertTrue(held.contains(SyncRecordName.make(type: .voiceMemory, id: id)), id)
        }
        await engine.stop()
    }

    /// In a zone of somebody else's, what it may hold is worked out only by a
    /// pass: one more is asked for once a picture is made there.
    func testAPictureForAHostsZoneAsksForOneMorePass() async throws {
        let hostZone = CKRecordZone.ID(zoneName: GuestZone.zoneName(for: guestID), ownerName: "_synthetic-host")
        let host = "_synthetic-host"
        try addPhoto("mine", chapter: "hosts")
        let fake = FakeCloudSyncBackend(initialZones: [hostZone], initialRecords: [
            try record(.trip, "hosts", in: hostZone, ["name": .string("Hosts"), "updatedBy": .string(host)])])
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .sharedDatabase,
            zones: [.init(space: .shared, zoneID: .init(zoneName: SyncStateStore.defaultZoneName, ownerName: partner),
                          stateFolder: folder.appending(path: "state/partners"))],
            accounts: SyncAccountMap(currentAccountID: owner, partnerAccountID: partner),
            previews: previews, deviceID: "dev-files")
        await engine.testAttachFakeSyncBackend(fake)
        let clock = self.clock
        await engine.testConfigureDirectRead(now: { clock.withLock { $0 } }, handler: nil)
        let board = GuestBoard(zones: [hostZone])
        board.noteOwnZone(.readToItsEnd)
        await engine.setGuestBoard(board)
        // The own zone is in this person's other engine, and was read in this pass.
        let ownState = try SyncStateStore(folder: folder.appending(path: "state/own"))
        ownState.setBase(SyncRecord(type: .mediaItem, id: "mine", fields: ["tripID": .reference("hosts")]), recordName: "mine", systemFields: nil)
        let own = SyncCoordinator(
            accounts: SyncAccountMap(currentAccountID: owner, partnerAccountID: partner), state: ownState,
            database: .privateDatabase, space: .own, local: InMemorySyncLocalStore())
        let places = PlaceBoard()
        places.attach(own, guests: true)
        places.beginPass()
        own.noteCompletedRead()
        await engine.setPlaceBoard(places)
        await engine.start()
        try await engine.registerGuestSlot(.init(
            kind: .guest(id: guestID), zoneID: hostZone,
            stateFolder: GuestZone.engineFolder(accountFolder: folder, id: guestID, owned: false)))
        let ready = try picture(8)
        let (gate, open) = AsyncStream<Void>.makeStream()
        await engine.setOwnPreviewFetch { (_: String) async -> Data? in
            for await _ in gate { break }
            return ready
        }
        for _ in 0..<6 {
            clock.withLock { $0 = $0.addingTimeInterval(20) }
            _ = await engine.reconcile(sharingScope: .selectedTrips([]), localChanges: .unknown)
            _ = await engine.syncNow()
        }
        let before = await engine.testGuest(hostZone)
        XCTAssertEqual(before?.owesScope, false)
        XCTAssertNil(try held(fake, hostZone, "mine"))
        open.yield(())
        await engine.waitForGuestPictures()
        let after = await engine.testGuest(hostZone)
        XCTAssertEqual(after?.owesScope, true)
        for _ in 0..<4 {
            own.noteCompletedRead()
            await passes(engine, 1)
        }
        XCTAssertEqual(try held(fake, hostZone, "mine"), SharedPreview.sha256(ready))
        await engine.stop()
    }

    func testATagKnowsWhoMadeIt() throws {
        let context = container.mainContext
        let item = MediaItem(id: "photo", captureDate: t0, updatedAt: t0)
        context.insert(item)
        let tag = try Tag.lookupOrCreate(displayName: "sea", in: context)
        XCTAssertEqual(tag.updatedBy, MomentsAccount.localID)
        item.addTag(tag, context: context)
        try context.save()
        XCTAssertEqual(try context.fetch(FetchDescriptor<MediaTag>()).map(\.updatedBy), [MomentsAccount.localID])

        let theirs = Tag(displayName: "harbour", updatedBy: partner)
        context.insert(theirs)
        XCTAssertEqual(try Tag.lookupOrCreate(displayName: "harbour", in: context).updatedBy, partner, "Using it does not make it")
    }
}
