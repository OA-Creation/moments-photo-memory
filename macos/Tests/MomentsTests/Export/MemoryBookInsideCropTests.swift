import CoreGraphics
import ImageIO
@testable import MomentsCore
import UniformTypeIdentifiers
import XCTest
@testable import Moments

/// Photos inside a memory book that are cropped to their frame: the crop
/// follows the face, a rotated photo is judged as it is shown, and stopping
/// while a photo is being looked at leaves no file. A red disc stands in for
/// the face, so nothing here depends on what Vision finds.
final class MemoryBookInsideCropTests: XCTestCase {
    private var folder: URL!
    /// The disc in a photo shown at 1500 × 1000, near its left edge.
    private let face = CoverCrop.Rect(x: 70.0 / 1500, y: 220.0 / 1000, width: 160.0 / 1500, height: 160.0 / 1000)

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "MemoryBookInsideCropTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func testInsideCropFollowsTheFaceAndOtherwiseStaysInTheMiddle() async throws {
        let photo = try XCTUnwrap(MemoryBookImages.decoded(url: writePhoto(rotated: false), maxPixelSize: 1500))
        let face = self.face
        let followed = try await shareOfDiscShown(photo) { image, box in Self.focus(on: face, image, box) }
        XCTAssertEqual(followed, 1, accuracy: 0.05)
        let middle = try await shareOfDiscShown(photo) { _, _ in nil }
        XCTAssertLessThan(middle, 0.05)
    }

    func testARotatedPhotoIsCroppedAsItIsShown() async throws {
        let photo = try XCTUnwrap(MemoryBookImages.decoded(url: writePhoto(rotated: true), maxPixelSize: 1500))
        XCTAssertEqual(photo.width, 1500)
        XCTAssertEqual(photo.height, 1000)
        let face = self.face
        let followed = try await shareOfDiscShown(photo) { image, box in Self.focus(on: face, image, box) }
        XCTAssertEqual(followed, 1, accuracy: 0.05)
    }

    func testStoppingWhileAPhotoIsLookedAtLeavesNoFile() async throws {
        let url = try writePhoto(rotated: false)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        var moments: [RecapMomentInput] = []
        var photos: [String: MemoryBookPhoto] = [:]
        var sources: [String: MemoryBookImages.Source] = [:]
        for (index, ratio) in [0.6, 0.8].enumerated() {
            let id = "photo-\(index)"
            let date = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 4, day: index + 1, hour: 10)))
            // A photo both marked as a favourite fills its page.
            moments.append(RecapMomentInput(id: id, captureDate: date, isOwnFavorite: index == 0, isPartnerFavorite: index == 0))
            photos[id] = MemoryBookPhoto(id: id, date: date)
            sources[id] = MemoryBookImages.Source(
                id: id, original: PeopleMediaDescriptor(id: id, bookmarkData: nil, photosLocalIdentifier: nil),
                sharedPreview: url, thumbnail: ThumbnailSource(id: id), aspectRatio: ratio
            )
        }
        let recap = try XCTUnwrap(YearRecapBuilder.build(year: 2026, from: moments, couple: RecapCouplePeople(), calendar: calendar))
        let data = YearRecapPDFData(
            year: 2026, recap: recap, moments: moments, collections: [], photosByID: photos, sources: sources,
            photoTimeZoneOffsets: [:], routeStops: [], myName: "Robin", partnerName: "Kai"
        )
        let plan = MemoryBookPDF.yearRecapPlan(data: data, locale: Locale(identifier: "en_US"), calendar: calendar)
        let destination = folder.appending(path: "Stopped.pdf")
        let looking = expectation(description: "a photo is being looked at")
        looking.assertForOverFulfill = false
        let gate = DispatchSemaphore(value: 0)
        let exportSources = sources
        let task = Task {
            try await MemoryBookPDF.exportYearRecap(
                plan, sources: exportSources, to: destination, coverFocus: CoverFocus(x: 0.5, y: 0.5),
                insideFocus: { _, _ in
                    looking.fulfill()
                    _ = gate.wait(timeout: .now() + 30)
                    return nil
                }
            ) { _ in }
        }
        await fulfillment(of: [looking], timeout: 30)
        task.cancel()
        gate.signal()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    // MARK: Helpers

    private static func focus(on face: CoverCrop.Rect, _ image: CGImage, _ box: CGSize) -> CoverFocus? {
        CoverCrop.focus(
            keeping: [face],
            imageSize: CoverCrop.Size(width: Double(image.width), height: Double(image.height)),
            boxSize: CoverCrop.Size(width: Double(box.width), height: Double(box.height))
        )
    }

    /// Writes an empty cover and a page with `photo` in a tall frame, and
    /// returns how much of the disc is on that page, from 0 to 1.
    private func shareOfDiscShown(
        _ photo: CGImage, insideFocus: @escaping @Sendable (CGImage, CGSize) -> CoverFocus?
    ) async throws -> Double {
        let metrics = MemoryBookPageSize.a5.metrics
        let frame = MemoryBookRect(x: 40, y: 60, width: 150, height: 300)
        func page(_ pieces: [MemoryBookPiece]) -> MemoryBookPage {
            MemoryBookPage(pieces: pieces, footer: ("", ""), contentX: 40, contentWidth: metrics.contentWidth)
        }
        let url = folder.appending(path: "\(UUID().uuidString).pdf")
        try await MemoryBookPDF.write(
            [page([]), page([MemoryBookPiece(content: .photo(id: "photo", fills: true), frame: frame)])],
            title: "Test", to: url, metrics: metrics, insideFocus: insideFocus,
            image: { _, _, _ in photo }, page: { _ in }
        )
        let document = try XCTUnwrap(CGPDFDocument(url as CFURL))
        let drawn = try XCTUnwrap(document.page(at: 2))
        let width = Int(metrics.pageWidth), height = Int(metrics.pageHeight)
        let context = try makeContext(width: width, height: height)
        context.drawPDFPage(drawn)
        let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        var red = 0
        for y in 0..<height {
            for x in 0..<width {
                let pixel = pixels + y * context.bytesPerRow + x * 4
                if pixel[0] > 160, pixel[1] < 100, pixel[2] < 100 { red += 1 }
            }
        }
        // The photo is 1000 pixels tall and drawn 300 points tall.
        let radius: Double = 80 * 0.3
        return Double(red) / (Double.pi * radius * radius)
    }

    private func makeContext(width: Int, height: Int) throws -> CGContext {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(CGColor(srgbRed: 0.8, green: 0.8, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context
    }

    /// A 1500 × 1000 photo with the disc centred 150 from the left and 300
    /// from the top. `rotated`: stored on its side with an EXIF orientation
    /// that turns it upright.
    private func writePhoto(rotated: Bool) throws -> URL {
        let context = try makeContext(width: rotated ? 1000 : 1500, height: rotated ? 1500 : 1000)
        context.setFillColor(CGColor(srgbRed: 0.9, green: 0.1, blue: 0.1, alpha: 1))
        // Core Graphics counts from the bottom left.
        let centre = rotated ? CGPoint(x: 300, y: 150) : CGPoint(x: 150, y: 700)
        context.fillEllipse(in: CGRect(x: centre.x - 80, y: centre.y - 80, width: 160, height: 160))
        let url = folder.appending(path: "\(UUID().uuidString).jpg")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        let properties: [CFString: Any] = [kCGImagePropertyOrientation: rotated ? 6 : 1]
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }
}
