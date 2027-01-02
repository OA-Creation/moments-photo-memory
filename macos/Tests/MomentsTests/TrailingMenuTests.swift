import AppKit
import SwiftUI
import XCTest
@testable import Moments

@MainActor
final class TrailingMenuTests: XCTestCase {
    // MARK: - TrailingMenuLayout

    func testTrailingOriginFlippedPositionsRightEdgeFlushAndBelowButton() {
        let buttonBounds = CGRect(x: 0, y: 0, width: 32, height: 28)
        let menuSize = CGSize(width: 220, height: 180)

        let origin = TrailingMenuLayout.popUpOrigin(
            buttonBounds: buttonBounds,
            menuSize: menuSize,
            isFlipped: true,
            layoutDirection: .leftToRight,
            alignment: .trailing,
            gap: 4
        )

        XCTAssertEqual(origin.x, buttonBounds.maxX - menuSize.width)
        XCTAssertEqual(origin.y, buttonBounds.maxY + 4)
        // Right edge of menu equals right edge of button.
        XCTAssertEqual(origin.x + menuSize.width, buttonBounds.maxX)
    }

    func testTrailingOriginUnflippedPositionsRightEdgeFlushAndBelowButton() {
        let buttonBounds = CGRect(x: 0, y: 0, width: 32, height: 28)
        let menuSize = CGSize(width: 220, height: 180)

        let origin = TrailingMenuLayout.popUpOrigin(
            buttonBounds: buttonBounds,
            menuSize: menuSize,
            isFlipped: false,
            layoutDirection: .leftToRight,
            alignment: .trailing,
            gap: 6
        )

        XCTAssertEqual(origin.x, buttonBounds.maxX - menuSize.width)
        // Unflipped AppKit coordinates have +y pointing upward, so below minY is negative.
        XCTAssertEqual(origin.y, buttonBounds.minY - 6)
    }

    func testTrailingOriginRTLExpandsInwardToRight() {
        let buttonBounds = CGRect(x: 0, y: 0, width: 32, height: 28)
        let menuSize = CGSize(width: 200, height: 120)

        let origin = TrailingMenuLayout.popUpOrigin(
            buttonBounds: buttonBounds,
            menuSize: menuSize,
            isFlipped: true,
            layoutDirection: .rightToLeft,
            alignment: .trailing,
            gap: 4
        )

        // In RTL, AppKit treats location.x as the menu's top-right corner.
        XCTAssertEqual(origin.x, buttonBounds.minX + menuSize.width)
        XCTAssertEqual(origin.y, buttonBounds.maxY + 4)
    }

    func testTrailingOriginRespectsWindowLeadingEdgeAndStaysFlushAtRightEdge() {
        let buttonBounds = CGRect(x: 0, y: 0, width: 32, height: 28)
        let menuSize = CGSize(width: 240, height: 160)

        // Button near window right edge (16pt from window maxX, plenty of room on left).
        let nearRightWindow = CGRect(x: -1000, y: 0, width: 1048, height: 700)
        let rightOrigin = TrailingMenuLayout.popUpOrigin(
            buttonBounds: buttonBounds,
            menuSize: menuSize,
            isFlipped: true,
            alignment: .trailing,
            windowBoundsInView: nearRightWindow,
            windowMargin: 12
        )
        XCTAssertEqual(rightOrigin.x, buttonBounds.maxX - menuSize.width)
        XCTAssertLessThanOrEqual(rightOrigin.x + menuSize.width, nearRightWindow.maxX)

        // Button near window left edge: clamps inward so menu never leaves window left edge.
        let nearLeftWindow = CGRect(x: -40, y: 0, width: 900, height: 700)
        let leftOrigin = TrailingMenuLayout.popUpOrigin(
            buttonBounds: buttonBounds,
            menuSize: menuSize,
            isFlipped: true,
            alignment: .trailing,
            windowBoundsInView: nearLeftWindow,
            windowMargin: 12
        )
        XCTAssertEqual(leftOrigin.x, nearLeftWindow.minX + 12)
    }

