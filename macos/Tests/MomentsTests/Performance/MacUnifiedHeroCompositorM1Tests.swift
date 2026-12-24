import AppKit
import CoreGraphics
import Foundation
import MomentsCore
import QuartzCore
import SwiftData
import SwiftUI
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
        // The test runner can inject -moments.viewer.showsFilmstrip YES or NO
        // at launch. Read the effective flag without persisting it.
        let showsFilmstrip = UserDefaults.standard.bool(forKey: ViewerFilmstripStorage.key)
        flight.open(photoID, reduceMotion: false)

        let shot = try XCTUnwrap(flight.shot, "400x320 chapter print must hit ViewerFlight's default bestCachedImage lookup")
        XCTAssertNil(shot.to, "Authoritative shot.to stays nil until PhotoViewer reports photoMoved")
        let predicted = try XCTUnwrap(shot.predictedTo, "Frame-0 predictedTo must be computed deterministically")
        XCTAssertEqual(shot.effectiveTarget, predicted)
        XCTAssertTrue(TransitionFreezeGate.shared.isInFlight, "Opening ViewerFlight must activate TransitionFreezeGate")

        typealias Geometry = (width: CGFloat, height: CGFloat, midX: CGFloat, midY: CGFloat)
        let hidden: Geometry = (748, 598.4, 430, 423)
        let visible: Geometry = (731.25, 585, 430, 394.5)
        func assertGeometry(_ rect: CGRect, _ expected: Geometry, line: UInt = #line) {
            XCTAssertEqual(rect.width, expected.width, accuracy: 0.5, line: line)
            XCTAssertEqual(rect.height, expected.height, accuracy: 0.5, line: line)
            XCTAssertEqual(rect.midX, expected.midX, accuracy: 0.5, line: line)
            XCTAssertEqual(rect.midY, expected.midY, accuracy: 0.5, line: line)
        }

        let noFilmstrip = try XCTUnwrap(ViewerFlight.predictedPhotoRect(
            for: chapterPrintImage, in: windowBounds, showsThumbnails: false
        ))
        let filmstrip = try XCTUnwrap(ViewerFlight.predictedPhotoRect(
            for: chapterPrintImage, in: windowBounds, showsThumbnails: true
        ))
        assertGeometry(noFilmstrip, hidden)
        assertGeometry(filmstrip, visible)
        assertGeometry(predicted, showsFilmstrip ? visible : hidden)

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
        flight.record(card: CGRect(x: 224, y: 254, width: 880, height: 181), of: "trip-m1")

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

    func testMacHeroCompositorViewMountsRetargetsAndUsesMotionTempo() throws {
        let fromRect = CGRect.zero
        let toRect = CGRect(x: 0, y: 0, width: 100, height: 100)
        let openAnim = MacHeroCompositorView.springRect(keyPath: "bounds", from: fromRect, to: toRect, step: .open)
        let closeAnim = MacHeroCompositorView.springRect(keyPath: "bounds", from: fromRect, to: toRect, step: .close)
        XCTAssertEqual(openAnim.perceptualDuration, MotionStep.open.tempo(on: .mac)!.duration, accuracy: 1e-6)
        XCTAssertEqual(closeAnim.perceptualDuration, MotionStep.close.tempo(on: .mac)!.duration, accuracy: 1e-6)
        XCTAssertGreaterThan(openAnim.perceptualDuration, closeAnim.perceptualDuration, "Mac open spring (0.24s) must be slower than close spring (0.21s)")
        XCTAssertLessThan(openAnim.stiffness, closeAnim.stiffness, "Mac open spring must be softer than close spring")

        let openFromValue = try XCTUnwrap(openAnim.fromValue as? NSValue, "springRect must box CGRect as NSValue, never _SwiftValue")
        let openToValue = try XCTUnwrap(openAnim.toValue as? NSValue, "springRect must box CGRect as NSValue, never _SwiftValue")
        XCTAssertEqual(openFromValue.rectValue, fromRect)
        XCTAssertEqual(openToValue.rectValue, toRect)

        let posAnim = MacHeroCompositorView.springPoint(keyPath: "position", from: CGPoint(x: 10, y: 20), to: CGPoint(x: 300, y: 400), step: .open)
        let posFromValue = try XCTUnwrap(posAnim.fromValue as? NSValue, "springPoint must box CGPoint as NSValue, never _SwiftValue")
        let posToValue = try XCTUnwrap(posAnim.toValue as? NSValue, "springPoint must box CGPoint as NSValue, never _SwiftValue")
        XCTAssertEqual(posFromValue.pointValue, CGPoint(x: 10, y: 20))
        XCTAssertEqual(posToValue.pointValue, CGPoint(x: 300, y: 400))

        let scalarAnim = MacHeroCompositorView.springFloat(keyPath: "opacity", from: 1, to: 0, step: .quick)
        let scalarFrom = try XCTUnwrap(scalarAnim.fromValue as? NSNumber, "springFloat must box scalar as NSNumber")
        let scalarTo = try XCTUnwrap(scalarAnim.toValue as? NSNumber, "springFloat must box scalar as NSNumber")
        XCTAssertEqual(scalarFrom.doubleValue, 1, accuracy: 1e-6)
        XCTAssertEqual(scalarTo.doubleValue, 0, accuracy: 1e-6)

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

    // MARK: - Asymmetric pixel parity (FocusedFill vs CALayer contentsRect, rotation, shadow)

    private func makeThreeBandImage(width: Int = 200, height: Int = 400) -> NSImage {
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
        // CGContext Y=0 is bottom: bottom 25% blue, middle 50% green, top 25% red.
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height / 4))
        ctx.setFillColor(CGColor(red: 0, green: 1, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: height / 4, width: width, height: height / 2))
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: (height * 3) / 4, width: width, height: height / 4))
        let cg = ctx.makeImage()!
        return NSImage(cgImage: cg, size: NSSize(width: width, height: height))
    }

    private func captureBitmap(of view: NSView) throws -> NSBitmapImageRep {
        view.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    private func sampleRGB(_ rep: NSBitmapImageRep, normX: CGFloat, normY: CGFloat) throws -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        let px = min(rep.pixelsWide - 1, max(0, Int(CGFloat(rep.pixelsWide) * normX)))
        let py = min(rep.pixelsHigh - 1, max(0, Int(CGFloat(rep.pixelsHigh) * normY)))
        let color = try XCTUnwrap(rep.colorAt(x: px, y: py)?.usingColorSpace(.deviceRGB))
        return (color.redComponent, color.greenComponent, color.blueComponent)
    }

    func testAsymmetricBandPixelsRotationAndShadowMatchFocusedFill() throws {
        let bandImage = makeThreeBandImage(width: 200, height: 400)
        let boxSize = CGSize(width: 200, height: 100)
        let win = NSWindow(
            contentRect: NSRect(x: -5000, y: -5000, width: boxSize.width, height: boxSize.height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.alphaValue = 0

        for (label, focus, expectRed) in [
            ("top-focus", CoverFocus(x: 0.5, y: 0.15), true),
            ("bottom-focus", CoverFocus(x: 0.5, y: 0.85), false),
        ] {
            let swiftUIHost = NSHostingView(
                rootView: FocusedFill(image: bandImage, focus: focus)
                    .frame(width: boxSize.width, height: boxSize.height)
            )
            swiftUIHost.frame = NSRect(origin: .zero, size: boxSize)
            win.contentView = swiftUIHost
            win.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let suiRGB = try sampleRGB(captureBitmap(of: swiftUIHost), normX: 0.5, normY: 0.5)

            let caView = MacHeroCompositorView(frame: NSRect(origin: .zero, size: boxSize))
            caView.apply(
                spec: MacHeroCardSpec(
                    id: "pixel-\(label)",
                    image: bandImage,
                    solidFill: nil,
                    fromRect: CGRect(origin: .zero, size: boxSize),
                    fromRotation: 0,
                    fromBorder: 0,
                    fromCornerRadius: 0,
                    fromFocus: focus,
                    toRect: nil,
                    toRotation: 0,
                    toBorder: 0,
                    toCornerRadius: 0,
                    toFocus: focus,
                    step: .open,
                    showsShadow: false,
                    shadowOpacity: 0,
                    shadowRadius: 0,
                    shadowOffset: .zero,
                    backs: [],
                    backsStepAsideOnStart: false,
                    backsReturnDelay: 0,
                    fadeOutOnArrival: false,
                    isFadingOut: false
                )
            )
            win.contentView = caView
            win.layoutIfNeeded()
            let caRGB = try sampleRGB(captureBitmap(of: caView), normX: 0.5, normY: 0.5)

            if expectRed {
                XCTAssertGreaterThan(suiRGB.r, 0.7, "\(label) SwiftUI FocusedFill must render top red band")
                XCTAssertGreaterThan(caRGB.r, 0.7, "\(label) CALayer contentsRect must render top red band")
                XCTAssertLessThan(caRGB.b, 0.3, "\(label) CALayer must not vertically flip contentsRect")
            } else {
                XCTAssertGreaterThan(suiRGB.b, 0.7, "\(label) SwiftUI FocusedFill must render bottom blue band")
                XCTAssertGreaterThan(caRGB.b, 0.7, "\(label) CALayer contentsRect must render bottom blue band")
                XCTAssertLessThan(caRGB.r, 0.3, "\(label) CALayer must not vertically flip contentsRect")
            }
            XCTAssertEqual(caRGB.r, suiRGB.r, accuracy: 0.12, "\(label) red channel parity")
            XCTAssertEqual(caRGB.g, suiRGB.g, accuracy: 0.12, "\(label) green channel parity")
            XCTAssertEqual(caRGB.b, suiRGB.b, accuracy: 0.12, "\(label) blue channel parity")
        }

        // Verify downward shadow direction (+height in MacHeroCardSpec casts shadow BELOW card).
        let shadowWin = NSWindow(
            contentRect: NSRect(x: -5000, y: -5000, width: 120, height: 120),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        shadowWin.alphaValue = 0
        let shadowView = MacHeroCompositorView(frame: NSRect(x: 0, y: 0, width: 120, height: 120))
        shadowView.layer?.backgroundColor = NSColor.white.cgColor
        shadowView.apply(
            spec: MacHeroCardSpec(
                id: "shadow-check",
                image: makeTestImage(width: 40, height: 40),
                solidFill: nil,
                fromRect: CGRect(x: 40, y: 40, width: 40, height: 40),
                fromRotation: 0,
                fromBorder: 0,
                fromCornerRadius: 0,
                fromFocus: CoverFocus(x: 0.5, y: 0.5),
                toRect: nil,
                toRotation: 0,
                toBorder: 0,
                toCornerRadius: 0,
                toFocus: CoverFocus(x: 0.5, y: 0.5),
                step: .open,
                showsShadow: true,
                shadowOpacity: 0.9,
                shadowRadius: 2,
                shadowOffset: CGSize(width: 0, height: 8),
                backs: [],
                backsStepAsideOnStart: false,
                backsReturnDelay: 0,
                fadeOutOnArrival: false,
                isFadingOut: false
            )
        )
        shadowWin.contentView = shadowView
        shadowWin.layoutIfNeeded()
        let shadowRep = try captureBitmap(of: shadowView)
        let above = try sampleRGB(shadowRep, normX: 0.5, normY: 0.28)
        let below = try sampleRGB(shadowRep, normX: 0.5, normY: 0.72)
        XCTAssertGreaterThan(above.r, 0.9, "Shadow must not cast above card")
        XCTAssertLessThan(below.r, 0.7, "Positive SwiftUI shadowOffset.height must cast shadow below card")
    }

    // MARK: - Real NavigationSplitView + NSWindow Coordinate-Space Verification (M1b)

    private final class SplitLayoutProbeState {
        var coverGlobalRect: CGRect = .zero
        var printsGlobalRect: CGRect = .zero
        var cellGlobalRect: CGRect = .zero
        var mapCardGlobalRect: CGRect = .zero
        var mapFullGlobalRect: CGRect = .zero
    }

    private struct SplitHeroHarnessView: View {
        @State var visibility: NavigationSplitViewVisibility
        let sidebarWidth: CGFloat
        let chapterFlight: ChapterFlight
        let viewerFlight: ViewerFlight
        let mapZoom: MapZoom
        let probe: SplitLayoutProbeState

        var body: some View {
            NavigationSplitView(columnVisibility: $visibility) {
                Color(nsColor: .windowBackgroundColor)
                    .navigationSplitViewColumnWidth(min: sidebarWidth, ideal: sidebarWidth, max: sidebarWidth)
            } detail: {
                ZStack(alignment: .topLeading) {
                    Color.clear
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                            probe.mapFullGlobalRect = $0
                        }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            Color.blue
                                .frame(maxWidth: .infinity)
                                .frame(height: chapterFlight.coverHeight)
                                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                                    probe.coverGlobalRect = $0
                                }
                            HStack(spacing: 24) {
                                Color.green
                                    .frame(width: 210, height: 149)
                                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                                        probe.printsGlobalRect = $0
                                    }
                                Color.orange
                                    .frame(width: 140, height: 110)
                                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                                        probe.cellGlobalRect = $0
                                    }
                                Color.purple
                                    .frame(width: 200, height: 140)
                                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                                        probe.mapCardGlobalRect = $0
                                    }
                            }
                            .padding(.top, 36)
                            .padding(.leading, 36)
                            // Ensure ScrollView overflows like a real chapter page so
                            // legacy scrollbar systems show the vertical scroller.
                            Color.clear.frame(height: 1200)
                        }
                    }
                    .ignoresSafeArea(.container, edges: .top)
                }
                .overlay { ChapterFlightLayer() }
                .overlay { MapZoomLayer() }
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Action") {}
                    }
                }
            }
            .overlay { ViewerFlightLayer() }
            .environment(chapterFlight)
            .environment(viewerFlight)
            .environment(mapZoom)
        }
    }

    private func findCompositorViews(in view: NSView) -> [MacHeroCompositorView] {
        var result: [MacHeroCompositorView] = []
        if let comp = view as? MacHeroCompositorView {
            result.append(comp)
        }
        for subview in view.subviews {
            result.append(contentsOf: findCompositorViews(in: subview))
        }
        return result
    }

    private func assertRectClose(
        _ actual: CGRect,
        _ expected: CGRect,
        accuracy: CGFloat = 0.5,
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(actual.minX, expected.minX, accuracy: accuracy, "\(message) (minX)", file: file, line: line)
        XCTAssertEqual(actual.minY, expected.minY, accuracy: accuracy, "\(message) (minY)", file: file, line: line)
        XCTAssertEqual(actual.width, expected.width, accuracy: accuracy, "\(message) (width)", file: file, line: line)
        XCTAssertEqual(actual.height, expected.height, accuracy: accuracy, "\(message) (height)", file: file, line: line)
    }

    func testNavigationSplitViewHeroCompositorZeroOffsetSidebarExpandedAndCollapsed() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let photoID = "m1b-split-hero-\(UUID().uuidString)"
        let item = MediaItem(id: photoID, kind: .photo, width: 800, height: 600)
        context.insert(item)
        try context.save()

        let brightRed = makeThreeBandImage(width: 400, height: 320)
        ThumbnailCache.shared.registerHotTexture(id: photoID, image: brightRed, pixelWidth: 400, pixelHeight: 320)

        let sidebarWidth: CGFloat = 220
        let windowSize = NSSize(width: 1000, height: 700)

        for (modeLabel, visibility, expectedSidebarX) in [
            ("sidebar-expanded", NavigationSplitViewVisibility.all, sidebarWidth),
            ("sidebar-collapsed", NavigationSplitViewVisibility.detailOnly, CGFloat(0)),
        ] {
            let chapterFlight = ChapterFlight()
            let viewerFlight = ViewerFlight()
            let mapZoom = MapZoom()
            let probe = SplitLayoutProbeState()

            let win = NSWindow(
                contentRect: NSRect(x: -5000, y: -5000, width: windowSize.width, height: windowSize.height),
                styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            win.alphaValue = 0
            win.titlebarAppearsTransparent = true
            win.toolbar = NSToolbar(identifier: "m1b-\(modeLabel)")

            let host = NSHostingView(
                rootView: SplitHeroHarnessView(
                    visibility: visibility,
                    sidebarWidth: sidebarWidth,
                    chapterFlight: chapterFlight,
                    viewerFlight: viewerFlight,
                    mapZoom: mapZoom,
                    probe: probe
                )
            )
            host.frame = NSRect(origin: .zero, size: windowSize)
            win.contentView = host
            win.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))

            let contentView = try XCTUnwrap(win.contentView)

            // 1. Verify ChapterFlightLayer page bounds, titleBarHeight & predictedCoverFrame match Cover to <0.5 pt.
            XCTAssertEqual(chapterFlight.bounds.minX, expectedSidebarX, accuracy: 0.5, "\(modeLabel) ChapterFlight bounds.minX")
            XCTAssertEqual(chapterFlight.bounds.minY, 0, accuracy: 0.5, "\(modeLabel) ChapterFlight bounds.minY must reach top under title bar")
            XCTAssertGreaterThan(chapterFlight.titleBarHeight, 20, "\(modeLabel) titleBarHeight must reflect toolbar height")
            let predictedCover = try XCTUnwrap(chapterFlight.predictedCoverFrame)
            assertRectClose(predictedCover, probe.coverGlobalRect, "\(modeLabel) predictedCoverFrame vs actual ChapterCover")

            // 2. ChapterFlight OPEN: verify takeoff origin & landing rect via live NSView.convert(_:to: nil).
            let scale: CGFloat = 0.8
            chapterFlight.record(prints: probe.printsGlobalRect, of: "trip-m1b", covers: [item], lifted: false, scale: scale)
            chapterFlight.record(card: probe.printsGlobalRect.insetBy(dx: -8, dy: -8), of: "trip-m1b")
            chapterFlight.record(cover: probe.coverGlobalRect, of: "trip-m1b", item: item)

            let frontPlacement = try XCTUnwrap(ChapterFlight.placements(count: 1, lifted: false, scale: scale).last)
            let expectedPrintFrontRect = frontPlacement.rect.offsetBy(
                dx: probe.printsGlobalRect.minX,
                dy: probe.printsGlobalRect.minY
            )

            // Capture baseline split view bitmap before flight.
            _ = try captureBitmap(of: contentView)

            XCTAssertTrue(chapterFlight.beginOpen("trip-m1b", reduceMotion: false))
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            win.layoutIfNeeded()

            let chapterCompositors = findCompositorViews(in: contentView)
            XCTAssertEqual(chapterCompositors.count, 1, "\(modeLabel) ChapterFlight must mount 1 MacHeroCompositorView")
            let chapterComp = try XCTUnwrap(chapterCompositors.first)

            // The photo waits on its card until the page moves, then goes with it.
            let waiting = try XCTUnwrap(chapterComp.currentHeroWindowRectTopDown(usePresentation: false))
            assertRectClose(waiting, expectedPrintFrontRect, "\(modeLabel) Chapter photo before the page moves")
            chapterFlight.advance("trip-m1b", to: 0.5)
            let halfway = try XCTUnwrap(chapterComp.currentHeroWindowRectTopDown(usePresentation: false))
            let expectedHalfway = try XCTUnwrap(chapterFlight.path(of: "trip-m1b")).photo(at: 0.5)
            assertRectClose(halfway, expectedHalfway, "\(modeLabel) Chapter photo with the page halfway")
            chapterFlight.advance("trip-m1b", to: 1)

            // Verify MacHeroCompositorView's own AppKit window rect equals ChapterFlight.bounds (0 sidebar/titlebar shift).
            let compAppKitWin = chapterComp.convert(chapterComp.bounds, to: nil)
            let compTopDownWin = CGRect(
                x: compAppKitWin.minX,
                y: contentView.bounds.height - compAppKitWin.maxY,
                width: compAppKitWin.width,
                height: compAppKitWin.height
            )
            assertRectClose(compTopDownWin, chapterFlight.bounds, "\(modeLabel) Chapter MacHeroCompositorView AppKit window rect")

            // Verify takeoff local->window mapping matches TripPrints front print to <0.5 pt.
            let openShot = try XCTUnwrap(chapterFlight.shot)
            assertRectClose(openShot.from, expectedPrintFrontRect, "\(modeLabel) Chapter open shot.from")
            let localTakeoff = openShot.from.offsetBy(dx: -chapterFlight.bounds.minX, dy: -chapterFlight.bounds.minY)
            let takeoffAppKitWin = chapterComp.convert(localTakeoff, to: nil)
            let takeoffTopDown = CGRect(
                x: takeoffAppKitWin.minX,
                y: contentView.bounds.height - takeoffAppKitWin.maxY,
                width: takeoffAppKitWin.width,
                height: takeoffAppKitWin.height
            )
            assertRectClose(takeoffTopDown, expectedPrintFrontRect, "\(modeLabel) Chapter open takeoff in window coords")

            // Verify landing model rect matches ChapterCover to <0.5 pt.
            let openLandedWin = try XCTUnwrap(chapterComp.currentHeroWindowRectTopDown(usePresentation: false))
            assertRectClose(openLandedWin, probe.coverGlobalRect, "\(modeLabel) Chapter open landing in window coords")

            // Capture active flight bitmap without crashing or shifting off-column.
            _ = try captureBitmap(of: contentView)
            chapterFlight.finished(openShot.id, how: "landed")
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))

            // 3. ChapterFlight CLOSE: verify takeoff matches ChapterCover and landing matches TripPrints front print.
            XCTAssertTrue(chapterFlight.beginClose("trip-m1b", reduceMotion: false))
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            win.layoutIfNeeded()

            let closeComp = try XCTUnwrap(findCompositorViews(in: contentView).first)
            let closeShot = try XCTUnwrap(chapterFlight.shot)
            assertRectClose(closeShot.from, probe.coverGlobalRect, "\(modeLabel) Chapter close shot.from")
            chapterFlight.advance("trip-m1b", to: 0)
            let closeLandedWin = try XCTUnwrap(closeComp.currentHeroWindowRectTopDown(usePresentation: false))
            assertRectClose(closeLandedWin, expectedPrintFrontRect, "\(modeLabel) Chapter close landing in window coords")
            _ = try captureBitmap(of: contentView)
            chapterFlight.finished(closeShot.id, how: "landed")
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))

            // 4. ViewerFlight OPEN: verify cell takeoff & predicted viewer target in window coords (<0.5 pt).
            viewerFlight.setCell(photoID, frame: probe.cellGlobalRect)
            viewerFlight.open(photoID, reduceMotion: false)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            win.layoutIfNeeded()

            let viewerShot = try XCTUnwrap(viewerFlight.shot)
            let viewerExpectedTarget = try XCTUnwrap(viewerShot.effectiveTarget)
            let viewerComp = try XCTUnwrap(findCompositorViews(in: contentView).first)
            let viewerTakeoffLocal = viewerShot.from.offsetBy(dx: -viewerFlight.bounds.minX, dy: -viewerFlight.bounds.minY)
            let viewerTakeoffAppKit = viewerComp.convert(viewerTakeoffLocal, to: nil)
            let viewerTakeoffTopDown = CGRect(
                x: viewerTakeoffAppKit.minX,
                y: contentView.bounds.height - viewerTakeoffAppKit.maxY,
                width: viewerTakeoffAppKit.width,
                height: viewerTakeoffAppKit.height
            )
            assertRectClose(viewerTakeoffTopDown, probe.cellGlobalRect, "\(modeLabel) Viewer open takeoff in window coords")
            let viewerLandedWin = try XCTUnwrap(viewerComp.currentHeroWindowRectTopDown(usePresentation: false))
            assertRectClose(viewerLandedWin, viewerExpectedTarget, "\(modeLabel) Viewer open landing in window coords")
            viewerFlight.land(viewerShot.id, closing: false)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))

            // 5. MapZoom OPEN: verify small map card takeoff & full detail column landing (<0.5 pt).
            var revealed = false
            mapZoom.open(from: probe.mapCardGlobalRect, reduceMotion: false) {
                revealed = true
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            win.layoutIfNeeded()

            let mapShot = try XCTUnwrap(mapZoom.shot)
            let mapComp = try XCTUnwrap(findCompositorViews(in: contentView).first)
            let mapTakeoffLocal = mapShot.from.offsetBy(dx: -probe.mapFullGlobalRect.minX, dy: -probe.mapFullGlobalRect.minY)
            let mapTakeoffAppKit = mapComp.convert(mapTakeoffLocal, to: nil)
            let mapTakeoffTopDown = CGRect(
                x: mapTakeoffAppKit.minX,
                y: contentView.bounds.height - mapTakeoffAppKit.maxY,
                width: mapTakeoffAppKit.width,
                height: mapTakeoffAppKit.height
            )
            assertRectClose(mapTakeoffTopDown, probe.mapCardGlobalRect, "\(modeLabel) MapZoom takeoff in window coords")
            let mapLandedWin = try XCTUnwrap(mapComp.currentHeroWindowRectTopDown(usePresentation: false))
            assertRectClose(mapLandedWin, probe.mapFullGlobalRect, "\(modeLabel) MapZoom landing in window coords")
            mapZoom.finished(mapShot.id)
            XCTAssertTrue(revealed)
        }
    }

    // MARK: - Multi-Frame Mid-Flight Core Animation Interpolation Verification (M1c)

    func testMacHeroCompositorMidFlightPresentationInterpolatesFrameAndContentsRect() throws {
        // Portrait image (600x800) so card (160x120, centered focus) and wide cover
        // (960x320, upper face focus y=0.22) have distinct normalized contentsRects.
        let img = makeThreeBandImage(width: 600, height: 800)
        let fromRect = CGRect(x: 80, y: 300, width: 160, height: 120)
        let toRect = CGRect(x: 0, y: 0, width: 960, height: 320)
        let fromBorder: CGFloat = 6
        let fromFocus = CoverFocus(x: 0.5, y: 0.5)
        let toFocus = CoverFocus(x: 0.5, y: 0.22)

        let fromPhotoSize = CGSize(width: fromRect.width - 2 * fromBorder, height: fromRect.height - 2 * fromBorder)
        let fromContentsRect = MacHeroLayout.contentsRect(
            imageSize: CGSize(width: 600, height: 800),
            boxSize: fromPhotoSize,
            focus: fromFocus
        )
        let toContentsRect = MacHeroLayout.contentsRect(
            imageSize: CGSize(width: 600, height: 800),
            boxSize: toRect.size,
            focus: toFocus
        )
        XCTAssertGreaterThan(abs(fromContentsRect.height - toContentsRect.height), 0.2)
        XCTAssertGreaterThan(abs(fromContentsRect.origin.y - toContentsRect.origin.y), 0.1)

        let back = MacHeroBackPrint(
            id: "back-midflight",
            image: img,
            rect: CGRect(x: 68, y: 292, width: 152, height: 114),
            rotation: -3,
            side: -1,
            stepAside: 20,
            extraTurn: 7,
            border: 6
        )
        let spec = MacHeroCardSpec(
            id: "m1c-midflight-open",
            image: img,
            solidFill: nil,
            fromRect: fromRect,
            fromRotation: -2,
            fromBorder: fromBorder,
            fromCornerRadius: 0,
            fromFocus: fromFocus,
            toRect: toRect,
            toRotation: 0,
            toBorder: 0,
            toCornerRadius: 0,
            toFocus: toFocus,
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

        var completed = false
        let view = MacHeroCompositorView(frame: NSRect(x: 0, y: 0, width: 960, height: 800))
        view.onComplete = { id, isClosing in
            if id == spec.id, !isClosing {
                completed = true
            }
        }

        // 1. Pre-window apply (mirrors SwiftUI makeNSView): must hold cleanly at fromRect
        //    and defer Core Animation ignition until viewDidMoveToWindow().
        view.apply(spec: spec)
        assertRectClose(view.currentHeroLocalFrame, fromRect, "Pre-window apply must hold hero at fromRect")

        // 2. Attach to offscreen non-activating NSWindow (never steals foreground focus).
        let win = NSWindow(
            contentRect: NSRect(x: -5000, y: -5000, width: 960, height: 800),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.alphaValue = 0
        win.contentView = view
        win.layoutIfNeeded()
        win.displayIfNeeded()
        CATransaction.flush()

        // 3. Pump main RunLoop across 3 sequential points of the 0.38s open spring
        //    (t ≈ 60ms, 140ms, 240ms) and sample live Core Animation presentation layers.
        let tStart = CACurrentMediaTime()
        func pumpUntil(_ elapsed: TimeInterval) -> (frame: CGRect, contentsRect: CGRect, hasPresentation: Bool) {
            let target = tStart + elapsed
            while CACurrentMediaTime() < target {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.008))
            }
            return (
                view.currentHeroPresentationBoundingFrame,
                view.currentHeroPhotoPresentationContentsRect,
                view.hasActiveHeroPresentationLayer
            )
        }

        let sample60 = pumpUntil(0.06)
        let sample140 = pumpUntil(0.14)
        let sample240 = pumpUntil(0.24)

        XCTAssertTrue(sample60.hasPresentation, "Hero must have active CA presentation layer at t ≈ 60ms")
        XCTAssertTrue(sample140.hasPresentation, "Hero must have active CA presentation layer at t ≈ 140ms")
        XCTAssertTrue(sample240.hasPresentation, "Hero must have active CA presentation layer at t ≈ 240ms")

        // Mid-flight (t ≈ 140ms) MUST be strictly interpolated between fromRect and toRect
        // (catches _SwiftValue snap-to-end and pre-window drop bugs!).
        XCTAssertGreaterThan(
            sample140.frame.width,
            fromRect.width + 40,
            "Mid-flight width at t ≈ 140ms (\(sample140.frame.width)) must be strictly > fromRect.width + 40"
        )
        XCTAssertLessThan(
            sample140.frame.width,
            toRect.width - 40,
            "Mid-flight width at t ≈ 140ms (\(sample140.frame.width)) must be strictly < toRect.width - 40"
        )
        XCTAssertLessThan(
            sample140.frame.minY,
            fromRect.minY - 20,
            "Mid-flight minY at t ≈ 140ms (\(sample140.frame.minY)) must be strictly < fromRect.minY - 20"
        )
        XCTAssertGreaterThan(
            sample140.frame.minY,
            toRect.minY + 10,
            "Mid-flight minY at t ≈ 140ms (\(sample140.frame.minY)) must be strictly > toRect.minY + 10"
        )

        // Presentation contentsRect at mid-flight must strictly interpolate between fromContentsRect and toContentsRect.
        let minContentH = min(fromContentsRect.height, toContentsRect.height)
        let maxContentH = max(fromContentsRect.height, toContentsRect.height)
        XCTAssertGreaterThan(
            sample140.contentsRect.height,
            minContentH + 0.02,
            "Mid-flight contentsRect.height (\(sample140.contentsRect.height)) must not snap to end crop (\(minContentH))"
        )
        XCTAssertLessThan(
            sample140.contentsRect.height,
            maxContentH - 0.02,
            "Mid-flight contentsRect.height (\(sample140.contentsRect.height)) must advance past start crop (\(maxContentH))"
        )
        let minContentY = min(fromContentsRect.origin.y, toContentsRect.origin.y)
        let maxContentY = max(fromContentsRect.origin.y, toContentsRect.origin.y)
        XCTAssertGreaterThan(
            sample140.contentsRect.origin.y,
            minContentY + 0.01,
            "Mid-flight contentsRect.origin.y (\(sample140.contentsRect.origin.y)) must interpolate smoothly"
        )
        XCTAssertLessThan(
            sample140.contentsRect.origin.y,
            maxContentY - 0.01,
            "Mid-flight contentsRect.origin.y (\(sample140.contentsRect.origin.y)) must interpolate smoothly"
        )

        // Monotonic progression across frames: 60ms -> 140ms -> 240ms.
        XCTAssertGreaterThan(sample140.frame.width, sample60.frame.width + 20, "Width must visibly grow from 60ms to 140ms")
        XCTAssertGreaterThan(sample240.frame.width, sample140.frame.width + 20, "Width must visibly grow from 140ms to 240ms")
        XCTAssertLessThan(sample140.frame.minY, sample60.frame.minY - 10, "minY must visibly rise from 60ms to 140ms")
        XCTAssertLessThan(sample240.frame.minY, sample140.frame.minY - 5, "minY must visibly rise from 140ms to 240ms")

        // Pump until completion fires after settling.
        let deadline = tStart + 1.5
        while !completed, CACurrentMediaTime() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(completed, "onComplete must fire once the open spring settles")
        assertRectClose(view.currentHeroLocalFrame, toRect, "Landed hero frame must match toRect")
    }

    /// Regression test for same-frame retargeting (e.g. `ChapterCover` reporting
    /// 693 -> 710 -> 693 on Frame 0 as scrollbars lay out before the first
    /// `CATransaction` commits and populates `presentation()`): must NEVER fall
    /// back to the mutated model layer (`targetRect`) and erase the takeoff flight.
    func testSameFrameRetargetBeforeFirstCommitStillInterpolatesFromOrigin() throws {
        let img = makeThreeBandImage(width: 600, height: 800)
        let fromRect = CGRect(x: 84, y: 469, width: 149, height: 118)
        let predictedTo = CGRect(x: 0, y: 0, width: 693, height: 261)
        let wideTo = CGRect(x: 0, y: 0, width: 710, height: 261)

        func makeSpec(to target: CGRect) -> MacHeroCardSpec {
            MacHeroCardSpec(
                id: "m1c-same-frame-retarget",
                image: img,
                solidFill: nil,
                fromRect: fromRect,
                fromRotation: -2,
                fromBorder: 6,
                fromCornerRadius: 0,
                fromFocus: CoverFocus(x: 0.5, y: 0.5),
                toRect: target,
                toRotation: 0,
                toBorder: 0,
                toCornerRadius: 0,
                toFocus: CoverFocus(x: 0.5, y: 0.25),
                step: .open,
                showsShadow: false,
                shadowOpacity: 0,
                shadowRadius: 0,
                shadowOffset: .zero,
                backs: [],
                backsStepAsideOnStart: false,
                backsReturnDelay: 0.08,
                fadeOutOnArrival: false,
                isFadingOut: false
            )
        }

        let view = MacHeroCompositorView(frame: NSRect(x: 0, y: 0, width: 710, height: 652))
        view.apply(spec: makeSpec(to: predictedTo))

        let win = NSWindow(
            contentRect: NSRect(x: -5000, y: -5000, width: 710, height: 652),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.alphaValue = 0
        win.contentView = view
        // Immediately retarget 693 -> 710 -> 693 BEFORE any RunLoop commit (presentation() == nil).
        view.apply(spec: makeSpec(to: wideTo))
        view.apply(spec: makeSpec(to: predictedTo))
        win.layoutIfNeeded()
        win.displayIfNeeded()
        CATransaction.flush()

        let tStart = CACurrentMediaTime()
        while CACurrentMediaTime() < tStart + 0.12 {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.008))
        }
        let midFrame = view.currentHeroPresentationBoundingFrame
        XCTAssertTrue(view.hasActiveHeroPresentationLayer, "Presentation layer must be live after same-frame retarget")
        XCTAssertGreaterThan(midFrame.width, fromRect.width + 40, "Must grow past origin after same-frame retarget")
        XCTAssertLessThan(midFrame.width, predictedTo.width - 40, "Same-frame retarget must NOT snap to destination width")
        XCTAssertLessThan(midFrame.minY, fromRect.minY - 20, "Must rise toward top cover after same-frame retarget")
        XCTAssertGreaterThan(midFrame.minY, predictedTo.minY + 10, "Same-frame retarget must NOT snap to top edge")
    }

    /// Regression test for 120 Hz retarget starvation (maple 2026-12-15 open
    /// stutter): rapid sub-16 ms retargets after the first frame has already
    /// committed must sample the live presentation layer and continue forward
    /// instead of snapping back to the initial `fromRect`.
    func testRapid120HzRetargetsAfterFirstFrameDoNotSnapBackToInitialStart() throws {
        let img = makeTestImage(width: 400, height: 300)
        let fromRect = CGRect(x: 120, y: 180, width: 128, height: 96)
        let baseTarget = CGRect(x: 42, y: 144, width: 476, height: 357)

        func makeSpec(to target: CGRect) -> MacHeroCardSpec {
            MacHeroCardSpec(
                id: "viewer-120hz-retarget",
                image: img,
                solidFill: nil,
                fromRect: fromRect,
                fromRotation: 0,
                fromBorder: 0,
                fromCornerRadius: 0,
                fromFocus: CoverFocus(x: 0.5, y: 0.5),
                toRect: target,
                toRotation: 0,
                toBorder: 0,
                toCornerRadius: 0,
                toFocus: CoverFocus(x: 0.5, y: 0.5),
                step: .open,
                showsShadow: false,
                shadowOpacity: 0,
                shadowRadius: 0,
                shadowOffset: .zero,
                backs: [],
                backsStepAsideOnStart: false,
                backsReturnDelay: 0,
                fadeOutOnArrival: false,
                isFadingOut: false
            )
        }

        let view = MacHeroCompositorView(frame: NSRect(x: 0, y: 0, width: 900, height: 652))
        view.apply(spec: makeSpec(to: baseTarget))

        let win = NSWindow(
            contentRect: NSRect(x: -5000, y: -5000, width: 900, height: 652),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.alphaValue = 0
        win.contentView = view
        win.layoutIfNeeded()
        win.displayIfNeeded()
        CATransaction.flush()

        // Let the opening spring advance 60 ms so the flying photo is well past fromRect.
        let tStart = CACurrentMediaTime()
        while CACurrentMediaTime() < tStart + 0.06 {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.004))
        }
        let widthBeforeRetargets = view.currentHeroPresentationBoundingFrame.width
        XCTAssertGreaterThan(widthBeforeRetargets, fromRect.width + 40)

        // Fire 6 rapid 8 ms retargets (120 Hz cadence) with slight target shifts.
        var minWidthDuringRetargets = widthBeforeRetargets
        for step in 1...6 {
            let shifted = baseTarget.offsetBy(dx: CGFloat(step) * 0.5, dy: CGFloat(step) * 0.5)
            view.apply(spec: makeSpec(to: shifted))
            CATransaction.flush()
            let tStep = CACurrentMediaTime()
            while CACurrentMediaTime() < tStep + 0.008 {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002))
            }
            minWidthDuringRetargets = min(minWidthDuringRetargets, view.currentHeroPresentationBoundingFrame.width)
        }

        XCTAssertGreaterThanOrEqual(
            minWidthDuringRetargets,
            widthBeforeRetargets - 4,
            "120 Hz retargets snapped flying width backwards (\(minWidthDuringRetargets) < \(widthBeforeRetargets))"
        )
        let widthAfter = view.currentHeroPresentationBoundingFrame.width
        XCTAssertGreaterThan(widthAfter, widthBeforeRetargets + 20, "Hero must continue growing during rapid retargets")
    }

    /// Regression test for `#16 chapter open` mid-flight snap-back: when a
    /// retarget arrives after the first frame (`>= 16 ms`) while Core Animation's
    /// `presentation()` is nil, `animateHero` must continue from the current
    /// model frame rather than falling back to `activeLegStart` (`fromRect`).
    func testMidFlightRetargetWithNilPresentationContinuesFromModelFrameInsteadOfSnappingBack() throws {
        let img = makeThreeBandImage(width: 600, height: 800)
        let fromRect = CGRect(x: 84, y: 469, width: 149, height: 118)
        let predictedTo = CGRect(x: 0, y: 0, width: 695, height: 261)
        let retargetedTo = CGRect(x: 0, y: 0, width: 710, height: 261)

        func makeSpec(to target: CGRect) -> MacHeroCardSpec {
            MacHeroCardSpec(
                id: "chapter-nil-presentation-retarget",
                image: img,
                solidFill: nil,
                fromRect: fromRect,
                fromRotation: -2,
                fromBorder: 6,
                fromCornerRadius: 0,
                fromFocus: CoverFocus(x: 0.5, y: 0.5),
                toRect: target,
                toRotation: 0,
                toBorder: 0,
                toCornerRadius: 0,
                toFocus: CoverFocus(x: 0.5, y: 0.5),
                step: .open,
                showsShadow: false,
                shadowOpacity: 0,
                shadowRadius: 0,
                shadowOffset: .zero,
                backs: [],
                backsStepAsideOnStart: false,
                backsReturnDelay: 0.08,
                fadeOutOnArrival: false,
                isFadingOut: false
            )
        }

        let view = MacHeroCompositorView(frame: NSRect(x: 0, y: 0, width: 710, height: 652))
        view.apply(spec: makeSpec(to: predictedTo))

        let win = NSWindow(
            contentRect: NSRect(x: -5000, y: -5000, width: 710, height: 652),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.alphaValue = 0
        win.contentView = view
        // Wait past the 16 ms same-frame window without flushing CA so `presentation()`
        // is still nil when the mid-flight retarget arrives.
        Thread.sleep(forTimeInterval: 0.025)
        XCTAssertFalse(view.hasActiveHeroPresentationLayer, "Precondition: presentation() must be nil before flush")

        view.apply(spec: makeSpec(to: retargetedTo))
        win.layoutIfNeeded()
        win.displayIfNeeded()
        CATransaction.flush()

        let widthAfterRetarget = view.currentHeroPresentationBoundingFrame.width
        XCTAssertGreaterThan(
            widthAfterRetarget,
            predictedTo.width - 10,
            "Mid-flight retarget with nil presentation() must continue from the model frame (\(predictedTo.width)), not snap back to fromRect (\(fromRect.width)); got \(widthAfterRetarget)"
        )

        // Every spring animation (including zero-delay takeoff springs) must clamp
        // backwards to `fromValue` so Frame 0 never renders the model-layer target.
        let immediateSpring = MacHeroCompositorView.springRect(
            keyPath: "bounds",
            from: fromRect,
            to: predictedTo,
            step: .open,
            delay: 0
        )
        XCTAssertEqual(immediateSpring.fillMode, .backwards)
    }

    /// Regression test for `#16 chapter open` under legacy vs. overlay scrollbars:
    /// a transient unscrolled cover width (`695 -> 710 -> 695`) while `ScrollView`
    /// mounts its legacy scroller must not mutate `ChapterFlight.shot.to` or start
    /// a second `animateHero` leg, while genuine layout changes still retarget.
    func testChapterFlightIgnoresTransientLegacyScrollerWidthBounceAcrossScrollbarModes() throws {
        let pageBounds = CGRect(x: 190, y: 0, width: 710, height: 652)
        let legacyPredicted = try XCTUnwrap(
            MacHeroLayout.predictedCoverFrame(
                pageBounds: pageBounds,
                coverHeight: 261,
                scrollerStyle: .legacy,
                legacyScrollerWidth: 15
            )
        )
        let transientUnscrolled = CGRect(x: 190, y: 0, width: 710, height: 261)
        let resizedCover = CGRect(x: 190, y: 0, width: 640, height: 261)
        let shiftedCover = CGRect(x: 190, y: 24, width: 710, height: 261)

        // Legacy scrollbars ("Show scroll bars: Always"): ignore the 695 -> 710 transient bounce.
        XCTAssertTrue(
            ChapterFlight.isTransientLegacyScrollerWidthMismatch(
                currentTarget: legacyPredicted,
                reported: transientUnscrolled,
                pageBounds: pageBounds,
                scrollerStyle: .legacy,
                legacyScrollerWidth: 15
            )
        )
        // Genuine width or origin changes under legacy scrollbars still retarget.
        XCTAssertFalse(
            ChapterFlight.isTransientLegacyScrollerWidthMismatch(
                currentTarget: legacyPredicted,
                reported: resizedCover,
                pageBounds: pageBounds,
                scrollerStyle: .legacy,
                legacyScrollerWidth: 15
            )
        )
        XCTAssertFalse(
            ChapterFlight.isTransientLegacyScrollerWidthMismatch(
                currentTarget: legacyPredicted,
                reported: shiftedCover,
                pageBounds: pageBounds,
                scrollerStyle: .legacy,
                legacyScrollerWidth: 15
            )
        )
        // Automatic / overlay scrollbars never ignore width differences.
        let overlayPredicted = try XCTUnwrap(
            MacHeroLayout.predictedCoverFrame(
                pageBounds: pageBounds,
                coverHeight: 261,
                scrollerStyle: .overlay,
                legacyScrollerWidth: 15
            )
        )
        XCTAssertEqual(overlayPredicted, transientUnscrolled)
        XCTAssertFalse(
            ChapterFlight.isTransientLegacyScrollerWidthMismatch(
                currentTarget: legacyPredicted,
                reported: transientUnscrolled,
                pageBounds: pageBounds,
                scrollerStyle: .overlay,
                legacyScrollerWidth: 15
            )
        )

        // End-to-end check on ChapterFlight.record(cover:of:item:) under the host's live scroller style.
        let flight = ChapterFlight()
        flight.record(page: pageBounds, titleBar: 52)
        let item = MediaItem(id: "chapter-scroller-item", kind: .photo, width: 1200, height: 900)
        flight.record(
            prints: CGRect(x: 240, y: 120, width: 180, height: 140),
            of: "trip-scroller",
            covers: [item],
            lifted: false,
            scale: 1
        )
        flight.record(card: CGRect(x: 220, y: 100, width: 640, height: 180), of: "trip-scroller")
        XCTAssertTrue(flight.beginOpen("trip-scroller", reduceMotion: false))
        let initialTarget = try XCTUnwrap(flight.shot?.to)
        let unscrolledReport = CGRect(
            x: pageBounds.minX,
            y: pageBounds.minY,
            width: pageBounds.width,
            height: initialTarget.height
        )
        flight.record(cover: unscrolledReport, of: "trip-scroller", item: item)
        XCTAssertEqual(
            flight.shot?.to,
            initialTarget,
            "Transient unscrolled cover report must keep ChapterFlight.shot.to locked on predictedCoverFrame"
        )
        // A genuine resize still retargets cleanly.
        let genuineResize = CGRect(
            x: pageBounds.minX,
            y: pageBounds.minY,
            width: pageBounds.width - 80,
            height: initialTarget.height
        )
        flight.record(cover: genuineResize, of: "trip-scroller", item: item)
        XCTAssertEqual(flight.shot?.to, genuineResize)
    }

    /// Regression test for short non-scrolling vs. tall scrolling chapters under
    /// legacy scrollbars (`Always`): a tall chapter's `710 -> 693` scroller pass
    /// cancels the settle timer with zero retarget, while a short chapter whose
    /// cover truly stays at `710` widens `shot.to` after `legacyScrollerSettleDelay`
    /// so it lands cleanly at full page width with zero 17 pt snap.
    func testChapterFlightAcceptsFullWidthForShortChapterAndSuppressesBounceForTallChapterUnderLegacyScrollbars() async throws {
        let pageBounds = CGRect(x: 190, y: 0, width: 710, height: 652)
        let legacyWidth: CGFloat = 17
        let legacyTarget = try XCTUnwrap(
            MacHeroLayout.predictedCoverFrame(
                pageBounds: pageBounds,
                coverHeight: 261,
                scrollerStyle: .legacy,
                legacyScrollerWidth: legacyWidth
            )
        )
        let fullWidthCover = CGRect(x: 190, y: 0, width: 710, height: 261)
        let item = MediaItem(id: "chapter-short-vs-tall", kind: .photo, width: 1200, height: 900)

        // 1. Short chapter (never scrolls): reports 710 and never reports 693.
        let shortFlight = ChapterFlight()
        shortFlight.record(page: pageBounds, titleBar: 52)
        shortFlight.record(
            prints: CGRect(x: 240, y: 120, width: 180, height: 140),
            of: "short-trip",
            covers: [item],
            lifted: false,
            scale: 1
        )
        shortFlight.record(card: CGRect(x: 220, y: 100, width: 640, height: 180), of: "short-trip")
        XCTAssertTrue(shortFlight.beginOpen("short-trip", reduceMotion: false))
        shortFlight.shot?.to = legacyTarget

        shortFlight.recordCover(
            fullWidthCover,
            of: "short-trip",
            item: item,
            scrollerStyle: .legacy,
            legacyScrollerWidth: legacyWidth
        )
        // Immediately held at predicted width so a tall chapter's bounce won't fire a 2nd leg.
        XCTAssertEqual(shortFlight.shot?.to, legacyTarget)

        // When no scroller report brings width back, the flight widens smoothly to 710.
        try await Task.sleep(for: ChapterFlight.legacyScrollerSettleDelay + .milliseconds(40))
        XCTAssertEqual(
            shortFlight.shot?.to,
            fullWidthCover,
            "Short non-scrolling chapter under legacy scrollbars must settle shot.to at full page width (710)"
        )

        // 2. Tall chapter (scrolls): reports 710 briefly, then 693 before settle delay.
        let tallFlight = ChapterFlight()
        tallFlight.record(page: pageBounds, titleBar: 52)
        tallFlight.record(
            prints: CGRect(x: 240, y: 120, width: 180, height: 140),
            of: "tall-trip",
            covers: [item],
            lifted: false,
            scale: 1
        )
        tallFlight.record(card: CGRect(x: 220, y: 100, width: 640, height: 180), of: "tall-trip")
        XCTAssertTrue(tallFlight.beginOpen("tall-trip", reduceMotion: false))
        tallFlight.shot?.to = legacyTarget

        tallFlight.recordCover(
            fullWidthCover,
            of: "tall-trip",
            item: item,
            scrollerStyle: .legacy,
            legacyScrollerWidth: legacyWidth
        )
        XCTAssertEqual(tallFlight.shot?.to, legacyTarget)

        tallFlight.recordCover(
            legacyTarget,
            of: "tall-trip",
            item: item,
            scrollerStyle: .legacy,
            legacyScrollerWidth: legacyWidth
        )
        try await Task.sleep(for: ChapterFlight.legacyScrollerSettleDelay + .milliseconds(40))
        XCTAssertEqual(
            tallFlight.shot?.to,
            legacyTarget,
            "Tall chapter under legacy scrollbars must stay locked at 693 with zero extra retarget"
        )
    }

    func testWorldOutlineBinaryParseAndPrewarm() {
        WorldOutline.prewarm()
        let outline = WorldOutline.shared
        XCTAssertFalse(outline.rings.isEmpty, "Bundled WorldOutline.bin must parse into landmass rings")
        for ring in outline.rings.prefix(16) {
            XCTAssertGreaterThanOrEqual(ring.points.count, 3)
            XCTAssertTrue(ring.minLatitude >= -90.1 && ring.maxLatitude <= 90.1)
            XCTAssertLessThanOrEqual(ring.minLatitude, ring.maxLatitude)
            XCTAssertLessThanOrEqual(ring.minLongitude, ring.maxLongitude)
        }
    }

    func testPhotoStackModelCachesStackPagingAndEmptyStacksFastPath() {
        let model = PhotoStackModel()
        let ids = (0..<2500).map { "photo-\($0)" }
        let first = model.cachedPaging(for: ids)
        let second = model.cachedPaging(for: ids)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.pages.count, ids.count)
        XCTAssertEqual(first.orderedItemIDs, ids)
        XCTAssertEqual(first.page(of: "photo-1234"), 1234)
        XCTAssertEqual(first.orderedIndex(of: "photo-1234"), 1234)
        XCTAssertEqual(first.neighbour(of: "photo-1234", offset: 1), "photo-1235")

        let reversed = Array(ids.reversed())
        let third = model.cachedPaging(for: reversed)
        XCTAssertEqual(third.page(of: "photo-2499"), 0)
        XCTAssertNotEqual(first, third)
    }
}
