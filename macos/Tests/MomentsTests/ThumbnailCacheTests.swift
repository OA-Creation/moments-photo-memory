import AppKit
import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Moments

/// Thumbnails must show the real photo: folder items from the original file,
/// Apple Photos items from PhotoKit. The generated picture is only for demo
/// items and is never saved in place of a photo that could not be read.
@MainActor
final class ThumbnailCacheTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "ThumbnailCacheTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func testPurgeRejectsLatePreviewAndClearsEverySize() async throws {
        let photo = folder.appending(path: "red.jpg")
        try writeSolidJPEG(red: 255, green: 0, blue: 0, to: photo)
        let directory = folder.appending(path: "cache", directoryHint: .isDirectory)
        let cache = ThumbnailCache(directory: directory, photos: nil)
        let source = ThumbnailSource(id: "reused", bookmark: try photo.bookmarkData())
        for width in [120, 240] {
            let image = await cache.image(for: source, width: width, height: 90)
            XCTAssertNotNil(image)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 2)
        cache.fetchOwnPreview = { [weak cache] id in
            // Finish an old request only after its row has been purged.
            await cache?.removeFiles(for: [id])
            return photo
        }
        let pending = ThumbnailSource(id: source.id, photosLocalIdentifier: "synthetic")
        let late = await cache.image(for: pending, width: 600, height: 450)
        XCTAssertNil(late)
        XCTAssertNil(cache.bestCachedImage(for: source.id))
        for width in [120, 240] {
            XCTAssertNil(cache.cachedImage(for: source.id, width: width, height: 90))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testFolderItemShowsTheOriginalFile() async throws {
        let photo = folder.appending(path: "red.jpg")
        try writeSolidJPEG(red: 255, green: 0, blue: 0, to: photo)
        // The importer stores this fallback when it cannot make a bookmark;
        // outside the sandbox it is not security scoped.
        let bookmark = Data(OriginalMediaBookmark.pathFallbackPrefix.utf8) + Data(photo.path.utf8)
        let cacheFolder = folder.appending(path: "cache", directoryHint: .isDirectory)
        let cache = ThumbnailCache(directory: cacheFolder, photos: nil)

        let image = await cache.image(for: ThumbnailSource(id: "folder-1", bookmark: bookmark), width: 120, height: 90)

        let pixel = try XCTUnwrap(image.flatMap(centrePixel))
        XCTAssertGreaterThan(pixel.red, 200)
        XCTAssertLessThan(pixel.green, 40)
        XCTAssertLessThan(pixel.blue, 40)
        let saved = try FileManager.default.contentsOfDirectory(atPath: cacheFolder.path)
        XCTAssertEqual(saved, ["folder-1-120x90.jpg"])
    }

    func testFolderVideoShowsAFrame() async throws {
        let video = folder.appending(path: "green.mov")
        try await writeSolidVideo(red: 0, green: 255, blue: 0, to: video)
        let bookmark = Data(OriginalMediaBookmark.pathFallbackPrefix.utf8) + Data(video.path.utf8)
        let cacheFolder = folder.appending(path: "cache", directoryHint: .isDirectory)
        let cache = ThumbnailCache(directory: cacheFolder, photos: nil)

        let image = await cache.image(for: ThumbnailSource(id: "video-1", bookmark: bookmark), width: 120, height: 90)

        // H.264 stores YUV, so pure green comes back slightly mixed (red was
        // 67 on the CI Mac). The saved file is the stronger check: a stand-in
        // for an item with an original is never written to the cache.
        let pixel = try XCTUnwrap(image.flatMap(centrePixel))
        XCTAssertLessThan(pixel.red, 110)
        XCTAssertGreaterThan(pixel.green, 180)
        XCTAssertLessThan(pixel.blue, 110)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cacheFolder.path), ["video-1-120x90.jpg"])
    }

    func testPhotosItemShowsThePhotoKitImage() async throws {
        let photos = ThumbnailPhotosSource()
        photos.data = try solidPNG(red: 0, green: 0, blue: 255)
        let cache = ThumbnailCache(directory: folder.appending(path: "cache", directoryHint: .isDirectory), photos: photos)

        let image = await cache.image(for: ThumbnailSource(id: "photos-1", photosLocalIdentifier: "ABC/L0/001"), width: 120, height: 90)

        let pixel = try XCTUnwrap(image.flatMap(centrePixel))
        XCTAssertLessThan(pixel.red, 40)
        XCTAssertGreaterThan(pixel.blue, 200)
        XCTAssertEqual(photos.requests, ["ABC/L0/001"])
        // Like Photos, a thumbnail never downloads the original from iCloud.
        XCTAssertEqual(photos.networkAccess, [false])
    }

    func testUnreadablePhotoIsRetriedInsteadOfSavingTheStandIn() async throws {
        let photos = ThumbnailPhotosSource()
        let cacheFolder = folder.appending(path: "cache", directoryHint: .isDirectory)
        let cache = ThumbnailCache(directory: cacheFolder, photos: photos)
        let source = ThumbnailSource(id: "photos-2", photosLocalIdentifier: "DEF/L0/001")

        let standIn = await cache.image(for: source, width: 120, height: 90)
        XCTAssertNil(standIn, "Unreadable real photos return nil so the cell shows clean warm paper and retries")
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: cacheFolder.path)) ?? [], [])
        XCTAssertNil(cache.cachedImage(for: source.id, width: 120, height: 90))

        // Photos becomes readable (for example after the user allows access).
        photos.data = try solidPNG(red: 0, green: 0, blue: 255)
        let image = await cache.image(for: source, width: 120, height: 90)
        let pixel = try XCTUnwrap(image.flatMap(centrePixel))
        XCTAssertGreaterThan(pixel.blue, 200)
        XCTAssertEqual(photos.requests.count, 2)
    }

    func testNoPhotoKitRequestWithoutAccess() async throws {
        let photos = ThumbnailPhotosSource()
        photos.status = .notDetermined
        photos.data = try solidPNG(red: 0, green: 0, blue: 255)
        let cache = ThumbnailCache(directory: nil, photos: photos)

        _ = await cache.image(for: ThumbnailSource(id: "photos-3", photosLocalIdentifier: "GHI/L0/001"), width: 60, height: 45)

        XCTAssertEqual(photos.requests, [], "Asking PhotoKit before the user allowed access could show the system prompt")
    }

    func testAPhotoEditedInPhotosGetsANewThumbnail() async throws {
        let photos = ThumbnailPhotosSource()
        photos.data = try solidPNG(red: 0, green: 0, blue: 255)
        let cacheFolder = folder.appending(path: "cache", directoryHint: .isDirectory)
        let cache = ThumbnailCache(directory: cacheFolder, photos: photos)
        let edited = ThumbnailSource(id: "photos-4", photosLocalIdentifier: "JKL/L0/001")
        let other = ThumbnailSource(id: "photos-5", photosLocalIdentifier: "MNO/L0/001")
        _ = await cache.image(for: edited, width: 120, height: 90)
        _ = await cache.image(for: other, width: 120, height: 90)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: cacheFolder.path)), ["photos-4-120x90.jpg", "photos-5-120x90.jpg"])

        // Cropped or recoloured in Photos: the saved and the remembered
        // thumbnail both go, and the next load shows the new look.
        photos.data = try solidPNG(red: 255, green: 0, blue: 0)
        await cache.followPhotosEdits(redo: ["photos-4"], ifSavedBefore: [:])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cacheFolder.path), ["photos-5-120x90.jpg"])
        XCTAssertNil(cache.cachedImage(for: edited.id, width: 120, height: 90))
        XCTAssertEqual(cache.editions.count(of: edited.id), 1, "cells showing it load again")
        let image = await cache.image(for: edited, width: 120, height: 90)
        let pixel = try XCTUnwrap(image.flatMap(centrePixel))
        XCTAssertGreaterThan(pixel.red, 200)
        XCTAssertLessThan(pixel.blue, 40)

        // Updated in Photos before its thumbnail was saved: it stays.
        await cache.followPhotosEdits(redo: [], ifSavedBefore: [other.id: Date.distantPast])
        XCTAssertNotNil(cache.cachedImage(for: other.id, width: 120, height: 90))
        XCTAssertEqual(cache.editions.count(of: other.id), 0)
        // Edited after: made again.
        await cache.followPhotosEdits(redo: [], ifSavedBefore: [other.id: Date.now.addingTimeInterval(60)])
        XCTAssertNil(cache.cachedImage(for: other.id, width: 120, height: 90))
        XCTAssertEqual(cache.editions.count(of: other.id), 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cacheFolder.path), ["photos-4-120x90.jpg"])
    }

    func testDirectCGImagePathSkipsThumbnailDataAndWritesJPEG() async throws {
        let photos = DirectCGImagePhotosSource()
        photos.localImages["DIRECT/L0/001"] = try solidImage(width: 1600, height: 1200, red: 20, green: 210, blue: 80)
        let cacheFolder = folder.appending(path: "direct-cache", directoryHint: .isDirectory)
        let cache = ThumbnailCache(directory: cacheFolder, photos: photos)

        let image = await cache.image(for: ThumbnailSource(id: "direct-1", photosLocalIdentifier: "DIRECT/L0/001"), width: 280, height: 280)
        let unwrapped = try XCTUnwrap(image)
        let pixel = try XCTUnwrap(centrePixel(unwrapped))
        XCTAssertGreaterThan(pixel.green, 180)
        XCTAssertLessThan(pixel.red, 50)
        // 1600x1200 into 280x280 aspectFill cover box -> ceil(373.33)=374 wide, round(374*3/4)=281 tall.
        XCTAssertEqual(Int(unwrapped.size.width), 374)
        XCTAssertEqual(Int(unwrapped.size.height), 281)
        XCTAssertEqual(photos.imageRequests.map(\.localIdentifier), ["DIRECT/L0/001"])
        XCTAssertEqual(photos.dataCallCount, 0, "direct CGImage path must never fall back to TIFF/PNG thumbnailData")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cacheFolder.path), ["direct-1-280x280.jpg"])

        // On miss, DirectThumbnailImageSource must also never fall back to thumbnailData.
        let missing = await cache.image(for: ThumbnailSource(id: "direct-miss", photosLocalIdentifier: "DIRECT/L0/MISSING"), width: 280, height: 280)
        XCTAssertNil(missing)
        XCTAssertEqual(photos.dataCallCount, 0, "miss on direct CGImage source must not trigger a second thumbnailData request")
    }

    func testDirectCGImagePathPreservesTwoStageOpportunisticPreviewAndCloudUpgrade() async throws {
        let photos = DirectCGImagePhotosSource()
        photos.localImages["CLOUD/L0/001"] = try solidImage(width: 96, height: 72, red: 220, green: 60, blue: 40)
        photos.cloudImages["CLOUD/L0/001"] = try solidImage(width: 800, height: 600, red: 30, green: 90, blue: 230)
        let cacheFolder = folder.appending(path: "two-stage-cache", directoryHint: .isDirectory)
        let cache = ThumbnailCache(directory: cacheFolder, photos: photos)

        var previewLongEdges: [Int] = []
        let upgraded = await cache.image(
            for: ThumbnailSource(id: "two-stage-1", photosLocalIdentifier: "CLOUD/L0/001"),
            width: 560,
            height: 420,
            allowNetworkAccess: true,
            onOpportunisticPreview: { preview in
                previewLongEdges.append(max(Int(preview.size.width), Int(preview.size.height)))
            }
        )
        await Task.yield()

        let finalImage = try XCTUnwrap(upgraded)
        XCTAssertEqual(Int(finalImage.size.width), 560)
        XCTAssertEqual(Int(finalImage.size.height), 420)
        XCTAssertEqual(previewLongEdges, [96])
        XCTAssertEqual(photos.imageRequests.map(\.networkAccess), [false, true])
        XCTAssertEqual(photos.dataCallCount, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cacheFolder.path), ["two-stage-1-560x420.jpg"])

        // When offline (cloud returns nil), return local preview without poisoning disk/RAM cache.
        photos.localImages["CLOUD/L0/OFFLINE"] = try solidImage(width: 96, height: 72, red: 220, green: 60, blue: 40)
        let offline = await cache.image(
            for: ThumbnailSource(id: "two-stage-offline", photosLocalIdentifier: "CLOUD/L0/OFFLINE"),
            width: 560,
            height: 420,
            allowNetworkAccess: true
        )
        XCTAssertEqual(Int(try XCTUnwrap(offline).size.width), 96)
        XCTAssertNil(cache.cachedImage(for: "two-stage-offline", width: 560, height: 420))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cacheFolder.path), ["two-stage-1-560x420.jpg"])
        XCTAssertEqual(photos.dataCallCount, 0)
    }

    /// More slow iCloud downloads than there are places must not hold up a
    /// thumbnail on disk or a photo that is on this device.
    @MainActor
    func testSlowDownloadsDoNotHoldUpWhatIsOnTheDevice() async throws {
        let photos = HeldDownloadsPhotosSource()
        defer { photos.letThrough() }
        // Large enough to count as sharp, so it asks iCloud for nothing.
        photos.localImages["HERE"] = try solidImage(width: 240, height: 180, red: 0, green: 0, blue: 255)
        photos.cloudImage = try solidImage(red: 255, green: 0, blue: 0)
        let directory = folder.appending(path: "cache", directoryHint: .isDirectory)
        let onDisk = ThumbnailSource(id: "on-disk", photosLocalIdentifier: "HERE")
        let saved = await ThumbnailCache(directory: directory, photos: photos).image(for: onDisk, width: 120, height: 90)
        XCTAssertNotNil(saved)

        let cache = ThumbnailCache(directory: directory, photos: photos)
        let places = ThumbnailCache.maxConcurrentLoads
        let downloads: [Task<ThumbnailImage?, Never>] = (0 ..< places + 3).map { (index: Int) in
            Task { @MainActor in
                await cache.image(for: ThumbnailSource(id: "cloud-\(index)", photosLocalIdentifier: "CLOUD-\(index)"),
                                  width: 120, height: 90, allowNetworkAccess: true)
            }
        }
        try await wait(until: "every download place is taken") { photos.downloading == places }

        let shown = ShownThumbnails()
        for source in [onDisk, ThumbnailSource(id: "here", photosLocalIdentifier: "HERE")] {
            Task { @MainActor in
                if await cache.image(for: source, width: 120, height: 90, allowNetworkAccess: true) != nil { shown.ids.insert(source.id) }
            }
        }
        try await wait(until: "both show while the downloads hang") { shown.ids == ["on-disk", "here"] }
        XCTAssertEqual(photos.downloading, places)

        photos.letThrough()
        for download in downloads {
            let image = await download.value
            XCTAssertNotNil(image)
        }
        XCTAssertLessThanOrEqual(photos.mostDownloading, places)
    }

    /// Scrolling past photos in iCloud leaves no place taken and caches nothing.
    @MainActor
    func testCellsThatScrollAwayDuringADownloadFreeTheirPlaces() async throws {
        let photos = HeldDownloadsPhotosSource()
        photos.cloudImage = try solidImage(red: 255, green: 0, blue: 0)
        let directory = folder.appending(path: "cache", directoryHint: .isDirectory)
        let cache = ThumbnailCache(directory: directory, photos: photos)
        let places = ThumbnailCache.maxConcurrentLoads
        for round in 0 ..< 3 {
            let cells: [Task<ThumbnailImage?, Never>] = (0 ..< places + 3).map { (index: Int) in
                Task { @MainActor in
                    await cache.image(for: ThumbnailSource(id: "gone-\(round)-\(index)", photosLocalIdentifier: "CLOUD-\(index)"),
                                      width: 120, height: 90, allowNetworkAccess: true)
                }
            }
            try await wait(until: "every download place is taken") { photos.downloading == places }
            for cell in cells { cell.cancel() }
            for cell in cells {
                let image = await cell.value
                XCTAssertNil(image)
            }
            try await wait(until: "every download stopped") { photos.downloading == 0 }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testScaledThumbnailPreservesAspectFillColorSpaceAndOrientation() throws {
        // 1. Wide 6000x400 panorama into 1200x900 stays capped at 4096 with sharp short edge.
        let pano = try solidImage(width: 6000, height: 400, red: 90, green: 140, blue: 210)
        let scaledPano = ThumbnailCache.scaledThumbnail(pano, targetWidth: 1200, targetHeight: 900)
        XCTAssertEqual(scaledPano.width, 4096)
        XCTAssertEqual(scaledPano.height, 273)

        // 2. Small image is returned untouched (zero upscale).
        let small = try solidImage(width: 120, height: 90, red: 10, green: 20, blue: 30)
        let scaledSmall = ThumbnailCache.scaledThumbnail(small, targetWidth: 560, targetHeight: 420)
        XCTAssertEqual(scaledSmall.width, 120)
        XCTAssertEqual(scaledSmall.height, 90)

        // 3. Display P3 color space is preserved after downscaling.
        let p3Space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let p3 = try solidImage(width: 1200, height: 900, red: 255, green: 0, blue: 0, colorSpace: p3Space)
        let scaledP3 = ThumbnailCache.scaledThumbnail(p3, targetWidth: 280, targetHeight: 280)
        XCTAssertEqual(scaledP3.width, 374)
        XCTAssertEqual(scaledP3.height, 281)
        XCTAssertEqual(scaledP3.colorSpace?.name, CGColorSpace.displayP3)

        // 4. Grayscale non-RGB source downscales cleanly via fallback RGB space.
        let grayCtx = try XCTUnwrap(CGContext(
            data: nil, width: 1000, height: 500, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        grayCtx.setFillColor(gray: 0.5, alpha: 1)
        grayCtx.fill(CGRect(x: 0, y: 0, width: 1000, height: 500))
        let scaledGray = ThumbnailCache.scaledThumbnail(try XCTUnwrap(grayCtx.makeImage()), targetWidth: 200, targetHeight: 200)
        XCTAssertEqual(scaledGray.width, 400)
        XCTAssertEqual(scaledGray.height, 200)

        // 5. EXIF Orientation 6 NSImage -> PhotoKitAssetSource.cgImage(from:) preserves upright 200x400 orientation.
        let rawCtx = try XCTUnwrap(CGContext(
            data: nil, width: 400, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        rawCtx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        rawCtx.fill(CGRect(x: 0, y: 0, width: 400, height: 200))
        let jpegData = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(jpegData, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try XCTUnwrap(rawCtx.makeImage()), [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let rotatedNSImage = try XCTUnwrap(NSImage(data: jpegData as Data))
        let uprightCG = try XCTUnwrap(PhotoKitAssetSource.cgImage(from: rotatedNSImage))
        XCTAssertEqual(uprightCG.width, 200)
        XCTAssertEqual(uprightCG.height, 400)
    }

    // MARK: - Helpers

    private func solidImage(
        width: Int = 64,
        height: Int = 48,
        red: UInt8,
        green: UInt8,
        blue: UInt8,
        colorSpace: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    ) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: colorSpace,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(colorSpace: colorSpace, components: [CGFloat(red) / 255, CGFloat(green) / 255, CGFloat(blue) / 255, 1])!)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func writeSolidJPEG(red: UInt8, green: UInt8, blue: UInt8, to url: URL) throws {
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try solidImage(red: red, green: green, blue: blue), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    /// One second of a single colour, H.264 in a QuickTime file.
    private func writeSolidVideo(red: UInt8, green: UInt8, blue: UInt8, to url: URL) async throws {
        let width = 64, height = 48
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<30 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 5_000_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels)).assumingMemoryBound(to: UInt8.self)
            let rowBytes = CVPixelBufferGetBytesPerRow(pixels)
            for y in 0..<height {
                for x in 0..<width {
                    let offset = y * rowBytes + x * 4
                    base[offset] = blue; base[offset + 1] = green; base[offset + 2] = red; base[offset + 3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, String(describing: writer.error))
    }

    private func solidPNG(red: UInt8, green: UInt8, blue: UInt8) throws -> Data {
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try solidImage(red: red, green: green, blue: blue), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func centrePixel(_ image: NSImage) -> (red: Int, green: Int, blue: Int)? {
        var rect = CGRect(origin: .zero, size: image.size)
        guard let cgImage = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
        var pixel = [UInt8](repeating: 0, count: 4)
        let drawn = pixel.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            let width = CGFloat(cgImage.width), height = CGFloat(cgImage.height)
            context.draw(cgImage, in: CGRect(x: -width / 2, y: -height / 2, width: width, height: height))
            return true
        }
        return drawn ? (Int(pixel[0]), Int(pixel[1]), Int(pixel[2])) : nil
    }
}

private final class ThumbnailPhotosSource: PhotosAssetSource, @unchecked Sendable {
    var status: PhotosAuthorizationStatus = .authorized
    var data: Data?
    private(set) var requests: [String] = []
    private(set) var networkAccess: [Bool] = []

    var authorizationStatus: PhotosAuthorizationStatus { status }
    func requestAuthorization() async -> PhotosAuthorizationStatus { status }
    func fetchAssets(selection: PhotosImportSelection) async throws -> [PhotosAssetDescriptor] { [] }
    func observeChanges(_ handler: @escaping @Sendable (PhotosChangeEvent) -> Void) -> any PhotosChangeObservation {
        ThumbnailObservation()
    }

    func thumbnailData(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async throws -> Data? {
        requests.append(localIdentifier)
        networkAccess.append(networkAccessAllowed)
        return data
    }

    func thumbnailImage(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async -> CGImage? {
        nil
    }
}

private final class DirectCGImagePhotosSource: PhotosAssetSource, DirectThumbnailImageSource, @unchecked Sendable {
    struct ImageRequest: Equatable {
        let localIdentifier: String
        let networkAccess: Bool
    }

    var status: PhotosAuthorizationStatus = .authorized
    var localImages: [String: CGImage] = [:]
    var cloudImages: [String: CGImage] = [:]
    private let lock = NSLock()
    private var _imageRequests: [ImageRequest] = []
    private var _dataCallCount = 0

    var imageRequests: [ImageRequest] {
        lock.lock()
        defer { lock.unlock() }
        return _imageRequests
    }

    var dataCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _dataCallCount
    }

    var authorizationStatus: PhotosAuthorizationStatus { status }
    func requestAuthorization() async -> PhotosAuthorizationStatus { status }
    func fetchAssets(selection: PhotosImportSelection) async throws -> [PhotosAssetDescriptor] { [] }
    func observeChanges(_ handler: @escaping @Sendable (PhotosChangeEvent) -> Void) -> any PhotosChangeObservation {
        ThumbnailObservation()
    }

    func thumbnailData(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async throws -> Data? {
        lock.lock()
        _dataCallCount += 1
        lock.unlock()
        return nil
    }

    func thumbnailImage(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async -> CGImage? {
        lock.lock()
        _imageRequests.append(ImageRequest(localIdentifier: localIdentifier, networkAccess: networkAccessAllowed))
        lock.unlock()
        return networkAccessAllowed ? cloudImages[localIdentifier] : localImages[localIdentifier]
    }
}

@MainActor
private final class ShownThumbnails {
    var ids: Set<String> = []
}

/// Photos in iCloud whose downloads hang until they are let through.
private final class HeldDownloadsPhotosSource: PhotosAssetSource, DirectThumbnailImageSource, @unchecked Sendable {
    var localImages: [String: CGImage] = [:]
    var cloudImage: CGImage?
    private let lock = NSLock()
    private var isOpen = false
    private var now = 0
    private var most = 0

    var downloading: Int { lock.withLock { now } }
    var mostDownloading: Int { lock.withLock { most } }
    func letThrough() { lock.withLock { isOpen = true } }

    var authorizationStatus: PhotosAuthorizationStatus { .authorized }
    func requestAuthorization() async -> PhotosAuthorizationStatus { .authorized }
    func fetchAssets(selection: PhotosImportSelection) async throws -> [PhotosAssetDescriptor] { [] }
    func observeChanges(_ handler: @escaping @Sendable (PhotosChangeEvent) -> Void) -> any PhotosChangeObservation {
        ThumbnailObservation()
    }

    func thumbnailData(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async throws -> Data? {
        nil
    }

    func thumbnailImage(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async -> CGImage? {
        guard networkAccessAllowed else { return localImages[localIdentifier] }
        lock.withLock {
            now += 1
            most = max(most, now)
        }
        defer { lock.withLock { now -= 1 } }
        while !lock.withLock({ isOpen }) {
            do { try await Task.sleep(for: .milliseconds(5)) } catch { return nil }
        }
        return cloudImage
    }
}

private final class ThumbnailObservation: PhotosChangeObservation {
    func invalidate() {}
}
