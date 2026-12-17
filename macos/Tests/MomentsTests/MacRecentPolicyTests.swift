import AppKit
import XCTest
@testable import Moments

/// Verifies Batch 5 IA-1b landing rules, single-person Recent visibility,
/// top-level Footprints navigation, and menu availability for the 4-item
/// Mac sidebar (`Recent · Chapters · Moments · Footprints`).
@MainActor
final class MacRecentPolicyTests: XCTestCase {
    func testInitialDestinationOpensRecentWhenPopulatedAndMomentsWhenEmpty() {
        XCTAssertEqual(
            MacRecentPolicy.initialDestination(hasLibraryItems: true, isInitialLoadInProgress: false),
            .recent,
            "A populated library opens on Recent by default"
        )
        XCTAssertEqual(
            MacRecentPolicy.initialDestination(hasLibraryItems: false, isInitialLoadInProgress: true),
            .recent,
            "A large library still hydrating asynchronously must not flash Moments import guide"
        )
        XCTAssertEqual(
            MacRecentPolicy.initialDestination(hasLibraryItems: false, isInitialLoadInProgress: false),
            .library,
            "An empty library opens on Moments with the import guide (Section 5 item 2)"
        )
    }

    func testInitialDestinationRuleIsFlippableFromOneStruct() {
        let alwaysRecent = MacRecentPolicy.Rules(opensMomentsWhenLibraryEmpty: false)
        XCTAssertEqual(
            MacRecentPolicy.initialDestination(hasLibraryItems: false, isInitialLoadInProgress: false, rules: alwaysRecent),
            .recent
        )
        let alwaysMoments = MacRecentPolicy.Rules(defaultLandingPage: .library, opensMomentsWhenLibraryEmpty: true)
        XCTAssertEqual(
            MacRecentPolicy.initialDestination(hasLibraryItems: true, isInitialLoadInProgress: false, rules: alwaysMoments),
            .library
        )
    }

    func testPartnerFeedHiddenWhenNotSharingAndEmptyUnlessRuleFlipped() {
        XCTAssertFalse(
            MacRecentPolicy.showsPartnerFeedSection(isSharingActive: false, hasPartnerActivity: false),
            "Single-person state hides empty partner feed by default (Section 5 item 2)"
        )
        XCTAssertTrue(
            MacRecentPolicy.showsPartnerFeedSection(isSharingActive: true, hasPartnerActivity: false),
            "Active sharing shows the partner feed section even before partner writes arrive"
        )
        XCTAssertTrue(
            MacRecentPolicy.showsPartnerFeedSection(isSharingActive: false, hasPartnerActivity: true),
            "Existing partner activity always surfaces"
        )

        let showWhenSingle = MacRecentPolicy.Rules(hidesEmptyPartnerFeedWhenNotSharing: false)
        XCTAssertTrue(
            MacRecentPolicy.showsPartnerFeedSection(isSharingActive: false, hasPartnerActivity: false, rules: showWhenSingle)
        )
    }

    func testFootprintsTopLevelPageHighlightsSidebarAndRestoresOpenPlaceOnBack() {
        XCTAssertEqual(
            SidebarRowStyle.activeSelection(selection: .recent, isMapOpen: false),
            .recent
        )
        XCTAssertEqual(
            SidebarRowStyle.activeSelection(selection: .footprints, isMapOpen: false),
            .footprints,
            "Top-level Footprints keeps its sidebar row highlighted"
        )
        XCTAssertNil(
            SidebarRowStyle.activeSelection(selection: .footprints, isMapOpen: true),
            "Scoped map overlay clears sidebar selection"
        )

        let model = SelectionModel(initialPage: .footprints)
        XCTAssertNil(model.backTarget, "Top-level Footprints has no Back target")
        model.mapOpenPlaceItemID = "p7"
        model.showInLibrary(["p7", "p8"], title: "Lisbon")
        if let destination = model.requestedDestination {
            model.page = destination
            model.requestedDestination = nil
        }
        XCTAssertEqual(model.page, .library)
        XCTAssertNil(model.mapOpenPlaceItemID)

        let returned = model.goBack()
        XCTAssertEqual(returned, .footprints)
        XCTAssertEqual(model.page, .footprints)
        XCTAssertNil(model.mapScope)
        XCTAssertEqual(model.mapFocusRequest, "p7", "Going back to top-level Footprints restores the open place")
        XCTAssertEqual(model.focusedItemID, "p7")
        XCTAssertNil(model.backTarget, "Top-level Footprints has nothing further to go back to")
    }

