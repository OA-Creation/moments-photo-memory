import AppKit
import MomentsCore
import SwiftUI

/// The photo flying between a grid cell and the large viewer.
///
/// Opening, the cell's own thumbnail (already decoded, so nothing waits)
/// grows from the cell to where the viewer shows the photo, with the
/// `open` tempo; the viewer keeps its copy hidden until it lands. Closing,
/// the photo shrinks back into its cell with `close` while the card fades.
/// A cell that is not on screen, Reduce Motion, or a zoomed-in photo get the
/// plain fade instead. A flight can be turned around midway: it carries on
/// from where it is, at the speed it has.
///
/// Positions are window coordinates (SwiftUI's global space); the layer
/// that draws the flying photo subtracts its own origin. Only the focused
/// cell reports where it is (`viewerZoomSource`), so the grid does no extra
/// work while it scrolls, and frames are kept out of observation: only the
/// flying photo itself redraws anything.
@MainActor
@Observable
final class ViewerFlight {
    struct Shot: Equatable {
        let id: Int
        let image: NSImage
        let from: CGRect
        /// Where the viewer reported its photo; nil until `photoMoved` fires.
        var to: CGRect?
        /// Deterministic Frame-0 predicted viewer photo rect so the GPU layer
        /// begins flying immediately without waiting 2–3 frames for `GeometryReader`.
        var predictedTo: CGRect? = nil
        var isClosing: Bool

        /// Target rect driven by the GPU compositor: authoritative `to` once
        /// reported, otherwise the Frame-0 deterministic prediction.
        var effectiveTarget: CGRect? { to ?? predictedTo }
    }

    /// The photo in the air, drawn over the whole window; nil when none flies.
    private(set) var shot: Shot?
    /// The viewer hides its own copy of the photo while this one flies.
    private(set) var hidesViewerPhoto = false

    @ObservationIgnored private var cells: [String: CGRect] = [:]
    /// Recently cleared cell frame, kept briefly so double-clicking an already-
    /// selected photo (whose first click deselects it and tears down its marker)
    /// still launches its open flight on Frame 0 without waiting for remount.
    @ObservationIgnored private var lastClearedCell: (id: String, frame: CGRect, at: Date)?
    /// The item ID whose opening was already initiated synchronously, so a
    /// subsequent `.onChange(of: isClosed)` does not restart the same flight.
    @ObservationIgnored private var activeOpenID: String?
    /// Where the open viewer shows its photo.
    @ObservationIgnored private var photoRect: CGRect?
    /// The window area the flying photo is drawn in.
    @ObservationIgnored var bounds: CGRect = .zero {
        didSet {
            if bounds != oldValue { lastClearedCell = nil }
        }
    }
    /// When the open photo lands; the sharp image does not fade in before.
    @ObservationIgnored private(set) var landsAt: Date = .distantPast
    @ObservationIgnored private var nextID = 0
    /// The viewer that reported `photoRect`.
    @ObservationIgnored private var photoViewer: UUID?
    /// Viewers that closed: a card fading out still lays out its photo,
    /// and those reports must not become the next opening's target.
    @ObservationIgnored private var retiredViewers: Set<UUID> = []
    /// Opened before the cell said where it is (the click that focused it
    /// also opened it): its frame is waited for, briefly.
    @ObservationIgnored private var awaitedCell: String?
    /// How many grids that mark their cells are on screen; only then is a
    /// late cell frame worth waiting for.
    @ObservationIgnored private(set) var sourceGrids = 0
    /// The cell's decoded thumbnail, using O(1) best-available RAM lookup so
    /// 400×320 chapter prints, 1600×720 covers, and 560×420 library tiles all hit.
    @ObservationIgnored var thumbnail: (String) -> NSImage? = { id in
        PhotoViewerImageCache.shared.image(for: id)
            ?? ThumbnailCache.shared.bestCachedImage(for: id)
    }
    @ObservationIgnored private var freezeToken: TransitionFreezeGate.Token?
    @ObservationIgnored private var isClosingFlightFlag = false

