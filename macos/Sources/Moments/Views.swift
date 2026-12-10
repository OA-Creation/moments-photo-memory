import Foundation
import SwiftUI
import SwiftData
import MapKit
import UniformTypeIdentifiers

struct ContentView: View {
    @State private var selection: SidebarDestination? = .library
    /// Owned by the app so Library filters and scroll survive sidebar switches.
    let libraryState: LibraryViewState
    @Environment(SelectionModel.self) private var shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(ImportController.self) private var importController
    /// The shared library lists; fetched once for every page instead of once
    /// per page, and refreshed when something the sidebar groups by changes.
    @Environment(LibraryStore.self) private var store
    @AppStorage(LibraryLaunchState.appStorageKey) private var firstLaunchCompleted = false
    /// What Moments hid on its own as screenshots; Recently Deleted lists them.
    @State private var screenImages = ScreenImageRecordStore.record()
    /// The photo flying between a grid cell and the large viewer.
    @State private var viewerFlight = ViewerFlight()
    /// The sheet growing from a small map into the large one.
    @State private var mapZoom = MapZoom()
    @State private var chapterFlight = ChapterFlight()
    @State private var filterPopover = ClampedPopoverState()

    /// The sidebar row currently highlighted by `List(selection:)`, or `nil`
    /// while the large map covers the detail column.
    private var activeSidebarSelection: SidebarDestination? {
        SidebarRowStyle.activeSelection(selection: selection, isMapOpen: shared.mapScope != nil)
    }

    /// A click on a page in the sidebar also leaves the large map, even when
    /// that page was already the one behind it: a list tells nobody about a
    /// click on the row it already shows as selected, so no row is selected
    /// while the map is up.
    private var sidebarSelection: Binding<SidebarDestination?> {
        Binding(
            get: { activeSidebarSelection },
            set: { section in
                // A page picked in the sidebar is a fresh start: Back does
                // not lead into the page that was left.
                shared.forgetBackHistory()
                selection = section
                if shared.mapScope != nil { shared.mapScope = nil }
            }
        )
    }

