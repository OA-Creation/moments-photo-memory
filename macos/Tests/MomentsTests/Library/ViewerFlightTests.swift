import AppKit
import XCTest
@testable import Moments

@MainActor
final class ViewerFlightTests: XCTestCase {
    private let window = CGRect(x: 0, y: 0, width: 1200, height: 800)
    private let cell = CGRect(x: 300, y: 200, width: 160, height: 120)
    private let photo = CGRect(x: 100, y: 80, width: 700, height: 520)
    private let viewer = UUID()

    private func makeFlight(thumbnail: Bool = true) -> ViewerFlight {
        let flight = ViewerFlight()
        flight.bounds = window
        let image = NSImage(size: NSSize(width: 4, height: 3))
        flight.thumbnail = { _ in thumbnail ? image : nil }
        return flight
    }

    func testOpensFromTheCellAndLandsInTheViewer() throws {
        let flight = makeFlight()
        flight.setCell("a", frame: cell)
        flight.open("a", reduceMotion: false)
        let shot: ViewerFlight.Shot = try XCTUnwrap(flight.shot)
        XCTAssertEqual(shot.from, cell)
        XCTAssertNil(shot.to)
        XCTAssertTrue(flight.hidesViewerPhoto)

        flight.photoMoved(photo, by: viewer)
        XCTAssertEqual(flight.shot?.to, photo)
        flight.land(shot.id, closing: false)
        XCTAssertNil(flight.shot)
        XCTAssertFalse(flight.hidesViewerPhoto)
    }

    func testTheViewerMayLayOutBeforeTheOpenIsAnnounced() {
        let flight = makeFlight()
        flight.setCell("a", frame: cell)
        flight.photoMoved(photo, by: viewer)
        flight.open("a", reduceMotion: false)
        XCTAssertEqual(flight.shot?.to, photo)
    }

    func testAClosedViewerFadingOutIsNotTheNextTarget() {
        let flight = makeFlight()
        flight.setCell("a", frame: cell)
        flight.open("a", reduceMotion: false)
        flight.photoMoved(photo, by: viewer)
        flight.close("a", into: "a", by: viewer, image: nil, reduceMotion: true, isZoomed: false)
        flight.viewerClosed()
        // The old card, scaling as it fades, still reports its photo.
        flight.photoMoved(CGRect(x: 0, y: 0, width: 10, height: 10), by: viewer)
        flight.open("a", reduceMotion: false)
        XCTAssertNil(flight.shot?.to, "A report from a closed viewer was kept")
        let next = UUID()
        flight.photoMoved(photo, by: next)
        XCTAssertEqual(flight.shot?.to, photo)
    }

    func testANewPositionTurnsTheFlightBeforeItLands() {
        let flight = makeFlight()
        flight.setCell("a", frame: cell)
        flight.open("a", reduceMotion: false)
        flight.photoMoved(photo, by: viewer)
        let settled = photo.offsetBy(dx: 4, dy: 3)
        flight.photoMoved(settled, by: viewer)
        XCTAssertEqual(flight.shot?.to, settled)
    }

    func testACellThatReportsLateStillFlies() {
        let flight = makeFlight()
        flight.gridAppeared()
        flight.open("a", reduceMotion: false)
        XCTAssertNil(flight.shot)
        XCTAssertTrue(flight.hidesViewerPhoto, "The photo showed before the cell could answer")
        flight.setCell("a", frame: cell)
        XCTAssertEqual(flight.shot?.from, cell)
    }

    func testOpeningFromAScreenWithoutMarkedCellsShowsThePhotoAtOnce() {
        let flight = makeFlight()
        flight.open("a", reduceMotion: false)
        XCTAssertNil(flight.shot)
        XCTAssertFalse(flight.hidesViewerPhoto, "The photo waited for a cell no screen will report")
    }

