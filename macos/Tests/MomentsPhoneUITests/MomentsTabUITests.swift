import XCTest

/// UI tests for the iPhone Moments tab (stage 3 · tab 3): section headers,
/// 3-column photo grid, filter sheet, empty states, and navigation to
/// `WritingPage` and `ChapterReadPage`.
final class MomentsTabUITests: PhoneUITestCase {
    func testMomentsTabShowsGridFilterAndOpensPhotoAndChapter() {
        launch()
        XCTAssertTrue(openTab("tab.moments"), "the tab bar has no Moments tab")

        expectRootTitle(for: "tab.moments", "Moments hero title is missing")
        let firstHeader: XCUIElement = expect("moments.section.header", "Moments section header is missing")
        let firstPhoto: XCUIElement = expect("moments.photo", "Moments photo grid tile is missing")

        // Open filter sheet, toggle favorites only (empty on fresh seed), then clear.
        let filterButton: XCUIElement = expect("moments.filter.open", "Moments filter button is missing")
        filterButton.tap()
        expect("chapters.filter.sheet", "Filter sheet did not appear from Moments")
        let favoritesSwitch: XCUIElement = app.switches["chapters.filter.favorites"].firstMatch
        if favoritesSwitch.waitForExistence(timeout: 5) {
            let innerSwitch: XCUIElement = favoritesSwitch.switches.firstMatch
            if innerSwitch.exists {
                innerSwitch.tap()
            } else {
                favoritesSwitch.coordinate(withNormalizedOffset: CGVector(dx: 0.88, dy: 0.5)).tap()
            }
        } else {
            expect("chapters.filter.favorites", "Favorites toggle is missing").tap()
        }
        expect("chapters.filter.apply", "Apply button is missing").tap()
        expect("moments.emptyFiltered", "Empty filtered state did not appear")
        expect("moments.filter.clear", "Clear filters button is missing").tap()
        expect("moments.photo", "Photos did not return after clearing filter")

        // Tapping a photo opens WritingPage.
        firstPhoto.tap()
        expect("writing.back", "Tapping a Moments photo did not open WritingPage").tap()
        expect("moments.section.header", "Moments did not reappear after closing WritingPage")

        // Tapping a chapter section header opens ChapterReadPage.
        firstHeader.tap()
        expect("chapter.photo", "Tapping a Moments section header did not open ChapterReadPage")
    }