    var body: some View {
        #if DEBUG
        // Why the window's root ran again, per probe phase: it builds the page
        // inside it anew each time.
        let _ = PageProbe.noteBodyChanges { () -> Void in Self._printChanges() }
        #endif
        NavigationSplitView {
            VStack(spacing: 0) {
                List(selection: sidebarSelection) {
                    // The two pages the app is for: the photos, and the
                    // chapters to look back on. People and places are not
                    // pages: they show on the photos and chapters themselves.
                    Section {
                        sidebarRow(String(localized: "page.moments", defaultValue: "Moments"), icon: "photo.on.rectangle.angled", section: .library, identifier: "sidebar.library")
                        sidebarRow(String(localized: "Chapters"), icon: "book.pages", section: .trips, identifier: "sidebar.trips")
                    }

                    // Shown once something was deleted, like a Trash that
                    // appears when it has something in it, or while photos
                    // Moments hid on its own as screenshots wait there. The
                    // count is the deleted photos only: hidden ones don't
                    // run out.
                    if !deletedItems.isEmpty || hasAutoHiddenScreenImages || selection == .recentlyDeleted {
                        Section {
                            sidebarRow(
                                String(localized: "Recently Deleted"),
                                icon: "trash",
                                section: .recentlyDeleted,
                                identifier: "sidebar.recently-deleted",
                                count: deletedItems.isEmpty ? nil : deletedItems.count
                            )
                        }
                    }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                .tint(Paper.accent)

                // Importing lives in the toolbar's + and the File menu; the
                // sidebar foot keeps the way into Settings.
                HStack {
                    SettingsLink {
                        Image(systemName: "gearshape")
                            .font(.callout)
                            .foregroundStyle(Paper.muted)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Settings"))
                    .accessibilityLabel(String(localized: "Settings"))
                    .accessibilityIdentifier("sidebar.settings")
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
            .background(Paper.sidebar)
            .navigationTitle("Moments")
            .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 240)
        } detail: {
            Group {
                if shared.mapScope != nil {
                    // The large map: a small map somewhere was clicked. It
                    // stands in front of the page until Back.
                    MapScreen()
                        .transition(MapZoom.mapTransition(reduceMotion: reduceMotion))
                } else {
                    switch selection ?? .library {
                    case .library:
                        LibraryView(state: libraryState, firstLaunchCompleted: $firstLaunchCompleted)
                    case .trips:
                        TripsScreen()
                    case .recentlyDeleted:
                        RecentlyDeletedScreen()
                    }
                }
            }
            // Over the page: a small map growing into the large one.
            .overlay { MapZoomLayer() }
            // After a correction to dates, places or people: what changed, and
            // Undo. In the detail column, not over the whole split view, where
            // it is drawn but does not get clicks; the viewer shows its own.
            // Isolated so opening/closing the viewer never re-runs ContentView.
            .overlay(alignment: .bottom) {
                DetailCorrectionUndoOverlay()
            }
            // The toolbar Filter bar, centered under Filter when space allows
            // and clamped 16pt inside the detail bounds near window edges.
            .overlay {
                LibraryFilterPopoverOverlay()
            }
            #if DEBUG
            // The page probe presses Back the way the toolbar button does.
            .onReceive(NotificationCenter.default.publisher(for: PageProbe.pressBack)) { _ in goBack() }
            #endif
            .toolbar {
                // One back button for the whole window, where Finder and
                // Photos have theirs: isolated in its own ToolbarContent so
                // `shared.backTarget` (which can inspect `viewerRequest` when
                // the back stack is non-empty) never re-runs ContentView.body.
                WindowBackToolbarContent(action: goBack)
                // Each page's + adds that page's thing: photos in the
                // Library; Chapters brings its own.
                if (selection ?? .library) == .library && shared.mapScope == nil {
                    ToolbarItem(placement: .primaryAction) {
                        ImportToolbarButton()
                    }
                    // Right of the +, as on Chapters and the large map. Not
                    // while one person's or place's photos show all of theirs.
                    // Here, not in the Library's own toolbar, which is
                    // rebuilt on every update; there its popover never opened.
                    if shared.libraryScope == nil {
                        ToolbarItem(placement: .primaryAction) {
                            LibraryFilterToolbarButton()
                        }
                    }
                }
            }
            #if DEBUG
            .background {
                if MapViewProbe.isEnabled { MapViewProbe() }
            }
            #endif
            // The title bar continues the page's paper instead of a white strip;
            // over a chapter's cover it is see-through and its buttons float on
            // the photo. Isolated so flipping `coverUnderTitleBar` never
            // re-evaluates `ContentView.body`.
            .modifier(ChapterCoverToolbarBackground())
        }
        // The trips' names, day and trip memories and stack records the
        // Library groups by, kept here so they are current whenever it opens.
        .background { LibraryRowsWatcher(state: libraryState) }
        // Folders and photos dragged in from Finder are imported.
        .modifier(ImportDropTarget())
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width in
            if libraryState.windowWidth != width { libraryState.windowWidth = width }
        }
        // The large photo view is a card over the whole window, sidebar included.
        // Hosted in its own child view so changing `shared.viewerRequest` never
        // re-evaluates `ContentView.body` or invalidates the underlying `LibraryView`.
        .overlay {
            PhotoViewerOverlay(libraryState: libraryState)
        }
        .overlay { ViewerFlightLayer() }
        #if DEBUG
        .overlay(alignment: .topLeading) {
            if ViewerFlight.forcesMotion { ViewerFlightTraceProbe() }
        }
        #endif
        // "3 moved to Recently Deleted · Undo", over the viewer too.
        .overlay(alignment: .bottom) {
            DeletionUndoOverlay()
        }
        // "Couldn't save your latest changes", under everything, the viewer
        // included: below the pages, not over them, so it always takes clicks.
        .safeAreaInset(edge: .bottom, spacing: 0) { SaveProblemStrip() }
        // The strip shares the window's minimum size rather than adding to it.
        .frame(minWidth: 900, minHeight: 600)
        .modifier(PhotoDeletionConfirmation())
        .sheet(isPresented: Binding(
            get: { shared.dateAdjustmentItemIDs != nil },
            set: { if !$0 { shared.dateAdjustmentItemIDs = nil } }
        )) {
            DateAdjustmentSheet(itemIDs: shared.dateAdjustmentItemIDs ?? [])
        }
        .sheet(isPresented: Binding(
            get: { shared.locationItemIDs != nil },
            set: { if !$0 { shared.locationItemIDs = nil } }
        )) {
            ManualLocationSheet(itemIDs: shared.locationItemIDs ?? [])
        }
        // One accent everywhere, sheets included: no system blue controls.
        .tint(Paper.accent)
        .environment(viewerFlight)
        .environment(mapZoom)
        .environment(chapterFlight)
        .environment(filterPopover)
        // Somewhere else chosen while a small map was growing (a page, a
        // chapter, a person, a photo): the map stays shut.
        .onChange(of: shared.openTripID) { _, _ in
            mapZoom.cancel()
            filterPopover.dismiss()
        }
        .onChange(of: shared.libraryScope) { _, _ in
            mapZoom.cancel()
            filterPopover.dismiss()
        }
        .onChange(of: selection) { _, section in
            mapZoom.cancel()
            chapterFlight.cancel()
            filterPopover.dismiss()
            let page: SidebarDestination = section ?? .library
            // Back already moved the model to this page, with the photo it
            // reopens; any other switch closes the viewer.
            guard shared.page != page else { return }
            shared.page = page
            shared.viewerRequest = nil
        }
        .onChange(of: shared.requestedDestination) { _, destination in
            guard let destination else { return }
            // A scoped jump opens the Library at the top of those photos,
            // not where the full Library was left.
            if destination == .library, shared.libraryScope != nil, !shared.shouldRevealSelectionInLibrary {
                libraryState.topSectionScrollID = nil
            }
            selection = destination
            shared.requestedDestination = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryDecisionChanged)) { note in
            guard note.object as? String == ScreenImageRecordStore.key else { return }
            screenImages = ScreenImageRecordStore.record()
        }
        .onAppear {
            screenImages = ScreenImageRecordStore.record()
            if !items.isEmpty { firstLaunchCompleted = true }
            // Photos whose 30 days in Recently Deleted are up go for good.
            RecentlyDeleted.purgeExpired(context: modelContext)
            DeleteShortcutMonitor.install()
            TitleBarDoubleClick.install()
        }
    }

    @Environment(\.modelContext) private var modelContext

    /// The back button and ⌘[: see `SelectionModel.goBack()`. Leaving a
    /// person's or place's photos for all of them returns to where all of
    /// them were left; a chapter closes onto the shelf as it opened.
    private func goBack() {
        mapZoom.cancel()
        guard shared.viewerRequest == nil, let target = shared.backTarget else {
            shared.goBack()
            return
        }
        let here: NavigationStop = shared.currentStop
        let closesChapter: Bool = here.page == .trips && here.mapScope == nil && here.openTripID != nil
            && target.page == .trips && target.mapScope == nil && target.openTripID == nil
        if here.libraryScope != nil, target.libraryScope == nil {
            // All photos come back where they were left, now or whenever
            // the Library shows next (Back may lead to a chapter or the map).
            libraryState.pendingScopeReturnScrollID = libraryState.unscopedTopSectionScrollID
        } else if let scope = target.libraryScope, scope != here.libraryScope {
            // Another person's or place's photos: from their top, as when
            // they were first opened.
            libraryState.topSectionScrollID = nil
        }
        let apply: () -> Void = {
            let page: SidebarDestination = shared.goBack()
            if selection != page { selection = page }
        }
        if closesChapter {
            let motionReduced: Bool = reduceMotion && !ChapterFlight.forcesMotion
            let animation: Animation? = Motion.animation(Motion.close, reduceMotion: motionReduced)
            if let tripID = here.openTripID {
                if chapterFlight.isClosing(tripID) { return }
                if chapterFlight.beginClose(tripID, reduceMotion: motionReduced) {
                    // The cover flies back onto its card: it is hidden in this
                    // update and the page changes in the next.
                    DispatchQueue.main.async { withAnimation(animation, apply) }
                    return
                }
            }
            chapterFlight.cancel()
            withAnimation(animation, apply)
        } else {
            apply()
        }
    }

    /// The shared library's live photos, not fetched again per sidebar page.
    private var items: [MediaItem] { store.items }

    /// Photos in Recently Deleted, most recently deleted first.
    private var deletedItems: [MediaItem] { store.deletedItems }

    /// A photo Moments hid on its own is still hidden and not deleted.
    private var hasAutoHiddenScreenImages: Bool {
        screenImages.hidden.contains { (id: String) -> Bool in
            store.isLiveScreenImage(id)
        }
    }

    private func sidebarRow(
        _ title: String,
        icon: String,
        section: SidebarDestination,
        identifier: String,
        count: Int? = nil
    ) -> some View {
        SidebarRow(
            title: title,
            icon: icon,
            count: count,
            isSelected: activeSidebarSelection == section
        )
        .tag(section)
        .accessibilityIdentifier(identifier)
    }
}

/// Isolates `chapterFlight.coverUnderTitleBar` observation from
/// `ContentView.body` so opening, scrolling or closing a chapter never
/// re-evaluates the whole split view.
private struct ChapterCoverToolbarBackground: ViewModifier {
    @Environment(ChapterFlight.self) private var chapterFlight
    @Environment(SelectionModel.self) private var shared

