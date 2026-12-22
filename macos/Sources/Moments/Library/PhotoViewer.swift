import AppKit
import AVKit
import Combine
import MomentsCore
import Photos
import PhotosUI
import SwiftData
import SwiftUI

/// The large view of one photo, opened by a double click, Space or Return:
/// a card over the dimmed window with the photo on the left and what is
/// known about it on the right. The arrow keys page through the photos the
/// screen showed; Esc, ⌘[, ⌘↑, Space or a click outside the card closes it;
/// Z toggles between current zoom and 100% actual size; period (.) toggles
/// favorite; ⌘I shows or hides the info column; ⌥S shows or hides the bottom
/// thumbnail strip.
struct PhotoViewer: View {
    @Environment(SelectionModel.self) private var selection
    @Environment(PhotoStackModel.self) private var stacks
    @Environment(LibraryStore.self) private var store
    @Environment(\.modelContext) private var modelContext
    @Environment(\.undoManager) private var undoManager
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(ViewerFlight.self) private var flight: ViewerFlight?
    @Environment(ViewerCommands.self) private var viewerCommands: ViewerCommands?
    let request: ViewerRequest
    let libraryState: LibraryViewState
    @State private var item: MediaItem?
    @State private var image: NSImage?
    /// The small picture under `image` while the sharp one fades in over it.
    @State private var softImage: NSImage?
    @State private var sharpOpacity: Double = 1
    /// A new one for every photo shown, so a fade still pending for the
    /// last photo never applies to the next.
    @State private var revealID = 0
    /// The sharp image of the open photo is still being read or downloaded.
    @State private var isLoadingSharp = false
    /// Over once the column's lines have come in after opening; paging
    /// shows the next photo's lines at once.
    @State private var hasEntered = false
    /// Flips true once the opening GPU flight settles so heavy AppKit controls
    /// (`PhotoInfoPanel`'s interactive fields/mini-map, `pagingButtons`'s
    /// `.regularMaterial`) never block the 0.24 s open animation.
    @State private var hasSettledOpenFlight = false
    /// Unscaled local coordinate space inside `viewerShell`, immune to
    /// `PhotoViewerOverlay`'s `.scale(0.985 -> 1.0)` entrance transition so
    /// `photoMoved` reports the settled destination rect without mid-flight
    /// retarget storms.
    private static let shellCoordinateSpace = "moments.viewer.shell"
    /// This viewer, for the flight's bookkeeping.
    @State private var viewerID = UUID()
    /// Why the open photo shows only small, or its video doesn't play: the
    /// thumbnail stays, with one line on it saying why.
    @State private var originalProblem: OriginalProblem?
    /// Bumped to load the original again: "Try Again", a disk that comes
    /// back, or the Mac coming online.
    @State private var reloads = 0
    /// The video request whose answer still counts; an older one's is dropped.
    @State private var videoRequest = UUID()
    @State private var videoRequestID: PHImageRequestID?
    @State private var videoStartTask: Task<Void, Never>?
    @State private var isLoadingVideo = false
    @State private var player: AVPlayer?
    /// Follows the open video's player item, so a video that came but won't
    /// play says why.
    @State private var playbackWatch: Task<Void, Never>?
    @State private var scopedURL: URL?
    /// Live Photo motion playback (A-13): folder paired `.MOV` or Apple Photos `PHLivePhoto`.
    @State private var livePhoto: PHLivePhoto?
    @State private var livePhotoRequest = UUID()
    @State private var livePhotoRequestID: PHImageRequestID?
    @State private var liveStartTask: Task<Void, Never>?
    @State private var liveVideoPlayer: AVPlayer?
    @State private var liveScopedURL: URL?
    @State private var livePlaybackEndObserver: NSObjectProtocol?
    @State private var isPlayingLivePhoto = false
    @State private var isLivePhotoMuted = false
    @State private var isHoveringLivePill = false
    @State private var isPressingLivePhoto = false
    @State private var liveHoldTask: Task<Void, Never>?
    @State private var isHovering = false
    /// The photo's zoom lives in the system zoom container (`PhotoZoomView`);
    /// SwiftUI only hears whether it is at fit, zoomed or at the most.
    @State private var zoomController = PhotoZoomController()
    @State private var zoomState = PhotoZoomState.fit
    /// Remembered magnification before pressing Z to jump to 100% actual size.
    @State private var zoomBeforeActualSizeToggle: Double?
    /// Non-observed runtime state (hover point, open timestamp, local event
    /// monitor) kept out of `@State` so Frame 0 and pointer movement never
    /// invalidate `PhotoViewer.body`.
    @State private var runtimeBox = ViewerRuntimeBox()
    @State private var shellSize: CGSize = .zero
    @State private var areaSize: CGSize = .zero
    @State private var responderObserver = ViewerResponderObserver()
    @State private var isFirstResponderText = false
    @State private var isSheetOrModalKeyWindow = false
    /// Whether the right-hand info column is visible (toggled by ⌘I).
    @State private var showingInfo = true
    /// Whether the bottom thumbnail strip is visible (toggled by ⌥S).
    @AppStorage(ViewerFilmstripStorage.key) private var showingThumbnails = false
    /// Mirrors the open photo's favorite state so the header button and menu stay in sync.
    @State private var isFavorite = false
    /// The neighbouring photos, ready to slide in beside the open one.
    @State private var previousImage: NSImage?
    @State private var nextImage: NSImage?
    /// How far the strip of photos has slid sideways: follows two fingers on
    /// the trackpad, then animates a whole page or springs back.
    @State private var pageOffset: CGFloat = 0
    /// The page turn being animated, finished at once if another one starts.
    @State private var pendingPage: Int?
    @State private var pageToken = UUID()
    @State private var swipeAxis = SwipeAxis.undecided
    @State private var lastSwipeStep: CGFloat = 0
    @State private var swipeSpeed = ViewerSwipeSpeed()
    @State private var lastWheelPage = Date.distantPast
    @State private var isEditingInfo = false
    /// The postcard sheet is open over the viewer; keys and the wheel are its own.
    @State private var isMakingPostcard = false
    /// One-shot initial focus requested when opening (e.g. `.reply` from Partner Activity).
    @State private var pendingInitialFocus: ViewerInitialFocus?
    /// The shots of the open photo's stack, oldest first.
    @State private var stackMembers: [MediaItem] = []
    @FocusState private var isFocused: Bool

    init(
        request: ViewerRequest,
        libraryState: LibraryViewState,
        initialItem: MediaItem? = nil,
        initialBounds: CGRect = .zero,
        initialPaging: StackPaging = .empty,
        initialReduceMotion: Bool = false,
        initialInFlight: Bool = false
    ) {
        self.request = request
        self.libraryState = libraryState
        _item = State(initialValue: initialItem)
        _image = State(initialValue: Self.bestCachedImage(for: request.itemID))
        _isFavorite = State(initialValue: initialItem?.isFavorite ?? false)
        _paging = State(initialValue: initialPaging)
        _pendingInitialFocus = State(initialValue: request.initialFocus)
        if initialBounds.width > 0, initialBounds.height > 0 {
            _shellSize = State(initialValue: initialBounds.size)
            let showsThumbnails = UserDefaults.standard.bool(forKey: ViewerFilmstripStorage.key)
            let bottomInset: CGFloat = showsThumbnails ? PhotoFilmstripLayout.Metrics.mac.barHeight + 1 : 0
            _areaSize = State(initialValue: MacHeroLayout.viewerImageAreaSize(
                in: initialBounds,
                infoPanelWidth: MacHeroLayout.viewerInfoPanelWidth,
                bottomInset: bottomInset
            ))
        }
        let effectiveReduceMotion = initialReduceMotion && !ViewerFlight.forcesMotion
        _hasSettledOpenFlight = State(initialValue: effectiveReduceMotion || !initialInFlight)
    }

    /// A text field in the column has the keyboard: Esc and the arrows are its own.
    private var isEditingText: Bool {
        isEditingInfo || libraryState.focusedMemoryItemID != nil
    }

    /// A text field or text view in this window is being typed in.
    private var isTyping: Bool {
        isEditingText || isFirstResponderText || Self.responderState().isTextOrPopover
    }

    /// A modal sheet or delete confirmation alert is presented over the viewer.
    private var hasModalOverlay: Bool {
        Self.hasModalOverlay(
            isMakingPostcard: isMakingPostcard,
            hasPendingDeletion: selection.pendingDeletion != nil,
            hasLocationSheet: selection.locationItemIDs != nil,
            hasDateAdjustmentSheet: selection.dateAdjustmentItemIDs != nil,
            hasAttachedSheet: isSheetOrModalKeyWindow
        )
    }

    static func hasModalOverlay(
        isMakingPostcard: Bool,
        hasPendingDeletion: Bool,
        hasLocationSheet: Bool,
        hasDateAdjustmentSheet: Bool,
        hasAttachedSheet: Bool = false
    ) -> Bool {
        isMakingPostcard || hasPendingDeletion || hasLocationSheet || hasDateAdjustmentSheet || hasAttachedSheet
    }

    /// Shows the burst stack strip only when the bottom filmstrip is closed,
    /// because the filmstrip already expands burst shots and stacking both bars
    /// takes 127 pt in a 900×600 window.
    static func showsStackStrip(hasMultipleStackMembers: Bool, showingFilmstrip: Bool) -> Bool {
        hasMultipleStackMembers && !showingFilmstrip
    }

    /// Collapses the floating zoom bar at 1.0× fit and keeps it persistently
    /// visible once the photo is zoomed in.
    static func showsZoomBar(isVideo: Bool, hasImage: Bool, zoomState: PhotoZoomState) -> Bool {
        !isVideo && hasImage && zoomState.isZoomed
    }

    /// Maps `⌘=` / `⌘+` (+1) and `⌘-` (-1) keyboard shortcuts so zoom works
    /// even when the floating zoom bar is collapsed at 1.0× fit.
    static func zoomShortcutDirection(
        modifiers: NSEvent.ModifierFlags,
        charactersIgnoringModifiers: String?
    ) -> Int? {
        guard let key = charactersIgnoringModifiers else { return nil }
        if (modifiers == .command || modifiers == [.command, .shift]), (key == "=" || key == "+") {
            return 1
        }
        if modifiers == .command, key == "-" {
            return -1
        }
        return nil
    }

    /// True when a key-down event targets the viewer's own titled window rather
    /// than a popover, menu, or separate titled window such as Settings.
    static func shouldHandleKeyEvent(in eventWindow: NSWindow?, hostWindow: NSWindow?) -> Bool {
        guard let eventWindow, eventWindow.styleMask.contains(.titled) else { return false }
        if let hostWindow {
            return eventWindow === hostWindow
        }
        return true
    }

    /// Restores keyboard focus to the viewer when a text input or popover gives
    /// up focus while no other editor or modal overlay is active.
    static func shouldRestoreFocus(
        wasActive: Bool,
        isActive: Bool,
        isOtherEditingActive: Bool,
        hasModalOverlay: Bool
    ) -> Bool {
        wasActive && !isActive && !isOtherEditingActive && !hasModalOverlay
    }

    private var canZoomPhoto: Bool {
        player == nil && image != nil
    }

    private static func responderState() -> ViewerResponderState {
        ViewerResponderObserver.currentState()
    }

    /// The request as it is now. The event monitor keeps the copy of this view
    /// taken when it was installed, whose `request` never changes; the model
    /// is shared, so reading through it is always current.
    private var live: ViewerRequest { selection.viewerRequest ?? request }

    /// The pages and each stack's shots, folded once when the order or the
    /// stacks change, so hovering and swiping stay cheap.
    @State private var paging = StackPaging.empty
    /// Bumped whenever `paging` changes, so the filmstrip avoids re-indexing on every redraw.
    @State private var pagingGeneration = 0

    /// The active item ID mapped into `paging` (resolving folded cross-partner
    /// counterpart IDs to their displayed primary when present in the strip).
    private var pagingItemID: String {
        paging.page(of: live.itemID) != nil ? live.itemID : stacks.primaryID(for: live.itemID)
    }

    /// The open photo's stack as the screen showed it: its shots, oldest first.
    private var stackShots: [String] { paging.shots(of: pagingItemID) }

    /// The burst the open photo belongs to, when the screen showed more than
    /// one of its shots.
    private var stack: PhotoStack? {
        stackShots.count > 1 ? stacks.stack(containing: pagingItemID) : nil
    }

    /// Where the open photo sits among the pages, whichever shot of a stack is open.
    private var index: Int? { paging.page(of: pagingItemID) }

    private var hasPrevious: Bool { neighbourID(-1) != nil }
    private var hasNext: Bool { neighbourID(1) != nil }

    /// The photo an arrow or swipe leads to: inside a stack its next shot,
    /// as the strip shows them, then the next page.
    private func neighbourID(_ offset: Int) -> String? {
        paging.neighbour(of: pagingItemID, offset: offset)
    }

