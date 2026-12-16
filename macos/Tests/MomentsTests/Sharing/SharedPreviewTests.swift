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

    func testDefaultRenderMatchesLegacyMainBytesWhileStripMetadataRemovesExifAndPhotoshop() throws {
        let image = syntheticImage(width: 640, height: 480)
        let legacy = try XCTUnwrap(SharedPreview.render(image))
        let explicitFalse = try XCTUnwrap(SharedPreview.render(image, stripMetadata: false))
        XCTAssertEqual(legacy.data, explicitFalse.data)
        XCTAssertEqual(legacy.asset.sha256, explicitFalse.asset.sha256)

        // Compare against raw ImageIO output (exact main behavior when DailyCirclesFlag is off).
        let rawOut = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(rawOut, "public.jpeg" as CFString, 1, nil))
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(data: nil, width: 640, height: 480, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 640, height: 480))
        CGImageDestinationAddImage(dest, try XCTUnwrap(ctx.makeImage()), [kCGImageDestinationLossyCompressionQuality: SharedPreview.jpegQuality] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        XCTAssertEqual(legacy.data, rawOut as Data, "default SharedPreview.render must stay byte-identical to main")

        // Daily-share scrubbed render strips EXIF/Photoshop segments and stays decodable.
        let scrubbed = try XCTUnwrap(SharedPreview.render(image, stripMetadata: true))
        XCTAssertLessThan(scrubbed.data.count, legacy.data.count)
        XCTAssertNil(scrubbed.data.range(of: Data("Exif".utf8)))
        XCTAssertNil(scrubbed.data.range(of: Data("Photoshop".utf8)))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(scrubbed.data as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertNil(props[kCGImagePropertyExifDictionary])
        XCTAssertNil(props[kCGImagePropertyGPSDictionary])
        XCTAssertNotNil(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    func testStripMetadataSegmentsFailsClosedOnMalformedAndTruncatedInputs() throws {
        // Empty, non-JPEG (with sensitive marker), truncated header, missing SOS/EOI, illegal markers/lengths.
        let malformedInputs: [Data] = [
            Data(),
            Data("not-a-jpeg-GPS-EXIF".utf8),
            Data([0xFF, 0xD8]),
            Data([0xFF, 0xD8, 0x00, 0x01]),                                      // non-0xFF segment start
            Data([0xFF, 0xD8, 0xFF]),                                            // dangling 0xFF
            Data([0xFF, 0xD8, 0xFF, 0x00, 0xFF, 0xD9]),                          // illegal 0x00 outside entropy
            Data([0xFF, 0xD8, 0xFF, 0xD8, 0xFF, 0xD9]),                          // duplicate SOI
            Data([0xFF, 0xD8, 0xFF, 0xD0, 0xFF, 0xD9]),                          // RST0 outside SOS
            Data([0xFF, 0xD8, 0xFF, 0xD9]),                                      // EOI without SOS
            Data([0xFF, 0xD8, 0xFF, 0xE1, 0x00, 0x01, 0xFF, 0xD9]),              // segment length < 2
            Data([0xFF, 0xD8, 0xFF, 0xE1, 0x00, 0x20, 0x45, 0x78]),              // length past end
            Data([0xFF, 0xD8, 0xFF, 0xDA, 0x00, 0x04, 0x01, 0x02, 0xAA, 0xBB])   // SOS without EOI
        ]
        for bad in malformedInputs {
            XCTAssertNil(SharedPreview.stripMetadataSegments(from: bad), "malformed JPEG must fail closed (nil)")
        }

        // Non-zero-based Data slice must work without crashing.
        let valid = try XCTUnwrap(SharedPreview.render(syntheticImage(width: 64, height: 64), stripMetadata: false)).data
        let prefixed = Data([0xAA, 0xBB, 0xCC]) + valid
        let slice = prefixed.dropFirst(3)
        XCTAssertNotEqual(slice.startIndex, 0)
        let strippedSlice = try XCTUnwrap(SharedPreview.stripMetadataSegments(from: slice))
        XCTAssertNil(strippedSlice.range(of: Data("Exif".utf8)))
    }

    func testStripMetadataSegmentsStripsXMPNonICCAPP2MultiScanMetadataAndTrailingBytes() throws {
        func makeSegment(marker: UInt8, payload: Data, leadingFFCount: Int = 1) -> Data {
            var out = Data(repeating: 0xFF, count: leadingFFCount)
            out.append(marker)
            let length = UInt16(payload.count + 2)
            out.append(UInt8(length >> 8))
            out.append(UInt8(length & 0xFF))
            out.append(payload)
            return out
        }

        let jfif = makeSegment(marker: 0xE0, payload: Data("JFIF\0\u{01}\u{01}".utf8))
        let xmpGPS = makeSegment(marker: 0xE1, payload: Data("http://ns.adobe.com/xap/1.0/\0<exif:GPSLatitude>48.1351</exif:GPSLatitude>".utf8))
        let icc = makeSegment(marker: 0xE2, payload: Data("ICC_PROFILE\0\u{01}\u{01}SRGBDATA".utf8))
        let mpf = makeSegment(marker: 0xE2, payload: Data("MPF\0SecretMPFPayload".utf8))
        let iptc = makeSegment(marker: 0xED, payload: Data("Photoshop 3.0\0SecretIPTC".utf8))
        let paddedComment = makeSegment(marker: 0xFE, payload: Data("SecretComment".utf8), leadingFFCount: 3)
        let midScanApp1 = makeSegment(marker: 0xE1, payload: Data("Exif\0\0MidScanGPS".utf8))
        let midScanDHT = makeSegment(marker: 0xC4, payload: Data([0x10, 0x20, 0x30, 0x40]))
        let midScanCom = makeSegment(marker: 0xFE, payload: Data("MidScanComment".utf8))
        let sos1 = makeSegment(marker: 0xDA, payload: Data([0x01, 0x02])) + Data([0x11, 0xFF, 0x00, 0x22, 0xFF, 0xD0, 0x33])
        let sos2 = makeSegment(marker: 0xDA, payload: Data([0x01, 0x02])) + Data([0x44, 0x55])

        var syntheticMultiScan = Data([0xFF, 0xD8])
        syntheticMultiScan.append(jfif)
        syntheticMultiScan.append(xmpGPS)
        syntheticMultiScan.append(icc)
        syntheticMultiScan.append(mpf)
        syntheticMultiScan.append(iptc)
        syntheticMultiScan.append(paddedComment)
        syntheticMultiScan.append(sos1)
        syntheticMultiScan.append(midScanApp1)
        syntheticMultiScan.append(midScanDHT)
        syntheticMultiScan.append(midScanCom)
        syntheticMultiScan.append(sos2)
        syntheticMultiScan.append(contentsOf: [0xFF, 0xD9])
        syntheticMultiScan.append(Data("TrailingSecretAfterEOI".utf8))

        let scrubbed = try XCTUnwrap(SharedPreview.stripMetadataSegments(from: syntheticMultiScan))
        XCTAssertTrue(scrubbed.suffix(2).elementsEqual([0xFF, 0xD9]))
        XCTAssertNotNil(scrubbed.range(of: Data("ICC_PROFILE\0".utf8)), "valid APP2 ICC profile must be kept")
        XCTAssertNotNil(scrubbed.range(of: midScanDHT), "inter-scan DHT segment in progressive JPEG must be kept")
        XCTAssertNotNil(scrubbed.range(of: Data([0xFF, 0x00])), "entropy 0xFF 0x00 stuffing must be preserved")
        XCTAssertNotNil(scrubbed.range(of: Data([0xFF, 0xD0])), "entropy RST0 marker must be preserved")
        for secret in ["GPSLatitude", "SecretMPFPayload", "SecretIPTC", "SecretComment", "MidScanGPS", "MidScanComment", "TrailingSecretAfterEOI"] {
            XCTAssertNil(scrubbed.range(of: Data(secret.utf8)), "scrubbed JPEG must strip \(secret)")
        }

        // Also inject XMP GPS + MPF + trailing bytes around a real ImageIO JPEG and verify clean decode.
        let realJPEG = try XCTUnwrap(SharedPreview.render(syntheticImage(width: 120, height: 80), stripMetadata: false)).data
        var injected = Data([0xFF, 0xD8])
        injected.append(xmpGPS)
        injected.append(mpf)
        injected.append(realJPEG.dropFirst(2))
        injected.append(Data("TrailingRealJPEGSecret".utf8))
        let scrubbedReal = try XCTUnwrap(SharedPreview.stripMetadataSegments(from: injected))
        XCTAssertNil(scrubbedReal.range(of: Data("GPSLatitude".utf8)))
        XCTAssertNil(scrubbedReal.range(of: Data("SecretMPFPayload".utf8)))
        XCTAssertNil(scrubbedReal.range(of: Data("TrailingRealJPEGSecret".utf8)))
        let decodedSource = try XCTUnwrap(CGImageSourceCreateWithData(scrubbedReal as CFData, nil))
        let decodedImage = try XCTUnwrap(CGImageSourceCreateImageAtIndex(decodedSource, 0, nil))
        XCTAssertEqual(decodedImage.width, 120)
        XCTAssertEqual(decodedImage.height, 80)
    }

    func testRenderImageDataStripsMetadataFromPNGAndHEIC() throws {
        let base = syntheticImage(width: 160, height: 120)
        let metadata: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 35.6762,
                kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 139.6503,
                kCGImagePropertyGPSLongitudeRef: "E"
            ],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2026:12:15 11:00:00",
                kCGImagePropertyExifUserComment: "FormatSecretComment"
            ]
        ]

        for uti in ["public.png", "public.heic"] {
            let encoded = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(encoded, uti as CFString, 1, nil) else {
                if uti == "public.heic" { continue }
                XCTFail("Failed to create destination for \(uti)")
                continue
            }
            CGImageDestinationAddImage(dest, base, metadata as CFDictionary)
            guard CGImageDestinationFinalize(dest) else {
                if uti == "public.heic" { continue }
                XCTFail("Failed to finalize \(uti)")
                continue
            }
            let rendered = try XCTUnwrap(SharedPreview.render(imageData: encoded as Data))
            let source = try XCTUnwrap(CGImageSourceCreateWithData(rendered.data as CFData, nil))
            let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
            XCTAssertNil(props[kCGImagePropertyGPSDictionary], "\(uti) output must have 0 GPS")
            XCTAssertNil(props[kCGImagePropertyExifDictionary], "\(uti) output must have 0 EXIF")
            XCTAssertNil(rendered.data.range(of: Data("FormatSecretComment".utf8)))
            XCTAssertNotNil(CGImageSourceCreateImageAtIndex(source, 0, nil))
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
