import AppKit
import SwiftUI

/// Coordinates AppKit `firstResponder` handoff and key routing into the
/// SwiftUI photo grid so clicking a photo after navigating via the sidebar
/// `NSOutlineView` lets `Delete`, `Esc`, and arrow keys reach
/// `LibraryGridInteraction`.
enum LibraryGridFocus {
    @MainActor
    static func shouldResignFirstResponder(_ responder: NSResponder?) -> Bool {
        responder is NSTextView || responder is NSTableView
    }

    @MainActor
    static func resignCompetingFirstResponder(in window: NSWindow?) {
        guard let window, shouldResignFirstResponder(window.firstResponder) else { return }
        window.makeFirstResponder(nil)
    }

    /// Returns `true` only for macOS SwiftUI Settings scenes (for example
    /// `com_apple_SwiftUI_Settings_window-1`), never for a `WindowGroup` whose
    /// Swift generic type signature happens to include a modifier named
    /// `*Settings*` (such as `TranslationSettingsOpenerModifier`).
    static func isSettingsWindowIdentifier(_ rawValue: String?) -> Bool {
        guard let rawValue else { return false }
        if rawValue.hasPrefix("SwiftUI.WindowGroup<") { return false }
        return rawValue.contains("Settings")
    }

    enum GridKeyAction: Equatable {
        case clearSelection
        case deleteWithConfirmation
    }

    /// Classifies plain `Esc` (53) and plain `Delete`/`Forward Delete` (51/117)
    /// when the Moments grid has selected photos and no text editor, sheet,
    /// viewer, or popover owns keyboard input.
    ///
    /// Note: unlike arrow keys, plain `Esc` and `Delete` have no action in the
    /// sidebar `List`, so they act on selected grid photos even when AppKit's
    /// `NavigationSplitView` sidebar `NSOutlineView` still holds focus after
    /// switching to Moments (matching `DeleteShortcutMonitor` for `⌘⌫`).
    static func gridKeyAction(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        page: SidebarDestination,
        hasSelection: Bool,
        isViewerOpen: Bool,
        hasPendingDeletion: Bool,
        isEditingText: Bool,
        hasSheetOrPopover: Bool
    ) -> GridKeyAction? {
        guard page == .library,
              hasSelection,
              !isViewerOpen,
              !hasPendingDeletion,
              !isEditingText,
              !hasSheetOrPopover,
              modifiers.intersection([.command, .option, .control, .shift]).isEmpty else { return nil }
        switch keyCode {
        case 53:
            return .clearSelection
        case 51, 117:
            return .deleteWithConfirmation
        default:
            return nil
        }
    }
}

extension View {
    /// Keyboard for a Library-style photo grid: arrow keys move the
    /// selection, Space or Return opens the photo, Esc clears the selection,
    /// Command-A selects all and Delete (or ⌘⌫ without asking) deletes the
    /// selection. Clicks and drags between photos are
    /// `libraryMarqueeSelection`'s.
    func libraryGridInteraction(state: LibraryViewState, proxy: ScrollViewProxy) -> some View {
        modifier(LibraryGridInteraction(state: state, proxy: proxy))
    }

    /// Keeps `state.gridColumns` (for the grid and the up and down arrows)
    /// in step with the chosen photos per row, capped by what the window has
    /// room for. On the scroll view's content, not a section, so it holds
    /// while every heading is scrolled away.
    func reportsLibraryGridColumns(to state: LibraryViewState) -> some View {
        modifier(LibraryGridColumnsReporter(state: state))
    }
}

private struct LibraryGridColumnsReporter: ViewModifier {
    let state: LibraryViewState

    func body(content: Content) -> some View {
        content.background {
            LibraryGridColumnsObserver(state: state)
        }
    }
}

