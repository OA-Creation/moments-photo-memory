import SwiftUI
import XCTest
import MomentsCore
@testable import Moments

@MainActor
final class LibraryGridInteractionTests: XCTestCase {
    private let order = ["a", "b", "c", "d", "e"]

    func testSecondClickDeselects() {
        let selection = SelectionModel()
        selection.click("b", order: order)
        XCTAssertEqual(selection.selectedItemIDs, ["b"])
        selection.click("b", order: order)
        XCTAssertTrue(selection.selectedItemIDs.isEmpty)
        XCTAssertNil(selection.focusedItemID)
    }

    func testPlainClickReplacesAMultipleSelection() {
        let selection = SelectionModel()
        selection.click("a", order: order)
        selection.click("c", command: true, order: order)
        XCTAssertEqual(selection.selectedItemIDs, ["a", "c"])
        // Like Finder: a plain click on one of several selected photos keeps only it.
        selection.click("c", order: order)
        XCTAssertEqual(selection.selectedItemIDs, ["c"])
    }

    func testCommandClickTogglesOne() {
        let selection = SelectionModel()
        selection.click("a", order: order)
        selection.click("d", command: true, order: order)
        selection.click("a", command: true, order: order)
        XCTAssertEqual(selection.selectedItemIDs, ["d"])
    }

    func testShiftClickSelectsTheRangeFromTheAnchor() {
        let selection = SelectionModel()
        selection.click("b", order: order)
        selection.click("d", shift: true, order: order)
        XCTAssertEqual(selection.selectedItemIDs, ["b", "c", "d"])
        XCTAssertEqual(selection.focusedItemID, "d")
        // The anchor stays at b, so a second Shift-click goes back from there.
        selection.click("a", shift: true, order: order)
        XCTAssertEqual(selection.selectedItemIDs, ["a", "b", "c", "d"])
    }

    func testShiftClickWithoutAVisibleAnchorAddsThePhoto() {
        let selection = SelectionModel()
        selection.click("d", order: order)
        // d is filtered out of view; Shift-click must not fall back to a plain click.
        selection.click("b", shift: true, order: ["a", "b", "c"])
        XCTAssertEqual(selection.selectedItemIDs, ["b", "d"])
        selection.click("b", shift: true, order: ["a", "b", "c"])
        XCTAssertEqual(selection.selectedItemIDs, ["b", "d"], "Shift-clicking the anchor must not deselect it")
    }

    func testClearForgetsTheAnchor() {
        let selection = SelectionModel()
        selection.click("b", order: order)
        selection.clear()
        selection.click("d", shift: true, order: order)
        XCTAssertEqual(selection.selectedItemIDs, ["d"])
    }

    func testOpenViewerKeepsThePagingOrder() {
        let selection = SelectionModel()
        selection.openViewer("c", in: order)
        XCTAssertEqual(selection.viewerRequest, ViewerRequest(itemIDs: order, itemID: "c"))
        selection.openViewer("z", in: [])
        XCTAssertEqual(selection.viewerRequest?.itemIDs, ["z"])
    }

    // Two sections: 7 photos in 3 columns (rows abc / def / g), then 2 photos.
    private let sections = [["a", "b", "c", "d", "e", "f", "g"], ["h", "i"]]

    func testArrowsStartAtTheFirstPhoto() {
        XCTAssertEqual(LibraryGridNavigation.move(from: nil, .down, sections: sections, columns: 3), "a")
    }

    func testLeftAndRightCrossSections() {
        XCTAssertEqual(LibraryGridNavigation.move(from: "g", .right, sections: sections, columns: 3), "h")
        XCTAssertEqual(LibraryGridNavigation.move(from: "h", .left, sections: sections, columns: 3), "g")
        XCTAssertEqual(LibraryGridNavigation.move(from: "a", .left, sections: sections, columns: 3), "a")
        XCTAssertEqual(LibraryGridNavigation.move(from: "i", .right, sections: sections, columns: 3), "i")
    }

    func testDownKeepsTheColumn() {
        XCTAssertEqual(LibraryGridNavigation.move(from: "b", .down, sections: sections, columns: 3), "e")
        // e's column has no photo in the short last row: go to its last photo.
        XCTAssertEqual(LibraryGridNavigation.move(from: "e", .down, sections: sections, columns: 3), "g")
        // From the last row into the next section, same column where it exists.
        XCTAssertEqual(LibraryGridNavigation.move(from: "g", .down, sections: sections, columns: 3), "h")
        XCTAssertEqual(LibraryGridNavigation.move(from: "i", .down, sections: sections, columns: 3), "i")
    }

    /// Two empty places first (rows ··a / bcd / efg), as a pinch leaves them.
    func testUpAndDownCountTheEmptyPlacesAPinchLeft() {
        func move(_ id: String, _ direction: LibraryGridNavigation.Direction) -> String? {
            LibraryGridNavigation.move(from: id, direction, sections: sections, columns: 3, lead: (firstID: "a", blanks: 2))
        }
        XCTAssertEqual(move("a", .down), "d")
        XCTAssertEqual(move("d", .up), "a")
        XCTAssertEqual(move("b", .up), "a", "above b is an empty place")
        XCTAssertEqual(move("f", .down), "i")
        XCTAssertEqual(move("i", .up), "f")
        XCTAssertEqual(move("g", .down), "i")
    }