    func testFindMenuAvailabilityForRecentAndFootprints() {
        XCTAssertFalse(
            MainWindowMenuAvailability.canFind(
                hasStore: true, isMainWindowActive: true, isViewerOpen: false,
                page: .recent, isMapOpen: false, openTripID: nil,
                isShowingFirstLaunch: false, hasLibraryItems: true
            ),
            "Recent has no search field"
        )
        XCTAssertTrue(
            MainWindowMenuAvailability.canFind(
                hasStore: true, isMainWindowActive: true, isViewerOpen: false,
                page: .footprints, isMapOpen: false, openTripID: nil,
                isShowingFirstLaunch: false, hasLibraryItems: true
            ),
            "Top-level Footprints hosts compactLibraryFilters search field"
        )
    }

    func testQuietEmptyStateSuppressedWhileInitialLoadInProgress() {
        XCTAssertFalse(
            MacRecentPolicy.showsQuietEmptyState(
                hasLoaded: true,
                isInitialLoadInProgress: true,
                showsToday: false,
                showsPartnerFeed: false,
                showsUnwritten: false
            ),
            "Large-library async hydration must never flash the quiet empty state"
        )
        XCTAssertFalse(
            MacRecentPolicy.showsQuietEmptyState(
                hasLoaded: false,
                isInitialLoadInProgress: false,
                showsToday: false,
                showsPartnerFeed: false,
                showsUnwritten: false
            ),
            "Quiet empty state stays hidden before the first section build finishes"
        )
        XCTAssertTrue(
            MacRecentPolicy.showsQuietEmptyState(
                hasLoaded: true,
                isInitialLoadInProgress: false,
                showsToday: false,
                showsPartnerFeed: false,
                showsUnwritten: false
            ),
            "Quiet empty state shows once loaded and every section is empty"
        )
        XCTAssertFalse(
            MacRecentPolicy.showsQuietEmptyState(
                hasLoaded: true,
                isInitialLoadInProgress: false,
                showsToday: false,
                showsPartnerFeed: true,
                showsUnwritten: false
            ),
            "Active partner feed suppresses the quiet empty state"
        )
    }

    func testSectionBuilderExcludesUnassignedTripAndBoundsUnwrittenChapters() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let photos: [MacRecentSectionBuilder.PhotoSummary] = [
            // Unassigned photos must never surface as an unwritten chapter.
            MacRecentSectionBuilder.PhotoSummary(
                id: "u1", localDayKey: "2024-06-10", tripID: TimelineBuilder.unassignedTripID,
                effectiveCaptureDate: base.addingTimeInterval(900), isFavorite: false,
                hasWrittenMemory: false, namedPlace: "Home"
            ),
            // Written-only chapter must be skipped so it does not consume the cap.
            MacRecentSectionBuilder.PhotoSummary(
                id: "w1", localDayKey: "2024-06-09", tripID: "trip-written",
                effectiveCaptureDate: base.addingTimeInterval(800), isFavorite: false,
                hasWrittenMemory: true, namedPlace: "Kyoto"
            ),
            // Three unwritten chapters ordered newest -> oldest; cap at 2.
            MacRecentSectionBuilder.PhotoSummary(
                id: "c1-a", localDayKey: "2024-06-08", tripID: "trip-newest",
                effectiveCaptureDate: base.addingTimeInterval(700), isFavorite: false,
                hasWrittenMemory: false, namedPlace: "Lisbon"
            ),
            MacRecentSectionBuilder.PhotoSummary(
                id: "c2-a", localDayKey: "2023-12-17", tripID: "trip-middle",
                effectiveCaptureDate: base.addingTimeInterval(500), isFavorite: true,
                hasWrittenMemory: false, namedPlace: "Porto"
            ),
            MacRecentSectionBuilder.PhotoSummary(
                id: "c3-a", localDayKey: "2022-01-05", tripID: "trip-oldest",
                effectiveCaptureDate: base.addingTimeInterval(100), isFavorite: false,
                hasWrittenMemory: false, namedPlace: "Faro"
            ),
        ]

        let output = MacRecentSectionBuilder.build(
            photos: photos,
            tripNames: [
                TimelineBuilder.unassignedTripID: "Unsorted memories",
                "trip-written": "Kyoto",
                "trip-newest": "Lisbon",
                "trip-middle": "Porto",
                "trip-oldest": "Faro",
            ],
            dayMemoriesByKey: [:],
            tripMemoriesByID: [:],
            onThisDayMemoryByPhotoID: [:],
            currentYear: 2026,
            month: 12,
            day: 17,
            onThisDayDismissed: false,
            fallbackChapterName: "Chapter",
            maxUnwrittenChapters: 2
        )

