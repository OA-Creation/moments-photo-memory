import AppKit
import CoreGraphics
import MomentsCore
import SwiftUI
import XCTest
@testable import Moments

@MainActor
final class ViewerBackdropTests: XCTestCase {
    func testProportionalCardPaddingUsesThreePercentOfShortSideClampedTo12To40() {
        XCTAssertEqual(MacHeroLayout.viewerCardPadding(for: CGSize.zero), 12)
        XCTAssertEqual(MacHeroLayout.viewerCardPadding(for: CGRect.zero), 12)
        XCTAssertEqual(MacHeroLayout.viewerCardPadding(for: CGSize(width: 400, height: 300)), 12)
        XCTAssertEqual(MacHeroLayout.viewerCardPadding(for: CGSize(width: 900, height: 600)), 18)
        XCTAssertEqual(MacHeroLayout.viewerCardPadding(for: CGSize(width: 1200, height: 800)), 24)
        XCTAssertEqual(MacHeroLayout.viewerCardPadding(for: CGSize(width: 1440, height: 900)), 27)
        XCTAssertEqual(MacHeroLayout.viewerCardPadding(for: CGSize(width: 2560, height: 1440)), 40)
        // Portrait window uses the shorter width side (700 * 0.03 = 21).
        XCTAssertEqual(MacHeroLayout.viewerCardPadding(for: CGSize(width: 700, height: 1200)), 21)
    }

    func testBackdropStyleConfiguresLightAndDarkHUDMaterialsCorrectly() {
        let light = ViewerBackdropStyle.resolved(for: .light)
        XCTAssertEqual(light.appearanceName, .aqua)
        XCTAssertEqual(light.material, .hudWindow)
        XCTAssertEqual(light.blendingMode, .withinWindow)
        XCTAssertEqual(light.state, .active)
        XCTAssertEqual(light.cardCornerRadius, PaperRadius.panel)
        XCTAssertGreaterThanOrEqual(light.cardCornerRadius, 12)
        XCTAssertLessThanOrEqual(light.cardCornerRadius, 14)
        XCTAssertEqual(light.cardBorderOpacity, 0.10, accuracy: 0.001)
        XCTAssertEqual(light.cardShadowOpacity, 0.20, accuracy: 0.001)

        let dark = ViewerBackdropStyle.resolved(for: .dark)
        XCTAssertEqual(dark.appearanceName, .darkAqua)
        XCTAssertEqual(dark.material, .hudWindow)
        XCTAssertEqual(dark.blendingMode, .withinWindow)
        XCTAssertEqual(dark.state, .active)
        XCTAssertEqual(dark.cardCornerRadius, PaperRadius.panel)
        XCTAssertEqual(dark.cardBorderOpacity, 0.10, accuracy: 0.001)
        XCTAssertEqual(dark.cardShadowOpacity, 0.48, accuracy: 0.001)
        XCTAssertGreaterThan(dark.cardShadowOpacity, light.cardShadowOpacity)
        XCTAssertGreaterThan(dark.tintShadowOpacity, light.tintShadowOpacity)
    }

    func testVisualEffectWrapperPinsAppearanceAndPassesThroughClicks() {
        let view = PassThroughVisualEffectView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let light = ViewerBackdropStyle.resolved(for: .light)
        let dark = ViewerBackdropStyle.resolved(for: .dark)

        ViewerBackdropVisualEffectView(style: light).apply(light, to: view)
        XCTAssertEqual(view.material, .hudWindow)
        XCTAssertEqual(view.blendingMode, .withinWindow)
        XCTAssertEqual(view.state, .active)
        XCTAssertEqual(view.appearance?.name, .aqua)
        XCTAssertNil(view.hitTest(NSPoint(x: 10, y: 10)))

        ViewerBackdropVisualEffectView(style: dark).apply(dark, to: view)
        XCTAssertEqual(view.appearance?.name, .darkAqua)
        XCTAssertEqual(view.material, .hudWindow)
        XCTAssertEqual(view.blendingMode, .withinWindow)
        XCTAssertEqual(view.state, .active)
    }

    func testCardShadowViewUpdatesCornerRadiusShadowPathAndAppearance() {
        let light = ViewerBackdropStyle.resolved(for: .light)
        let dark = ViewerBackdropStyle.resolved(for: .dark)
        let shadowView = ViewerCardShadowView(style: light)
        shadowView.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        shadowView.layoutSubtreeIfNeeded()

        XCTAssertNil(shadowView.hitTest(NSPoint(x: 50, y: 50)))
        XCTAssertEqual(shadowView.layer?.cornerRadius, PaperRadius.panel)
        XCTAssertEqual(shadowView.layer?.cornerCurve, .continuous)
        XCTAssertNotNil(shadowView.layer?.shadowPath)
        XCTAssertEqual(shadowView.layer?.shadowOpacity ?? 0, light.cardShadowOpacity, accuracy: 0.001)

        shadowView.apply(style: dark)
        XCTAssertEqual(shadowView.layer?.shadowOpacity ?? 0, dark.cardShadowOpacity, accuracy: 0.001)
        XCTAssertEqual(shadowView.layer?.shadowRadius ?? 0, dark.cardShadowRadius, accuracy: 0.001)
    }