    func body(content: Content) -> some View {
        content
            .toolbarBackground(Paper.content, for: .windowToolbar)
            .toolbarBackground(
                chapterFlight.coverUnderTitleBar != nil && shared.mapScope == nil ? .hidden : .visible,
                for: .windowToolbar
            )
    }
}

/// Isolates `shared.backTarget` observation from `ContentView.body` so
/// toggling `viewerRequest` never re-evaluates the underlying page even when
/// the back stack is non-empty.
private struct WindowBackToolbarContent: ToolbarContent {
    let action: () -> Void
    @Environment(SelectionModel.self) private var shared

    var body: some ToolbarContent {
        if shared.backTarget != nil {
            ToolbarItem(placement: .navigation) {
                Button(action: action) {
                    Label(String(localized: "Back"), systemImage: "chevron.left")
                }
                .help(String(localized: "Back"))
                .keyboardShortcut("[", modifiers: .command)
                .accessibilityIdentifier("window.back")
            }
        }
    }
}

/// Isolates `shared.viewerRequest` observation from `ContentView.body` so
/// opening or closing `PhotoViewer` never re-evaluates the underlying page.
private struct PhotoViewerOverlay: View {
    let libraryState: LibraryViewState
    @Environment(SelectionModel.self) private var shared
    @Environment(ViewerFlight.self) private var viewerFlight
    @Environment(MapZoom.self) private var mapZoom
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isClosed: Bool = shared.viewerRequest == nil
        ZStack {
            if let request = shared.viewerRequest {
                PhotoViewer(request: request, libraryState: libraryState)
                    // The card fades in under the photo like a sheet of paper
                    // slid beneath it, growing very slightly; the photo itself
                    // flies out of its cell (see `ViewerFlight`). Under Reduce
                    // Motion it fades in place without scaling.
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.985)))
            }
        }
        .animation(isClosed ? Motion.fadeOut : Motion.fadeIn, value: isClosed)
        .onChange(of: isClosed) { _, closed in
            mapZoom.cancel()
            if closed {
                viewerFlight.viewerClosed()
            } else if let id = shared.viewerRequest?.itemID {
                viewerFlight.open(id, reduceMotion: reduceMotion)
            }
        }
    }
}

