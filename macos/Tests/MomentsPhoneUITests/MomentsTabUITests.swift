import XCTest

/// UI tests for the iPhone Moments tab (stage 3 · tab 3): section headers,
/// 3-column photo grid, filter sheet, empty states, and navigation to
/// `WritingPage` and `ChapterReadPage`.
final class MomentsTabUITests: PhoneUITestCase {
    func testMomentsTabShowsGridFilterAndOpensPhotoAndChapter() {
        launch()
        XCTAssertTrue(openTab("tab.moments"), "the tab bar has no Moments tab")

        expect("moments.title", "Moments hero title is missing")
        expect("moments.count", "Moments photo count label is missing")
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
            expect("moments.title", "a swipe to the left on the last tab left Moments")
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
        expect("moments.title", "Moments did not come back after closing the photo")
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
        let tracked: XCUIElement = centerPhoto()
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
    /// fingers (it moves only sideways, into its column in the new tier, as
    /// in Photos; maple 2026-12-12).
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
        held.pinch(withScale: 0.72, velocity: -0.4)
        XCTAssertTrue(waitForColumns(5, of: grid), "closing two fingers slowly did not settle on five a row")
        settle(0.6)
        held = photo(labelled: label)
        XCTAssertTrue(held.exists, "the photo under the fingers left the screen (3 to 5)")
        XCTAssertEqual(held.frame.midY, fingersY, accuracy: held.frame.height * 0.6, "the photo under the fingers moved away from them (3 to 5)")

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
    /// tier (maple 2026-12-12) opens nothing and keeps the app running. The
    /// system's hitch metric records on a device; the simulator leaves it
    /// empty.
    func testPinchingALargeLibraryHitchMetric() {
        launch(more: ["-MomentsPhoneBulkPhotos", "4000"])
        XCTAssertTrue(openTab("tab.moments"), "the tab bar has no Moments tab")
        let grid: XCUIElement = expect("moments.grid", "the Moments grid is missing", timeout: 60)
        expect("moments.photo", "Moments photo grid tile is missing")
        for _ in 0..<4 {
            app.windows.firstMatch.swipeUp(velocity: .fast)
        }
        settle(1.5)
        let options = XCTMeasureOptions()
        options.iterationCount = 3
        measure(metrics: [XCTHitchMetric(application: app)], options: options) {
            pinchMiddle(withScale: 0.45, velocity: -1)
            pinchMiddle(withScale: 0.6, velocity: -1)
            pinchMiddle(withScale: 2.4, velocity: 1)
            pinchMiddle(withScale: 2.4, velocity: 1)
            pinchMiddle(withScale: 0.4, velocity: -1)
        }
        XCTAssertNil(find("writing.back", timeout: 0.5), "pinching opened a photo")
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
        let window: CGRect = app.windows.firstMatch.frame
        let middle = CGPoint(x: window.midX, y: window.midY)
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

        let title: XCUIElement = expect("moments.title", "Moments title is missing")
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
}