    /// Non-observed snapshot of whether this flight currently holds an active
    /// transition freeze window, so `PhotoViewerOverlay.body` can seed
    /// `PhotoViewer` without subscribing to `TransitionFreezeGate.isInFlight`.
    var isInFlightNonObserved: Bool { freezeToken != nil }

    /// Non-observed snapshot of whether a closing hero flight is active, so
    /// `PhotoViewerOverlay.body` can clear the card cleanly behind the flying
    /// photo without subscribing to `shot` updates during an opening flight.
    var isClosingFlightNonObserved: Bool { isClosingFlightFlag }

    /// How long a flight may wait for a frame before the plain fade wins.
    static let patience: Duration = .milliseconds(200)

    /// Deterministically computes where `PhotoViewer` lays out `image` inside
    /// `bounds` on Frame 0, accounting for the persisted bottom filmstrip when on.
    static func predictedPhotoRect(
        for image: NSImage,
        in bounds: CGRect,
        showsThumbnails: Bool = UserDefaults.standard.bool(forKey: ViewerFilmstripStorage.key)
    ) -> CGRect? {
        let bottomInset: CGFloat = showsThumbnails ? PhotoFilmstripLayout.Metrics.mac.barHeight + 1 : 0
        return MacHeroLayout.predictedViewerPhotoRect(imageSize: image.size, in: bounds, bottomInset: bottomInset)
    }

    func gridAppeared() { sourceGrids += 1 }
    func gridDisappeared() {
        sourceGrids = max(0, sourceGrids - 1)
        if sourceGrids == 0 { lastClearedCell = nil }
    }

    /// Invalidates any briefly cached deselected-cell frame (e.g. when grid
    /// columns change or layout shifts invalidate prior cell coordinates).
    func clearRecentCellCache() {
        lastClearedCell = nil
    }

    func setCell(_ id: String, frame: CGRect?, cacheForDoubleClick: Bool = false) {
        if frame == nil {
            if cacheForDoubleClick, let previous = cells[id] {
                lastClearedCell = (id: id, frame: previous, at: .now)
            } else if lastClearedCell?.id == id {
                lastClearedCell = nil
            }
        } else {
            lastClearedCell = nil
        }
        cells[id] = frame
        if let frame, awaitedCell == id {
            awaitedCell = nil
            startOpening(id, from: frame)
        }
    }

    /// Starts an open flight only if `open(_:reduceMotion:)` was not already
    /// triggered synchronously for `id` (e.g. via `SelectionModel.onOpenViewer`).
    func openIfNeeded(_ id: String, reduceMotion: Bool) {
        guard activeOpenID != id else { return }
        open(id, reduceMotion: reduceMotion)
    }

