import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Moments

@MainActor
final class PhotoViewerImageCacheTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "PhotoViewerImageCacheTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func makeImage(width: Int = 16, height: Int = 16) -> NSImage {
        NSImage(size: NSSize(width: width, height: height))
    }

    private func makeItem(id: String, bookmarkData: Data? = nil, width: Int = 2_000, height: Int = 1_500) -> MediaItem {
        MediaItem(
            id: id,
            captureDate: Date(timeIntervalSince1970: 1_700_000_000),
            width: width,
            height: height,
            originalBookmarkData: bookmarkData
        )
    }

    private func writeSyntheticJPEG(width: Int, height: Int, to url: URL) throws {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw NSError(domain: "PhotoViewerImageCacheTests", code: 1)
        }
        context.setFillColor(red: 0.4, green: 0.6, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(red: 0.85, green: 0.35, blue: 0.25, alpha: 1)
        for x in stride(from: 0, to: width, by: 16) {
            context.fill(CGRect(x: x, y: 0, width: 6, height: height))
        }
        guard let cgImage = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw NSError(domain: "PhotoViewerImageCacheTests", code: 2)
        }
        CGImageDestinationAddImage(destination, cgImage, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    func testConcurrentLoadsCoalesceIntoSingleDecode() async {
        var decodeCount = 0
        var releaseDecode: CheckedContinuation<Void, Never>?
        var decodeStarted: CheckedContinuation<Void, Never>?
        let expected = makeImage()

        let cache = PhotoViewerImageCache { _, _ in
            decodeCount += 1
            decodeStarted?.resume()
            decodeStarted = nil
            await withCheckedContinuation { continuation in
                releaseDecode = continuation
            }
            return PhotoViewerImageCache.DecodedImage(image: expected, shouldCache: true)
        }

        let item = makeItem(id: "coalesce-1")
        let first = Task { await cache.load(item, allowDownload: true) }
        await withCheckedContinuation { continuation in
            if decodeCount > 0 {
                continuation.resume()
            } else {
                decodeStarted = continuation
            }
        }
        let second = Task { await cache.load(item, allowDownload: true) }
        await Task.yield()

        XCTAssertEqual(decodeCount, 1, "Two concurrent loads for the same (id, allowDownload) must decode only once")
        releaseDecode?.resume()

        let firstImage = await first.value
        let secondImage = await second.value
        XCTAssertEqual(decodeCount, 1)
        XCTAssertTrue(firstImage === expected)
        XCTAssertTrue(secondImage === expected)
        XCTAssertTrue(cache.image(for: item.id) === expected)
    }

    func testConcurrentLoadsWithDifferentAllowDownloadDoNotCoalesce() async {
        var requests: [Bool] = []
        var continuations: [CheckedContinuation<Void, Never>] = []
        var bothStarted: CheckedContinuation<Void, Never>?

        let cache = PhotoViewerImageCache { _, allowDownload in
            requests.append(allowDownload)
            await withCheckedContinuation { continuation in
                continuations.append(continuation)
                if continuations.count == 2 {
                    bothStarted?.resume()
                    bothStarted = nil
                }
            }
            return PhotoViewerImageCache.DecodedImage(image: self.makeImage(), shouldCache: allowDownload)
        }

        let item = makeItem(id: "download-split")
        let localOnly = Task { await cache.load(item, allowDownload: false) }
        let downloadable = Task { await cache.load(item, allowDownload: true) }

        await withCheckedContinuation { continuation in
            if continuations.count == 2 {
                continuation.resume()
            } else {
                bothStarted = continuation
            }
        }

        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(Set(requests), [false, true])

        for continuation in continuations { continuation.resume() }
        let (a, b) = await (localOnly.value, downloadable.value)
        XCTAssertNotNil(a)
        XCTAssertNotNil(b)
        XCTAssertFalse(a === b)
    }

    func testConcurrentLoadsWithDifferentIDsDoNotCoalesce() async {
        var requestedIDs: [String] = []
        var continuations: [CheckedContinuation<Void, Never>] = []
        var bothStarted: CheckedContinuation<Void, Never>?

        let cache = PhotoViewerImageCache { item, _ in
            requestedIDs.append(item.id)
            await withCheckedContinuation { continuation in
                continuations.append(continuation)
                if continuations.count == 2 {
                    bothStarted?.resume()
                    bothStarted = nil
                }
            }
            return PhotoViewerImageCache.DecodedImage(image: self.makeImage(), shouldCache: true)
        }

        let itemA = makeItem(id: "photo-a")
        let itemB = makeItem(id: "photo-b")
        let taskA = Task { await cache.load(itemA, allowDownload: true) }
        let taskB = Task { await cache.load(itemB, allowDownload: true) }

        await withCheckedContinuation { continuation in
            if continuations.count == 2 {
                continuation.resume()
            } else {
                bothStarted = continuation
            }
        }

        XCTAssertEqual(Set(requestedIDs), ["photo-a", "photo-b"])
        for continuation in continuations { continuation.resume() }
        let (imgA, imgB) = await (taskA.value, taskB.value)
        XCTAssertNotNil(imgA)
        XCTAssertNotNil(imgB)
        XCTAssertFalse(imgA === imgB)
    }

    func testForgetDuringInFlightPreventsStaleCacheWriteAndAllowsFreshLoad() async {
        var decodeCount = 0
        var continuations: [CheckedContinuation<Void, Never>] = []
        var startedCount = 0
        var waitingForStart: (target: Int, continuation: CheckedContinuation<Void, Never>)?
        let staleImage = makeImage(width: 10, height: 10)
        let freshImage = makeImage(width: 20, height: 20)

        let cache = PhotoViewerImageCache { _, _ in
            decodeCount += 1
            let call = decodeCount
            await withCheckedContinuation { continuation in
                continuations.append(continuation)
                startedCount += 1
                if let waiting = waitingForStart, startedCount >= waiting.target {
                    waitingForStart = nil
                    waiting.continuation.resume()
                }
            }
            return PhotoViewerImageCache.DecodedImage(image: call == 1 ? staleImage : freshImage, shouldCache: true)
        }

        let item = makeItem(id: "edited-photo")
        let first = Task { await cache.load(item, allowDownload: true) }
        await withCheckedContinuation { continuation in
            if startedCount >= 1 {
                continuation.resume()
            } else {
                waitingForStart = (1, continuation)
            }
        }

        cache.forget([item.id])

        let second = Task { await cache.load(item, allowDownload: true) }
        await withCheckedContinuation { continuation in
            if startedCount >= 2 {
                continuation.resume()
            } else {
                waitingForStart = (2, continuation)
            }
        }

        // Stale load finishes first: must not populate the cache or evict the fresh in-flight entry.
        continuations[0].resume()
        _ = await first.value
        XCTAssertNil(cache.image(for: item.id))

        // Fresh load finishes second: must populate the cache.
        continuations[1].resume()
        let secondResult = await second.value
        XCTAssertEqual(decodeCount, 2)
        XCTAssertTrue(secondResult === freshImage)
        XCTAssertTrue(cache.image(for: item.id) === freshImage)
    }

    func testUncachedSmallCopyCoalescesAndCleansUpInFlight() async {
        var decodeCount = 0
        var releaseFirst: CheckedContinuation<Void, Never>?
        var firstStarted: CheckedContinuation<Void, Never>?

        let cache = PhotoViewerImageCache { _, _ in
            decodeCount += 1
            let call = decodeCount
            if call == 1 {
                firstStarted?.resume()
                firstStarted = nil
                await withCheckedContinuation { continuation in
                    releaseFirst = continuation
                }
            }
            return PhotoViewerImageCache.DecodedImage(image: self.makeImage(), shouldCache: false)
        }

        let item = makeItem(id: "icloud-small")
        let first = Task { await cache.load(item, allowDownload: false) }
        await withCheckedContinuation { continuation in
            if decodeCount > 0 {
                continuation.resume()
            } else {
                firstStarted = continuation
            }
        }
        let second = Task { await cache.load(item, allowDownload: false) }
        await Task.yield()

        XCTAssertEqual(decodeCount, 1)
        releaseFirst?.resume()
        let (a, b) = await (first.value, second.value)
        XCTAssertNotNil(a)
        XCTAssertTrue(a === b)
        XCTAssertNil(cache.image(for: item.id), "Small copies must stay uncached")

        // After the coalesced load finishes, a subsequent load must not hit a stale in-flight entry.
        let third = await cache.load(item, allowDownload: false)
        XCTAssertNotNil(third)
        XCTAssertEqual(decodeCount, 2)
    }

    func testCancellingFirstCallerDoesNotBreakSecondCoalescedCaller() async {
        var decodeCount = 0
        var releaseDecode: CheckedContinuation<Void, Never>?
        var decodeStarted: CheckedContinuation<Void, Never>?
        let expected = makeImage()

        let cache = PhotoViewerImageCache { _, _ in
            decodeCount += 1
            decodeStarted?.resume()
            decodeStarted = nil
            await withCheckedContinuation { continuation in
                releaseDecode = continuation
            }
            return PhotoViewerImageCache.DecodedImage(image: expected, shouldCache: true)
        }

        let item = makeItem(id: "cancel-first")
        let first = Task { await cache.load(item, allowDownload: true) }
        await withCheckedContinuation { continuation in
            if decodeCount > 0 {
                continuation.resume()
            } else {
                decodeStarted = continuation
            }
        }
        let second = Task { await cache.load(item, allowDownload: true) }
        await Task.yield()

        first.cancel()
        releaseDecode?.resume()

        let secondImage = await second.value
        _ = await first.value
        XCTAssertEqual(decodeCount, 1)
        XCTAssertTrue(secondImage === expected)
        XCTAssertTrue(cache.image(for: item.id) === expected)
    }

    func testDefaultDecodeCoalescesRealFileLoads() async throws {
        let photo = folder.appending(path: "large.jpg")
        try writeSyntheticJPEG(width: 2_000, height: 1_500, to: photo)
        let bookmark = Data(OriginalMediaBookmark.pathFallbackPrefix.utf8) + Data(photo.path.utf8)
        let item = makeItem(id: "real-file-1", bookmarkData: bookmark, width: 2_000, height: 1_500)
        let cache = PhotoViewerImageCache()

        async let first = cache.load(item, allowDownload: true)
        async let second = cache.load(item, allowDownload: true)
        let (a, b) = await (first, second)

        XCTAssertNotNil(a)
        XCTAssertTrue(a === b, "Concurrent real-file loads must share the single decoded NSImage")
        XCTAssertTrue(cache.image(for: item.id) === a)
    }
}