    /// Regression test for PR #700 review #1: clearing an empty filter swaps out
    /// the empty-state SwiftUI `ScrollView` and remounts `MomentsGridView`; the
    /// remounted `UICollectionView` must re-register as `contentScrollView` so the
    /// native `.large` title still collapses to inline on scroll.
    func testMomentsLargeTitleCollapsesOnScrollAfterClearingEmptyFilter() {
        launch(more: ["-MomentsPhoneBulkPhotos", "45"])
        XCTAssertTrue(openTab("tab.moments"), "the tab bar has no Moments tab")
        _ = expect("moments.photo", "Moments photo grid tile is missing")

        expect("moments.filter.open", "Moments filter button is missing").tap()
        expect("chapters.filter.sheet", "Filter sheet did not appear from Moments")
        let favoritesSwitch: XCUIElement = app.switches["chapters.filter.favorites"].firstMatch
        if favoritesSwitch.waitForExistence(timeout: 5) {
            let innerSwitch: XCUIElement = favoritesSwitch.switches.firstMatch
            if innerSwitch.exists {
                innerSwitch.tap()
            } else {
                favoritesSwitch.coordinate(withNormalizedOffset: CGVector(dx: 0.88, dy: 0.5)).tap()
            }
        } else {
            expect("chapters.filter.favorites", "Favorites toggle is missing").tap()
        }
        expect("chapters.filter.apply", "Apply button is missing").tap()
        expect("moments.emptyFiltered", "Empty filtered state did not appear")

        // Clearing the filter remounts MomentsGridView after the SwiftUI ScrollView.
        expect("moments.filter.clear", "Clear filters button is missing").tap()
        _ = expect("moments.photo", "Photos did not return after clearing filter")
        settle(0.6)

        let titleBefore: XCUIElement = expectRootTitle(for: "tab.moments", "Moments large title missing after clearing filter")
        let largeFrame: CGRect = titleBefore.frame
        XCTAssertGreaterThan(
            largeFrame.height,
            30,
            "Moments should display a native .large title after clearing filter (frame=\(largeFrame))"
        )

        let window: XCUIElement = app.windows.firstMatch
        let dragStart = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.76))
        let dragEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.16))
        dragStart.press(forDuration: 0.02, thenDragTo: dragEnd, withVelocity: .default, thenHoldForDuration: 0)
        settle(0.6)

        let titleScrolled: XCUIElement = expectRootTitle(for: "tab.moments", "Moments inline title missing after scrolling remounted grid")
        let scrolledFrame: CGRect = titleScrolled.frame
        XCTAssertTrue(
            scrolledFrame.minY < largeFrame.minY - 12 || scrolledFrame.height < largeFrame.height - 4,
            "Moments native large title did not collapse on scroll after clearing empty filter (before=\(largeFrame), scrolled=\(scrolledFrame))"
        )
    }

    /// Search is the system search field and a long press on a photo opens
    /// its menu with the photo lifted above it, favorite first (maple
    /// 2026-12-12).
    func testMomentsSystemSearchAndLongPressFavoriteMenu() {
        launch()
        XCTAssertTrue(openTab("tab.moments"), "the tab bar has no Moments tab")
        let photo: XCUIElement = expect("moments.photo", "Moments photo grid tile is missing")
        XCTAssertNil(find("moments.search", timeout: 0.5), "the drawn search capsule is still on the page")
        XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: timeout), "Moments has no system search field")

        photo.press(forDuration: 1.2)
        let favorite: XCUIElement = app.buttons["Favorite"].firstMatch
        XCTAssertTrue(favorite.waitForExistence(timeout: timeout), "a long press on a Moments photo did not open its menu")
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "moments.photo.favorite").firstMatch.waitForExistence(timeout: timeout),
            "the menu's Favorite item lost its identifier (the release tour waits for it)"
        )
        XCTAssertNil(find("writing.back", timeout: 0.5), "a long press on a Moments photo opened the photo page")
        favorite.tap()
        XCTAssertTrue(favorite.waitForNonExistence(timeout: timeout), "the photo menu did not close after Favorite")

        photo.press(forDuration: 1.2)
        let unfavorite: XCUIElement = app.buttons["Unfavorite"].firstMatch
        XCTAssertTrue(unfavorite.waitForExistence(timeout: timeout), "Favorite from the menu did not mark the photo")
        unfavorite.tap()
        XCTAssertTrue(unfavorite.waitForNonExistence(timeout: timeout), "the photo menu did not close after Unfavorite")

        settle(0.4)
        photo.tap()
        expect("writing.back", "a plain tap on a Moments photo no longer opens the photo page")
    }

    /// A sideways swipe that starts on a photo is a swipe, never a tap
    /// (maple 2026-12-12): Moments is the last tab, so a swipe to the left,
    /// fast or slow, does nothing (it used to open the photo it started on);
    /// a swipe to the right still goes to Chapters, and a tap, a long press
    /// and scrolling up and down work as before.
    func testSidewaysSwipeFromAPhotoNeverOpensIt() {
        launch()
        XCTAssertTrue(openTab("tab.moments"), "the tab bar has no Moments tab")
        expect("moments.photo", "Moments photo grid tile is missing")
        settle(0.6)
        let window: XCUIElement = app.windows.firstMatch

        for (speed, velocity) in [("fast", XCUIGestureVelocity.fast), ("slow", .slow)] {
            let photo: XCUIElement = middlePhoto(identifier: "moments.photo")
            let frame: CGRect = photo.frame
            let start: XCUICoordinate = point(x: frame.midX, y: frame.midY, in: window)
            let end: XCUICoordinate = point(x: frame.midX - min(frame.width * 0.6, 70), y: frame.midY + 4, in: window)
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: velocity, thenHoldForDuration: 0)
            XCTAssertNil(find("writing.back", timeout: 1.5), "a \(speed) swipe to the left from a Moments photo opened it")
            expectRootTitle(for: "tab.moments", "a swipe to the left on the last tab left Moments")
        }

        // From the leading edge, over the first column: not a tap either.
        let edgePhoto: XCUIElement = middlePhoto(identifier: "moments.photo")
        let edgeY: CGFloat = edgePhoto.frame.midY
        point(x: 6, y: edgeY, in: window)
            .press(forDuration: 0.05, thenDragTo: point(x: 90, y: edgeY + 4, in: window), withVelocity: .slow, thenHoldForDuration: 0)
        XCTAssertNil(find("writing.back", timeout: 1.5), "a swipe from the leading edge over a Moments photo opened it")

        // Up and down still scroll, and open nothing.
        let grid: XCUIElement = expect("moments.grid", "the Moments grid is missing")
        let tracked: XCUIElement = middlePhoto(identifier: "moments.photo")
        let beforeY: CGFloat = tracked.frame.minY
        grid.swipeUp(velocity: .slow)
        settle(0.6)
        XCTAssertNil(find("writing.back", timeout: 0.5), "scrolling up from a Moments photo opened it")
        XCTAssertLessThan(tracked.frame.minY, beforeY - 40, "a swipe up no longer scrolls the Moments grid")
        grid.swipeDown(velocity: .slow)
        settle(0.6)
        XCTAssertNil(find("writing.back", timeout: 0.5), "scrolling down from a Moments photo opened it")

        // A long press still opens the photo's menu.
        let pressed: XCUIElement = middlePhoto(identifier: "moments.photo")
        pressed.press(forDuration: 1.2)
        let favorite: XCUIElement = app.buttons["Favorite"].firstMatch
        XCTAssertTrue(favorite.waitForExistence(timeout: timeout), "a long press on a Moments photo no longer opens its menu")
        favorite.tap()
        XCTAssertTrue(favorite.waitForNonExistence(timeout: timeout), "the photo menu did not close after Favorite")
        settle(0.4)

        // A tap still opens the photo.
        middlePhoto(identifier: "moments.photo").tap()
        expect("writing.back", "a plain tap on a Moments photo no longer opens it").tap()
        expectRootTitle(for: "tab.moments", "Moments did not come back after closing the photo")
        settle(0.5)

        // A swipe to the right from a photo goes to Chapters, without opening it.
        let rightPhoto: XCUIElement = middlePhoto(identifier: "moments.photo")
        let rightFrame: CGRect = rightPhoto.frame
        point(x: rightFrame.midX, y: rightFrame.midY, in: window)
            .press(forDuration: 0.05, thenDragTo: point(x: window.frame.width * 0.9, y: rightFrame.midY + 4, in: window), withVelocity: .fast, thenHoldForDuration: 0)
        expect("chapters.card", "a swipe to the right from a Moments photo did not go to Chapters")
        XCTAssertNil(find("writing.back", timeout: 1), "a swipe to the right from a Moments photo opened it")
    }

    /// Pinching the grid (maple 2026-12-12, as in Photos): spreading two
    /// fingers makes fewer, bigger photos a row, closing them more, smaller
    /// ones; the grid settles on a tier when they lift and a pinch never
    /// opens the photo under it. Taps, the long-press menu, scrolling and
    /// the sideways swipe work as before afterwards.
    func testPinchingTheGridChangesColumnsAndNothingElse() {
        launch(more: ["-MomentsPhoneBulkPhotos", "300"])
        XCTAssertTrue(openTab("tab.moments"), "the tab bar has no Moments tab")
        let grid: XCUIElement = expect("moments.grid", "the Moments grid is missing")
        expect("moments.photo", "Moments photo grid tile is missing")
        XCTAssertEqual(columns(of: grid), 3, "the grid starts at three columns")
        let window: XCUIElement = app.windows.firstMatch

        pinchMiddle(withScale: 0.6, velocity: -0.5)
        XCTAssertTrue(waitForColumns(5, of: grid), "closing two fingers did not show five a row")
        pinchMiddle(withScale: 0.5, velocity: -0.5)
        XCTAssertTrue(waitForColumns(9, of: grid), "closing two fingers did not show nine a row")
        XCTAssertNil(find("writing.back", timeout: 0.8), "closing two fingers opened a photo")

        // A small, slow pinch falls back to the tier it started from.
        pinchMiddle(withScale: 1.15, velocity: 0.3)
        settle(0.6)
        XCTAssertEqual(columns(of: grid), 9, "a small slow pinch changed the tier")

        pinchMiddle(withScale: 2.8, velocity: 0.5)
        XCTAssertTrue(waitForColumns(3, of: grid), "spreading from nine did not reach three a row")
        pinchMiddle(withScale: 3.2, velocity: 0.5)
        XCTAssertTrue(waitForColumns(1, of: grid), "spreading two fingers did not show one photo a row")
        XCTAssertNil(find("writing.back", timeout: 0.8), "spreading two fingers opened a photo")
        pinchMiddle(withScale: 0.45, velocity: -0.5)
        XCTAssertTrue(waitForColumns(3, of: grid), "closing two fingers did not go back from one to three a row")
        settle(0.5)

        // Afterwards: scrolling, the long-press menu, a sideways swipe and a tap.
        // The photo followed is low on the screen, so it is still on screen
        // (and in the accessibility tree) after the grid scrolls up.
        let tracked: XCUIElement = photo(nearHeight: 0.75)
        let beforeY: CGFloat = tracked.frame.minY
        app.windows.firstMatch.swipeUp(velocity: .slow)
        settle(0.6)
        XCTAssertLessThan(tracked.frame.minY, beforeY - 40, "after a pinch a swipe up no longer scrolls the grid")
        XCTAssertNil(find("writing.back", timeout: 0.5), "scrolling after a pinch opened a photo")

        centerPhoto().press(forDuration: 1.2)
        let favorite: XCUIElement = app.buttons["Favorite"].firstMatch
        XCTAssertTrue(favorite.waitForExistence(timeout: timeout), "after a pinch a long press no longer opens the menu")
        favorite.tap()
        XCTAssertTrue(favorite.waitForNonExistence(timeout: timeout), "the photo menu did not close after Favorite")
        settle(0.4)

        let photo: XCUIElement = centerPhoto()
        let frame: CGRect = photo.frame
        point(x: frame.midX, y: frame.midY, in: window)
            .press(forDuration: 0.05, thenDragTo: point(x: frame.midX - 70, y: frame.midY + 4, in: window), withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertNil(find("writing.back", timeout: 1.5), "a swipe to the left after a pinch opened a photo")
        XCTAssertEqual(columns(of: grid), 3, "a sideways swipe changed the tier")

        centerPhoto().tap()
        expect("writing.back", "after a pinch a tap no longer opens the photo").tap()
        XCTAssertTrue(waitForColumns(3, of: grid), "the tier did not survive opening a photo")
    }

    /// The photo under the fingers stays under them: after a pinch from
    /// three to five a row and back, it is still in the row under the
    /// fingers, and in the column nearest them (maple 2026-12-22; until then
    /// it moved sideways into its column in the new tier).
    func testPinchKeepsThePhotoUnderTheFingers() {
        launch(more: ["-MomentsPhoneBulkPhotos", "600"])
        XCTAssertTrue(openTab("tab.moments"), "the tab bar has no Moments tab")
        let grid: XCUIElement = expect("moments.grid", "the Moments grid is missing")
        expect("moments.photo", "Moments photo grid tile is missing")
        // Away from the top, so the grid has room to scroll either way.
        for _ in 0..<3 {
            app.windows.firstMatch.swipeUp(velocity: .default)
        }
        settle(1.2)

        var held: XCUIElement = centerPhoto()
        let label: String = held.label
        var fingersY: CGFloat = held.frame.midY
        let fingersX: CGFloat = held.frame.midX
        held.pinch(withScale: 0.72, velocity: -0.4)
        XCTAssertTrue(waitForColumns(5, of: grid), "closing two fingers slowly did not settle on five a row")
        settle(0.6)
        held = photo(labelled: label)
        XCTAssertTrue(held.exists, "the photo under the fingers left the screen (3 to 5)")
        XCTAssertEqual(held.frame.midY, fingersY, accuracy: held.frame.height * 0.6, "the photo under the fingers moved away from them (3 to 5)")
        XCTAssertEqual(held.frame.midX, fingersX, accuracy: held.frame.width * 0.6, "the photo under the fingers moved sideways (3 to 5)")

        fingersY = held.frame.midY
        held.pinch(withScale: 1.5, velocity: 0.4)
        XCTAssertTrue(waitForColumns(3, of: grid), "spreading two fingers slowly did not settle on three a row")
        settle(0.6)
        held = photo(labelled: label)
        XCTAssertTrue(held.exists, "the photo under the fingers left the screen (5 to 3)")
        XCTAssertEqual(held.frame.midY, fingersY, accuracy: held.frame.height * 0.6, "the photo under the fingers moved away from them (5 to 3)")
        XCTAssertNil(find("writing.back", timeout: 0.5), "a pinch opened a photo")
    }

    /// Pinching a library of 4,000 synthetic photos in and out across every
    /// tier (maple 2026-12-12) opens nothing and keeps the app running. A
    /// smoke test: one launch, one pass; how smooth it is is measured with
    /// a frame probe on a device, not here (the simulator records no hitches).
    func testPinchingALargeLibraryOpensNothing() {
        launch(more: ["-MomentsPhoneBulkPhotos", "4000"])
        XCTAssertTrue(openTab("tab.moments"), "the tab bar has no Moments tab")
        let grid: XCUIElement = expect("moments.grid", "the Moments grid is missing", timeout: 60)
        expect("moments.photo", "Moments photo grid tile is missing")
        for _ in 0..<4 {
            app.windows.firstMatch.swipeUp(velocity: .fast)
        }
        settle(1.5)
        pinchMiddle(withScale: 0.45, velocity: -1)
        pinchMiddle(withScale: 0.6, velocity: -1)
        pinchMiddle(withScale: 2.4, velocity: 1)
        pinchMiddle(withScale: 2.4, velocity: 1)
        pinchMiddle(withScale: 0.4, velocity: -1)
        XCTAssertNotNil(columns(of: grid), "the grid is gone after pinching")
        XCTAssertNil(find("writing.back", timeout: 0.5), "pinching opened a photo")
    }

    /// Two fingers on a photo pinch the grid, the second landing a moment
    /// after the first as real fingers do (maple 2026-12-13: on a photo a
    /// pinch did nothing and lifting opened the photo; only the space above
    /// the grid could be pinched). The photo stays under the fingers.
    func testPinchingOnAPhotoChangesColumnsAndOpensNothing() throws {
        XCTAssertTrue(PhoneTouchSynth.isAvailable, "this Xcode's XCTest cannot play staggered fingers")
        launch(more: ["-MomentsPhoneBulkPhotos", "300"])
        XCTAssertTrue(openTab("tab.moments"), "the tab bar has no Moments tab")
        let grid: XCUIElement = expect("moments.grid", "the Moments grid is missing")
        expect("moments.photo", "Moments photo grid tile is missing")
        XCTAssertEqual(columns(of: grid), 3, "the grid starts at three columns")
        // Away from the top, so the grid has room to scroll either way.
        for _ in 0..<3 {
            app.windows.firstMatch.swipeUp(velocity: .default)
        }
        settle(1.2)

        // Both fingers on one photo, closing.
        var held: XCUIElement = centerPhoto()
        let label: String = held.label
        var frame: CGRect = held.frame
        try playPinch(around: CGPoint(x: frame.midX, y: frame.midY), from: 90, to: 54, secondFingerDelay: 0.04)
        XCTAssertTrue(waitForColumns(5, of: grid), "closing two fingers on a photo did not show five a row")
        XCTAssertNil(find("writing.back", timeout: 1), "closing two fingers on a photo opened it")
        settle(0.6)
        held = photo(labelled: label)
        XCTAssertTrue(held.exists, "the photo under the fingers left the screen")
        XCTAssertEqual(held.frame.midY, frame.midY, accuracy: held.frame.height * 0.6, "the photo under the fingers moved away from them")

        // And spreading again, the second finger later still.
        frame = held.frame
        try playPinch(around: CGPoint(x: frame.midX, y: frame.midY), from: 50, to: 100, secondFingerDelay: 0.08)
        XCTAssertTrue(waitForColumns(3, of: grid), "spreading two fingers on a photo did not show three a row")
        XCTAssertNil(find("writing.back", timeout: 1), "spreading two fingers on a photo opened it")

        // A tap afterwards still opens the photo.
        settle(0.5)
        centerPhoto().tap()
        expect("writing.back", "after a pinch on a photo a tap no longer opens it")
    }

    /// A quick sideways swipe that starts on a photo (maple 2026-12-13: a
    /// slow one worked, a quick one did nothing): to the right it goes to
    /// Chapters; to the left, Moments being the last tab, it does nothing;
    /// neither opens the photo.
    func testAQuickSidewaysSwipeFromAPhotoWorks() throws {
        XCTAssertTrue(PhoneTouchSynth.isAvailable, "this Xcode's XCTest cannot play a flick")
        launch(more: ["-MomentsPhoneBulkPhotos", "300"])
        XCTAssertTrue(openTab("tab.moments"), "the tab bar has no Moments tab")
        expect("moments.photo", "Moments photo grid tile is missing")
        settle(0.6)

        for seconds in [0.06, 0.12] {
            let y: CGFloat = centerPhoto().frame.midY
            try flick(from: CGPoint(x: 90, y: y), to: CGPoint(x: 330, y: y + 4), seconds: seconds)
            XCTAssertTrue(isShowing("chapters.card", within: timeout), "a quick swipe (\(seconds) s) to the right from a Moments photo did not go to Chapters")
            XCTAssertNil(find("writing.back", timeout: 0.5), "a quick swipe to the right from a Moments photo opened it")
            XCTAssertTrue(openTab("tab.moments"), "the tab bar has no Moments tab")
            expect("moments.photo", "Moments did not come back")
            settle(0.6)
        }

        let y: CGFloat = centerPhoto().frame.midY
        try flick(from: CGPoint(x: 330, y: y), to: CGPoint(x: 90, y: y + 4), seconds: 0.06)
        XCTAssertNil(find("writing.back", timeout: 1.5), "a quick swipe to the left from a Moments photo opened it")
        XCTAssertFalse(isShowing("chapters.card", within: 0.5), "a quick swipe to the left on the last tab left Moments")
        XCTAssertTrue(isShowing("moments.photo", within: timeout), "a quick swipe to the left on the last tab left Moments")
    }

    /// A swipe that stops short of halfway and then lifts goes back,
    /// however fast it moved before it stopped (review of #585: UIKit
    /// still reads the speed from before the stop, and the tab changed);
    /// one held past halfway still goes through. XCTest's own press, drag
    /// and hold, so the rest before the lift reaches the app with its real
    /// timing (`PhoneTouchSynth` delivers a whole path at one instant).
    func testASwipeThatStopsShortOfHalfwayGoesBack() {
        launch(more: ["-MomentsPhoneBulkPhotos", "300"])
        XCTAssertTrue(openTab("tab.moments"), "the tab bar has no Moments tab")
        expect("moments.photo", "Moments photo grid tile is missing")
        settle(0.6)

        for speed in [CGFloat(1_200), 300] {
            let y: CGFloat = centerPhoto().frame.midY
            heldDrag(from: CGPoint(x: 90, y: y), to: CGPoint(x: 200, y: y + 2), speed: speed, holding: 0.6)
            settle(1)
            XCTAssertFalse(isShowing("chapters.card", within: 0.5), "a swipe held short of halfway (\(speed) pt/s) went to Chapters")
            XCTAssertTrue(isShowing("moments.photo", within: timeout), "a swipe held short of halfway (\(speed) pt/s) left Moments")
            XCTAssertNil(find("writing.back", timeout: 0.5), "a held swipe opened the photo it started on")
        }

        let y: CGFloat = centerPhoto().frame.midY
        heldDrag(from: CGPoint(x: 60, y: y), to: CGPoint(x: 330, y: y + 2), speed: 600, holding: 0.6)
        XCTAssertTrue(isShowing("chapters.card", within: timeout), "a swipe held past halfway did not go to Chapters")
    }

    /// One finger from `start` to `end` (window points) at `speed`, then
    /// still for `holding` seconds before it lifts.
    private func heldDrag(from start: CGPoint, to end: CGPoint, speed: CGFloat, holding: TimeInterval) {
        let origin: XCUICoordinate = app.windows.firstMatch.coordinate(withNormalizedOffset: .zero)
        let from: XCUICoordinate = origin.withOffset(CGVector(dx: start.x, dy: start.y))
        let to: XCUICoordinate = origin.withOffset(CGVector(dx: end.x, dy: end.y))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: XCUIGestureVelocity(speed), thenHoldForDuration: holding)
    }

    /// Whether an element with `identifier` is on screen (in the window and
    /// hittable, not just kept in the tree by a tab out of sight), waiting
    /// up to `wait` for it.
    private func isShowing(_ identifier: String, within wait: TimeInterval) -> Bool {
        let window: CGRect = app.windows.firstMatch.frame
        let deadline: Date = Date().addingTimeInterval(wait)
        repeat {
            let element: XCUIElement = app.descendants(matching: .any).matching(identifier: identifier).firstMatch
            if element.exists, element.isHittable, window.intersects(element.frame) {
                return true
            }
            settle(0.2)
        } while Date() < deadline
        return false
    }

    /// Two fingers on a diagonal through `center`, `from` points apart to
    /// `to`, in about half a second; the second lands `secondFingerDelay`
    /// after the first.
    private func playPinch(around center: CGPoint, from start: Double, to end: Double, secondFingerDelay: Double) throws {
        let step: Double = 1.0 / 60.0
        let moves: Int = 30
        let held: Int = Int((secondFingerDelay / step).rounded())
        func finger(_ distance: Double, _ side: Double) -> CGPoint {
            CGPoint(x: center.x + side * distance / 2 * 0.7071, y: center.y + side * distance / 2 * 0.7071)
        }
        var first: [CGPoint] = Array(repeating: finger(start, -1), count: held)
        var second: [CGPoint] = []
        for index in 0...moves {
            let distance: Double = start + (end - start) * Double(index) / Double(moves)
            first.append(finger(distance, -1))
            second.append(finger(distance, 1))
        }
        for _ in 0..<6 {
            first.append(finger(end, -1))
            second.append(finger(end, 1))
        }
        try PhoneTouchSynth.playFingers([first, second], starts: [0, Double(held) * step], step: step)
    }

    /// One finger from `start` to `end` in `seconds`, lifting while moving.
    private func flick(from start: CGPoint, to end: CGPoint, seconds: Double) throws {
        let step: Double = 1.0 / 120.0
        let moves: Int = max(Int((seconds / step).rounded()), 1)
        let path: [CGPoint] = (0...moves).map { (index: Int) -> CGPoint in
            let t = CGFloat(index) / CGFloat(moves)
            return CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
        }
        try PhoneTouchSynth.playFingers([path], starts: [0], step: step)
    }

    /// Pinches around the photo nearest the middle of the screen, so both
    /// fingers start and end on the grid (not on the bars or search field).
    private func pinchMiddle(withScale scale: CGFloat, velocity: CGFloat) {
        settle(0.6)
        centerPhoto().pinch(withScale: scale, velocity: velocity)
    }

    /// The photo tile nearest the middle of the window, found from one
    /// snapshot of the accessibility tree (asking each of hundreds of tiles
    /// in turn takes minutes at nine a row).
    private func centerPhoto() -> XCUIElement {
        photo(nearHeight: 0.5)
    }

    /// The photo tile nearest the middle of the window's width, `share` of
    /// the way down it.
    private func photo(nearHeight share: CGFloat) -> XCUIElement {
        let window: CGRect = app.windows.firstMatch.frame
        let middle = CGPoint(x: window.midX, y: window.minY + window.height * share)
        var best: (label: String, distance: CGFloat)?
        if let root = try? app.snapshot() {
            var stack: [XCUIElementSnapshot] = [root]
            while let node = stack.popLast() {
                if node.identifier == "moments.photo", window.intersects(node.frame), !node.label.isEmpty {
                    let distance: CGFloat = hypot(node.frame.midX - middle.x, node.frame.midY - middle.y)
                    if best.map({ distance < $0.distance }) ?? true {
                        best = (node.label, distance)
                    }
                }
                stack.append(contentsOf: node.children)
            }
        }
        guard let best else { return app.descendants(matching: .any).matching(identifier: "moments.photo").firstMatch }
        return photo(labelled: best.label)
    }

    /// How many photos a row the grid shows, from the width of a photo
    /// tile (the grid's own element is lazy and leaves the
    /// accessibility tree once its top scrolls away).
    private func columns(of grid: XCUIElement) -> Int? {
        let tile: XCUIElement = app.descendants(matching: .any).matching(identifier: "moments.photo").firstMatch
        let width: CGFloat = app.windows.firstMatch.frame.width
        guard tile.exists, tile.frame.width > 1 else { return nil }
        let estimate: Int = Int((width / tile.frame.width).rounded())
        return [1, 3, 5, 9].min { abs($0 - estimate) < abs($1 - estimate) }
    }

    private func waitForColumns(_ count: Int, of grid: XCUIElement) -> Bool {
        let deadline: Date = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if columns(of: grid) == count { return true }
            settle(0.15)
        }
        return false
    }

    private func photo(labelled label: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "moments.photo")
            .matching(NSPredicate(format: "label == %@", label)).firstMatch
    }

    func testMomentsTabEmptyLibraryShowsWarmEmptyState() {
        launch(scenario: "empty")
        XCTAssertTrue(openTab("tab.moments"), "the tab bar has no Moments tab")
        expect("moments.empty", "Empty library should show PaperEmptyState on Moments tab")
    }

    func testWritingPopBackToMomentsHasZeroPostPopJump() {
        launch()
        XCTAssertTrue(openTab("tab.moments"), "the tab bar has no Moments tab")

        let title: XCUIElement = expectRootTitle(for: "tab.moments", "Moments title is missing")
        let photo: XCUIElement = expect("moments.photo", "Moments photo grid tile is missing")
        settle(0.6)

        let beforePhotoMinY: CGFloat = photo.frame.minY
        let beforePhotoHeight: CGFloat = photo.frame.height
        let beforeTitleMinY: CGFloat = title.frame.minY
        XCTAssertGreaterThan(beforePhotoHeight, 40, "Moments photo height must be valid before push")

        // 1. Push WritingPage and pop back via interactive left-edge swipe.
        photo.tap()
        let writingBackSwipe: XCUIElement = expect("writing.back", "tapping Moments photo did not open WritingPage")
        settle(0.5)

        let window: XCUIElement = app.windows.firstMatch
        let windowFrame: CGRect = window.frame
        let edgeStart = window.coordinate(withNormalizedOffset: CGVector(dx: 8.0 / max(windowFrame.width, 1), dy: 0.35))
        let edgeEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.35))
        edgeStart.press(forDuration: 0.02, thenDragTo: edgeEnd, withVelocity: .default, thenHoldForDuration: 0)

        XCTAssertTrue(
            writingBackSwipe.waitForNonExistence(timeout: timeout),
            "left-edge swipe did not dismiss WritingPage back to Moments"
        )
        let returnedPhotoSwipe: XCUIElement = expect("moments.photo", "Moments photo did not reappear after swipe pop")
        let swipeImmediateMinY: CGFloat = returnedPhotoSwipe.frame.minY
        settle(0.25)
        let swipe250MinY: CGFloat = returnedPhotoSwipe.frame.minY
        settle(0.35)
        let swipeSettledMinY: CGFloat = returnedPhotoSwipe.frame.minY
        let swipeSettledTitleMinY: CGFloat = title.frame.minY

        XCTAssertEqual(
            beforePhotoMinY, swipeImmediateMinY, accuracy: 0.5,
            "Moments photo minY shifted immediately after swipe pop (before=\(beforePhotoMinY), immediate=\(swipeImmediateMinY))"
        )
        XCTAssertEqual(
            swipeImmediateMinY, swipe250MinY, accuracy: 0.5,
            "Moments photo minY jumped at +250ms after swipe pop (immediate=\(swipeImmediateMinY), +250ms=\(swipe250MinY))"
        )
        XCTAssertEqual(
            swipeImmediateMinY, swipeSettledMinY, accuracy: 0.5,
            "Moments photo minY jumped at +600ms after swipe pop (immediate=\(swipeImmediateMinY), settled=\(swipeSettledMinY))"
        )
        XCTAssertEqual(
            beforeTitleMinY, swipeSettledTitleMinY, accuracy: 0.5,
            "Moments title minY shifted after swipe pop (before=\(beforeTitleMinY), after=\(swipeSettledTitleMinY))"
        )

        // 2. Push WritingPage again and pop back via Back button tap.
        returnedPhotoSwipe.tap()
        let writingBackTap: XCUIElement = expect("writing.back", "tapping Moments photo a second time did not open WritingPage")
        settle(0.5)
        writingBackTap.tap()

        XCTAssertTrue(
            writingBackTap.waitForNonExistence(timeout: timeout),
            "tapping Back did not dismiss WritingPage back to Moments"
        )
        let returnedPhotoTap: XCUIElement = expect("moments.photo", "Moments photo did not reappear after Back tap")
        let tapImmediateMinY: CGFloat = returnedPhotoTap.frame.minY
        settle(0.25)
        let tap250MinY: CGFloat = returnedPhotoTap.frame.minY
        settle(0.35)
        let tapSettledMinY: CGFloat = returnedPhotoTap.frame.minY

        XCTAssertEqual(
            beforePhotoMinY, tapImmediateMinY, accuracy: 0.5,
            "Moments photo minY shifted immediately after Back tap (before=\(beforePhotoMinY), immediate=\(tapImmediateMinY))"
        )
        XCTAssertEqual(
            tapImmediateMinY, tap250MinY, accuracy: 0.5,
            "Moments photo minY jumped at +250ms after Back tap (immediate=\(tapImmediateMinY), +250ms=\(tap250MinY))"
        )
        XCTAssertEqual(
            tapImmediateMinY, tapSettledMinY, accuracy: 0.5,
            "Moments photo minY jumped at +600ms after Back tap (immediate=\(tapImmediateMinY), settled=\(tapSettledMinY))"
        )
    }

    /// In a 4,000-photo synthetic library scrolled deep past the top, pinching
    /// across tiers — including staggered finger landing/lifting and a moving
    /// two-finger midpoint — keeps the photo under the two-finger midpoint at
    /// the fingers (within half a tile), as in Apple Photos.
    func testLargeLibraryPinchKeepsAnchorPhotoUnderFingers() throws {
        XCTAssertTrue(PhoneTouchSynth.isAvailable, "this Xcode's XCTest cannot play staggered fingers")
        launch(more: ["-MomentsPhoneBulkPhotos", "4000"])
        XCTAssertTrue(openTab("tab.moments"), "the tab bar has no Moments tab")
        let grid: XCUIElement = expect("moments.grid", "the Moments grid is missing", timeout: 60)
        expect("moments.photo", "Moments photo grid tile is missing")
        let windowEl: XCUIElement = app.windows.firstMatch
        let window: CGRect = windowEl.frame

        func snapshotPhotos() -> [(label: String, frame: CGRect)] {
            var out: [(String, CGRect)] = []
            if let root = try? app.snapshot() {
                var stack: [XCUIElementSnapshot] = [root]
                while let node = stack.popLast() {
                    if node.identifier == "moments.photo", window.intersects(node.frame), !node.label.isEmpty {
                        out.append((node.label, node.frame))
                    }
                    stack.append(contentsOf: node.children)
                }
            }
            return out
        }

        func nearestPhoto(to target: CGPoint) -> (label: String, frame: CGRect)? {
            snapshotPhotos().min {
                hypot($0.frame.midX - target.x, $0.frame.midY - target.y)
                    < hypot($1.frame.midX - target.x, $1.frame.midY - target.y)
            }
        }

        func playStaggeredPinch(
            from startCenter: CGPoint,
            to endCenter: CGPoint,
            startDistance: Double,
            endDistance: Double,
            secondDownDelay: Double,
            firstLiftEarly: Double
        ) throws {
            let step: Double = 1.0 / 60.0
            let moves = 30
            let downSteps = Int((secondDownDelay / step).rounded())
            let earlySteps = Int((firstLiftEarly / step).rounded())
            func finger(_ center: CGPoint, _ distance: Double, _ side: Double) -> CGPoint {
                CGPoint(
                    x: center.x + side * distance / 2 * 0.7071,
                    y: center.y + side * distance / 2 * 0.7071
                )
            }
            var first: [CGPoint] = Array(repeating: finger(startCenter, startDistance, -1), count: downSteps)
            var second: [CGPoint] = []
            for index in 0...moves {
                // The fingers slow down before they lift, so how far apart
                // they are decides the tier, not a flick.
                let left = 1 - Double(index) / Double(moves)
                let progress = 1 - left * left
                let center = CGPoint(
                    x: startCenter.x + (endCenter.x - startCenter.x) * progress,
                    y: startCenter.y + (endCenter.y - startCenter.y) * progress
                )
                let distance = startDistance + (endDistance - startDistance) * progress
                first.append(finger(center, distance, -1))
                second.append(finger(center, distance, 1))
            }
            for _ in 0..<4 {
                first.append(finger(endCenter, endDistance, -1))
                second.append(finger(endCenter, endDistance, 1))
            }
            for _ in 0..<earlySteps {
                second.append(finger(endCenter, endDistance, 1))
            }
            try PhoneTouchSynth.playFingers([first, second], starts: [0, Double(downSteps) * step], step: step)
        }

        // Pinch to 9 columns and swipe deeply into the 4,000-photo library so
        // every transition has thousands of points of scroll room above and below.
        // Around a photo: across the whole window a finger can land on a bar.
        pinchMiddle(withScale: 0.6, velocity: -0.5)
        XCTAssertTrue(waitForColumns(5, of: grid), "closing two fingers did not show five a row")
        pinchMiddle(withScale: 0.5, velocity: -0.5)
        XCTAssertTrue(waitForColumns(9, of: grid), "closing two fingers did not show nine a row")
        for _ in 0..<6 {
            windowEl.swipeUp(velocity: .fast)
        }
        settle(1.4)

        // Each pair of distances ends well past the middle between two tiers
        // (`MomentsGridPinchPolicy.nearestTier`), on every iPhone's width.
        let cases: [(name: String, columns: Int, d0: Double, d1: Double, dyMove: CGFloat, downDelay: Double, earlyLift: Double)] = [
            ("staggerDown_9to1", 1, 44, 264, 0, 0.05, 0),
            ("staggerLift_1to3", 3, 200, 70, 0, 0.02, 0.08),
            ("moveAndLift_3to1", 1, 95, 235, -60, 0.04, 0.08),
            ("moveAndLift_1to9", 9, 270, 34, -40, 0.02, 0.06),
            ("moveStaggerDown_9to1", 1, 44, 264, -50, 0.03, 0),
        ]

        for entry in cases {
            let anchor = try XCTUnwrap(
                nearestPhoto(to: CGPoint(x: window.midX, y: window.midY)),
                "\(entry.name): no visible photo near screen middle"
            )
            let startCenter = CGPoint(x: anchor.frame.midX, y: anchor.frame.midY)
            let endCenter = CGPoint(x: anchor.frame.midX, y: anchor.frame.midY + entry.dyMove)
            try playStaggeredPinch(
                from: startCenter,
                to: endCenter,
                startDistance: entry.d0,
                endDistance: entry.d1,
                secondDownDelay: entry.downDelay,
                firstLiftEarly: entry.earlyLift
            )
            settle(0.9)
            XCTAssertNil(find("writing.back", timeout: 0.2), "\(entry.name): two fingers opened a photo")
            XCTAssertEqual(columns(of: grid), entry.columns, "\(entry.name): wrong number of photos per row after the pinch")

            let visible = snapshotPhotos()
            let found = try XCTUnwrap(
                visible.first { $0.label == anchor.label },
                "\(entry.name): anchor photo '\(anchor.label)' left the screen after tier change"
            )
            let halfTile: CGFloat = found.frame.height * 0.5
            XCTAssertLessThan(
                abs(found.frame.midY - endCenter.y),
                halfTile,
                "\(entry.name): anchor photo '\(anchor.label)' drifted by \(found.frame.midY - endCenter.y) pt (limit < \(halfTile) pt)"
            )
        }

        XCTAssertNil(find("writing.back", timeout: 0.5), "pinching in a 4,000-photo library opened a photo")
    }

    /// Item #9: entering selection mode hides the tab bar, Settings and Search,
    /// shows the floating Liquid Glass batch bar, no-pause one-finger horizontal
    /// drag sweeps a row without switching tabs or opening a photo, right swipe
    /// on the batch bar stays on Moments, Show Selected keeps tiles stationary
    /// while dragging to deselect, vertical swipe still scrolls, and exiting
    /// restores normal browsing.
    func testSelectionModeSlideDragBatchFavoriteAndShowSelected() throws {
        XCTAssertTrue(PhoneTouchSynth.isAvailable, "this Xcode's XCTest cannot synthesize touches")
        launch(more: ["-MomentsPhoneBulkPhotos", "45"])
        XCTAssertTrue(openTab("tab.moments"), "the tab bar has no Moments tab")
        expect("moments.photo", "Moments photo grid tile is missing")
        settle(0.4)

        let selectButton: XCUIElement = expect("moments.select.enter", "Moments Select button is missing")
        selectButton.tap()
        let selectionBar: XCUIElement = expect("moments.select.bar", "Selection batch bar did not appear")
        let doneButton: XCUIElement = expect("moments.select.done", "Selection Done/Close button is missing")
        let countLabel: XCUIElement = expect("moments.select.count", "Selection count label is missing")
        let showSelectedButton: XCUIElement = expect("moments.select.showSelected", "Show Selected button is missing")
        let favButton: XCUIElement = expect("moments.select.favorite", "Batch Favorite button is missing")
        let shareButton: XCUIElement = expect("moments.select.share", "Batch Share button is missing")
        XCTAssertFalse(favButton.isEnabled, "Favorite must be disabled with zero selected")
        XCTAssertFalse(shareButton.isEnabled, "Share must be disabled with zero selected")

        // M7: Settings button and search field must be hidden while selecting.
        XCTAssertNil(find("settings.open", timeout: 0.4), "Settings button leaked into selection mode")
        XCTAssertFalse(app.searchFields.firstMatch.exists && app.searchFields.firstMatch.isHittable,
                       "Search field stayed active/hittable in selection mode")

        let window: XCUIElement = app.windows.firstMatch
        let windowFrame: CGRect = window.frame

        func snapshotVisibleTileFrames() -> [CGRect] {
            var out: [CGRect] = []
            if let root = try? app.snapshot() {
                var stack: [XCUIElementSnapshot] = [root]
                while let node = stack.popLast() {
                    if node.identifier == "moments.photo",
                       node.frame.minY > 140,
                       node.frame.maxY < windowFrame.height - 120 {
                        out.append(node.frame)
                    }
                    stack.append(contentsOf: node.children)
                }
            }
            return out.sorted { lhs, rhs in
                if abs(lhs.minY - rhs.minY) > 10 {
                    return lhs.minY < rhs.minY
                }
                return lhs.minX < rhs.minX
            }
        }

        func dragNoPause(from start: CGPoint, to end: CGPoint, steps: Int = 14) throws {
            let points: [CGPoint] = (0...steps).map { idx in
                let t = CGFloat(idx) / CGFloat(steps)
                return CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
            }
            try PhoneTouchSynth.playFingers([points], starts: [0], step: 1.0 / 60.0)
        }

        func selectedCount() -> Int {
            let digits = countLabel.label.components(separatedBy: CharacterSet.decimalDigits.inverted).joined()
            return Int(digits) ?? 0
        }

        // M1: No-pause horizontal right drag across the first row of 3 tiles
        // must select all 3 without switching tabs to Chapters.
        let initialTiles: [CGRect] = snapshotVisibleTileFrames()
        XCTAssertGreaterThanOrEqual(initialTiles.count, 3, "expected at least 3 visible tiles in a row")
        let rowStart: CGRect = initialTiles[0]
        let rowEnd: CGRect = initialTiles[2]
        try dragNoPause(
            from: CGPoint(x: rowStart.midX, y: rowStart.midY),
            to: CGPoint(x: rowEnd.midX, y: rowEnd.midY),
            steps: 10
        )
        settle(0.35)

        XCTAssertNil(find("writing.back", timeout: 0.4), "horizontal slide-select opened WritingPage")
        XCTAssertNil(find("chapters.card", timeout: 0.4), "no-pause right slide-select switched to Chapters tab")
        XCTAssertEqual(selectedCount(), 3, "no-pause right drag across row 0 should select 3 photos")
        XCTAssertTrue(favButton.isEnabled, "Favorite stayed disabled after slide-select")
        XCTAssertTrue(shareButton.isEnabled, "Share stayed disabled after slide-select")

        // M1: Swiping right directly on the floating bottom batch bar must not switch tabs.
        let barFrame: CGRect = selectionBar.frame
        try dragNoPause(
            from: CGPoint(x: barFrame.minX + 36, y: barFrame.midY),
            to: CGPoint(x: barFrame.maxX - 36, y: barFrame.midY),
            steps: 10
        )
        settle(0.35)
        XCTAssertNil(find("chapters.card", timeout: 0.4), "swiping right on the bottom batch bar switched to Chapters tab")
        XCTAssertTrue(selectionBar.exists, "selection bar disappeared after swiping on it")

        // M3: Toggle Show Selected, then slowly drag tile 0 -> tile 1 to deselect;
        // must remain in Show Selected with 1 photo left (no reloadData cascade).
        showSelectedButton.tap()
        settle(0.35)
        XCTAssertTrue(showSelectedButton.isSelected, "Show Selected did not activate")
        let selectedTiles: [CGRect] = snapshotVisibleTileFrames()
        XCTAssertEqual(selectedTiles.count, 3, "Show Selected should display the 3 selected photos")
        try dragNoPause(
            from: CGPoint(x: selectedTiles[0].midX, y: selectedTiles[0].midY),
            to: CGPoint(x: selectedTiles[1].midX, y: selectedTiles[1].midY),
            steps: 24
        )
        settle(0.35)
        XCTAssertTrue(showSelectedButton.isSelected, "dragging to deselect inside Show Selected unexpectedly exited Show Selected")
        XCTAssertEqual(selectedCount(), 1, "dragging tile 0 -> tile 1 in Show Selected should leave 1 photo selected")
        XCTAssertEqual(snapshotVisibleTileFrames().count, 3, "Show Selected tiles should stay in place for backtracking")

        showSelectedButton.tap()
        settle(0.35)
        XCTAssertFalse(showSelectedButton.isSelected, "Show Selected did not return to all photos")

        // Batch favorite and unfavorite.
        favButton.tap()
        settle(0.3)
        favButton.tap()
        settle(0.3)

        // Vertical swipe still scrolls while selecting.
        let grid: XCUIElement = expect("moments.grid", "the Moments grid is missing")
        let beforeScrollTop: CGFloat = try XCTUnwrap(snapshotVisibleTileFrames().first?.minY)
        let firstPhotoBefore: XCUIElement = app.descendants(matching: .any).matching(identifier: "moments.photo").firstMatch
        let trackedBefore: CGFloat = firstPhotoBefore.frame.minY
        grid.swipeUp(velocity: .slow)
        settle(0.45)
        XCTAssertNil(find("writing.back", timeout: 0.35), "vertical scroll in selection mode opened a photo")
        XCTAssertLessThan(firstPhotoBefore.frame.minY, min(trackedBefore, beforeScrollTop) - 20, "vertical scroll stopped working in selection mode")

        // Exit selection mode and confirm Settings, Search, and normal tap return.
        doneButton.tap()
        XCTAssertTrue(doneButton.waitForNonExistence(timeout: timeout), "Selection mode did not exit")
        expect("moments.select.enter", "Select button did not return after exiting selection mode")
        expect("settings.open", "Settings button did not return after exiting selection mode")
        XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: timeout), "Search field did not return after exiting selection mode")
        settle(0.25)
        expect("moments.photo", "Moments tile missing after exiting selection mode")
        // After scrolling up in selection mode, the first tile can sit partially
        // behind the restored NavigationBar + SearchField; tap a mid-screen tile.
        centerPhoto().tap()
        expect("writing.back", "normal tap did not open WritingPage after exiting selection mode")
    }

    /// M2, M4, M6 regressions on real touch paths:
    /// - M4: trailing-edge drag starting on a selected tile preserves deselect polarity.
    /// - M2: Select All + scrolling deep + first tap deselects an offscreen tile immediately.
    /// - M6: a sloppy staggered pinch (1st finger drifts sideways before 2nd lands)
    ///   still switches column tier and leaves zero stray picked photos.
    func testSelectionModeOffscreenDeselectPolarityAndStaggeredPinch() throws {
        XCTAssertTrue(PhoneTouchSynth.isAvailable, "this Xcode's XCTest cannot synthesize touches")
        launch(more: ["-MomentsPhoneBulkPhotos", "45"])
        XCTAssertTrue(openTab("tab.moments"), "the tab bar has no Moments tab")
        expect("moments.photo", "Moments photo grid tile is missing")
        settle(0.35)

        expect("moments.select.enter", "Moments Select button is missing").tap()
        let countLabel: XCUIElement = expect("moments.select.count", "Selection count label is missing")
        let toggleAllButton: XCUIElement = expect("moments.select.toggleAll", "Select All button is missing")
        let grid: XCUIElement = expect("moments.grid", "Moments grid is missing")
        let windowFrame: CGRect = app.windows.firstMatch.frame

        func snapshotVisibleTileFrames() -> [CGRect] {
            var out: [CGRect] = []
            if let root = try? app.snapshot() {
                var stack: [XCUIElementSnapshot] = [root]
                while let node = stack.popLast() {
                    if node.identifier == "moments.photo",
                       node.frame.minY > 140,
                       node.frame.maxY < windowFrame.height - 120 {
                        out.append(node.frame)
                    }
                    stack.append(contentsOf: node.children)
                }
            }
            return out.sorted { lhs, rhs in
                if abs(lhs.minY - rhs.minY) > 10 {
                    return lhs.minY < rhs.minY
                }
                return lhs.minX < rhs.minX
            }
        }

        func selectedCount() -> Int {
            let digits = countLabel.label.components(separatedBy: CharacterSet.decimalDigits.inverted).joined()
            return Int(digits) ?? 0
        }

        func tapPoint(_ pt: CGPoint) throws {
            try PhoneTouchSynth.playFingers([[pt, pt]], starts: [0], step: 1.0 / 60.0)
        }

        // M4: Select tile 0, then drag from tile 0's trailing edge (maxX - 8)
        // across to tile 2 -> must deselect to 0, never invert to 3.
        let rowTiles: [CGRect] = snapshotVisibleTileFrames()
        XCTAssertGreaterThanOrEqual(rowTiles.count, 3)
        try tapPoint(CGPoint(x: rowTiles[0].midX, y: rowTiles[0].midY))
        settle(0.25)
        XCTAssertEqual(selectedCount(), 1, "tapping tile 0 did not select it")

        let trailingStart = CGPoint(x: rowTiles[0].maxX - 8, y: rowTiles[0].midY)
        let trailingEnd = CGPoint(x: rowTiles[2].midX, y: rowTiles[2].midY)
        let trailingPath: [CGPoint] = (0...16).map { idx in
            let t = CGFloat(idx) / 16.0
            return CGPoint(
                x: trailingStart.x + (trailingEnd.x - trailingStart.x) * t,
                y: trailingStart.y + (trailingEnd.y - trailingStart.y) * t
            )
        }
        try PhoneTouchSynth.playFingers([trailingPath], starts: [0], step: 1.0 / 60.0)
        settle(0.35)
        XCTAssertEqual(selectedCount(), 0, "trailing-edge drag on selected tile 0 inverted polarity instead of deselecting")

        // M2: Select All, scroll down two screens, tap an initially offscreen tile
        // once -> first tap must decrement selectedCount immediately.
        toggleAllButton.tap()
        settle(0.35)
        let allCount: Int = selectedCount()
        XCTAssertGreaterThanOrEqual(allCount, 45, "Select All did not select the synthetic library")

        grid.swipeUp(velocity: .fast)
        settle(0.35)
        grid.swipeUp(velocity: .fast)
        settle(0.45)

        let deepTiles: [CGRect] = snapshotVisibleTileFrames()
        let deepTarget: CGRect = try XCTUnwrap(deepTiles.last, "no visible tiles after scrolling down")
        try tapPoint(CGPoint(x: deepTarget.midX, y: deepTarget.midY))
        settle(0.35)
        XCTAssertEqual(selectedCount(), allCount - 1, "first tap on an offscreen selected tile was swallowed")

        // M6: Deselect All, pinch to 5 columns, then play a sloppy staggered
        // pinch where finger 1 drifts 22 pt right before finger 2 lands and spreads 5 -> 3.
        toggleAllButton.tap()
        settle(0.25)
        if selectedCount() > 0 {
            toggleAllButton.tap()
            settle(0.25)
        }
        XCTAssertEqual(selectedCount(), 0)

        // Pinch 3 -> 5 slowly right on the center of the grid (velocity < 0.6/s
        // so it settles cleanly on 5 columns without flicking on to 9).
        let center = CGPoint(x: windowFrame.midX, y: windowFrame.midY)
        let setupSteps = 45
        var setupF1: [CGPoint] = []
        var setupF2: [CGPoint] = []
        for i in 0...setupSteps {
            let t = CGFloat(i) / CGFloat(setupSteps)
            let halfDist: CGFloat = 100 - 35 * t // 200 pt -> 130 pt (scale 0.65 -> 5 columns)
            setupF1.append(CGPoint(x: center.x - halfDist, y: center.y))
            setupF2.append(CGPoint(x: center.x + halfDist, y: center.y))
        }
        try PhoneTouchSynth.playFingers([setupF1, setupF2], starts: [0, 0], step: 1.0 / 60.0)
        settle(0.75)
        XCTAssertEqual(grid.value as? String, "5", "setup pinch did not reach 5 columns")
        XCTAssertEqual(selectedCount(), 0, "setup pinch left stray selected photos behind")

        let driftSteps = 8
        let pinchSteps = 45
        var firstFinger: [CGPoint] = []
        var secondFinger: [CGPoint] = []
        let f1Start = CGPoint(x: center.x - 45, y: center.y)
        // Finger 1 drifts 22 pt right before finger 2 lands.
        for i in 0..<driftSteps {
            let t = CGFloat(i) / CGFloat(driftSteps)
            firstFinger.append(CGPoint(x: f1Start.x + 22 * t, y: f1Start.y))
        }
        let driftedF1 = CGPoint(x: f1Start.x + 22, y: f1Start.y)
        let f2Start = CGPoint(x: center.x + 45, y: center.y)
        // Spread from 68 pt -> 114 pt (scale 1.68 -> 3 columns).
        for i in 0...pinchSteps {
            let t = CGFloat(i) / CGFloat(pinchSteps)
            firstFinger.append(CGPoint(x: driftedF1.x - 23 * t, y: driftedF1.y))
            secondFinger.append(CGPoint(x: f2Start.x + 23 * t, y: f2Start.y))
        }
        try PhoneTouchSynth.playFingers(
            [firstFinger, secondFinger],
            starts: [0, Double(driftSteps) / 60.0],
            step: 1.0 / 60.0
        )
        settle(0.85)
        XCTAssertEqual(grid.value as? String, "3", "staggered pinch while selecting was blocked by slide-select")
        XCTAssertEqual(selectedCount(), 0, "staggered pinch left stray selected photos behind")

        // R2-M1: A completed one-finger slide-select (finger lifted) followed
        // 0.15 s later by a two-finger pinch 3 -> 5 must preserve all 3 selected photos.
        let r2RowTiles: [CGRect] = snapshotVisibleTileFrames()
        XCTAssertGreaterThanOrEqual(r2RowTiles.count, 3)
        let dragSteps = 12 // 0.20 s
        let r2DragPoints: [CGPoint] = (0...dragSteps).map { idx in
            let t = CGFloat(idx) / CGFloat(dragSteps)
            return CGPoint(
                x: r2RowTiles[0].midX + (r2RowTiles[2].midX - r2RowTiles[0].midX) * t,
                y: r2RowTiles[0].midY
            )
        }
        let r2PinchStart: TimeInterval = Double(dragSteps) / 60.0 + 0.15
        try PhoneTouchSynth.playFingers(
            [r2DragPoints, setupF1, setupF2],
            starts: [0, r2PinchStart, r2PinchStart],
            step: 1.0 / 60.0
        )
        settle(0.75)
        XCTAssertEqual(grid.value as? String, "5", "pinch 0.15 s after slide-select did not reach 5 columns")
        XCTAssertEqual(selectedCount(), 3, "pinch 0.15 s after lifting slide-select wiped out the 3 selected photos")
    }

    /// R3 Reduce Motion & Search-to-Select regressions (P2-8 option B, aligned
    /// with Apple Photos):
    /// - P1-3: under Reduce Motion, pinching 3 -> 5 -> 9 -> 3 and tapping 9 -> 5
    ///   steps directly across tiers without opening a photo.
    /// - P2-8 + P2-3: entering selection mode from an active search keeps the
    ///   search query and filtered results, hides the search field and keyboard,
    ///   scopes Select All and Show Selected to the search results, fades in the
    ///   selection bar without overlapping the TabBar, and exiting selection mode
    ///   returns to the original search results with the search query preserved
    ///   and the keyboard dismissed.
    /// - P3: single-tapping an opened photo hides and restores chrome cleanly
    ///   under Reduce Motion.
    func testReduceMotionPinchSelectionSearchResetAndChromeToggle() {
        launch(more: ["-MomentsPhoneBulkPhotos", "45", "-MomentsUITestReduceMotion"])
        XCTAssertTrue(openTab("tab.moments"), "the tab bar has no Moments tab")
        let grid: XCUIElement = expect("moments.grid", "the Moments grid is missing")
        expect("moments.photo", "Moments photo grid tile is missing")
        XCTAssertEqual(columns(of: grid), 3, "the grid starts at three columns")

        // P1-3: pinch 3 -> 5 -> 9, tap 9 -> 5, spread 5 -> 3 under Reduce Motion.
        pinchMiddle(withScale: 0.6, velocity: -0.5)
        XCTAssertTrue(waitForColumns(5, of: grid), "Reduce Motion pinch did not step from 3 to 5 columns")
        pinchMiddle(withScale: 0.5, velocity: -0.5)
        XCTAssertTrue(waitForColumns(9, of: grid), "Reduce Motion pinch did not step from 5 to 9 columns")
        XCTAssertNil(find("writing.back", timeout: 0.6), "Reduce Motion pinch opened a photo")

        settle(0.4)
        centerPhoto().tap()
        XCTAssertTrue(waitForColumns(5, of: grid), "Reduce Motion 9-column tap did not step to 5 columns")
        XCTAssertNil(find("writing.back", timeout: 0.6), "Reduce Motion 9-column tap opened a photo")

        pinchMiddle(withScale: 1.8, velocity: 0.5)
        XCTAssertTrue(waitForColumns(3, of: grid), "Reduce Motion spread did not return from 5 to 3 columns")

        // P2-8 (option B) + P2-3: typing a real search query filters the Moments
        // grid; tapping Select keeps the search results and scopes multi-select
        // to them, dismisses the keyboard and hides the search field, fades in
        // the selection bar without overlapping the TabBar, and exiting returns
        // to the original search results with the query preserved.
        assertSearchSelectionOptionB(reduceMotion: true)

        // P3: open photo and single-tap toggles chrome cleanly under Reduce Motion.
        settle(0.3)
        centerPhoto().tap()
        let writingBack: XCUIElement = expect("writing.back", "tapping Moments photo did not open WritingPage")
        settle(0.4)
        let window: XCUIElement = app.windows.firstMatch
        let mid = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        mid.tap()
        settle(0.4)
        XCTAssertFalse(writingBack.isHittable, "single tap under Reduce Motion did not hide viewer chrome")
        mid.tap()
        settle(0.4)
        XCTAssertTrue(writingBack.waitForExistence(timeout: timeout) && writingBack.isHittable,
                      "second single tap under Reduce Motion did not restore viewer chrome")
        writingBack.tap()
        expectRootTitle(for: "tab.moments", "Moments did not return after closing WritingPage")
    }

    /// P2-8 (option B) under standard motion: entering Select from search results
    /// keeps the query and filtered grid, supports Select All / Show Selected /
    /// batch Favorite on the search subset, and exiting returns to the preserved
    /// search results with the keyboard down.
    func testSearchSelectionPreservesQueryAndResults() {
        launch(more: ["-MomentsPhoneBulkPhotos", "45"])
        XCTAssertTrue(openTab("tab.moments"), "the tab bar has no Moments tab")
        expect("moments.grid", "the Moments grid is missing")
        expect("moments.photo", "Moments photo grid tile is missing")

        assertSearchSelectionOptionB(reduceMotion: false)
    }

    private func assertSearchSelectionOptionB(
        reduceMotion: Bool
    ) {
        func numericCount(from text: String) -> Int {
            let digits = text.components(separatedBy: CharacterSet.decimalDigits.inverted).joined()
            return Int(digits) ?? 0
        }

        let sectionHeaders = app.descendants(matching: .any).matching(identifier: "moments.section.header")
        let photoTiles = app.descendants(matching: .any).matching(identifier: "moments.photo")
        let initialSectionCount: Int = sectionHeaders.count
        XCTAssertGreaterThan(initialSectionCount, 1, "expected multiple synthetic Moments sections before searching")

        let searchField: XCUIElement = app.searchFields.firstMatch
        XCTAssertTrue(searchField.waitForExistence(timeout: timeout), "Search field is missing")
        searchField.tap()
        searchField.typeText("journeyC")
        let filteredDeadline = Date().addingTimeInterval(timeout)
        while Date() < filteredDeadline {
            if sectionHeaders.count == 1 {
                break
            }
            settle(0.15)
        }
        XCTAssertEqual(
            sectionHeaders.count,
            1,
            "typing 'journeyC' did not filter the Moments grid to 1 section (got \(sectionHeaders.count))"
        )
        let filteredPhotoCount: Int = photoTiles.count
        XCTAssertGreaterThan(filteredPhotoCount, 0, "filtered search results should contain matching photos")
        XCTAssertLessThan(filteredPhotoCount, 45, "filtered search results should be a strict subset of the library")

        expect("moments.select.enter", "Select button is missing while searching").tap()
        let selectionBar: XCUIElement = expect(
            "moments.select.bar",
            reduceMotion
                ? "Selection bar did not appear under Reduce Motion"
                : "Selection bar did not appear"
        )
        let selectionCountLabel: XCUIElement = expect("moments.select.count", "Selection count label is missing")
        let toggleAllButton: XCUIElement = expect("moments.select.toggleAll", "Select All button is missing")
        XCTAssertFalse(
            searchField.exists && searchField.isHittable,
            "Search field remained hittable after entering selection mode"
        )
        XCTAssertEqual(app.keyboards.count, 0, "keyboard stayed up after entering selection mode from search")
        settle(0.35)
        XCTAssertEqual(
            sectionHeaders.count,
            1,
            "entering selection mode dropped the active search filter (sections=\(sectionHeaders.count))"
        )

        // Select All must scope strictly to the filtered search results, not the full library.
        toggleAllButton.tap()
        settle(0.25)
        let selectAllFilteredCount: Int = numericCount(from: selectionCountLabel.label)
        XCTAssertGreaterThan(selectAllFilteredCount, 0, "Select All in search selection did not select filtered results")
        XCTAssertLessThan(selectAllFilteredCount, 45, "Select All in search selection selected the full library instead of filtered subset")
        toggleAllButton.tap()
        settle(0.25)
        XCTAssertEqual(numericCount(from: selectionCountLabel.label), 0, "Deselect All did not clear selection")

        // Select one photo in the search results, toggle Show Selected, and toggle Favorite.
        centerPhoto().tap()
        settle(0.25)
        XCTAssertEqual(numericCount(from: selectionCountLabel.label), 1, "tapping a search result photo did not select it")

        let showSelectedButton: XCUIElement = expect("moments.select.showSelected", "Show Selected button is missing")
        showSelectedButton.tap()
        settle(0.25)
        XCTAssertTrue(showSelectedButton.isSelected, "Show Selected did not activate")
        showSelectedButton.tap()
        settle(0.25)
        XCTAssertFalse(showSelectedButton.isSelected, "Show Selected did not deactivate")
        XCTAssertEqual(
            sectionHeaders.count,
            1,
            "deactivating Show Selected did not return to the filtered search section"
        )

        let favButton: XCUIElement = expect("moments.select.favorite", "Batch Favorite button is missing")
        XCTAssertTrue(favButton.isEnabled, "Favorite stayed disabled with 1 search result selected")
        favButton.tap()
        settle(0.25)
        favButton.tap()
        settle(0.25)
        XCTAssertEqual(
            sectionHeaders.count,
            1,
            "batch favorite inside search selection lost the search filter"
        )

        let doneButton: XCUIElement = expect("moments.select.done", "Close selection button is missing")
        doneButton.tap()
        XCTAssertTrue(doneButton.waitForNonExistence(timeout: timeout), "Selection mode did not exit")
        XCTAssertTrue(selectionBar.waitForNonExistence(timeout: timeout), "Selection bar did not disappear on exit")
        expect("moments.select.enter", "Select button did not return after exiting selection mode")
        XCTAssertTrue(searchField.waitForExistence(timeout: timeout), "Search field did not return after exiting selection mode")
        let returnedSearchValue: String = (searchField.value as? String) ?? ""
        XCTAssertTrue(
            returnedSearchValue.localizedCaseInsensitiveContains("journeyC"),
            "search text '\(returnedSearchValue)' was not preserved after exiting selection mode"
        )
        XCTAssertEqual(app.keyboards.count, 0, "keyboard unexpectedly opened after exiting selection mode")
        XCTAssertEqual(
            sectionHeaders.count,
            1,
            "Moments grid did not stay on search results after exiting selection mode"
        )

        // Clearing the restored search query returns cleanly to the full library.
        let clearButton: XCUIElement = searchField.buttons.firstMatch
        if clearButton.waitForExistence(timeout: 2), clearButton.isHittable {
            clearButton.tap()
        } else {
            searchField.tap()
            let cancelButton: XCUIElement = app.buttons["Cancel"].firstMatch
            if cancelButton.waitForExistence(timeout: 2), cancelButton.isHittable {
                cancelButton.tap()
            }
        }
        let restoreDeadline = Date().addingTimeInterval(timeout)
        while Date() < restoreDeadline {
            if sectionHeaders.count >= initialSectionCount {
                break
            }
            settle(0.15)
        }
        XCTAssertGreaterThanOrEqual(
            sectionHeaders.count,
            initialSectionCount,
            "clearing the preserved search did not restore the full library (sections=\(sectionHeaders.count), expected>=\(initialSectionCount))"
        )
    }
}