    func testLeadingClampedShiftsInwardOnlyWhenProtrudingPastWindowRightEdge() {
        let buttonBounds = CGRect(x: 0, y: 0, width: 80, height: 26)
        let menuSize = CGSize(width: 220, height: 140)

        // Plenty of room on the right -> stays leading-aligned at buttonBounds.minX.
        let wideWindow = CGRect(x: -200, y: 0, width: 900, height: 600)
        let normal = TrailingMenuLayout.popUpOrigin(
            buttonBounds: buttonBounds,
            menuSize: menuSize,
            isFlipped: true,
            alignment: .leadingClamped,
            windowBoundsInView: wideWindow,
            windowMargin: 12
        )
        XCTAssertEqual(normal.x, buttonBounds.minX)

        // Near window right edge (only 100pt left from button minX to window maxX) -> clamps inward.
        let tightWindow = CGRect(x: -800, y: 0, width: 900, height: 600)
        let clamped = TrailingMenuLayout.popUpOrigin(
            buttonBounds: buttonBounds,
            menuSize: menuSize,
            isFlipped: true,
            alignment: .leadingClamped,
            windowBoundsInView: tightWindow,
            windowMargin: 12
        )
        XCTAssertEqual(clamped.x, tightWindow.maxX - 12 - menuSize.width)
        XCTAssertEqual(clamped.x + menuSize.width, tightWindow.maxX - 12)
    }

    // MARK: - NSMenu Construction, Submenus, Actions & Identifiers

    func testMakeMenuPreservesIdentifiersStatesSectionHeadersDisabledItemsAndSubmenus() {
        var exported = false
        var merged = false
        var subPicked = false

        let menu = TrailingMenuPresenter.makeMenu(from: [
            .action(title: "Make a Memory Book…", identifier: "trips.exportBook") { exported = true },
            .divider,
            .sectionHeader("Merge with"),
            .action(title: "Morocco August 2026", isSelected: true, identifier: "trips.merge.m1") { merged = true },
            .action(title: "Locked item", isEnabled: false, identifier: "trips.locked") {},
            .submenu(
                title: "More places",
                items: [
                    .action(title: "Casablanca", identifier: "place.casablanca") { subPicked = true },
                ],
                identifier: "menu.places"
            ),
        ])

        XCTAssertFalse(menu.autoenablesItems)
        XCTAssertEqual(menu.items.count, 6)

        XCTAssertEqual(menu.items[0].title, "Make a Memory Book…")
        XCTAssertEqual(menu.items[0].identifier?.rawValue, "trips.exportBook")
        XCTAssertEqual(menu.items[0].accessibilityIdentifier(), "trips.exportBook")
        XCTAssertTrue(menu.items[0].isEnabled)

        XCTAssertTrue(menu.items[1].isSeparatorItem)
        XCTAssertTrue(menu.items[2].isSectionHeader)
        XCTAssertEqual(menu.items[2].title, "Merge with")

        XCTAssertEqual(menu.items[3].state, .on)
        XCTAssertEqual(menu.items[3].identifier?.rawValue, "trips.merge.m1")

        XCTAssertFalse(menu.items[4].isEnabled)
        XCTAssertEqual(menu.items[4].identifier?.rawValue, "trips.locked")

        let submenuItem = menu.items[5]
        XCTAssertEqual(submenuItem.identifier?.rawValue, "menu.places")
        XCTAssertEqual(submenuItem.submenu?.items.count, 1)
        XCTAssertEqual(submenuItem.submenu?.items[0].identifier?.rawValue, "place.casablanca")

        // Verify sizing before popUp works and yields a positive width.
        menu.update()
        XCTAssertGreaterThan(menu.size.width, 0)

        // Verify actions invoke cleanly via AppKit dispatch.
        menu.performActionForItem(at: 0)
        menu.performActionForItem(at: 3)
        submenuItem.submenu?.performActionForItem(at: 0)
        XCTAssertTrue(exported)
        XCTAssertTrue(merged)
        XCTAssertTrue(subPicked)
    }

