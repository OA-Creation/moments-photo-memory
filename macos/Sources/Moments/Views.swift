import Foundation
import MomentsCore
import SwiftUI
import SwiftData
import MapKit
import UniformTypeIdentifiers

struct ContentView: View {
    @State private var selection: SidebarDestination?
    /// Owned by the app so Library filters and scroll survive sidebar switches.
    let libraryState: LibraryViewState

    init(libraryState: LibraryViewState, initialSelection: SidebarDestination = .recent) {
        self.libraryState = libraryState
        _selection = State(initialValue: initialSelection)
    }
    @Environment(SelectionModel.self) private var shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(ImportController.self) private var importController
    /// The shared library lists; fetched once for every page instead of once
    /// per page, and refreshed when something the sidebar groups by changes.
    @Environment(LibraryStore.self) private var store
    /// What Moments hid on its own as screenshots; Recently Deleted lists them.
    @State private var screenImages = ScreenImageRecordStore.record()
    /// The photo flying between a grid cell and the large viewer.
    @State private var viewerFlight = ViewerFlight()
    /// The sheet growing from a small map into the large one.
    @State private var mapZoom = MapZoom()
    @State private var chapterFlight = ChapterFlight()
    @State private var filterPopover = ClampedPopoverState()
    @State private var partnerActivityPopover = ClampedPopoverState()
    @State private var partnerActivity = PartnerActivityModel()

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
                    // Fixed 4-item navigation (2026-12-16 IA): first three
                    // match iPhone tabs in the same order, plus Footprints.
                    Section {
                        sidebarRow(
                            String(localized: "Recent"),
                            icon: "clock",
                            section: .recent,
                            identifier: "sidebar.recent",
                            count: partnerActivity.unreadCount > 0 ? partnerActivity.unreadCount : nil
                        )
                        sidebarRow(String(localized: "Chapters"), icon: "book.pages", section: .trips, identifier: "sidebar.trips")
                        sidebarRow(String(localized: "page.moments", defaultValue: "Moments"), icon: "photo.on.rectangle.angled", section: .library, identifier: "sidebar.library")
                        sidebarRow(String(localized: "Footprints", table: "MainWindow"), icon: "map", section: .footprints, identifier: "sidebar.footprints")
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
                    SidebarSettingsButton()
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
            .background(Paper.sidebar)
            .navigationTitle("Moments")
            .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 240)
        } detail: {
            // The large map, or the page; with the sheet growing from a small
            // map into the large one over both (`MapZoomStack`).
            MapZoomStack(showsMap: shared.mapScope != nil, reduceMotion: reduceMotion) {
                // The large map: a small map somewhere was clicked. It
                // stands in front of the page until Back.
                MapScreen()
            } page: {
                switch selection ?? .recent {
                case .recent:
                    MacRecentView(partnerActivity: partnerActivity) { tripID in
                        selection = .trips
                        shared.openTripID = tripID
                    }
                case .trips:
                    TripsScreen()
                case .library:
                    LibraryView(state: libraryState)
                case .footprints:
                    MapScreen()
                case .recentlyDeleted:
                    RecentlyDeletedScreen()
                }
            }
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
            // Partner unread memories & replies drawer (A-15), clamped inside
            // the detail bounds under the toolbar avatar button.
            .overlay {
                PartnerActivityPopoverOverlay(
                    model: partnerActivity,
                    popover: partnerActivityPopover
                ) { tripID in
                    selection = .trips
                    shared.openTripID = tripID
                }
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
                if (selection ?? .recent) == .library && shared.mapScope == nil {
                    ToolbarItem(placement: .primaryAction) {
                        ImportToolbarButton()
                    }
                    // Right of the +, as on Chapters and the large map. Not
                    // while one person's or place's photos show all of theirs.
                    // Here, not in the Library's own toolbar, which is
                    // rebuilt on every update; there its popover never opened.
                    if shared.libraryScope == nil {
                        ToolbarItem(placement: .primaryAction) {
                            AdaptiveLibraryFilterToolbarButton(state: libraryState)
                        }
                    }
                }
                // Recent's title bar shows no title, and it is the title that
                // keeps the buttons at the right end.
                if (selection ?? .recent) == .recent && shared.mapScope == nil {
                    MissingTitleToolbarSpace()
                }
                if shared.mapScope == nil {
                    ToolbarItem(placement: .primaryAction) {
                        PartnerActivityToolbarButton(
                            model: partnerActivity,
                            popover: partnerActivityPopover
                        )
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
        // Keeps the partner unread activity feed & real partner face avatar
        // fresh off the main thread without invalidating ContentView.body.
        .background { PartnerActivityWatcher(model: partnerActivity) }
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
            if ViewerFlight.forcesMotion {
                ZStack {
                    ViewerFlightTraceProbe()
                    ViewerOpenMetricsProbe()
                }
            }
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
        .sheet(isPresented: Binding(
            get: { shared.postcardItemID != nil },
            set: { if !$0 { shared.postcardItemID = nil } }
        )) {
            if let id = shared.postcardItemID, let item = store.liveItem(id: id) {
                PostcardSheet(item: item)
            }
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
            partnerActivityPopover.dismiss()
        }
        .onChange(of: shared.libraryScope) { _, _ in
            mapZoom.cancel()
            filterPopover.dismiss()
            partnerActivityPopover.dismiss()
        }
        .onChange(of: selection) { _, section in
            mapZoom.cancel()
            chapterFlight.cancel()
            filterPopover.dismiss()
            partnerActivityPopover.dismiss()
            let page: SidebarDestination = section ?? .recent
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
        .onReceive(NotificationCenter.default.publisher(for: .momentsSelectSidebarPage)) { note in
            guard let destination = note.object as? SidebarDestination else { return }
            shared.forgetBackHistory()
            selection = destination
            if shared.mapScope != nil { shared.mapScope = nil }
            shared.viewerRequest = nil
        }
        .onAppear {
            screenImages = ScreenImageRecordStore.record()
            if !items.isEmpty { LibraryLaunchDefaultsState.shared.firstLaunchCompleted = true }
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
        if shared.isReadingWithFriends {
            withAnimation(Motion.animation(Motion.close, reduceMotion: reduceMotion)) { FriendChaptersHost.shared.reading = nil }
            return
        }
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
                let closePlainly: () -> Void = {
                    if shared.openTripID == tripID { shared.openTripID = nil }
                }
                chapterFlight.close(tripID, reduceMotion: motionReduced, animation: animation, plainly: closePlainly) {
                    // Gone elsewhere meanwhile: only the chapter closes.
                    if shared.currentStop == here { apply() } else { closePlainly() }
                }
            } else {
                withAnimation(animation, apply)
            }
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
        if shared.backTarget != nil || shared.isReadingWithFriends {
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

/// Fills the place of a removed title (`toolbar(removing: .title)`), so the
/// buttons declared after it stay at the right end of the title bar.
private struct MissingTitleToolbarSpace: ToolbarContent {
    var body: some ToolbarContent {
        if #available(macOS 26.0, *) {
            ToolbarSpacer(.flexible, placement: .primaryAction)
        } else {
            // Before macOS 26 a lone Spacer becomes the toolbar's flexible space.
            ToolbarItem(placement: .primaryAction) { Spacer() }
        }
    }
}

/// Isolates `shared.viewerRequest` observation from `ContentView.body` so
/// opening or closing `PhotoViewer` never re-evaluates the underlying page.
private struct PhotoViewerOverlay: View {
    let libraryState: LibraryViewState
    @Environment(SelectionModel.self) private var shared
    @Environment(LibraryStore.self) private var store
    @Environment(PhotoStackModel.self) private var stacks
    @Environment(ViewerFlight.self) private var viewerFlight
    @Environment(MapZoom.self) private var mapZoom
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var openHandlerToken: UUID?

    var body: some View {
        let isClosed: Bool = shared.viewerRequest == nil
        let isFlightClosing: Bool = isClosed && viewerFlight.isClosingFlightNonObserved
        ZStack {
            // Native HUD blur behind the floating card: kept mounted (inactive &
            // hidden while closed for zero GPU blur cost and zero Frame-0
            // allocation). Clears immediately when a close flight is returning
            // the photo to its grid cell so neither the blur nor an emptied
            // card flashes over the grid.
            ViewerBackdropView(isVisible: !isClosed, clearsImmediatelyOnClose: isFlightClosing)
            if let request = shared.viewerRequest {
                let initialItem = store.liveItem(id: request.itemID).flatMap { $0.isDeleted ? nil : $0 }
                let initialPaging = stacks.cachedPaging(for: request.itemIDs)
                PhotoViewer(
                    request: request,
                    libraryState: libraryState,
                    initialItem: initialItem,
                    initialBounds: viewerFlight.bounds,
                    initialPaging: initialPaging,
                    initialReduceMotion: reduceMotion,
                    initialInFlight: viewerFlight.isInFlightNonObserved
                )
                    // The card fades in under the photo like a sheet of paper
                    // slid beneath it, growing very slightly; the photo itself
                    // flies out of its cell (see `ViewerFlight`). Under Reduce
                    // Motion it fades in place without scaling.
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.985)))
            }
        }
        .animation(isFlightClosing ? nil : (isClosed ? Motion.fadeOut : Motion.fadeIn), value: isClosed)
        .onAppear {
            openHandlerToken = shared.registerOpenViewerHandler { id in
                mapZoom.cancel()
                viewerFlight.open(id, reduceMotion: reduceMotion)
            }
        }
        .onChange(of: reduceMotion) { _, reduced in
            openHandlerToken = shared.registerOpenViewerHandler { id in
                mapZoom.cancel()
                viewerFlight.open(id, reduceMotion: reduced)
            }
        }
        .onDisappear {
            if let token = openHandlerToken {
                shared.unregisterOpenViewerHandler(token)
                openHandlerToken = nil
            }
        }
        .onChange(of: isClosed) { _, closed in
            mapZoom.cancel()
            if closed {
                viewerFlight.viewerClosed()
            } else if let id = shared.viewerRequest?.itemID {
                viewerFlight.openIfNeeded(id, reduceMotion: reduceMotion)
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

// MARK: - Partner Activity Drawer & Real Partner Avatar (A-15)

/// One recent memory or reply written by the partner, shown in the toolbar
/// partner-activity popover drawer and deep-linking straight to its photo/chapter.
struct PartnerActivityItem: Identifiable, Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case memory
        case reply
        case collectionMemory
    }

    let id: String
    let kind: Kind
    let text: String
    let timestamp: Date
    let mediaID: String?
    let tripID: String?
    let isUnread: Bool
    var isSealedBlindBox: Bool = false
}

enum PartnerActivityFeed {
    static let readIDsKey = "moments.partner.activity.readIDs"
    static let maxStoredReadIDs = 200

    struct MemoryInput: Sendable {
        let id: String
        let authorAccountID: String
        let text: String
        let timestamp: Date
        let mediaID: String?
        let tripID: String?
        var isSealedBlindBox: Bool = false
    }

    struct CommentInput: Sendable {
        let id: String
        let authorAccountID: String
        let text: String
        let timestamp: Date
        let mediaID: String?
        let tripID: String?
    }

    struct CollectionMemoryInput: Sendable {
        let id: String
        let authorAccountID: String
        let text: String
        let timestamp: Date
        let scope: NoteMemoryScope
        let scopeKey: String
    }

    static func readIDs(defaults: any DecisionStore = LibraryDecisions.shared) -> Set<String> {
        Set(defaults.stringArray(forKey: readIDsKey) ?? [])
    }

    static func markRead(_ id: String, defaults: any DecisionStore = LibraryDecisions.shared) {
        var current = defaults.stringArray(forKey: readIDsKey) ?? []
        if !current.contains(id) {
            current.append(id)
            if current.count > maxStoredReadIDs {
                current = Array(current.suffix(maxStoredReadIDs))
            }
            defaults.set(current, forKey: readIDsKey)
        }
    }

    static func markAllRead(_ ids: [String], defaults: any DecisionStore = LibraryDecisions.shared) {
        guard !ids.isEmpty else { return }
        var current = defaults.stringArray(forKey: readIDsKey) ?? []
        var existing = Set(current)
        var changed = false
        for id in ids where existing.insert(id).inserted {
            current.append(id)
            changed = true
        }
        guard changed else { return }
        if current.count > maxStoredReadIDs {
            current = Array(current.suffix(maxStoredReadIDs))
        }
        defaults.set(current, forKey: readIDsKey)
    }

    nonisolated static func buildItems(
        memories: [MemoryInput],
        comments: [CommentInput],
        collectionMemories: [CollectionMemoryInput],
        readIDs: Set<String>,
        limit: Int = 30
    ) -> [PartnerActivityItem] {
        var result: [PartnerActivityItem] = []
        for entry in memories {
            guard !AuthorNames.isLocal(entry.authorAccountID) else { continue }
            let trimmed = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let id = "memory:\(entry.id)"
            result.append(PartnerActivityItem(
                id: id,
                kind: .memory,
                text: trimmed,
                timestamp: entry.timestamp,
                mediaID: entry.mediaID,
                tripID: entry.tripID,
                isUnread: !readIDs.contains(id),
                isSealedBlindBox: entry.isSealedBlindBox
            ))
        }
        for entry in comments {
            guard !AuthorNames.isLocal(entry.authorAccountID) else { continue }
            let trimmed = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let id = "comment:\(entry.id)"
            result.append(PartnerActivityItem(
                id: id,
                kind: .reply,
                text: trimmed,
                timestamp: entry.timestamp,
                mediaID: entry.mediaID,
                tripID: entry.tripID,
                isUnread: !readIDs.contains(id)
            ))
        }
        for entry in collectionMemories {
            guard !AuthorNames.isLocal(entry.authorAccountID) else { continue }
            let trimmed = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let id = "collection:\(entry.id)"
            let tripID = entry.scope == .trip ? entry.scopeKey : nil
            result.append(PartnerActivityItem(
                id: id,
                kind: .collectionMemory,
                text: trimmed,
                timestamp: entry.timestamp,
                mediaID: nil,
                tripID: tripID,
                isUnread: !readIDs.contains(id)
            ))
        }
        result.sort { lhs, rhs in
            if lhs.timestamp != rhs.timestamp { return lhs.timestamp > rhs.timestamp }
            return lhs.id < rhs.id
        }
        return Array(result.prefix(max(0, limit)))
    }

    /// Fetches partner memories, replies and chapter memories off the main thread
    /// so 50k libraries never block `@MainActor`.
    nonisolated static func fetchFromStore(
        container: ModelContainer,
        readIDs: Set<String>,
        limit: Int = 30,
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) async -> [PartnerActivityItem] {
        await Task.detached(priority: .utility) {
            let context = ModelContext(container)
            let allMemories = (try? context.fetch(FetchDescriptor<Memory>())) ?? []
            var ownTextByMediaID: [String: String] = [:]
            if ritualsEnabled {
                for memory in allMemories where memory.isOwn {
                    let trimmed = memory.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty, let media = memory.mediaItem, media.deletedAt == nil else { continue }
                    if ownTextByMediaID[media.id] == nil {
                        ownTextByMediaID[media.id] = trimmed
                    }
                }
            }
            var mediaByMemoryID: [String: (mediaID: String, tripID: String?)] = [:]
            var maskedMemoryIDs: Set<String> = []
            var memoryInputs: [MemoryInput] = []
            for memory in allMemories {
                if let media = memory.mediaItem, media.deletedAt == nil {
                    mediaByMemoryID[memory.id] = (media.id, media.tripID)
                }
                guard !memory.isOwn else { continue }
                guard let media = memory.mediaItem, media.deletedAt == nil else { continue }
                let isMasked = BlindBoxVisibility.shouldMaskPartner(
                    partnerText: memory.text,
                    partnerSealed: memory.isSealedUntilBothWritten,
                    ownText: ownTextByMediaID[media.id],
                    surface: .recentFeed,
                    enabled: ritualsEnabled
                )
                if isMasked { maskedMemoryIDs.insert(memory.id) }
                memoryInputs.append(MemoryInput(
                    id: memory.id,
                    authorAccountID: memory.authorAccountID ?? "partner",
                    text: isMasked ? BlindBoxVisibility.sealedPartnerPlaceholder : memory.text,
                    timestamp: memory.updatedAt,
                    mediaID: media.id,
                    tripID: media.tripID,
                    isSealedBlindBox: isMasked
                ))
            }
            let allComments = (try? context.fetch(FetchDescriptor<Comment>())) ?? []
            var commentInputs: [CommentInput] = []
            for comment in allComments where !AuthorNames.isLocal(comment.authorAccountID) {
                guard !maskedMemoryIDs.contains(comment.memoryID) else { continue }
                guard let linked = mediaByMemoryID[comment.memoryID] else { continue }
                commentInputs.append(CommentInput(
                    id: comment.id,
                    authorAccountID: comment.authorAccountID,
                    text: comment.text,
                    timestamp: comment.createdAt,
                    mediaID: linked.mediaID,
                    tripID: linked.tripID
                ))
            }
            let allCollection = (try? context.fetch(FetchDescriptor<CollectionMemory>())) ?? []
            var collectionInputs: [CollectionMemoryInput] = []
            for entry in allCollection where !AuthorNames.isLocal(entry.authorAccountID) {
                collectionInputs.append(CollectionMemoryInput(
                    id: entry.id,
                    authorAccountID: entry.authorAccountID,
                    text: entry.text,
                    timestamp: entry.updatedAt,
                    scope: entry.scope,
                    scopeKey: entry.scopeKey
                ))
            }
            return buildItems(
                memories: memoryInputs,
                comments: commentInputs,
                collectionMemories: collectionInputs,
                readIDs: readIDs,
                limit: limit
            )
        }.value
    }
}

/// Resolves a person's real key face thumbnail (or best detected face) for a
/// given relationship role (`.me` or `.partner`) using the off-main
/// `PeopleFaceIndex`, falling back cleanly to `nil`.
@MainActor
enum PartnerAvatarResolver {
    static func resolve(
        role: PersonRelation.Role = .partner,
        store: LibraryStore,
        decisions: any DecisionStore = LibraryDecisions.shared
    ) async -> FaceObservation? {
        let relations = PeopleRelationStore.relations(decisions)
        guard let personID = relations.personID(for: role) else { return nil }
        let keyFaceID = PeopleStoreActions.keyFaceID(for: personID, defaults: decisions)
        if let keyFaceID, let face = store.face(id: keyFaceID), !face.isDeleted {
            return face
        }
        let index = await store.peopleIndex()
        guard let coverID = index.coverFaceID(personID: personID, keyFaceID: keyFaceID) else { return nil }
        return store.face(id: coverID)
    }
}

/// Real partner face thumbnail with a warm `Paper.partner` ring, falling back
/// to a warm monogram badge (never a cold gray silhouette).
struct PartnerAvatarView: View {
    let face: FaceObservation?
    let name: String
    var size: CGFloat = 22

    private var initial: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return "" }
        return String(first).uppercased()
    }

    var body: some View {
        Group {
            if let face {
                PersonFace(face: face, size: size)
            } else {
                Circle()
                    .fill(Paper.partner.opacity(0.18))
                    .frame(width: size, height: size)
                    .overlay {
                        if initial.isEmpty {
                            Image(systemName: "heart.fill")
                                .font(.caption)
                                .foregroundStyle(Paper.partner)
                        } else {
                            Text(verbatim: initial)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Paper.partner)
                        }
                    }
            }
        }
        .overlay {
            Circle().strokeBorder(Paper.partner.opacity(0.65), lineWidth: 1.5)
        }
    }
}

@MainActor
@Observable
final class PartnerActivityModel {
    var items: [PartnerActivityItem] = []
    var partnerFace: FaceObservation?
    var unreadCount: Int { items.reduce(0) { $0 + ($1.isUnread ? 1 : 0) } }

    func refresh(container: ModelContainer, store: LibraryStore, decisions: any DecisionStore = LibraryDecisions.shared) async {
        let read = PartnerActivityFeed.readIDs(defaults: decisions)
        async let fetchedItems = PartnerActivityFeed.fetchFromStore(container: container, readIDs: read)
        async let fetchedFace = PartnerAvatarResolver.resolve(store: store, decisions: decisions)
        let (nextItems, nextFace) = await (fetchedItems, fetchedFace)
        guard !Task.isCancelled else { return }
        items = nextItems
        partnerFace = nextFace
    }

    func markRead(_ id: String, decisions: any DecisionStore = LibraryDecisions.shared) {
        PartnerActivityFeed.markRead(id, defaults: decisions)
        items = items.map { entry in
            guard entry.id == id, entry.isUnread else { return entry }
            return PartnerActivityItem(
                id: entry.id,
                kind: entry.kind,
                text: entry.text,
                timestamp: entry.timestamp,
                mediaID: entry.mediaID,
                tripID: entry.tripID,
                isUnread: false,
                isSealedBlindBox: entry.isSealedBlindBox
            )
        }
    }

    func markAllRead(decisions: any DecisionStore = LibraryDecisions.shared) {
        let unreadIDs = items.filter(\.isUnread).map(\.id)
        guard !unreadIDs.isEmpty else { return }
        PartnerActivityFeed.markAllRead(unreadIDs, defaults: decisions)
        items = items.map { entry in
            PartnerActivityItem(
                id: entry.id,
                kind: entry.kind,
                text: entry.text,
                timestamp: entry.timestamp,
                mediaID: entry.mediaID,
                tripID: entry.tripID,
                isUnread: false,
                isSealedBlindBox: entry.isSealedBlindBox
            )
        }
    }
}

private struct PartnerActivityWatcher: View {
    let model: PartnerActivityModel
    @Environment(LibraryStore.self) private var store
    @Environment(\.modelContext) private var modelContext

    private var refreshKey: Int {
        var hasher = Hasher()
        hasher.combine(store.serial)
        hasher.combine(store.writtenTextRevision)
        hasher.combine(store.relationRevision)
        hasher.combine(store.keyFaceRevision)
        hasher.combine(store.photoFaceRevision)
        return hasher.finalize()
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .task(id: refreshKey) {
                await model.refresh(container: modelContext.container, store: store)
            }
    }
}

/// Isolates `ContentView.body` from `windowWidth` while compacting Filter in narrow windows.
private struct AdaptiveLibraryFilterToolbarButton: View {
    let state: LibraryViewState

    var body: some View {
        LibraryFilterToolbarButton(compact: LibraryZoomControl.isCompactToolbar(forWindowWidth: state.windowWidth))
    }
}

private struct SidebarSettingsButton: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""
    @State private var isHovered = false

    var body: some View {
        SettingsLink {
            Image(systemName: "gearshape")
                .font(.callout)
                .foregroundStyle(isHovered ? Paper.ink : Paper.muted)
                .frame(width: 28, height: 28)
                .background(
                    isHovered ? Paper.wellHover : Color.clear,
                    in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(Motion.animation(Motion.settle, reduceMotion: reduceMotion), value: isHovered)
        .help(String(localized: "Settings"))
        .accessibilityLabel(String(localized: "Settings"))
        .accessibilityIdentifier("sidebar.settings")
    }
}

private struct PartnerActivityToolbarButton: View {
    let model: PartnerActivityModel
    let popover: ClampedPopoverState
    @Environment(SharingController.self) private var sharing: SharingController?
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""

    private var isSharedWithPartner: Bool {
        if case .shared = sharing?.phase { return true }
        return false
    }

    private var isVisible: Bool {
        isSharedWithPartner || !model.items.isEmpty
    }

    var body: some View {
        if isVisible {
            let label = AuthorNames.label(isOwn: false, myName: "", partnerName: partnerName)
            Button {
                popover.toggle(triggerIdentifier: "toolbar.partnerActivity")
            } label: {
                ZStack(alignment: .topTrailing) {
                    PartnerAvatarView(face: model.partnerFace, name: label, size: 22)
                    if model.unreadCount > 0 {
                        Circle()
                            .fill(Paper.partner)
                            .frame(width: 7, height: 7)
                            .overlay {
                                Circle().strokeBorder(Paper.canvas, lineWidth: 1)
                            }
                            .offset(x: 2, y: -2)
                            .accessibilityIdentifier("toolbar.partnerActivity.unreadDot")
                    }
                }
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
            }
            .help(String(localized: "Recent from \(label)"))
            .accessibilityLabel(String(localized: "Recent from \(label)"))
            .accessibilityIdentifier("toolbar.partnerActivity")
        }
    }
}

private struct PartnerActivityPopoverOverlay: View {
    let model: PartnerActivityModel
    let popover: ClampedPopoverState
    let onOpenChapter: (String) -> Void
    @Environment(SelectionModel.self) private var selection
    @Environment(LibraryStore.self) private var store
    @Environment(\.locale) private var locale
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""

    var body: some View {
        let partnerLabel = AuthorNames.label(isOwn: false, myName: "", partnerName: partnerName)
        ClampedPopoverOverlay(state: popover) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    PartnerAvatarView(face: model.partnerFace, name: partnerLabel, size: 24)
                    Text(partnerLabel)
                        .font(.headline)
                        .foregroundStyle(Paper.ink)
                    Spacer(minLength: 8)
                    if model.unreadCount > 0 {
                        Button(String(localized: "Mark all read")) {
                            model.markAllRead()
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                        .foregroundStyle(Paper.partner)
                        .accessibilityIdentifier("partnerActivity.markAllRead")
                    }
                }
                if model.items.isEmpty {
                    Text(String(localized: "No recent memories or replies yet."))
                        .font(.callout)
                        .foregroundStyle(Paper.muted)
                        .padding(.vertical, 12)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(model.items) { entry in
                                activityRow(entry)
                            }
                        }
                    }
                    .frame(maxHeight: 340)
                }
            }
            .padding(16)
            .frame(width: 320)
            .accessibilityIdentifier("partnerActivity.popover")
        }
        .onChange(of: selection.viewerRequest != nil) { _, opened in
            if opened { popover.dismiss() }
        }
        .onChange(of: selection.mapScope != nil) { _, _ in
            popover.dismiss()
        }
    }

    private func activityRow(_ entry: PartnerActivityItem) -> some View {
        PartnerActivityRow(
            entry: entry,
            media: entry.mediaID.flatMap { store.liveItem(id: $0) },
            kindLabel: kindLabel(entry.kind),
            locale: locale
        ) {
            open(entry)
        }
    }

    private func kindLabel(_ kind: PartnerActivityItem.Kind) -> String {
        switch kind {
        case .memory: return String(localized: "Memory")
        case .reply: return String(localized: "Reply")
        case .collectionMemory: return String(localized: "Chapter")
        }
    }

    private func open(_ entry: PartnerActivityItem) {
        model.markRead(entry.id)
        popover.dismiss()
        if let mediaID = entry.mediaID {
            let order: [String] = store.regularItems.map(\.id)
            selection.select(mediaID)
            selection.openViewer(mediaID, in: order.contains(mediaID) ? order : [mediaID], initialFocus: .reply)
        } else if let tripID = entry.tripID {
            onOpenChapter(tripID)
        }
    }
}