    func testReduceMotionFades() {
        let flight = makeFlight()
        flight.setCell("a", frame: cell)
        flight.open("a", reduceMotion: true)
        XCTAssertNil(flight.shot)
        XCTAssertFalse(flight.hidesViewerPhoto)
        flight.photoMoved(photo, by: viewer)
        flight.close("a", into: "a", by: viewer, image: nil, reduceMotion: true, isZoomed: false)
        XCTAssertNil(flight.shot)
        XCTAssertFalse(flight.hidesViewerPhoto)
    }

    func testWithoutAThumbnailNothingFliesAndThePhotoShows() {
        let flight = makeFlight(thumbnail: false)
        flight.setCell("a", frame: cell)
        flight.open("a", reduceMotion: false)
        XCTAssertNil(flight.shot)
        XCTAssertFalse(flight.hidesViewerPhoto)
    }

    func testAnOffScreenCellFades() {
        let flight = makeFlight()
        flight.setCell("a", frame: CGRect(x: 300, y: 3000, width: 160, height: 120))
        flight.open("a", reduceMotion: false)
        flight.photoMoved(photo, by: viewer)
        XCTAssertNil(flight.shot)
        XCTAssertFalse(flight.hidesViewerPhoto)
    }

    func testClosingFliesBackIntoTheCell() throws {
        let flight = makeFlight()
        flight.setCell("a", frame: cell)
        flight.open("a", reduceMotion: false)
        flight.photoMoved(photo, by: viewer)
        flight.land(try XCTUnwrap(flight.shot).id, closing: false)

        flight.close("a", into: "a", by: viewer, image: nil, reduceMotion: false, isZoomed: false)
        let back: ViewerFlight.Shot = try XCTUnwrap(flight.shot)
        XCTAssertTrue(back.isClosing)
        XCTAssertEqual(back.from, photo)
        XCTAssertEqual(back.to, cell)
        // The window's own close notice does not cut the flight short.
        flight.viewerClosed()
        XCTAssertEqual(flight.shot, back)
        flight.land(back.id, closing: true)
        XCTAssertNil(flight.shot)
        XCTAssertFalse(flight.hidesViewerPhoto)
    }

    func testClosingWhileOpeningTurnsRoundMidAir() throws {
        let flight = makeFlight()
        flight.setCell("a", frame: cell)
        flight.open("a", reduceMotion: false)
        flight.photoMoved(photo, by: viewer)
        let opening: ViewerFlight.Shot = try XCTUnwrap(flight.shot)
        flight.close("a", into: "a", by: viewer, image: nil, reduceMotion: false, isZoomed: false)
        let turned: ViewerFlight.Shot = try XCTUnwrap(flight.shot)
        XCTAssertEqual(turned.id, opening.id, "A new photo replaced the one in the air")
        XCTAssertTrue(turned.isClosing)
        XCTAssertEqual(turned.to, cell)
        // The opening animation's end no longer counts.
        flight.land(opening.id, closing: false)
        XCTAssertNotNil(flight.shot)
    }

    func testAZoomedInPhotoFades() throws {
        let flight = makeFlight()
        flight.setCell("a", frame: cell)
        flight.open("a", reduceMotion: false)
        flight.photoMoved(photo, by: viewer)
        flight.land(try XCTUnwrap(flight.shot).id, closing: false)
        flight.close("a", into: "a", by: viewer, image: nil, reduceMotion: false, isZoomed: true)
        XCTAssertNil(flight.shot)
        XCTAssertFalse(flight.hidesViewerPhoto)
    }

    func testClosingByAnotherRouteEndsAnOpening() {
        let flight = makeFlight()
        flight.setCell("a", frame: cell)
        flight.open("a", reduceMotion: false)
        flight.viewerClosed()
        XCTAssertNil(flight.shot)
        XCTAssertFalse(flight.hidesViewerPhoto)
    }

    func testFlightSpecHasNoShadow() throws {
        let flight = makeFlight()
        flight.setCell("a", frame: cell)
        flight.open("a", reduceMotion: false)
        flight.photoMoved(photo, by: viewer)
        let shot = try XCTUnwrap(flight.shot)
        let spec = ViewerFlightLayer.spec(for: shot)
        XCTAssertFalse(spec.showsShadow)
        XCTAssertEqual(spec.shadowOpacity, 0)
        XCTAssertEqual(spec.shadowRadius, 0)
        XCTAssertEqual(spec.shadowOffset, .zero)
    }

