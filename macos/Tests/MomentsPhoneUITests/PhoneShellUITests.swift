import XCTest

/// The app around the pages: the three tabs and the settings sheet, on the
/// synthetic three-chapter library.
final class PhoneShellUITests: PhoneUITestCase {
    func testTabsAndSettingsOpen() {
        launch()
        for tab in Self.tabs {
            XCTAssertTrue(openTab(tab), "the tab bar has no \(tab)")
        }
        XCTAssertTrue(openTab("tab.recent"))
        expect("settings.open", "the settings button is missing").tap()
        expect("settings", "settings did not open")
    }

    func testSignedOutOpensOnTheWelcomePage() {
        launch(scenario: "signedOut")
        expect("welcome.signIn", "a signed-out phone does not show the welcome page")
    }

    /// Verifies Item 111-P6 end-to-end on Apple's genuine native iOS 26 Liquid Glass `UITabBar`:
    /// scrolling down shrinks to the bottom-left orb, gentle mid-list upward scroll expands back
    /// to the centered 3-tab bar without returning to top, scrolling down again immediately
    /// re-minimizes on the first drag, and hard bottom rubber-band bounce never falsely expands.
    func testNativeTabBarExpandsMidListOnUpwardScrollAndReMinimizesOnDownwardScroll() {
        launch()
        XCTAssertTrue(openTab("tab.moments"), "the tab bar has no Moments tab")
        _ = expect("moments.photo", "Moments photo grid did not appear")
        settle(0.5)

        let tabBar: XCUIElement = app.tabBars.firstMatch
        XCTAssertTrue(tabBar.waitForExistence(timeout: 5), "genuine native TabView should render UITabBar")

        func assertExpanded(_ context: String) {
            let buttons: [XCUIElement] = tabBar.buttons.allElementsBoundByIndex
            XCTAssertEqual(
                buttons.count, 3,
                "\(context): expected expanded 3-tab native UITabBar, got \(buttons.map { "\($0.label)=\($0.frame)" })"
            )
        }

        func assertMinimizedToBottomLeftOrb(_ context: String) {
            let buttons: [XCUIElement] = tabBar.buttons.allElementsBoundByIndex
            XCTAssertEqual(
                buttons.count, 1,
                "\(context): expected minimized bottom-left orb UITabBar, got \(buttons.map { "\($0.label)=\($0.frame)" })"
            )
            if let orb = buttons.first {
                XCTAssertLessThan(orb.frame.width, 72, "\(context): minimized orb width should stay compact")
                XCTAssertLessThan(orb.frame.minX, 80, "\(context): minimized orb should sit at bottom-left")
            }
        }

        // 1. At top: genuine native 3-tab bar is expanded.
        assertExpanded("initial top of Moments")

        let window: XCUIElement = app.windows.firstMatch
        // 2. Scroll down into mid-list (~360pt) -> shrinks to bottom-left Liquid Glass orb.
        let down1Start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
        let down1End = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.28))
        down1Start.press(forDuration: 0.02, thenDragTo: down1End, withVelocity: .default, thenHoldForDuration: 0)
        settle(0.6)
        assertMinimizedToBottomLeftOrb("after scrolling down mid-list on Moments")

        // 3. Gentle mid-list upward scroll (~100pt, nowhere near top) -> plays Apple's native
        //    reverse Liquid Glass morph back to 3-tab bar while keeping Moments selected.
        let upStart = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        let upEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.50))
        upStart.press(forDuration: 0.02, thenDragTo: upEnd, withVelocity: .slow, thenHoldForDuration: 0)
        settle(0.6)
        assertExpanded("after mid-list upward scroll on Moments")
        XCTAssertTrue(tabBar.buttons["Moments"].isSelected, "expanding mid-list must preserve active Moments tab")

        // 4. Scroll down again mid-list -> immediately re-minimizes on the very first downward drag.
        let down2Start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
        let down2End = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.42))
        down2Start.press(forDuration: 0.02, thenDragTo: down2End, withVelocity: .default, thenHoldForDuration: 0)
        settle(0.6)
        assertMinimizedToBottomLeftOrb("after scrolling back down mid-list on Moments")

        // 5. Second mid-list upward scroll (~100pt, still far from top) expands cleanly again!
        let up2Start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        let up2End = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.50))
        up2Start.press(forDuration: 0.02, thenDragTo: up2End, withVelocity: .slow, thenHoldForDuration: 0)
        settle(0.6)
        assertExpanded("after second mid-list upward scroll on Moments")

        // 6. Verify Chapters tab (joining scenario) minimizes on mid-list downward scroll
        //    and expands on mid-list upward scroll without returning to top.
        launch(scenario: "joining")
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        _ = expect("chapters.joining", "joining banner did not appear on Chapters")
        settle(0.5)

        let chaptersTabBar: XCUIElement = app.tabBars.firstMatch
        let chaptersWindow: XCUIElement = app.windows.firstMatch
        let chDownStart = chaptersWindow.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
        let chDownEnd = chaptersWindow.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.44))
        chDownStart.press(forDuration: 0.02, thenDragTo: chDownEnd, withVelocity: .slow, thenHoldForDuration: 0)
        settle(0.6)
        XCTAssertEqual(chaptersTabBar.buttons.count, 1, "scrolling down mid-list on Chapters should minimize to orb")

        let chUpStart = chaptersWindow.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.38))
        let chUpEnd = chaptersWindow.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.50))
        chUpStart.press(forDuration: 0.02, thenDragTo: chUpEnd, withVelocity: .slow, thenHoldForDuration: 0)
        settle(0.6)
        XCTAssertEqual(chaptersTabBar.buttons.count, 3, "scrolling up mid-list on Chapters should expand native 3-tab bar")
        XCTAssertTrue(chaptersTabBar.buttons["Chapters"].isSelected, "expanding mid-list must preserve active Chapters tab")
    }

    /// Verifies Item 111-P7 end-to-end on Apple's genuine native iOS 26 Liquid Glass `UITabBar`:
    /// - Gesture A: scrolling down to start shrinking `UITabBar` and IMMEDIATELY reversing upward
    ///   mid-shrink (no settle gap, staying mid-list nowhere near top) expands back to the 3-tab bar
    ///   instead of getting stuck as the 1-button orb.
    /// - Gesture B: mid-shrink reversal followed by continuous upward scrolling & `up -> pause -> up`
    ///   recovers cleanly while preserving `Moments` selection, and hard bottom rubber-band overscroll
    ///   bounces never falsely expand the minimized orb.
    func testNativeTabBarMidShrinkReversalAndContinuousUpwardScrollRecovery() {
        launch()
        XCTAssertTrue(openTab("tab.moments"), "the tab bar has no Moments tab")
        _ = expect("moments.photo", "Moments photo grid did not appear")
        settle(0.5)

        let tabBar: XCUIElement = app.tabBars.firstMatch
        XCTAssertTrue(tabBar.waitForExistence(timeout: 5), "genuine native TabView should render UITabBar")
        XCTAssertEqual(tabBar.buttons.count, 3, "initial top of Moments should show 3-tab bar")

        let window: XCUIElement = app.windows.firstMatch

        // Gesture A: Drag downward (~340pt) to initiate UIKit's ~350ms Liquid Glass shrink-to-orb,
        // then IMMEDIATELY (zero settle, mid-shrink!) reverse upward (~140pt, staying well mid-list).
        let downAStart = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.78))
        let downAEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.34))
        let upAStart = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.36))
        let upAEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.52))

        downAStart.press(forDuration: 0.01, thenDragTo: downAEnd, withVelocity: .default, thenHoldForDuration: 0)
        upAStart.press(forDuration: 0.01, thenDragTo: upAEnd, withVelocity: .default, thenHoldForDuration: 0)
        settle(0.9)

        XCTAssertEqual(
            tabBar.buttons.count, 3,
            "Gesture A: immediate mid-shrink upward reversal must expand back to 3-tab bar instead of getting stuck minimized"
        )
        XCTAssertTrue(tabBar.buttons["Moments"].isSelected, "Gesture A: active Moments tab must be preserved")

        // Gesture B1: Scroll deep down, reverse immediately mid-shrink, pause briefly, then drag up again
        // (`up -> pause -> up`) while still mid-list — must remain expanded with Moments selected.
        let downBStart = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.80))
        let downBEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.24))
        let upB1Start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.34))
        let upB1End = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.46))
        let upB2Start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.34))
        let upB2End = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.48))

        downBStart.press(forDuration: 0.01, thenDragTo: downBEnd, withVelocity: .fast, thenHoldForDuration: 0)
        upB1Start.press(forDuration: 0.01, thenDragTo: upB1End, withVelocity: .slow, thenHoldForDuration: 0)
        settle(0.35)
        upB2Start.press(forDuration: 0.01, thenDragTo: upB2End, withVelocity: .slow, thenHoldForDuration: 0)
        settle(0.8)

        XCTAssertEqual(
            tabBar.buttons.count, 3,
            "Gesture B1: mid-shrink reversal + `up -> pause -> up` must expand back to 3-tab bar"
        )
        XCTAssertTrue(tabBar.buttons["Moments"].isSelected, "Gesture B1: active Moments tab must be preserved")

        // Gesture B2: Hard bottom rubber-band overscroll bounce (single fast fling slamming
        // into the bottom edge and rebounding) must NEVER falsely expand the minimized orb,
        // and a subsequent intentional upward drag away from bottom must expand cleanly.
        let bottomStart = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.82))
        let bottomEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.14))
        bottomStart.press(forDuration: 0.01, thenDragTo: bottomEnd, withVelocity: .fast, thenHoldForDuration: 0)
        settle(0.8)

        let bottomButtons: [XCUIElement] = tabBar.buttons.allElementsBoundByIndex
        XCTAssertEqual(
            bottomButtons.count, 1,
            "Gesture B2: hard bottom rubber-band bounce must keep native UITabBar minimized as orb, got \(bottomButtons.map { "\($0.label)=\($0.frame)" })"
        )
        if let orb = bottomButtons.first {
            XCTAssertLessThan(orb.frame.width, 72, "Gesture B2: minimized orb width should stay compact")
            XCTAssertLessThan(orb.frame.minX, 80, "Gesture B2: minimized orb should sit at bottom-left")
        }

        let recoverStart = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.38))
        let recoverEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.54))
        recoverStart.press(forDuration: 0.02, thenDragTo: recoverEnd, withVelocity: .slow, thenHoldForDuration: 0)
        settle(0.8)

        XCTAssertEqual(
            tabBar.buttons.count, 3,
            "Gesture B2: intentional upward scroll away from bottom must expand back to 3-tab bar"
        )
        XCTAssertTrue(tabBar.buttons["Moments"].isSelected, "Gesture B2: active Moments tab must be preserved")
    }
}