/// Isolates the detail column's correction undo bar from `ContentView.body`
/// so toggling `shared.viewerRequest` does not invalidate `ContentView`.
private struct DetailCorrectionUndoOverlay: View {
    @Environment(SelectionModel.self) private var shared

    var body: some View {
        if shared.viewerRequest == nil { CorrectionUndoBar() }
    }
}

/// Isolates `shared.lastDeletion` animation observation from `ContentView.body`.
private struct DeletionUndoOverlay: View {
    @Environment(SelectionModel.self) private var shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isHidden: Bool = shared.lastDeletion == nil
        DeletionUndoBar()
            .animation(
                reduceMotion ? (isHidden ? Motion.fadeOut : Motion.fadeIn) : Motion.quick,
                value: isHidden
            )
    }
}

/// The window's + button: the same two imports as the File menu.
private struct ImportToolbarButton: View {
    @Environment(ImportController.self) private var importController

    var body: some View {
        Menu {
            Button(String(localized: "Import Folder…")) {
                importController.chooseFolder()
            }
            Button(String(localized: "Import from Apple Photos…")) {
                NotificationCenter.default.post(name: .momentsShowPhotosImport, object: nil)
            }
        } label: {
            Label(String(localized: "Import photos"), systemImage: "plus")
        }
        .menuIndicator(.hidden)
        .help(String(localized: "Import photos"))
        .accessibilityIdentifier("toolbar.import")
    }
}