    /// Screens hand over every photo they show, a stack's shots included;
    /// the viewer folds cross-partner duplicates and burst stacks the way the
    /// grid does.
    @discardableResult
    private func rebuildPaging() -> StackPaging {
        let next = stacks.cachedPaging(for: live.itemIDs)
        if next != paging {
            paging = next
            pagingGeneration &+= 1
        }
        return next
    }

    /// The cell that stands for a photo in the grid: a stack's cover, or its
    /// first shot shown when the cover was filtered out.
    private func gridCell(_ id: String, in paging: StackPaging) -> String {
        let canonical = paging.page(of: id) != nil ? id : stacks.primaryID(for: id)
        return paging.page(of: canonical).map { paging.pages[$0].id } ?? canonical
    }

    var body: some View {
        viewerShell
            .onChange(of: zoomState.isZoomed) { _, zoomed in
                if zoomed, isPlayingLivePhoto {
                    stopLivePhotoPlayback()
                }
            }
            .onDisappear {
                flight?.retire(viewerID)
                stopVideo()
                removeEventMonitor()
                responderObserver.stop()
                viewerCommands?.reset()
                stacks.dismissLastChange()
                if let currentID = item?.id, libraryState.focusedMemoryItemID == currentID {
                    libraryState.focusedMemoryItemID = nil
                }
            }
    }

    private var viewerShell: some View {
        let backdropStyle = ViewerBackdropStyle.resolved(for: colorScheme)
        let cardPadding = MacHeroLayout.viewerCardPadding(for: shellSize)
        return ZStack {
            // Transparent hit target over the blurred margin; a click there closes it.
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { close() }
                .accessibilityHidden(true)

            VStack(spacing: 0) {
                headerBar
                    .background(Paper.canvas)
                HStack(spacing: 0) {
                    imageArea
                    if showingInfo {
                        infoPanel
                            .frame(width: 340)
                            .frame(maxHeight: .infinity, alignment: .top)
                            .background(Paper.raised)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: backdropStyle.cardCornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: backdropStyle.cardCornerRadius, style: .continuous)
                    .strokeBorder(backdropStyle.cardBorderColor.opacity(backdropStyle.cardBorderOpacity))
            )
            // Flatten header, image well, photo backing and info column into one
            // composited surface so `.transition(.opacity)` fades the floating
            // card uniformly over dark surfaces (e.g. the map) without multi-layer
            // alpha stacking between Paper.canvas, Paper.well and Paper.raised.
            .compositingGroup()
            // Hardware-composited rounded card shadow (`CALayer.shadowPath`) so
            // `.scale(0.985 -> 1.0)` entrance/exit transitions never re-blur a
            // full-window radius-24 shadow through RenderBox every frame.
            .background { ViewerCardShadow(style: backdropStyle, isVisible: selection.viewerRequest != nil) }
            // Undo for a person changed in the column, over the card.
            .overlay(alignment: .bottom) { CorrectionUndoBar() }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("viewer")
            // Floating card inset by 3% of the window's shorter side (clamped
            // 12–40 pt), over the native HUD blur backdrop in PhotoViewerOverlay.
            .padding(cardPadding)
        }
        .background { ViewerWindowProbe { runtimeBox.hostWindow = $0 } }
        .onGeometryChange(for: CGSize.self) { proxy in
            proxy.size
        } action: { size in
            if size.width > 0, size.height > 0, shellSize != size {
                shellSize = size
            }
        }
        .coordinateSpace(name: Self.shellCoordinateSpace)
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .sheet(isPresented: $isMakingPostcard, onDismiss: { isFocused = true }) {
            if let item {
                PostcardSheet(item: item)
            }
        }
        .onAppear {
            // The photo is there in the first frame, so it can fly out of
            // its cell: the full image when it is ready, else the grid's.
            runtimeBox.openedAt = Date()
            if item == nil, let liveItem = store.liveItem(id: request.itemID), !liveItem.isDeleted {
                item = liveItem
                isFavorite = currentPhotoIsFavorite
            }
            if image == nil {
                image = Self.bestCachedImage(for: request.itemID)
            }
            if shellSize == .zero, let bounds = flight?.bounds, bounds.width > 0, bounds.height > 0 {
                shellSize = bounds.size
            }
            if areaSize == .zero, let bounds = flight?.bounds, bounds.width > 0, bounds.height > 0 {
                let bottomInset: CGFloat = showingThumbnails ? PhotoFilmstripLayout.Metrics.mac.barHeight + 1 : 0
                areaSize = MacHeroLayout.viewerImageAreaSize(
                    in: bounds,
                    infoPanelWidth: showingInfo ? MacHeroLayout.viewerInfoPanelWidth : 0,
                    bottomInset: bottomInset
                )
            }
            if reduceMotion && !ViewerFlight.forcesMotion, !hasSettledOpenFlight {
                hasSettledOpenFlight = true
            }
            if !isFocused {
                isFocused = true
            }
            _ = selection.consumeViewerInitialFocus()
            if request.showInfo && !showingInfo {
                showingInfo = true
            }
            if let pending = pendingInitialFocus {
                if !showingInfo { showingInfo = true }
                if pending == .memory {
                    pendingInitialFocus = nil
                    focusMemoryEditor()
                }
            }
            installEventMonitor()
            startResponderObserver()
            registerCommands()
            if paging.orderedItemIDs.isEmpty {
                rebuildPaging()
            }
            // An Undo offer from earlier (the Library's Unstack) is not about this photo.
            stacks.dismissLastChange()
            #if DEBUG
            let token = PageProbe.phaseToken
            PageProbe.shellReady(token: token)
            #endif
        }
        .task {
            if !hasSettledOpenFlight {
                await TransitionFreezeGate.shared.waitUntilSettled()
                guard !Task.isCancelled else { return }
                // Let `PhotoZoomView` mount on the landing tick first, then
                // upgrade `PhotoInfoPanel` and `pagingButtons` on the next frame.
                try? await Task.sleep(for: .milliseconds(20))
                guard !Task.isCancelled else { return }
                hasSettledOpenFlight = true
            }
            let remaining = max(0, 0.5 - Date().timeIntervalSince(runtimeBox.openedAt))
            if remaining > 0 {
                try? await Task.sleep(for: .seconds(remaining))
            }
            guard !Task.isCancelled else { return }
            hasEntered = true
        }
        // When a field in the column (including CommentComposer or a popover)
        // lets go of the keyboard, the arrows page again.
        .onChange(of: isEditingText) { _, editing in
            if !editing && !hasModalOverlay { isFocused = true }
            syncCommands()
        }
        .onChange(of: isFirstResponderText) { wasActive, active in
            if Self.shouldRestoreFocus(
                wasActive: wasActive,
                isActive: active,
                isOtherEditingActive: isEditingText,
                hasModalOverlay: hasModalOverlay
            ) {
                isFocused = true
            }
            syncCommands()
        }
        .onChange(of: hasModalOverlay) { wasModal, isModal in
            if wasModal && !isModal && !isTyping {
                isFocused = true
            }
            syncCommands()
        }
        .onChange(of: player != nil) { _, _ in syncCommands() }
        .onChange(of: image != nil) { _, _ in syncCommands() }
        .onChange(of: showingThumbnails) { _, _ in syncCommands() }
        // Key presses reach these handlers even while a field in the column
        // has the keyboard; then the keys are the field's own.
        .onKeyPress(.leftArrow) { !hasModalOverlay && !isTyping && page(-1) ? .handled : .ignored }
        .onKeyPress(.rightArrow) { !hasModalOverlay && !isTyping && page(1) ? .handled : .ignored }
        #if DEBUG
        // The page probe turns pages the way the right arrow does.
        .onReceive(NotificationCenter.default.publisher(for: PageProbe.pageViewer)) { _ in
            if page(1) { PageProbe.pagesTurned += 1 }
        }
        #endif
        .onKeyPress(keys: [.space]) { press in
            handleSpaceKey(press)
        }
        // Delete asks first, ⌘⌫ deletes at once; the next photo opens.
        .onKeyPress(keys: [.delete, .deleteForward]) { press in
            guard !hasModalOverlay, !isTyping, item?.deletedAt == nil else { return .ignored }
            deleteOpenPhoto(confirm: !press.modifiers.contains(.command))
            return .handled
        }
        .onReceive(NotificationCenter.default.publisher(for: .momentsDeleteWithoutAsking)) { _ in
            guard !hasModalOverlay, !isTyping, item?.deletedAt == nil else { return }
            deleteOpenPhoto(confirm: false)
        }
        .task(id: "\(request.itemID)#\(reloads)") {
            #if DEBUG
            let token = PageProbe.phaseToken
            defer {
                if Task.isCancelled { PageProbe.cancellationObserved(token: token) }
            }
            await load(request.itemID, probeToken: token)
            #else
            await load(request.itemID, probeToken: nil)
            #endif
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in
            if originalProblem == .diskNotConnected { reloads += 1 }
        }
        .onChange(of: NetworkStatus.shared.isOnline) { _, online in
            if online, originalProblem == .needsNetwork { reloads += 1 }
        }
        // Taken apart, a shot taken out, or Undo: the strip and the photos
        // ready to slide in follow.
        .onChange(of: selection.viewerRequest?.itemIDs ?? []) { _, _ in rebuildPaging() }
        .onChange(of: selection.viewerRequest?.showInfo) { _, wantsInfo in
            if wantsInfo == true, !showingInfo {
                showingInfo = true
            }
        }
        .onChange(of: selection.viewerRequest?.initialFocus) { _, focus in
            guard let focus else { return }
            _ = selection.consumeViewerInitialFocus()
            if !showingInfo { showingInfo = true }
            if !hasSettledOpenFlight { hasSettledOpenFlight = true }
            if focus == .memory {
                pendingInitialFocus = nil
                focusMemoryEditor()
            } else {
                pendingInitialFocus = focus
            }
        }
        .onChange(of: stacks.generation) { _, _ in
            // The grid's cell for this photo may now be another shot.
            let cell = gridCell(live.itemID, in: rebuildPaging())
            selection.select(cell)
            selection.anchorItemID = cell
        }
        .onChange(of: stackShots) { _, _ in
            loadStackMembers()
            nextImage = nil
            previousImage = nil
            Task { await loadNeighbours() }
        }
    }

    /// Across the top of the card: the date, where it sits in the set, and the actions.
    private var headerBar: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.headline)
                .foregroundStyle(LibraryPalette.ink)
                .lineLimit(1)
            Spacer(minLength: 8)
            if let index {
                Text("\(index + 1) / \(paging.pages.count)")
                    .font(.callout)
                    .rollingDigits(index + 1)
                    .foregroundStyle(LibraryPalette.muted)
                    .accessibilityIdentifier("viewer.counter")
                    .accessibilityValue("\(index + 1)")
            }
            headerButton("chevron.left", label: String(localized: "Previous photo"), identifier: "viewer.previous") { page(-1) }
                .disabled(!hasPrevious)
            headerButton("chevron.right", label: String(localized: "Next photo"), identifier: "viewer.next") { page(1) }
                .disabled(!hasNext)
            if let stack {
                stackActions(stack)
            }
            if let item {
                if item.deletedAt == nil {
                    let favoriteLabel = isFavorite ? String(localized: "Unfavorite") : String(localized: "Favorite")
                    Button {
                        toggleFavorite()
                    } label: {
                        Image(systemName: isFavorite ? "heart.fill" : "heart")
                            .font(.body.weight(.medium))
                            .foregroundStyle(isFavorite ? Paper.accent : LibraryPalette.muted)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(favoriteLabel)
                    .accessibilityValue(isFavorite ? "1" : "0")
                    .accessibilityIdentifier("viewer.favorite")
                    .help(favoriteLabel)
                }
                if !paging.orderedItemIDs.isEmpty {
                    let thumbnailsLabel = showingThumbnails ? String(localized: "Hide Thumbnails") : String(localized: "Show Thumbnails")
                    Button {
                        toggleThumbnails()
                    } label: {
                        Image(systemName: showingThumbnails ? "rectangle.split.3x1.fill" : "rectangle.split.3x1")
                            .font(.body.weight(.medium))
                            .foregroundStyle(showingThumbnails ? Paper.accent : LibraryPalette.muted)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(thumbnailsLabel)
                    .accessibilityValue(showingThumbnails ? "1" : "0")
                    .accessibilityIdentifier("viewer.thumbnails")
                    .help(thumbnailsLabel)
                }
                let infoLabel = showingInfo ? String(localized: "Hide Info") : String(localized: "Show Info")
                Button {
                    toggleInfo()
                } label: {
                    Image(systemName: showingInfo ? "info.circle.fill" : "info.circle")
                        .font(.body.weight(.medium))
                        .foregroundStyle(showingInfo ? Paper.accent : LibraryPalette.muted)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(infoLabel)
                .accessibilityValue(showingInfo ? "1" : "0")
                .accessibilityIdentifier("viewer.info")
                .help(infoLabel)
                if item.kind != .video, item.deletedAt == nil {
                    headerButton("photo.artframe", label: String(localized: "Make Postcard"), identifier: "viewer.postcard") {
                        isMakingPostcard = true
                    }
                    .help(String(localized: "Make Postcard"))
                }
                if item.deletedAt == nil, RecentlyDeleted.canDelete(item) {
                    headerButton("trash", label: String(localized: "Delete from Moments"), identifier: "viewer.delete") {
                        deleteOpenPhoto(confirm: true)
                    }
                    .help(String(localized: "Delete from Moments (⌫)"))
                }
            }
            headerButton("xmark", label: String(localized: "Close"), identifier: "viewer.close") { close() }
                .help(String(localized: "Close (Esc)"))
        }
        .padding(.leading, 20)
        .padding(.trailing, 10)
        .frame(height: 46)
    }

    /// Just the photo on screen, even in a stack: the strip shows its others.
    private func deleteOpenPhoto(confirm: Bool) {
        PhotoDeletion.request([live.itemID], confirm: confirm, selection: selection, context: modelContext, undoManager: undoManager)
    }

    private func headerButton(_ symbol: String, label: String, identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.body.weight(.medium))
                .foregroundStyle(LibraryPalette.muted)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }

    /// For a burst: make the open shot the cover, take it out, or show all
    /// shots one by one. Icons only, with their names on hover.
    @ViewBuilder
    private func stackActions(_ stack: PhotoStack) -> some View {
        let isCover = stack.coverID == live.itemID
        let coverLabel = isCover ? String(localized: "Cover photo") : String(localized: "Set as cover")
        Divider().frame(height: 18)
        headerButton(isCover ? "star.square.on.square.fill" : "star.square.on.square", label: coverLabel, identifier: "viewer.stack.setCover") {
            stacks.setCover(live.itemID, of: stack, context: modelContext, undoManager: undoManager)
        }
        .disabled(isCover)
        .help(coverLabel)
        headerButton("rectangle.badge.minus", label: String(localized: "Remove from stack"), identifier: "viewer.stack.remove") {
            stacks.remove(live.itemID, from: stack, context: modelContext, undoManager: undoManager)
        }
        .help(String(localized: "Remove from stack"))
        headerButton("rectangle.stack.badge.minus", label: String(localized: "Unstack"), identifier: "viewer.stack.unstack") {
            stacks.unstack(stack, context: modelContext, undoManager: undoManager)
        }
        .help(String(localized: "Unstack"))
        Divider().frame(height: 18)
    }

    /// The photo, fitted with room around it; zoom makes it scroll.
    private var imageArea: some View {
        ZStack(alignment: .bottom) {
            ZStack {
                media
                if (isLoadingSharp && image != nil && pageOffset == 0 && item?.kind != .video)
                    || (isLoadingVideo && player == nil && pageOffset == 0) {
                    WaitingIndicator(explanation: item?.photosLocalIdentifier == nil
                        ? nil : String(localized: "Getting the original from iCloud"))
                        .id(live.itemID)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
                if currentLivePhotoSource != nil, player == nil, image != nil, pageOffset == 0, !zoomState.isZoomed {
                    livePhotoPill
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(16)
                }
                if hasSettledOpenFlight || isHovering {
                    pagingButtons
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Tracked on the whole area, not the photo, so it survives the
            // photo being replaced while paging.
            .onContinuousHover { phase in
                if case .active(let location) = phase { runtimeBox.hoverLocation = location } else { runtimeBox.hoverLocation = nil }
            }
            .onGeometryChange(for: CGSize.self) { proxy in
                proxy.size
            } action: { size in
                if areaSize != size { areaSize = size }
            }
            let zoomBarVisible = Self.showsZoomBar(isVideo: player != nil, hasImage: image != nil, zoomState: zoomState)
            VStack(spacing: 10) {
                StackChangeUndoBar()
                if let originalProblem, pageOffset == 0 {
                    originalNote(originalProblem)
                }
                if zoomBarVisible {
                    zoomBar
                        .transition(.opacity)
                }
            }
            .animation(zoomBarVisible ? Motion.fadeIn : Motion.fadeOut, value: zoomBarVisible)
            .padding(.bottom, 16)
        }
        .background(Paper.well)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            let showsFilmstrip = showingThumbnails && !paging.orderedItemIDs.isEmpty
            let showsStack = Self.showsStackStrip(
                hasMultipleStackMembers: stack != nil && stackMembers.count > 1,
                showingFilmstrip: showsFilmstrip
            )
            VStack(spacing: 0) {
                if showsStack, let stack {
                    ViewerStackStrip(stack: stack, members: stackMembers, currentID: live.itemID) { id in
                        showShot(id)
                    }
                    .background(Paper.well)
                }
                if showsFilmstrip {
                    ViewerFilmstripBar(
                        itemIDs: paging.orderedItemIDs,
                        orderGeneration: pagingGeneration,
                        currentID: pagingItemID,
                        activeAspectRatio: activePhotoAspectRatio,
                        resolveItem: { id in model(id) },
                        onSelect: { id in showFromFilmstrip(id) }
                    )
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .clipped()
        }
    }

    /// A small floating bar under the photo while zoomed in (collapsed at 1.0× fit).
    private var zoomBar: some View {
        HStack(spacing: 2) {
            zoomButton("minus.magnifyingglass", label: String(localized: "Zoom out"), identifier: "viewer.zoomOut", enabled: !hasModalOverlay && zoomState.isZoomed) { performZoom(by: 1 / 1.5) }
            zoomButton("plus.magnifyingglass", label: String(localized: "Zoom in"), identifier: "viewer.zoomIn", enabled: !hasModalOverlay && zoomState != .maximum) { performZoom(by: 1.5) }
        }
        .padding(4)
        .background {
            RoundedRectangle(cornerRadius: PaperRadius.group, style: .continuous)
                .fill(Paper.raised)
                .shadow(color: Paper.shadow.opacity(0.12), radius: 8, y: 2)
        }
        .overlay(RoundedRectangle(cornerRadius: PaperRadius.group, style: .continuous).strokeBorder(Paper.shadow.opacity(0.08)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("viewer.zoomBar")
    }

    private func zoomButton(_ symbol: String, label: String, identifier: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .foregroundStyle(LibraryPalette.ink)
                .frame(width: 32, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(!enabled)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }

 
    /// Room around the photo or video inside the viewer.
    private static let photoInset: CGFloat = 32

    private var fittedSize: CGSize {
        guard let image else { return .zero }
        return Self.fittedSize(image.size, in: CGSize(width: areaSize.width - 2 * Self.photoInset, height: areaSize.height - 2 * Self.photoInset))
    }

    /// Ends any active opening GPU flight so an interrupting zoom or pinch
    /// mounts `PhotoZoomView` right away instead of dropping the input.
    private func interruptOpenFlightForZoom() {
        if flight?.hidesViewerPhoto == true {
            flight?.interruptOpening()
        }
        if !hasSettledOpenFlight {
            hasSettledOpenFlight = true
        }
    }

    private func performZoom(by factor: Double) {
        guard !hasModalOverlay else { return }
        interruptOpenFlightForZoom()
        zoomController.zoom(by: factor)
    }

    /// A new photo, or the same one shown again, starts at fit.
    private func resetZoom(clearPending: Bool = true) {
        if zoomBeforeActualSizeToggle != nil { zoomBeforeActualSizeToggle = nil }
        if clearPending { zoomController.clearPendingActions() }
        if zoomController.isZoomed { zoomController.fit(clearPending: clearPending) }
        if zoomState != .fit { zoomState = .fit }
    }

    private var photoPixelSize: CGSize {
        let metaWidth = CGFloat(item?.width ?? 0)
        let metaHeight = CGFloat(item?.height ?? 0)
        let rep = image?.representations.first
        let imageWidth = CGFloat(rep?.pixelsWide ?? 0)
        let imageHeight = CGFloat(rep?.pixelsHigh ?? 0)
        let fallbackWidth = image?.size.width ?? 0
        let fallbackHeight = image?.size.height ?? 0
        return CGSize(
            width: max(metaWidth, imageWidth, fallbackWidth),
            height: max(metaHeight, imageHeight, fallbackHeight)
        )
    }

    /// Toggles between the current zoom level and 100% actual pixels (`Z` in Apple Photos).
    private func toggleActualSizeZoom() {
        guard !hasModalOverlay, canZoomPhoto else { return }
        if zoomController.scrollView == nil {
            interruptOpenFlightForZoom()
        }
        let pixelSize = photoPixelSize
        let fitted = fittedSize
        zoomController.enqueueWhenReady { scrollView in
            let backingScale = scrollView.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
            let actualScale = ViewerActualSizeZoom.actualSizeScale(
                pixelSize: pixelSize,
                fittedSize: fitted,
                backingScale: backingScale
            )
            let result = ViewerActualSizeZoom.toggle(
                currentScale: Double(scrollView.magnification),
                actualScale: actualScale,
                rememberedScale: zoomBeforeActualSizeToggle
            )
            zoomBeforeActualSizeToggle = result.rememberedScale
            if result.targetScale <= PhotoZoomGeometry.zoomedThreshold {
                scrollView.fit(animated: true)
            } else {
                let visible = scrollView.contentView.bounds
                scrollView.zoom(to: result.targetScale, at: CGPoint(x: visible.midX, y: visible.midY), animated: true)
            }
        }
    }

    private var currentPhotoIsFavorite: Bool {
        guard let item else { return false }
        if item.isFavorite { return true }
        return counterpartItems(for: item).contains(where: \.isFavorite)
    }

    /// Toggles favorite on the open photo and any folded duplicate counterparts (`.` in Apple Photos).
    private func toggleFavorite() {
        guard !hasModalOverlay, let item, item.deletedAt == nil else { return }
        let counterparts = counterpartItems(for: item)
        let favorited = ([item] + counterparts).filter(\.isFavorite)
        let nextValue: Bool
        if !favorited.isEmpty {
            for entry in favorited {
                entry.setFavorite(false, accountID: MomentsAccount.localID, context: modelContext)
            }
            nextValue = false
        } else {
            item.setFavorite(true, accountID: MomentsAccount.localID, context: modelContext)
            nextValue = true
        }
        if modelContext.saveOrReport() {
            isFavorite = nextValue
            syncCommands()
        }
    }

    private var activePhotoAspectRatio: Double {
        let size = photoPixelSize
        guard size.width > 0, size.height > 0 else { return 4.0 / 3.0 }
        return Double(size.width / size.height)
    }

    /// Shows or hides the bottom thumbnail strip (`⌥S` in Apple Photos).
    private func toggleThumbnails() {
        guard !hasModalOverlay else { return }
        let next = !showingThumbnails
        let animation = reduceMotion ? (next ? Motion.fadeIn : Motion.fadeOut) : Motion.move
        withAnimation(animation) {
            showingThumbnails = next
        }
        syncCommands()
    }

    /// Shows or hides the right-hand info column (`⌘I` in Apple Photos).
    private func toggleInfo() {
        guard !hasModalOverlay else { return }
        hasEntered = true
        hasSettledOpenFlight = true
        let next = !showingInfo
        if !next {
            pendingInitialFocus = nil
            libraryState.focusedMemoryItemID = nil
            isEditingInfo = false
            NSApp.keyWindow?.makeFirstResponder(nil)
        }
        if reduceMotion {
            showingInfo = next
        } else {
            withAnimation(Motion.settle) {
                showingInfo = next
            }
        }
        if !next {
            isFocused = true
        }
        syncCommands()
    }

    private func startResponderObserver() {
        let initial = Self.responderState()
        isFirstResponderText = initial.isTextOrPopover
        isSheetOrModalKeyWindow = initial.isSheetOrModal
        responderObserver.start { state in
            var changed = false
            if isFirstResponderText != state.isTextOrPopover {
                isFirstResponderText = state.isTextOrPopover
                changed = true
            }
            if isSheetOrModalKeyWindow != state.isSheetOrModal {
                isSheetOrModalKeyWindow = state.isSheetOrModal
                changed = true
            }
            if changed {
                syncCommands()
            }
        }
    }

    private func registerCommands() {
        guard let viewerCommands else { return }
        viewerCommands.close = {
            guard !isTyping, !hasModalOverlay else { return }
            close()
        }
        viewerCommands.toggleZoom = {
            guard !isTyping, !hasModalOverlay else { return }
            toggleActualSizeZoom()
        }
        viewerCommands.toggleFavorite = {
            guard !isTyping, !hasModalOverlay else { return }
            toggleFavorite()
        }
        viewerCommands.toggleInfo = {
            guard !isTyping, !hasModalOverlay else { return }
            toggleInfo()
        }
        viewerCommands.toggleThumbnails = {
            guard !isTyping, !hasModalOverlay else { return }
            toggleThumbnails()
        }
        syncCommands()
    }

    private func syncCommands() {
        guard let viewerCommands else { return }
        let isOpen = selection.viewerRequest != nil
        if viewerCommands.isOpen != isOpen { viewerCommands.isOpen = isOpen }
        let typing = isTyping
        if viewerCommands.isTyping != typing { viewerCommands.isTyping = typing }
        let modal = hasModalOverlay
        if viewerCommands.isModalPresented != modal { viewerCommands.isModalPresented = modal }
        if viewerCommands.isFavorite != isFavorite { viewerCommands.isFavorite = isFavorite }
        if viewerCommands.isShowingInfo != showingInfo { viewerCommands.isShowingInfo = showingInfo }
        if viewerCommands.isShowingThumbnails != showingThumbnails { viewerCommands.isShowingThumbnails = showingThumbnails }
        let canZoom = canZoomPhoto
        if viewerCommands.canZoomPhoto != canZoom { viewerCommands.canZoomPhoto = canZoom }
        let canFavorite = item != nil && item?.deletedAt == nil
        if viewerCommands.canFavoritePhoto != canFavorite { viewerCommands.canFavoritePhoto = canFavorite }
    }

    /// Pressing and holding a Live Photo at fit plays it, as in Photos.
    private func pressLivePhoto(_ pressing: Bool) {
        guard currentLivePhotoSource != nil, !zoomState.isZoomed else { return }
        if pressing {
            liveHoldTask?.cancel()
            liveHoldTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, currentLivePhotoSource != nil, !zoomState.isZoomed else { return }
                isPressingLivePhoto = true
                startLivePhotoPlayback()
            }
        } else {
            liveHoldTask?.cancel()
            liveHoldTask = nil
            if isPressingLivePhoto {
                isPressingLivePhoto = false
                if !isHoveringLivePill {
                    stopLivePhotoPlayback()
                }
            }
        }
    }

    /// Esc closes the viewer wherever the keyboard is, unless a text field
    /// has it: then Esc is the field's own (cancel or end typing), and the
    /// next Esc closes. The mouse wheel or ⌘-scroll zooms around the pointer;
    /// two fingers on the trackpad move a zoomed photo, as in Preview.
    private func installEventMonitor() {
        guard runtimeBox.eventMonitor == nil else { return }
        runtimeBox.eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .keyDown, .magnify]) { event in
            let consumed = MainActor.assumeIsolated {
                #if DEBUG
                FlashProbe.noteEventIfNeeded(event)
                #endif
                return handle(event)
            }
            return consumed ? nil : event
        }
    }

    private func handle(_ event: NSEvent) -> Bool {
        guard selection.viewerRequest != nil, !hasModalOverlay else { return false }
        if let window = event.window, window.sheetParent != nil || window.attachedSheet != nil {
            return false
        }
        if event.type == .keyDown {
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            // ⌘[ is the window's Back, and the open photo is the first
            // thing it leaves, wherever the keyboard is.
            if modifiers == .command,
               event.charactersIgnoringModifiers == "[" {
                close()
                return true
            }
            // Popovers (the date editor), menus, and separate titled windows
            // (such as Settings) handle their own keys.
            guard let window = event.window,
                  Self.shouldHandleKeyEvent(in: window, hostWindow: runtimeBox.hostWindow) else { return false }
            // Text fields keep ⌘I, ⌘↑, ⌘=/⌘-, Z, M, ., ⌥S, and Esc for themselves.
            guard !(window.firstResponder is NSText), !isEditingText else { return false }
            // ⌘=/⌘+ zooms in and ⌘- zooms out even while the zoom bar is collapsed at 1.0×.
            if let zoomDirection = Self.zoomShortcutDirection(
                modifiers: modifiers,
                charactersIgnoringModifiers: event.charactersIgnoringModifiers
            ) {
                guard canZoomPhoto else { return false }
                if zoomDirection > 0 {
                    if zoomState != .maximum { performZoom(by: 1.5) }
                } else {
                    if zoomState.isZoomed { performZoom(by: 1 / 1.5) }
                }
                return true
            }
            // M opens the info column if needed and focuses the memory editor.
            if modifiers.isEmpty, event.charactersIgnoringModifiers?.lowercased() == "m" {
                guard item != nil, item?.deletedAt == nil else { return false }
                focusMemoryEditor()
                return true
            }
            // ⌘I shows or hides the info column (matches Apple Photos).
            if modifiers == .command,
               event.charactersIgnoringModifiers?.lowercased() == "i" {
                toggleInfo()
                return true
            }
            // ⌥S shows or hides the bottom thumbnail strip (matches Apple Photos).
            if modifiers == .option, event.charactersIgnoringModifiers?.lowercased() == "s" {
                toggleThumbnails()
                return true
            }
            // ⌘↑ closes the viewer back to the grid (matches Apple Photos).
            if modifiers == .command, event.keyCode == 126 || event.specialKey == .upArrow {
                close()
                return true
            }
            // Z toggles between current zoom and 100% actual size (matches Apple Photos).
            if modifiers.isEmpty, event.charactersIgnoringModifiers?.lowercased() == "z" {
                guard canZoomPhoto else { return false }
                toggleActualSizeZoom()
                return true
            }
            // Period (.) toggles favorite (matches Apple Photos).
            if modifiers.isEmpty, event.charactersIgnoringModifiers == "." {
                guard item?.deletedAt == nil else { return false }
                toggleFavorite()
                return true
            }
            // 53 is Esc.
            guard event.keyCode == 53 else { return false }
            close()
            return true
        }
        if event.type == .magnify {
            guard flight?.hidesViewerPhoto == true, canZoomPhoto else { return false }
            interruptOpenFlightForZoom()
            if event.magnification != 0 {
                zoomController.zoom(byMagnification: Double(event.magnification), at: event.locationInWindow)
            }
            return false
        }
        guard runtimeBox.hoverLocation != nil else { return false }
        let wheel = !event.hasPreciseScrollingDeltas || (event.phase.isEmpty && event.momentumPhase.isEmpty)
        let canZoom = player == nil && image != nil
        if event.modifierFlags.contains(.command) {
            guard canZoom else { return false }
            let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 12
            guard delta != 0 else { return true }
            interruptOpenFlightForZoom()
            zoomController.zoom(byScrolling: Double(delta), at: event.locationInWindow)
            return true
        }
        if zoomState.isZoomed || zoomController.isZoomed, canZoom {
            // A zoomed photo moves under two fingers or the wheel: the system
            // zoom container pans it, with momentum and the edges' rubber-band.
            return false
        }
        return wheel ? wheelPage(event) : swipe(event)
    }

    /// Each turn of the mouse wheel over the photo shows the next photo (towards
    /// you) or the previous one (away from you).
    private func wheelPage(_ event: NSEvent) -> Bool {
        let delta = abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX) ? event.scrollingDeltaY : event.scrollingDeltaX
        guard abs(delta) > 0.1 else { return true }
        // One page per notch, even when a fast spin sends a burst of them.
        let now = Date.now
        guard now.timeIntervalSince(lastWheelPage) > 0.2 else { return true }
        lastWheelPage = now
        let towardsYou = event.isDirectionInvertedFromDevice ? delta > 0 : delta < 0
        page(towardsYou ? 1 : -1)
        return true
    }

    /// Two fingers sideways on the trackpad slide the photos along with them,
    /// as in Photos; letting go far or fast enough turns the page, otherwise
    /// the photo springs back. Vertical swipes are left to the window.
    private func swipe(_ event: NSEvent) -> Bool {
        // The glide after the fingers lift belongs to the swipe that made it.
        if !event.momentumPhase.isEmpty { return swipeAxis == .horizontal }
        if event.phase.contains(.began) || event.phase.contains(.mayBegin) {
            finishPendingPage()
            swipeAxis = .undecided
            pageOffset = 0
            lastSwipeStep = 0
            swipeSpeed = ViewerSwipeSpeed()
        }
        if swipeAxis == .undecided, event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0 {
            swipeAxis = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? .horizontal : .vertical
        }
        guard swipeAxis == .horizontal else { return false }
        // Positive when the fingers move right, whatever the scrolling direction setting.
        let fingers = event.isDirectionInvertedFromDevice ? event.scrollingDeltaX : -event.scrollingDeltaX
        if event.phase.contains(.changed) {
            let next = pageOffset + fingers
            // Past the first or last photo the strip gives only a little.
            let pastEnd = (next < 0 && !hasNext) || (next > 0 && !hasPrevious)
            let step: CGFloat = pastEnd ? fingers * 0.3 : fingers
            pageOffset += step
            if step != 0 { swipeSpeed.add(step, at: event.timestamp) }
            if fingers != 0 { lastSwipeStep = fingers }
        }
        if event.phase.contains(.cancelled) {
            swipeAxis = .undecided
            settleBack()
        } else if event.phase.contains(.ended) {
            let direction = ViewerSwipe.direction(
                offset: pageOffset, width: areaSize.width, lastStep: lastSwipeStep,
                hasPrevious: hasPrevious, hasNext: hasNext
            )
            let speed: CGFloat = swipeSpeed.speed(liftedAt: event.timestamp)
            if direction == 0 { settleBack(speed: speed) } else { page(direction, speed: speed) }
        }
        return true
    }

    /// Slides to the neighbouring photo; false at either end. A page turn
    /// still animating is finished first, so held arrow keys keep up. After a
    /// swipe it goes on at the hand's `speed`.
    @discardableResult
    private func page(_ direction: Int, speed: CGFloat? = nil) -> Bool {
        finishPendingPage()
        guard neighbourID(direction) != nil else {
            settleBack()
            return false
        }
        guard !reduceMotion, areaSize.width > 0 else {
            completePage(direction)
            return true
        }
        pendingPage = direction
        let token = UUID()
        pageToken = token
        let target: CGFloat = direction > 0 ? -pageDistance : pageDistance
        let animation: Animation = speed.map {
            PageSlideMotion.turn(from: pageOffset, to: target, speed: $0)
        } ?? Motion.move
        withAnimation(animation) {
            pageOffset = target
        } completion: {
            guard pageToken == token else { return }
            finishPendingPage()
        }
        return true
    }

    private func finishPendingPage() {
        guard let direction = pendingPage else { return }
        pendingPage = nil
        completePage(direction)
    }

    /// The neighbour that slid in becomes the open photo, in place, with no
    /// further movement. Reads O(1) RAM cache synchronously so rapid arrow
    /// double-presses never blank the photo or its upcoming neighbour.
    private func completePage(_ direction: Int) {
        let targetID = neighbourID(direction)
        let targetFallback = targetID.flatMap { Self.bestCachedImage(for: $0) }
        let upcomingID = targetID.flatMap { paging.neighbour(of: $0, offset: direction) }
        let upcomingFallback = upcomingID.flatMap { Self.bestCachedImage(for: $0) }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            stopVideo()
            softImage = nil
            sharpOpacity = 1
            revealID += 1
            if direction > 0 {
                previousImage = image
                image = nextImage ?? targetFallback
                nextImage = upcomingFallback
            } else {
                nextImage = image
                image = previousImage ?? targetFallback
                previousImage = upcomingFallback
            }
            pageOffset = 0
            resetZoom()
            _ = step(direction)
        }
    }

    private func settleBack(speed: CGFloat = 0) {
        guard pageOffset != 0 else { return }
        if reduceMotion {
            pageOffset = 0
        } else {
            withAnimation(PageSlideMotion.back(from: pageOffset, speed: speed)) { pageOffset = 0 }
        }
    }

    /// Opens the info column if collapsed and focuses the photo's memory field (`M`).
    private func focusMemoryEditor() {
        guard let item, item.deletedAt == nil else { return }
        hasEntered = true
        hasSettledOpenFlight = true
        if !showingInfo {
            if reduceMotion {
                showingInfo = true
            } else {
                withAnimation(Motion.settle) {
                    showingInfo = true
                }
            }
            syncCommands()
        }
        let targetItem = counterpartItems(for: item).isEmpty
            ? item
            : PhotoInfoPanel.mergedMemoryState(primary: item, counterparts: counterpartItems(for: item)).ownTargetItem
        libraryState.focusedMemoryItemID = targetItem.id
    }

    private func removeEventMonitor() {
        if let monitor = runtimeBox.eventMonitor { NSEvent.removeMonitor(monitor) }
        runtimeBox.eventMonitor = nil
    }

    static func shouldAutoFocusReply(
        pendingInitialFocus: ViewerInitialFocus?,
        hasSettledOpenFlight: Bool,
        loadedItemID: String?,
        requestedItemID: String
    ) -> Bool {
        pendingInitialFocus == .reply
            && hasSettledOpenFlight
            && loadedItemID == requestedItemID
    }

    /// The right-hand column: when, where, who, and the words written for
    /// this photo (and any folded cross-partner duplicate counterpart), each
    /// editable in place.
    @ViewBuilder
    private var infoPanel: some View {
        if let item {
            let counterparts = counterpartItems(for: item)
            PhotoInfoPanel(
                item: item,
                counterpartItems: counterparts,
                libraryState: libraryState,
                isEditing: $isEditingInfo,
                entrance: !hasEntered,
                isInFlight: !hasSettledOpenFlight,
                autoFocusReply: Self.shouldAutoFocusReply(
                    pendingInitialFocus: pendingInitialFocus,
                    hasSettledOpenFlight: hasSettledOpenFlight,
                    loadedItemID: item.id,
                    requestedItemID: request.itemID
                ),
                onConsumeAutoFocusReply: {
                    if pendingInitialFocus == .reply {
                        pendingInitialFocus = nil
                    }
                }
            )
            .id(item.id)
        } else {
            Color.clear
        }
    }

    private func counterpartItems(for item: MediaItem) -> [MediaItem] {
        let counterpartIDs = stacks.foldedGroupIDs(for: item.id).filter { $0 != item.id }
        guard !counterpartIDs.isEmpty else { return [] }
        return counterpartIDs.compactMap { id -> MediaItem? in
            guard let found = model(id), found.deletedAt == nil else { return nil }
            return found
        }
    }

    /// The open photo with its neighbours either side, off screen until the
    /// strip slides.
    private var media: some View {
        ZStack {
            if pageOffset != 0 {
                neighbour(previousImage).offset(x: pageOffset - pageDistance)
                neighbour(nextImage).offset(x: pageOffset + pageDistance)
            }
            current.offset(x: pageOffset)
        }

        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    private static let pageGap: CGFloat = 40

    private var pageDistance: CGFloat { areaSize.width + Self.pageGap }

    @ViewBuilder
    private func neighbour(_ image: NSImage?) -> some View {
        if let image {
            let size = Self.fittedSize(image.size, in: CGSize(width: areaSize.width - 2 * Self.photoInset, height: areaSize.height - 2 * Self.photoInset))
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .frame(width: size.width, height: size.height)
                .shadow(color: Paper.shadow.opacity(0.12), radius: 10, y: 4)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        } else {
            Color.clear
        }
    }

    @ViewBuilder
    private var current: some View {
        if let player {
            VideoPlayerView(player: player)
                .clipShape(RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))
                .padding(Self.photoInset)
                // Neither a SwiftUI nor an AppKit identifier on the player view
                // itself reaches the accessibility tree, so a SwiftUI container
                // around it carries one.
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("viewer.video")
        } else if let image {
            let fitted = fittedSize
            let hidden = flight?.hidesViewerPhoto == true
            ZStack {
                // The photo's place at fit: the flight out of and back into
                // its cell goes by it, and it casts the photo's shadow.
                Rectangle()
                    .fill(Paper.raised)
                    .frame(width: fitted.width, height: fitted.height)
                    .shadow(color: Paper.shadow.opacity(0.12), radius: 10, y: 4)
                    .opacity(hidden || zoomState.isZoomed ? 0 : 1)
                    .onGeometryChange(for: CGRect.self) { proxy in
                        proxy.frame(in: .named(Self.shellCoordinateSpace))
                    } action: { localRect in
                        guard localRect.width >= 1, localRect.height >= 1, let flight else { return }
                        let origin = flight.bounds.origin
                        flight.photoMoved(localRect.offsetBy(dx: origin.x, dy: origin.y), by: viewerID)
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                // Pinch, double click, two-finger and mouse panning, ⌘-scroll.
                // Mounted once the GPU open flight lands (`!hidden`) so Frame 0
                // and the `.scale(0.985)` card fade never pay for an invisible
                // `NSScrollView` layout pass while `MacHeroCompositor` is flying.
                if hidden {
                    // Keep double-click dismissal responsive during the opening GPU flight
                    // so the flying photo reverses mid-air instead of swallowing clicks.
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { close() }
                } else {
                    PhotoZoomView(
                        controller: zoomController,
                        photoID: live.itemID,
                        image: image,
                        softImage: softImage,
                        sharpOpacity: sharpOpacity,
                        fittedSize: fitted,
                        hidesPhoto: hidden,
                        reduceMotion: reduceMotion,
                        title: title,
                        canPressForLivePhoto: currentLivePhotoSource != nil,
                        onZoomStateChange: { zoomState = $0 },
                        onPressAtFit: { pressLivePhoto($0) },
                        onDoubleClickClose: { close() }
                    )
                }
                if isPlayingLivePhoto, !zoomState.isZoomed {
                    Group {
                        if let liveVideoPlayer {
                            LivePhotoAVPlayerView(player: liveVideoPlayer)
                        } else if let livePhoto {
                            LivePhotoKitView(
                                livePhoto: livePhoto,
                                isPlaying: isPlayingLivePhoto,
                                isMuted: isLivePhotoMuted
                            ) {
                                stopLivePhotoPlayback()
                            }
                        }
                    }
                    .frame(width: fitted.width, height: fitted.height)
                    .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
        } else if originalProblem == nil {
            WaitingIndicator()
                .id(live.itemID)
        }
    }

    /// Says why the photo shows only small, or the video doesn't play, in
    /// one line on the photo; "Try Again" where trying again can help.
    private func originalNote(_ problem: OriginalProblem) -> some View {
        let note: ViewerOriginalNote = ViewerOriginalNote(problem)
        return HStack(spacing: 8) {
            Label(note.text, systemImage: note.symbol)
            if problem.offersRetry {
                Button(String(localized: "Try Again")) { reloads += 1 }
                    .buttonStyle(.link)
                    .foregroundStyle(Paper.accent)
                    .accessibilityIdentifier("viewer.original.tryAgain")
            }
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Paper.raised, in: Capsule())
        .overlay(Capsule().strokeBorder(Paper.shadow.opacity(0.12)))
        .accessibilityElement(children: problem.offersRetry ? .contain : .combine)
        .accessibilityIdentifier(note.identifier)
    }

    private static func fittedSize(_ size: CGSize, in bounds: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    private var pagingButtons: some View {
        HStack {
            pagingButton("chevron.left", label: String(localized: "Previous photo"), identifier: "viewer.previous", enabled: hasPrevious) { page(-1) }
            Spacer()
            pagingButton("chevron.right", label: String(localized: "Next photo"), identifier: "viewer.next", enabled: hasNext) { page(1) }
        }
        .padding(.horizontal, 14)
        .opacity(isHovering ? 1 : 0)
        .animation(reduceMotion ? nil : Motion.settle, value: isHovering)
    }

    private func pagingButton(_ symbol: String, label: String, identifier: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.title2.weight(.semibold))
                .foregroundStyle(LibraryPalette.ink)
                .frame(width: 40, height: 40)
                .background(.regularMaterial, in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }

    enum LivePhotoSource: Equatable {
        case pairedBookmark(Data)
        case photosAsset(String)
    }

    static func livePhotoSource(for item: MediaItem) -> LivePhotoSource? {
        guard item.kind != .video else { return nil }
        if let bookmark = item.pairedVideoBookmarkData, !bookmark.isEmpty {
            return .pairedBookmark(bookmark)
        }
        guard item.kind == .live,
              let localIdentifier = item.photosLocalIdentifier,
              !localIdentifier.isEmpty else { return nil }
        #if DEBUG
        if StressLibrary.isSynthetic(localIdentifier) { return nil }
        #endif
        return .photosAsset(localIdentifier)
    }

    private var currentLivePhotoSource: LivePhotoSource? {
        item.flatMap(Self.livePhotoSource(for:))
    }

    /// Subtle warm-glass `[◎ LIVE]` pill: hovering or clicking plays the 3-second
    /// Live Photo motion with audio (plus an inline mute toggle while active).
    private var livePhotoPill: some View {
        HStack(spacing: 6) {
            Button {
                if isPlayingLivePhoto {
                    stopLivePhotoPlayback()
                } else {
                    startLivePhotoPlayback()
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: isPlayingLivePhoto ? "livephoto.play" : "livephoto")
                        .font(.caption.weight(.semibold))
                    Text(verbatim: "LIVE")
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(isPlayingLivePhoto ? Paper.accent : Paper.ink)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Hover, hold or press Space to play Live Photo"))
            .accessibilityLabel(String(localized: "Live Photo"))
            .accessibilityIdentifier("viewer.livePhoto.badge")

            if isPlayingLivePhoto || isHoveringLivePill {
                Button {
                    isLivePhotoMuted.toggle()
                    liveVideoPlayer?.isMuted = isLivePhotoMuted
                } label: {
                    Image(systemName: isLivePhotoMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.caption)
                        .foregroundStyle(Paper.muted)
                        .padding(.trailing, 8)
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isLivePhotoMuted ? String(localized: "Unmute") : String(localized: "Mute"))
                .accessibilityLabel(isLivePhotoMuted ? String(localized: "Unmute") : String(localized: "Mute"))
                .accessibilityIdentifier("viewer.livePhoto.mute")
            }
        }
        .background(.regularMaterial, in: Capsule())
        .background(Paper.raised.opacity(0.45), in: Capsule())
        .overlay(Capsule().strokeBorder(Paper.shadow.opacity(0.12)))
        .shadow(color: Paper.shadow.opacity(0.12), radius: 8, y: 2)
        .onHover { hovering in
            isHoveringLivePill = hovering
            if hovering {
                startLivePhotoPlayback()
            } else if !isPressingLivePhoto {
                stopLivePhotoPlayback()
            }
        }
    }

    enum SpaceAction: Equatable {
        case togglePlayback
        case toggleLivePhoto
        case ignore
        case close
    }

    /// Spacebar toggles playback for videos (never closing the viewer while a
    /// video is open or loading), and closes the viewer for still photos.
    static func spaceAction(isVideo: Bool, player: AVPlayer?) -> SpaceAction {
        spaceAction(isVideo: isVideo, isLivePhoto: false, player: player)
    }

    /// Spacebar (or Option+Space) toggles Live Photo playback on playable Live
    /// Photos, toggles video playback on videos, and closes still photos.
    static func spaceAction(
        isVideo: Bool,
        isLivePhoto: Bool,
        player: AVPlayer?,
        modifiers: EventModifiers = []
    ) -> SpaceAction {
        if isVideo {
            return player != nil ? .togglePlayback : .ignore
        }
        if isLivePhoto {
            return .toggleLivePhoto
        }
        _ = modifiers
        return .close
    }

    /// Formats the viewer header title in the photo's capture time zone so it
    /// matches `PhotoInfoPanel` rather than the Mac's local system zone.
    static func formattedTitle(date: Date?, timeZone: TimeZone, fallbackTitle: String) -> String {
        guard let date else { return fallbackTitle }
        var style = Date.FormatStyle(date: .long, time: .shortened)
        style.timeZone = timeZone
        return date.formatted(style)
    }

    private var title: String {
        Self.formattedTitle(
            date: item?.effectiveCaptureDate,
            timeZone: item?.captureTimeZone ?? .autoupdatingCurrent,
            fallbackTitle: item?.title ?? ""
        )
    }

    /// Moves to the neighbouring photo (see `neighbourID`); false at either end.
    private func step(_ offset: Int) -> Bool {
        guard let id = neighbourID(offset) else { return false }
        show(id)
        return true
    }

    /// A photo picked or scrubbed in the bottom filmstrip: switches at once
    /// with any cached bitmap so dragging across photos never flashes blank.
    private func showFromFilmstrip(_ id: String) {
        finishPendingPage()
        guard id != live.itemID else { return }
        stopVideo()
        softImage = nil
        sharpOpacity = 1
        revealID += 1
        image = Self.bestCachedImage(for: id)
        nextImage = nil
        previousImage = nil
        pageOffset = 0
        resetZoom()
        show(id)
    }

    /// A shot picked in the strip: its picture at once from a cache when
    /// there is one, so the old shot doesn't linger while it loads.
    private func showShot(_ id: String) {
        guard id != live.itemID else { return }
        stopVideo()
        softImage = nil
        sharpOpacity = 1
        revealID += 1
        image = Self.bestCachedImage(for: id)
        // The photos ready either side were the old shot's neighbours.
        nextImage = nil
        previousImage = nil
        resetZoom()
        show(id)
    }

    private static func bestCachedImage(for id: String) -> NSImage? {
        PhotoViewerImageCache.shared.image(for: id)
            ?? ThumbnailCache.shared.bestCachedImage(for: id)
    }

    private func show(_ id: String) {
        // Screens show a stack as one cell: select that, so the grid marks
        // and reveals the stack after the viewer closes.
        let cell = gridCell(id, in: paging)
        selection.select(cell)
        selection.anchorItemID = cell
        pendingInitialFocus = nil
        selection.viewerRequest?.initialFocus = nil
        selection.viewerRequest?.itemID = id
        isFocused = true
    }

    private func handleSpaceKey(_ press: KeyPress) -> KeyPress.Result {
        guard !hasModalOverlay, !isTyping else { return .ignored }
        switch Self.spaceAction(
            isVideo: item?.kind == .video,
            isLivePhoto: currentLivePhotoSource != nil,
            player: player,
            modifiers: press.modifiers
        ) {
        case .togglePlayback:
            if let player {
                if player.rate == 0 {
                    player.play()
                } else {
                    player.pause()
                }
            }
            return .handled
        case .toggleLivePhoto:
            if isPlayingLivePhoto {
                stopLivePhotoPlayback()
            } else {
                startLivePhotoPlayback()
            }
            return .handled
        case .ignore:
            return .handled
        case .close:
            close()
            return .handled
        }
    }

    private func close() {
        guard selection.viewerRequest != nil, !hasModalOverlay else { return }
        flight?.close(
            live.itemID,
            into: gridCell(live.itemID, in: paging),
            by: viewerID,
            image: image,
            reduceMotion: reduceMotion,
            isZoomed: zoomState.isZoomed || zoomController.isZoomed
        )
        selection.viewerRequest = nil
    }

    private func load(_ id: String, probeToken: UInt64?) async {
        stopVideo()
        if originalProblem != nil { originalProblem = nil }
        if isLoadingSharp { isLoadingSharp = false }
        guard let found = model(id) else {
            item = nil
            image = nil
            isFavorite = false
            pendingInitialFocus = nil
            syncCommands()
            return
        }
        if item?.id != found.id {
            item = found
        }
        let favorite = currentPhotoIsFavorite
        if isFavorite != favorite {
            isFavorite = favorite
        }
        syncCommands()
        #if DEBUG
        // The viewer has useful content only after the selected model has
        // been fetched. Opening the sheet itself is shell readiness.
        PageProbe.contentReady(token: probeToken)
        #endif
        loadStackMembers()
        resetZoom(clearPending: zoomController.scrollView != nil)
        if let cached = PhotoViewerImageCache.shared.image(for: id) {
            if image !== cached { image = cached }
            #if DEBUG
            PageProbe.thumbnailReady(token: probeToken)
            #endif
            let waited = TransitionFreezeGate.shared.isInFlight
            await TransitionFreezeGate.shared.waitUntilSettled()
            if waited { try? await Task.sleep(for: .milliseconds(50)) }
            guard !Task.isCancelled else { return }
            if found.kind == .video { startVideo(found) }
            await loadNeighbours()
            return
        }
        if image == nil {
            if let ram = ThumbnailCache.shared.bestCachedImage(for: id) {
                image = ram
                #if DEBUG
                PageProbe.thumbnailReady(token: probeToken)
                #endif
            } else {
                let thumbnail = await ThumbnailCache.shared.image(for: found, width: 560, height: 420)
                guard !Task.isCancelled else { return }
                if image == nil { image = thumbnail }
                #if DEBUG
                if thumbnail != nil { PageProbe.thumbnailReady(token: probeToken) }
                #endif
            }
        } else {
            #if DEBUG
            PageProbe.thumbnailReady(token: probeToken)
            #endif
        }
        // Defer 2000 px full-size decode and neighbour pre-warming until after
        // the GPU open flight settles and interactive controls finish mounting.
        let waited = TransitionFreezeGate.shared.isInFlight
        await TransitionFreezeGate.shared.waitUntilSettled()
        if waited { try? await Task.sleep(for: .milliseconds(50)) }
        guard !Task.isCancelled else { return }
        async let neighbours: Void = loadNeighbours()
        // The photo on screen is the one thing downloaded from iCloud.
        isLoadingSharp = true
        let full = await PhotoViewerImageCache.shared.load(found, allowDownload: true)
        if !Task.isCancelled {
            withAnimation(Motion.animation(Motion.fadeOut, reduceMotion: reduceMotion)) { isLoadingSharp = false }
        }
        if let full, !Task.isCancelled {
            revealSharp(full)
        } else if !Task.isCancelled, found.kind != .video {
            let diagnosed = await problemAsync(for: found)
            if !Task.isCancelled { originalProblem = diagnosed }
        }
        if !Task.isCancelled, found.kind == .video { startVideo(found) }
        await neighbours
    }

    /// The sharp image fades in over the small one, once the photo has
    /// landed: the photo is never held back for it.
    private func revealSharp(_ full: NSImage) {
        guard let soft = image, soft !== full, !reduceMotion else {
            image = full
            return
        }
        let landsAt: Date = flight?.landsAt ?? runtimeBox.openedAt
        let delay: Double = ViewerZoomPath.sharpRevealDelay(
            elapsed: Date().timeIntervalSince(runtimeBox.openedAt),
            landsAt: landsAt.timeIntervalSince(runtimeBox.openedAt)
        )
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            softImage = soft
            sharpOpacity = 0
            image = full
        }
        let reveal: Int = revealID
        withAnimation(Motion.fadeIn.delay(delay)) {
            sharpOpacity = 1
        } completion: {
            if revealID == reveal, image === full { softImage = nil }
        }
    }

    private func loadStackMembers() {
        let ids = stackShots
        guard ids.count > 1 else {
            if !stackMembers.isEmpty { stackMembers = [] }
            return
        }
        guard stackMembers.map(\.id) != ids else { return }
        stackMembers = ids.compactMap { model($0) }
    }

    /// The photo with this id: from the store's table, which every page
    /// already keeps, and from the database only for a photo the table
    /// doesn't hold (one in Recently Deleted, or saved a moment ago).
    private func model(_ id: String) -> MediaItem? {
        if let live = store.liveItem(id: id), !live.isDeleted { return live }
        var descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }

    /// The photos either side, so a swipe can slide them in at once: a
    /// thumbnail first when the full image isn't ready.
    private func loadNeighbours() async {
        let nextID = neighbourID(1)
        let previousID = neighbourID(-1)
        async let next: Void = fillNeighbour(nextID, isNext: true)
        async let previous: Void = fillNeighbour(previousID, isNext: false)
        _ = await (next, previous)
    }

    private func fillNeighbour(_ id: String?, isNext: Bool) async {
        func set(_ value: NSImage?) {
            guard !Task.isCancelled else { return }
            if isNext { nextImage = value } else { previousImage = value }
        }
        guard let id else { return set(nil) }
        if let cached = PhotoViewerImageCache.shared.image(for: id) { return set(cached) }
        if (isNext ? nextImage : previousImage) == nil,
           let ram = ThumbnailCache.shared.bestCachedImage(for: id) {
            set(ram)
        }
        guard let neighbour = model(id) else { return set(nil) }
        if (isNext ? nextImage : previousImage) == nil,
           let thumbnail = await ThumbnailCache.shared.image(for: neighbour, width: 560, height: 420) {
            set(thumbnail)
        }
        // Neighbours are not downloaded: only a photo someone opens is.
        if let full = await PhotoViewerImageCache.shared.load(neighbour, allowDownload: false) { set(full) }
    }

    private enum ResolvedVideoStart: Sendable {
        case file(URL)
        case photosAsset(PHAsset)
        case unavailable
    }

    private func startVideo(_ item: MediaItem) {
        let requestedID = item.id
        let bookmark = item.originalBookmarkData
        let localIdentifier = item.photosLocalIdentifier
        let request = UUID()
        videoRequest = request
        videoStartTask?.cancel()

        #if DEBUG
        // The test library's made-up Photos videos: PhotoKit is never asked.
        if bookmark == nil, let identifier = localIdentifier, StressLibrary.isSynthetic(identifier) {
            videoStartTask = Task { @MainActor in
                let diagnosed = await problemAsync(for: item)
                guard !Task.isCancelled, videoRequest == request, selection.viewerRequest?.itemID == requestedID else { return }
                originalProblem = diagnosed
            }
            return
        }
        #endif

        videoStartTask = Task { @MainActor in
            let resolved: ResolvedVideoStart = await Task.detached(priority: .userInitiated) {
                if let bookmark {
                    if let target = try? OriginalMediaBookmark.resolve(bookmark),
                       FileManager.default.fileExists(atPath: target.url.path) {
                        return .file(target.url)
                    }
                    return .unavailable
                }
                guard let localIdentifier,
                      let asset = PhotoKitAccess.asset(for: localIdentifier) else {
                    return .unavailable
                }
                return .photosAsset(asset)
            }.value
            guard !Task.isCancelled, videoRequest == request, selection.viewerRequest?.itemID == requestedID else { return }

            switch resolved {
            case .file(let url):
                if url.startAccessingSecurityScopedResource() { scopedURL = url }
                let opened = AVPlayer(url: url)
                player = opened
                watchPlayback(of: opened, for: item)
            case .photosAsset(let asset):
                let options = PHVideoRequestOptions()
                options.isNetworkAccessAllowed = true
                isLoadingVideo = true
                videoRequestID = PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { playerItem, _ in
                    DispatchQueue.main.async {
                        guard videoRequest == request, selection.viewerRequest?.itemID == requestedID else { return }
                        videoRequestID = nil
                        isLoadingVideo = false
                        if let playerItem {
                            let opened = AVPlayer(playerItem: playerItem)
                            player = opened
                            watchPlayback(of: opened, for: item)
                        } else {
                            videoStartTask = Task { @MainActor in
                                let diagnosed = await problemAsync(for: item)
                                guard !Task.isCancelled, videoRequest == request, selection.viewerRequest?.itemID == requestedID else { return }
                                originalProblem = diagnosed
                            }
                        }
                    }
                }
            case .unavailable:
                let diagnosed = await problemAsync(for: item)
                guard !Task.isCancelled, videoRequest == request, selection.viewerRequest?.itemID == requestedID else { return }
                originalProblem = diagnosed
            }
        }
    }

    /// A video that came but won't play (a damaged file, or an item Photos
    /// sent that fails to load, at once or partway) says why, as a photo
    /// whose original didn't come does: the player goes, the thumbnail stays
    /// with the line on it; a file that is there couldn't open (owner,
    /// 2026-12-07).
    private func watchPlayback(of opened: AVPlayer, for item: MediaItem) {
        playbackWatch?.cancel()
        guard let playerItem = opened.currentItem else { return }
        playbackWatch = Task { @MainActor in
            // `first(where:)` takes every status as it comes, so a failure
            // that arrives while the loop is busy is never dropped; the
            // current status comes first, so one that has already failed
            // counts too.
            let failures = playerItem.publisher(for: \.status).first(where: { $0 == .failed }).values
            for await _ in failures {
                guard !Task.isCancelled, player === opened, selection.viewerRequest?.itemID == item.id else { return }
                let reason: OriginalProblem? = await problemAsync(for: item)
                guard !Task.isCancelled, player === opened, selection.viewerRequest?.itemID == item.id else { return }
                stopVideo()
                originalProblem = reason
            }
        }
    }

    private func stopVideo() {
        stopLivePhoto()
        guard videoStartTask != nil || videoRequestID != nil || isLoadingVideo || playbackWatch != nil || player != nil || scopedURL != nil else {
            return
        }
        videoRequest = UUID()
        videoStartTask?.cancel()
        videoStartTask = nil
        if let requestID = videoRequestID {
            PHImageManager.default().cancelImageRequest(requestID)
            videoRequestID = nil
        }
        if isLoadingVideo { isLoadingVideo = false }
        playbackWatch?.cancel()
        playbackWatch = nil
        player?.pause()
        if player != nil { player = nil }
        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = nil
    }

    private func startLivePhotoPlayback() {
        guard !zoomState.isZoomed, let item, let source = Self.livePhotoSource(for: item) else { return }
        isPlayingLivePhoto = true
        let requestedID = item.id
        switch source {
        case .pairedBookmark(let bookmark):
            if let existing = liveVideoPlayer {
                existing.isMuted = isLivePhotoMuted
                existing.seek(to: .zero)
                existing.play()
                return
            }
            let token = UUID()
            livePhotoRequest = token
            liveStartTask?.cancel()
            liveStartTask = Task { @MainActor in
                let resolvedURL: URL? = await Task.detached(priority: .userInitiated) {
                    guard let resolved = try? OriginalMediaBookmark.resolve(bookmark),
                          FileManager.default.fileExists(atPath: resolved.url.path) else {
                        return nil
                    }
                    return resolved.url
                }.value
                guard !Task.isCancelled, livePhotoRequest == token,
                      isPlayingLivePhoto, !zoomState.isZoomed,
                      selection.viewerRequest?.itemID == requestedID else { return }
                guard let url = resolvedURL else {
                    isPlayingLivePhoto = false
                    return
                }
                if url.startAccessingSecurityScopedResource() { liveScopedURL = url }
                let opened = AVPlayer(url: url)
                opened.isMuted = isLivePhotoMuted
                opened.actionAtItemEnd = .pause
                if let existingObserver = livePlaybackEndObserver {
                    NotificationCenter.default.removeObserver(existingObserver)
                }
                if let playerItem = opened.currentItem {
                    livePlaybackEndObserver = NotificationCenter.default.addObserver(
                        forName: .AVPlayerItemDidPlayToEndTime,
                        object: playerItem,
                        queue: .main
                    ) { _ in
                        MainActor.assumeIsolated {
                            guard liveVideoPlayer === opened else { return }
                            stopLivePhotoPlayback()
                        }
                    }
                }
                liveVideoPlayer = opened
                opened.play()
            }
        case .photosAsset(let localIdentifier):
            if livePhoto != nil {
                return
            }
            let token = UUID()
            livePhotoRequest = token
            let target = CGSize(width: max(areaSize.width * 2, 1600), height: max(areaSize.height * 2, 1200))
            liveStartTask?.cancel()
            liveStartTask = Task { @MainActor in
                let asset: PHAsset? = await Task.detached(priority: .userInitiated) {
                    PhotoKitAccess.asset(for: localIdentifier)
                }.value
                guard !Task.isCancelled, livePhotoRequest == token,
                      isPlayingLivePhoto, !zoomState.isZoomed,
                      selection.viewerRequest?.itemID == requestedID else { return }
                guard let asset else {
                    isPlayingLivePhoto = false
                    return
                }
                let options = PHLivePhotoRequestOptions()
                options.deliveryMode = .highQualityFormat
                options.isNetworkAccessAllowed = true
                livePhotoRequestID = PHImageManager.default().requestLivePhoto(
                    for: asset,
                    targetSize: target,
                    contentMode: .aspectFit,
                    options: options
                ) { result, _ in
                    DispatchQueue.main.async {
                        guard livePhotoRequest == token, selection.viewerRequest?.itemID == requestedID else { return }
                        livePhotoRequestID = nil
                        if let result {
                            livePhoto = result
                        } else {
                            isPlayingLivePhoto = false
                        }
                    }
                }
            }
        }
    }

    private func stopLivePhotoPlayback() {
        isPlayingLivePhoto = false
        liveStartTask?.cancel()
        liveStartTask = nil
        liveVideoPlayer?.pause()
        liveVideoPlayer?.seek(to: .zero)
    }

    private func stopLivePhoto() {
        guard liveHoldTask != nil || liveStartTask != nil || isPressingLivePhoto || isHoveringLivePill || isPlayingLivePhoto
            || livePhotoRequestID != nil || livePlaybackEndObserver != nil
            || liveVideoPlayer != nil || livePhoto != nil || liveScopedURL != nil else {
            return
        }
        liveHoldTask?.cancel()
        liveHoldTask = nil
        liveStartTask?.cancel()
        liveStartTask = nil
        if isPressingLivePhoto { isPressingLivePhoto = false }
        if isHoveringLivePill { isHoveringLivePill = false }
        if isPlayingLivePhoto { isPlayingLivePhoto = false }
        livePhotoRequest = UUID()
        if let requestID = livePhotoRequestID {
            PHImageManager.default().cancelImageRequest(requestID)
            livePhotoRequestID = nil
        }
        if let observer = livePlaybackEndObserver {
            NotificationCenter.default.removeObserver(observer)
            livePlaybackEndObserver = nil
        }
        liveVideoPlayer?.pause()
        if liveVideoPlayer != nil { liveVideoPlayer = nil }
        if livePhoto != nil { livePhoto = nil }
        liveScopedURL?.stopAccessingSecurityScopedResource()
        liveScopedURL = nil
    }

    /// Why the original of `item` didn't come, resolved off the main thread so
    /// sleeping external volumes or PhotoKit lookups never stall UI input.
    private func problemAsync(for item: MediaItem) async -> OriginalProblem? {
        #if DEBUG
        if let forced = Self.uiTestProblem {
            Self.uiTestProblem = nil
            return forced
        }
        #endif
        let whereabouts = await OriginalAvailability.whereaboutsAsync(of: item)
        return OriginalProblem.diagnose(whereabouts, isOnline: NetworkStatus.shared.isOnline)
    }

    #if DEBUG
    /// UI tests, `-MomentsUITestOriginalProblem <problem>` (an
    /// `OriginalProblem` raw value): the first load that comes back without
    /// its original says this; trying again asks for real. Nothing is
    /// downloaded and Photos is not asked.
    private static var uiTestProblem: OriginalProblem? = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-MomentsUITestOriginalProblem"), index + 1 < arguments.count else { return nil }
        return OriginalProblem(rawValue: arguments[index + 1])
    }()
    #endif
}

/// The line on the photo for each reason its original didn't come; a video
/// says the same as a photo.
struct ViewerOriginalNote: Equatable {
    let text: String
    let symbol: String
    let identifier: String

    init(_ problem: OriginalProblem) {
        switch problem {
        case .diskNotConnected:
            text = String(localized: "Disk not connected")
            symbol = "externaldrive.badge.xmark"
            identifier = "viewer.diskNotConnected"
        case .gone:
            text = String(localized: "Original not found")
            symbol = "exclamationmark.triangle"
            identifier = "viewer.originalMissing"
        case .needsNetwork:
            text = String(localized: "Connect to the internet to get the original from iCloud")
            symbol = "icloud.slash"
            identifier = "viewer.originalNeedsNetwork"
        case .noPhotosAccess:
            text = String(localized: "No access to Apple Photos")
            symbol = "lock"
            identifier = "viewer.noPhotosAccess"
        case .couldNotOpen:
            text = String(localized: "Couldn't open the original")
            symbol = "exclamationmark.circle"
            identifier = "viewer.originalCouldNotOpen"
        }
    }
}

/// Full-size images for the viewer: the open photo and its neighbours.
@MainActor
final class PhotoViewerImageCache {
    static let shared = PhotoViewerImageCache()

    struct DecodedImage {
        let image: NSImage
        let shouldCache: Bool
    }

    private struct InFlightKey: Hashable {
        let id: String
        let allowDownload: Bool
    }

    private struct InFlightEntry {
        let token: UInt64
        let task: Task<NSImage?, Never>
        var waiterIDs: Set<UInt64>
    }

    private struct QueuedPermit {
        let id: UInt64
        let highPriority: Bool
        let continuation: CheckedContinuation<Bool, Never>
    }

    private let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 8
        return cache
    }()
    private var inFlight: [InFlightKey: InFlightEntry] = [:]
    private var nextToken: UInt64 = 0
    private let maxConcurrentLoads: Int
    private var activeLoads = 0
    private var queuedPermits: [QueuedPermit] = []
    private let decodeImage: @MainActor (MediaItem, Bool) async -> DecodedImage?

    convenience init() {
        self.init(maxConcurrentLoads: 2, decodeImage: Self.defaultDecode)
    }

    init(
        maxConcurrentLoads: Int = 2,
        decodeImage: @escaping @MainActor (MediaItem, Bool) async -> DecodedImage?
    ) {
        self.maxConcurrentLoads = max(1, maxConcurrentLoads)
        self.decodeImage = decodeImage
    }

    func image(for id: String) -> NSImage? {
        cache.object(forKey: id as NSString)
    }

    /// Photos edited in Apple Photos are read again when opened.
    func forget(_ ids: Set<String>) {
        for id in ids {
            cache.removeObject(forKey: id as NSString)
            for allowDownload in [false, true] {
                if let entry = inFlight.removeValue(forKey: InFlightKey(id: id, allowDownload: allowDownload)) {
                    entry.task.cancel()
                }
            }
        }
    }

    private func acquirePermit(highPriority: Bool) async -> Bool {
        if Task.isCancelled { return false }
        if activeLoads < maxConcurrentLoads {
            activeLoads += 1
            return true
        }
        nextToken &+= 1
        let permitID = nextToken
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                let permit = QueuedPermit(id: permitID, highPriority: highPriority, continuation: continuation)
                if highPriority {
                    if let firstLow = queuedPermits.firstIndex(where: { !$0.highPriority }) {
                        queuedPermits.insert(permit, at: firstLow)
                    } else {
                        queuedPermits.append(permit)
                    }
                } else {
                    queuedPermits.append(permit)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let index = self.queuedPermits.firstIndex(where: { $0.id == permitID }) else { return }
                let cancelled = self.queuedPermits.remove(at: index)
                cancelled.continuation.resume(returning: false)
            }
        }
    }

    private func releasePermit() {
        if !queuedPermits.isEmpty {
            let next = queuedPermits.removeFirst()
            next.continuation.resume(returning: true)
        } else {
            activeLoads = max(0, activeLoads - 1)
        }
    }

    private func releaseWaiter(for key: InFlightKey, token: UInt64, waiterID: UInt64) {
        guard var entry = inFlight[key], entry.token == token else { return }
        guard entry.waiterIDs.remove(waiterID) != nil else { return }
        if entry.waiterIDs.isEmpty {
            inFlight.removeValue(forKey: key)
            entry.task.cancel()
        } else {
            inFlight[key] = entry
        }
    }

    /// Without `allowDownload` a photo kept in iCloud comes from the smaller
    /// copy on this Mac; that one is not kept, so opening the photo still
    /// downloads it in full. Reference-counted waiters cancel the underlying
    /// decode and PhotoKit request as soon as rapid paging moves past `item`.
    func load(_ item: MediaItem, allowDownload: Bool) async -> NSImage? {
        if Task.isCancelled { return nil }
        let id = item.id
        if let cached = image(for: id) { return cached }
        let key = InFlightKey(id: id, allowDownload: allowDownload)
        nextToken &+= 1
        let waiterID = nextToken
        let entry: InFlightEntry
        if var existing = inFlight[key] {
            existing.waiterIDs.insert(waiterID)
            inFlight[key] = existing
            entry = existing
        } else {
            nextToken &+= 1
            let token = nextToken
            let decode = decodeImage
            let task = Task<NSImage?, Never> { [weak self] in
                guard let self else { return nil }
                let acquired = await self.acquirePermit(highPriority: allowDownload)
                guard acquired else {
                    if self.inFlight[key]?.token == token {
                        self.inFlight.removeValue(forKey: key)
                    }
                    return nil
                }
                defer { self.releasePermit() }
                if Task.isCancelled {
                    if self.inFlight[key]?.token == token {
                        self.inFlight.removeValue(forKey: key)
                    }
                    return nil
                }
                let decoded = await decode(item, allowDownload)
                let stillCurrent = self.inFlight[key]?.token == token
                if stillCurrent {
                    self.inFlight.removeValue(forKey: key)
                }
                guard !Task.isCancelled, let decoded else { return nil }
                if stillCurrent, decoded.shouldCache {
                    self.cache.setObject(decoded.image, forKey: id as NSString)
                }
                return decoded.image
            }
            let created = InFlightEntry(token: token, task: task, waiterIDs: [waiterID])
            inFlight[key] = created
            entry = created
        }

        let token = entry.token
        return await withTaskCancellationHandler {
            let result = await entry.task.value
            releaseWaiter(for: key, token: token, waiterID: waiterID)
            return result
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.releaseWaiter(for: key, token: token, waiterID: waiterID)
            }
        }
    }

    private static func defaultDecode(_ item: MediaItem, allowDownload: Bool) async -> DecodedImage? {
        if Task.isCancelled { return nil }
        let mediaID = item.id
        if let preview = SharedPreviewFiles.previewURL(for: item) {
            // A photo from the other person's Mac: its preview is all there
            // is. Read and decoded off the main thread, so drawing it later
            // has nothing left to decode.
            let worker = Task.detached(priority: .userInitiated) {
                guard !Task.isCancelled else { return nil as CGImage? }
                return ImageDecoding.image(at: preview)
            }
            let cgImage = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, let cgImage else { return nil }
            let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            return DecodedImage(image: image, shouldCache: true)
        }
        var descriptor = PeopleMediaDescriptor(item)
        let isOwnPhoto = SyncModelCoding.isOwnPhoto(item)
        let isFromZone = SyncModelCoding.isFromZone(item)
        let cloudID = item.photosCloudIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        let pixelSize = max(item.width, item.height)
        if descriptor.photosLocalIdentifier == nil,
           isOwnPhoto,
           ThumbnailCache.shared.canReadPhotos,
           let cloudID,
           !cloudID.isEmpty,
           let localID = await ThumbnailCache.shared.resolveLocalIdentifier(forCloudIdentifier: cloudID) {
            descriptor = PeopleMediaDescriptor(
                id: descriptor.id,
                bookmarkData: descriptor.bookmarkData,
                photosLocalIdentifier: localID
            )
        }
        guard !Task.isCancelled else { return nil }
        let resolvedDescriptor = descriptor
        let loadWorker = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return nil as CGImage? }
            return await PeopleImageLoader.load(resolvedDescriptor, allowDownload: allowDownload)
        }
        var cgImage = await withTaskCancellationHandler {
            await loadWorker.value
        } onCancel: {
            loadWorker.cancel()
        }
        guard !Task.isCancelled else { return nil }
        if cgImage == nil,
           isOwnPhoto,
           isFromZone || (descriptor.photosLocalIdentifier == nil && descriptor.bookmarkData == nil) {
            var previewURL = SharedPreviewFiles.presence.validatedURL(mediaID: mediaID, in: .standard)
            if previewURL == nil, allowDownload {
                previewURL = await ThumbnailCache.shared.fetchOwnPreview?(mediaID)
            }
            guard !Task.isCancelled else { return nil }
            if let previewURL {
                let previewWorker = Task.detached(priority: .userInitiated) {
                    guard !Task.isCancelled else { return nil as CGImage? }
                    return ImageDecoding.image(at: previewURL)
                }
                cgImage = await withTaskCancellationHandler {
                    await previewWorker.value
                } onCancel: {
                    previewWorker.cancel()
                }
            }
        }
        guard !Task.isCancelled, let cgImage else { return nil }
        let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        let shouldCache = allowDownload || Self.isFullSize(width: cgImage.width, height: cgImage.height, photoPixels: pixelSize)
        return DecodedImage(image: image, shouldCache: shouldCache)
    }

