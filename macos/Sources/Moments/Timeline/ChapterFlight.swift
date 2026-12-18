import AppKit
import MomentsCore
import SwiftUI

/// Opening a chapter from its card (motion design 5.4): the print in front
/// grows into the cover at the top of the chapter's page and its white
/// border goes; the two prints under it step aside, turn a little more and
/// fade. Closing goes back the same way: the cover shrinks onto the card and
/// the two prints come back under it.
///
/// The prints and the cover are copies drawn over the page (as the photo
/// viewer's flight does), so neither page has to stay on screen for them.
/// Both ends are hidden in one update and the page changes in the next, so
/// the page leaving never shows a second copy under the moving one.
@MainActor
@Observable
final class ChapterFlight {
    /// How far each print underneath steps aside, and how much more it turns.
    static let stepAside = CGFloat(MotionTiming.chapterPrintsAside)
    static let extraTurn: Double = MotionTiming.chapterPrintsTurn
    /// Closing, the prints underneath come back this much later.
    static let backReturnDelay: Double = MotionTiming.chapterPrintsReturnDelay
    /// Longest wait for the other end to be laid out before giving up.
    static let patience: Duration = .milliseconds(400)
    /// Wait before accepting a legacy-scroller full-width cover report (short
    /// chapter that never scrolls), giving a tall chapter's `ScrollView` time
    /// to mount its vertical scroller (`710 -> 693`) without starting a second leg.
    static let legacyScrollerSettleDelay: Duration = .milliseconds(80)

    enum Direction { case open, close }

    struct Back: Equatable {
        let item: MediaItem
        /// Already-decoded thumbnail so flying frames never mount `ThumbnailView`.
        let image: NSImage?
        /// Window coordinates, before turning.
        let rect: CGRect
        let rotation: Double
        /// -1 steps left, +1 right.
        let side: CGFloat

        static func == (lhs: Back, rhs: Back) -> Bool {
            lhs.item == rhs.item
                && lhs.image === rhs.image
                && lhs.rect == rhs.rect
                && lhs.rotation == rhs.rotation
                && lhs.side == rhs.side
        }
    }

    struct Shot: Identifiable, Equatable {
        let id = UUID()
        let tripID: String
        let direction: Direction
        let item: MediaItem
        /// Already-decoded thumbnail so flying frames never mount `ThumbnailView`.
        let image: NSImage?
        /// Window coordinates.
        let from: CGRect
        let fromRotation: Double
        let fromBorder: CGFloat
        /// Where it goes: the cover opening; the card's print closing. Known
        /// immediately when the other end's frame is already on hand.
        var to: CGRect?
        var toRotation: Double = 0
        var toBorder: CGFloat = 0
        var fromFocus: CoverFocus = CoverFocus(x: 0.5, y: 0.5)
        var toFocus: CoverFocus = CoverFocus(x: 0.5, y: 0.5)
        var backs: [Back] = []
        var isFadingOut: Bool = false

        static func == (lhs: Shot, rhs: Shot) -> Bool {
            lhs.id == rhs.id
                && lhs.tripID == rhs.tripID
                && lhs.direction == rhs.direction
                && lhs.item == rhs.item
                && lhs.image === rhs.image
                && lhs.from == rhs.from
                && lhs.fromRotation == rhs.fromRotation
                && lhs.fromBorder == rhs.fromBorder
                && lhs.to == rhs.to
                && lhs.toRotation == rhs.toRotation
                && lhs.toBorder == rhs.toBorder
                && lhs.fromFocus == rhs.fromFocus
                && lhs.toFocus == rhs.toFocus
                && lhs.backs == rhs.backs
                && lhs.isFadingOut == rhs.isFadingOut
        }
    }

    /// Where the prints of a card are, as last laid out.
    struct Prints {
        let frame: CGRect
        let covers: [MediaItem]
        let lifted: Bool
        let scale: CGFloat
        let at: Date
    }

    var shot: Shot?
    /// The card whose prints are drawn by the flight just now.
    var hiddenPrints: String?
    /// The chapter whose cover is drawn by the flight just now.
    var hiddenCover: String?
    /// The chapter whose cover is under the window's title bar just now: the
    /// bar is then see-through and its buttons float on the photo. Scrolled
    /// past the cover, the bar is paper again with the chapter's name.
    var coverUnderTitleBar: String?
    /// The page area's height, title bar included; the cover takes about
    /// four tenths of it.
    var pageHeight: CGFloat = 0

    /// Laid-out places, written as views move; nothing redraws for them.
    @ObservationIgnored private var prints: [String: Prints] = [:]
    @ObservationIgnored private var covers: [String: (frame: CGRect, item: MediaItem)] = [:]
    /// The page area, in window coordinates.
    @ObservationIgnored var bounds: CGRect = .zero
    /// How much of the top of `bounds` the title bar covers: the title bar's
    /// bottom edge is at `bounds.minY + titleBarHeight`.
    @ObservationIgnored var titleBarHeight: CGFloat = 0
    /// Set while the shelf is temporarily scaled down on open so scaled card
    /// geometry never overwrites the resting 1.0-scale landing coordinates.
    @ObservationIgnored var ignoresPrintGeometry = false
    /// Set while a chapter is opening from its card, read once by its cover
    /// to hold its title back.
    @ObservationIgnored private(set) var enteringTripID: String?
    @ObservationIgnored private var expiry: Task<Void, Never>?
    @ObservationIgnored private var closeLandTask: Task<Void, Never>?
    @ObservationIgnored private var openCoverSettleTask: Task<Void, Never>?
    @ObservationIgnored private var freezeToken: TransitionFreezeGate.Token?
    /// Tracks a `coverUnderTitleBar` pre-seed set on Frame 0 of `beginOpen` so
    /// an early `cancel()` restores the title bar cleanly.
    @ObservationIgnored private var titleBarPreseededFor: String?

    #if DEBUG
    /// UI tests (`-MomentsUITestForceMotion`) play the flight even on a
    /// runner with Reduce Motion on, and read what happened from `trace`.
    static let forcesMotion = ProcessInfo.processInfo.arguments.contains("-MomentsUITestForceMotion")
    private(set) static var trace: [String] = []
    static func note(_ step: String) {
        if forcesMotion { trace.append(step) }
    }
    #else
    static let forcesMotion = false
    static func note(_ step: String) {}
    #endif

    // MARK: Where things are

