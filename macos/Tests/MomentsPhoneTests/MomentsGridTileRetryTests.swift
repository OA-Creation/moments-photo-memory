import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import SwiftData
import UniformTypeIdentifiers
import XCTest
@testable import MomentsPhone

/// A Moments grid tile whose iCloud download failed (offline for a moment,
/// a timeout behind other requests) used to stay gray until the next sync
/// pass or network change; it now asks again while it stays on screen.
@MainActor
final class MomentsGridTileRetryTests: XCTestCase {
    private var folders: [URL] = []
    /// Kept for the test's length: the context dies with its container.
    private var container: ModelContainer?

    override func tearDown() async throws {
        for folder in folders {
            try? FileManager.default.removeItem(at: folder)
        }
        folders.removeAll()
        container = nil
    }

    func testATileWhoseFirstLoadFailedFillsOnRetry() async throws {
        let (thumbnails, photos) = try makeThumbnails(failuresBeforeSuccess: 1)

        let image = await thumbnails.tileImage(
            for: "retry-1",
            size: CGSize(width: 80, height: 80),
            scale: 3,
            retryDelays: [.milliseconds(20), .milliseconds(20)]
        )

        XCTAssertNotNil(image, "the tile must fill once iCloud answers")
        XCTAssertEqual(photos.cloudRequests, 2)
    }

    func testRetriesStopAfterTheLastWait() async throws {
        let (thumbnails, photos) = try makeThumbnails(failuresBeforeSuccess: 10)

        let image = await thumbnails.tileImage(
            for: "retry-1",
            size: CGSize(width: 80, height: 80),
            scale: 3,
            retryDelays: [.milliseconds(10), .milliseconds(10)]
        )

        XCTAssertNil(image)
        XCTAssertEqual(photos.cloudRequests, 3, "one load and one retry per wait, no more")
    }

    func testATileThatScrolledAwayStopsRetrying() async throws {
        let (thumbnails, photos) = try makeThumbnails(failuresBeforeSuccess: 10)

        let task = Task { @MainActor in
            await thumbnails.tileImage(
                for: "retry-1",
                size: CGSize(width: 80, height: 80),
                scale: 3,
                retryDelays: [.seconds(30)]
            )
        }
        while photos.cloudRequests < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        task.cancel()
        let image = await task.value

        XCTAssertNil(image)
        XCTAssertEqual(photos.cloudRequests, 1)
    }

    private func makeThumbnails(failuresBeforeSuccess: Int) throws -> (PhoneThumbnails, FlakyCloudPhotosSource) {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext
        context.insert(MediaItem(id: "retry-1", source: .photos, photosLocalIdentifier: "PH/RETRY/1"))
        try context.save()
        let photos = FlakyCloudPhotosSource(failuresBeforeSuccess: failuresBeforeSuccess, data: try Self.jpeg(side: 300))
        let folder = FileManager.default.temporaryDirectory.appending(path: "GridTileRetry-\(UUID().uuidString)", directoryHint: .isDirectory)
        folders.append(folder)
        let cache = ThumbnailCache(directory: folder, photos: photos)
        return (PhoneThumbnails(store: LibraryStore(), context: context, cache: cache), photos)
    }

    private static func jpeg(side: Int) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: side,
            height: side,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(red: 0.3, green: 0.5, blue: 0.7, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }
}

/// An Optimize Storage photo with nothing on the phone whose iCloud download
/// fails `failuresBeforeSuccess` times before it arrives.
private final class FlakyCloudPhotosSource: PhotosAssetSource, @unchecked Sendable {
    private let lock = NSLock()
    private var failuresLeft: Int
    private var cloudCount = 0
    private let data: Data

    init(failuresBeforeSuccess: Int, data: Data) {
        failuresLeft = failuresBeforeSuccess
        self.data = data
    }

    var cloudRequests: Int { lock.withLock { cloudCount } }

    var authorizationStatus: PhotosAuthorizationStatus { .authorized }
    func requestAuthorization() async -> PhotosAuthorizationStatus { .authorized }
    func fetchAssets(selection: PhotosImportSelection) async throws -> [PhotosAssetDescriptor] { [] }
    func observeChanges(_ handler: @escaping @Sendable (PhotosChangeEvent) -> Void) -> any PhotosChangeObservation {
        NoObservation()
    }

    func thumbnailData(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async throws -> Data? {
        guard networkAccessAllowed else { return nil }
        return lock.withLock { () -> Data? in
            cloudCount += 1
            guard failuresLeft == 0 else {
                failuresLeft -= 1
                return nil
            }
            return data
        }
    }

    func thumbnailImage(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async -> CGImage? {
        nil
    }
}

private final class NoObservation: PhotosChangeObservation {
    func invalidate() {}
}