/// Zero-size observer holding `@AppStorage` for the chosen column count so
/// zoom changes never re-evaluate the scroll content modifier chain.
private struct LibraryGridColumnsObserver: View {
    @Environment(ViewerFlight.self) private var flight: ViewerFlight?
    let state: LibraryViewState
    @AppStorage(LibraryThumbnailSize.storageKey) private var chosen = LibraryThumbnailSize.defaultColumns

    var body: some View {
        let activeChosen = state.chosenGridColumns ?? chosen
        let columns = LibraryThumbnailSize.shown(chosen: activeChosen, windowWidth: state.windowWidth).columns
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onChange(of: chosen) { _, updated in
                if state.chosenGridColumns != updated {
                    state.chosenGridColumns = updated
                }
            }
            .onChange(of: columns, initial: true) { _, columns in
                flight?.clearRecentCellCache()
                guard !state.isCanvasPinching else { return }
                if state.gridColumns != columns {
                    state.gridColumns = columns
                    state.marquee.layoutChanged()
                }
            }
    }
}

private struct LibraryGridInteraction: ViewModifier {
    @Environment(SelectionModel.self) private var selection
    @Environment(ClampedPopoverState.self) private var filterPopover: ClampedPopoverState?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.modelContext) private var modelContext
    @Environment(\.undoManager) private var undoManager
    @Environment(\.photoDeletionScope) private var deletionScope
    let state: LibraryViewState
    let proxy: ScrollViewProxy
    @FocusState private var isFocused: Bool
    @State private var keyMonitor = KeyMonitorBox()

    private final class KeyMonitorBox {
        var token: Any?
        func remove() {
            if let token {
                NSEvent.removeMonitor(token)
                self.token = nil
            }
        }
        deinit {
            if let token { NSEvent.removeMonitor(token) }
        }
    }

    func body(content: Content) -> some View {
        content
            .focusable()
            .focusEffectDisabled()
            .focused($isFocused)
            // Keys typed into a memory under a photo bubble up to here;
            // they belong to the text, not to the grid.
            .onMoveCommand { direction in
                guard selection.viewerRequest == nil, !Self.isEditingText else { return }
                state.onCancelPinchForInteraction?()
                move(direction)
            }
            .onExitCommand {
                guard selection.viewerRequest == nil, !Self.isEditingText else { return }
                state.onCancelPinchForInteraction?()
                selection.clear()
            }
            .onKeyPress(.space) {
                state.onCancelPinchForInteraction?()
                return openFocused()
            }
            .onKeyPress(.return) {
                state.onCancelPinchForInteraction?()
                return openFocused()
            }
            // Delete asks first and ⌘⌫ deletes at once, as in Photos.
            .onKeyPress(keys: [.delete, .deleteForward]) { press in
                state.onCancelPinchForInteraction?()
                return deleteSelection(confirm: !press.modifiers.contains(.command))
            }
            // Edit ▸ Delete.
            .onDeleteCommand {
                state.onCancelPinchForInteraction?()
                _ = deleteSelection(confirm: true)
            }
            .onReceive(NotificationCenter.default.publisher(for: .momentsDeleteWithoutAsking)) { _ in
                state.onCancelPinchForInteraction?()
                _ = deleteSelection(confirm: false)
            }
            .onCommand(#selector(NSResponder.selectAll(_:))) {
                state.onCancelPinchForInteraction?()
                selection.select(state.orderedItemIDs, focus: selection.focusedItemID)
            }
            // A click on a photo makes the grid the keyboard target; the
            // viewer keeps the keys while it is open. Resigning a sidebar
            // outline view first ensures SwiftUI's `@FocusState` actually
            // receives AppKit key events (`Delete`, `Esc`, arrows) after
            // switching to Moments from the sidebar.
            .onChange(of: selection.focusedItemID) { _, focused in
                guard focused != nil, selection.viewerRequest == nil, !Self.isEditingText else { return }
                focusGrid()
            }
            .onAppear {
                installKeyMonitor()
                guard selection.focusedItemID != nil, selection.viewerRequest == nil, !Self.isEditingText else { return }
                focusGrid()
            }
            .onDisappear {
                keyMonitor.remove()
            }
            .background {
                LibraryViewerReturnObserver(proxy: proxy, isFocused: $isFocused)
            }
    }

    private func installKeyMonitor() {
        guard keyMonitor.token == nil else { return }
        keyMonitor.token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated {
                handleGridKey(event)
            }
        }
    }

    private func handleGridKey(_ event: NSEvent) -> NSEvent? {
        guard let window = event.window, window.isKeyWindow,
              !LibraryGridFocus.isSettingsWindowIdentifier(window.identifier?.rawValue) else { return event }
        let hasVisibleChildPopover = (window.childWindows ?? []).contains { child in
            child.isVisible && child.className.contains("Popover")
        }
        let hasSheetOrPopover = window.attachedSheet != nil
            || filterPopover?.isPresented == true
            || hasVisibleChildPopover
        guard let action = LibraryGridFocus.gridKeyAction(
            keyCode: event.keyCode,
            modifiers: event.modifierFlags,
            page: selection.page,
            hasSelection: !selection.selectedItemIDs.isEmpty,
            isViewerOpen: selection.viewerRequest != nil,
            hasPendingDeletion: selection.pendingDeletion != nil,
            isEditingText: window.firstResponder is NSText,
            hasSheetOrPopover: hasSheetOrPopover
        ) else { return event }

        #if DEBUG
        FlashProbe.noteEventIfNeeded(event)
        #endif
        state.onCancelPinchForInteraction?()
        switch action {
        case .clearSelection:
            selection.clear()
            return nil
        case .deleteWithConfirmation:
            return deleteSelection(confirm: true) == .handled ? nil : event
        }
    }

    private func focusGrid() {
        LibraryGridFocus.resignCompetingFirstResponder(in: NSApp.keyWindow)
        isFocused = true
        DispatchQueue.main.async {
            guard selection.focusedItemID != nil, selection.viewerRequest == nil, !Self.isEditingText else { return }
            LibraryGridFocus.resignCompetingFirstResponder(in: NSApp.keyWindow)
            isFocused = true
        }
    }

    private static var isEditingText: Bool {
        NSApp.keyWindow?.firstResponder is NSTextView
    }

    private func move(_ direction: MoveCommandDirection) {
        let mapped: LibraryGridNavigation.Direction
        switch direction {
        case .left: mapped = .left
        case .right: mapped = .right
        case .up: mapped = .up
        case .down: mapped = .down
        @unknown default: return
        }
        guard let next = LibraryGridNavigation.move(
            from: selection.focusedItemID,
            mapped,
            sections: state.gridSections,
            columns: state.gridColumns,
            lead: state.gridLead.flatMap { lead in
                let section = state.pinchSnapshot?.sections.first { $0.id == lead.sectionID }
                return section?.itemIDs.first.map { (firstID: $0, blanks: lead.blanks) }
            }
        ) else { return }
        selection.select(next)
        selection.anchorItemID = next
        if reduceMotion {
            proxy.scrollTo("item:\(next)", anchor: nil)
        } else {
            withAnimation(Motion.quick) { proxy.scrollTo("item:\(next)", anchor: nil) }
        }
    }

    private func deleteSelection(confirm: Bool) -> KeyPress.Result {
        guard selection.viewerRequest == nil, selection.pendingDeletion == nil, !Self.isEditingText,
              !selection.selectedItemIDs.isEmpty else { return .ignored }
        let shown = state.orderedItemIDs.filter(selection.selectedItemIDs.contains)
        PhotoDeletion.request(deletionScope(shown), confirm: confirm, selection: selection, context: modelContext, undoManager: undoManager)
        return .handled
    }

    private func openFocused() -> KeyPress.Result {
        guard selection.viewerRequest == nil, !Self.isEditingText, let focused = selection.focusedItemID,
              state.orderedItemIDs.contains(focused) else { return .ignored }
        selection.openViewer(focused, in: state.viewerItemIDs)
        return .handled
    }
}