    func record(prints frame: CGRect, of tripID: String, covers: [MediaItem], lifted: Bool, scale: CGFloat) {
        guard !ignoresPrintGeometry else { return }
        let card = Prints(frame: frame, covers: covers, lifted: lifted, scale: scale, at: .now)
        prints[tripID] = card
        // Event-driven off-screen close landing: as soon as the returning shelf
        // scrolls the card into sight, settle without a 16 ms polling loop.
        if let current = shot,
           current.direction == .close,
           current.tripID == tripID,
           current.to == nil,
           !current.isFadingOut,
           frame.width >= 1, frame.height >= 1,
           bounds.isEmpty || bounds.intersects(frame) {
            scheduleDeferredCloseLand(tripID: tripID, shotID: current.id)
        }
    }

    /// True when the card's prints are already laid out within the visible page area.
    func hasVisiblePrints(of tripID: String) -> Bool {
        guard let card = prints[tripID], card.frame.width >= 1, card.frame.height >= 1 else { return false }
        return bounds.isEmpty || bounds.intersects(card.frame)
    }

    /// A new cover picked on the card reorders its prints in place.
    func updateCovers(_ covers: [MediaItem], of tripID: String) {
        guard let card = prints[tripID] else { return }
        prints[tripID] = Prints(frame: card.frame, covers: covers, lifted: card.lifted, scale: card.scale, at: .now)
    }

    /// The card scrolled out of the shelf's lazy list.
    func forgetPrints(of tripID: String) {
        prints[tripID] = nil
    }

    /// Hovering fans the prints out without moving their frame.
    func updateLifted(_ lifted: Bool, of tripID: String) {
        guard let card = prints[tripID] else { return }
        prints[tripID] = Prints(frame: card.frame, covers: card.covers, lifted: lifted, scale: card.scale, at: .now)
    }

    func record(cover frame: CGRect, of tripID: String, item: MediaItem) {
        recordCover(
            frame,
            of: tripID,
            item: item,
            scrollerStyle: NSScroller.preferredScrollerStyle,
            legacyScrollerWidth: NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        )
    }

    func recordCover(
        _ frame: CGRect,
        of tripID: String,
        item: MediaItem,
        scrollerStyle: NSScroller.Style,
        legacyScrollerWidth: CGFloat
    ) {
        #if DEBUG
        // UI tests compare the landing with the cover's own frame: the cover's
        // accessibility frame takes in the whole photo, overflow included.
        let old: CGRect? = covers[tripID]?.frame
        if old.map({ (old: CGRect) -> Bool in abs(old.width - frame.width) >= 0.5 || abs(old.height - frame.height) >= 0.5 }) ?? true {
            Self.note("cover:\(Int(frame.minY.rounded())),\(Int(frame.width.rounded())),\(Int(frame.height.rounded()))")
        }
        #endif
        covers[tripID] = (frame, item)
        if titleBarPreseededFor == tripID {
            titleBarPreseededFor = nil
        }
        let under: String? = frame.maxY > bounds.minY + titleBarHeight + 1 ? tripID : nil
        if coverUnderTitleBar != under {
            coverUnderTitleBar = under
            Self.note(under == nil ? "bar:paper" : "bar:cover")
        }
        // The cover the open flight is waiting for has been laid out, or
        // has settled somewhere else since. Under legacy scrollbars, a tall
        // chapter briefly reports full page width (`710`) before `ScrollView`
        // mounts its scroller (`693`), whereas a short non-scrolling chapter
        // stays at `710`. Hold a legacy-scroller width-only increase for
        // `legacyScrollerSettleDelay`: if the scroller arrives, cancel with
        // zero extra leg; if the cover stays full-width, smoothly widen the
        // target mid-flight so short chapters never snap on landing.
        if var shot, shot.direction == .open, shot.tripID == tripID {
            guard let to = shot.to else {
                openCoverSettleTask?.cancel()
                openCoverSettleTask = nil
                shot.to = frame
                self.shot = shot
                return
            }
            if Self.isClose(to, frame) {
                openCoverSettleTask?.cancel()
                openCoverSettleTask = nil
                return
            }
            if Self.isTransientLegacyScrollerWidthMismatch(
                currentTarget: to,
                reported: frame,
                pageBounds: bounds,
                scrollerStyle: scrollerStyle,
                legacyScrollerWidth: legacyScrollerWidth
            ) {
                scheduleLegacyScrollerWidthSettle(tripID: tripID, shotID: shot.id, reportedFrame: frame)
                return
            }
            openCoverSettleTask?.cancel()
            openCoverSettleTask = nil
            shot.to = frame
            self.shot = shot
        }
    }

    /// True when `reported` differs from `currentTarget` solely by the legacy
    /// vertical scrollbar width (matching `pageBounds.width` before the
    /// `ScrollView` lays out its scroller), so an open flight already aimed at
    /// `predictedCoverFrame` does not start a redundant mid-flight leg.
    static func isTransientLegacyScrollerWidthMismatch(
        currentTarget: CGRect,
        reported: CGRect,
        pageBounds: CGRect,
        scrollerStyle: NSScroller.Style = NSScroller.preferredScrollerStyle,
        legacyScrollerWidth: CGFloat = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
    ) -> Bool {
        guard scrollerStyle == .legacy, legacyScrollerWidth > 0, pageBounds.width >= 1 else {
            return false
        }
        let sameOriginAndHeight =
            abs(currentTarget.minX - reported.minX) < 0.5
            && abs(currentTarget.minY - reported.minY) < 0.5
            && abs(currentTarget.height - reported.height) < 0.5
        guard sameOriginAndHeight else { return false }
        let widthDelta = reported.width - currentTarget.width
        let matchesUnscrolledPageWidth = abs(reported.width - pageBounds.width) < 1.0
        return matchesUnscrolledPageWidth && abs(widthDelta - legacyScrollerWidth) < 2.0
    }

    /// The open chapter switched to a different cover photo in place, so
    /// closing immediately flies the new cover back onto the shelf card.
    func updateCoverItem(_ item: MediaItem, of tripID: String) {
        guard let existing = covers[tripID] else { return }
        covers[tripID] = (existing.frame, item)
    }

    /// The chapter's page went: the title bar is paper again.
    func coverGone(_ tripID: String) {
        guard coverUnderTitleBar == tripID else { return }
        coverUnderTitleBar = nil
        Self.note("bar:paper")
    }

    /// The page area as laid out, with the title bar's share of its top
    /// (none when the area stops under the title bar, as an overlay's does).
    /// Window coordinates start at the window's top edge, so the page,
    /// title bar included, is as high as the area's bottom.
    func record(page frame: CGRect, titleBar: CGFloat) {
        bounds = frame
        titleBarHeight = titleBar
        if abs(pageHeight - frame.maxY) >= 0.5 { pageHeight = frame.maxY }
    }