/// Colour and selection rules for rows inside the Mac sidebar `List(selection:)`.
///
/// Unselected rows keep explicit `Paper.accent` icons so macOS does not tint
/// them with system blue; active selected rows sit on a `Paper.accent` pill and
/// switch icons and trailing counts to the selected-control text colour (white)
/// so they never vanish terracotta-on-terracotta; inactive/unfocused windows
/// return to `Paper.accent` / `Paper.muted` over the neutral unfocused pill.
enum SidebarRowStyle {
    static func activeSelection(
        selection: SidebarDestination?,
        isMapOpen: Bool
    ) -> SidebarDestination? {
        isMapOpen ? nil : selection
    }

    static func iconColor(
        isSelected: Bool,
        controlActiveState: ControlActiveState
    ) -> Color {
        if isSelected, controlActiveState != .inactive {
            return Color(nsColor: .alternateSelectedControlTextColor)
        }
        return Paper.accent
    }

    static func countColor(
        isSelected: Bool,
        controlActiveState: ControlActiveState
    ) -> Color {
        if isSelected, controlActiveState != .inactive {
            return Color(nsColor: .alternateSelectedControlTextColor).opacity(0.85)
        }
        return Paper.muted
    }
}

/// Isolates `@Environment(\.controlActiveState)` observation inside each
/// sidebar row so window focus changes never re-evaluate `ContentView.body`.
private struct SidebarRow: View {
    let title: String
    let icon: String
    let count: Int?
    let isSelected: Bool
    @Environment(\.controlActiveState) private var controlActiveState

    var body: some View {
        Label {
            if let count {
                HStack(spacing: 2) {
                    Text(title)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    Text("\(count)")
                        .font(.caption2)
                        .rollingDigits(count)
                        .foregroundStyle(
                            SidebarRowStyle.countColor(
                                isSelected: isSelected,
                                controlActiveState: controlActiveState
                            )
                        )
                }
            } else {
                Text(title)
                    .lineLimit(1)
            }
        } icon: {
            Image(systemName: icon)
                .foregroundStyle(
                    SidebarRowStyle.iconColor(
                        isSelected: isSelected,
                        controlActiveState: controlActiveState
                    )
                )
        }
    }
}

#if DEBUG
/// UI tests only: counts the live map views in the app's windows, so a test
/// can check the map is gone (and stops drawing) once you leave the Map.
private struct MapViewProbe: View {
    static let isEnabled = ProcessInfo.processInfo.arguments.contains("-MomentsUITestMapProbe")

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            Color.clear
                .frame(width: 1, height: 1)
                .accessibilityElement()
                .accessibilityLabel("mapviews=\(Self.liveMapViews())")
                .accessibilityIdentifier("debug.mapviews")
        }
    }

    static func liveMapViews() -> Int {
        func count(_ view: NSView) -> Int {
            (view is MKMapView ? 1 : 0) + view.subviews.reduce(0) { $0 + count($1) }
        }
        return NSApp.windows.compactMap(\.contentView?.superview).reduce(0) { $0 + count($1) }
    }
}
#endif