/// Zero-size observer isolating `selection.viewerRequest` from
/// `LibraryGridInteraction.body` so opening, paging or closing the viewer
/// never invalidates the grid scroll view modifier chain.
private struct LibraryViewerReturnObserver: View {
    @Environment(SelectionModel.self) private var selection
    let proxy: ScrollViewProxy
    var isFocused: FocusState<Bool>.Binding

    var body: some View {
        let isOpen = selection.viewerRequest != nil
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onChange(of: isOpen) { _, open in
                guard !open, let focused = selection.focusedItemID else { return }
                proxy.scrollTo("item:\(focused)", anchor: nil)
                isFocused.wrappedValue = true
            }
    }
}

/// The window subtitle: the page's own line, or "216 items selected" while
/// photos are selected, like Photos. A modifier of its own, so the selection
/// changing during a rubber-band drag updates the title bar without
/// rebuilding the page under it.
struct LibrarySelectionSubtitle: ViewModifier {
    @Environment(SelectionModel.self) private var selection
    let idle: String

    func body(content: Content) -> some View {
        let count = selection.selectedItemIDs.count
        content
            .navigationSubtitle(count > 0 ? String(localized: "\(count) items selected") : idle)
            // Tests read the count here; people see it in the title bar.
            .background(alignment: .topLeading) {
                Text(String(count))
                    .font(.system(size: 1)) // design-allow: font-size 给测试读的隐形文字
                    .foregroundStyle(.clear)
                    .allowsHitTesting(false)
                    .accessibilityValue(String(count))
                    .accessibilityIdentifier("library.selectionCount")
            }
    }
}