    /// The cover's height: about four tenths of the page, title bar
    /// included, as the approved design shows it.
    var coverHeight: CGFloat {
        guard pageHeight > 0 else { return ChapterCoverMetrics.fallbackHeight }
        return min(ChapterCoverMetrics.maximumHeight, max(ChapterCoverMetrics.minimumHeight, (pageHeight * ChapterCoverMetrics.pageShare).rounded()))
    }

    func isEntering(_ tripID: String) -> Bool { enteringTripID == tripID }

    func isOpening(_ tripID: String) -> Bool {
        shot?.direction == .open && shot?.tripID == tripID
    }

    func isClosing(_ tripID: String) -> Bool {
        shot?.direction == .close && shot?.tripID == tripID
    }

    /// Where the chapter's cover will land on open, known from the page bounds
    /// before `TripDetailView` even mounts so frame 0 starts flying immediately.
    var predictedCoverFrame: CGRect? {
        MacHeroLayout.predictedCoverFrame(pageBounds: bounds, coverHeight: coverHeight)
    }

    /// Resolves the exact cover framing focus synchronously on Frame 0 so the
    /// GPU `CALayer` interpolates `contentsRect` directly to the cover's final crop.
    static func resolvedFocus(for tripID: String, itemID: String) -> CoverFocus {
        TripCoverFocusChoice.focus(for: tripID, itemID: itemID)
            ?? ChapterCoverStore.book().focus[itemID]
            ?? CoverFocus(x: 0.5, y: 0.5)
    }

    // MARK: Opening and closing

    /// Starts opening the chapter from its card. Returns false when there is
    /// nothing to fly (Reduce Motion, no prints laid out, a flight already
    /// going); the caller then opens it as before.
    func beginOpen(_ tripID: String, reduceMotion: Bool) -> Bool {
        guard !reduceMotion, shot == nil, let card = prints[tripID],
              card.frame.width >= 1, card.frame.height >= 1,
              // A card out of sight (opened from a map stamp) has nothing to grow from.
              bounds.isEmpty || bounds.intersects(card.frame),
              let front = Self.placements(count: card.covers.count, lifted: card.lifted, scale: card.scale).last,
              front.index < card.covers.count
        else { return false }
        let places = Self.placements(count: card.covers.count, lifted: card.lifted, scale: card.scale)
        let origin = card.frame.origin
        let backs: [Back] = Self.backs(places, covers: card.covers, origin: origin)
        let frontItem: MediaItem = card.covers[front.index]
        let targetFocus = Self.resolvedFocus(for: tripID, itemID: frontItem.id)
        beginFreezeWindow()
        shot = Shot(
            tripID: tripID,
            direction: .open,
            item: frontItem,
            image: Self.cachedFlightImage(for: frontItem.id),
            from: front.rect.offsetBy(dx: origin.x, dy: origin.y),
            fromRotation: front.rotation,
            fromBorder: TripPrints.border,
            to: predictedCoverFrame,
            fromFocus: CoverFocus(x: 0.5, y: 0.5),
            toFocus: targetFocus,
            backs: backs
        )
        hiddenPrints = tripID
        hiddenCover = tripID
        enteringTripID = tripID
        if coverUnderTitleBar != tripID {
            coverUnderTitleBar = tripID
            titleBarPreseededFor = tripID
            Self.note("bar:cover")
        }
        Self.note("open:start")
        expireLater()
        return true
    }

    /// Starts closing the open chapter onto its card. Returns false when
    /// there is nothing to fly (Reduce Motion, the cover scrolled away);
    /// the caller then closes it as before.
    func beginClose(_ tripID: String, reduceMotion: Bool) -> Bool {
        guard !reduceMotion, shot == nil, let cover = covers[tripID],
              cover.frame.width >= 1,
              bounds.isEmpty || cover.frame.maxY > bounds.minY + titleBarHeight + 40
        else { return false }
        beginFreezeWindow()
        let startFocus = Self.resolvedFocus(for: tripID, itemID: cover.item.id)
        var next = Shot(
            tripID: tripID,
            direction: .close,
            item: cover.item,
            image: Self.cachedFlightImage(for: cover.item.id),
            from: cover.frame,
            fromRotation: 0,
            fromBorder: 0,
            fromFocus: startFocus,
            toFocus: CoverFocus(x: 0.5, y: 0.5)
        )
        // Because the shelf stays warm at rest scale, a visible card's exact
        // landing frame is already known: start shrinking on frame 0 without
        // waiting for a cold remount or 16 ms polling loop.
        if let card = prints[tripID],
           card.frame.width >= 1, card.frame.height >= 1,
           bounds.isEmpty || bounds.intersects(card.frame),
           let front = Self.placements(count: card.covers.count, lifted: card.lifted, scale: card.scale).last,
           front.index < card.covers.count {
            let origin = card.frame.origin
            let places = Self.placements(count: card.covers.count, lifted: card.lifted, scale: card.scale)
            next.to = front.rect.offsetBy(dx: origin.x, dy: origin.y)
            next.toRotation = front.rotation
            next.toBorder = TripPrints.border
            next.backs = Self.backs(places, covers: card.covers, origin: origin)
        }
        shot = next
        hiddenPrints = tripID
        hiddenCover = tripID
        enteringTripID = nil
        Self.note("close:start")
        expireLater()
        return true
    }

    /// The card's prints, once the returning shelf has laid them out and
    /// they have stopped moving (the shelf scrolls back to the card).
    func settledPrints(of tripID: String, since start: Date) -> Prints? {
        guard let card = prints[tripID], card.at > start else { return nil }
        return card
    }

    /// Fills in where the closing flight lands.
    @discardableResult
    func land(_ card: Prints, for shotID: UUID) -> Bool {
        guard var shot, shot.id == shotID, shot.direction == .close,
              let front = Self.placements(count: card.covers.count, lifted: card.lifted, scale: card.scale).last,
              front.index < card.covers.count
        else { return false }
        let origin = card.frame.origin
        let places = Self.placements(count: card.covers.count, lifted: card.lifted, scale: card.scale)
        shot.to = front.rect.offsetBy(dx: origin.x, dy: origin.y)
        shot.toRotation = front.rotation
        shot.toBorder = TripPrints.border
        shot.backs = Self.backs(places, covers: card.covers, origin: origin)
        self.shot = shot
        return true
    }

    /// Triggers a smooth fade-out when the target never appears (e.g. off-screen card).
    func giveUp(_ shotID: UUID) {
        guard var current = shot, current.id == shotID, !current.isFadingOut else { return }
        current.isFadingOut = true
        shot = current
    }