    /// The viewer opened `id`.
    func open(_ id: String, reduceMotion: Bool) {
        #if DEBUG
        ViewerOpenMetrics.shared.begin("OPEN", detail: "id=\(id)")
        #endif
        activeOpenID = id
        nextID += 1
        landsAt = .now
        awaitedCell = nil
        isClosingFlightFlag = false
        shot = nil
        hidesViewerPhoto = false
        endFreezeWindow()
        guard !reduceMotion || Self.forcesMotion else {
            Self.note("open:faded(reduce motion)")
            return
        }
        let recentWindow = max(NSEvent.doubleClickInterval, 0.5) + 0.15
        if let cell = cells[id] {
            startOpening(id, from: cell)
        } else if sourceGrids == 0 {
            // Opened from a screen without marked cells: the plain fade.
            lastClearedCell = nil
            Self.note("open:faded(no grid)")
        } else if let recent = lastClearedCell,
                  recent.id == id,
                  Date.now.timeIntervalSince(recent.at) <= recentWindow {
            lastClearedCell = nil
            startOpening(id, from: recent.frame)
        } else {
            // The cell may say where it is a frame later; the photo stays
            // hidden for that long rather than appear and then jump.
            awaitedCell = id
            hidesViewerPhoto = true
            let attempt = nextID
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.patience)
                guard let self, self.nextID == attempt, self.awaitedCell == id else { return }
                self.awaitedCell = nil
                self.hidesViewerPhoto = false
                Self.note("open:faded(no cell)")
            }
        }
    }

    private func startOpening(_ id: String, from cell: CGRect) {
        guard let image = thumbnail(id) else {
            hidesViewerPhoto = false
            Self.note("open:faded(no thumbnail)")
            return
        }
        nextID += 1
        let shotID = nextID
        landsAt = .now + (MotionStep.open.tempo(on: .current)?.duration ?? 0)
        let predicted: CGRect? = {
            guard let rect = Self.predictedPhotoRect(for: image, in: bounds),
                  ViewerZoomPath.canFly(cell: cell, photo: rect, bounds: bounds) else { return nil }
            return rect
        }()
        beginFreezeWindow()
        shot = Shot(id: shotID, image: image, from: cell, to: nil, predictedTo: predicted, isClosing: false)
        hidesViewerPhoto = true
        if let photoRect, let photoViewer { photoMoved(photoRect, by: photoViewer) }
        // The viewer never laid out a photo (none could be read): no flight.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.patience)
            guard let self, let shot = self.shot, shot.id == shotID, shot.to == nil else { return }
            self.abort(shotID, reason: "no photo")
        }
    }

    /// A viewer laid out its photo at `rect`. Until the photo has landed,
    /// a new position turns the flight towards it.
    func photoMoved(_ rect: CGRect, by viewer: UUID) {
        guard !retiredViewers.contains(viewer) else { return }
        #if DEBUG
        ViewerOpenMetrics.shared.recordPhotoMoved(rect)
        #endif
        photoRect = rect
        photoViewer = viewer
        guard var shot, !shot.isClosing, shot.to != rect else { return }
        if shot.to == nil, !ViewerZoomPath.canFly(cell: shot.from, photo: rect, bounds: bounds) {
            abort(shot.id, reason: "off screen")
            return
        }
        shot.to = rect
        self.shot = shot
    }

    /// The flying photo arrived where it was heading.
    func land(_ id: Int, closing: Bool) {
        guard let landed = shot, landed.id == id, landed.isClosing == closing else { return }
        #if DEBUG
        ViewerOpenMetrics.shared.recordLanded(closing: closing)
        #endif
        if closing {
            Self.note("close:landed")
        } else {
            Self.note("open:flew \(Self.describe(landed.from))>\(Self.describe(landed.effectiveTarget))")
        }
        isClosingFlightFlag = false
        shot = nil
        hidesViewerPhoto = false
        landsAt = .now
        endFreezeWindow()
    }

    /// Immediately cuts short an active opening flight (or pending cell wait)
    /// when the user interrupts with zoom/pinch so `PhotoZoomView` mounts and
    /// takes over right away.
    func interruptOpening() {
        if let active = shot, !active.isClosing {
            abort(active.id, reason: "interrupted")
            return
        }
        if awaitedCell != nil {
            awaitedCell = nil
            hidesViewerPhoto = false
            endFreezeWindow()
            Self.note("open:faded(interrupted)")
        }
    }

    private func abort(_ id: Int, reason: String) {
        guard let aborted = shot, aborted.id == id else { return }
        Self.note("\(aborted.isClosing ? "close" : "open"):faded(\(reason))")
        isClosingFlightFlag = false
        shot = nil
        hidesViewerPhoto = false
        endFreezeWindow()
    }

    /// The viewer is closing on `itemID`; it shrinks back into `cellID`'s
    /// cell. `image` stands in when the grid's thumbnail is not at hand.
    func close(_ itemID: String, into cellID: String, by viewer: UUID, image: NSImage?, reduceMotion: Bool, isZoomed: Bool) {
        #if DEBUG
        ViewerOpenMetrics.shared.begin("CLOSE", detail: "id=\(itemID) isZoomed=\(isZoomed)")
        #endif
        activeOpenID = nil
        let from: CGRect? = photoRect
        retire(viewer)
        awaitedCell = nil
        photoRect = nil
        let target: CGRect? = cells[cellID]
        let allowed: Bool = (!reduceMotion || Self.forcesMotion) && !isZoomed
        // Still opening: turn round mid-air.
        if var opening = shot, !opening.isClosing {
            guard allowed, let target else {
                abort(opening.id, reason: "closed")
                return
            }
            opening.to = target
            opening.predictedTo = nil
            opening.isClosing = true
            isClosingFlightFlag = true
            shot = opening
            hidesViewerPhoto = true
            beginFreezeWindow()
            Self.note("close:flew turned round")
            expire(opening.id)
            return
        }
        guard allowed, let from, let target, let flying = thumbnail(itemID) ?? image,
              ViewerZoomPath.canFly(cell: target, photo: from, bounds: bounds) else {
            isClosingFlightFlag = false
            shot = nil
            hidesViewerPhoto = false
            endFreezeWindow()
            Self.note("close:faded")
            return
        }
        nextID += 1
        beginFreezeWindow()
        isClosingFlightFlag = true
        shot = Shot(id: nextID, image: flying, from: from, to: target, isClosing: true)
        // The card fades; its copy of the photo must not linger under this one.
        hidesViewerPhoto = true
        Self.note("close:flew \(Self.describe(from))>\(Self.describe(target))")
        expire(nextID)
    }

    /// Closes whichever viewer last reported its photo frame (used when a child
    /// view such as `PhotoZoomView` triggers dismissal directly).
    func closeCurrent(_ itemID: String, into cellID: String, image: NSImage?, reduceMotion: Bool, isZoomed: Bool) {
        close(itemID, into: cellID, by: photoViewer ?? UUID(), image: image, reduceMotion: reduceMotion, isZoomed: isZoomed)
    }

    /// A closing photo whose animation never reports its end (a hidden
    /// window) does not stay drawn over the grid.
    private func expire(_ id: Int) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, self.shot?.id == id else { return }
            self.isClosingFlightFlag = false
            self.shot = nil
            self.hidesViewerPhoto = false
            self.endFreezeWindow()
        }
    }

    /// A viewer closed or went away: what it reports from now on is ignored.
    func retire(_ viewer: UUID) {
        retiredViewers.insert(viewer)
        if photoViewer == viewer {
            photoRect = nil
            photoViewer = nil
        }
    }

    /// The viewer went away by any route; ends what `close` did not start.
    func viewerClosed() {
        activeOpenID = nil
        awaitedCell = nil
        photoRect = nil
        if shot?.isClosing != true {
            shot = nil
            hidesViewerPhoto = false
            endFreezeWindow()
        }
    }

    private func beginFreezeWindow() {
        endFreezeWindow()
        freezeToken = TransitionFreezeGate.shared.begin(maxDuration: .milliseconds(900))
    }

    private func endFreezeWindow() {
        guard let token = freezeToken else { return }
        freezeToken = nil
        TransitionFreezeGate.shared.end(token)
    }

    #if DEBUG
    /// UI tests (`-MomentsUITestForceMotion`) play the flight even on a
    /// runner with Reduce Motion on, and read what happened from `trace`.
    static let forcesMotion = ProcessInfo.processInfo.arguments.contains("-MomentsUITestForceMotion")
    private(set) static var trace: [String] = []
    private static func note(_ step: String) {
        if forcesMotion { trace.append(step) }
    }
    #else
    static let forcesMotion = false
    private static func note(_ step: String) {}
    #endif

    /// "x,y,w,h", whole points.
    private static func describe(_ rect: CGRect?) -> String {
        guard let rect else { return "-" }
        return [rect.minX, rect.minY, rect.width, rect.height].map { String(Int($0.rounded())) }.joined(separator: ",")
    }
}

