import CloudKit
import CoreGraphics
import Foundation
import os
import SwiftData
import XCTest
@testable import Moments
@testable import MomentsCore

/// A photo edited in Apple Photos after its small copy was made: the copy is
/// made again and sent, and until then the one that is there stays.
final class SharedPreviewLooksTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_786_100_000)
    private var folder: URL!
    private var containers: [ModelContainer] = []

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "SharedPreviewLooksTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        containers.removeAll()
        SharedPreviewLooks.forgetMemoryForTesting()
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    // MARK: Helpers

    private static func image(_ width: Int, _ height: Int, red: CGFloat) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(red: red, green: 0.4, blue: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    private func copy(_ width: Int, _ height: Int, red: CGFloat) throws -> SharedPreview.Rendered {
        try XCTUnwrap(SharedPreview.render(Self.image(width, height, red: red)))
    }

    /// Notes one edit. `now` is what Photos gives when it is asked; only
    /// asked when Photos did not say what changed.
    private func follow(
        _ id: String, width: Int = 400, height: Int = 400, adjusted: Bool = true, isNewPicture: Bool = true,
        in files: SharedPreviewFiles, now: SharedPreviewLooks.Picture? = nil
    ) async {
        let edit = SharedPreviewLooks.Edit(
            mediaID: id, photosLocalIdentifier: "synthetic-" + id, width: width, height: height,
            hasAdjustments: adjusted, isNewPicture: isNewPicture
        )
        let kept = await SharedPreviewLooks.follow([edit], in: files, load: { _ in now })
        XCTAssertTrue(kept)
    }

    private func source(_ id: String, bookmark: Data? = nil) -> SharedPreviewProducer.Source {
        SharedPreviewProducer.Source(mediaID: id, photosLocalIdentifier: nil, bookmark: bookmark, pixelWidth: 640, pixelHeight: 480)
    }

    private func status(_ id: String, in files: SharedPreviewFiles) -> SharedPreviewProducer.PreviewFileStatus {
        SharedPreviewProducer.previewFileStatus(at: files.url(mediaID: id), originalWidth: 640, originalHeight: 480)
    }

    private func make(
        _ id: String, into files: SharedPreviewFiles, load: @escaping @Sendable () async -> CGImage?
    ) async -> Int {
        await SharedPreviewProducer.produceStreamingForTesting(
            [source(id)], into: files, loadImage: { _ in await load() }, onBatch: { _ in true }
        )
    }

    // MARK: The copy on this Mac

    func testAnEditedPhotosCopyIsMadeAgainAndTheEarlierOneNeverCountsAgain() async throws {
        let files = SharedPreviewFiles(folder: folder.appending(path: "copies", directoryHint: .isDirectory))
        let full = try copy(640, 480, red: 0.2)
        let cropped = try copy(400, 400, red: 0.8)
        _ = try files.write(full.data, mediaID: "p")
        XCTAssertEqual(status("p", in: files), .valid)

        await follow("p", in: files)
        XCTAssertEqual(status("p", in: files), .degraded)
        XCTAssertEqual(files.data(mediaID: "p"), full.data, "it stays until the new one is made")

        // The app was closed before the new copy was made.
        SharedPreviewLooks.forgetMemoryForTesting()
        SharedPreviewProducer.clearDegradedFileCache()
        XCTAssertEqual(status("p", in: files), .degraded)

        let missing = await make("p", into: files) { nil }
        XCTAssertEqual(missing, 0, "the edited picture is only in iCloud")
        let old = await make("p", into: files) { Self.image(640, 480, red: 0.2) }
        XCTAssertEqual(old, 0, "Photos still gives the picture from before")
        XCTAssertEqual(files.data(mediaID: "p"), full.data)

        let made = await make("p", into: files) { Self.image(400, 400, red: 0.8) }
        XCTAssertEqual(made, 1)
        XCTAssertEqual(files.data(mediaID: "p"), cropped.data)
        XCTAssertEqual(status("p", in: files), .valid)

        // Another device sends the copy from before the edit.
        _ = try files.write(full.data, mediaID: "p")
        XCTAssertEqual(status("p", in: files), .degraded)
    }

    func testAPictureReadBeforeASecondEditIsNotWrittenAfterIt() async throws {
        let files = SharedPreviewFiles(folder: folder.appending(path: "twice", directoryHint: .isDirectory))
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let second = SharedPreviewLooks.Edit(
            mediaID: "p", photosLocalIdentifier: "synthetic-p", width: 400, height: 400, hasAdjustments: true, isNewPicture: true
        )
        let made = await make("p", into: files) {
            let read: Int = reads.withLock { $0 += 1; return $0 }
            guard read == 1 else { return Self.image(400, 400, red: 0.8) }
            _ = await SharedPreviewLooks.follow([second], in: files, load: { _ in nil })
            return Self.image(400, 400, red: 0.5)
        }
        XCTAssertEqual(made, 1)
        XCTAssertEqual(reads.withLock { $0 }, 2, "read again at once")
        XCTAssertEqual(files.data(mediaID: "p"), try copy(400, 400, red: 0.8).data)
    }

    func testBackToTheOriginalTakesTheFirstCopyAgain() async throws {
        let files = SharedPreviewFiles(folder: folder.appending(path: "back", directoryHint: .isDirectory))
        let full = try copy(640, 480, red: 0.2)
        _ = try files.write(full.data, mediaID: "p")
        await follow("p", in: files)
        _ = await make("p", into: files) { Self.image(400, 400, red: 0.8) }
        await follow("p", width: 640, height: 480, adjusted: false, in: files)
        let made = await make("p", into: files) { Self.image(640, 480, red: 0.2) }
        XCTAssertEqual(made, 1)
        XCTAssertEqual(files.data(mediaID: "p"), full.data)
        XCTAssertEqual(status("p", in: files), .valid)
    }

    private func store(_ id: String, _ image: CGImage, isCurrent: Bool, in files: SharedPreviewFiles) throws -> Bool {
        SharedPreviewLooks.store(
            try XCTUnwrap(SharedPreview.render(image)), of: (image, isCurrent), mediaID: id, in: files,
            editCount: SharedPreviewLooks.editCount(mediaID: id, in: files)
        )
    }

    /// The small version Photos keeps of a picture in iCloud may show the
    /// photo from before the edit.
    func testASmallVersionIsTakenOnlyWhenItsShapeShowsTheEdit() async throws {
        let files = SharedPreviewFiles(folder: folder.appending(path: "small", directoryHint: .isDirectory))
        let full = try copy(640, 480, red: 0.2)
        let edited = try copy(640, 480, red: 0.8)
        _ = try files.write(full.data, mediaID: "p")
        await follow("p", width: 640, height: 480, in: files)
        // The other Mac's copy of the edit arrives, Photos here is behind.
        _ = try files.write(edited.data, mediaID: "p")
        XCTAssertFalse(try store("p", Self.image(400, 300, red: 0.2), isCurrent: false, in: files))
        XCTAssertEqual(files.data(mediaID: "p"), edited.data)
        XCTAssertTrue(try store("p", Self.image(640, 480, red: 0.8), isCurrent: true, in: files))
        XCTAssertEqual(status("p", in: files), .valid)

        _ = try files.write(full.data, mediaID: "cropped")
        await follow("cropped", in: files)
        XCTAssertFalse(try store("cropped", Self.image(400, 300, red: 0.2), isCurrent: false, in: files))
        XCTAssertTrue(try store("cropped", Self.image(300, 300, red: 0.2), isCurrent: false, in: files))
        XCTAssertEqual(status("cropped", in: files), .valid)
    }

    /// Photos only says that something changed while Moments was closed.
    func testAChangeWhileClosedCountsOnlyWhenThePictureIsAnother() async throws {
        let files = SharedPreviewFiles(folder: folder.appending(path: "closed", directoryHint: .isDirectory))
        let same = Self.image(640, 480, red: 0.2)
        let other = Self.image(640, 480, red: 0.8)
        func expect(
            _ expected: SharedPreviewProducer.PreviewFileStatus, _ id: String, now: SharedPreviewLooks.Picture?,
            width: Int = 640, height: Int = 480, adjusted: Bool = true, line: UInt = #line
        ) async throws {
            _ = try files.write(try copy(640, 480, red: 0.2).data, mediaID: id)
            await follow(id, width: width, height: height, adjusted: adjusted, isNewPicture: false, in: files, now: now)
            XCTAssertEqual(status(id, in: files), expected, line: line)
        }
        try await expect(.valid, "favorite", now: (same, true))
        // Undecided: the copy stays, and is made again from the full picture.
        try await expect(.degraded, "favorite-in-icloud", now: (Self.image(400, 300, red: 0.2), false))
        try await expect(.degraded, "covered", now: (other, true))
        try await expect(.degraded, "covered-in-icloud", now: (other, false))
        try await expect(.degraded, "cropped", now: nil, width: 400, height: 400)
        try await expect(.degraded, "reverted", now: nil, width: 480, height: 480, adjusted: false)
        try await expect(.valid, "never-edited", now: (other, true), adjusted: false)
    }

    /// Edited when it was shared, then back to the original in the same shape.
    func testBackToTheOriginalOfAPhotoSharedEdited() async throws {
        let files = SharedPreviewFiles(folder: folder.appending(path: "revert", directoryHint: .isDirectory))
        for id in ["reverted", "untouched"] { _ = try files.write(try copy(640, 480, red: 0.8).data, mediaID: id) }
        await follow("reverted", width: 640, height: 480, adjusted: false, in: files, now: (Self.image(640, 480, red: 0.2), true))
        await follow("untouched", width: 640, height: 480, adjusted: false, in: files, now: (Self.image(640, 480, red: 0.8), true))
        XCTAssertEqual(status("reverted", in: files), .degraded)
        XCTAssertEqual(status("untouched", in: files), .valid)
        // This Mac has no copy, the own zone may have one.
        await follow("elsewhere", width: 640, height: 480, adjusted: false, in: files)
        XCTAssertTrue(SharedPreviewLooks.isOwed(mediaID: "elsewhere", in: files))
        await follow("favorite", width: 640, height: 480, adjusted: false, isNewPicture: false, in: files)
        XCTAssertFalse(SharedPreviewLooks.isOwed(mediaID: "favorite", in: files))
    }

    // MARK: What is sent

    @MainActor
    func testTheNewCopyIsSentToThePartnerAndNothingIsDeleted() async throws {
        let original = folder.appending(path: "original.jpg")
        let full = try copy(640, 480, red: 0.2)
        let cropped = try XCTUnwrap(SharedPreview.render(try XCTUnwrap(
            ImageDecoding.thumbnail(at: try writeOriginal(try copy(400, 400, red: 0.8), to: original), maxPixelSize: 2048)
        )))
        try full.data.write(to: original)

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let context = container.mainContext
        let trip = Trip(id: "t", name: "Synthetic", updatedAt: t0)
        context.insert(trip)
        let item = MediaItem(id: "p", captureDate: t0, width: 640, height: 480, title: "Synthetic", trip: trip, updatedAt: t0)
        item.ownerAccountID = MomentsAccount.localID
        item.originalBookmarkData = Data((OriginalMediaBookmark.pathFallbackPrefix + original.path).utf8)
        context.insert(item)
        try context.save()

        let zoneID = CKRecordZone.ID(zoneName: SharingController.zoneName, ownerName: CKCurrentUserDefaultName)
        let files = SharedPreviewFiles(folder: folder.appending(path: "sent", directoryHint: .isDirectory))
        let state = folder.appending(path: "state", directoryHint: .isDirectory)
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase,
            zones: [CloudSyncEngine.ZoneRegistration(space: .shared, zoneID: zoneID, stateFolder: state)],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner"),
            previews: files, scaleEnabled: { true }
        )
        _ = await engine.reconcile(sharingScope: .selectedTrips(["t"]))
        _ = await engine.waitForSharedPreviewStream()
        await engine.testMarkZoneComplete(for: .shared)
        while !(await engine.testSendAndConfirmNextBatch(for: .shared).isEmpty) {}
        let before = files.data(mediaID: "p")
        XCTAssertNotNil(before)

        // Edited, but the edited picture is not here yet.
        try FileManager.default.removeItem(at: original)
        await follow("p", in: files)
        _ = await engine.reconcile(sharingScope: .selectedTrips(["t"]))
        _ = await engine.waitForSharedPreviewStream()
        let waiting = await engine.testPendingKeys(for: zoneID)
        XCTAssertTrue(waiting.saves.isEmpty)
        XCTAssertTrue(waiting.deletes.isEmpty, "the photo keeps its picture meanwhile")
        XCTAssertEqual(files.data(mediaID: "p"), before)

        _ = try writeOriginal(try copy(400, 400, red: 0.8), to: original)
        _ = await engine.reconcile(sharingScope: .selectedTrips(["t"]))
        _ = await engine.waitForSharedPreviewStream()
        let key = SyncRecordKey(.previewAsset, SharedPreview.recordID(mediaID: "p"))
        let pending = await engine.testPendingKeys(for: zoneID)
        XCTAssertEqual(Set(pending.saves), [key])
        XCTAssertTrue(pending.deletes.isEmpty)
        XCTAssertEqual(files.data(mediaID: "p"), cropped.data)
        while !(await engine.testSendAndConfirmNextBatch(for: .shared).isEmpty) {}
        _ = await engine.reconcile(sharingScope: .selectedTrips(["t"]))
        let after = await engine.testPendingKeys(for: zoneID)
        XCTAssertTrue(after.saves.isEmpty, "sent once")
    }

    private func writeOriginal(_ picture: SharedPreview.Rendered, to url: URL) throws -> URL {
        try picture.data.write(to: url, options: .atomic)
        return url
    }

    func testTheOwnZoneGetsTheNewCopyOnceAlthoughOneIsThere() async throws {
        let key = Data(repeating: 0x42, count: 32)
        let zoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)
        let files = SharedPreviewFiles(folder: folder.appending(path: "own", directoryHint: .isDirectory))
        _ = try files.write(try copy(640, 480, red: 0.2).data, mediaID: "p")
        let backend = OwnCopiesBackend(names: [OwnPreviewTransport.recordName(mediaID: "p", key: key)])
        let transport = OwnPreviewTransport(backend: backend, zoneID: zoneID, nameKey: key, previews: files, scaleEnabled: { true })
        await transport.syncPreviews(desiredMediaIDs: ["p"], sources: [])
        XCTAssertEqual(backend.sent, 0)

        await follow("p", in: files)
        await transport.syncPreviews(desiredMediaIDs: ["p"], sources: [source("p")])
        XCTAssertEqual(backend.sent, 0, "the copy from before the edit is not sent again")

        _ = await make("p", into: files) { Self.image(400, 400, red: 0.8) }
        backend.fails = true
        await transport.syncPreviews(desiredMediaIDs: ["p"], sources: [])
        backend.fails = false
        await transport.syncPreviews(desiredMediaIDs: ["p"], sources: [])
        XCTAssertEqual(backend.sent, 1, "tried again after the failure")
        await transport.syncPreviews(desiredMediaIDs: ["p"], sources: [])
        XCTAssertEqual(backend.sent, 1)

        // Edited again on a Mac that has no copy: the zone's is replaced too.
        files.remove(mediaID: "p")
        await follow("p", in: files)
        // What may be the picture from before the edit never replaces it.
        XCTAssertTrue(try store("p", Self.image(300, 300, red: 0.8), isCurrent: false, in: files))
        await transport.syncPreviews(desiredMediaIDs: ["p"], sources: [source("p")])
        XCTAssertEqual(backend.sent, 1)
        let original = try writeOriginal(try copy(400, 400, red: 0.5), to: folder.appending(path: "own-original.jpg"))
        let here = source("p", bookmark: Data((OriginalMediaBookmark.pathFallbackPrefix + original.path).utf8))
        await transport.syncPreviews(desiredMediaIDs: ["p"], sources: [here])
        XCTAssertEqual(backend.sent, 2)
    }
}

private final class OwnCopiesBackend: OwnPreviewCloudBackend, @unchecked Sendable {
    private let state: OSAllocatedUnfairLock<(names: Set<String>, sent: Int, fails: Bool)>

    init(names: Set<String>) { state = OSAllocatedUnfairLock(initialState: (names, 0, false)) }

    var sent: Int { state.withLock { $0.sent } }
    var fails: Bool {
        get { state.withLock { $0.fails } }
        set { state.withLock { $0.fails = newValue } }
    }

    func ensureZone(_ zoneID: CKRecordZone.ID) async throws {}
    func listPresentRecordNames(in zoneID: CKRecordZone.ID) async throws -> Set<String> { state.withLock { $0.names } }
    func fetchRecord(with id: CKRecord.ID) async throws -> CKRecord? { nil }

    func modifyRecords(saving: [CKRecord], deleting: [CKRecord.ID]) async throws -> (saved: Set<CKRecord.ID>, deleted: Set<CKRecord.ID>) {
        if fails { throw CKError(.networkFailure) }
        state.withLock { $0.sent += saving.count }
        return (Set(saving.map(\.recordID)), Set(deleting))
    }
}
