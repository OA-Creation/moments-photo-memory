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
}