/// Draws the flying photo on GPU `CALayer`s over the whole window content.
struct ViewerFlightLayer: View {
    @Environment(ViewerFlight.self) private var flight: ViewerFlight?
    /// Where this layer itself is in the window.
    @State private var origin: CGPoint = .zero

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let shot = flight?.shot {
                MacHeroCompositor(spec: makeSpec(for: shot)) { _, isClosing in
                    flight?.land(shot.id, closing: isClosing)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .id(shot.id)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { frame in
            origin = frame.origin
            flight?.bounds = frame
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func makeSpec(for shot: ViewerFlight.Shot) -> MacHeroCardSpec {
        Self.spec(for: shot, origin: origin)
    }

    static func spec(for shot: ViewerFlight.Shot, origin: CGPoint = .zero) -> MacHeroCardSpec {
        let localFrom = shot.from.offsetBy(dx: -origin.x, dy: -origin.y)
        let localTo = shot.effectiveTarget?.offsetBy(dx: -origin.x, dy: -origin.y)
        return MacHeroCardSpec(
            id: "viewer-\(shot.id)",
            image: shot.image,
            solidFill: nil,
            fromRect: localFrom,
            fromRotation: 0,
            fromBorder: 0,
            fromCornerRadius: 0,
            fromFocus: CoverFocus(x: 0.5, y: 0.5),
            toRect: localTo,
            toRotation: 0,
            toBorder: 0,
            toCornerRadius: 0,
            toFocus: CoverFocus(x: 0.5, y: 0.5),
            step: shot.isClosing ? .close : .open,
            showsShadow: false,
            shadowOpacity: 0,
            shadowRadius: 0,
            shadowOffset: .zero,
            backs: [],
            backsStepAsideOnStart: false,
            backsReturnDelay: 0,
            fadeOutOnArrival: false,
            isFadingOut: false
        )
    }
}

#if DEBUG
/// UI tests only: what the flights did, e.g. "open:flew 10,20,160,120>…".
struct ViewerFlightTraceProbe: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.2)) { _ in
            Color.clear
                .frame(width: 1, height: 1)
                .accessibilityElement()
                .accessibilityLabel(ViewerFlight.trace.joined(separator: ";"))
                .accessibilityIdentifier("debug.viewerFlight")
        }
    }
}
#endif

