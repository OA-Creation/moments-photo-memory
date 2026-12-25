import AppKit
import MomentsCore
import SwiftUI

/// Opening a chapter from its card (motion design 6.2): the whole card opens
/// into the page. Its paper grows to the page's edges, the print in front
/// grows into the cover and its white border goes, and the page comes along
/// with the photo (`ChapterSheetReveal`). The shelf stays still behind.
/// Closing goes back the same way, into the card's place.
///
/// The paper and the photo are copies drawn between the shelf and the page
/// (`ChapterFlightLayer`). While they fly, the page shows neither its own
/// paper nor its cover photo: both are hidden in one update and, closing,
/// the page starts to leave in the next, because a page on its way out is
/// no longer updated.
///
/// Page, paper and photo are moved by Core Animation, with the same keyframes
/// started in one transaction (`ChapterFlightLeg`). The page itself stays laid
/// out where it rests when open; only what is drawn moves (`ChapterPageLayer`).
/// SwiftUI's part is to bring the page in and to keep it until it has left.
@MainActor
@Observable
final class ChapterFlight {
    /// Wait before accepting a legacy-scroller full-width cover report (short
    /// chapter that never scrolls), giving a tall chapter's `ScrollView` time
    /// to mount its vertical scroller (`710 -> 693`) without starting a second leg.
    static let legacyScrollerSettleDelay: Duration = .milliseconds(80)

