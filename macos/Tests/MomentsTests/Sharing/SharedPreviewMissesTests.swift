import AppKit
import CloudKit
import MomentsCore
import os
import Photos
import XCTest
@testable import Moments

/// A photo without a usable picture on this Mac is asked for once, not at
/// every sync, and again as soon as it can succeed. The waits themselves are
/// tested in the package (`PreviewMissesTests`).
final class SharedPreviewMissesTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "SharedPreviewMissesTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    func testAPhotoWithoutALocalPictureIsAskedForOnceUntilPhotosHasItAnew() async {
        let files = previews("once")
        let source = photo("asset-once")
        let picture = Self.image()
        let asked = OSAllocatedUnfairLock(initialState: 0)
        let isHere = OSAllocatedUnfairLock(initialState: false)
        func sync() async -> Int {
            await SharedPreviewProducer.produceStreamingForTesting([source], into: files, loadImage: { _ in
                asked.withLock { $0 += 1 }
                return isHere.withLock { $0 } ? picture : nil
            }, onBatch: { _ in true })
        }

        for _ in 0..<3 {
            let made = await sync()
            XCTAssertEqual(made, 0)
        }
        XCTAssertEqual(asked.withLock { $0 }, 1, "asked Photos again although nothing had changed")

        isHere.withLock { $0 = true }
        SharedPreviewMisses.photosChanged(["asset-once"])
        let made = await sync()
        XCTAssertEqual(made, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: files.url(mediaID: source.mediaID).path))
    }

    func testATinyPictureCountsAsNone() async {
        let files = previews("tiny")
        let tiny = Self.image(width: 64, height: 48)
        let asked = OSAllocatedUnfairLock(initialState: 0)
        for _ in 0..<2 {
            _ = await SharedPreviewProducer.produceStreamingForTesting([photo("asset-tiny")], into: files, loadImage: { _ in
                asked.withLock { $0 += 1 }
                return tiny
            }, onBatch: { _ in true })
        }
        XCTAssertEqual(asked.withLock { $0 }, 1)
    }

    func testAStoppedPassIsNotAMiss() async {
        let files = previews("stopped")
        let source = photo("asset-stopped")
        _ = await SharedPreviewProducer.produceStreamingForTesting([source], into: files, loadImage: { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return nil
        }, onBatch: { _ in true })
        let picture = Self.image()
        let made = await SharedPreviewProducer.produceStreamingForTesting([source], into: files, loadImage: { _ in picture }, onBatch: { _ in true })
        XCTAssertEqual(made, 1)
    }

    func testAPictureDownloadedInTheAppIsAskedForAgain() async {
        let files = previews("downloaded")
        let source = photo("asset-downloaded")
        let picture = Self.image()
        _ = await SharedPreviewProducer.produceStreamingForTesting([source], into: files, loadImage: { _ in nil }, onBatch: { _ in true })
        XCTAssertEqual(SharedPreviewMisses.waiting([source], in: files), [source.mediaID])

        let photos = PhotoKitAssetSource(imageRequester: OneImageRequester(picture))
        photos.storeCachedAssetsForTesting(["asset-downloaded": SizedAsset()])
        let size = CGSize(width: 640, height: 480)
        _ = await photos.thumbnailImage(forLocalIdentifier: "asset-downloaded", targetSize: size, networkAccessAllowed: false)
        XCTAssertEqual(SharedPreviewMisses.waiting([source], in: files), [source.mediaID], "nothing was downloaded")
        let shown = await photos.thumbnailImage(forLocalIdentifier: "asset-downloaded", targetSize: size, networkAccessAllowed: true)
        XCTAssertNotNil(shown)
        XCTAssertTrue(SharedPreviewMisses.waiting([source], in: files).isEmpty)
    }

    func testTheOwnZoneRestsWhileThePictureIsMissingAndSendsItOnceItCanBeMade() async throws {
        let files = previews("own")
        let original = folder.appending(path: "original.jpg")
        let source = SharedPreviewProducer.Source(
            mediaID: "file-1", photosLocalIdentifier: nil,
            bookmark: Data((OriginalMediaBookmark.pathFallbackPrefix + original.path).utf8),
            pixelWidth: 640, pixelHeight: 480
        )
        let backend = CountingBackend()
        let transport = makeTransport(backend, files)
        await transport.syncPreviews(desiredMediaIDs: ["file-1"], sources: [source])
        let rests = await transport.testHasCleanDesiredCache()
        XCTAssertTrue(rests, "a photo that waits keeps every later pass from ending at once")

        // The file is back, but nothing told the app: it waits its minute.
        try XCTUnwrap(SharedPreview.render(Self.image())).data.write(to: original)
        await transport.syncPreviews(desiredMediaIDs: ["file-1"], sources: [source])
        XCTAssertEqual(backend.savedCount, 0)

        SharedPreviewMisses.lookAgainAtAll()
        await transport.syncPreviews(desiredMediaIDs: ["file-1"], sources: [source])
        XCTAssertEqual(backend.savedCount, 1)
    }

    /// The shared zone may have made the picture meanwhile.
    func testAPictureMadeElsewhereGoesToTheOwnZoneToo() async throws {
        let files = previews("elsewhere")
        let source = photo("asset-elsewhere")
        let backend = CountingBackend()
        let transport = makeTransport(backend, files)
        await transport.syncPreviews(desiredMediaIDs: [source.mediaID], sources: [source])
        XCTAssertEqual(backend.savedCount, 0)

        _ = try files.write(XCTUnwrap(SharedPreview.render(Self.image())).data, mediaID: source.mediaID)
        await transport.syncPreviews(desiredMediaIDs: [source.mediaID], sources: [])
        XCTAssertEqual(backend.savedCount, 1)
    }

    func testAPhotoThatWaitsHoldsUpNoOther() async throws {
        let files = previews("other")
        let missing = photo("asset-missing")
        let backend = CountingBackend()
        let transport = makeTransport(backend, files)
        await transport.syncPreviews(desiredMediaIDs: [missing.mediaID], sources: [missing])
        _ = try files.write(XCTUnwrap(SharedPreview.render(Self.image())).data, mediaID: "new")
        await transport.syncPreviews(desiredMediaIDs: [missing.mediaID, "new"], sources: [missing])
        XCTAssertEqual(backend.savedCount, 1)
    }

    // MARK: - Helpers

    private func previews(_ name: String) -> SharedPreviewFiles {
        SharedPreviewFiles(folder: folder.appending(path: name, directoryHint: .isDirectory))
    }

    private func photo(_ asset: String) -> SharedPreviewProducer.Source {
        SharedPreviewProducer.Source(mediaID: "media-\(asset)", photosLocalIdentifier: asset, bookmark: nil, pixelWidth: 640, pixelHeight: 480)
    }

    private func makeTransport(_ backend: CountingBackend, _ files: SharedPreviewFiles) -> OwnPreviewTransport {
        OwnPreviewTransport(
            backend: backend,
            zoneID: CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName),
            nameKey: Data(repeating: 0x42, count: 32),
            previews: files,
            scaleEnabled: { true }
        )
    }

    private static func image(width: Int = 640, height: Int = 480) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.setFillColor(red: 0.3, green: 0.5, blue: 0.7, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }
}

