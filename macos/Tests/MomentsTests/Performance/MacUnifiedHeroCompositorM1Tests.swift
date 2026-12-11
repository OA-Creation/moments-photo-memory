import AppKit
import CoreGraphics
import Foundation
import MomentsCore
import QuartzCore
import SwiftData
import XCTest
@testable import Moments

/// Headless unit tests for Item 106 Package M1:
/// - Scrollbar-aware `MacHeroLayout.predictedCoverFrame` (`.overlay` vs `.legacy`)
/// - `MacHeroLayout.contentsRect` crop continuity matching `CoverCrop.visibleNormalizedRect` & `FocusedFill`
/// - `MacHeroLayout.predictedViewerPhotoRect` Frame-0 deterministic target rect & `bestCachedImage` cross-bucket hit
/// - `ChapterFlight` Frame-0 `coverUnderTitleBar`, focus handoff, and `TransitionFreezeGate` lifecycle
/// - `ViewerFlight` & `MapZoom` `TransitionFreezeGate` lifecycle and exact completion semantics
/// - `MacHeroCompositorView` headless GPU `CALayer` spring mount, retarget, and teardown
@MainActor
final class MacUnifiedHeroCompositorM1Tests: XCTestCase {
    override func tearDown() async throws {
        TransitionFreezeGate.shared.endAll()
    }