    enum Direction { case open, close }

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
        /// The paper's way between the card and the page.
        var sheet: ChapterSheetPath? = nil
        /// False when the cover is scrolled out of sight: only the paper flies.
        var showsPhoto: Bool = true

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
                && lhs.sheet == rhs.sheet
                && lhs.showsPhoto == rhs.showsPhoto
        }
    }

    /// Where the prints of a card are, as last laid out.
    struct Prints {
        let frame: CGRect
        let covers: [MediaItem]
        let lifted: Bool
        let scale: CGFloat
    }

    var shot: Shot?
    /// The card whose front print is drawn by the flight just now.
    var hiddenPrints: String?
    /// The chapter whose cover is drawn by the flight just now.
    var hiddenCover: String?
    /// Chapters whose page went back into its card, until they are opened
    /// again. SwiftUI keeps such a page a moment longer than the flight and
    /// still updates it: it must neither show its own paper, which would
    /// cover the shelf, nor take the shelf's clicks. SwiftUI gives a page
    /// that stops or starts taking clicks a new parent view, so this changes
    /// while the page stands still, except when it is turned back on its way.
    private(set) var left: Set<String> = []
    /// The chapter whose cover is under the window's title bar just now: the
    /// bar is then see-through and its buttons float on the photo. Scrolled
    /// past the cover, the bar is paper again with the chapter's name.
    var coverUnderTitleBar: String?
    /// The page area's height, title bar included; the cover takes about
    /// four tenths of it.
    var pageHeight: CGFloat = 0

    /// Laid-out places, written as views move; nothing redraws for them.
    @ObservationIgnored private var prints: [String: Prints] = [:]
    @ObservationIgnored private var cards: [String: CGRect] = [:]
    /// The way each page last took, read by `ChapterSheetReveal`. By chapter:
    /// one page can still be leaving while the next comes in.
    @ObservationIgnored private var paths: [String: ChapterSheetPath] = [:]
    /// Draws the paper and photo in flight, with its top left corner in
    /// window coordinates.
    @ObservationIgnored private weak var stage: MacHeroCompositorView?
    @ObservationIgnored private var stageOrigin: CGPoint = .zero
    /// How each page last moved. By chapter, like `paths`.
    @ObservationIgnored private var legs: [String: ChapterFlightLeg] = [:]
    @ObservationIgnored private var pages: [String: ChapterPageLayer] = [:]
    /// The chapter opening from its card whose page has not started yet.
    @ObservationIgnored private var arriving: String?
    @ObservationIgnored private var arrival: Task<Void, Never>?
    /// Back was asked for and waits for the paper and photo to be ready. When
    /// something else comes first, this closes the chapter without a flight.
    @ObservationIgnored private var closesPlainly: (() -> Void)?
    /// The flight was turned around on its way.
    @ObservationIgnored private var isTurned: Bool = false
    #if DEBUG
    /// Watches what is really on the screen, for `trace`.
    @ObservationIgnored private var watch: Task<Void, Never>?
    @ObservationIgnored private var watched: (steps: Int, gap: CGFloat) = (0, 0)
    #endif
    @ObservationIgnored private var covers: [String: (frame: CGRect, item: MediaItem)] = [:]
    /// The page area, in window coordinates.
    @ObservationIgnored var bounds: CGRect = .zero
    /// How much of the top of `bounds` the title bar covers: the title bar's
    /// bottom edge is at `bounds.minY + titleBarHeight`.
    @ObservationIgnored var titleBarHeight: CGFloat = 0
    @ObservationIgnored private var expiry: Task<Void, Never>?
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
        prints[tripID] = Prints(frame: frame, covers: covers, lifted: lifted, scale: scale)
    }

    /// Where a whole card lies on the shelf.
    func record(card frame: CGRect, of tripID: String) {
        cards[tripID] = frame
    }

    /// True when the card's prints are already laid out within the visible page area.
    func hasVisiblePrints(of tripID: String) -> Bool {
        guard let card = prints[tripID], card.frame.width >= 1, card.frame.height >= 1 else { return false }
        return bounds.isEmpty || bounds.intersects(card.frame)
    }

    /// A new cover picked on the card reorders its prints in place.
    func updateCovers(_ covers: [MediaItem], of tripID: String) {
        guard let card = prints[tripID] else { return }
        prints[tripID] = Prints(frame: card.frame, covers: covers, lifted: card.lifted, scale: card.scale)
    }

    /// The card scrolled out of the shelf's lazy list.
    func forgetPrints(of tripID: String) {
        prints[tripID] = nil
        cards[tripID] = nil
    }

    /// Hovering fans the prints out without moving their frame.
    func updateLifted(_ lifted: Bool, of tripID: String) {
        guard let card = prints[tripID] else { return }
        prints[tripID] = Prints(frame: card.frame, covers: card.covers, lifted: lifted, scale: card.scale)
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
        // On its way in or out the page is drawn smaller; only a cover at
        // its full height says where covers land and leave from.
        guard frame.height >= coverHeight - 0.05 else { return }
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
        if let shot, shot.direction == .open, shot.tripID == tripID {
            guard let to = shot.to else {
                openCoverSettleTask?.cancel()
                openCoverSettleTask = nil
                settle(shot, on: frame)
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
            settle(shot, on: frame)
        }
    }

    /// The cover lies elsewhere than the open flight aimed at.
    private func settle(_ flying: Shot, on cover: CGRect) {
        let now = current(flying.tripID)
        paths[flying.tripID]?.settle(on: cover, at: now.progress)
        var next = flying
        next.to = cover
        shot = next
        if let leg = legs[flying.tripID], leg.duration > 0 {
            play(flying.tripID, to: leg.end, step: leg.step, from: now)
        } else {
            place()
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

    /// Where the flight goes now, turned around or not.
    private var heading: Direction? {
        guard let direction = shot?.direction else { return nil }
        guard isTurned else { return direction }
        return direction == .open ? .close : .open
    }

    func isOpening(_ tripID: String) -> Bool {
        heading == .open && shot?.tripID == tripID
    }

    func isClosing(_ tripID: String) -> Bool {
        heading == .close && shot?.tripID == tripID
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

    /// The page's own top left corner: below the title bar, which only its
    /// cover reaches under.
    var pageOrigin: CGPoint { CGPoint(x: bounds.minX, y: bounds.minY + titleBarHeight) }

    /// The way between the card and the open page; nil sends the page in or
    /// out with a plain fade (no card in sight to grow from).
    func path(of tripID: String) -> ChapterSheetPath? {
        paths[tripID]
    }

    /// Forgets the last way, before opening the chapter from somewhere else.
    func forgetPath(of tripID: String) {
        paths[tripID] = nil
    }

    /// Sets the way between the card and the page, whose cover lies at `cover`.
    /// A page still in flight turns back on the way it came.
    private func aim(_ tripID: String, cover: CGRect?) {
        guard shot?.tripID != tripID || paths[tripID] == nil else { return }
        paths[tripID] = nil
        guard let card = cards[tripID], let front = frontPrint(of: tripID), let cover,
              let path = ChapterSheetPath(card: card, page: bounds, print: front.rect, cover: cover)
        else { return }
        paths[tripID] = path
    }

    /// The card's front print in window coordinates, before turning; nil
    /// when the card is not laid out or out of sight.
    private func frontPrint(of tripID: String) -> (rect: CGRect, rotation: Double, item: MediaItem)? {
        guard hasVisiblePrints(of: tripID), let card = prints[tripID],
              let front = Self.placements(count: card.covers.count, lifted: card.lifted, scale: card.scale).last,
              front.index < card.covers.count
        else { return nil }
        return (front.rect.offsetBy(dx: card.frame.minX, dy: card.frame.minY), front.rotation, card.covers[front.index])
    }

    // MARK: Opening and closing

    /// A click on a chapter's card opens it once. On a busy Mac the second
    /// click of a double-click can be handled after the flight has expired, so
    /// the page being open counts too, not only the flight.
    static func shouldOpen(_ tripID: String, openTripID: String?, flight: ChapterFlight?) -> Bool {
        openTripID != tripID && flight?.isOpening(tripID) != true
    }

    /// Starts opening the chapter from its card. Returns false when there is
    /// nothing to fly (Reduce Motion, no prints laid out, a flight already
    /// going); the caller then opens it as before.
    func beginOpen(_ tripID: String, reduceMotion: Bool) -> Bool {
        aim(tripID, cover: predictedCoverFrame)
        guard !reduceMotion, shot == nil, let sheet = path(of: tripID), let front = frontPrint(of: tripID) else { return false }
        let targetFocus = Self.resolvedFocus(for: tripID, itemID: front.item.id)
        beginFreezeWindow()
        left.remove(tripID)
        start(tripID, at: 0)
        arriving = tripID
        shot = Shot(
            tripID: tripID,
            direction: .open,
            item: front.item,
            image: Self.cachedFlightImage(for: front.item.id),
            from: front.rect,
            fromRotation: front.rotation,
            fromBorder: TripPrints.border,
            to: predictedCoverFrame,
            fromFocus: CoverFocus(x: 0.5, y: 0.5),
            toFocus: targetFocus,
            sheet: sheet
        )
        hiddenPrints = tripID
        hiddenCover = tripID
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
    /// there is nothing to fly (Reduce Motion, the cover scrolled away, the
    /// card out of sight); the caller then closes it without.
    func beginClose(_ tripID: String, reduceMotion: Bool) -> Bool {
        // Scrolled a little, the page hangs on the cover where it is now;
        // scrolled past it, on where the cover lies at the top.
        let visibleCover: (frame: CGRect, item: MediaItem)? = covers[tripID].flatMap { cover in
            cover.frame.width >= 1 && cover.frame.maxY > bounds.minY + titleBarHeight + 40 ? cover : nil
        }
        aim(tripID, cover: visibleCover?.frame ?? predictedCoverFrame)
        guard !reduceMotion, shot == nil, let cover = visibleCover, let sheet = path(of: tripID), let front = frontPrint(of: tripID)
        else { return false }
        beginFreezeWindow()
        let startFocus = Self.resolvedFocus(for: tripID, itemID: cover.item.id)
        start(tripID, at: 1)
        // The shelf stays laid out behind the page, so the landing is known.
        shot = Shot(
            tripID: tripID,
            direction: .close,
            item: cover.item,
            image: Self.cachedFlightImage(for: cover.item.id),
            from: cover.frame,
            fromRotation: 0,
            fromBorder: 0,
            to: front.rect,
            toRotation: front.rotation,
            toBorder: TripPrints.border,
            fromFocus: startFocus,
            toFocus: CoverFocus(x: 0.5, y: 0.5),
            sheet: sheet
        )
        hiddenPrints = tripID
        hiddenCover = tripID
        Self.note("close:start")
        expireLater()
        return true
    }

    /// The cover is scrolled out of sight: only the paper goes back into the
    /// card, with the page on it.
    private func beginPaperClose(_ tripID: String, reduceMotion: Bool) -> Bool {
        guard !reduceMotion, shot == nil, let item = covers[tripID]?.item,
              let sheet = path(of: tripID), let front = frontPrint(of: tripID)
        else { return false }
        beginFreezeWindow()
        start(tripID, at: 1)
        shot = Shot(
            tripID: tripID,
            direction: .close,
            item: item,
            image: nil,
            from: sheet.cover,
            fromRotation: 0,
            fromBorder: 0,
            to: front.rect,
            sheet: sheet,
            showsPhoto: false
        )
        hiddenCover = tripID
        Self.note("close:paper")
        expireLater()
        return true
    }

    /// Opens the chapter from its card; `change` brings its page in.
    func open(_ tripID: String, reduceMotion: Bool, animation: Animation?, _ change: @escaping () -> Void) {
        if isClosing(tripID) {
            // Clicked again on its way back: it opens from where it is.
            isTurned.toggle()
            Self.note("close:turned")
            expireLater()
            closesPlainly = nil
            arrival?.cancel()
            arriving = tripID
            play(tripID, to: 1, step: .open)
            withAnimation(Self.lingering(.open), change)
            return
        }
        if heading == .close { cancel() }
        guard beginOpen(tripID, reduceMotion: reduceMotion) else {
            cancel()
            forgetPath(of: tripID)
            withAnimation(animation, change)
            return
        }
        // Closed only just now, its page may still be here and be used again;
        // a new one takes its place when it arrives.
        if let page = pages[tripID]?.scrollView, page.window != nil { pageArrived(tripID, scrollView: page) }
        withAnimation(Self.lingering(.open), change)
    }

    /// Closes the chapter onto its card; `change` sends its page away, a
    /// moment later when something flies. Exactly one of `change` and `plainly`
    /// runs: `plainly` when another page or chapter is chosen in that moment,
    /// so it must only close this chapter and leave what was chosen alone.
    func close(
        _ tripID: String, reduceMotion: Bool, animation: Animation?,
        plainly: @escaping () -> Void, _ change: @escaping () -> Void
    ) {
        if isClosing(tripID) { return }
        let hasPage: Bool = pages[tripID]?.scrollView?.window != nil
        if !reduceMotion, hasPage, isOpening(tripID) {
            isTurned.toggle()
            Self.note("open:turned \(Int((current(tripID).progress * 100).rounded()))")
            expireLater()
            // It leaves now: nothing may bring it back to full size any more.
            arrival?.cancel()
            arriving = nil
            play(tripID, to: 0, step: .close)
            left.insert(tripID)
            withAnimation(Self.lingering(.close), change)
            return
        }
        if hasPage, beginClose(tripID, reduceMotion: reduceMotion) || beginPaperClose(tripID, reduceMotion: reduceMotion) {
            // The page gives its paper and photo to the flight in this
            // update and leaves in the next.
            closesPlainly = plainly
            left.insert(tripID)
            whenStageIsUp { flight in
                guard flight.isClosing(tripID), flight.closesPlainly != nil else { return }
                flight.closesPlainly = nil
                flight.play(tripID, to: 0, step: .close)
                withAnimation(Self.lingering(.close), change)
            }
            return
        }
        let wasFlying: Bool = cancel()
        forgetPath(of: tripID)
        if wasFlying {
            DispatchQueue.main.async { withAnimation(animation, change) }
        } else {
            withAnimation(animation, change)
        }
    }

    private static func lingering(_ step: MotionStep) -> Animation {
        let tempo = step.tempo(on: .mac) ?? MotionTempo(duration: MotionTiming.settle, bounce: 0)
        let leg = ChapterFlightLeg(from: 0, velocity: 0, to: 1, step: step)
        return Animation(LingeringSpring(duration: tempo.duration, bounce: tempo.bounce, lasts: leg.duration + 0.08))
    }

    // MARK: On the way

    private func start(_ tripID: String, at progress: Double) {
        isTurned = false
        // Each flight has a view of its own to draw the paper and photo.
        stage = nil
        legs[tripID] = ChapterFlightLeg(at: progress)
    }

    /// A chapter was opened, from its card or not (a link, a notification,
    /// another chapter): whatever flew elsewhere is over, and a page that was
    /// on its way out and is used again is an ordinary page.
    func opened(_ tripID: String) {
        if isOpening(tripID) { return }
        cancel()
        left.remove(tripID)
        pages[tripID]?.rest()
        legs[tripID] = nil
    }

    /// Whether the page lies on its own paper: not while its paper flies, nor
    /// once it has gone back into its card.
    func showsOwnPaper(_ tripID: String) -> Bool {
        let flies: Bool = hiddenCover == tripID && shot?.sheet != nil
        return !flies && !left.contains(tripID)
    }

    /// The scroll view that shows the chapter's page.
    func pageScrollView(of tripID: String) -> NSScrollView? {
        pages[tripID]?.scrollView
    }

    /// The page's scroll view is in the window. It is not drawn until it can
    /// start together with the paper and the photo: once it has been laid
    /// out, which is after this pass.
    func pageArrived(_ tripID: String, scrollView: NSScrollView?) {
        guard let scrollView else {
            Self.note("page:no scroll view")
            // Nothing to move: the page is simply there.
            if arriving == tripID { cancel() }
            return
        }
        // The same page, only given a new parent view: its animation goes on.
        if arriving != tripID, pages[tripID]?.scrollView === scrollView { return }
        scrollView.wantsLayer = true
        // SwiftUI may show this chapter in the page another one is leaving.
        for (other, page) in pages where page.scrollView == nil || page.scrollView === scrollView {
            page.rest()
            pages[other] = nil
            if other != tripID { legs[other] = nil }
        }
        let page = ChapterPageLayer(scrollView: scrollView)
        pages[tripID] = page
        guard arriving == tripID, let shot else { return }
        page.hold()
        let shotID: UUID = shot.id
        let since: CFTimeInterval = CACurrentMediaTime()
        whenStageIsUp { flight in
            guard flight.shot?.id == shotID, flight.arriving == tripID else { return }
            flight.arriving = nil
            Self.note("page:start \(Int(((CACurrentMediaTime() - since) * 1000).rounded()))ms")
            guard flight.isOpening(tripID) else { return }
            flight.play(tripID, to: 1, step: .open)
        }
    }

    /// Runs `start` once the view drawing the paper and photo is there, which
    /// is after the update that follows `beginOpen` or `beginClose`; without
    /// one it does not wait for longer than a moment.
    private func whenStageIsUp(_ start: @escaping @MainActor (ChapterFlight) -> Void) {
        arrival?.cancel()
        arrival = Task { @MainActor [weak self] in
            for _ in 0..<12 {
                await Task.yield()
                if self?.stage?.window != nil { break }
                try? await Task.sleep(for: .milliseconds(8))
            }
            guard let self, !Task.isCancelled else { return }
            start(self)
        }
    }

    /// Where the page is on the screen, and how fast it moves.
    private func current(_ tripID: String) -> (progress: Double, velocity: Double) {
        guard let leg = legs[tripID] else { return (1, 0) }
        guard leg.duration > 0 else { return (leg.end, 0) }
        let elapsed: Double = CACurrentMediaTime() - leg.startedAt
        guard let path = paths[tripID], let scale = pages[tripID]?.shownScale else { return leg.state(at: elapsed) }
        let nearest: Int = leg.samples.indices.min { (a: Int, b: Int) -> Bool in
            abs(path.scale(at: leg.samples[a]) - scale) < abs(path.scale(at: leg.samples[b]) - scale)
        } ?? 0
        let time: Double = Double(nearest) * ChapterFlightLeg.sampleInterval
        // Not drawn yet: the layer still answers with the page at full size.
        if time > elapsed + 0.05 { return leg.state(at: 0) }
        return leg.state(at: time)
    }

    /// Starts page, paper and photo together, from where they are.
    private func play(_ tripID: String, to end: Double, step: MotionStep, from start: (progress: Double, velocity: Double)? = nil) {
        guard let path = paths[tripID] else { return }
        let start = start ?? current(tripID)
        let leg = ChapterFlightLeg(from: start.progress, velocity: start.velocity, to: end, step: step)
        legs[tripID] = leg
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.arrived(tripID, leg: leg)
            }
        }
        if let page = pages[tripID], !page.play(leg, along: path, cornerRadius: PaperRadius.card) {
            Self.note("page:not in window")
        }
        if let shot, shot.tripID == tripID, let stage {
            stage.play(leg.samples.map { (progress: Double) -> MacHeroPose in pose(at: progress, along: path, of: shot) }, duration: leg.duration)
        }
        CATransaction.commit()
        #if DEBUG
        watchFlight(tripID, leg: leg)
        #endif
    }

    private func arrived(_ tripID: String, leg: ChapterFlightLeg) {
        guard legs[tripID]?.id == leg.id else { return }
        let page: ChapterPageLayer? = pages[tripID]
        if let page, page.scrollView?.window != nil, !page.isAnimated { Self.note("page:lost animation") }
        #if DEBUG
        if Self.forcesMotion, shot?.tripID == tripID {
            let verb: String = leg.end >= 1 ? "open" : "close"
            Self.note("\(verb):steps \(watched.steps)")
            Self.note("\(verb):gap \(String(format: "%.1f", Double(watched.gap)))")
        }
        #endif
        legs[tripID] = ChapterFlightLeg(at: leg.end)
        if leg.end >= 1 {
            page?.rest()
        } else {
            // Still there until SwiftUI takes it away; it stays out of sight.
            page?.hold()
        }
        if let shot, shot.tripID == tripID { finished(shot.id, how: "landed") }
    }

    #if DEBUG
    /// Compares, about every frame, where the page's cover and the photo in
    /// flight really are on the screen.
    private func watchFlight(_ tripID: String, leg: ChapterFlightLeg) {
        guard Self.forcesMotion else { return }
        watch?.cancel()
        watched = (0, 0)
        watch = Task { @MainActor [weak self] in
            while !Task.isCancelled, let self, self.legs[tripID]?.id == leg.id {
                if let gap = self.shownGap(tripID), let shown = self.pages[tripID]?.shownScale, shown < 0.98 {
                    self.watched = (self.watched.steps + 1, max(self.watched.gap, gap))
                }
                try? await Task.sleep(for: .milliseconds(8))
            }
        }
    }
    #endif

    /// How far the page's cover and the photo in flight are apart on the
    /// screen just now, at the edge that is furthest off.
    func shownGap(_ tripID: String) -> CGFloat? {
        // The cover as laid out, not where the path thinks it is.
        guard let shot, shot.tripID == tripID, shot.showsPhoto, let laidOut = covers[tripID]?.frame,
              let cover = pages[tripID]?.shownRect(of: laidOut),
              let photo = stage?.currentHeroWindowRectTopDown(usePresentation: true)
        else { return nil }
        // The photo grows into the cover's shape; the page hangs on its lower edge.
        return max(abs(cover.minX - photo.minX), abs(cover.maxX - photo.maxX), abs(cover.maxY - photo.maxY))
    }

    /// How large the page is drawn just now; nil at rest.
    func shownPageScale(_ tripID: String) -> CGFloat? {
        pages[tripID]?.shownScale
    }

    /// Puts a flight that is standing still where it belongs.
    func advance(_ tripID: String, to progress: Double) {
        guard shot?.tripID == tripID else { return }
        legs[tripID] = ChapterFlightLeg(at: progress)
        place()
    }

    /// The view drawing the paper and photo came up, or moved.
    func attach(_ view: MacHeroCompositorView, origin: CGPoint) {
        let isNew: Bool = stage !== view
        stage = view
        stageOrigin = origin
        if isNew, let tripID = shot?.tripID, let leg = legs[tripID], leg.duration > 0 {
            // It came up late: the paper and photo join the page.
            play(tripID, to: leg.end, step: leg.step)
        } else {
            place()
        }
    }

    /// Only while nothing plays; a leg that plays has its own way.
    private func place() {
        guard let shot, let stage, let path = paths[shot.tripID], let leg = legs[shot.tripID], leg.duration == 0 else { return }
        stage.place(pose(at: leg.end, along: path, of: shot))
    }

    private func pose(at progress: Double, along path: ChapterSheetPath, of shot: Shot) -> MacHeroPose {
        let share: CGFloat = CGFloat(min(max(progress, 0), 1))
        return MacHeroPose(
            photo: path.photo(at: progress).offsetBy(dx: -stageOrigin.x, dy: -stageOrigin.y),
            sheet: path.sheet(at: progress).offsetBy(dx: -stageOrigin.x, dy: -stageOrigin.y),
            sheetCornerRadius: PaperRadius.card * (1 - share),
            sheetOpacity: path.sheetOpacity(at: progress),
            share: shot.direction == .open ? share : 1 - share
        )
    }

    /// The flight is over: both ends show again.
    func finished(_ shotID: UUID, how: String) {
        guard shot?.id == shotID else { return }
        let verb = heading == .open ? "open" : "close"
        Self.note("\(verb):\(how)")
        if how != "landed" { pages[shot?.tripID ?? ""]?.rest() }
        clear(restorePreseededTitleBar: how != "landed")
    }

    /// Somewhere else was chosen: nothing stays hidden. Returns whether
    /// something was flying; a page then shows its own paper and cover from
    /// the next update on, so only after that may it leave.
    @discardableResult
    func cancel() -> Bool {
        guard shot != nil || hiddenPrints != nil || hiddenCover != nil || freezeToken != nil else { return false }
        clear(restorePreseededTitleBar: true)
        return true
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

    private func scheduleLegacyScrollerWidthSettle(tripID: String, shotID: UUID, reportedFrame: CGRect) {
        openCoverSettleTask?.cancel()
        openCoverSettleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.legacyScrollerSettleDelay)
            guard let self, !Task.isCancelled,
                  let current = self.shot,
                  current.id == shotID,
                  current.direction == .open,
                  current.tripID == tripID,
                  let latestCover = self.covers[tripID]?.frame,
                  Self.isClose(latestCover, reportedFrame),
                  current.to.map({ !Self.isClose($0, latestCover) }) ?? true
            else { return }
            self.openCoverSettleTask = nil
            self.settle(current, on: latestCover)
        }
    }

    private func clear(restorePreseededTitleBar: Bool) {
        expiry?.cancel()
        expiry = nil
        openCoverSettleTask?.cancel()
        openCoverSettleTask = nil
        endFreezeWindow()
        if restorePreseededTitleBar, let preseeded = titleBarPreseededFor, coverUnderTitleBar == preseeded {
            coverUnderTitleBar = nil
        }
        titleBarPreseededFor = nil
        arrival?.cancel()
        arrival = nil
        // Not started yet: nothing keeps the page out of sight any more.
        if let arriving { pages[arriving]?.rest() }
        arriving = nil
        if let shot {
            // Open again, or never on its way: the page stays or closes plainly.
            if heading == .open || self.closesPlainly != nil {
                left.remove(shot.tripID)
            } else {
                left.insert(shot.tripID)
            }
        }
        isTurned = false
        shot = nil
        hiddenPrints = nil
        hiddenCover = nil
        let closesPlainly = closesPlainly
        self.closesPlainly = nil
        closesPlainly?()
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

    /// Highest-resolution already-decoded bitmap currently in RAM for `id`
    /// in O(1), regardless of which grid size or viewer originally decoded it.
    private static func cachedFlightImage(for id: String) -> NSImage? {
        PhotoViewerImageCache.shared.image(for: id)
            ?? ThumbnailCache.shared.bestCachedImage(for: id)
    }
}

/// Between the shelf and the chapter's page: the paper and photo in flight.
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

/// Bridges a `ChapterFlight.Shot` into the unified `MacHeroCompositor`; the
/// flight itself moves the layers, in step with the page.
private struct ChapterFlightGPUView: View {
    let shot: ChapterFlight.Shot
    let origin: CGPoint
    @Environment(ChapterFlight.self) private var flight: ChapterFlight?

    private var spec: MacHeroCardSpec {
        let localFrom = shot.from.offsetBy(dx: -origin.x, dy: -origin.y)
        let localTo = shot.to?.offsetBy(dx: -origin.x, dy: -origin.y)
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
            backs: [],
            backsStepAsideOnStart: false,
            backsReturnDelay: 0,
            fadeOutOnArrival: false,
            isFadingOut: false,
            isPlaced: true,
            showsPhoto: shot.showsPhoto
        )
    }

    var body: some View {
        MacHeroCompositor(spec: spec, onView: { view in
            flight?.attach(view, origin: origin)
        })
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
    }

    private func noteFlight(to: CGRect) {
        let verb = shot.direction == .open ? "open" : "close"
        ChapterFlight.note("\(verb):flew \(Self.describe(shot.from))>\(Self.describe(to))")
    }

    private static func describe(_ rect: CGRect) -> String {
        [rect.minX, rect.minY, rect.width, rect.height].map { String(Int($0.rounded())) }.joined(separator: ",")
    }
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
        let loaded = await ThumbnailCache.shared.image(for: .forScreensOnly(ThumbnailSource(item: item)), width: width, height: height)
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
        // Only the photo itself is drawn by the flight; the shade under the
        // buttons and the name comes with the page.
        .modifier(ChapterCoverFlightOpacity(tripID: tripID))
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

/// Tells the flight which chapter is open, however it was opened. Also when
/// this page comes up with a chapter already open, as from Recent, the
/// partner's activity or Back.
struct ChapterOpenedReport: ViewModifier {
    let openTripID: String?
    let flight: ChapterFlight?

    func body(content: Content) -> some View {
        content.onChange(of: openTripID, initial: true) { (_: String?, open: String?) in
            if let open { flight?.opened(open) }
        }
    }
}

/// Brings a chapter's page in and keeps it until it has left. With a card in
/// sight Core Animation moves the page (`ChapterPageLayer`) and nothing is
/// done here; without one the page fades.
struct ChapterSheetReveal: ViewModifier, Animatable {
    let flight: ChapterFlight?
    let tripID: String
    /// 0 on the card, 1 open.
    var progress: Double

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let flies: Bool = flight?.path(of: tripID) != nil
        let shown: Double = min(max(progress, 0), 1)
        // The very first frame is never drawn, should the page's layer not
        // have been found yet.
        content
            .opacity(flies ? (progress > 0 ? 1 : 0) : shown)
            // On its way out it no longer lies over the shelf for clicks.
            .allowsHitTesting(flight?.left.contains(tripID) != true)
    }
}

/// The page's own paper. While its card's paper is in flight below the page
/// the page is see-through, so the photo shows under the cover's words.
struct ChapterPagePaper: View {
    let tripID: String
    @Environment(ChapterFlight.self) private var flight: ChapterFlight?

    var body: some View {
        Paper.canvas
            .opacity(flight?.showsOwnPaper(tripID) == false ? 0 : 1)
            .ignoresSafeArea()
    }
}

/// Tells the chapter flight where a whole card is, without redrawing
/// anything as the shelf scrolls.
struct ChapterCardPlacementReport: ViewModifier {
    let tripID: String?
    @Environment(ChapterFlight.self) private var flight: ChapterFlight?

    func body(content: Content) -> some View {
        content.onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { frame in
            if let tripID { flight?.record(card: frame, of: tripID) }
        }
    }
}