    @MainActor
    func testALeadGoesWithAnotherListButNotWithNewPhotos() {
        let state = LibraryViewState()
        func show(_ ids: [String], scope: String? = nil) {
            state.setGridSections([ids], orderedItemIDs: ids, viewerItemIDs: ids, scope: scope)
        }
        show(["a", "b"])
        let lead = GridLead(sectionID: "s", columns: 6, blanks: 2)
        state.setGrid(columns: 6, lead: lead)
        show(["a", "b", "c"])
        XCTAssertEqual(state.gridLead, lead)
        show(["a"], scope: "Ana")
        XCTAssertNil(state.gridLead)
    }

    func testALeadGoesWhenThePhotosPerRowChange() {
        let state = LibraryViewState()
        let lead = GridLead(sectionID: "a", columns: 6, blanks: 2)
        state.setGrid(columns: 6, lead: lead)
        XCTAssertEqual(state.gridLead, lead)
        state.gridColumns = 5
        XCTAssertNil(state.gridLead)
    }

    func testUpGoesToThePreviousSectionsLastRow() {
        XCTAssertEqual(LibraryGridNavigation.move(from: "e", .up, sections: sections, columns: 3), "b")
        XCTAssertEqual(LibraryGridNavigation.move(from: "h", .up, sections: sections, columns: 3), "g")
        XCTAssertEqual(LibraryGridNavigation.move(from: "i", .up, sections: sections, columns: 3), "g")
        XCTAssertEqual(LibraryGridNavigation.move(from: "a", .up, sections: sections, columns: 3), "a")
    }

    /// The smallest window has room for 3 to 8 photos per row; wider ones
    /// for more, toward small photos.
    func testStepsGrowWithTheWindow() {
        XCTAssertEqual(LibraryThumbnailSize.steps(windowWidth: 900), [3, 4, 5, 6, 8])
        XCTAssertEqual(LibraryThumbnailSize.steps(windowWidth: 600), [3, 4, 5, 6, 8])
        XCTAssertEqual(LibraryThumbnailSize.steps(windowWidth: 1111).last, 10)
        XCTAssertEqual(LibraryThumbnailSize.steps(windowWidth: 2560).last, 26)
        XCTAssertEqual(LibraryViewState().gridColumns, LibraryThumbnailSize.defaultColumns)
    }

    /// Resizing keeps the chosen count while the window has room for it, and
    /// caps it at the densest step that fits when it does not.
    func testTheWindowCapsTheChosenCountWithoutChangingIt() {
        XCTAssertEqual(LibraryThumbnailSize.shown(chosen: 4, windowWidth: 900).columns, 4)
        XCTAssertEqual(LibraryThumbnailSize.shown(chosen: 4, windowWidth: 2560).columns, 4)
        XCTAssertEqual(LibraryThumbnailSize.shown(chosen: 18, windowWidth: 2560).columns, 18)
        XCTAssertEqual(LibraryThumbnailSize.shown(chosen: 18, windowWidth: 900).columns, 8)
        // A count that is not a step shows as the nearest one.
        XCTAssertEqual(LibraryThumbnailSize.shown(chosen: 7, windowWidth: 2560).columns, 6)
    }

    func testPlusAndMinusStepFromWhatTheWindowShows() {
        XCTAssertEqual(LibraryThumbnailSize.zoomed(chosen: 4, by: -1, windowWidth: 900), 5)
        XCTAssertEqual(LibraryThumbnailSize.zoomed(chosen: 4, by: 1, windowWidth: 900), 3)
        XCTAssertNil(LibraryThumbnailSize.zoomed(chosen: 3, by: 1, windowWidth: 900))
        XCTAssertNil(LibraryThumbnailSize.zoomed(chosen: 8, by: -1, windowWidth: 900))
        XCTAssertEqual(LibraryThumbnailSize.zoomed(chosen: 8, by: -1, windowWidth: 2560), 10)
        // Capped at 8 in a small window: + goes to 6, − is at the end.
        XCTAssertEqual(LibraryThumbnailSize.zoomed(chosen: 18, by: 1, windowWidth: 900), 6)
        XCTAssertNil(LibraryThumbnailSize.zoomed(chosen: 18, by: -1, windowWidth: 900))
    }

    func testUpToFivePerRowArePrints() {
        XCTAssertFalse(LibraryThumbnailSize(columns: LibraryThumbnailSize.defaultColumns).isCompact)
        XCTAssertFalse(LibraryThumbnailSize(columns: 5).isCompact)
        XCTAssertTrue(LibraryThumbnailSize(columns: 6).isCompact)
    }

