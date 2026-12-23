import AppKit
import MomentsCore
import SwiftUI
import XCTest
@testable import Moments

/// On its way in or out, a chapter's page and the photo in flight below it
/// stay together (motion.md 6.2).
@MainActor
final class ChapterFlightTogetherTests: XCTestCase {
    private let titleBar: CGFloat = 52
    private let pageSize = CGSize(width: 960, height: 800)
    private let tripID = "trip-together"

    private func makeFlight() throws -> ChapterFlight {
        let flight = ChapterFlight()
        let item = MediaItem(id: "cover-together", kind: .photo, width: 1200, height: 900)
        flight.record(page: CGRect(origin: .zero, size: pageSize), titleBar: titleBar)
        flight.record(prints: CGRect(x: 44, y: 270, width: 210, height: 149), of: tripID, covers: [item], lifted: false, scale: 0.8)
        flight.record(card: CGRect(x: 24, y: 254, width: 880, height: 181), of: tripID)
        let cover: CGRect = try XCTUnwrap(flight.predictedCoverFrame)
        flight.record(cover: cover, of: tripID, item: item)
        return flight
    }

    /// A page like a chapter's: a red cover from the window's top edge, blue
    /// days below.
    private struct Page: View {
        let coverHeight: CGFloat

        var body: some View {
            VStack(spacing: 0) {
                Color(red: 1, green: 0, blue: 0).frame(height: coverHeight)
                Color(red: 0, green: 0, blue: 1)
            }
            .ignoresSafeArea(.container, edges: .top)
        }
    }

    /// The first and last row, in points, where the cover is drawn at `x`.
    private func coverRows(_ image: CGImage, x: CGFloat) throws -> (top: CGFloat, bottom: CGFloat) {
        let rep = NSBitmapImageRep(cgImage: image)
        let column: Int = Int(x)
        var rows: [Int] = []
        for row in 0..<rep.pixelsHigh {
            guard let color: NSColor = rep.colorAt(x: column, y: row)?.usingColorSpace(.sRGB) else { continue }
            let isRed: Bool = color.redComponent > 0.7 && color.blueComponent < 0.3 && color.greenComponent < 0.4
            if isRed { rows.append(row) }
        }
        let first: Int = try XCTUnwrap(rows.first, "The cover is not drawn at x \(x)")
        let last: Int = try XCTUnwrap(rows.last)
        return (CGFloat(first), CGFloat(last + 1))
    }

    func testThePagesCoverLiesOnThePhotoAllTheWay() throws {
        let flight = try makeFlight()
        XCTAssertTrue(flight.beginClose(tripID, reduceMotion: false))
        let path: ChapterSheetPath = try XCTUnwrap(flight.path(of: tripID))
        // The page is fully in from 0.35 on, so its colours can be read.
        for progress: Double in [0.4, 0.6, 0.8, 0.95, 1] {
            let page = Page(coverHeight: flight.coverHeight)
                .modifier(ChapterSheetReveal(flight: flight, tripID: tripID, progress: progress))
                .safeAreaInset(edge: .top, spacing: 0) { Color.clear.frame(height: titleBar) }
                .frame(width: pageSize.width, height: pageSize.height)
                .background(Color.white)
            let renderer = ImageRenderer(content: page)
            renderer.scale = 1
            let image: CGImage = try XCTUnwrap(renderer.cgImage)
            let photo: CGRect = path.photo(at: progress)
            let rows = try coverRows(image, x: photo.midX)
            XCTAssertEqual(rows.top, photo.maxY - photo.width / path.cover.width * path.cover.height, accuracy: 1.5, "Top of the cover at \(progress)")
            XCTAssertEqual(rows.bottom, photo.maxY, accuracy: 1.5, "Bottom of the cover at \(progress)")
        }
    }

    func testThePhotoStaysUntilThePageLeaves() throws {
        let flight = try makeFlight()
        let host = NSHostingView(
            rootView: ChapterFlightLayer()
                .environment(flight)
                .frame(width: pageSize.width, height: pageSize.height)
        )
        host.frame = NSRect(origin: .zero, size: pageSize)
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: pageSize.width, height: pageSize.height), styleMask: [.borderless], backing: .buffered, defer: false)
        window.alphaValue = 0
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertTrue(flight.beginClose(tripID, reduceMotion: false))
        let cover: CGRect = try XCTUnwrap(flight.shot?.from)
        // A busy moment before the page starts to leave.
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let view: MacHeroCompositorView = try XCTUnwrap(Self.compositor(in: host))
        XCTAssertEqual(view.currentHeroLocalFrame.width, cover.width, accuracy: 0.5, "The photo left before the page")
        XCTAssertEqual(view.currentHeroLocalFrame.maxY, cover.maxY, accuracy: 0.5, "The photo left before the page")
        flight.cancel()
    }

    private static func compositor(in view: NSView) -> MacHeroCompositorView? {
        if let found = view as? MacHeroCompositorView { return found }
        for subview in view.subviews {
            if let found = compositor(in: subview) { return found }
        }
        return nil
    }
}