    /// The flight is over: both ends show again.
    func finished(_ shotID: UUID, how: String) {
        guard shot?.id == shotID else { return }
        Self.note("\(shot?.direction == .open ? "open" : "close"):\(how)")
        clear(restorePreseededTitleBar: how != "landed")
    }

    /// Somewhere else was chosen: nothing stays hidden.
    func cancel() {
        guard shot != nil || hiddenPrints != nil || hiddenCover != nil || freezeToken != nil else { return }
        clear(restorePreseededTitleBar: true)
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

    private func scheduleDeferredCloseLand(tripID: String, shotID: UUID) {
        closeLandTask?.cancel()
        closeLandTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(24))
            guard let self, !Task.isCancelled,
                  let current = self.shot, current.id == shotID, current.to == nil,
                  let card = self.prints[tripID],
                  card.frame.width >= 1, card.frame.height >= 1 else { return }
            if !self.land(card, for: shotID) {
                self.giveUp(shotID)
            }
        }
    }

    private func scheduleLegacyScrollerWidthSettle(tripID: String, shotID: UUID, reportedFrame: CGRect) {
        openCoverSettleTask?.cancel()
        openCoverSettleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.legacyScrollerSettleDelay)
            guard let self, !Task.isCancelled,
                  var current = self.shot,
                  current.id == shotID,
                  current.direction == .open,
                  current.tripID == tripID,
                  let latestCover = self.covers[tripID]?.frame,
                  Self.isClose(latestCover, reportedFrame),
                  current.to.map({ !Self.isClose($0, latestCover) }) ?? true
            else { return }
            self.openCoverSettleTask = nil
            current.to = latestCover
            self.shot = current
        }
    }

    private func clear(restorePreseededTitleBar: Bool) {
        expiry?.cancel()
        expiry = nil
        closeLandTask?.cancel()
        closeLandTask = nil
        openCoverSettleTask?.cancel()
        openCoverSettleTask = nil
        endFreezeWindow()
        if restorePreseededTitleBar, let preseeded = titleBarPreseededFor, coverUnderTitleBar == preseeded {
            coverUnderTitleBar = nil
        }
        titleBarPreseededFor = nil
        shot = nil
        hiddenPrints = nil
        hiddenCover = nil
        enteringTripID = nil
    }

    /// A flight whose layer went away (the page changed under it) must not
    /// keep a card or cover hidden.
    private func expireLater() {
        expiry?.cancel()
        let id = shot?.id
        expiry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard let self, !Task.isCancelled, let id else { return }
            self.finished(id, how: "expired")
        }
    }

    /// Within half a point.
    static func isClose(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 0.5 && abs(a.minY - b.minY) < 0.5 && abs(a.width - b.width) < 0.5 && abs(a.height - b.height) < 0.5
    }

    static func placements(count: Int, lifted: Bool, scale: CGFloat) -> [TripPrints.Placement] {
        TripPrints.placements(count: count, lifted: lifted, scale: scale)
    }

    /// The prints under the front one, in window coordinates: the first
    /// steps left, the second right.
    private static func backs(_ places: [TripPrints.Placement], covers: [MediaItem], origin: CGPoint) -> [Back] {
        var backs: [Back] = []
        for place in places.dropLast() where place.index < covers.count {
            let item: MediaItem = covers[place.index]
            backs.append(Back(
                item: item,
                image: cachedFlightImage(for: item.id),
                rect: place.rect.offsetBy(dx: origin.x, dy: origin.y),
                rotation: place.rotation,
                side: backs.isEmpty ? -1 : 1
            ))
        }
        return backs
    }

    /// Highest-resolution already-decoded bitmap currently in RAM for `id`
    /// in O(1), regardless of which grid size or viewer originally decoded it.
    private static func cachedFlightImage(for id: String) -> NSImage? {
        PhotoViewerImageCache.shared.image(for: id)
            ?? ThumbnailCache.shared.bestCachedImage(for: id)
    }
}

/// Over the chapters page: the prints and cover in flight on GPU `CALayer`s.
struct ChapterFlightLayer: View {
    @Environment(ChapterFlight.self) private var flight: ChapterFlight?
    /// Exact `.global` frame of the `ZStack` hosting `MacHeroCompositor`
    /// (extending under the title bar only, never across the sidebar).
    @State private var frame: CGRect = .zero
    /// Title bar height reported by the safe-area container outside `.ignoresSafeArea`.
    @State private var titleBarHeight: CGFloat = 0

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let shot = flight?.shot {
                ChapterFlightGPUView(shot: shot, origin: frame.origin)
                    .id(shot.id)
            }
            #if DEBUG
            if ChapterFlight.forcesMotion {
                ChapterFlightTraceProbe()
            }
            #endif
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // Measure inside `.ignoresSafeArea(.container, edges: .top)` so `frame`
        // matches `MacHeroCompositorView`'s exact AppKit window rect (0.0 pt
        // sidebar or titlebar drift) and `flight.predictedCoverFrame` starts at
        // the true top of the cover under the title bar.
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { rect in
            frame = rect
            flight?.record(page: rect, titleBar: titleBarHeight)
        }
        // Up to the window's top edge only (matching `TripDetailView`): never
        // ignore the `NavigationSplitView` leading sidebar safe area.
        .ignoresSafeArea(.container, edges: .top)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.safeAreaInsets.top
        } action: { top in
            titleBarHeight = top
            if frame.width >= 1, frame.height >= 1 {
                flight?.record(page: frame, titleBar: top)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(!ChapterFlight.forcesMotion)
    }
}

#if DEBUG
/// UI tests only: what the chapter flights did, e.g. "open:start;open:landed".
private struct ChapterFlightTraceProbe: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.2)) { _ in
            Color.clear
                .frame(width: 1, height: 1)
                .accessibilityElement()
                .accessibilityLabel(ChapterFlight.trace.joined(separator: ";"))
                .accessibilityIdentifier("debug.chapterFlight")
        }
    }
}
#endif

/// Bridges a `ChapterFlight.Shot` into the unified `MacHeroCompositor` GPU
/// `CALayer` presenter with zero CPU frame-resize SwiftUI animation and zero
/// 16 ms polling loops.
private struct ChapterFlightGPUView: View {
    let shot: ChapterFlight.Shot
    let origin: CGPoint
    @Environment(ChapterFlight.self) private var flight: ChapterFlight?

