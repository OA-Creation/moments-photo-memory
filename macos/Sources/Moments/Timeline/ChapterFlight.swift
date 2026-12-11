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
        var backs: [Back] = []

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
                && lhs.backs == rhs.backs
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
        prints[tripID] = Prints(frame: frame, covers: covers, lifted: lifted, scale: scale, at: .now)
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
        #if DEBUG
        // UI tests compare the landing with the cover's own frame: the cover's
        // accessibility frame takes in the whole photo, overflow included.
        let old: CGRect? = covers[tripID]?.frame
        if old.map({ (old: CGRect) -> Bool in abs(old.width - frame.width) >= 0.5 || abs(old.height - frame.height) >= 0.5 }) ?? true {
            Self.note("cover:\(Int(frame.minY.rounded())),\(Int(frame.width.rounded())),\(Int(frame.height.rounded()))")
        }
        #endif
        covers[tripID] = (frame, item)
        let under: String? = frame.maxY > bounds.minY + titleBarHeight + 1 ? tripID : nil
        if coverUnderTitleBar != under {
            coverUnderTitleBar = under
            Self.note(under == nil ? "bar:paper" : "bar:cover")
        }
        // The cover the open flight is waiting for has been laid out, or
        // has settled somewhere else since (the page's scroller came in
        // once its days were laid out): the photo heads there instead.
        if var shot, shot.direction == .open, shot.tripID == tripID,
           shot.to.map({ (to: CGRect) -> Bool in !Self.isClose(to, frame) }) ?? true {
            shot.to = frame
            self.shot = shot
        }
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
        guard bounds.width >= 1, coverHeight >= 1 else { return nil }
        return CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: coverHeight)
    }

    // MARK: Opening and closing

    /// Starts opening the chapter from its card. Returns false when there is
    /// nothing to fly (Reduce Motion, no prints laid out, a flight already
    /// going); the caller then opens it as before. Otherwise the caller
    /// opens it in the next run loop turn, after the card's prints are hidden.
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
        shot = Shot(
            tripID: tripID,
            direction: .open,
            item: frontItem,
            image: Self.cachedFlightImage(for: frontItem.id),
            from: front.rect.offsetBy(dx: origin.x, dy: origin.y),
            fromRotation: front.rotation,
            fromBorder: TripPrints.border,
            to: predictedCoverFrame,
            backs: backs
        )
        hiddenPrints = tripID
        hiddenCover = tripID
        enteringTripID = tripID
        Self.note("open:start")
        expireLater()
        return true
    }

    /// Starts closing the open chapter onto its card. Returns false when
    /// there is nothing to fly (Reduce Motion, the cover scrolled away);
    /// the caller then closes it as before. Otherwise the caller closes it
    /// in the next run loop turn, after the cover is hidden.
    func beginClose(_ tripID: String, reduceMotion: Bool) -> Bool {
        guard !reduceMotion, shot == nil, let cover = covers[tripID],
              cover.frame.width >= 1,
              bounds.isEmpty || cover.frame.maxY > bounds.minY + titleBarHeight + 40
        else { return false }
        var next = Shot(
            tripID: tripID,
            direction: .close,
            item: cover.item,
            image: Self.cachedFlightImage(for: cover.item.id),
            from: cover.frame,
            fromRotation: 0,
            fromBorder: 0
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

    /// The flight is over: both ends show again.
    func finished(_ shotID: UUID, how: String) {
        guard shot?.id == shotID else { return }
        Self.note("\(shot?.direction == .open ? "open" : "close"):\(how)")
        clear()
    }

    /// Somewhere else was chosen: nothing stays hidden.
    func cancel() {
        guard shot != nil || hiddenPrints != nil || hiddenCover != nil else { return }
        clear()
    }

    private func clear() {
        expiry?.cancel()
        expiry = nil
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

    /// Already-decoded thumbnail for a flying print, falling back to the
    /// cached cover image if the smaller thumbnail was evicted.
    private static func cachedFlightImage(for id: String) -> NSImage? {
        ThumbnailCache.shared.cachedImage(for: id, width: TripPrints.thumbnailSize.width, height: TripPrints.thumbnailSize.height)
            ?? ThumbnailCache.shared.cachedImage(for: id, width: Int(ChapterCoverMetrics.sharpSize.width), height: Int(ChapterCoverMetrics.sharpSize.height))
    }
}

/// Over the chapters page: the prints and cover in flight.
struct ChapterFlightLayer: View {
    private struct LaidOut: Equatable {
        let frame: CGRect
        let titleBar: CGFloat
    }

    @Environment(ChapterFlight.self) private var flight: ChapterFlight?
    @State private var frame: CGRect = .zero

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let shot = flight?.shot {
                ChapterFlightShot(shot: shot, origin: frame.origin)
                    .id(shot.id)
            }
            #if DEBUG
            if ChapterFlight.forcesMotion {
                ChapterFlightTraceProbe()
            }
            #endif
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // Up to the window's top edge: the cover reaches under the title bar.
        .ignoresSafeArea()
        .onGeometryChange(for: LaidOut.self) { proxy in
            LaidOut(frame: proxy.frame(in: .global), titleBar: proxy.safeAreaInsets.top)
        } action: { laidOut in
            frame = laidOut.frame
            flight?.record(page: laidOut.frame, titleBar: laidOut.titleBar)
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

private struct ChapterFlightShot: View {
    let shot: ChapterFlight.Shot
    /// Where the layer is in the window.
    let origin: CGPoint
    @Environment(ChapterFlight.self) private var flight: ChapterFlight?
    @State private var rect: CGRect
    @State private var rotation: Double
    @State private var border: CGFloat
    @State private var opacity: Double = 1
    /// The prints underneath: 0 where they lie on the card, 1 stepped aside.
    @State private var aside: CGFloat
    @State private var backOpacity: Double
    @State private var started = Date.now

    init(shot: ChapterFlight.Shot, origin: CGPoint) {
        self.shot = shot
        self.origin = origin
        _rect = State(initialValue: shot.from)
        _rotation = State(initialValue: shot.fromRotation)
        _border = State(initialValue: shot.fromBorder)
        _aside = State(initialValue: shot.direction == .open ? 0 : 1)
        _backOpacity = State(initialValue: shot.direction == .open ? 1 : 0)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(shot.backs.indices, id: \.self) { (index: Int) in
                let back: ChapterFlight.Back = shot.backs[index]
                ChapterFlightBackPrint(back: back)
                    .rotationEffect(.degrees(back.rotation + Double(back.side) * ChapterFlight.extraTurn * Double(aside)))
                    .offset(x: back.rect.minX - origin.x + back.side * ChapterFlight.stepAside * aside,
                            y: back.rect.minY - origin.y)
                    .opacity(backOpacity)
            }
            ChapterFlightPhoto(item: shot.item, image: shot.image, border: border)
                .frame(width: rect.width, height: rect.height)
                .rotationEffect(.degrees(rotation))
                .offset(x: rect.minX - origin.x, y: rect.minY - origin.y)
                .opacity(opacity)
        }
        .onAppear {
            started = .now
            if shot.direction == .open {
                withAnimation(Motion.open) { aside = 1 }
                withAnimation(Motion.quick) { backOpacity = 0 }
                if let to = shot.to { fly(to) }
            } else if let to = shot.to {
                fly(to)
            }
        }
        .onChange(of: shot.to) { (_: CGRect?, to: CGRect?) in
            if let to { fly(to) }
        }
        .task {
            switch shot.direction {
            case .open:
                guard shot.to == nil else { return }
                // The cover reports where it is as soon as it is laid out.
                try? await Task.sleep(for: ChapterFlight.patience)
                guard !Task.isCancelled, let current = flight?.shot, current.id == shot.id, current.to == nil else { return }
                giveUp()
            case .close:
                guard shot.to == nil else { return }
                await waitForCard()
            }
        }
    }

    private func fly(_ to: CGRect) {
        let isOpening = shot.direction == .open
        ChapterFlight.note("\(isOpening ? "open" : "close"):flew \(Self.describe(shot.from))>\(Self.describe(to))")
        withAnimation(isOpening ? Motion.open : Motion.close) {
            rect = to
            rotation = shot.toRotation
            border = shot.toBorder
        } completion: {
            // A flight sent somewhere else on its way lands with its last leg.
            if isOpening, flight?.shot?.to != to { return }
            if isOpening || shot.backs.isEmpty {
                flight?.finished(shot.id, how: "landed")
            }
        }
        if !isOpening, !shot.backs.isEmpty {
            withAnimation(Motion.quick.delay(ChapterFlight.backReturnDelay)) {
                backOpacity = 1
            }
            withAnimation(Motion.move.delay(ChapterFlight.backReturnDelay)) {
                aside = 0
            } completion: {
                flight?.finished(shot.id, how: "landed")
            }
        }
    }

    /// Closing: the shelf comes back and scrolls to the card; once its
    /// prints have held still for two frames, the cover flies onto them.
    private func waitForCard() async {
        var last: CGRect?
        let deadline = Date.now.addingTimeInterval(0.5)
        while Date.now < deadline {
            try? await Task.sleep(for: .milliseconds(16))
            guard !Task.isCancelled else { return }
            if let card = flight?.settledPrints(of: shot.tripID, since: started) {
                if let last, ChapterFlight.isClose(card.frame, last) {
                    if flight?.land(card, for: shot.id) != true { giveUp() }
                    return
                }
                last = card.frame
            }
        }
        giveUp()
    }

    /// The other end never showed (the card is out of sight): fade away.
    private func giveUp() {
        withAnimation(Motion.fadeOut) {
            opacity = 0
            backOpacity = 0
        } completion: {
            flight?.finished(shot.id, how: "faded")
        }
    }

    /// "x,y,w,h", whole points.
    private static func describe(_ rect: CGRect) -> String {
        [rect.minX, rect.minY, rect.width, rect.height].map { String(Int($0.rounded())) }.joined(separator: ",")
    }
}

/// One of the two prints underneath the cover, rasterized once onto a GPU
/// texture (border and shadows included) so rotating, sliding and fading it
/// costs only a transform per frame.
private struct ChapterFlightBackPrint: View {
    let back: ChapterFlight.Back
    private static let shadowMargin: CGFloat = 14

    var body: some View {
        Group {
            if let image = back.image {
                ZStack {
                    Rectangle()
                        .fill(Paper.printPaper)
                        .shadow(color: Paper.shadow.opacity(0.10), radius: 1, y: 1)
                        .shadow(color: Paper.shadow.opacity(0.12), radius: 6, y: 3)
                    Color.clear
                        .overlay {
                            Image(nsImage: image)
                                .resizable()
                                .scaledToFill()
                        }
                        .clipped()
                        .padding(TripPrints.border)
                }
            } else {
                TripPrints.printed(back.item)
            }
        }
        .frame(width: back.rect.width, height: back.rect.height)
        .padding(Self.shadowMargin)
        .drawingGroup()
        .padding(-Self.shadowMargin)
    }
}

/// The flying photo: a print with its white border while on the card, the
/// cover without it. Draws the already-decoded thumbnail directly and keeps
/// its drop shadow on an opaque rectangular backing so resizing never
/// re-runs `ThumbnailView` or computes an alpha-silhouette shadow blur.
private struct ChapterFlightPhoto: View {
    let item: MediaItem
    let image: NSImage?
    let border: CGFloat

    var body: some View {
        let borderFraction = Double(border / TripPrints.border)
        ZStack {
            Rectangle()
                .fill(Paper.printPaper)
                .shadow(color: Paper.shadow.opacity(0.10), radius: 1, y: 1)
                .shadow(color: Paper.shadow.opacity(0.12), radius: 6, y: 3)
                .opacity(borderFraction)
            Group {
                if let image {
                    Color.clear
                        .overlay {
                            Image(nsImage: image)
                                .resizable()
                                .scaledToFill()
                        }
                        .clipped()
                } else {
                    ThumbnailView(item: item, width: TripPrints.thumbnailSize.width, height: TripPrints.thumbnailSize.height)
                        .clipShape(Rectangle())
                }
            }
            .padding(border)
        }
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
    /// "5 days · 86 photos", after the dates.
    var detail: String? = nil
    var shared: Bool = false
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

    /// The sharp image fades in no earlier than this after the page opens.
    static var sharpNotBefore: Double { MotionTiming.chapterSharpNotBefore }

    init(
        tripID: String,
        item: MediaItem,
        name: String,
        detail: String? = nil,
        shared: Bool = false,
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
        self.detail = detail
        self.shared = shared
        self.canChangeCover = canChangeCover
        self.canPickCover = canPickCover
        self.isPickingCover = isPickingCover
        self.coverPickerContent = coverPickerContent
        self.manualFocus = manualFocus
        self.onSaveFocus = onSaveFocus
        self.onRepositioningChange = onRepositioningChange
        self.dateLine = dateLine
        _titleShown = State(initialValue: !entering)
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

            HStack(alignment: .bottom, spacing: 20) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(name)
                        .font(PaperType.hero)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .shadow(color: Paper.shadow.opacity(0.45), radius: 3, y: 1)
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        dateLine()
                        if let detail {
                            Text(verbatim: "· " + detail)
                                .font(.callout.weight(.medium).monospacedDigit())
                                .foregroundStyle(Color.white.opacity(0.92))
                                .shadow(color: Paper.shadow.opacity(0.45), radius: 3, y: 1)
                                // The page's summary line, as without a cover.
                                .accessibilityIdentifier("trips.summary")
                        }
                    }
                }
                .allowsHitTesting(!isRepositioning)

                Spacer(minLength: 0)

                HStack(spacing: 8) {
                    if isRepositioning {
                        repositionActionButtons
                            .transition(.opacity)
                    } else {
                        if canChangeCover && (canPickCover || canReposition) {
                            hoverControlPill
                                .opacity(showsHoverControls ? 1 : 0)
                                .allowsHitTesting(showsHoverControls)
                                .modifier(ChapterCoverFlightOpacity(tripID: tripID))
                        }
                        if shared { ChapterTogetherBadge() }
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

    /// Loads the sharp 1600×720 cover image and ensures saliency focus is
    /// computed off-main right away when switching to a photo without cached focus.
    private func loadSharpAndFocus() async {
        let isInitialLoad = !hasLoadedInitialCover
        hasLoadedInitialCover = true
        let targetID = item.id
        let width = Int(Self.sharpSize.width), height = Int(Self.sharpSize.height)
        let cachedFocus = ChapterCoverStore.book().focus[targetID]
        if let cached = ThumbnailCache.shared.cachedImage(for: targetID, width: width, height: height) {
            focus = cachedFocus
            let fade = isInitialLoad ? nil : Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)
            withAnimation(fade) {
                sharp = cached
                sharpItemID = targetID
            }
            if cachedFocus == nil, manualFocus == nil {
                await computeAndCacheFocus(for: targetID, image: cached)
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
            // Let the open flight finish smoothly before decoding a 1600×720
            // image and fading it over the hidden cover slot.
            while flight?.hiddenCover == tripID {
                try? await Task.sleep(for: .milliseconds(40))
                guard !Task.isCancelled else { return }
            }
        }
        let loaded = await ThumbnailCache.shared.image(for: item, width: width, height: height)
        guard !Task.isCancelled, let loaded else { return }
        if isInitialLoad {
            let wait = Self.sharpNotBefore - Date.now.timeIntervalSince(start)
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            guard !Task.isCancelled else { return }
        }
        let latestFocus = ChapterCoverStore.book().focus[targetID]
        focus = latestFocus
        withAnimation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)) {
            sharp = loaded
            sharpItemID = targetID
        }
        if latestFocus == nil, manualFocus == nil {
            await computeAndCacheFocus(for: targetID, image: loaded)
        }
    }

    private func computeAndCacheFocus(for targetID: String, image: NSImage) async {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let found: CoverFocus = await VisionLane.run {
            ChapterCoverLooks.focus(of: cgImage) ?? CoverFocus(x: 0.5, y: 0.5)
        }
        guard !Task.isCancelled, item.id == targetID else { return }
        ChapterCoverStore.recordFocus(found, for: targetID)
        withAnimation(Motion.animation(Motion.settle, reduceMotion: reduceMotion)) {
            focus = found
        }
    }

    /// The photo, a little slower than the page when scrolled, darkened at
    /// the top under the title bar's buttons and at the bottom under the name.
    private var photo: some View {
        ZStack {
            ThumbnailView(item: item, width: TripPrints.thumbnailSize.width, height: TripPrints.thumbnailSize.height)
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

/// On a chapter recorded together: both people, and "Shared".
struct ChapterTogetherBadge: View {
    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: -8) {
                face(Paper.accent)
                face(Paper.partner)
            }
            Text(String(localized: "Shared"))
                .font(.callout.weight(.semibold))
                .foregroundStyle(.white)
        }
        .padding(.leading, 5)
        .padding(.trailing, 12)
        .padding(.vertical, 5)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.45), lineWidth: 1))
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("trips.chapterCover.shared")
    }

    private func face(_ color: Color) -> some View {
        Circle()
            .fill(color)
            .frame(width: 24, height: 24)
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