    func testTheOldZoomLevelBecomesItsCount() throws {
        let suite = "moments.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(temporaryDefaults(suite))
        defaults.set(0, forKey: LibraryThumbnailSize.legacyLevelKey)
        LibraryThumbnailSize.migrateLegacyLevel(in: defaults)
        XCTAssertEqual(defaults.integer(forKey: LibraryThumbnailSize.storageKey), 8)
        XCTAssertNil(defaults.object(forKey: LibraryThumbnailSize.legacyLevelKey))
        // Once only: a later choice stays.
        defaults.set(12, forKey: LibraryThumbnailSize.storageKey)
        defaults.set(2, forKey: LibraryThumbnailSize.legacyLevelKey)
        LibraryThumbnailSize.migrateLegacyLevel(in: defaults)
        XCTAssertEqual(defaults.integer(forKey: LibraryThumbnailSize.storageKey), 12)
    }

    func testZoomSliderDoesNotWriteWhenValueIsUnchanged() throws {
        let suite = "moments.tests.zoomSlider.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(temporaryDefaults(suite))
        defaults.set(4, forKey: LibraryThumbnailSize.storageKey)

        var bindingWrites = 0
        var didChangeNotifications = 0
        let observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: defaults,
            queue: nil
        ) { _ in
            didChangeNotifications += 1
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let chosenBinding = Binding<Int>(
            get: { defaults.integer(forKey: LibraryThumbnailSize.storageKey) },
            set: { newValue in
                bindingWrites += 1
                defaults.set(newValue, forKey: LibraryThumbnailSize.storageKey)
            }
        )
        // Window width 900 -> steps reversed for slider: [8, 6, 5, 4, 3], chosen 4 is at position 3.
        let steps = LibraryThumbnailSize.steps(windowWidth: 900).reversed().map { $0 }
        let slider = LibraryZoomControl.sliderBinding(steps: steps, position: 3, chosen: chosenBinding)

        // Repeatedly setting values that resolve to the current step (4 columns) must not write.
        for candidate in [3.0, 2.7, 3.4, 3.0, 3.0] {
            slider.wrappedValue = candidate
        }
        XCTAssertEqual(bindingWrites, 0)
        XCTAssertEqual(didChangeNotifications, 0)
        XCTAssertEqual(defaults.integer(forKey: LibraryThumbnailSize.storageKey), 4)

        // Moving across steps writes once per distinct change.
        slider.wrappedValue = 4.0 // -> 3 columns
        slider.wrappedValue = 4.0 // unchanged -> skipped
        slider.wrappedValue = 2.0 // -> 5 columns
        slider.wrappedValue = 0.0 // -> 8 columns
        slider.wrappedValue = -1.0 // clamped to 0 -> 8 columns (unchanged -> skipped)
        XCTAssertEqual(bindingWrites, 3)
        XCTAssertEqual(didChangeNotifications, 3)
        XCTAssertEqual(defaults.integer(forKey: LibraryThumbnailSize.storageKey), 8)
    }

    func testZoomControlCompactsOnlyInNarrowWindows() {
        // 900–1139 pt windows compact the slider, Filter, and Grid-mode picker so Search stays expanded.
        XCTAssertTrue(LibraryZoomControl.isCompactToolbar(forWindowWidth: 900))
        XCTAssertTrue(LibraryZoomControl.isCompactToolbar(forWindowWidth: 1139))
        XCTAssertEqual(LibraryZoomControl.sliderWidth(forWindowWidth: 900), 44)
        XCTAssertTrue(LibraryZoomControl.usesCompactBrowseModeSegments(forWindowWidth: 900, showsZoomControl: true))
        XCTAssertFalse(LibraryZoomControl.usesCompactBrowseModeSegments(forWindowWidth: 900, showsZoomControl: false))
        XCTAssertFalse(LibraryZoomControl.usesPrincipalBrowseMode(forWindowWidth: 900, showsZoomControl: true))
        XCTAssertFalse(LibraryZoomControl.usesPrincipalBrowseMode(forWindowWidth: 900, showsZoomControl: false))

        // 1140+ pt restores the 90 pt slider, full text segments, and .principal in Calendar mode.
        XCTAssertFalse(LibraryZoomControl.isCompactToolbar(forWindowWidth: 0))
        XCTAssertFalse(LibraryZoomControl.isCompactToolbar(forWindowWidth: 1140))
        XCTAssertEqual(LibraryZoomControl.sliderWidth(forWindowWidth: 1140), 90)
        XCTAssertFalse(LibraryZoomControl.usesCompactBrowseModeSegments(forWindowWidth: 1140, showsZoomControl: true))
        XCTAssertTrue(LibraryZoomControl.usesPrincipalBrowseMode(forWindowWidth: 1140, showsZoomControl: false))
        XCTAssertFalse(LibraryZoomControl.usesPrincipalBrowseMode(forWindowWidth: 1140, showsZoomControl: true))

        // Wide Grid windows (1360+ pt, plus unmeasured 0) keep .principal centered beside the 90 pt slider.
        XCTAssertTrue(LibraryZoomControl.usesPrincipalBrowseMode(forWindowWidth: 0, showsZoomControl: true))
        XCTAssertTrue(LibraryZoomControl.usesPrincipalBrowseMode(forWindowWidth: 1360, showsZoomControl: true))
    }
}
