import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import MomentsPhone

/// Regression coverage for `ShareExtensionImageProcessor`:
/// - EXIF/GPS/TIFF stripping + timezone-aware `OffsetTimeOriginal` capture date
/// - Offline coarse city/town `placeName` extraction via shipped `OfflineTowns.bin`
/// - Transparent PNG opaque sRGB white-matte redraw (no black background)
/// - 9 large-image downscaling to <=2048 px with lead-only preview generation
/// - `UIImage`-only and `NSItemProvider` file-representation loading
final class ShareExtensionImageProcessorTests: XCTestCase {
    private var tempFolders: [URL] = []

    override func tearDown() {
        for folder in tempFolders {
            try? FileManager.default.removeItem(at: folder)
        }
        tempFolders = []
        super.tearDown()
    }

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShareExtensionImageProcessorTests-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempFolders.append(dir)
        return dir
    }

    private func makeJPEGWithEXIFAndGPS(
        width: Int = 320,
        height: Int = 240,
        dateTimeOriginal: String = "2026:12:15 10:30:00",
        offsetTimeOriginal: String = "+09:00",
        latitude: Double = 35.0116,
        latitudeRef: String = "N",
        longitude: Double = 135.7681,
        longitudeRef: String = "E"
    ) throws -> Data {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: 0.42, green: 0.62, blue: 0.78, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(ctx.makeImage())

        let output = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil))
        let metadata: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.85,
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: latitude,
                kCGImagePropertyGPSLatitudeRef: latitudeRef,
                kCGImagePropertyGPSLongitude: longitude,
                kCGImagePropertyGPSLongitudeRef: longitudeRef,
            ] as [CFString: Any],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: dateTimeOriginal,
                kCGImagePropertyExifOffsetTimeOriginal: offsetTimeOriginal,
                kCGImagePropertyExifLensModel: "Synthetic 28mm",
                kCGImagePropertyExifUserComment: "Must be stripped",
            ] as [CFString: Any],
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFMake: "SyntheticCamera",
                kCGImagePropertyTIFFModel: "SC-9",
            ] as [CFString: Any],
        ]
        CGImageDestinationAddImage(dest, image, metadata as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return output as Data
    }

    private func makeTransparentPNG(width: Int = 120, height: Int = 120) throws -> Data {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        // Leave outer area fully transparent, paint a small colored square in the center.
        ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(srgbRed: 0.85, green: 0.25, blue: 0.20, alpha: 1))
        ctx.fill(CGRect(x: 40, y: 40, width: 40, height: 40))
        let image = try XCTUnwrap(ctx.makeImage())

        let output = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return output as Data
    }

    func testProcessStripsEXIFGPSAndResolvesTimezoneDateAndOfflineCoarsePlaceName() throws {
        let towns = try XCTUnwrap(
            ShareExtensionImageProcessor.loadShippedOfflineTowns(),
            "OfflineTowns.bin must be bundled in MomentsPhone so Share Extension resolves coarse place names offline"
        )
        let raw = try makeJPEGWithEXIFAndGPS()

        // Falsifiability check: raw input carries GPS, EXIF, and TIFF dictionaries.
        let rawSource = try XCTUnwrap(CGImageSourceCreateWithData(raw as CFData, nil))
        let rawProps = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(rawSource, 0, nil) as? [CFString: Any])
        XCTAssertNotNil(rawProps[kCGImagePropertyGPSDictionary])
        XCTAssertNotNil(rawProps[kCGImagePropertyExifDictionary])
        XCTAssertNotNil(rawProps[kCGImagePropertyTIFFDictionary])

        let loadedEN = try XCTUnwrap(ShareExtensionImageProcessor.process(
            data: raw,
            needsPreview: true,
            towns: towns,
            preferredLanguage: "en",
            fallbackTimeZone: TimeZone(secondsFromGMT: 0)!
        ))
        let loadedZH = try XCTUnwrap(ShareExtensionImageProcessor.process(
            data: raw,
            needsPreview: false,
            towns: towns,
            preferredLanguage: "zh-Hans",
            fallbackTimeZone: TimeZone(secondsFromGMT: 0)!
        ))

        // Timezone-aware EXIF capture date: 2026-12-15 10:30:00 +09:00 == 2026-12-15 01:30:00 UTC.
        let expectedDate = try XCTUnwrap(ShareExtensionMetadataParser.parseEXIFDate(
            dateString: "2026:12:15 01:30:00",
            offsetString: "Z"
        ))
        XCTAssertEqual(try XCTUnwrap(loadedEN.staged.captureDate).timeIntervalSince1970, expectedDate.timeIntervalSince1970, accuracy: 0.001)

        // Coarse offline place name preserved without persisting GPS coordinates.
        XCTAssertEqual(loadedEN.staged.placeName, "Kyoto")
        XCTAssertEqual(loadedZH.staged.placeName, "京都")
        XCTAssertNotNil(loadedEN.previewJPEG)
        XCTAssertNil(loadedZH.previewJPEG)

        // Output staged JPEG and preview JPEG must contain ZERO GPS/TIFF/IPTC/sensitive EXIF metadata.
        for outputBytes in [loadedEN.staged.jpegData, try XCTUnwrap(loadedEN.previewJPEG)] {
            let outSource = try XCTUnwrap(CGImageSourceCreateWithData(outputBytes as CFData, nil))
            let outProps = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(outSource, 0, nil) as? [CFString: Any])
            XCTAssertNil(outProps[kCGImagePropertyGPSDictionary], "GPS must be stripped from staged JPEG")
            XCTAssertNil(outProps[kCGImagePropertyTIFFDictionary], "TIFF must be stripped from staged JPEG")
            XCTAssertNil(outProps[kCGImagePropertyIPTCDictionary], "IPTC must be stripped from staged JPEG")
            XCTAssertFalse(PersonAvatarFiles.hasSensitiveMetadata(outputBytes), "Sensitive EXIF/GPS must be stripped fail-closed")
        }
    }

    func testTransparentPNGIsMattedOntoOpaqueWhiteSRGBWithoutBlackPixels() throws {
        let png = try makeTransparentPNG()
        let loaded = try XCTUnwrap(ShareExtensionImageProcessor.process(data: png, needsPreview: true))

        let outSource = try XCTUnwrap(CGImageSourceCreateWithData(loaded.staged.jpegData as CFData, nil))
        let outImage = try XCTUnwrap(CGImageSourceCreateImageAtIndex(outSource, 0, nil))
        var rgba = [UInt8](repeating: 0, count: 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let sampleCtx = try XCTUnwrap(CGContext(
            data: &rgba, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        // Sample the top-left transparent corner pixel (0, 0) in image coordinates.
        sampleCtx.draw(outImage, in: CGRect(x: 0, y: -(outImage.height - 1), width: outImage.width, height: outImage.height))
        XCTAssertGreaterThanOrEqual(rgba[0], 245, "Transparent corner must be matted white, not black (R=\(rgba[0]))")
        XCTAssertGreaterThanOrEqual(rgba[1], 245, "Transparent corner must be matted white, not black (G=\(rgba[1]))")
        XCTAssertGreaterThanOrEqual(rgba[2], 245, "Transparent corner must be matted white, not black (B=\(rgba[2]))")
    }

    func testNineLargeImagesDownscaleTo2048AndOnlyLeadGetsPreview() async throws {
        let dir = try makeTempDir("nine-large")
        let bigJPEG = try makeJPEGWithEXIFAndGPS(width: 3000, height: 2000)
        var providers: [NSItemProvider] = []
        for idx in 0..<9 {
            let fileURL = dir.appendingPathComponent("large-\(idx).jpg")
            try bigJPEG.write(to: fileURL)
            let provider = NSItemProvider()
            provider.registerFileRepresentation(forTypeIdentifier: UTType.jpeg.identifier, fileOptions: [], visibility: .all) { completion in
                completion(fileURL, false, nil)
                return nil
            }
            providers.append(provider)
        }

        var stagedCount = 0
        var previewCount = 0
        for (idx, provider) in providers.enumerated() {
            let loadedOpt = await ShareExtensionImageProcessor.load(
                provider: provider,
                needsPreview: idx == 0,
                towns: nil,
                preferredLanguage: "en"
            )
            let loaded = try XCTUnwrap(loadedOpt)
            stagedCount += 1
            XCTAssertLessThanOrEqual(max(loaded.staged.pixelWidth, loaded.staged.pixelHeight), ShareExtensionImageProcessor.maxStagedPixelSize)
            XCTAssertEqual(loaded.staged.pixelWidth, 2048)
            if idx == 0 {
                XCTAssertNotNil(loaded.previewJPEG)
                previewCount += 1
            } else {
                XCTAssertNil(loaded.previewJPEG)
            }
        }
        XCTAssertEqual(stagedCount, 9)
        XCTAssertEqual(previewCount, 1)
    }

    func testUIImageOnlyFallbackProducesOpaqueStagedJPEG() throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 80))
        let uiImage = renderer.image { ctx in
            ctx.cgContext.setFillColor(CGColor(srgbRed: 0.2, green: 0.5, blue: 0.7, alpha: 1))
            ctx.cgContext.fill(CGRect(x: 0, y: 0, width: 100, height: 80))
        }
        let loaded = try XCTUnwrap(ShareExtensionImageProcessor.process(uiImage: uiImage, needsPreview: true))
        XCTAssertFalse(loaded.staged.jpegData.isEmpty)
        XCTAssertNotNil(loaded.previewJPEG)
        XCTAssertGreaterThan(loaded.staged.pixelWidth, 0)
        XCTAssertGreaterThan(loaded.staged.pixelHeight, 0)
    }
}