    private var spec: MacHeroCardSpec {
        let localFrom = shot.from.offsetBy(dx: -origin.x, dy: -origin.y)
        let localTo = shot.to?.offsetBy(dx: -origin.x, dy: -origin.y)
        let backs: [MacHeroBackPrint] = shot.backs.map { back in
            MacHeroBackPrint(
                id: back.item.id,
                image: back.image,
                rect: back.rect.offsetBy(dx: -origin.x, dy: -origin.y),
                rotation: back.rotation,
                side: back.side,
                stepAside: ChapterFlight.stepAside,
                extraTurn: ChapterFlight.extraTurn,
                border: TripPrints.border
            )
        }
        return MacHeroCardSpec(
            id: shot.id.uuidString,
            image: shot.image,
            solidFill: nil,
            fromRect: localFrom,
            fromRotation: shot.fromRotation,
            fromBorder: shot.fromBorder,
            fromCornerRadius: 0,
            fromFocus: shot.fromFocus,
            toRect: localTo,
            toRotation: shot.toRotation,
            toBorder: shot.toBorder,
            toCornerRadius: 0,
            toFocus: shot.toFocus,
            step: shot.direction == .open ? .open : .close,
            showsShadow: false,
            shadowOpacity: 0,
            shadowRadius: 0,
            shadowOffset: .zero,
            backs: backs,
            backsStepAsideOnStart: shot.direction == .close,
            backsReturnDelay: ChapterFlight.backReturnDelay,
            fadeOutOnArrival: false,
            isFadingOut: shot.isFadingOut
        )
    }

    var body: some View {
        MacHeroCompositor(spec: spec) { _, _ in
            let how = shot.isFadingOut ? "faded" : "landed"
            flight?.finished(shot.id, how: how)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            if let to = shot.to {
                noteFlight(to: to)
            }
        }
        .onChange(of: shot.to) { _, next in
            if let next {
                noteFlight(to: next)
            }
        }
        .task(id: shot.id) {
            guard shot.to == nil else { return }
            let timeout: Duration = shot.direction == .open ? ChapterFlight.patience : .milliseconds(500)
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled,
                  let current = flight?.shot,
                  current.id == shot.id,
                  current.to == nil else { return }
            flight?.giveUp(shot.id)
        }
    }

    private func noteFlight(to: CGRect) {
        let verb = shot.direction == .open ? "open" : "close"
        ChapterFlight.note("\(verb):flew \(Self.describe(shot.from))>\(Self.describe(to))")
    }

    private static func describe(_ rect: CGRect) -> String {
        [rect.minX, rect.minY, rect.width, rect.height].map { String(Int($0.rounded())) }.joined(separator: ",")
    }
}

/// When the cover's name and dates come in, after the page starts opening.
enum ChapterCoverTiming {
    static let titleDelay: Double = MotionTiming.chapterTitleDelay
    static let titleRise = CGFloat(MotionTiming.chapterTitleRise)
    /// The page under the cover starts rising this much later.
    static let bodyDelay: Double = MotionTiming.chapterBodyDelay
}

/// The cover's size: about four tenths of the page, title bar included.
enum ChapterCoverMetrics {
    static let pageShare: CGFloat = 0.4
    static let maximumHeight: CGFloat = 360
    static let minimumHeight: CGFloat = 200
    /// Before the page has been measured.
    static let fallbackHeight: CGFloat = 280
    /// Scrolling, the photo moves this much slower than the page over it.
    static let parallax: CGFloat = 0.3
    /// Wide enough for a full-width cover on a large window.
    static let sharpSize = CGSize(width: 1600, height: 720)
}

/// The chapter's cover at the top of its page: its first photo, from the
/// window's top edge (the title bar's buttons float on it), with the
/// chapter's name and dates on it and, for a chapter recorded together,
/// both people and "Shared".
struct ChapterCover<DateLine: View>: View {
    let tripID: String
    let item: MediaItem
    let name: String
    /// Grey real-name line shown beneath a partner's private chapter name (NQ1 A).
    var ownerGreyLine: String? = nil
    /// Partner-only menu action to rename a received shared chapter privately.
    var onRenameForMe: (() -> Void)? = nil
    /// "5 days · 86 photos", after the dates.
    var detail: String? = nil
    var shared: Bool = false
    var ownFace: FaceObservation? = nil
    var partnerFace: FaceObservation? = nil
    var myName: String = ""
    var partnerName: String = ""
    /// Whether the cover can be changed or repositioned on this chapter.
    var canChangeCover: Bool = false
    /// Whether the chapter has at least two photos to pick another cover from.
    var canPickCover: Bool = false
    /// Shared popover state so both the hover pill and the `•••` menu open it.
    var isPickingCover: Binding<Bool>? = nil
    /// Popover body for choosing a cover, shared with the shelf card.
    var coverPickerContent: (() -> AnyView)? = nil
    /// Custom framing saved for `(tripID, item.id)` in `TripCoverFocusChoice`.
    var manualFocus: CoverFocus? = nil
    /// Persists a custom framing focus when the person clicks Done.
    var onSaveFocus: ((CoverFocus) -> Void)? = nil
    /// Tells the outer `ScrollView` to pause scrolling while framing drags run.
    var onRepositioningChange: ((Bool) -> Void)? = nil
    @ViewBuilder let dateLine: () -> DateLine
    @Environment(ChapterFlight.self) private var flight: ChapterFlight?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var titleShown: Bool
    @State private var sharp: NSImage?
    @State private var sharpItemID: String?
    /// Where the photo's subject is (0–1 from the top left), so a wide crop keeps it.
    @State private var focus: CoverFocus?
    @State private var isHovering = false
    @State private var isRepositioning = false
    @State private var draftFocus: CoverFocus?
    @State private var dragStartFocus: CoverFocus?
    @State private var coverSize: CGSize = .zero
    @State private var hasLoadedInitialCover = false
    /// When the initial cover opened without cached Vision saliency, lock its
    /// visible focus so background saliency caching never snaps the landed photo.
    @State private var lockedInitialFocusItemID: String?

    /// The sharp image fades in no earlier than this after the page opens.
    static var sharpNotBefore: Double { MotionTiming.chapterSharpNotBefore }