/// Menu-bar zoom actions published by `LibraryZoomControl` while the Moments
/// grid is visible, so View › Zoom In (⌘+) and Zoom Out (⌘−) stay in sync with
/// the toolbar zoom slider without colliding with the photo viewer.
@MainActor
@Observable
final class LibraryZoomCommands {
    var canZoomIn = false
    var canZoomOut = false
    var zoomIn: (() -> Void)?
    var zoomOut: (() -> Void)?

    func reset() {
        canZoomIn = false
        canZoomOut = false
        zoomIn = nil
        zoomOut = nil
    }
}

/// The toolbar's thumbnail size control: − slider +, with ⌘− and ⌘+ like
/// Photos. A wider window has more steps toward small photos.
struct LibraryZoomControl: View {
    @Environment(SelectionModel.self) private var selection
    @Environment(LibraryZoomCommands.self) private var zoomCommands: LibraryZoomCommands?
    @AppStorage(LibraryThumbnailSize.storageKey) private var chosen = LibraryThumbnailSize.defaultColumns
    let state: LibraryViewState

    /// While the large viewer is open, ⌘− and ⌘+ zoom the photo instead.
    private func shortcut(_ key: KeyEquivalent) -> KeyboardShortcut? {
        selection.viewerRequest == nil ? KeyboardShortcut(key, modifiers: .command) : nil
    }

    /// The window's steps, smallest photos first, as the slider runs.
    private var steps: [Int] { LibraryThumbnailSize.steps(windowWidth: state.windowWidth).reversed() }

    private var effectiveChosen: Int { state.chosenGridColumns ?? chosen }

    private var position: Int {
        let shown = state.pinchPreviewColumns
            ?? LibraryThumbnailSize.shown(chosen: effectiveChosen, windowWidth: state.windowWidth).columns
        return steps.firstIndex(of: shown) ?? 0
    }

    private var chosenBinding: Binding<Int> {
        Binding(
            get: { effectiveChosen },
            set: { next in
                state.onCancelPinchForInteraction?()
                state.chosenGridColumns = next
                if chosen != next { chosen = next }
            }
        )
    }