    /// As large as the viewer asks for (2,000 pixels), or the photo itself
    /// when it is smaller; PhotoKit's sizes are not exact.
    nonisolated static func isFullSize(width: Int, height: Int, photoPixels: Int) -> Bool {
        let wanted = photoPixels > 0 ? min(2_000, photoPixels) : 2_000
        return Double(max(width, height)) >= Double(wanted) * 0.9
    }
}

/// Where a photo's original is, as far as this Mac can tell: a file (there,
/// gone, or on a disk that isn't connected) or an item in Photos. A photo
/// still in iCloud is not gone, and without Photos access nobody can tell.
/// Photos that came from the other person's Mac only ever have a preview, so
/// their original is nowhere here.
enum OriginalAvailability {
    @MainActor
    static func whereabouts(of item: MediaItem) -> OriginalWhereabouts {
        #if DEBUG
        // The test library's made-up Photos items: PhotoKit is never asked.
        if let identifier = item.photosLocalIdentifier, StressLibrary.isSynthetic(identifier) { return .nowhere }
        #endif
        return whereabouts(
            bookmark: item.originalBookmarkData,
            photosLocalIdentifier: item.photosLocalIdentifier,
            photosAccess: photosAccess(PhotoKitAccess.system.authorizationStatus),
            photosAssetExists: { (identifier: String) -> Bool in
                PhotoKitAccess.asset(for: identifier) != nil
            }
        )
    }