private final class CountingBackend: OwnPreviewCloudBackend, @unchecked Sendable {
    private let saved = OSAllocatedUnfairLock(initialState: Set<String>())

    var savedCount: Int { saved.withLock { $0.count } }

    func ensureZone(_ zoneID: CKRecordZone.ID) async throws {}
    func listPresentRecordNames(in zoneID: CKRecordZone.ID) async throws -> Set<String> { saved.withLock { $0 } }
    func modifyRecords(saving: [CKRecord], deleting: [CKRecord.ID]) async throws -> (saved: Set<CKRecord.ID>, deleted: Set<CKRecord.ID>) {
        let ids = Set(saving.map(\.recordID))
        let names = Set(ids.map(\.recordName))
        saved.withLock { $0.formUnion(names) }
        return (ids, Set(deleting))
    }
    func fetchRecord(with id: CKRecord.ID) async throws -> CKRecord? { nil }
}

private final class SizedAsset: PHAsset, @unchecked Sendable {
    override var pixelWidth: Int { 640 }
    override var pixelHeight: Int { 480 }
}

private final class OneImageRequester: PhotoKitImageRequesting, @unchecked Sendable {
    private let image: NSImage

    init(_ image: CGImage) {
        self.image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    func requestImage(
        for asset: PHAsset, targetSize: CGSize, contentMode: PHImageContentMode,
        deliveryMode: PHImageRequestOptionsDeliveryMode, networkAccessAllowed: Bool,
        resultHandler: @escaping (PhotoKitRequestedImage?, [AnyHashable: Any]?) -> Void
    ) -> PHImageRequestID {
        resultHandler(image, nil)
        return 1
    }

    func cancelImageRequest(_ requestID: PHImageRequestID) {}
}