    static let compactToolbarWidthThreshold: CGFloat = 1140
    static let principalGridToolbarWidthThreshold: CGFloat = 1360

    static func isCompactToolbar(forWindowWidth windowWidth: CGFloat) -> Bool {
        windowWidth > 0 && windowWidth < compactToolbarWidthThreshold
    }

    static func sliderWidth(forWindowWidth windowWidth: CGFloat) -> CGFloat {
        isCompactToolbar(forWindowWidth: windowWidth) ? 44 : 90
    }

    static func usesCompactBrowseModeSegments(forWindowWidth windowWidth: CGFloat, showsZoomControl: Bool) -> Bool {
        showsZoomControl && isCompactToolbar(forWindowWidth: windowWidth)
    }

    static func usesPrincipalBrowseMode(forWindowWidth windowWidth: CGFloat, showsZoomControl: Bool) -> Bool {
        let minWidth = showsZoomControl ? principalGridToolbarWidthThreshold : compactToolbarWidthThreshold
        return windowWidth == 0 || windowWidth >= minWidth
    }

    var body: some View {
        let canOut = position > 0
        let canIn = position < steps.count - 1
        let compact = Self.isCompactToolbar(forWindowWidth: state.windowWidth)
        HStack(spacing: compact ? 2 : 6) {
            Button { zoom(-1) } label: { Image(systemName: "minus.magnifyingglass") }
                .disabled(!canOut)
                .help(String(localized: "Smaller thumbnails (⌘−)"))
                .accessibilityLabel(String(localized: "Smaller thumbnails", table: "MainWindow"))
                .accessibilityIdentifier("library.zoom-out")
            Slider(
                value: Self.sliderBinding(steps: steps, position: position, chosen: chosenBinding),
                in: 0...Double(max(steps.count - 1, 1))
            )
            .controlSize(compact ? .small : .regular)
            .frame(width: Self.sliderWidth(forWindowWidth: state.windowWidth))
            .accessibilityLabel(String(localized: "Thumbnail size"))
            .accessibilityIdentifier("library.zoom")
            Button { zoom(1) } label: { Image(systemName: "plus.magnifyingglass") }
                .keyboardShortcut(shortcut("="))
                .disabled(!canIn)
                .help(String(localized: "Larger thumbnails (⌘+)"))
                .accessibilityLabel(String(localized: "Larger thumbnails", table: "MainWindow"))
                .accessibilityIdentifier("library.zoom-in")
        }
        .onChange(of: [position, steps.count, Int(state.windowWidth)], initial: true) { _, _ in
            syncMenuCommands(canIn: canIn, canOut: canOut)
        }
        .onDisappear {
            zoomCommands?.reset()
        }
    }

    private func syncMenuCommands(canIn: Bool, canOut: Bool) {
        guard let zoomCommands else { return }
        zoomCommands.canZoomIn = canIn
        zoomCommands.canZoomOut = canOut
        zoomCommands.zoomIn = { zoom(1) }
        zoomCommands.zoomOut = { zoom(-1) }
    }

    static func sliderBinding(steps: [Int], position: Int, chosen: Binding<Int>) -> Binding<Double> {
        Binding(
            get: { Double(position) },
            set: { newValue in
                guard !steps.isEmpty else { return }
                let next = steps[min(max(Int(newValue.rounded()), 0), steps.count - 1)]
                if next != chosen.wrappedValue {
                    chosen.wrappedValue = next
                }
            }
        )
    }

    private func zoom(_ step: Int) {
        state.onCancelPinchForInteraction?()
        let current = effectiveChosen
        if let next = LibraryThumbnailSize.zoomed(chosen: current, by: step, windowWidth: state.windowWidth),
           next != current {
            state.chosenGridColumns = next
            if chosen != next { chosen = next }
        }
    }
}
