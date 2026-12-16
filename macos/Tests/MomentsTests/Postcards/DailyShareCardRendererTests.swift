import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Moments

/// Tests for S4-1 ``DailyShareCardRenderer``:
/// - Fail-closed metadata stripping verified by BOTH ImageIO (`CGImageSourceCopyPropertiesAtIndex`
///   + `CGImageSourceCopyMetadataAtIndex`) AND raw JPEG segment parsing (`0xFF <marker>`):
///   GPS, capture timestamps, device Make/Model/Software, XMP, IPTC, MakerApple, COM, and
///   trailing bytes after EOI are all strictly 0.
/// - Warm-paper visual rendering (canvas `#FBF1EA` + print-paper `#FEFEFD`), monolingual &
///   bilingual layout sizing, and `DailyCirclesFlag` default-off gate.
final class DailyShareCardRendererTests: XCTestCase {
    // MARK: - Helpers

    /// Creates a synthetic coffee-cup illustration matching the approved warm-paper mockup.
    private func makeSyntheticCoffeeImage(width: Int = 1440, height: Int = 1080) throws -> CGImage {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let w = CGFloat(width), h = CGFloat(height)
        let bgGrad = try XCTUnwrap(CGGradient(
            colorsSpace: space,
            colors: [
                CGColor(srgbRed: 0.933, green: 0.851, blue: 0.769, alpha: 1),
                CGColor(srgbRed: 0.784, green: 0.608, blue: 0.459, alpha: 1),
                CGColor(srgbRed: 0.482, green: 0.333, blue: 0.243, alpha: 1)
            ] as CFArray,
            locations: [0, 0.5, 1]
        ))
        ctx.drawLinearGradient(bgGrad, start: CGPoint(x: 0, y: h), end: CGPoint(x: w * 0.85, y: 0), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])

        // Warm window sunlight beam
        ctx.setFillColor(CGColor(srgbRed: 1, green: 0.957, blue: 0.882, alpha: 0.22))
        ctx.beginPath()
        ctx.move(to: CGPoint(x: 0, y: h)); ctx.addLine(to: CGPoint(x: w * 0.46, y: h))
        ctx.addLine(to: CGPoint(x: w * 0.88, y: 0)); ctx.addLine(to: CGPoint(x: w * 0.32, y: 0))
        ctx.closePath(); ctx.fillPath()

