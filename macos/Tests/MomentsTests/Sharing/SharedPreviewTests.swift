import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import XCTest
@testable import Moments

final class SharedPreviewTests: XCTestCase {
    private func syntheticImage(width: Int, height: Int) -> CGImage {
        let space: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let context: CGContext = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(red: 0.7, green: 0.4, blue: 0.3, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height / 3))
        return context.makeImage()!
    }

    func testLargePhotosShrinkToTheLongEdgeAndKeepTheirShape() throws {
        let rendered: SharedPreview.Rendered = try XCTUnwrap(SharedPreview.render(syntheticImage(width: 4000, height: 3000)))
        XCTAssertEqual(rendered.asset.pixelWidth, 2048)
        XCTAssertEqual(rendered.asset.pixelHeight, 1536)
        XCTAssertEqual(rendered.asset.byteCount, rendered.data.count)
        XCTAssertEqual(rendered.asset.sha256, SharedPreview.sha256(rendered.data))
        XCTAssertEqual(rendered.asset.sha256.count, 64)

        let portrait: SharedPreview.Rendered = try XCTUnwrap(SharedPreview.render(syntheticImage(width: 3000, height: 4000)))
        XCTAssertEqual(portrait.asset.pixelWidth, 1536)
        XCTAssertEqual(portrait.asset.pixelHeight, 2048)
    }

    func testSmallPhotosAreNotEnlarged() throws {
        let rendered: SharedPreview.Rendered = try XCTUnwrap(SharedPreview.render(syntheticImage(width: 640, height: 480)))
        XCTAssertEqual(rendered.asset.pixelWidth, 640)
        XCTAssertEqual(rendered.asset.pixelHeight, 480)
    }

    func testThePreviewCarriesNoLocationOrCameraData() throws {
        let rendered: SharedPreview.Rendered = try XCTUnwrap(SharedPreview.render(syntheticImage(width: 1200, height: 900)))
        let source: CGImageSource = try XCTUnwrap(CGImageSourceCreateWithData(rendered.data as CFData, nil))
        let properties: [String: Any] = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]) ?? [:]
        XCTAssertNil(properties[kCGImagePropertyGPSDictionary as String])
        XCTAssertNil(properties[kCGImagePropertyTIFFDictionary as String].flatMap { ($0 as? [String: Any])?[kCGImagePropertyTIFFModel as String] })
        let exif: [String: Any] = (properties[kCGImagePropertyExifDictionary as String] as? [String: Any]) ?? [:]
        XCTAssertNil(exif[kCGImagePropertyExifDateTimeOriginal as String])
    }

    func testRenderStripsAllExifGpsAndCameraMetadataFromEncodedJPEG() throws {
        let rawImage = syntheticImage(width: 3000, height: 2000)
        let rawData = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(rawData, "public.jpeg" as CFString, 1, nil))
        let sensitiveProps: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.9,
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 33.5731,
                kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 7.5898,
                kCGImagePropertyGPSLongitudeRef: "W",
                kCGImagePropertyGPSAltitude: 42.5
            ],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2026:12:15 14:22:10",
                kCGImagePropertyExifLensModel: "iPhone 16 Pro back triple camera",
                kCGImagePropertyExifUserComment: "PrivateUserComment"
            ],
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFMake: "Apple",
                kCGImagePropertyTIFFModel: "iPhone 16 Pro",
                kCGImagePropertyTIFFSoftware: "26.1",
                kCGImagePropertyTIFFOrientation: 6
            ],
            kCGImagePropertyIPTCDictionary: [
                kCGImagePropertyIPTCCaptionAbstract: "SecretCaption"
            ]
        ]
        CGImageDestinationAddImage(destination, rawImage, sensitiveProps as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let inputBytes = rawData as Data

        // Sanity check: input carries EXIF + GPS before scrubbing.
        let inputSource = try XCTUnwrap(CGImageSourceCreateWithData(inputBytes as CFData, nil))
        let inputProps = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(inputSource, 0, nil) as? [CFString: Any])
        XCTAssertNotNil(inputProps[kCGImagePropertyGPSDictionary])
        XCTAssertNotNil(inputProps[kCGImagePropertyExifDictionary])

        let rendered = try XCTUnwrap(SharedPreview.render(imageData: inputBytes))
        // Orientation 6 swaps 3000x2000 -> portrait 2000x3000 scaled to long edge 2048.
        XCTAssertEqual(max(rendered.asset.pixelWidth, rendered.asset.pixelHeight), SharedPreview.maxPixelSize)
        XCTAssertLessThan(rendered.asset.pixelWidth, rendered.asset.pixelHeight)

        let outSource = try XCTUnwrap(CGImageSourceCreateWithData(rendered.data as CFData, nil))
        let outProps = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(outSource, 0, nil) as? [CFString: Any])
        XCTAssertEqual(outProps[kCGImagePropertyPixelWidth] as? Int, rendered.asset.pixelWidth)
        XCTAssertEqual(outProps[kCGImagePropertyPixelHeight] as? Int, rendered.asset.pixelHeight)
        XCTAssertNotNil(CGImageSourceCreateImageAtIndex(outSource, 0, nil))
        XCTAssertNil(outProps[kCGImagePropertyGPSDictionary], "SharedPreview output must have 0 GPS metadata")
        XCTAssertNil(outProps[kCGImagePropertyExifDictionary], "SharedPreview output must have 0 EXIF metadata")
        XCTAssertNil(outProps[kCGImagePropertyExifAuxDictionary])
        XCTAssertNil(outProps[kCGImagePropertyIPTCDictionary])
        XCTAssertNil(outProps[kCGImagePropertyMakerAppleDictionary])
        XCTAssertNil(outProps[kCGImagePropertyTIFFDictionary], "SharedPreview output must have 0 TIFF metadata")
        XCTAssertNil(rendered.data.range(of: Data("Exif".utf8)), "output JPEG bitstream must contain no Exif APP1 segment")
        XCTAssertFalse(PersonAvatarFiles.hasSensitiveMetadata(rendered.data))

        // Verify sensitive strings never survive in the raw JPEG byte stream.
        for secret in ["iPhone 16 Pro", "PrivateUserComment", "SecretCaption", "2026:12:15"] {
            XCTAssertNil(rendered.data.range(of: Data(secret.utf8)), "output JPEG must not contain \(secret)")
        }
    }

    func testPreviewRecordFollowsItsPhoto() {
        let asset = SyncAssetRef(sha256: String(repeating: "a", count: 64), byteCount: 10, pixelWidth: 2, pixelHeight: 1)
        let record: SyncRecord = SharedPreview.record(mediaID: "m1", asset: asset, updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(record.id, "preview:m1")
        XCTAssertEqual(record["mediaID"], .reference("m1"))
        XCTAssertEqual(SyncSchema.unknownFields(in: record), [])
        let keys: Set<SyncRecordKey> = SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: [
            SyncRecord(type: .trip, id: "t1", fields: ["updatedAt": .date(Date(timeIntervalSince1970: 0))]),
            SyncRecord(type: .mediaItem, id: "m1", fields: ["tripID": .reference("t1"), "updatedAt": .date(Date(timeIntervalSince1970: 0))]),
            record
        ])
        XCTAssertTrue(keys.contains(record.key))
    }

    func testPreviewFilesLiveUnderTheirOwnFolderWithoutThePhotoID() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "moments-previews-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = SharedPreviewFiles(folder: folder)
        let url: URL = try files.write(Data([1, 2, 3]), mediaID: "IMG 0001/secret")
        XCTAssertFalse(url.lastPathComponent.contains("IMG"))
        XCTAssertEqual(files.data(mediaID: "IMG 0001/secret"), Data([1, 2, 3]))
        files.remove(mediaID: "IMG 0001/secret")
        XCTAssertNil(files.data(mediaID: "IMG 0001/secret"))
    }

    func testPreviewPresenceIsRememberedAndForgottenOnWriteAndRemove() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "moments-previews-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = SharedPreviewFiles(folder: folder)
        let mediaID: String = "presence-\(UUID().uuidString)"
        let presence: PreviewPresence = SharedPreviewFiles.presence
        XCTAssertNil(presence.url(mediaID: mediaID, in: files))

        // A remembered "not there" doesn't ask again for the folder.
        var asked = 0
        XCTAssertNil(presence.url(mediaID: mediaID, in: { asked += 1; return files }()))
        XCTAssertEqual(asked, 0)

        let written: URL = try files.write(Data([1, 2, 3]), mediaID: mediaID)
        XCTAssertEqual(presence.url(mediaID: mediaID, in: files), written)
        XCTAssertEqual(presence.url(mediaID: mediaID, in: { asked += 1; return files }()), written)
        XCTAssertEqual(asked, 0)

        files.remove(mediaID: mediaID)
        XCTAssertNil(presence.url(mediaID: mediaID, in: files))
    }
}