    func testFindViewLocatesButtonByAccessibilityIdentifierInOffscreenWindow() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        let button = NSButton(title: "More", target: nil, action: nil)
        button.setAccessibilityIdentifier("trips.more")
        button.frame = NSRect(x: 340, y: 240, width: 40, height: 28)
        window.contentView?.addSubview(button)

        let found = TrailingMenuPresenter.findView(identifier: "trips.more", in: window)
        XCTAssertTrue(found === button)
    }

    // MARK: - ClampedPopoverLayout (Center-First + Clamp)

    func testClampedPopoverCentersWhenSpaceIsSufficient() {
        let placement = ClampedPopoverLayout.place(
            triggerCenterX: 500,
            triggerBottomY: 42,
            popoverWidth: 540,
            containerWidth: 1100,
            margin: 16,
            cornerRadius: PaperRadius.panel,
            arrowHalfWidth: 9,
            gap: 4
        )

        XCTAssertEqual(placement.originX, 500 - 270)
        XCTAssertEqual(placement.originY, 46)
        XCTAssertEqual(placement.arrowX, 270)
        XCTAssertEqual(placement.arrowOffsetX, 0)
    }

    func testClampedPopoverShiftsInwardNearRightEdgeWith16ptMarginAndPointsArrowAtTrigger() {
        // Reproduces Chapter detail where Filter sits near top-right of the detail column.
        let containerWidth: CGFloat = 910
        let popoverWidth: CGFloat = 550
        let triggerCenterX: CGFloat = 780

        let placement = ClampedPopoverLayout.place(
            triggerCenterX: triggerCenterX,
            triggerBottomY: 44,
            popoverWidth: popoverWidth,
            containerWidth: containerWidth,
            margin: 16,
            cornerRadius: PaperRadius.panel,
            arrowHalfWidth: 9,
            gap: 4
        )

        // Right edge stays exactly 16pt inside the container.
        XCTAssertEqual(placement.originX, containerWidth - 16 - popoverWidth)
        XCTAssertEqual(placement.originX + popoverWidth, containerWidth - 16)
        // Arrow tip aligns straight with triggerCenterX.
        XCTAssertEqual(placement.originX + placement.arrowX, triggerCenterX)
        XCTAssertEqual(placement.arrowOffsetX, triggerCenterX - (placement.originX + popoverWidth / 2))
    }

    func testClampedPopoverShiftsInwardNearLeftEdgeWith16ptMarginAndPointsArrowAtTrigger() {
        let placement = ClampedPopoverLayout.place(
            triggerCenterX: 90,
            triggerBottomY: 40,
            popoverWidth: 540,
            containerWidth: 1000,
            margin: 16,
            cornerRadius: PaperRadius.panel,
            arrowHalfWidth: 9,
            gap: 4
        )

        XCTAssertEqual(placement.originX, 16)
        XCTAssertEqual(placement.originX + placement.arrowX, 90)
        XCTAssertLessThan(placement.arrowOffsetX, 0)
    }

    func testClampedPopoverKeepsArrowAwayFromCornerRadii() {
        let cornerRadius: CGFloat = 14
        let arrowHalfWidth: CGFloat = 9
        let popoverWidth: CGFloat = 500

        let extremeRight = ClampedPopoverLayout.place(
            triggerCenterX: 895,
            triggerBottomY: 40,
            popoverWidth: popoverWidth,
            containerWidth: 900,
            margin: 16,
            cornerRadius: cornerRadius,
            arrowHalfWidth: arrowHalfWidth
        )
        XCTAssertLessThanOrEqual(extremeRight.arrowX, popoverWidth - cornerRadius - arrowHalfWidth)

        let extremeLeft = ClampedPopoverLayout.place(
            triggerCenterX: 5,
            triggerBottomY: 40,
            popoverWidth: popoverWidth,
            containerWidth: 900,
            margin: 16,
            cornerRadius: cornerRadius,
            arrowHalfWidth: arrowHalfWidth
        )
        XCTAssertGreaterThanOrEqual(extremeLeft.arrowX, cornerRadius + arrowHalfWidth)
    }

    func testClampedPopoverTriggerGeometryHandlesFlippedAndUnflippedCoordinates() {
        let container = CGRect(x: 0, y: 0, width: 900, height: 600)

        let flipped = ClampedPopoverLayout.triggerGeometry(
            triggerRect: CGRect(x: 740, y: 12, width: 80, height: 28),
            containerBounds: container,
            isFlipped: true
        )
        XCTAssertEqual(flipped.centerX, 780)
        XCTAssertEqual(flipped.bottomY, 40)

        // Same button in unflipped AppKit coords (y = 560..588 -> 12pt from top, bottom is 40pt from top).
        let unflipped = ClampedPopoverLayout.triggerGeometry(
            triggerRect: CGRect(x: 740, y: 560, width: 80, height: 28),
            containerBounds: container,
            isFlipped: false
        )
        XCTAssertEqual(unflipped.centerX, 780)
        XCTAssertEqual(unflipped.bottomY, 40)
    }

    func testPopoverAccessibilityContainerExposesPopoverRoleAndChildren() {
        let container = PopoverAccessibilityContainerView(frame: NSRect(x: 0, y: 0, width: 300, height: 60))
        let hosting = NSHostingView(
            rootView: Button("Type") {}
                .accessibilityIdentifier("filter.type")
        )
        hosting.frame = container.bounds
        container.addSubview(hosting)
        container.layoutSubtreeIfNeeded()

        XCTAssertTrue(container.isAccessibilityElement())
        XCTAssertEqual(container.accessibilityRole(), .popover)
        let children = container.accessibilityChildren() ?? []
        XCTAssertFalse(children.isEmpty, "AXPopover container must expose hosted SwiftUI children")
        XCTAssertEqual((container.accessibilityChildrenInNavigationOrder() ?? []).count, children.count)
    }

    func testClampedPopoverBubbleShapeBuildsContinuousPathIncludingArrow() {
        let rect = CGRect(x: 0, y: 0, width: 320, height: 120)
        let shape = ClampedPopoverBubbleShape(cornerRadius: PaperRadius.panel, arrowX: 160)
        let path = shape.path(in: rect)
        XCTAssertFalse(path.isEmpty)
        let bounds = path.boundingRect
        XCTAssertEqual(bounds.minX, rect.minX, accuracy: 0.5)
        XCTAssertEqual(bounds.maxX, rect.maxX, accuracy: 0.5)
        XCTAssertEqual(bounds.maxY, rect.maxY, accuracy: 0.5)
        XCTAssertLessThan(bounds.minY, ClampedPopoverLayout.defaultArrowHeight / 2)
    }

    // MARK: - Destructive Styling & SF Symbol Icons

    func testMakeMenuStylesDestructiveItemsRedAndAttachesSystemImages() {
        let menu = TrailingMenuPresenter.makeMenu(from: [
            .action(title: "Rename…", systemImage: "pencil", identifier: "item.rename") {},
            .action(
                title: "Delete Chapter…",
                isDestructive: true,
                systemImage: "trash",
                identifier: "item.delete"
            ) {},
            .action(
                title: "Disabled Delete",
                isEnabled: false,
                isDestructive: true,
                identifier: "item.deleteDisabled"
            ) {},
            .submenu(
                title: "More",
                items: [.action(title: "Sub") {}],
                systemImage: "ellipsis.circle",
                identifier: "item.sub"
            ),
        ])

        XCTAssertEqual(menu.items.count, 4)

        let normalItem = menu.items[0]
        XCTAssertNil(normalItem.attributedTitle)
        XCTAssertNotNil(normalItem.image)
        XCTAssertTrue(normalItem.image?.isTemplate == true)

        let destructiveItem = menu.items[1]
        XCTAssertEqual(destructiveItem.attributedTitle?.string, "Delete Chapter…")
        let destructiveColor = destructiveItem.attributedTitle?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        XCTAssertEqual(destructiveColor, NSColor.systemRed)
        XCTAssertNotNil(destructiveItem.image)

        let disabledDestructiveItem = menu.items[2]
        XCTAssertFalse(disabledDestructiveItem.isEnabled)
        let disabledColor = disabledDestructiveItem.attributedTitle?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        XCTAssertEqual(disabledColor, NSColor.systemRed.withAlphaComponent(0.45))

        let submenuItem = menu.items[3]
        XCTAssertNotNil(submenuItem.image)
        XCTAssertTrue(submenuItem.image?.isTemplate == true)
    }

    // MARK: - Window Search Focus, Zoom Commands & Joining Share Visibility

    func testWindowSearchFocusFindsVisibleSearchFieldAndSkipsHidden() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let hiddenField = NSSearchField(frame: NSRect(x: 10, y: 10, width: 120, height: 24))
        hiddenField.isHidden = true
        window.contentView?.addSubview(hiddenField)
        XCTAssertFalse(WindowSearchFocus.focusSearchField(in: window))

        let visibleField = NSSearchField(frame: NSRect(x: 10, y: 50, width: 160, height: 24))
        window.contentView?.addSubview(visibleField)
        XCTAssertTrue(WindowSearchFocus.focusSearchField(in: window))
    }

    func testJoiningShareRowVisibilityOnEmptyVsExistingLibrary() {
        XCTAssertTrue(JoiningShareRow.shouldShow(joining: .inProgress, phase: .notShared, waitsAfterJoined: false))
        XCTAssertTrue(JoiningShareRow.shouldShow(joining: .failed("offline"), phase: .notShared, waitsAfterJoined: false))
        XCTAssertFalse(
            JoiningShareRow.shouldShow(joining: nil, phase: .shared(isOwner: false), waitsAfterJoined: false),
            "An existing library already joined as partner must not keep showing the joining progress row"
        )
        XCTAssertTrue(
            JoiningShareRow.shouldShow(joining: nil, phase: .shared(isOwner: false), waitsAfterJoined: true),
            "An empty library waits after joining until the first shared photos arrive"
        )
        XCTAssertFalse(JoiningShareRow.shouldShow(joining: nil, phase: .shared(isOwner: true), waitsAfterJoined: true))
    }

    func testLibraryZoomCommandsResetClearsHandlers() {
        let commands = LibraryZoomCommands()
        commands.canZoomIn = true
        commands.canZoomOut = true
        commands.zoomIn = {}
        commands.zoomOut = {}

        commands.reset()
        XCTAssertFalse(commands.canZoomIn)
        XCTAssertFalse(commands.canZoomOut)
        XCTAssertNil(commands.zoomIn)
        XCTAssertNil(commands.zoomOut)
    }

    func testMainWindowStringTableResolvesAllFiveKeysInThreeLanguages() throws {
        let appBundle = Bundle.main
        let expected: [(key: String, zh: String, de: String)] = [
            ("Find…", "查找…", "Suchen…"),
            ("Larger thumbnails", "放大缩略图", "Größere Miniaturen"),
            ("Smaller thumbnails", "缩小缩略图", "Kleinere Miniaturen"),
            ("Zoom In", "放大", "Vergrößern"),
            ("Zoom Out", "缩小", "Verkleinern"),
        ]
        for (lang, pick): (String, ((key: String, zh: String, de: String)) -> String) in [
            ("en", { $0.key }),
            ("zh-Hans", { $0.zh }),
            ("de", { $0.de }),
        ] {
            let lprojPath = try XCTUnwrap(appBundle.path(forResource: lang, ofType: "lproj"), "Missing \(lang).lproj")
            let langBundle = try XCTUnwrap(Bundle(path: lprojPath))
            for entry in expected {
                XCTAssertEqual(
                    L10nTable.mainWindow.localized(entry.key, bundle: langBundle),
                    pick(entry),
                    "MainWindow[\(lang)] mismatch for \(entry.key)"
                )
            }
        }
    }

    // MARK: - Main Window Menu Availability & Focus Observer

    func testMainWindowMenuAvailabilityBlocksSettingsSheetsModalsAndNonSearchablePages() {
        let main = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        let settings = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        let modal = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )

        // Main window key, no sheet or modal -> active.
        XCTAssertTrue(MainWindowMenuAvailability.isMainWindowActive(
            mainWindow: main,
            keyWindow: main,
            modalWindow: nil
        ))
        // Settings window in foreground -> main window menu shortcuts disabled (Settings ⌘1–⌘4 stays free).
        XCTAssertFalse(MainWindowMenuAvailability.isMainWindowActive(
            mainWindow: main,
            keyWindow: settings,
            modalWindow: nil
        ))
        // Sheet presented on main window (e.g. FilmPlayer ⌘1–⌘6) -> disabled.
        XCTAssertFalse(MainWindowMenuAvailability.isMainWindowActive(
            mainWindow: main,
            keyWindow: main,
            modalWindow: nil,
            isSheetPresented: true
        ))
        // App modal panel open -> disabled.
        XCTAssertFalse(MainWindowMenuAvailability.isMainWindowActive(
            mainWindow: main,
            keyWindow: main,
            modalWindow: modal
        ))
        // No main window -> disabled.
        XCTAssertFalse(MainWindowMenuAvailability.isMainWindowActive(
            mainWindow: nil,
            keyWindow: main,
            modalWindow: nil
        ))

        // Page switching and zoom require an active main window.
        XCTAssertTrue(MainWindowMenuAvailability.canSwitchPages(hasStore: true, isMainWindowActive: true))
        XCTAssertFalse(MainWindowMenuAvailability.canSwitchPages(hasStore: true, isMainWindowActive: false))
        XCTAssertFalse(MainWindowMenuAvailability.canSwitchPages(hasStore: false, isMainWindowActive: true))

        XCTAssertTrue(MainWindowMenuAvailability.canZoom(hasStore: true, isMainWindowActive: true, isViewerOpen: false, canZoomInDirection: true))
        XCTAssertFalse(MainWindowMenuAvailability.canZoom(hasStore: true, isMainWindowActive: false, isViewerOpen: false, canZoomInDirection: true))
        XCTAssertFalse(MainWindowMenuAvailability.canZoom(hasStore: true, isMainWindowActive: true, isViewerOpen: true, canZoomInDirection: true))

        // Find… (⌘F) only enabled on main window pages that host a search field.
        XCTAssertTrue(MainWindowMenuAvailability.canFind(
            hasStore: true, isMainWindowActive: true, isViewerOpen: false,
            page: .library, isMapOpen: false, openTripID: nil,
            isShowingFirstLaunch: false, hasLibraryItems: true
        ))
        XCTAssertFalse(MainWindowMenuAvailability.canFind(
            hasStore: true, isMainWindowActive: true, isViewerOpen: false,
            page: .library, isMapOpen: false, openTripID: nil,
            isShowingFirstLaunch: true, hasLibraryItems: false
        ), "First launch page has no search field")
        XCTAssertTrue(MainWindowMenuAvailability.canFind(
            hasStore: true, isMainWindowActive: true, isViewerOpen: false,
            page: .trips, isMapOpen: false, openTripID: nil,
            isShowingFirstLaunch: false, hasLibraryItems: true
        ))
        XCTAssertFalse(MainWindowMenuAvailability.canFind(
            hasStore: true, isMainWindowActive: true, isViewerOpen: false,
            page: .trips, isMapOpen: false, openTripID: "trip-1",
            isShowingFirstLaunch: false, hasLibraryItems: true
        ), "Chapter detail page unmounts TripShelfChrome and has no search field")
        XCTAssertFalse(MainWindowMenuAvailability.canFind(
            hasStore: true, isMainWindowActive: true, isViewerOpen: false,
            page: .trips, isMapOpen: false, openTripID: nil,
            isShowingFirstLaunch: false, hasLibraryItems: false
        ), "Empty chapters page has no search field")
        XCTAssertTrue(MainWindowMenuAvailability.canFind(
            hasStore: true, isMainWindowActive: true, isViewerOpen: false,
            page: .trips, isMapOpen: true, openTripID: "trip-1",
            isShowingFirstLaunch: false, hasLibraryItems: true
        ), "Full MapScreen hosts compactLibraryFilters search field")
        XCTAssertFalse(MainWindowMenuAvailability.canFind(
            hasStore: true, isMainWindowActive: true, isViewerOpen: false,
            page: .recentlyDeleted, isMapOpen: false, openTripID: nil,
            isShowingFirstLaunch: false, hasLibraryItems: true
        ))
        XCTAssertFalse(MainWindowMenuAvailability.canFind(
            hasStore: true, isMainWindowActive: false, isViewerOpen: false,
            page: .library, isMapOpen: false, openTripID: nil,
            isShowingFirstLaunch: false, hasLibraryItems: true
        ))
    }

    func testMainWindowFocusObserverTracksSheetLifecycleForFilmPlayerHotkeys() {
        let commands = MainWindowCommands()
        let observer = MainWindowFocusObserver(commands: commands)
        let main = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        let settings = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )

        observer.attach(to: main)
        observer.refresh(keyWindow: main, modalWindow: nil)
        XCTAssertTrue(commands.isMainWindowActive)

        // Simulates opening FilmPlayerSheet on the main window: ⌘1–⌘6 must not be hijacked.
        NotificationCenter.default.post(name: NSWindow.willBeginSheetNotification, object: main)
        observer.refresh(keyWindow: main, modalWindow: nil)
        XCTAssertFalse(commands.isMainWindowActive, "Presenting a sheet such as FilmPlayer must disable main-window ⌘1–⌘3")

        NotificationCenter.default.post(name: NSWindow.didEndSheetNotification, object: main)
        observer.refresh(keyWindow: main, modalWindow: nil)
        XCTAssertTrue(commands.isMainWindowActive)

        // Simulates focusing Settings window: Settings ⌘1–⌘4 must not be hijacked.
        observer.refresh(keyWindow: settings, modalWindow: nil)
        XCTAssertFalse(commands.isMainWindowActive, "Focusing Settings window must disable main-window ⌘1–⌘3")

        observer.refresh(keyWindow: main, modalWindow: nil)
        observer.detach()
        runScheduledRefreshes()
        XCTAssertFalse(commands.isMainWindowActive)
    }

    /// Command-N ended the app: SwiftUI attaches a new window's observer during
    /// that window's layout, where nothing a view reads may change.
    func testAttachingAndDetachingAWindowChangesNothingUntilTheRunLoopTurns() {
        let commands = MainWindowCommands()
        let front = MainWindowFocusObserver(commands: commands)
        let new = MainWindowFocusObserver(commands: commands)
        let frontWindow: NSWindow = makeWindow()
        let newWindow: NSWindow = makeWindow()
        front.attach(to: frontWindow)
        front.refresh(keyWindow: frontWindow, modalWindow: nil)
        XCTAssertTrue(commands.isMainWindowActive)

        new.attach(to: newWindow)
        XCTAssertTrue(commands.isMainWindowActive, "Attaching the new window changed the menus' state during its layout")
        new.attach(to: newWindow)
        XCTAssertTrue(commands.isMainWindowActive, "Updating the new window changed the menus' state during its layout")
        NotificationCenter.default.post(name: NSWindow.willBeginSheetNotification, object: frontWindow)
        XCTAssertTrue(commands.isMainWindowActive, "A sheet beginning during an update changed the menus' state at once")
        front.detach()
        XCTAssertTrue(commands.isMainWindowActive, "Taking a window's view away changed the menus' state during the update")

        // Neither window has the keyboard in the test host.
        runScheduledRefreshes()
        XCTAssertFalse(commands.isMainWindowActive, "The change waiting for the run loop never came")
        new.detach()
        runScheduledRefreshes()
    }

    func testMenuCommandsFollowWhicheverMainWindowIsInFront() {
        let commands = MainWindowCommands()
        let first = MainWindowFocusObserver(commands: commands)
        let second = MainWindowFocusObserver(commands: commands)
        let firstWindow: NSWindow = makeWindow()
        let secondWindow: NSWindow = makeWindow()
        let settings: NSWindow = makeWindow()
        first.attach(to: firstWindow)
        second.attach(to: secondWindow)

        // Every observer hears of every key change, in the order they attached.
        func bringToFront(_ window: NSWindow?) {
            first.refresh(keyWindow: window, modalWindow: nil)
            second.refresh(keyWindow: window, modalWindow: nil)
        }
        bringToFront(secondWindow)
        XCTAssertTrue(commands.isMainWindowActive, "The menus are off with the second window in front")
        bringToFront(firstWindow)
        XCTAssertTrue(commands.isMainWindowActive, "The window behind switched the menus off for the first one")
        bringToFront(settings)
        XCTAssertFalse(commands.isMainWindowActive, "The menus are on behind Settings")
        // Moments in the background, or its last window minimised.
        bringToFront(nil)
        XCTAssertFalse(commands.isMainWindowActive, "The menus are on with no window in front")

        // A sheet counts for its own window only.
        NotificationCenter.default.post(name: NSWindow.willBeginSheetNotification, object: secondWindow)
        bringToFront(secondWindow)
        XCTAssertFalse(commands.isMainWindowActive, "The menus are on over a sheet")
        bringToFront(firstWindow)
        XCTAssertTrue(commands.isMainWindowActive, "A sheet on the window behind switched the menus off")

        // The window behind closes.
        second.detach()
        second.refresh(keyWindow: firstWindow, modalWindow: nil)
        XCTAssertTrue(commands.isMainWindowActive, "Closing the window behind switched the menus off")
        first.detach()
        runScheduledRefreshes()
        XCTAssertFalse(commands.isMainWindowActive)
    }

    private func makeWindow() -> NSWindow {
        NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
    }

    private func runScheduledRefreshes() {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    }

    func testPresentationTargetPromotesHiddenAnchorToWindowContentViewAndPreservesPosition() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        guard let contentView = window.contentView else {
            return XCTFail("Expected window contentView")
        }

        // Any nested subview (such as SwiftUIAppKitButton / TrailingMenuAnchorView inside
        // a ScrollView) promotes to window.contentView with exact coordinate conversion.
        let container = NSView(frame: NSRect(x: 40, y: 60, width: 300, height: 200))
        let nestedAnchor = NSView(frame: NSRect(x: 250, y: 80, width: 24, height: 22))
        container.addSubview(nestedAnchor)
        contentView.addSubview(container)

        let localOrigin = NSPoint(x: -176, y: -4)
        let promoted = TrailingMenuPresenter.presentationTarget(for: nestedAnchor, origin: localOrigin)
        XCTAssertTrue(promoted.view === contentView)
        let expectedOrigin = nestedAnchor.convert(localOrigin, to: contentView)
        XCTAssertEqual(promoted.origin.x, expectedOrigin.x, accuracy: 0.01)
        XCTAssertEqual(promoted.origin.y, expectedOrigin.y, accuracy: 0.01)

        // A detached view (no window) stays as its own host without crashing.
        let detached = NSView(frame: NSRect(x: 0, y: 0, width: 24, height: 22))
        let direct = TrailingMenuPresenter.presentationTarget(for: detached, origin: localOrigin)
        XCTAssertTrue(direct.view === detached)
        XCTAssertEqual(direct.origin.x, localOrigin.x, accuracy: 0.01)
        XCTAssertEqual(direct.origin.y, localOrigin.y, accuracy: 0.01)
    }
}