        // Table surface
        ctx.setFillColor(CGColor(srgbRed: 0.376, green: 0.235, blue: 0.153, alpha: 0.28))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h * 0.5))

        // Saucer shadow + saucer + latte cup
        let cx = w * 0.5, cy = h * 0.48
        ctx.setFillColor(CGColor(srgbRed: 0.212, green: 0.125, blue: 0.078, alpha: 0.22))
        ctx.fillEllipse(in: CGRect(x: cx - w * 0.24 + 12, y: cy - h * 0.22 - 18, width: w * 0.48, height: h * 0.44))
        ctx.setFillColor(CGColor(srgbRed: 0.984, green: 0.957, blue: 0.925, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: cx - w * 0.23, y: cy - h * 0.21, width: w * 0.46, height: h * 0.42))
        ctx.setFillColor(CGColor(srgbRed: 0.937, green: 0.886, blue: 0.831, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: cx - w * 0.18, y: cy - h * 0.16, width: w * 0.36, height: h * 0.32))

        // Cup handle
        ctx.setStrokeColor(CGColor(srgbRed: 0.973, green: 0.937, blue: 0.902, alpha: 1))
        ctx.setLineWidth(w * 0.032)
        ctx.setLineCap(.round)
        ctx.strokeEllipse(in: CGRect(x: cx + w * 0.11, y: cy - h * 0.04, width: w * 0.10, height: h * 0.11))

        // Cup rim & coffee crema
        let r = min(w, h) * 0.21
        ctx.setFillColor(CGColor(srgbRed: 0.988, green: 0.965, blue: 0.937, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
        let r2 = r * 0.84
        ctx.setFillColor(CGColor(srgbRed: 0.659, green: 0.435, blue: 0.278, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: cx - r2, y: cy - r2, width: r2 * 2, height: r2 * 2))
        let r3 = r * 0.72
        ctx.setFillColor(CGColor(srgbRed: 0.737, green: 0.510, blue: 0.341, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: cx - r3, y: cy - r3, width: r3 * 2, height: r3 * 2))

        // Latte art tulip leaf
        ctx.setFillColor(CGColor(srgbRed: 0.969, green: 0.918, blue: 0.851, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: cx - r * 0.24, y: cy - r * 0.36, width: r * 0.48, height: r * 0.72))
        ctx.setFillColor(CGColor(srgbRed: 0.737, green: 0.510, blue: 0.341, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: cx - r * 0.12, y: cy - r * 0.20, width: r * 0.24, height: r * 0.40))

        // Soft sage plant accent in upper right
        ctx.setFillColor(CGColor(srgbRed: 0.365, green: 0.478, blue: 0.310, alpha: 0.30))
        ctx.fillEllipse(in: CGRect(x: w * 0.75, y: h * 0.68, width: w * 0.20, height: w * 0.20))

        return try XCTUnwrap(ctx.makeImage())
    }

    /// Builds a JPEG packed with GPS, EXIF timestamps, TIFF Make/Model/Software,
    /// IPTC, XMP metadata, a raw COM segment, and trailing bytes after EOI.
    private func makeMetadataHeavyJPEG() throws -> Data {
        let image = try makeSyntheticCoffeeImage(width: 1200, height: 900)
        let output = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil))

        let metadata = CGImageMetadataCreateMutable()
        CGImageMetadataSetValueWithPath(metadata, nil, "dc:description" as CFString, "SecretXMPDescription" as CFString)
        CGImageMetadataSetValueWithPath(metadata, nil, "xmp:CreatorTool" as CFString, "SecretXMPCreatorTool" as CFString)
        CGImageMetadataSetValueWithPath(metadata, nil, "photoshop:City" as CFString, "SecretXMPCity" as CFString)

        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.9,
            kCGImageDestinationMetadata: metadata,
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 48.1351,
                kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 11.5820,
                kCGImagePropertyGPSLongitudeRef: "E",
                kCGImagePropertyGPSAltitude: 519.0
            ],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2026:12:15 14:28:00",
                kCGImagePropertyExifDateTimeDigitized: "2026:12:15 14:28:00",
                kCGImagePropertyExifLensModel: "iPhone 16 Pro back triple camera",
                kCGImagePropertyExifUserComment: "SecretExifHomeAddress"
            ],
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFMake: "Apple",
                kCGImagePropertyTIFFModel: "iPhone 16 Pro",
                kCGImagePropertyTIFFSoftware: "MomentsTestCamera 9.9",
                kCGImagePropertyTIFFDateTime: "2026:12:15 14:28:00"
            ],
            kCGImagePropertyIPTCDictionary: [
                kCGImagePropertyIPTCCaptionAbstract: "SecretIPTCCaption",
                kCGImagePropertyIPTCCity: "SecretIPTCCity",
                kCGImagePropertyIPTCKeywords: ["SecretIPTCKeyword"]
            ]
        ]
        CGImageDestinationAddImageAndMetadata(dest, image, metadata, options as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))

        // Also inject a raw COM (0xFF 0xFE) segment right after SOI and trailing bytes after EOI.
        var bytes = Array(output as Data)
        let comPayload = Array("SecretCOMSegment".utf8)
        let comLen = comPayload.count + 2
        let comSegment: [UInt8] = [0xFF, 0xFE, UInt8((comLen >> 8) & 0xFF), UInt8(comLen & 0xFF)] + comPayload
        bytes.insert(contentsOf: comSegment, at: 2)
        bytes.append(contentsOf: Array("TrailingSecretAfterEOI".utf8))
        return Data(bytes)
    }

    /// Parses every JPEG marker segment from SOI (`0xFFD8`) through EOI (`0xFFD9`)
    /// and returns `(markers, trailingByteCount)` so tests inspect the exact bitstream.
    private func parseJPEGSegments(_ data: Data) throws -> (markers: [(marker: UInt8, payload: Data)], trailingBytes: Int) {
        let bytes = Array(data)
        XCTAssertGreaterThanOrEqual(bytes.count, 4)
        XCTAssertEqual(bytes[0], 0xFF); XCTAssertEqual(bytes[1], 0xD8, "JPEG must start with SOI")
        var markers: [(UInt8, Data)] = []
        var i = 2
        while i < bytes.count {
            XCTAssertEqual(bytes[i], 0xFF, "Expected marker prefix 0xFF at offset \(i)")
            while i < bytes.count && bytes[i] == 0xFF { i += 1 }
            XCTAssertLessThan(i, bytes.count)
            let marker = bytes[i]; i += 1
            if marker == 0xD9 {
                return (markers, bytes.count - i)
            }
            if marker == 0x01 {
                markers.append((marker, Data()))
                continue
            }
            XCTAssertLessThan(i + 1, bytes.count)
            let length = (Int(bytes[i]) << 8) | Int(bytes[i + 1])
            let end = i + length
            XCTAssertGreaterThanOrEqual(length, 2)
            XCTAssertLessThanOrEqual(end, bytes.count)
            let payload = Data(bytes[(i + 2)..<end])
            markers.append((marker, payload))
            i = end
            if marker == 0xDA {
                // Skip entropy-coded scan until next non-stuffed, non-RST marker.
                while i < bytes.count {
                    if bytes[i] != 0xFF { i += 1; continue }
                    var ffEnd = i + 1
                    while ffEnd < bytes.count && bytes[ffEnd] == 0xFF { ffEnd += 1 }
                    guard ffEnd < bytes.count else { break }
                    let next = bytes[ffEnd]
                    if next == 0x00 || (next >= 0xD0 && next <= 0xD7) { i = ffEnd + 1; continue }
                    break
                }
            }
        }
        XCTFail("JPEG missing EOI marker 0xFFD9")
        return (markers, 0)
    }

    private func assertZeroMetadataViaImageIOAndRawSegments(_ jpeg: Data, file: StaticString = #filePath, line: UInt = #line) throws {
        // 1. ImageIO property & XMP metadata readback
        let source = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil), file: file, line: line)
        XCTAssertNotNil(CGImageSourceCreateImageAtIndex(source, 0, nil), "Output must be a valid decodable JPEG", file: file, line: line)
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any], file: file, line: line)
        XCTAssertNil(props[kCGImagePropertyGPSDictionary], "GPS must be 0", file: file, line: line)
        XCTAssertNil(props[kCGImagePropertyExifDictionary], "EXIF (including DateTimeOriginal) must be 0", file: file, line: line)
        XCTAssertNil(props[kCGImagePropertyTIFFDictionary], "TIFF (Make/Model/Software/DateTime) must be 0", file: file, line: line)
        XCTAssertNil(props[kCGImagePropertyIPTCDictionary], "IPTC must be 0", file: file, line: line)
        XCTAssertNil(props[kCGImagePropertyMakerAppleDictionary], "MakerApple must be 0", file: file, line: line)
        XCTAssertFalse(PersonAvatarFiles.hasSensitiveMetadata(jpeg), file: file, line: line)

        if let xmp = CGImageSourceCopyMetadataAtIndex(source, 0, nil),
           let tags = CGImageMetadataCopyTags(xmp) as? [CGImageMetadataTag] {
            XCTAssertEqual(tags.count, 0, "XMP tags must be 0, found \(tags.count)", file: file, line: line)
        }

        // 2. Raw JPEG bitstream segment inspection
        let parsed = try parseJPEGSegments(jpeg)
        XCTAssertEqual(parsed.trailingBytes, 0, "Trailing bytes after EOI must be 0", file: file, line: line)
        let iccPrefix = Data("ICC_PROFILE\0".utf8)
        for (marker, payload) in parsed.markers {
            if marker == 0xE1 { XCTFail("Forbidden APP1 (EXIF/XMP) segment present", file: file, line: line) }
            if marker == 0xED { XCTFail("Forbidden APP13 (IPTC/Photoshop) segment present", file: file, line: line) }
            if marker >= 0xE3 && marker <= 0xEF { XCTFail("Forbidden APPn segment 0x\(String(marker, radix: 16)) present", file: file, line: line) }
            if marker == 0xFE { XCTFail("Forbidden COM segment present", file: file, line: line) }
            if marker == 0xE2 {
                XCTAssertTrue(payload.starts(with: iccPrefix), "APP2 must only contain ICC_PROFILE", file: file, line: line)
            }
        }

        // 3. Raw byte substring check for any leaked metadata strings
        let forbiddenTokens = [
            "Exif", "http://ns.adobe.com/xap", "Photoshop", "8BIM",
            "iPhone 16 Pro", "MomentsTestCamera", "2026:12:15",
            "SecretExifHomeAddress", "SecretIPTCCaption", "SecretIPTCCity",
            "SecretXMPDescription", "SecretXMPCreatorTool", "SecretXMPCity",
            "SecretCOMSegment", "TrailingSecretAfterEOI"
        ]
        for token in forbiddenTokens {
            XCTAssertNil(jpeg.range(of: Data(token.utf8)), "Leaked metadata token '\(token)' found in raw JPEG bytes", file: file, line: line)
        }
    }

    // MARK: - 1. Input fixture verification + Output 0-metadata assertion

    func testRenderedShareCardStripsAllGPSExifDeviceXMPAndIPTCMetadata() throws {
        let dirtyInput = try makeMetadataHeavyJPEG()

        // Sanity-check that our test fixture really carried GPS, EXIF, TIFF, IPTC, XMP, and COM before rendering.
        let inputSource = try XCTUnwrap(CGImageSourceCreateWithData(dirtyInput as CFData, nil))
        let inputProps = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(inputSource, 0, nil) as? [CFString: Any])
        XCTAssertNotNil(inputProps[kCGImagePropertyGPSDictionary])
        XCTAssertNotNil(inputProps[kCGImagePropertyExifDictionary])
        XCTAssertNotNil(inputProps[kCGImagePropertyTIFFDictionary])
        XCTAssertNotNil(inputProps[kCGImagePropertyIPTCDictionary])
        let inputParsed = try parseJPEGSegments(dirtyInput)
        XCTAssertTrue(inputParsed.markers.contains(where: { $0.marker == 0xE1 }))
        XCTAssertTrue(inputParsed.markers.contains(where: { $0.marker == 0xFE }))
        XCTAssertGreaterThan(inputParsed.trailingBytes, 0)

        let mono = try XCTUnwrap(DailyShareCardRenderer.render(
            imageData: dirtyInput,
            content: DailyShareCardContent(
                remarkText: "楼下新开的咖啡馆，拿铁拉花超绝，窗边阳光太舒服了。",
                placeName: "老街转角",
                dateText: "2026 年 12 月 15 日",
                authorName: "小雨"
            ),
            dailyCirclesEnabled: true
        ))
        XCTAssertEqual(mono.pixelWidth, DailyShareCardRenderer.canvasWidth)
        XCTAssertLessThanOrEqual(mono.pixelHeight, DailyShareCardRenderer.maxPixelHeight)
        try assertZeroMetadataViaImageIOAndRawSegments(mono.jpegData)

        let bilingual = try XCTUnwrap(DailyShareCardRenderer.render(
            imageData: dirtyInput,
            content: DailyShareCardContent(
                remarkText: "楼下新开的咖啡馆，拿铁拉花超绝，窗边阳光太舒服了，周末带你来坐一下午。",
                translatedText: "New café downstairs — amazing latte art and the sunlight by the window is so cozy. Let's spend an afternoon here this weekend.",
                translationLabel: "English",
                placeName: "老街转角",
                dateText: "2026 年 12 月 15 日",
                authorName: "小雨"
            ),
            dailyCirclesEnabled: true
        ))
        XCTAssertEqual(bilingual.pixelWidth, DailyShareCardRenderer.canvasWidth)
        XCTAssertGreaterThan(bilingual.pixelHeight, mono.pixelHeight, "Bilingual card should expand cleanly for translation block")
        XCTAssertLessThanOrEqual(bilingual.pixelHeight, DailyShareCardRenderer.maxPixelHeight)
        try assertZeroMetadataViaImageIOAndRawSegments(bilingual.jpegData)
    }

    // MARK: - 2. DailyCirclesFlag Default-Off Gate & Palette Verification

    func testFlagOffRefusesRenderAndWarmPaperPaletteIsApplied() throws {
        let image = try makeSyntheticCoffeeImage()
        let content = DailyShareCardContent(
            remarkText: "楼下新开的咖啡馆，拿铁拉花超绝，窗边阳光太舒服了，周末带你来坐一下午。",
            translatedText: "Das neue Café unten ist wunderbar – die Latte Art ist großartig und das Sonnenlicht am Fenster so gemütlich. Kommen wir am Wochenende her!",
            translationLabel: "Deutsch",
            placeName: "老街转角",
            dateText: "2026 年 12 月 15 日",
            authorName: "小雨"
        )

        XCTAssertFalse(DailyCirclesFlag.isEnabled)
        XCTAssertNil(DailyShareCardRenderer.render(image: image, content: content, dailyCirclesEnabled: false))

        let rendered = try XCTUnwrap(DailyShareCardRenderer.render(image: image, content: content, dailyCirclesEnabled: true))
        try assertZeroMetadataViaImageIOAndRawSegments(rendered.jpegData)

        // Decode rendered JPEG pixels and verify warm-paper canvas at (8, 8) and print-paper border at (60, 60).
        let src = try XCTUnwrap(CGImageSourceCreateWithData(rendered.jpegData as CFData, nil))
        let cg = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
        var rgba = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
        let ctx = try XCTUnwrap(CGContext(
            data: &rgba, width: cg.width, height: cg.height, bitsPerComponent: 8, bytesPerRow: cg.width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        func pixel(_ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int) {
            let off = (y * cg.width + x) * 4
            return (Int(rgba[off]), Int(rgba[off + 1]), Int(rgba[off + 2]))
        }
        // Outer canvas: Paper.canvas ≈ (251, 241, 234)
        let outer = pixel(8, 8)
        XCTAssertEqual(outer.r, 251, accuracy: 6)
        XCTAssertEqual(outer.g, 241, accuracy: 6)
        XCTAssertEqual(outer.b, 234, accuracy: 6)
        // Card border: Paper.printPaper ≈ (254, 254, 253)
        let cardBorder = pixel(64, 64)
        XCTAssertEqual(cardBorder.r, 254, accuracy: 6)
        XCTAssertEqual(cardBorder.g, 254, accuracy: 6)
        XCTAssertEqual(cardBorder.b, 253, accuracy: 6)

        // Optional review artifact export when explicitly requested via environment variable.
        if let exportPath = ProcessInfo.processInfo.environment["MOMENTS_EXPORT_SHARECARD_PATH"], !exportPath.isEmpty {
            let exportURL = URL(fileURLWithPath: exportPath)
            try FileManager.default.createDirectory(at: exportURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let pngDest = try XCTUnwrap(CGImageDestinationCreateWithURL(exportURL as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(pngDest, cg, nil)
            XCTAssertTrue(CGImageDestinationFinalize(pngDest))
        }
    }
}