struct PartnerActivityRow: View {
    let entry: PartnerActivityItem
    let media: MediaItem?
    let kindLabel: String
    let locale: Locale
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                if let media {
                    ThumbnailView(item: media, width: 96, height: 96)
                        .frame(width: 44, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))
                } else {
                    RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous)
                        .fill(Paper.well)
                        .frame(width: 44, height: 44)
                        .overlay {
                            Image(systemName: "book.pages")
                                .font(.callout)
                                .foregroundStyle(Paper.partner)
                        }
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        if entry.isUnread {
                            Circle()
                                .fill(Paper.partner)
                                .frame(width: 6, height: 6)
                        }
                        Text(kindLabel)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Paper.partner)
                        Spacer(minLength: 4)
                        Text(entry.timestamp, format: .dateTime.month(.abbreviated).day().locale(locale))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Paper.muted)
                    }
                    if entry.isSealedBlindBox {
                        HStack(alignment: .top, spacing: 5) {
                            Image(systemName: "envelope")
                                .font(.caption)
                                .foregroundStyle(Paper.partner)
                                .inlineIcon()
                                .accessibilityHidden(true)
                            Text(entry.text)
                                .font(.caption)
                                .foregroundStyle(Paper.muted)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                    } else {
                        TranslatedTextBlock(
                            itemID: entry.id,
                            text: entry.text,
                            author: .partner,
                            glossary: TranslationGlossary.fromAuthorNames(myName: myName, partnerName: partnerName),
                            presentation: .compact(lineLimit: 2),
                            font: PaperType.comment,
                            foregroundStyle: Paper.ink
                        )
                        .multilineTextAlignment(.leading)
                    }
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isHovered ? Paper.wellHover : (entry.isUnread ? Paper.well : Paper.raised),
                in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(Motion.animation(Motion.settle, reduceMotion: reduceMotion), value: isHovered)
        .accessibilityIdentifier("partnerActivity.row.\(entry.id)")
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