    /// Async variant of `whereabouts(of:)` that runs bookmark resolution,
    /// `FileManager.fileExists`, and `PHAsset.fetchAssets` off `@MainActor`.
    @MainActor
    static func whereaboutsAsync(of item: MediaItem) async -> OriginalWhereabouts {
        #if DEBUG
        if let identifier = item.photosLocalIdentifier, StressLibrary.isSynthetic(identifier) { return .nowhere }
        #endif
        let bookmark = item.originalBookmarkData
        let localIdentifier = item.photosLocalIdentifier
        let access = photosAccess(PhotoKitAccess.system.authorizationStatus)
        return await Task.detached(priority: .userInitiated) {
            whereabouts(
                bookmark: bookmark,
                photosLocalIdentifier: localIdentifier,
                photosAccess: access,
                photosAssetExists: { (identifier: String) -> Bool in
                    PhotoKitAccess.asset(for: identifier) != nil
                }
            )
        }.value
    }

    /// Photos is asked whether it has the item only with access to ask.
    static func whereabouts(
        bookmark: Data?,
        photosLocalIdentifier: String?,
        photosAccess: OriginalWhereabouts.PhotosAccess,
        photosAssetExists: (String) -> Bool
    ) -> OriginalWhereabouts {
        if let bookmark {
            if OriginalMediaBookmark.isOnDisconnectedDisk(bookmark) { return .file(.diskNotConnected) }
            guard let resolved = try? OriginalMediaBookmark.resolve(bookmark),
                  FileManager.default.fileExists(atPath: resolved.url.path) else { return .file(.missing) }
            return .file(.present)
        }
        guard let photosLocalIdentifier else { return .nowhere }
        guard photosAccess != .notAllowed else { return .photos(access: .notAllowed, exists: nil) }
        return .photos(access: photosAccess, exists: photosAssetExists(photosLocalIdentifier))
    }