        XCTAssertEqual(
            output.unwrittenChapters.map(\.chapterID),
            ["trip-newest", "trip-middle"],
            "Unassigned and fully-written chapters are excluded, and output is bounded newest-first"
        )
        XCTAssertFalse(
            output.unwrittenChapters.contains { $0.chapterID == TimelineBuilder.unassignedTripID },
            "TimelineBuilder.unassignedTripID must never appear in Recent's unwritten strip"
        )
        XCTAssertEqual(
            output.onThisDayEntries.map(\.photoID),
            ["c2-a"],
            "On This Day selects matching month/day photos from earlier years"
        )
    }

    func testLibraryGridFocusResignsSidebarOutlineViewAndTextView() {
        XCTAssertTrue(
            LibraryGridFocus.shouldResignFirstResponder(NSOutlineView()),
            "Sidebar NSOutlineView must resign firstResponder when a grid photo is focused"
        )
        XCTAssertTrue(
            LibraryGridFocus.shouldResignFirstResponder(NSTableView()),
            "Table views must resign firstResponder when a grid photo is focused"
        )
        XCTAssertTrue(
            LibraryGridFocus.shouldResignFirstResponder(NSTextView()),
            "Text views must resign firstResponder when a grid photo is focused"
        )
        XCTAssertFalse(
            LibraryGridFocus.shouldResignFirstResponder(NSView()),
            "Generic views do not need explicit firstResponder resignation"
        )
        XCTAssertFalse(
            LibraryGridFocus.shouldResignFirstResponder(nil)
        )

        XCTAssertEqual(
            LibraryGridFocus.gridKeyAction(
                keyCode: 51, modifiers: [], page: .library,
                hasSelection: true, isViewerOpen: false, hasPendingDeletion: false,
                isEditingText: false, hasSheetOrPopover: false
            ),
            .deleteWithConfirmation
        )
        XCTAssertEqual(
            LibraryGridFocus.gridKeyAction(
                keyCode: 51, modifiers: .function, page: .library,
                hasSelection: true, isViewerOpen: false, hasPendingDeletion: false,
                isEditingText: false, hasSheetOrPopover: false
            ),
            .deleteWithConfirmation,
            "Non-command flags like .function on Delete/Forward Delete still trigger grid delete"
        )
        XCTAssertEqual(
            LibraryGridFocus.gridKeyAction(
                keyCode: 53, modifiers: [], page: .library,
                hasSelection: true, isViewerOpen: false, hasPendingDeletion: false,
                isEditingText: false, hasSheetOrPopover: false
            ),
            .clearSelection
        )
        XCTAssertNil(
            LibraryGridFocus.gridKeyAction(
                keyCode: 51, modifiers: .command, page: .library,
                hasSelection: true, isViewerOpen: false, hasPendingDeletion: false,
                isEditingText: false, hasSheetOrPopover: false
            ),
            "⌘⌫ is handled by DeleteShortcutMonitor, not plain grid Delete"
        )
        XCTAssertNil(
            LibraryGridFocus.gridKeyAction(
                keyCode: 53, modifiers: [], page: .library,
                hasSelection: true, isViewerOpen: false, hasPendingDeletion: false,
                isEditingText: true, hasSheetOrPopover: false
            ),
            "Text editors keep Escape and Delete"
        )
        XCTAssertNil(
            LibraryGridFocus.gridKeyAction(
                keyCode: 53, modifiers: [], page: .library,
                hasSelection: true, isViewerOpen: false, hasPendingDeletion: false,
                isEditingText: false, hasSheetOrPopover: true
            ),
            "Open sheets or popovers keep Escape"
        )
    }

    func testIsSettingsWindowIdentifierIgnoresWindowGroupGenericNames() {
        let mainWindowID = "SwiftUI.WindowGroup<SwiftUI._ConditionalContent<Moments.UnitTestHostWindowHider, SwiftUI.ModifiedContent<Moments.ContentView, Moments.TranslationSettingsOpenerModifier>>>"
        XCTAssertFalse(
            LibraryGridFocus.isSettingsWindowIdentifier(mainWindowID),
            "Main WindowGroup containing TranslationSettingsOpenerModifier must not be treated as Settings"
        )
        XCTAssertTrue(
            LibraryGridFocus.isSettingsWindowIdentifier("com_apple_SwiftUI_Settings_window-1"),
            "SwiftUI Settings scene window must still be recognized as Settings"
        )
        XCTAssertFalse(LibraryGridFocus.isSettingsWindowIdentifier(nil))
    }
}