    private func makeTestImage(width: Int, height: Int) -> NSImage {
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor(red: 0.72, green: 0.45, blue: 0.34, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let cg = ctx.makeImage()!
        return NSImage(cgImage: cg, size: NSSize(width: width, height: height))
    }

    // MARK: - Scrollbar-aware predictedCoverFrame

    func testPredictedCoverFrameMatchesOverlayAndLegacyScrollersToZeroPoints() throws {
        let bounds = CGRect(x: 200, y: 0, width: 960, height: 800)

        let overlay = try XCTUnwrap(
            MacHeroLayout.predictedCoverFrame(
                pageBounds: bounds,
                coverHeight: 320,
                scrollerStyle: .overlay,
                legacyScrollerWidth: 15
            )
        )
        XCTAssertEqual(overlay, CGRect(x: 200, y: 0, width: 960, height: 320))

        let legacy15 = try XCTUnwrap(
            MacHeroLayout.predictedCoverFrame(
                pageBounds: bounds,
                coverHeight: 320,
                scrollerStyle: .legacy,
                legacyScrollerWidth: 15
            )
        )
        XCTAssertEqual(legacy15, CGRect(x: 200, y: 0, width: 945, height: 320))

        let legacy17 = try XCTUnwrap(
            MacHeroLayout.predictedCoverFrame(
                pageBounds: bounds,
                coverHeight: 320,
                scrollerStyle: .legacy,
                legacyScrollerWidth: 17
            )
        )
        XCTAssertEqual(legacy17, CGRect(x: 200, y: 0, width: 943, height: 320))

        XCTAssertNil(MacHeroLayout.predictedCoverFrame(pageBounds: .zero, coverHeight: 320, scrollerStyle: .overlay))
        XCTAssertNil(MacHeroLayout.predictedCoverFrame(pageBounds: bounds, coverHeight: 0, scrollerStyle: .overlay))
    }

    // MARK: - GPU contentsRect crop continuity

    func testContentsRectMatchesCoverCropAndFocusedFillExactly() {
        let portrait = CGSize(width: 600, height: 800)
        let coverBox = CGSize(width: 900, height: 300)

        // Centered card focus (0.5, 0.5) inside 3:1 cover: visible strip is middle 25% of height.
        let centered = MacHeroLayout.contentsRect(imageSize: portrait, boxSize: coverBox, focus: CoverFocus(x: 0.5, y: 0.5))
        XCTAssertEqual(centered.origin.x, 0, accuracy: 1e-6)
        XCTAssertEqual(centered.origin.y, 0.375, accuracy: 1e-6)
        XCTAssertEqual(centered.width, 1, accuracy: 1e-6)
        XCTAssertEqual(centered.height, 0.25, accuracy: 1e-6)

        // Saliency / face focus near top (0.5, 0.22): matches CoverCrop.visibleNormalizedRect.
        let faceFocus = CoverFocus(x: 0.5, y: 0.22)
        let focused = MacHeroLayout.contentsRect(imageSize: portrait, boxSize: coverBox, focus: faceFocus)
        let expected = CoverCrop.visibleNormalizedRect(
            imageSize: CoverCrop.Size(width: 600, height: 800),
            boxSize: CoverCrop.Size(width: 900, height: 300),
            focus: faceFocus
        )
        XCTAssertEqual(focused.origin.x, expected.x, accuracy: 1e-6)
        XCTAssertEqual(focused.origin.y, expected.y, accuracy: 1e-6)
        XCTAssertEqual(focused.width, expected.width, accuracy: 1e-6)
        XCTAssertEqual(focused.height, expected.height, accuracy: 1e-6)
        XCTAssertLessThan(focused.origin.y, centered.origin.y, "Upper face focus must shift crop upward")

        // Exact aspect match (viewer aspect-fit): full [0,0,1,1] uncropped contentsRect.
        let exact = MacHeroLayout.contentsRect(
            imageSize: CGSize(width: 1200, height: 900),
            boxSize: CGSize(width: 800, height: 600),
            focus: CoverFocus(x: 0.5, y: 0.5)
        )
        XCTAssertEqual(exact.origin.x, 0, accuracy: 1e-6)
        XCTAssertEqual(exact.origin.y, 0, accuracy: 1e-6)
        XCTAssertEqual(exact.width, 1, accuracy: 1e-6)
        XCTAssertEqual(exact.height, 1, accuracy: 1e-6)
    }

    // MARK: - ViewerFlight Frame-0 predicted target & cross-bucket bestCachedImage hit

    func testViewerFlightFrameZeroPredictionAndCrossBucketRAMHitAndFreezeGate() throws {
        let photoID = "m1-viewer-chapter-print-\(UUID().uuidString)"
        let chapterPrintImage = makeTestImage(width: 400, height: 320)
        // Register at 400x320 (chapter print size — previously missed 560x420 / 280x280!).
        ThumbnailCache.shared.registerHotTexture(
            id: photoID,
            image: chapterPrintImage,
            pixelWidth: 400,
            pixelHeight: 320
        )

        let flight = ViewerFlight()
        let windowBounds = CGRect(x: 0, y: 0, width: 1200, height: 800)
        flight.bounds = windowBounds
        let cell = CGRect(x: 240, y: 180, width: 180, height: 144)
        flight.setCell(photoID, frame: cell)

        XCTAssertFalse(TransitionFreezeGate.shared.isInFlight)
        flight.open(photoID, reduceMotion: false)

        let shot = try XCTUnwrap(flight.shot, "400x320 chapter print must hit ViewerFlight's default bestCachedImage lookup")
        XCTAssertNil(shot.to, "Authoritative shot.to stays nil until PhotoViewer reports photoMoved")
        let predicted = try XCTUnwrap(shot.predictedTo, "Frame-0 predictedTo must be computed deterministically")
        XCTAssertEqual(shot.effectiveTarget, predicted)
        XCTAssertTrue(TransitionFreezeGate.shared.isInFlight, "Opening ViewerFlight must activate TransitionFreezeGate")

        // Verify exact PhotoViewer layout math:
        // areaX = 10, areaY = 56, areaW = 1200 - 20 - 340 = 840, areaH = 800 - 20 - 46 = 734
        // available = (776, 670); 400x320 (5:4) fits to width=776, height=620.8
        XCTAssertEqual(predicted.width, 776, accuracy: 0.5)
        XCTAssertEqual(predicted.height, 620.8, accuracy: 0.5)
        XCTAssertEqual(predicted.midX, 10 + 840 / 2, accuracy: 0.5)
        XCTAssertEqual(predicted.midY, 56 + 734 / 2, accuracy: 0.5)

        flight.land(shot.id, closing: false)
        XCTAssertNil(flight.shot)
        XCTAssertFalse(TransitionFreezeGate.shared.isInFlight, "Landing ViewerFlight must release TransitionFreezeGate")
    }

    // MARK: - ChapterFlight Frame-0 title bar, focus continuity & TransitionFreezeGate

    func testChapterFlightPreseedsTitleBarFocusAndGatesWaitersUntilLanded() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let photoID = "m1-chapter-cover-\(UUID().uuidString)"
        let item = MediaItem(id: photoID, kind: .photo, width: 600, height: 800)
        context.insert(item)
        try context.save()

        let coverImage = makeTestImage(width: 400, height: 320)
        ThumbnailCache.shared.registerHotTexture(id: photoID, image: coverImage, pixelWidth: 400, pixelHeight: 320)

        let expectedFocus = CoverFocus(x: 0.5, y: 0.22)
        ChapterCoverStore.recordFocus(expectedFocus, for: photoID)

        let flight = ChapterFlight()
        flight.record(page: CGRect(x: 200, y: 0, width: 960, height: 800), titleBar: 52)
        flight.record(prints: CGRect(x: 244, y: 270, width: 209.6, height: 148.8), of: "trip-m1", covers: [item], lifted: false, scale: 0.8)

        XCTAssertTrue(flight.beginOpen("trip-m1", reduceMotion: false))
        let shot = try XCTUnwrap(flight.shot)
        XCTAssertEqual(flight.coverUnderTitleBar, "trip-m1", "Title bar must flip transparent on Frame 0 before TripDetailView mounts")
        XCTAssertEqual(shot.fromFocus, CoverFocus(x: 0.5, y: 0.5))
        XCTAssertEqual(shot.toFocus, expectedFocus, "Flying GPU layer must target cached CoverFocus directly")
        XCTAssertTrue(TransitionFreezeGate.shared.isInFlight)

        var waiterResumed = false
        let waiter = Task { @MainActor in
            await TransitionFreezeGate.shared.waitUntilSettled()
            waiterResumed = true
        }
        await Task.yield()
        XCTAssertFalse(waiterResumed, "Deferred chapter tasks must wait while ChapterFlight is in flight")

        flight.finished(shot.id, how: "landed")
        await waiter.value
        XCTAssertTrue(waiterResumed)
        XCTAssertFalse(TransitionFreezeGate.shared.isInFlight)
        XCTAssertEqual(flight.coverUnderTitleBar, "trip-m1", "Landing cleanly keeps transparent title bar over cover")

        // Cancelling an interrupted open before record(cover:) must restore title bar cleanly.
        flight.coverGone("trip-m1")
        XCTAssertTrue(flight.beginOpen("trip-m1", reduceMotion: false))
        XCTAssertEqual(flight.coverUnderTitleBar, "trip-m1")
        flight.cancel()
        XCTAssertNil(flight.coverUnderTitleBar)
        XCTAssertFalse(TransitionFreezeGate.shared.isInFlight)
    }