    func testZoomBarCollapsesAtFitAndStaysVisibleWhileZoomed() {
        XCTAssertFalse(PhotoViewer.showsZoomBar(isVideo: false, hasImage: true, zoomState: .fit))
        XCTAssertTrue(PhotoViewer.showsZoomBar(isVideo: false, hasImage: true, zoomState: .zoomed))
        XCTAssertTrue(PhotoViewer.showsZoomBar(isVideo: false, hasImage: true, zoomState: .maximum))
        XCTAssertFalse(PhotoViewer.showsZoomBar(isVideo: true, hasImage: true, zoomState: .zoomed))
        XCTAssertFalse(PhotoViewer.showsZoomBar(isVideo: false, hasImage: false, zoomState: .zoomed))
    }

    func testZoomShortcutsWorkAcrossKeyboardLayoutsWhileZoomBarIsCollapsed() {
        XCTAssertEqual(PhotoViewer.zoomShortcutDirection(modifiers: .command, charactersIgnoringModifiers: "="), 1)
        XCTAssertEqual(PhotoViewer.zoomShortcutDirection(modifiers: .command, charactersIgnoringModifiers: "+"), 1)
        XCTAssertEqual(PhotoViewer.zoomShortcutDirection(modifiers: [.command, .shift], charactersIgnoringModifiers: "="), 1)
        XCTAssertEqual(PhotoViewer.zoomShortcutDirection(modifiers: [.command, .shift], charactersIgnoringModifiers: "+"), 1)
        XCTAssertEqual(PhotoViewer.zoomShortcutDirection(modifiers: .command, charactersIgnoringModifiers: "-"), -1)
        XCTAssertNil(PhotoViewer.zoomShortcutDirection(modifiers: [], charactersIgnoringModifiers: "="))
        XCTAssertNil(PhotoViewer.zoomShortcutDirection(modifiers: [], charactersIgnoringModifiers: "-"))
        XCTAssertNil(PhotoViewer.zoomShortcutDirection(modifiers: [.command, .option], charactersIgnoringModifiers: "="))
        XCTAssertNil(PhotoViewer.zoomShortcutDirection(modifiers: .command, charactersIgnoringModifiers: nil))
    }

    func testBackdropHostingViewMountsVisualEffectOnlyWhenTransparencyAllowed() {
        func visualEffectViews(in root: NSView) -> [NSVisualEffectView] {
            var found: [NSVisualEffectView] = []
            if let vev = root as? NSVisualEffectView { found.append(vev) }
            for child in root.subviews {
                found.append(contentsOf: visualEffectViews(in: child))
            }
            return found
        }

        let blurredHost = NSHostingView(
            rootView: ViewerBackdropView(colorSchemeOverride: .light, reduceTransparencyOverride: false)
        )
        blurredHost.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        blurredHost.layoutSubtreeIfNeeded()
        let blurredViews = visualEffectViews(in: blurredHost)
        XCTAssertEqual(blurredViews.count, 1, "Expected one NSVisualEffectView when Reduce Transparency is off")
        XCTAssertEqual(blurredViews.first?.material, .hudWindow)
        XCTAssertEqual(blurredViews.first?.blendingMode, .withinWindow)
        XCTAssertEqual(blurredViews.first?.state, .active)

        let opaqueHost = NSHostingView(
            rootView: ViewerBackdropView(colorSchemeOverride: .light, reduceTransparencyOverride: true)
        )
        opaqueHost.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        opaqueHost.layoutSubtreeIfNeeded()
        XCTAssertTrue(
            visualEffectViews(in: opaqueHost).isEmpty,
            "Reduce Transparency must not mount any NSVisualEffectView"
        )
    }

    func testVisualEffectVisibilityLifecycleDeactivatesAndHidesWhenClosed() {
        let view = PassThroughVisualEffectView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let light = ViewerBackdropStyle.resolved(for: .light)

        view.apply(style: light, isVisible: false)
        XCTAssertTrue(view.isHidden)
        XCTAssertEqual(view.state, .inactive)
        XCTAssertEqual(view.alphaValue, 0, accuracy: 0.001)

        view.apply(style: light, isVisible: true)
        XCTAssertFalse(view.isHidden)
        XCTAssertEqual(view.state, .active)
        XCTAssertEqual(view.alphaValue, 1, accuracy: 0.001)

        view.apply(style: light, isVisible: false)
        XCTAssertTrue(view.isHidden)
        XCTAssertEqual(view.state, .inactive)
        XCTAssertEqual(view.alphaValue, 0, accuracy: 0.001)
    }

