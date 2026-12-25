import CloudKit
import CoreGraphics
import MomentsCore
import os
import SwiftData
import XCTest
@testable import Moments

/// Two people imported the same file: each keeps their own picture of it, and
/// the zone the one of whoever's photo it holds. All pictures are made here.
@MainActor
final class SharedZonePreviewTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let owner = "_synthetic-owner", partner = "_synthetic-partner"
    private let sharedZone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
    private let ownZone = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
    private let clock = OSAllocatedUnfairLock(initialState: Date.now)
    private var folder: URL!
    private var container: ModelContainer!
    private var previews: SharedPreviewFiles { SharedPreviewFiles(folder: folder.appending(path: "previews")) }

    override func setUp() async throws {
        folder = try SyntheticAudioFixture.makeVerifiedTempDirectory(name: "SharedZonePreviewTests")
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

    private func passes(_ engine: CloudSyncEngine, _ count: Int = 6) async {
        for _ in 0..<count {
            clock.withLock { $0 = $0.addingTimeInterval(20) }
            _ = await engine.reconcile(sharingScope: .selectedTrips(["chapter"]), localChanges: .unknown)
            await engine.waitForSharedPreviewStream()
            _ = await engine.syncNow()
        }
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

    /// A photo of this person's, with its picture.
    private func addPhoto(_ id: String, chapter: String?, preview: Data) throws {
        let context = container.mainContext
        let trip = try chapter.flatMap { (id: String) in try SyncModelCoding.find(Trip.self, #Predicate { $0.id == id }, in: context) }
        let item = MediaItem(id: id, captureDate: t0, width: 640, height: 480, trip: trip, updatedAt: t0)
        item.ownerAccountID = MomentsAccount.localID
        context.insert(item)
        try context.save()
        _ = try previews.write(preview, mediaID: id)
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

    private func previewRecord(_ photo: String, _ data: Data, in zone: CKRecordZone.ID, withFile: Bool = true) throws -> CKRecord {
        let ref = SyncAssetRef(sha256: SharedPreview.sha256(data), byteCount: data.count, pixelWidth: 0, pixelHeight: 0)
        return try record(.previewAsset, SharedPreview.recordID(mediaID: photo), in: zone,
                          ["mediaID": .reference(photo), "preview": .asset(ref)],
                          file: withFile ? try file("incoming-\(UUID().uuidString).jpg", data) : nil)
    }

    private func shown(_ photo: String) -> Data? { try? Data(contentsOf: previews.url(mediaID: photo)) }

    /// The checksum of the picture the zone has; nil without one.
    private func held(_ fake: FakeCloudSyncBackend, _ photo: String) throws -> String? {
        let name: String = SyncRecordName.make(type: .previewAsset, id: SharedPreview.recordID(mediaID: photo))
        let record = fake.records(in: sharedZone).first { (record: CKRecord) -> Bool in record.recordID.recordName == name }
        guard let url = (record?["preview"] as? CKAsset)?.fileURL else { return nil }
        return SharedPreview.sha256(try Data(contentsOf: url))
    }

    private func previewSaves(_ fake: FakeCloudSyncBackend, _ photo: String) -> Int {
        let name: String = SyncRecordName.make(type: .previewAsset, id: SharedPreview.recordID(mediaID: photo))
        return fake.recordSaveCounts(in: sharedZone)[CKRecord.ID(recordName: name, zoneID: sharedZone)] ?? 0
    }

    // MARK: Tests

    /// The partner shares the file first. This person has it in a chapter of
    /// their own, and shares that photo later.
    func testSharingTheSameFileLaterLeavesThePartnersPicture() async throws {
        let mine = try picture(7), theirs = try picture(3)
        for scale in [true, false] {
            let id = "same-\(scale)"
            try addPhoto(id, chapter: nil, preview: mine)
            let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone], initialRecords: [
                try photoRecord(id, of: partner, in: sharedZone), try previewRecord(id, theirs, in: sharedZone)])
            let engine = try await start(fake, scale: scale)
            await passes(engine)
            XCTAssertEqual(shown(id), mine, "scale \(scale)")

            let item = try XCTUnwrap(SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == id }, in: container.mainContext))
            item.trip = try SyncModelCoding.find(Trip.self, #Predicate { $0.id == "chapter" }, in: container.mainContext)
            item.updatedAt = t0.addingTimeInterval(60)
            try container.mainContext.save()
            await passes(engine)
            XCTAssertEqual(try held(fake, id), SharedPreview.sha256(theirs), "scale \(scale)")
            XCTAssertEqual(previewSaves(fake, id), 0, "scale \(scale)")
            XCTAssertEqual(shown(id), mine, "scale \(scale)")
            await engine.stop()
            try FileManager.default.removeItem(at: folder.appending(path: "state"))
        }
    }

    /// The zone's preview is known here, its file was not downloaded with it.
    func testAPreviewWithoutItsFileIsNotReplaced() async throws {
        let mine = try picture(7)
        try addPhoto("same", chapter: "chapter", preview: mine)
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone], initialRecords: [
            try photoRecord("same", of: partner, in: sharedZone),
            try previewRecord("same", try picture(3), in: sharedZone, withFile: false)])
        let engine = try await start(fake)
        await passes(engine)
        XCTAssertEqual(previewSaves(fake, "same"), 0)
        XCTAssertEqual(shown("same"), mine)
        await engine.stop()
    }

    /// One's other Mac made its own picture, and the zone brings it before the
    /// photo: it is taken once the photo is here, and none goes up.
    func testAnOwnPreviewBeforeItsPhotoIsNotSentAgain() async throws {
        let mine = try picture(7), other = try picture(5)
        try addPhoto("mine", chapter: "chapter", preview: mine)
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone])
        let engine = try await start(fake)
        _ = await engine.syncNow()
        let preview = try previewRecord("mine", other, in: sharedZone), photo = try photoRecord("mine", of: owner, in: sharedZone)
        fake.seedRecord(preview)
        await engine.testApplyFetched(modifications: [preview])
        XCTAssertEqual(shown("mine"), mine, "Whose photo it is, is not known yet")
        fake.seedRecord(photo)
        await engine.testApplyFetched(modifications: [photo])
        XCTAssertEqual(shown("mine"), other)
        await passes(engine)
        XCTAssertEqual(try held(fake, "mine"), SharedPreview.sha256(other))
        XCTAssertEqual(previewSaves(fake, "mine"), 0)
        await engine.stop()
    }

    /// Everything else goes as before: a photo of one's own takes its picture
    /// along, once, and a newer one from one's other Mac is taken.
    func testOnesOwnPictureStillGoesAndComes() async throws {
        let first = try picture(7), newer = try picture(5)
        try addPhoto("mine", chapter: "chapter", preview: first)
        let fake = FakeCloudSyncBackend(initialZones: [sharedZone, ownZone])
        let engine = try await start(fake)
        await passes(engine)
        XCTAssertEqual(try held(fake, "mine"), SharedPreview.sha256(first))
        XCTAssertEqual(previewSaves(fake, "mine"), 1)

        await engine.testApplyFetched(modifications: [try previewRecord("mine", newer, in: sharedZone)])
        XCTAssertEqual(shown("mine"), newer)
        await engine.stop()
    }
}
