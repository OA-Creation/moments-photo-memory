import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Where the month page and the year page are drawn while the calendar zooms
/// between them. The month's day grid shrinks onto the tones of its own card in
/// the year, and the year grows and shrinks around that card, so the outlines
/// of the two always meet. (The card's days start in its first column whatever
/// their weekday, so single days do not.)
///
/// Every rect is in the calendar's own unscaled space. Progress 0 is the month
/// at rest, 1 is the year at rest.
public struct CalendarZoomPath: Equatable, Sendable {
    /// A uniform scale about the top left corner, then a move.
    public struct Placement: Equatable, Sendable {
        public let scale: Double
        public let x: Double
        public let y: Double

        public static let rest = Placement(scale: 1, x: 0, y: 0)

        /// Where this placement draws `rect`.
        public func draws(_ rect: CGRect) -> CGRect {
            CGRect(
                x: x + Double(rect.minX) * scale, y: y + Double(rect.minY) * scale,
                width: Double(rect.width) * scale, height: Double(rect.height) * scale
            )
        }
    }

    public struct Frame: Equatable, Sendable {
        public let month: Placement
        public let year: Placement
        /// The part of the month page that shows: all of it, closing in on the card.
        public let window: CGRect
        public let windowRadius: Double
        /// The day photos turn into the card's tones in place, on the way.
        public let monthOpacity: Double
    }

    private let grid: CGRect
    private let tones: CGRect
    private let card: CGRect
    private let page: CGRect
    private let cardRadius: Double

    /// `grid` is the month's day grid, `tones` the same days on the month's
    /// `card` in the year, `visible` what the calendar shows on screen and
    /// `page` all the month page fills, under the bars too.
    /// Nil when one has no size, or the card is mostly out of sight.
    public init?(grid: CGRect, tones: CGRect, card: CGRect, visible: CGRect, page: CGRect, cardRadius: Double) {
        guard tones.width >= 1, tones.height >= 1, page.width >= 1, page.height >= 1,
              ViewerZoomPath.canFly(cell: card, photo: grid, bounds: visible) else { return nil }
        self.grid = grid
        self.tones = tones
        self.card = card
        self.page = page
        self.cardRadius = cardRadius
    }

    public func frame(at progress: Double) -> Frame {
        let from = Double(grid.width)
        let to = Double(tones.width)
        // The size changes by equal ratios, and the place follows the size, so
        // the zoom has one still point and reads as a single movement.
        let width = from * pow(to / from, progress)
        let way = abs(from - to) < 0.5 ? progress : (from - width) / (from - to)
        let x = Self.mix(Double(grid.minX), Double(tones.minX), way)
        let y = Self.mix(Double(grid.minY), Double(tones.minY), way)
        let monthScale = width / from
        let yearScale = width / to
        let month = Placement(scale: monthScale, x: x - Double(grid.minX) * monthScale, y: y - Double(grid.minY) * monthScale)
        let year = Placement(scale: yearScale, x: x - Double(tones.minX) * yearScale, y: y - Double(tones.minY) * yearScale)
        let drawnCard = year.draws(card)
        let window = CGRect(
            x: Self.mix(Double(page.minX), Double(drawnCard.minX), way),
            y: Self.mix(Double(page.minY), Double(drawnCard.minY), way),
            width: max(0, Self.mix(Double(page.width), Double(drawnCard.width), way)),
            height: max(0, Self.mix(Double(page.height), Double(drawnCard.height), way))
        )
        return Frame(
            month: month, year: year, window: window,
            windowRadius: cardRadius * yearScale * min(1, max(0, way)),
            monthOpacity: Self.monthOpacity(at: progress)
        )
    }

    private static func monthOpacity(at progress: Double) -> Double {
        let share = min(1, max(0, (progress - 0.4) / 0.5))
        return 1 - share * share * (3 - 2 * share)
    }

    private static func mix(_ from: Double, _ to: Double, _ share: Double) -> Double {
        from + (to - from) * share
    }
}

/// Which calendar pages exist, and when a zoom starts and ends. Both pages are
/// there while one zooms into the other; at rest there is only the one shown.
/// A tap during a zoom turns it around from where it is.
public struct CalendarZoomState: Equatable, Sendable {
    public private(set) var showsYear: Bool
    public private(set) var hasMonth: Bool
    public private(set) var hasYear: Bool
    /// The arriving page is in place, unseen, and has not been measured yet.
    public private(set) var isWaiting = false
    private var turn = 0

    public init(showsYear: Bool) {
        self.showsYear = showsYear
        hasMonth = !showsYear
        hasYear = showsYear
    }

    /// False when that page is already the one shown or on its way.
    /// `remeasures`: the way back is another month's, so its card comes first.
    public mutating func aim(atYear year: Bool, remeasures: Bool = false) -> Bool {
        guard year != showsYear else { return false }
        showsYear = year
        turn += 1
        if remeasures || !(hasMonth && hasYear) { isWaiting = true }
        hasMonth = true
        hasYear = true
        return true
    }

    /// Starts moving; the number goes back into `finish` once that ends.
    public mutating func start() -> Int {
        isWaiting = false
        return turn
    }

    /// Whether nothing has turned the movement `start` numbered around.
    public func isLatest(_ number: Int) -> Bool { number == turn && !isWaiting }

    /// The movement `start` numbered has ended: the page left behind goes.
    /// A movement that was turned around no longer counts.
    public mutating func finish(_ ended: Int) {
        guard isLatest(ended) else { return }
        hasMonth = !showsYear
        hasYear = showsYear
    }
}