    func testWindowHostedVisualEffectDefersBlurRevealUntilCardFadeInAndCancelsOnEarlyClose() async throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        let view = PassThroughVisualEffectView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        window.contentView?.addSubview(view)
        let light = ViewerBackdropStyle.resolved(for: .light)

        view.apply(style: light, isVisible: false)
        XCTAssertTrue(view.isHidden)
        XCTAssertEqual(view.state, .inactive)

        // Opening in a live window keeps CABackdropLayer hidden during MotionTiming.fadeIn
        // so it does not snap bright over a dark surface before the card fades in.
        view.apply(style: light, isVisible: true)
        XCTAssertTrue(view.isHidden)
        XCTAssertEqual(view.state, .inactive)

        // Closing before the reveal fires cancels it cleanly.
        view.apply(style: light, isVisible: false)
        try await Task.sleep(for: .seconds(MotionTiming.fadeIn + 0.08))
        XCTAssertTrue(view.isHidden)
        XCTAssertEqual(view.state, .inactive)

        // Re-opening and letting MotionTiming.fadeIn finish activates the HUD blur.
        view.apply(style: light, isVisible: true)
        XCTAssertTrue(view.isHidden)
        try await Task.sleep(for: .seconds(MotionTiming.fadeIn + 0.08))
        XCTAssertFalse(view.isHidden)
        XCTAssertEqual(view.state, .active)
        XCTAssertEqual(view.alphaValue, 1, accuracy: 0.001)
    }

    func testWindowHostedCardShadowDefersRevealCancelsOnDetachAndRevealsOnReattach() async throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        let light = ViewerBackdropStyle.resolved(for: .light)

        let shadow = ViewerCardShadowView(style: light)
        shadow.frame = NSRect(x: 0, y: 0, width: 300, height: 200)
        window.contentView?.addSubview(shadow)
        XCTAssertTrue(shadow.isHidden)
        XCTAssertEqual(shadow.alphaValue, 0, accuracy: 0.001)

        // Detaching before MotionTiming.fadeIn finishes cancels the pending reveal.
        shadow.removeFromSuperview()
        try await Task.sleep(for: .seconds(MotionTiming.fadeIn + 0.08))
        XCTAssertTrue(shadow.isHidden)
        XCTAssertEqual(shadow.alphaValue, 0, accuracy: 0.001)

        // Re-attaching must reschedule reveal rather than staying permanently hidden.
        window.contentView?.addSubview(shadow)
        XCTAssertTrue(shadow.isHidden)
        XCTAssertEqual(shadow.alphaValue, 0, accuracy: 0.001)
        try await Task.sleep(for: .seconds(MotionTiming.fadeIn + 0.08))
        XCTAssertFalse(shadow.isHidden)
        XCTAssertEqual(shadow.alphaValue, 1, accuracy: 0.001)
    }

    func testWindowHostedCardShadowCancelsPendingRevealOnCloseWhileAttachedAndReopensCleanly() async throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        let light = ViewerBackdropStyle.resolved(for: .light)

        let shadow = ViewerCardShadowView(style: light, isVisible: true)
        shadow.frame = NSRect(x: 0, y: 0, width: 300, height: 200)
        window.contentView?.addSubview(shadow)
        XCTAssertTrue(shadow.isHidden)
        XCTAssertEqual(shadow.alphaValue, 0, accuracy: 0.001)

        // Quick close while the view remains attached during Motion.fadeOut cancels
        // the reveal task immediately so the shadow/fill never pops in mid-dismissal.
        shadow.apply(style: light, isVisible: false)
        try await Task.sleep(for: .seconds(MotionTiming.fadeIn + 0.08))
        XCTAssertTrue(shadow.isHidden)
        XCTAssertEqual(shadow.alphaValue, 0, accuracy: 0.001)

        // Reopening while still attached schedules a fresh reveal timer.
        shadow.apply(style: light, isVisible: true)
        XCTAssertTrue(shadow.isHidden)
        try await Task.sleep(for: .seconds(MotionTiming.fadeIn + 0.08))
        XCTAssertFalse(shadow.isHidden)
        XCTAssertEqual(shadow.alphaValue, 1, accuracy: 0.001)

        // Closing after reveal hides the shadow/fill immediately.
        shadow.apply(style: light, isVisible: false)
        XCTAssertTrue(shadow.isHidden)
        XCTAssertEqual(shadow.alphaValue, 0, accuracy: 0.001)
    }
}
