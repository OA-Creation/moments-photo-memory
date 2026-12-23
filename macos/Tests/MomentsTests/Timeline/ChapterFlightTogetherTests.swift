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

    @MainActor
    @Observable
    final class Shelf {
        var openTripID: String?
    }

    /// A shelf and a page like a chapter's: a cover from the window's top
    /// edge, days below, in a scroll view that reaches under the title bar.
    private struct Stage: View {
        let flight: ChapterFlight
        let shelf: Shelf
        let item: MediaItem

        var body: some View {
            ZStack(alignment: .topLeading) {
                Color.white
                ChapterFlightLayer()
                if let tripID = shelf.openTripID {
                    ScrollView {
                        VStack(spacing: 0) {
                            Color.red
                                .frame(height: flight.coverHeight)
                                .onGeometryChange(for: CGRect.self) { proxy in
                                    proxy.frame(in: .global)
                                } action: { frame in
                                    flight.record(cover: frame, of: tripID, item: item)
                                }
                            Color.blue.frame(height: 2000)
                        }
                        .background { ChapterPageAnchor(flight: flight, tripID: tripID).id(tripID) }
                    }
                    .ignoresSafeArea(.container, edges: .top)
                    .transition(ChapterMotion.sheet(of: tripID, flight: flight))
                    .zIndex(1)
                }
            }
            .environment(flight)
            .modifier(ChapterOpenedReport(openTripID: shelf.openTripID, flight: flight))
        }
    }

    /// A window that is never put on a screen, so nothing draws or lays it out
    /// by itself: this does, for `seconds` or until `done`.
    private func pump(_ window: NSWindow, seconds: Double, until done: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !done() { tick(window) }
    }

    private func tick(_ window: NSWindow) {
        window.layoutIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.008))
    }

    /// Runs the window until `done`, and collects how far the cover and
    /// the photo are apart on the screen, by how large the page is drawn.
    private func watch(_ flight: ChapterFlight, in window: NSWindow, until done: () -> Bool) -> [CGFloat] {
        var gaps: [CGFloat] = []
        pump(window, seconds: 1.4) {
            if let gap: CGFloat = flight.shownGap(tripID), let scale: CGFloat = flight.shownPageScale(tripID), scale < 0.98 {
                gaps.append(gap)
            }
            return done()
        }
        return gaps
    }

    /// In a window with a title bar that never comes on a screen, measured from Core Animation's
    /// presentation layers: opening, closing, and turning back halfway.
    func testThePagesCoverLiesOnThePhotoAllTheWay() throws {
        let flight = ChapterFlight()
        let shelf = Shelf()
        let item = MediaItem(id: "cover-together", kind: .photo, width: 1200, height: 900)
        let host = NSHostingView(rootView: Stage(flight: flight, shelf: shelf, item: item))
        let window = NSWindow(
            contentRect: NSRect(x: -5000, y: -5000, width: pageSize.width, height: pageSize.height),
            styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false
        )
        window.alphaValue = 0
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        pump(window, seconds: 0.2)
        XCTAssertGreaterThan(flight.titleBarHeight, 10, "The window has no title bar over the page")
        flight.record(prints: CGRect(x: 44, y: 270, width: 210, height: 149), of: tripID, covers: [item], lifted: false, scale: 0.8)
        flight.record(card: CGRect(x: 24, y: 254, width: 880, height: 181), of: tripID)

        let otherID: String = "trip-other"
        flight.record(prints: CGRect(x: 44, y: 471, width: 210, height: 149), of: otherID, covers: [item], lifted: false, scale: 0.8)
        flight.record(card: CGRect(x: 24, y: 455, width: 880, height: 181), of: otherID)

        func open(_ id: String? = nil) {
            let id: String = id ?? tripID
            flight.open(id, reduceMotion: false, animation: nil) { shelf.openTripID = id }
        }
        func close() {
            let closed: () -> Void = { shelf.openTripID = nil }
            flight.close(tripID, reduceMotion: false, animation: nil, plainly: closed, closed)
        }
        /// Whether a click below the cover, where the open page lies, goes to it.
        func takesClicks(_ id: String) -> Bool {
            guard let page: NSScrollView = flight.pageScrollView(of: id) else { return false }
            return window.contentView?.hitTest(NSPoint(x: 480, y: 200))?.isDescendant(of: page) ?? false
        }
        func checkAtRest(_ id: String, _ when: String) throws {
            XCTAssertNil(flight.shot, "The page did not land \(when)")
            let page: NSScrollView = try XCTUnwrap(flight.pageScrollView(of: id), "No page \(when)")
            XCTAssertNotNil(page.window, "The page is not in the window \(when)")
            XCTAssertNil(page.layer?.mask, "The page is still cut \(when)")
            XCTAssertNil(flight.shownPageScale(id), "The page is still animated \(when)")
        }
        func check(_ gaps: [CGFloat], _ when: String) {
            XCTAssertGreaterThanOrEqual(gaps.count, 5, "Too few moments seen \(when)")
            XCTAssertLessThanOrEqual(gaps.max() ?? 0, 1.5, "The cover and the photo came apart \(when)")
        }

        open()
        check(watch(flight, in: window, until: { flight.shot == nil }), "opening")
        XCTAssertNil(flight.shot, "The page did not land")
        XCTAssertNil(flight.shownPageScale(tripID), "The page is still animated at rest")

        XCTAssertTrue(takesClicks(tripID), "The open page takes no clicks")
        close()
        var tookClicks: Bool = false
        check(watch(flight, in: window, until: {
            if (flight.shownPageScale(self.tripID) ?? 1) < 0.98, takesClicks(self.tripID) { tookClicks = true }
            return flight.shot == nil
        }), "closing")
        XCTAssertFalse(tookClicks, "The page on its way out takes the shelf's clicks")
        // The page is kept a moment longer; its paper would hide the shelf.
        XCTAssertNil(flight.shot, "The page did not go back into its card")
        XCTAssertFalse(flight.showsOwnPaper(tripID), "The closed page covers the shelf with its paper")
        pump(window, seconds: 0.4)
        XCTAssertFalse(flight.showsOwnPaper(tripID), "The closed page covers the shelf with its paper")

        open()
        _ = watch(flight, in: window, until: { (flight.shownPageScale(self.tripID) ?? 1) > 0.5 && (flight.shownPageScale(self.tripID) ?? 1) < 0.98 })
        let before: CGFloat = try XCTUnwrap(flight.shownPageScale(tripID), "The page was not on its way")
        close()
        tick(window)
        let after: CGFloat = try XCTUnwrap(flight.shownPageScale(tripID), "The page vanished on turning back")
        XCTAssertEqual(after, before, accuracy: 0.25, "The page jumped on turning back")
        tookClicks = false
        check(watch(flight, in: window, until: {
            if takesClicks(self.tripID) { tookClicks = true }
            return flight.shot == nil
        }), "turning back")
        XCTAssertFalse(tookClicks, "The page turned back takes the shelf's clicks")
        XCTAssertNil(flight.shot, "The page did not go back into its card")

        // Opened again at once, and again while it closes: it ends open.
        open()
        check(watch(flight, in: window, until: { flight.shot == nil }), "opening again")
        close()
        _ = watch(flight, in: window, until: { (flight.shownPageScale(self.tripID) ?? 1) < 0.8 })
        open()
        check(watch(flight, in: window, until: { flight.shot == nil }), "opening again on the way back")
        try checkAtRest(tripID, "after opening again on the way back")
        XCTAssertTrue(flight.showsOwnPaper(tripID), "The page opened again has no paper")
        pump(window, seconds: 0.1)
        XCTAssertTrue(takesClicks(tripID), "The page opened again takes no clicks")
        try checkAtRest(tripID, "once it takes clicks again")

        // Back, opened again on the way, and Back once more: it stays out of
        // sight until SwiftUI has taken it away.
        close()
        _ = watch(flight, in: window, until: { (flight.shownPageScale(self.tripID) ?? 1) < 0.8 })
        open()
        tick(window)
        close()
        XCTAssertTrue(flight.isClosing(tripID), "The page opened again did not turn back")
        var showsWhole: Bool = false
        func lookForWholePage() {
            guard let page: NSScrollView = flight.pageScrollView(of: tripID), page.window != nil else { return }
            if page.layer?.mask == nil { showsWhole = true }
        }
        pump(window, seconds: 1.4, until: {
            lookForWholePage()
            return flight.shot == nil
        })
        XCTAssertNil(flight.shot, "The page did not go back into its card")
        pump(window, seconds: 0.4, until: {
            lookForWholePage()
            return false
        })
        XCTAssertFalse(showsWhole, "The page lay over the shelf at full size after turning back twice")
        XCTAssertNil(shelf.openTripID)
        open()
        pump(window, seconds: 1.4, until: { flight.shot == nil })
        pump(window, seconds: 0.1)
        try checkAtRest(tripID, "after turning back twice")

        // Another chapter's card clicked while this one closes.
        close()
        _ = watch(flight, in: window, until: { (flight.shownPageScale(self.tripID) ?? 1) < 0.8 })
        open(otherID)
        XCTAssertFalse(flight.showsOwnPaper(tripID), "The page being left covers the shelf with its paper")
        pump(window, seconds: 1.4, until: { flight.shot == nil })
        // Long enough for the first one's way back to have ended too.
        pump(window, seconds: 0.6)
        try checkAtRest(otherID, "after another chapter was closing")
        XCTAssertTrue(flight.showsOwnPaper(otherID), "The open page has no paper")

        // Something else comes before the way back has started.
        shelf.openTripID = tripID
        pump(window, seconds: 0.1)
        XCTAssertTrue(flight.showsOwnPaper(tripID), "A page opened without its card has no paper")
        pump(window, seconds: 0.4)
        close()
        XCTAssertEqual(shelf.openTripID, tripID)
        flight.cancel()
        XCTAssertNil(shelf.openTripID, "The chapter asked to close stayed open")

        // Closed into its card, then opened from another page of the app,
        // where the shelf comes up with the chapter already open.
        open()
        pump(window, seconds: 1.4, until: { flight.shot == nil })
        close()
        pump(window, seconds: 1.4, until: { flight.shot == nil })
        XCTAssertFalse(flight.showsOwnPaper(tripID))
        window.contentView = NSView()
        pump(window, seconds: 0.1)
        shelf.openTripID = tripID
        window.contentView = NSHostingView(rootView: Stage(flight: flight, shelf: shelf, item: item))
        pump(window, seconds: 0.4)
        XCTAssertTrue(flight.showsOwnPaper(tripID), "The chapter opened from another page has no paper")
        XCTAssertFalse(flight.left.contains(tripID), "The chapter opened from another page takes no clicks")
        try checkAtRest(tripID, "when opened from another page")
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
