import CloudKit
import CoreGraphics
import MomentsCore
import os
import SwiftData
import XCTest
@testable import Moments

/// Another person's picture stays marked and never goes out, into any zone
/// and whoever owns the photo. All pictures are made here.
@MainActor
final class PreviewMarkTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let owner = "_synthetic-owner", partner = "_synthetic-partner"
    private let sharedZone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
    private let ownZone = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
    private let clock = OSAllocatedUnfairLock(initialState: Date.now)
    private var folder: URL!
    private var container: ModelContainer!
    private var previews: SharedPreviewFiles { SharedPreviewFiles(folder: folder.appending(path: "previews")) }

    override func setUp() async throws {
        folder = try SyntheticAudioFixture.makeVerifiedTempDirectory(name: "PreviewMarkTests")
        container = try MomentsPersistence.makeContainer(inMemory: true)
        container.mainContext.insert(Trip(id: "chapter", name: "Chapter", updatedAt: t0))
        try container.mainContext.save()
    }

    override func tearDown() async throws {
        container = nil
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: Helpers

    private func start(_ fake: FakeCloudSyncBackend, withPartner: Bool = true, scale: Bool = true) async throws -> CloudSyncEngine {
        var zones: [CloudSyncEngine.ZoneRegistration] = [
            .init(space: .own, zoneID: ownZone, stateFolder: folder.appending(path: "state/own"),
                  recordNameKey: Data(repeating: 0x44, count: 32))
        ]
        if withPartner { zones.append(.init(space: .shared, zoneID: sharedZone, stateFolder: folder.appending(path: "state/shared"))) }
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase, zones: zones,
            accounts: SyncAccountMap(currentAccountID: owner, partnerAccountID: partner),
            previews: previews, voiceAudioRoot: folder.appending(path: "voices", directoryHint: .isDirectory), deviceID: "dev-marks",
            voiceMemoriesEnabled: { true }, scaleEnabled: { scale })
        await engine.testAttachFakeSyncBackend(fake)
        let clock = self.clock
        await engine.testConfigureDirectRead(now: { clock.withLock { $0 } }, handler: nil)
        await engine.start()
        return engine
    }

    @discardableResult
    private func passes(_ engine: CloudSyncEngine, _ count: Int = 6) async -> CloudSyncEngine.ReconcileOutput {
        var last = CloudSyncEngine.ReconcileOutput()
        for _ in 0..<count {
            clock.withLock { $0 = $0.addingTimeInterval(20) }
            last = await engine.reconcile(sharingScope: .selectedTrips(["chapter"]), localChanges: .unknown)
            await engine.waitForSharedPreviewStream()
            _ = await engine.syncNow()
        }
        return last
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

    private func bookmark(_ url: URL) -> Data { Data((OriginalMediaBookmark.pathFallbackPrefix + url.path).utf8) }

    /// A photo of this person's.
    private func addPhoto(_ id: String, original: URL? = nil) throws {
        let context = container.mainContext
        let trip = try SyncModelCoding.find(Trip.self, #Predicate { $0.id == "chapter" }, in: context)
        let item = MediaItem(id: id, captureDate: t0, width: 640, height: 480, trip: trip, updatedAt: t0)
        item.ownerAccountID = MomentsAccount.localID
        item.originalBookmarkData = original.map { bookmark($0) }
        context.insert(item)
        try context.save()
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

    private func shown(_ photo: String) -> Data? { try? Data(contentsOf: previews.url(mediaID: photo)) }

    /// The checksum of the picture the zone has; nil without one.
    private func held(_ fake: FakeCloudSyncBackend, _ photo: String) throws -> String? {
        let name: String = SyncRecordName.make(type: .previewAsset, id: SharedPreview.recordID(mediaID: photo))
        let record = fake.records(in: sharedZone).first { (record: CKRecord) -> Bool in record.recordID.recordName == name }
        guard let url = (record?["preview"] as? CKAsset)?.fileURL else { return nil }
        return SharedPreview.sha256(try Data(contentsOf: url))
    }

    private func isThere(_ fake: FakeCloudSyncBackend, _ photo: String) -> Bool {
        let name: String = SyncRecordName.make(type: .previewAsset, id: SharedPreview.recordID(mediaID: photo))
        return fake.records(in: sharedZone).contains { (record: CKRecord) -> Bool in record.recordID.recordName == name }
    }

    // MARK: Nothing marked goes out

    /// A third person's picture of a file the partner has too was left in the
    /// folder. The partner's photo comes before its preview.
    func testALeftoverPictureDoesNotGoUpUnderThePartnersPhoto() async throws {
        let leftover = try picture(3)
        for scale in [true, false] {
            let id = "same-\(scale)"
            _ = try previews.write(leftover, mediaID: id, from: .another)
            let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone],
                                            initialRecords: [try photoRecord(id, of: partner, in: sharedZone)])
            let engine = try await start(fake, scale: scale)
            await passes(engine)
            XCTAssertFalse(isThere(fake, id), "scale \(scale)")
            await engine.stop()
            try FileManager.default.removeItem(at: folder.appending(path: "state"))
        }
    }

    /// Without any shared zone, and so without a trace of who else there was.
    func testWithoutASharedZoneTheOwnPhotoStillAsksForItsOwnPicture() async throws {
        _ = try previews.write(try picture(3), mediaID: "same", from: .another)
        try addPhoto("same")
        let fake = FakeCloudSyncBackend(initialZones: [ownZone])
        let engine = try await start(fake, withPartner: false)
        let output = await passes(engine)
        XCTAssertTrue(output.desiredOwnMediaIDs.contains("same"))
        XCTAssertEqual(output.ownPreviewSources.map(\.mediaID), ["same"])
        await engine.stop()
    }

    /// The zone has a good picture from this person's other Mac. Here is only
    /// another person's, and no original: the zone's stays as it is.
    func testAHeldBackPictureDoesNotEmptyTheZones() async throws {
        let good = try picture(5)
        for scale in [true, false] {
            let id = "mine-\(scale)"
            let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone], initialRecords: [
                try photoRecord(id, of: owner, in: sharedZone), try previewRecord(id, good, in: sharedZone)])
            let engine = try await start(fake, scale: scale)
            await passes(engine)
            XCTAssertEqual(shown(id), good, "scale \(scale)")

            _ = try previews.write(try picture(3), mediaID: id, from: .another)
            await passes(engine)
            XCTAssertEqual(try held(fake, id), SharedPreview.sha256(good), "scale \(scale)")
            await engine.stop()
            try FileManager.default.removeItem(at: folder.appending(path: "state"))
        }
    }

    /// Both have the same file, and the zone has the partner's photo of it.
    /// This person gets a picture of their own; the partner's stays in the
    /// zone, else the two Macs would replace each other's for ever.
    func testTheSameFileAsThePartnersIsMadeAnewAndTheirsStays() async throws {
        let theirs = try picture(3)
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone], initialRecords: [
            try photoRecord("same", of: partner, in: sharedZone), try previewRecord("same", theirs, in: sharedZone)])
        let engine = try await start(fake)
        await passes(engine)
        XCTAssertEqual(shown("same"), theirs)
        XCTAssertTrue(previews.isFromAnother(mediaID: "same"))

        let item = try XCTUnwrap(SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == "same" }, in: container.mainContext))
        item.ownerAccountID = MomentsAccount.localID
        item.sourceRaw = "folder"
        item.originalBookmarkData = bookmark(try file("original.jpg", try picture(7)))
        try container.mainContext.save()
        await passes(engine)
        XCTAssertNotEqual(shown("same"), theirs)
        XCTAssertFalse(previews.isFromAnother(mediaID: "same"))
        XCTAssertEqual(try held(fake, "same"), SharedPreview.sha256(theirs))
        await engine.stop()
    }

    /// A zone may bring a picture before its photo, also a page earlier. This
    /// person's own, from their other Mac, is known as theirs all the same.
    func testOnesOwnPictureFromAnotherMacIsOnesOwn() async throws {
        let engine = try await start(FakeCloudSyncBackend(initialZones: [sharedZone, ownZone]))
        await engine.testApplyFetched(modifications: [
            try previewRecord("mine", try picture(5), in: sharedZone), try previewRecord("theirs", try picture(3), in: sharedZone)])
        XCTAssertTrue(previews.isFromAnother(mediaID: "mine"), "Not known yet")
        await engine.testApplyFetched(modifications: [
            try photoRecord("mine", of: owner, in: sharedZone), try photoRecord("theirs", of: partner, in: sharedZone)])
        XCTAssertFalse(previews.isFromAnother(mediaID: "mine"))
        XCTAssertTrue(previews.isFromAnother(mediaID: "theirs"))
        await engine.stop()
    }

    // MARK: The mark on a file

    func testTheMarkGoesWithTheFile() throws {
        let data = try picture(3)
        XCTAssertFalse(previews.isFromAnother(mediaID: "a"), "No file")
        _ = try previews.write(data, mediaID: "a", from: .another)
        previews.settleAsOwn(mediaID: "a")
        XCTAssertTrue(previews.isFromAnother(mediaID: "a"), "Only an undecided one can be settled")
        XCTAssertEqual(shown("a"), data)

        // Moved and copied, as when the iPhone puts an account's folder away.
        let moved = SharedPreviewFiles(folder: folder.appending(path: "moved"))
        try FileManager.default.moveItem(at: previews.folder, to: moved.folder)
        XCTAssertTrue(moved.isFromAnother(mediaID: "a"))
        try FileManager.default.copyItem(at: moved.folder, to: previews.folder)
        XCTAssertTrue(previews.isFromAnother(mediaID: "a"))

        _ = try previews.write(data, mediaID: "a", from: .own)
        XCTAssertFalse(previews.isFromAnother(mediaID: "a"), "A picture of one's own takes its place")
        _ = try previews.write(data, mediaID: "a", from: .undecided)
        XCTAssertTrue(previews.isFromAnother(mediaID: "a"))
        previews.settleAsOwn(mediaID: "a")
        XCTAssertFalse(previews.isFromAnother(mediaID: "a"))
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
        let theirs = try picture(3)
        _ = try previews.write(theirs, mediaID: "a", from: .another)
        func source(_ bookmark: Data?) -> SharedPreviewProducer.Source {
            .init(mediaID: "a", photosLocalIdentifier: nil, bookmark: bookmark, pixelWidth: 640, pixelHeight: 480)
        }
        XCTAssertFalse(SharedPreviewProducer.isReady(source(nil), in: previews))
        _ = await SharedPreviewProducer.produce([source(nil)], into: previews)
        XCTAssertEqual(shown("a"), theirs, "Kept while the original cannot be read")
        _ = await SharedPreviewProducer.produce([source(bookmark(try file("original.jpg", try picture(7))))], into: previews)
        XCTAssertNotEqual(shown("a"), theirs)
        XCTAssertFalse(previews.isFromAnother(mediaID: "a"))
    }
}