    static func photosAccess(_ status: PHAuthorizationStatus) -> OriginalWhereabouts.PhotosAccess {
        switch status {
        case .authorized: return .full
        case .limited: return .limited
        default: return .notAllowed
        }
    }
}

/// AppKit's player view. SwiftUI's `VideoPlayer` aborted the app on macOS 27
/// when it was first shown: its AVKit overlay could not find its superclass
/// `AVPlayerView`, because nothing else in the app loaded AVKit.
private struct VideoPlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .floating
        view.showsFullScreenToggleButton = false
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }
}

/// Borderless chrome-free player for folder-imported Live Photo paired `.MOV` clips.
private struct LivePhotoAVPlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        view.showsFullScreenToggleButton = false
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }
}

/// AppKit `PHLivePhotoView` bridge for Apple Photos Live Photos.
private struct LivePhotoKitView: NSViewRepresentable {
    let livePhoto: PHLivePhoto
    let isPlaying: Bool
    let isMuted: Bool
    let onPlaybackEnd: () -> Void

    final class Coordinator: NSObject, PHLivePhotoViewDelegate {
        var onPlaybackEnd: () -> Void
        var isCurrentlyPlaying = false

        init(onPlaybackEnd: @escaping () -> Void) {
            self.onPlaybackEnd = onPlaybackEnd
        }