    func testCloseCurrentRetiresActiveViewerAndFliesBack() throws {
        let flight = makeFlight()
        flight.setCell("a", frame: cell)
        flight.open("a", reduceMotion: false)
        flight.photoMoved(photo, by: viewer)
        flight.land(try XCTUnwrap(flight.shot).id, closing: false)

        flight.closeCurrent("a", into: "a", image: nil, reduceMotion: false, isZoomed: false)
        let back = try XCTUnwrap(flight.shot)
        XCTAssertTrue(back.isClosing)
        XCTAssertEqual(back.from, photo)
        XCTAssertEqual(back.to, cell)
        flight.land(back.id, closing: true)

        // The retired viewer's late frame reports must be ignored on the next open.
        flight.photoMoved(CGRect(x: 0, y: 0, width: 10, height: 10), by: viewer)
        flight.open("a", reduceMotion: false)
        XCTAssertNil(flight.shot?.to)
    }

    func testDoubleClickOnZoomScrollViewInvokesCloseWithoutZooming() throws {
        let scrollView = PhotoZoomScrollView()
        scrollView.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        scrollView.setFittedSize(CGSize(width: 400, height: 300))
        var closedZoomStates: [Bool] = []
        scrollView.onDoubleClick = { closedZoomStates.append($0) }

        let doubleClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 300, y: 200),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 2,
            pressure: 1
        ))

        // At fit: double click closes and keeps magnification at 1x.
        scrollView.mouseDown(with: doubleClick)
        XCTAssertEqual(closedZoomStates, [false])
        XCTAssertEqual(scrollView.magnification, 1, accuracy: 0.001)

        // While zoomed: double click still closes rather than resetting zoom.
        scrollView.zoom(to: 2.0, at: CGPoint(x: 200, y: 150), animated: false)
        scrollView.mouseDown(with: doubleClick)
        XCTAssertEqual(closedZoomStates, [false, true])
        XCTAssertEqual(scrollView.magnification, 2.0, accuracy: 0.001)
    }

    func testDoubleClickAfterDeselectReusesRecentlyClearedCellFrame() throws {
        let flight = makeFlight()
        flight.gridAppeared()
        flight.setCell("a", frame: cell)
        // First click on an already-selected photo deselects it and tears down
        // its ViewerZoomSourceMarker (`cacheForDoubleClick: true`).
        flight.setCell("a", frame: nil, cacheForDoubleClick: true)
        // Second click opens the viewer immediately without waiting for remount.
        flight.open("a", reduceMotion: false)
        let shot = try XCTUnwrap(flight.shot, "Opening right after deselect must reuse recently cleared cell frame on Frame 0")
        XCTAssertEqual(shot.from, cell)
        XCTAssertTrue(flight.isInFlightNonObserved)
        flight.land(shot.id, closing: false)
        XCTAssertFalse(flight.isInFlightNonObserved)
    }

    func testScrollingFocusedCellOffscreenDoesNotReuseLastClearedCell() {
        let flight = makeFlight()
        flight.gridAppeared()
        flight.setCell("a", frame: cell)
        // Scrolling the focused cell offscreen clears it without `cacheForDoubleClick`.
        flight.setCell("a", frame: nil, cacheForDoubleClick: false)
        flight.open("a", reduceMotion: false)
        XCTAssertNil(flight.shot, "An offscreen scrolled cell must not reuse its stale pre-scroll rect")
    }

    func testLeavingGridClearsLastClearedCellAndFades() {
        let flight = makeFlight()
        flight.gridAppeared()
        flight.setCell("a", frame: cell)
        flight.setCell("a", frame: nil, cacheForDoubleClick: true)
        // Leaving the Library page drops sourceGrids to 0 and clears cached frames.
        flight.gridDisappeared()
        flight.open("a", reduceMotion: false)
        XCTAssertNil(flight.shot, "Opening on a screen with no grid must fade instead of flying from a stale grid cell")
        XCTAssertFalse(flight.hidesViewerPhoto)
    }

    func testWindowBoundsChangeInvalidatesLastClearedCell() {
        let flight = makeFlight()
        flight.gridAppeared()
        flight.setCell("a", frame: cell)
        flight.setCell("a", frame: nil, cacheForDoubleClick: true)
        flight.bounds = CGRect(x: 0, y: 0, width: 1400, height: 900)
        flight.open("a", reduceMotion: false)
        XCTAssertNil(flight.shot, "Resizing the window must invalidate cached cell coordinates")
    }

    func testInterruptOpeningImmediatelyClearsFlightAndRevealsPhoto() throws {
        let flight = makeFlight()
        flight.setCell("a", frame: cell)
        flight.open("a", reduceMotion: false)
        XCTAssertNotNil(flight.shot)
        XCTAssertTrue(flight.hidesViewerPhoto)
        XCTAssertTrue(flight.isInFlightNonObserved)

        flight.interruptOpening()
        XCTAssertNil(flight.shot)
        XCTAssertFalse(flight.hidesViewerPhoto)
        XCTAssertFalse(flight.isInFlightNonObserved)
    }

    func testOpenViewerSkipsOnOpenViewerHookWhenViewerAlreadyOpen() {
        let selection = SelectionModel()
        var openedIDs: [String] = []
        let token = selection.registerOpenViewerHandler { id in
            openedIDs.append(id)
        }
        selection.openViewer("a", in: ["a", "b"])
        XCTAssertEqual(openedIDs, ["a"])

        // Switching photos while the viewer is already open must not trigger a second open flight.
        selection.openViewer("b", in: ["a", "b"])
        XCTAssertEqual(openedIDs, ["a"])

        // After closing, opening again fires the hook.
        selection.viewerRequest = nil
        selection.openViewer("b", in: ["a", "b"])
        XCTAssertEqual(openedIDs, ["a", "b"])

        // Unregistering with a mismatched token leaves the active handler intact.
        selection.unregisterOpenViewerHandler(UUID())
        selection.viewerRequest = nil
        selection.openViewer("a", in: ["a", "b"])
        XCTAssertEqual(openedIDs, ["a", "b", "a"])

        selection.unregisterOpenViewerHandler(token)
        selection.viewerRequest = nil
        selection.openViewer("b", in: ["a", "b"])
        XCTAssertEqual(openedIDs, ["a", "b", "a"])
    }

    func testZoomControllerQueuesActionsUntilScrollViewAttaches() {
        let controller = PhotoZoomController()
        // Trigger zoom commands while PhotoZoomView is still deferred during flight.
        controller.zoom(by: 1.5)
        controller.zoom(byMagnification: 0.25, at: CGPoint(x: 300, y: 200))
        var customRan = false
        controller.enqueueWhenReady { _ in customRan = true }
        XCTAssertFalse(customRan)

        let scrollView = PhotoZoomScrollView()
        scrollView.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        scrollView.setFittedSize(CGSize(width: 400, height: 300))
        controller.attach(scrollView)

        XCTAssertTrue(customRan, "Queued custom zoom action must run as soon as PhotoZoomScrollView attaches")
        XCTAssertGreaterThan(scrollView.magnification, 1.5, "Queued zoom actions must apply upon scroll view attach")
    }

    func testOpenIfNeededDeduplicatesSynchronousOpen() throws {
        let flight = makeFlight()
        flight.setCell("a", frame: cell)
        flight.open("a", reduceMotion: false)
        let firstID = try XCTUnwrap(flight.shot?.id)

        // Subsequent .onChange(of: isClosed) must not restart the same open flight.
        flight.openIfNeeded("a", reduceMotion: false)
        XCTAssertEqual(flight.shot?.id, firstID)

        // Closing resets activeOpenID so reopening the same photo starts a fresh flight.
        flight.viewerClosed()
        flight.openIfNeeded("a", reduceMotion: false)
        let secondID = try XCTUnwrap(flight.shot?.id)
        XCTAssertNotEqual(secondID, firstID)
    }

    func testPredictedPhotoRectAccountsForVisibleFilmstrip() throws {
        // Landscape (width-constrained): midY shifts upward when the filmstrip takes bottom space.
        let landscape = NSImage(size: NSSize(width: 1600, height: 1200))
        let landscapeNoStrip = try XCTUnwrap(ViewerFlight.predictedPhotoRect(for: landscape, in: window, showsThumbnails: false))
        let landscapeWithStrip = try XCTUnwrap(ViewerFlight.predictedPhotoRect(for: landscape, in: window, showsThumbnails: true))
        XCTAssertLessThan(landscapeWithStrip.midY, landscapeNoStrip.midY, "Visible filmstrip must shift predicted photo center upward")

        // Portrait (height-constrained): height shrinks and midY shifts upward.
        let portrait = NSImage(size: NSSize(width: 1200, height: 1600))
        let portraitNoStrip = try XCTUnwrap(ViewerFlight.predictedPhotoRect(for: portrait, in: window, showsThumbnails: false))
        let portraitWithStrip = try XCTUnwrap(ViewerFlight.predictedPhotoRect(for: portrait, in: window, showsThumbnails: true))
        XCTAssertLessThan(portraitWithStrip.height, portraitNoStrip.height, "Visible filmstrip must shrink height-constrained photo")
        XCTAssertLessThan(portraitWithStrip.midY, portraitNoStrip.midY, "Visible filmstrip must shift portrait photo center upward")
    }

    func testIsClosingFlightNonObservedTracksClosingFlightsOnly() throws {
        let flight = makeFlight()
        let viewer = UUID()
        flight.setCell("a", frame: cell)

        XCTAssertFalse(flight.isClosingFlightNonObserved)
        flight.open("a", reduceMotion: false)
        XCTAssertFalse(flight.isClosingFlightNonObserved)
        flight.photoMoved(photo, by: viewer)
        let openID = try XCTUnwrap(flight.shot?.id)
        flight.land(openID, closing: false)
        XCTAssertFalse(flight.isClosingFlightNonObserved)

        flight.close("a", into: "a", by: viewer, image: nil, reduceMotion: false, isZoomed: false)
        XCTAssertTrue(flight.isClosingFlightNonObserved)
        let closeID = try XCTUnwrap(flight.shot?.id)
        flight.land(closeID, closing: true)
        XCTAssertFalse(flight.isClosingFlightNonObserved)

        // Zoomed or Reduce Motion closes fade instead of flying.
        flight.open("a", reduceMotion: false)
        flight.photoMoved(photo, by: UUID())
        flight.closeCurrent("a", into: "a", image: nil, reduceMotion: true, isZoomed: false)
        XCTAssertFalse(flight.isClosingFlightNonObserved)
    }

    func testExpireClosingFlightResetsIsClosingFlightNonObserved() async throws {
        let flight = makeFlight()
        let viewer = UUID()
        flight.setCell("a", frame: cell)
        flight.open("a", reduceMotion: false)
        flight.photoMoved(photo, by: viewer)
        let openID = try XCTUnwrap(flight.shot?.id)
        flight.land(openID, closing: false)

        flight.close("a", into: "a", by: viewer, image: nil, reduceMotion: false, isZoomed: false)
        XCTAssertNotNil(flight.shot)
        XCTAssertTrue(flight.isClosingFlightNonObserved)

        // Never call land(_:closing:) so expire(_:) cleans up after its 1-second timeout.
        let deadline = Date().addingTimeInterval(2.5)
        while flight.shot != nil && Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNil(flight.shot, "Closing flight must expire when land is never called")
        XCTAssertFalse(flight.hidesViewerPhoto)
        XCTAssertFalse(flight.isClosingFlightNonObserved, "expire(_:) must reset isClosingFlightFlag to false")
    }
}