    init(
        tripID: String,
        item: MediaItem,
        name: String,
        ownerGreyLine: String? = nil,
        onRenameForMe: (() -> Void)? = nil,
        detail: String? = nil,
        shared: Bool = false,
        ownFace: FaceObservation? = nil,
        partnerFace: FaceObservation? = nil,
        myName: String = "",
        partnerName: String = "",
        entering: Bool,
        canChangeCover: Bool = false,
        canPickCover: Bool = false,
        isPickingCover: Binding<Bool>? = nil,
        coverPickerContent: (() -> AnyView)? = nil,
        manualFocus: CoverFocus? = nil,
        onSaveFocus: ((CoverFocus) -> Void)? = nil,
        onRepositioningChange: ((Bool) -> Void)? = nil,
        @ViewBuilder dateLine: @escaping () -> DateLine
    ) {
        self.tripID = tripID
        self.item = item
        self.name = name
        self.ownerGreyLine = ownerGreyLine
        self.onRenameForMe = onRenameForMe
        self.detail = detail
        self.shared = shared
        self.ownFace = ownFace
        self.partnerFace = partnerFace
        self.myName = myName
        self.partnerName = partnerName
        self.canChangeCover = canChangeCover
        self.canPickCover = canPickCover
        self.isPickingCover = isPickingCover
        self.coverPickerContent = coverPickerContent
        self.manualFocus = manualFocus
        self.onSaveFocus = onSaveFocus
        self.onRepositioningChange = onRepositioningChange
        self.dateLine = dateLine
        _titleShown = State(initialValue: !entering)
        _focus = State(initialValue: ChapterCoverStore.book().focus[item.id])
    }

    private var displayedFocus: CoverFocus {
        draftFocus ?? manualFocus ?? focus ?? CoverFocus(x: 0.5, y: 0.5)
    }

    private var currentImageSize: CGSize {
        if let sharp, sharpItemID == item.id, sharp.size.width > 0, sharp.size.height > 0 {
            return sharp.size
        }
        if item.width > 0, item.height > 0 {
            return CGSize(width: item.width, height: item.height)
        }
        return .zero
    }

    private var canReposition: Bool {
        guard canChangeCover, onSaveFocus != nil else { return false }
        guard coverSize.width >= 1, coverSize.height >= 1,
              currentImageSize.width >= 1, currentImageSize.height >= 1 else { return true }
        return FocusedFill.hasOverflow(imageSize: currentImageSize, in: coverSize)
    }

    private var showsHoverControls: Bool {
        canChangeCover && !isRepositioning && (isHovering || isPickingCover?.wrappedValue == true)
    }

    private var pickingBinding: Binding<Bool> {
        isPickingCover ?? .constant(false)
    }

    var body: some View {
        let height: CGFloat = flight?.coverHeight ?? ChapterCoverMetrics.fallbackHeight
        ZStack(alignment: .bottomLeading) {
            photo
                .modifier(ChapterCoverFlightOpacity(tripID: tripID))
                .accessibilityHidden(true)

            if isRepositioning {
                repositionHint
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(.top, 14)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }

            HStack(alignment: .bottom, spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(name)
                        .font(PaperType.hero)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .shadow(color: Paper.shadow.opacity(0.45), radius: 3, y: 1)
                        .accessibilityIdentifier("trips.cover.name.\(tripID)")
                    if let ownerGreyLine {
                        Text(ownerGreyLine)
                            .font(.callout)
                            .foregroundStyle(Color.white.opacity(0.84))
                            .lineLimit(1)
                            .shadow(color: Paper.shadow.opacity(0.45), radius: 3, y: 1)
                            .accessibilityIdentifier("trips.cover.realName.\(tripID)")
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        dateLine()
                            .lineLimit(1)
                            .layoutPriority(1)
                        if let detail {
                            Text(verbatim: "· " + detail)
                                .font(.callout.weight(.medium).monospacedDigit())
                                .foregroundStyle(Color.white.opacity(0.92))
                                .lineLimit(1)
                                .shadow(color: Paper.shadow.opacity(0.45), radius: 3, y: 1)
                                // The page's summary line, as without a cover.
                                .accessibilityIdentifier("trips.summary")
                        }
                    }
                }
                .allowsHitTesting(!isRepositioning)
                .contextMenu {
                    if let onRenameForMe {
                        Button(action: onRenameForMe) {
                            Label(String(localized: "Rename for me…", table: "MainWindow"), systemImage: "pencil")
                        }
                        .accessibilityIdentifier("trips.cover.renameForMe.\(tripID)")
                    }
                }

                Spacer(minLength: 16)

                HStack(spacing: 8) {
                    if isRepositioning {
                        repositionActionButtons
                            .transition(.opacity)
                    } else {
                        if showsHoverControls && (canPickCover || canReposition) {
                            hoverControlPill
                                .transition(.opacity)
                                .modifier(ChapterCoverFlightOpacity(tripID: tripID))
                        }
                        if shared {
                            ChapterTogetherBadge(
                                ownFace: ownFace,
                                partnerFace: partnerFace,
                                myName: myName,
                                partnerName: partnerName
                            )
                        }
                    }
                }
                .popover(isPresented: pickingBinding, arrowEdge: .bottom) {
                    if let coverPickerContent {
                        coverPickerContent()
                    }
                }
            }
            .padding(.horizontal, PaperMetrics.screenInset)
            .padding(.bottom, 24)
            .opacity(titleShown ? 1 : 0)
            .offset(y: titleShown ? 0 : ChapterCoverTiming.titleRise)
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .clipped()
        .onHover { hovering in
            withAnimation(Motion.animation(Motion.settle, reduceMotion: reduceMotion)) {
                isHovering = hovering
            }
        }
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { frame in
            if abs(coverSize.width - frame.width) >= 0.5 || abs(coverSize.height - frame.height) >= 0.5 {
                coverSize = frame.size
            }
            flight?.record(cover: frame, of: tripID, item: item)
        }
        .onChange(of: item.id) { (_: String, _: String) in
            flight?.updateCoverItem(item, of: tripID)
            if isRepositioning { cancelReposition() }
        }
        .onChange(of: pickingBinding.wrappedValue) { _, picking in
            if picking && isRepositioning {
                cancelReposition()
            }
        }
        .onAppear {
            guard !titleShown else { return }
            withAnimation(Motion.move.delay(ChapterCoverTiming.titleDelay)) { titleShown = true }
        }
        .onDisappear {
            flight?.coverGone(tripID)
            if isRepositioning {
                isRepositioning = false
                draftFocus = nil
                dragStartFocus = nil
                onRepositioningChange?(false)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryDecisionChanged)) { note in
            if note.object as? String == ChapterCoverStore.key {
                guard lockedInitialFocusItemID != item.id else { return }
                focus = ChapterCoverStore.book().focus[item.id]
            }
        }
        .task(id: item.id) {
            await loadSharpAndFocus()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("trips.chapterCover")
    }

    private var hoverControlPill: some View {
        HStack(spacing: 0) {
            if canPickCover {
                Button {
                    if isRepositioning { cancelReposition() }
                    isPickingCover?.wrappedValue = true
                } label: {
                    Label(String(localized: "Change Cover…"), systemImage: "photo")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(String(localized: "Change Cover…"))
                .accessibilityIdentifier("chapter.cover.change")
            }
            if canPickCover && canReposition {
                Divider()
                    .frame(height: 14)
            }
            if canReposition {
                Button {
                    beginReposition()
                } label: {
                    Label(String(localized: "Reposition"), systemImage: "arrow.up.and.down")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(String(localized: "Reposition"))
                .accessibilityIdentifier("chapter.cover.reposition")
            }
        }
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.45), lineWidth: 1))
        .environment(\.colorScheme, .dark)
    }