        func livePhotoView(_ livePhotoView: PHLivePhotoView, willBeginPlaybackWith playbackStyle: PHLivePhotoViewPlaybackStyle) {
            isCurrentlyPlaying = true
        }

        func livePhotoView(_ livePhotoView: PHLivePhotoView, didEndPlaybackWith playbackStyle: PHLivePhotoViewPlaybackStyle) {
            isCurrentlyPlaying = false
            let finish = onPlaybackEnd
            DispatchQueue.main.async { finish() }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onPlaybackEnd: onPlaybackEnd)
    }

    func makeNSView(context: Context) -> PHLivePhotoView {
        let view = PHLivePhotoView()
        view.contentMode = .aspectFit
        view.delegate = context.coordinator
        view.livePhoto = livePhoto
        view.isMuted = isMuted
        if isPlaying {
            view.startPlayback(with: .full)
        }
        return view
    }

    func updateNSView(_ view: PHLivePhotoView, context: Context) {
        context.coordinator.onPlaybackEnd = onPlaybackEnd
        if view.livePhoto !== livePhoto {
            view.livePhoto = livePhoto
        }
        if view.isMuted != isMuted {
            view.isMuted = isMuted
        }
        if isPlaying, !context.coordinator.isCurrentlyPlaying {
            view.startPlayback(with: .full)
        } else if !isPlaying, context.coordinator.isCurrentlyPlaying {
            view.stopPlayback()
        }
    }
}