extension View {
    /// Marks a grid whose cells carry `viewerZoomSource`.
    func viewerZoomSourceGrid() -> some View {
        modifier(ViewerZoomSourceGrid())
    }

    /// Marks a grid cell the large viewer can grow out of and shrink back
    /// into. Only the focused cell measures itself.
    func viewerZoomSource(_ itemID: String) -> some View {
        background { ViewerZoomSourceMarker(itemID: itemID) }
    }

    /// Hoisted variant used by `LibraryPhotoCellContent` to avoid two
    /// `@Environment` subscriptions per cell across dense grids.
    @ViewBuilder
    func viewerZoomSource(_ itemID: String, selection: SelectionModel, flight: ViewerFlight?) -> some View {
        if let flight {
            background { ViewerZoomSourceMarkerContent(itemID: itemID, selection: selection, flight: flight) }
        } else {
            self
        }
    }
}

private struct ViewerZoomSourceGrid: ViewModifier {
    @Environment(ViewerFlight.self) private var flight: ViewerFlight?

    func body(content: Content) -> some View {
        content
            .onAppear { flight?.gridAppeared() }
            .onDisappear { flight?.gridDisappeared() }
    }
}

private struct ViewerZoomSourceMarker: View {
    @Environment(SelectionModel.self) private var selection
    @Environment(ViewerFlight.self) private var flight: ViewerFlight?
    let itemID: String

    var body: some View {
        if let flight {
            ViewerZoomSourceMarkerContent(itemID: itemID, selection: selection, flight: flight)
        }
    }
}

private struct ViewerZoomSourceMarkerContent: View {
    let itemID: String
    let selection: SelectionModel
    let flight: ViewerFlight

    var body: some View {
        if selection.focusedItemID == itemID {
            Color.clear
                .onGeometryChange(for: CGRect.self) { proxy in
                    proxy.frame(in: .global)
                } action: { frame in
                    flight.setCell(itemID, frame: frame)
                }
                .onDisappear {
                    // Only cache the cleared frame for immediate double-click reuse
                    // when focus left this cell (first click deselected it), never
                    // when a still-focused cell scrolled offscreen or tore down.
                    flight.setCell(itemID, frame: nil, cacheForDoubleClick: selection.focusedItemID != itemID)
                }
        }
    }
}
