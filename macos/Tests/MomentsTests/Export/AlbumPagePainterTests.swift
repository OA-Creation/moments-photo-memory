import AppKit
@testable import MomentsCore
import XCTest
@testable import Moments

final class AlbumPagePainterTests: XCTestCase {
    private let metrics = MemoryBookPageSize.a5.metrics

    private static func solid(_ red: CGFloat, _ green: CGFloat) -> CGImage? {
        let context = CGContext(data: nil, width: 60, height: 40, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        context?.setFillColor(CGColor(red: red, green: green, blue: 0, alpha: 1))
        context?.fill(CGRect(x: 0, y: 0, width: 60, height: 40))
        return context?.makeImage()
    }

    private func source(_ id: String) -> MemoryBookImages.Source {
        MemoryBookImages.Source(id: id, original: PeopleMediaDescriptor(id: id, bookmarkData: nil, photosLocalIdentifier: nil),
                                sharedPreview: nil, thumbnail: ThumbnailSource(id: id), aspectRatio: 1.5)
    }

    /// The colour at a point of the page, from the page's top left.
    private func colour(_ image: CGImage, x: Double, y: Double) throws -> (red: UInt8, green: UInt8, blue: UInt8) {
        var bytes = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let scale = Double(image.width) / metrics.pageWidth
        let left = x * scale, below = Double(image.height) - y * scale
        context.draw(image, in: CGRect(x: -left, y: -below, width: Double(image.width), height: Double(image.height)))
        return (bytes[0], bytes[1], bytes[2])
    }

    func testAPageIsDrawnUprightWithEachPhotoInItsPlace() async throws {
        let page = MemoryBookPage(pieces: [
            MemoryBookPiece(content: .photo(id: "red", fills: false), frame: MemoryBookRect(x: 40, y: 50, width: 150, height: 100)),
            MemoryBookPiece(content: .photo(id: "green", fills: false), frame: MemoryBookRect(x: 40, y: 400, width: 150, height: 100)),
        ], footer: (left: "", right: ""))
        let painted = await AlbumPagePainter.paint(
            page, isCover: false, metrics: metrics, routeStops: [], sources: ["red": source("red"), "green": source("green")], pixelWidth: 420,
            loader: { source, _ in source.id == "red" ? Self.solid(1, 0) : Self.solid(0, 1) }
        )
        let image = try XCTUnwrap(painted)
        XCTAssertEqual(image.width, 420)
        XCTAssertEqual(Double(image.height), 420 * metrics.pageHeight / metrics.pageWidth, accuracy: 1)
        let top = try colour(image, x: 115, y: 100), bottom = try colour(image, x: 115, y: 450), paper = try colour(image, x: 300, y: 300)
        XCTAssertTrue(top.red > 200 && top.green < 60, "\(top)")
        XCTAssertTrue(bottom.green > 200 && bottom.red < 60, "\(bottom)")
        XCTAssertTrue(paper.red > 240 && paper.green > 230, "\(paper)")
    }

    func testTheCoverKeepsTheCropThePersonSet() async throws {
        // Left half red, right half green, twice as wide as its place.
        let context = try XCTUnwrap(CGContext(data: nil, width: 400, height: 100, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 200, height: 100))
        context.setFillColor(CGColor(red: 0, green: 1, blue: 0, alpha: 1))
        context.fill(CGRect(x: 200, y: 0, width: 200, height: 100))
        let picture = try XCTUnwrap(context.makeImage())
        let page = MemoryBookPage(pieces: [
            MemoryBookPiece(content: .photo(id: "cover", fills: true), frame: MemoryBookRect(x: 40, y: 40, width: 200, height: 200)),
        ], footer: (left: "", right: ""))
        for (x, isRed) in [(0.0, true), (1.0, false)] {
            let painted = await AlbumPagePainter.paint(
                page, isCover: true, metrics: metrics, routeStops: [], sources: ["cover": source("cover")],
                coverFocus: CoverFocus(x: x, y: 0.5), pixelWidth: 420, loader: { _, _ in picture }
            )
            let middle = try colour(try XCTUnwrap(painted), x: 140, y: 140)
            XCTAssertEqual(middle.red > 200, isRed, "\(middle)")
            XCTAssertEqual(middle.green > 200, !isRed, "\(middle)")
        }
    }

    func testAMissingPhotoLeavesAPlaceAndACancelledPageIsNotShown() async throws {
        let page = MemoryBookPage(pieces: [
            MemoryBookPiece(content: .photo(id: "gone", fills: true), frame: MemoryBookRect(x: 0, y: 0, width: 200, height: 200)),
        ], footer: (left: "", right: ""))
        let metrics = metrics, sources = ["gone": source("gone")]
        let empty = await AlbumPagePainter.paint(page, isCover: false, metrics: metrics, routeStops: [], sources: sources, pixelWidth: 100, loader: { _, _ in nil })
        XCTAssertNotNil(empty)
        let task = Task { () -> Bool in
            let image = await AlbumPagePainter.paint(page, isCover: false, metrics: metrics, routeStops: [], sources: sources, pixelWidth: 100) { _, _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return nil
            }
            return image == nil
        }
        let stopped = await task.value
        XCTAssertTrue(stopped)
    }

    @MainActor
    func testArrowKeysTurnPagesUnlessSomethingElseUsesThem() {
        // An arrow key carries these two flags itself.
        let own: NSEvent.ModifierFlags = [.numericPad, .function]
        XCTAssertEqual(PageTurnKeys.step(keyCode: 123, modifiers: own, responder: nil), -1)
        XCTAssertEqual(PageTurnKeys.step(keyCode: 124, modifiers: own, responder: NSButton()), 1)
        XCTAssertNil(PageTurnKeys.step(keyCode: 125, modifiers: own, responder: nil))
        XCTAssertNil(PageTurnKeys.step(keyCode: 124, modifiers: own.union(.command), responder: nil))
        XCTAssertNil(PageTurnKeys.step(keyCode: 124, modifiers: own, responder: NSTextView()))
        XCTAssertNil(PageTurnKeys.step(keyCode: 124, modifiers: own, responder: NSSegmentedControl()))
    }

    func testThePaperIsNamedShortlyInTheRightColumn() {
        for size in MemoryBookPageSize.allCases {
            let name = size.shortLabel
            XCTAssertFalse(name.isEmpty)
            XCTAssertTrue(L10nTable.review.localized(size.labelKey).hasPrefix(name), name)
            XCTAssertFalse(name.contains("(") || name.contains("（"), name)
        }
    }

    /// The whole book is shown unless someone switches it off, also when the
    /// switch comes as text from the command line.
    func testTheWholeBookIsOnUnlessSwitchedOff() throws {
        let suite = "AlbumPreviewFlag.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(AlbumPreviewFlag.isEnabled(in: defaults))
        defaults.set("NO", forKey: AlbumPreviewFlag.defaultsKey)
        XCTAssertFalse(AlbumPreviewFlag.isEnabled(in: defaults))
        defaults.set("YES", forKey: AlbumPreviewFlag.defaultsKey)
        XCTAssertTrue(AlbumPreviewFlag.isEnabled(in: defaults))
    }
}