    private var repositionHint: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.up.and.down")
                .font(.caption.weight(.semibold))
            Text(String(localized: "Drag up or down to frame the cover"))
                .font(.callout.weight(.medium))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.35), lineWidth: 1))
        .environment(\.colorScheme, .dark)
        .accessibilityIdentifier("chapter.cover.reposition.hint")
    }

    private var repositionActionButtons: some View {
        HStack(spacing: 8) {
            Button {
                cancelReposition()
            } label: {
                Text(String(localized: "Cancel"))
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.45), lineWidth: 1))
                    .environment(\.colorScheme, .dark)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("chapter.cover.reposition.cancel")

            Button {
                commitReposition()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.bold))
                    Text(String(localized: "Done"))
                        .font(.callout.weight(.semibold))
                }
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Paper.accent, in: Capsule())
                .shadow(color: Paper.shadow.opacity(0.25), radius: 4, y: 2)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("chapter.cover.reposition.done")
        }
    }

    private func beginReposition() {
        isPickingCover?.wrappedValue = false
        draftFocus = displayedFocus
        dragStartFocus = nil
        withAnimation(Motion.animation(Motion.settle, reduceMotion: reduceMotion)) {
            isRepositioning = true
        }
        onRepositioningChange?(true)
    }

    private func cancelReposition() {
        dragStartFocus = nil
        withAnimation(Motion.animation(Motion.settle, reduceMotion: reduceMotion)) {
            draftFocus = nil
            isRepositioning = false
        }
        onRepositioningChange?(false)
    }

    private func commitReposition() {
        let saved = displayedFocus
        dragStartFocus = nil
        onSaveFocus?(saved)
        withAnimation(Motion.animation(Motion.settle, reduceMotion: reduceMotion)) {
            draftFocus = nil
            isRepositioning = false
        }
        onRepositioningChange?(false)
    }

    private var repositionDrag: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let start = dragStartFocus ?? displayedFocus
                if dragStartFocus == nil { dragStartFocus = start }
                draftFocus = FocusedFill.draggedFocus(
                    from: start,
                    translation: value.translation,
                    imageSize: currentImageSize,
                    in: coverSize
                )
            }
            .onEnded { _ in
                dragStartFocus = nil
            }
    }

    /// Loads the sharp 1600×720 cover image after `TransitionFreezeGate` settles
    /// and caches saliency focus off-main without snapping an already-landed cover.
    private func loadSharpAndFocus() async {
        let isInitialLoad = !hasLoadedInitialCover
        hasLoadedInitialCover = true
        let targetID = item.id
        let sharpPixels = TextureSizeBucket.macChapterCoverPixels
        let width = sharpPixels.width
        let height = sharpPixels.height
        let cachedFocus = ChapterCoverStore.book().focus[targetID]
        if isInitialLoad, cachedFocus == nil, manualFocus == nil {
            lockedInitialFocusItemID = targetID
        } else if !isInitialLoad {
            lockedInitialFocusItemID = nil
        }

        if let cached = ThumbnailCache.shared.cachedImage(for: targetID, width: width, height: height) {
            if lockedInitialFocusItemID != targetID {
                focus = cachedFocus
            }
            let fade = isInitialLoad ? nil : Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)
            withAnimation(fade) {
                sharp = cached
                sharpItemID = targetID
            }
            if cachedFocus == nil, manualFocus == nil {
                if isInitialLoad {
                    await TransitionFreezeGate.shared.waitUntilSettled()
                    guard !Task.isCancelled, item.id == targetID else { return }
                }
                await computeAndCacheFocus(for: targetID, image: cached, applyImmediately: !isInitialLoad)
            }
            return
        }
        if !isInitialLoad, sharpItemID != targetID {
            sharp = nil
            sharpItemID = nil
            focus = cachedFocus
        }
        let start = Date.now
        if isInitialLoad {
            await TransitionFreezeGate.shared.waitUntilSettled()
            guard !Task.isCancelled else { return }
        }
        let loaded = await ThumbnailCache.shared.image(for: item, width: width, height: height)
        guard !Task.isCancelled, let loaded else { return }
        if isInitialLoad {
            let wait = Self.sharpNotBefore - Date.now.timeIntervalSince(start)
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            guard !Task.isCancelled else { return }
        }
        let latestFocus = ChapterCoverStore.book().focus[targetID]
        if lockedInitialFocusItemID != targetID {
            focus = latestFocus
        }
        withAnimation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)) {
            sharp = loaded
            sharpItemID = targetID
        }
        if latestFocus == nil, manualFocus == nil {
            await computeAndCacheFocus(for: targetID, image: loaded, applyImmediately: !isInitialLoad)
        }
    }

    private func computeAndCacheFocus(for targetID: String, image: NSImage, applyImmediately: Bool) async {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let found: CoverFocus = await VisionLane.run {
            ChapterCoverLooks.focus(of: cgImage) ?? CoverFocus(x: 0.5, y: 0.5)
        }
        guard !Task.isCancelled, item.id == targetID else { return }
        ChapterCoverStore.recordFocus(found, for: targetID)
        if applyImmediately {
            withAnimation(Motion.animation(Motion.settle, reduceMotion: reduceMotion)) {
                focus = found
            }
        }
    }

    /// The photo, a little slower than the page when scrolled, darkened at
    /// the top under the title bar's buttons and at the bottom under the name.
    /// Uses 0 pt corners and `FocusedFill` on Frame 0 so landing from the GPU
    /// `CALayer` is pixel-for-pixel identical with zero corner or crop snap.
    private var photo: some View {
        let baseImage: NSImage? = PhotoViewerImageCache.shared.image(for: item.id)
            ?? ThumbnailCache.shared.bestCachedImage(for: item.id)
        return ZStack {
            if let baseImage {
                FocusedFill(image: baseImage, focus: displayedFocus)
            } else {
                Paper.well
            }
            if let sharp, sharpItemID == item.id {
                FocusedFill(image: sharp, focus: displayedFocus)
                    .id(item.id)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .visualEffect { content, proxy in
            let top: CGFloat = proxy.frame(in: .scrollView).minY
            return content.offset(y: top < 0 ? -top * ChapterCoverMetrics.parallax : 0)
        }
        .clipped()
        .overlay {
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.28), location: 0),
                    .init(color: .clear, location: 0.26),
                    .init(color: .clear, location: 0.5),
                    .init(color: .black.opacity(0.5), location: 1),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)
        }
        .overlay {
            if isRepositioning {
                ChapterCoverGridOverlay()
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .contentShape(Rectangle())
        .highPriorityGesture(repositionDrag, including: isRepositioning ? .all : .subviews)
    }

    /// Wide enough for a full-width cover on a large window.
    static var sharpSize: CGSize { ChapterCoverMetrics.sharpSize }
}

