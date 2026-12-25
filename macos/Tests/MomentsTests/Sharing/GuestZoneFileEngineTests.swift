import CloudKit
import CoreGraphics
import MomentsCore
import os
import SwiftData
import XCTest
@testable import Moments

/// Files and guest zones in the app's engine: whose picture or voice file is
/// written, and which zone gets a picture. All pictures and sounds are made here.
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

    private func shown(_ photo: String) -> Data? { try? Data(contentsOf: previews.url(mediaID: photo)) }

    private func previewed(_ fake: FakeCloudSyncBackend, _ zone: CKRecordZone.ID) -> Set<String> {
        let kept = fake.records(in: zone).filter { (record: CKRecord) -> Bool in record.recordType == SyncRecordType.previewAsset.rawValue }
        return Set(kept.map { (record: CKRecord) -> String in record.recordID.recordName })
    }

    private func previewNames(_ photos: [String]) -> Set<String> {
        Set(photos.map { SyncRecordName.make(type: .previewAsset, id: SharedPreview.recordID(mediaID: $0)) })
    }

    // MARK: Pictures that come in

    /// The guest's zone brings a picture under the ID of every kind of photo:
    /// only the one of the guest's own photo is written.
    func testAGuestsPictureNeverReplacesAnotherOne() async throws {
        let (mine, partners, theirs, wrong) = (try picture(1), try picture(2), try picture(3), try picture(4))
        try addPhoto("mine", preview: mine)
        try addPhoto("partners", of: partner, preview: partners)
        try share([])
        var incoming = [try photoRecord("theirs", of: guest, in: guestZone), try previewRecord("theirs", theirs, in: guestZone)]
        incoming.append(try photoRecord("strangers", of: "_synthetic-stranger", in: guestZone))
        for id in ["mine", "partners", "strangers", "nobodys"] { incoming.append(try previewRecord(id, wrong, in: guestZone)) }
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone], initialRecords: incoming)
        let engine = try await start(fake)
        await passes(engine)
        XCTAssertEqual(shown("theirs"), theirs)
        XCTAssertEqual(shown("mine"), mine)
        XCTAssertEqual(shown("partners"), partners)
        XCTAssertNil(shown("strangers"))
        XCTAssertNil(shown("nobodys"))
        XCTAssertFalse(previewed(fake, sharedZone).contains { previewNames(["theirs", "strangers", "nobodys"]).contains($0) })
        await engine.stop()
    }

    /// A picture that came before its photo is kept aside, also when the app
    /// is closed in between, and written once the photo is known to be the guest's.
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
        XCTAssertTrue(previewed(fake, guestZone).isSuperset(of: previewNames(["later", "never"])), "Not taken for a deletion")
        await first.stop()

        let second = try await start(fake)
        await passes(second)
        let photos = [try photoRecord("later", of: guest, in: guestZone), try photoRecord("never", of: "_synthetic-stranger", in: guestZone)]
        for photo in photos { fake.seedRecord(photo) }
        await second.applyFetched(modifications: photos, deletions: [])
        await passes(second, 2)
        XCTAssertEqual(shown("later"), theirs)
        XCTAssertNil(shown("never"))
        await second.stop()
    }

    /// Today's zone, once there is a guest: a picture under a guest's photo
    /// does not replace the file, and no voice comes for it. The partner's own
    /// photo gets both.
    func testTodaysZoneDoesNotReplaceThemEither() async throws {
        let (theirs, wrong) = (try picture(3), try picture(4))
        try share([])
        let fake = FakeCloudSyncBackend(
            initialZones: [sharedZone, ownZone, guestZone],
            initialRecords: [try photoRecord("theirs", of: guest, in: guestZone), try previewRecord("theirs", theirs, in: guestZone)])
        let engine = try await start(fake)
        await passes(engine)
        XCTAssertEqual(shown("theirs"), theirs)
        await engine.applyFetched(modifications: [
            try previewRecord("theirs", wrong, in: sharedZone),
            try photoRecord("partners", of: partner, in: sharedZone), try previewRecord("partners", wrong, in: sharedZone),
            try voiceRecord("on-guests", of: partner, on: "theirs", hertz: 520, in: sharedZone),
            try voiceRecord("on-partners", of: partner, on: "partners", hertz: 560, in: sharedZone)
        ], deletions: [])
        XCTAssertNil(VoiceAudioStore.existingAudioFileURL(for: "on-guests", in: voices), "Its photo is hidden from this zone")
        XCTAssertNotNil(VoiceAudioStore.existingAudioFileURL(for: "on-partners", in: voices))
        XCTAssertEqual(shown("theirs"), theirs)
        XCTAssertEqual(shown("partners"), wrong)
        await engine.stop()
    }

    /// A chapter taken back from the guest takes their photo along. If this
    /// person then imports the same file, the guest's picture is not used as
    /// their own; shared again, the guest's photo has its picture back.
    func testAPhotoThatLeftDoesNotLeaveItsPictureBehind() async throws {
        let theirs = try picture(3)
        try share(["chapter"])
        let fake = FakeCloudSyncBackend(
            initialZones: [sharedZone, ownZone, guestZone],
            initialRecords: [try photoRecord("same", of: guest, in: guestZone), try previewRecord("same", theirs, in: guestZone)])
        let engine = try await start(fake)
        await passes(engine)
        XCTAssertEqual(shown("same"), theirs)

        try setShared(false, at: 60)
        await engine.refreshGuestSlots()
        await passes(engine, 3)
        XCTAssertNil(try SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == "same" }, in: ModelContext(container)))
        XCTAssertEqual(shown("same"), theirs, "It waits for the photo's return")

        try setShared(true, at: 120)
        await engine.refreshGuestSlots()
        await passes(engine, 3)
        XCTAssertEqual(shown("same"), theirs)

        try setShared(false, at: 180)
        await engine.refreshGuestSlots()
        await passes(engine, 3)
        try addPhoto("same", original: try picture(7))
        await passes(engine)
        XCTAssertNotNil(shown("same"))
        XCTAssertNotEqual(shown("same"), theirs)
        XCTAssertEqual(previewed(fake, sharedZone), previewNames(["same"]))
        await engine.stop()
    }

    /// Two guests have the same file, with the very same picture. Taken back
    /// from both, it is not this person's either.
    func testTwoGuestsWithTheSamePicture() async throws {
        let theirs = try picture(3)
        let secondID = "7c9e6679-7425-40de-944b-e07fc1f90ae7", second = "_synthetic-second"
        let secondZone = CKRecordZone.ID(zoneName: GuestZone.zoneName(for: secondID), ownerName: CKCurrentUserDefaultName)
        try share(["chapter"])
        var other = GuestLedger()
        other.join(accountID: second, at: t0)
        other.scope.record(tripID: "chapter", shared: true, at: t0)
        try CrossDeviceSyncKeys.saveGuestLedger(other, id: secondID, in: container.mainContext)
        try container.mainContext.save()
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone, secondZone], initialRecords: [
            try photoRecord("same", of: guest, in: guestZone), try previewRecord("same", theirs, in: guestZone),
            try photoRecord("same", of: second, in: secondZone), try previewRecord("same", theirs, in: secondZone)])
        let engine = try await start(fake)
        try await engine.registerGuestSlot(.init(
            kind: .guest(id: secondID), zoneID: secondZone,
            stateFolder: GuestZone.engineFolder(accountFolder: folder, id: secondID, owned: true), isOwner: true))
        await passes(engine)
        XCTAssertEqual(shown("same"), theirs)

        try setShared(false, at: 60)
        other.scope.record(tripID: "chapter", shared: false, at: t0.addingTimeInterval(60))
        try CrossDeviceSyncKeys.saveGuestLedger(other, id: secondID, in: container.mainContext)
        try container.mainContext.save()
        await engine.refreshGuestSlots()
        await passes(engine, 3)
        try addPhoto("same", original: try picture(7))
        await passes(engine)
        XCTAssertNotNil(shown("same"))
        XCTAssertNotEqual(shown("same"), theirs)
        XCTAssertEqual(made.withLock { $0 }, ["same"], "Made anew, once")
        XCTAssertEqual(previewed(fake, sharedZone), previewNames(["same"]))
        await engine.stop()
    }

    /// The guest and this person have the same file. Everything the guest had
    /// is gone before this person adds theirs, and the original cannot be read:
    /// the guest's picture stays on screen and goes nowhere, also after a
    /// restart. Once the original is there, a picture is made and goes out.
    func testAGuestsPictureIsNeverSentAsOnesOwn() async throws {
        let theirs = try picture(3)
        try share(["chapter"])
        let fake = FakeCloudSyncBackend(
            initialZones: [sharedZone, ownZone, guestZone],
            initialRecords: [try photoRecord("same", of: guest, in: guestZone), try previewRecord("same", theirs, in: guestZone)])
        var engine = try await start(fake)
        await passes(engine)
        XCTAssertEqual(shown("same"), theirs)
        XCTAssertTrue(previews.isFromAnother(mediaID: "same"))

        try setShared(false, at: 60)
        await engine.refreshGuestSlots()
        await passes(engine, 3)
        try addPhoto("same")
        await passes(engine)
        XCTAssertEqual(shown("same"), theirs, "Nothing better yet")
        XCTAssertEqual(previewed(fake, sharedZone), [])
        await engine.stop()

        engine = try await start(fake)
        await passes(engine)
        XCTAssertEqual(shown("same"), theirs)
        XCTAssertEqual(previewed(fake, sharedZone), [])

        let original = try file("late.jpg", try picture(7))
        let item = try XCTUnwrap(SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == "same" }, in: container.mainContext))
        item.originalBookmarkData = Data((OriginalMediaBookmark.pathFallbackPrefix + original.path).utf8)
        try container.mainContext.save()
        await passes(engine)
        XCTAssertNotNil(shown("same"))
        XCTAssertNotEqual(shown("same"), theirs)
        XCTAssertFalse(previews.isFromAnother(mediaID: "same"))
        XCTAssertEqual(previewed(fake, sharedZone), previewNames(["same"]))
        await engine.stop()
    }

    /// The partner has the same file as a photo this person now shares with a guest.
    func testThePartnersPictureDoesNotGoToAGuest() async throws {
        let theirs = try picture(3)
        _ = try previews.write(theirs, mediaID: "same", from: .another)
        try addPhoto("same")
        try addPhoto("mine", preview: try picture(5))
        try share(["chapter"])
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone])
        let engine = try await start(fake)
        await passes(engine)
        XCTAssertEqual(previewed(fake, guestZone), previewNames(["mine"]))
        XCTAssertEqual(previewed(fake, sharedZone), previewNames(["mine"]))
        XCTAssertEqual(shown("same"), theirs)
        await engine.stop()
    }

    /// A picture may stand before its photo in what a zone brings. This
    /// person's own, from their other Mac, is known as theirs all the same.
    func testOnesOwnPictureFromAnotherMacIsOnesOwn() async throws {
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone], initialRecords: [
            try previewRecord("mine", try picture(5), in: sharedZone), try photoRecord("mine", of: owner, in: sharedZone),
            try previewRecord("theirs", try picture(3), in: sharedZone), try photoRecord("theirs", of: partner, in: sharedZone)])
        let engine = try await start(fake, withGuest: false)
        await passes(engine)
        XCTAssertNotNil(shown("mine"))
        XCTAssertNotNil(shown("theirs"))
        XCTAssertFalse(previews.isFromAnother(mediaID: "mine"))
        XCTAssertTrue(previews.isFromAnother(mediaID: "theirs"))
        await engine.stop()
    }

    // MARK: The mark on a file

    func testTheMarkGoesWithTheFile() throws {
        let data = try picture(3)
        XCTAssertFalse(previews.isFromAnother(mediaID: "a"), "No file")
        _ = try previews.write(data, mediaID: "a", from: .another)
        XCTAssertTrue(previews.isFromAnother(mediaID: "a"))
        XCTAssertEqual(shown("a"), data)

        // Moved and copied, as when the iPhone puts an account's folder away.
        let moved = SharedPreviewFiles(folder: folder.appending(path: "moved"))
        try FileManager.default.moveItem(at: previews.folder, to: moved.folder)
        XCTAssertTrue(moved.isFromAnother(mediaID: "a"))
        try FileManager.default.copyItem(at: moved.folder, to: previews.folder)
        XCTAssertTrue(previews.isFromAnother(mediaID: "a"))

        _ = try previews.write(data, mediaID: "a", from: .own)
        XCTAssertFalse(previews.isFromAnother(mediaID: "a"), "A picture of one's own takes its place")
        _ = try previews.write(data, mediaID: "a", from: .another)
        XCTAssertTrue(previews.isFromAnother(mediaID: "a"))
    }

    /// Stopped before the file has its name, the folder holds what it held:
    /// never another person's picture without its mark.
    func testAWriteThatStopsHalfwayChangesNothing() throws {
        let mine = try picture(5), theirs = try picture(3)
        _ = try previews.write(mine, mediaID: "a", from: .own)
        try theirs.write(to: previews.folder.appending(path: "\(UUID().uuidString).tmp"))
        XCTAssertEqual(shown("a"), mine)
        XCTAssertFalse(previews.isFromAnother(mediaID: "a"))

        // The last step fails: a folder that is not empty has the file's name.
        let blocked = previews.url(mediaID: "b")
        try FileManager.default.createDirectory(at: blocked.appending(path: "in-the-way"), withIntermediateDirectories: true)
        let before = try FileManager.default.contentsOfDirectory(atPath: previews.folder.path).sorted()
        XCTAssertThrowsError(try previews.write(theirs, mediaID: "b", from: .another))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: previews.folder.path).sorted(), before)
    }

    func testAMarkedFileIsMadeAnew() async throws {
        let original = try file("original.jpg", try picture(7))
        let bookmark = Data((OriginalMediaBookmark.pathFallbackPrefix + original.path).utf8)
        let theirs = try picture(3)
        for replaces in [false, true] {
            _ = try previews.write(theirs, mediaID: "a", from: .another)
            let source = SharedPreviewProducer.Source(
                mediaID: "a", photosLocalIdentifier: nil, bookmark: bookmark,
                pixelWidth: 640, pixelHeight: 480, replacesAnothers: replaces)
            XCTAssertEqual(SharedPreviewProducer.isReady(source, in: previews), !replaces)
            _ = await SharedPreviewProducer.produce([source], into: previews)
            XCTAssertEqual(shown("a") == theirs, !replaces)
            XCTAssertEqual(previews.isFromAnother(mediaID: "a"), !replaces)
        }
    }

    private func setShared(_ shared: Bool, at seconds: TimeInterval) throws {
        var ledger = try XCTUnwrap(CrossDeviceSyncKeys.loadGuestLedger(id: guestID, from: container))
        ledger.scope.record(tripID: "chapter", shared: shared, at: t0.addingTimeInterval(seconds))
        try CrossDeviceSyncKeys.saveGuestLedger(ledger, id: guestID, in: container.mainContext)
        try container.mainContext.save()
    }

    // MARK: Voice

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
            try voiceRecord("partners-voice", of: guest, on: "mine", hertz: 640)])
        let engine = try await start(fake)
        await passes(engine)
        XCTAssertNotNil(VoiceAudioStore.existingAudioFileURL(for: "from-guest", in: voices))
        XCTAssertNil(VoiceAudioStore.existingAudioFileURL(for: "from-stranger", in: voices))
        for id in ["my-voice", "partners-voice"] {
            let kept = try XCTUnwrap(VoiceAudioStore.existingAudioFileURL(for: id, in: voices))
            XCTAssertEqual(try Data(contentsOf: kept.url), before, id)
        }
        let sent = Set(fake.records(in: sharedZone).map { (record: CKRecord) -> String in record.recordID.recordName })
        XCTAssertFalse(sent.contains(SyncRecordName.make(type: .voiceMemory, id: "from-guest")))
        await engine.stop()
    }

    // MARK: Pictures that go out

    /// One photo is for both, one for today's partner, one for the guest and
    /// one for nobody. Each picture is made once and goes only where its photo is.
    func testEachPictureIsMadeOnceAndGoesWhereItsPhotoIs() async throws {
        let original = try picture(5)
        try addPhoto("both", original: original)
        try addPhoto("guests", chapter: "for-guest", original: original)
        try addPhoto("private", chapter: "for-nobody", original: original)
        try share(["chapter", "for-guest"])
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone])
        let engine = try await start(fake)
        await passes(engine, 8)
        XCTAssertEqual(made.withLock { $0.sorted() }, ["both", "guests"])
        XCTAssertEqual(previewed(fake, sharedZone), previewNames(["both"]))
        XCTAssertEqual(previewed(fake, guestZone), previewNames(["both", "guests"]))
        XCTAssertNil(shown("private"))
        await engine.stop()
    }

    /// Sharing with today's partner ends while a guest stays: the guest's
    /// pictures go on.
    func testTheGuestsPicturesGoOnWithoutTodaysZone() async throws {
        try addPhoto("both", original: try picture(5))
        try share(["chapter"])
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone, guestZone])
        let first = try await start(fake)
        await passes(first)
        await first.stop()
        try addPhoto("later", original: try picture(6))
        let second = try await start(fake, withPartner: false)
        await passes(second)
        XCTAssertEqual(previewed(fake, guestZone), previewNames(["both", "later"]))
        XCTAssertEqual(previewed(fake, sharedZone), previewNames(["both"]))
        await second.stop()
    }

    /// With no guest zone nothing more goes up than before, each thing once.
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
        let saves: [CKRecord.ID: Int] = fake.recordSaveCounts.filter { (id: CKRecord.ID, _: Int) -> Bool in id.zoneID == sharedZone }
        let photos: Set<String> = [SyncRecordName.make(type: .mediaItem, id: "one"), SyncRecordName.make(type: .mediaItem, id: "two"),
                                   SyncRecordName.make(type: .trip, id: "chapter")]
        for name in pictures.union(photos) {
            XCTAssertEqual(saves[CKRecord.ID(recordName: name, zoneID: sharedZone)], 1, name)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appending(path: "guests").path))
        await engine.stop()
    }

    // MARK: Makers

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