/// Shared state connecting the open `PhotoViewer` to the macOS menu bar
/// (`Image` and `View` commands in `MomentsApp`), so menus show live titles,
/// shortcuts and disabled states (including while typing in a text field).
@MainActor
@Observable
final class ViewerCommands {
    var isOpen = false
    var isTyping = false
    var isModalPresented = false
    var isFavorite = false
    var isShowingInfo = false
    var isShowingThumbnails = false
    var canZoomPhoto = false
    var canFavoritePhoto = false

    var close: (() -> Void)?
    var toggleZoom: (() -> Void)?
    var toggleFavorite: (() -> Void)?
    var toggleInfo: (() -> Void)?
    var toggleThumbnails: (() -> Void)?

    var canClose: Bool { isOpen && !isModalPresented && !isTyping }
    var canZoom: Bool { isOpen && !isModalPresented && !isTyping && canZoomPhoto }
    var canFavorite: Bool { isOpen && !isModalPresented && !isTyping && canFavoritePhoto }
    var canToggleInfo: Bool { isOpen && !isModalPresented && !isTyping }
    var canToggleThumbnails: Bool { isOpen && !isModalPresented && !isTyping }

    func reset() {
        isOpen = false
        isTyping = false
        isModalPresented = false
        isFavorite = false
        isShowingInfo = false
        isShowingThumbnails = false
        canZoomPhoto = false
        canFavoritePhoto = false
        close = nil
        toggleZoom = nil
        toggleFavorite = nil
        toggleInfo = nil
        toggleThumbnails = nil
    }
}

/// Computes the magnification needed to show a photo at 100% actual pixels and
/// toggles between the current zoom level and 100% (`Z` in Apple Photos).
enum ViewerActualSizeZoom {
    /// Minimum magnification above fit before `Z` falls back to 200%, so small
    /// photos that already fit at >= 100% pixels still visibly toggle.
    static let minimumActualSizeScale: Double = 1.05
    /// Tolerance for treating the current magnification as already at 100%.
    static let targetTolerance: Double = 0.03

    struct ToggleResult: Equatable {
        let targetScale: Double
        let rememberedScale: Double?
    }

    static func actualSizeScale(
        pixelSize: CGSize,
        fittedSize: CGSize,
        backingScale: CGFloat
    ) -> Double {
        guard pixelSize.width > 0, pixelSize.height > 0,
              fittedSize.width > 0, fittedSize.height > 0 else {
            return PhotoZoomGeometry.doubleClickScale
        }
        let scaleFactor = max(backingScale, 1)
        let fittedPixelsWidth = fittedSize.width * scaleFactor
        let fittedPixelsHeight = fittedSize.height * scaleFactor
        let ratio = Double(max(pixelSize.width / fittedPixelsWidth, pixelSize.height / fittedPixelsHeight))
        guard ratio > minimumActualSizeScale else {
            return PhotoZoomGeometry.doubleClickScale
        }
        return PhotoZoomGeometry.clampedScale(ratio)
    }

    static func toggle(
        currentScale: Double,
        actualScale: Double,
        rememberedScale: Double?
    ) -> ToggleResult {
        if abs(currentScale - actualScale) <= targetTolerance {
            let back = PhotoZoomGeometry.clampedScale(rememberedScale ?? 1)
            return ToggleResult(
                targetScale: back < PhotoZoomGeometry.fitSnapScale ? 1 : back,
                rememberedScale: nil
            )
        }
        return ToggleResult(
            targetScale: actualScale,
            rememberedScale: currentScale < PhotoZoomGeometry.fitSnapScale ? 1 : currentScale
        )
    }
}

/// Non-observed runtime state so pointer movement, open timestamp, and the
/// local NSEvent monitor never invalidate `PhotoViewer.body`.
private final class ViewerRuntimeBox {
    var hoverLocation: CGPoint?
    var openedAt = Date()
    var eventMonitor: Any?
    weak var hostWindow: NSWindow?
}

/// Captures the `NSWindow` hosting `PhotoViewer` so local shortcut monitors
/// only respond to the viewer's own window, never a separate Settings window.
private struct ViewerWindowProbe: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.onWindow = onWindow
        onWindow(nsView.window)
    }

    final class ProbeView: NSView {
        var onWindow: ((NSWindow?) -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindow?(window)
        }
    }
}

struct ViewerResponderState: Equatable {
    var isTextOrPopover: Bool
    var isSheetOrModal: Bool
}

/// Watches the key window's `firstResponder` and sheet lifecycle so
/// `ViewerCommands` disables typing-conflicting and modal-conflicting menu
/// shortcuts immediately when a text field, popover, or sheet takes focus.
@MainActor
final class ViewerResponderObserver {
    private var windowObservers: [NSObjectProtocol] = []
    private var firstResponderObservation: NSKeyValueObservation?
    private weak var observedWindow: NSWindow?
    private var onChange: ((ViewerResponderState) -> Void)?

    static func currentState() -> ViewerResponderState {
        guard let window = NSApp.keyWindow else {
            return ViewerResponderState(isTextOrPopover: false, isSheetOrModal: NSApp.modalWindow != nil)
        }
        let isSheet = window.sheetParent != nil || window.attachedSheet != nil || NSApp.modalWindow != nil
        let isPopover = !isSheet && !window.styleMask.contains(.titled)
        let isText = !isSheet && (window.firstResponder is NSText)
        return ViewerResponderState(isTextOrPopover: isPopover || isText, isSheetOrModal: isSheet)
    }

    func start(onChange: @escaping (ViewerResponderState) -> Void) {
        stop()
        self.onChange = onChange
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
            NSWindow.willBeginSheetNotification,
            NSWindow.didEndSheetNotification
        ]
        windowObservers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.attachToKeyWindow() }
            }
        }
        attachToKeyWindow()
    }

    func stop() {
        for token in windowObservers {
            NotificationCenter.default.removeObserver(token)
        }
        windowObservers.removeAll()
        firstResponderObservation?.invalidate()
        firstResponderObservation = nil
        observedWindow = nil
        onChange = nil
    }

    private func attachToKeyWindow() {
        let window = NSApp.keyWindow
        if observedWindow !== window {
            firstResponderObservation?.invalidate()
            firstResponderObservation = nil
            observedWindow = window
            if let window {
                firstResponderObservation = window.observe(\.firstResponder, options: [.new]) { [weak self] _, _ in
                    MainActor.assumeIsolated { self?.report() }
                }
            }
        }
        report()
    }

    private func report() {
        onChange?(Self.currentState())
    }
}