/// Subtle rule-of-thirds framing lines shown while dragging to reposition the cover.
private struct ChapterCoverGridOverlay: View {
    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let height = proxy.size.height
            Path { path in
                for step in [1.0 / 3.0, 2.0 / 3.0] {
                    let x = width * step
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: height))
                    let y = height * step
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: width, y: y))
                }
            }
            .stroke(Color.white.opacity(0.24), lineWidth: 1)
        }
    }
}

/// Isolates `flight?.hiddenCover` observation from `ChapterCover.body` so
/// landing or starting a close flight only toggles the photo layer's opacity.
private struct ChapterCoverFlightOpacity: ViewModifier {
    let tripID: String
    @Environment(ChapterFlight.self) private var flight: ChapterFlight?

    func body(content: Content) -> some View {
        content.opacity(flight?.hiddenCover == tripID ? 0 : 1)
    }
}

/// A photo filling its frame, cropped around `focus` rather than its middle.
struct FocusedFill: View {
    let image: NSImage
    let focus: CoverFocus

    var body: some View {
        GeometryReader { (proxy: GeometryProxy) in
            let box: CGSize = proxy.size
            let drawn: CGSize = Self.drawnSize(imageSize: image.size, in: box)
            Image(nsImage: image)
                .resizable()
                .frame(width: drawn.width, height: drawn.height)
                .offset(
                    x: Self.offset(box: box.width, drawn: drawn.width, focus: CGFloat(focus.x)),
                    y: Self.offset(box: box.height, drawn: drawn.height, focus: CGFloat(focus.y))
                )
        }
        .clipped()
    }

    /// Aspect-fill size of `imageSize` inside `box`.
    static func drawnSize(imageSize: CGSize, in box: CGSize) -> CGSize {
        guard imageSize.width > 0, imageSize.height > 0, box.width > 0, box.height > 0 else {
            return box
        }
        let scale: CGFloat = max(box.width / imageSize.width, box.height / imageSize.height)
        return CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
    }

    /// True when the aspect-filled photo extends past the cover frame along
    /// either axis so dragging can reposition its crop.
    static func hasOverflow(imageSize: CGSize, in box: CGSize) -> Bool {
        let drawn = drawnSize(imageSize: imageSize, in: box)
        return (drawn.width - box.width) > 1 || (drawn.height - box.height) > 1
    }

    /// Puts the focus in the middle of the box, without showing past the photo's edge.
    static func offset(box: CGFloat, drawn: CGFloat, focus: CGFloat) -> CGFloat {
        let centred: CGFloat = box / 2 - focus * drawn
        return min(0, max(box - drawn, centred))
    }

    /// Converts a pointer drag `translation` from `start` into a clamped
    /// `CoverFocus` so the photo tracks the pointer 1:1 with zero dead zone
    /// and never exposes blank canvas past its edges.
    static func draggedFocus(
        from start: CoverFocus,
        translation: CGSize,
        imageSize: CGSize,
        in box: CGSize
    ) -> CoverFocus {
        let drawn = drawnSize(imageSize: imageSize, in: box)
        guard drawn.width > 0, drawn.height > 0 else { return start }

        let nextX: Double
        if drawn.width - box.width > 0.5 {
            let startOffset = offset(box: box.width, drawn: drawn.width, focus: CGFloat(start.x))
            let clampedOffset = min(0, max(box.width - drawn.width, startOffset + translation.width))
            nextX = Double((box.width / 2 - clampedOffset) / drawn.width)
        } else {
            nextX = start.x
        }

        let nextY: Double
        if drawn.height - box.height > 0.5 {
            let startOffset = offset(box: box.height, drawn: drawn.height, focus: CGFloat(start.y))
            let clampedOffset = min(0, max(box.height - drawn.height, startOffset + translation.height))
            nextY = Double((box.height / 2 - clampedOffset) / drawn.height)
        } else {
            nextY = start.y
        }

        return CoverFocus(x: nextX, y: nextY)
    }
}

/// On a chapter recorded together: both people's real faces (falling back to
/// monogram initials or subtle person silhouettes when faces aren't tagged yet),
/// and "Shared".
struct ChapterTogetherBadge: View {
    var ownFace: FaceObservation? = nil
    var partnerFace: FaceObservation? = nil
    var myName: String = ""
    var partnerName: String = ""

    private static let avatarSize: CGFloat = 24

    static func initial(for name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return nil }
        return String(first).uppercased()
    }

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: -8) {
                avatar(face: ownFace, name: myName, color: Paper.accent)
                avatar(face: partnerFace, name: partnerName, color: Paper.partner)
            }
            Text(String(localized: "Shared"))
                .font(.callout.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.leading, 5)
        .padding(.trailing, 12)
        .padding(.vertical, 5)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.45), lineWidth: 1))
        .fixedSize()
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("trips.chapterCover.shared")
    }

    @ViewBuilder
    private func avatar(face: FaceObservation?, name: String, color: Color) -> some View {
        Group {
            if let face {
                PersonFace(face: face, size: Self.avatarSize)
            } else {
                Circle()
                    .fill(color)
                    .frame(width: Self.avatarSize, height: Self.avatarSize)
                    .overlay {
                        if let letter = Self.initial(for: name) {
                            Text(verbatim: letter)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white)
                        } else {
                            Image(systemName: "person.fill")
                                .font(.caption2)
                                .foregroundStyle(.white)
                        }
                    }
            }
        }
        .overlay(Circle().stroke(Color.white, lineWidth: 2))
    }
}

/// Opening from the card, the cover stays where the photo lands and only
/// the page under it rises into place, just after it (motion design 5.4).
struct ChapterBodyRise: ViewModifier {
    @State private var risen: Bool

    init(entering: Bool) {
        _risen = State(initialValue: !entering)
    }

    func body(content: Content) -> some View {
        content
            .offset(y: risen ? 0 : ChapterMotion.rise)
            .opacity(risen ? 1 : 0)
            .onAppear {
                guard !risen else { return }
                withAnimation(Motion.move.delay(ChapterCoverTiming.bodyDelay)) { risen = true }
            }
    }
}