    // MARK: - MapZoom exact GPU reveal & TransitionFreezeGate

    func testMapZoomRevealsOnceAndReleasesFreezeGateOnExactArrival() throws {
        let zoom = MapZoom()
        var revealCount = 0
        zoom.open(from: CGRect(x: 40, y: 40, width: 120, height: 80), reduceMotion: false) {
            revealCount += 1
        }
        let shot = try XCTUnwrap(zoom.shot)
        XCTAssertEqual(revealCount, 0)
        XCTAssertTrue(TransitionFreezeGate.shared.isInFlight)

        zoom.reveal(shot.id)
        XCTAssertEqual(revealCount, 1)
        XCTAssertFalse(TransitionFreezeGate.shared.isInFlight)

        // Calling finished() after reveal() clears shot without double-invoking show().
        zoom.finished(shot.id)
        XCTAssertNil(zoom.shot)
        XCTAssertEqual(revealCount, 1)
    }

    // MARK: - MacHeroCompositorView headless CALayer smoke & spring tempo check

    func testMacHeroCompositorViewMountsRetargetsAndUsesMotionTempo() {
        let openAnim = MacHeroCompositorView.spring(keyPath: "bounds", from: CGRect.zero, to: CGRect(x: 0, y: 0, width: 100, height: 100), step: .open)
        let closeAnim = MacHeroCompositorView.spring(keyPath: "bounds", from: CGRect.zero, to: CGRect(x: 0, y: 0, width: 100, height: 100), step: .close)
        XCTAssertGreaterThan(openAnim.duration, closeAnim.duration, "Mac open spring (0.38s) must settle slower than close spring (0.28s)")

        let view = MacHeroCompositorView(frame: NSRect(x: 0, y: 0, width: 960, height: 800))
        let img = makeTestImage(width: 400, height: 320)
        let back = MacHeroBackPrint(
            id: "back-1",
            image: img,
            rect: CGRect(x: 60, y: 220, width: 140, height: 110),
            rotation: -3,
            side: -1,
            stepAside: 20,
            extraTurn: 7,
            border: 6
        )
        let openSpec = MacHeroCardSpec(
            id: "smoke-1",
            image: img,
            solidFill: nil,
            fromRect: CGRect(x: 80, y: 240, width: 160, height: 120),
            fromRotation: -1,
            fromBorder: 6,
            fromCornerRadius: 0,
            fromFocus: CoverFocus(x: 0.5, y: 0.5),
            toRect: CGRect(x: 0, y: 0, width: 960, height: 320),
            toRotation: 0,
            toBorder: 0,
            toCornerRadius: 0,
            toFocus: CoverFocus(x: 0.5, y: 0.25),
            step: .open,
            showsShadow: false,
            shadowOpacity: 0,
            shadowRadius: 0,
            shadowOffset: .zero,
            backs: [back],
            backsStepAsideOnStart: false,
            backsReturnDelay: 0.08,
            fadeOutOnArrival: false,
            isFadingOut: false
        )
        view.apply(spec: openSpec)
        XCTAssertEqual(view.layer?.sublayers?.count, 2, "1 back print + 1 hero container sublayer")

        // Mid-flight retarget (e.g., scrollbar width change) updates cleanly without adding duplicate sublayers.
        let retargetedSpec = MacHeroCardSpec(
            id: "smoke-1",
            image: img,
            solidFill: nil,
            fromRect: openSpec.fromRect,
            fromRotation: openSpec.fromRotation,
            fromBorder: openSpec.fromBorder,
            fromCornerRadius: 0,
            fromFocus: openSpec.fromFocus,
            toRect: CGRect(x: 0, y: 0, width: 945, height: 320),
            toRotation: 0,
            toBorder: 0,
            toCornerRadius: 0,
            toFocus: openSpec.toFocus,
            step: .open,
            showsShadow: false,
            shadowOpacity: 0,
            shadowRadius: 0,
            shadowOffset: .zero,
            backs: [back],
            backsStepAsideOnStart: false,
            backsReturnDelay: 0.08,
            fadeOutOnArrival: false,
            isFadingOut: false
        )
        view.apply(spec: retargetedSpec)
        XCTAssertEqual(view.layer?.sublayers?.count, 2)

        view.reset()
        XCTAssertEqual(view.layer?.sublayers?.count ?? 0, 0)
    }
}
