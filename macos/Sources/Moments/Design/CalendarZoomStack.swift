import MomentsCore
import SwiftUI

/// Where the calendar's pages lie, measured in each page's own unscaled space.
/// Not observed: scrolling must not redraw the calendar.
@MainActor
final class CalendarZoomFrames {
    nonisolated static let space = "calendar.zoom.page"

    /// The month's day grid, the shown month's card and tones in the year, and
    /// the button on each page that leads to the other.
    enum Part: Hashable { case grid, card(String), tones(String), toYear, toMonth }

    fileprivate var parts: [Part: CGRect] = [:]
    /// The enlarged cards are still rushing past: too early to tap one.
    fileprivate(set) var isMoving = false
    /// What a scroll view around the calendar shows of it. Nil: the calendar scrolls inside itself.
    var visible: CGRect?
    fileprivate var bounds: CGRect = .zero

    /// Where the button that turns back will stand once this page has landed.
    /// Nil when it is scrolled out of sight.
    fileprivate func turnButton(showsYear: Bool) -> CGRect? {
        guard let rect = parts[showsYear ? .toMonth : .toYear], bounds.contains(rect) else { return nil }
        return rect
    }

    fileprivate func path(monthID: String, cardRadius: CGFloat) -> CalendarZoomPath? {
        guard let grid = parts[.grid], let card = parts[.card(monthID)], let tones = parts[.tones(monthID)] else { return nil }
        let shown = visible ?? bounds
        // From the page's top, which a month scrolls back to, and with room
        // above and below, where the page runs on under the bars.
        let page = shown.union(CGRect(x: shown.minX, y: 0, width: shown.width, height: 1)).insetBy(dx: 0, dy: -120)
        return CalendarZoomPath(
            grid: grid, tones: tones, card: card, visible: shown, page: page, cardRadius: Double(cardRadius)
        )
    }
}

extension View {
    /// Keeps this view's place in `frames` while `active`.
    func calendarZoomFrame(_ part: CalendarZoomFrames.Part, in frames: CalendarZoomFrames, active: Bool = true) -> some View {
        background {
            if active {
                Color.clear.onGeometryChange(for: CGRect.self) { (proxy: GeometryProxy) -> CGRect in
                    proxy.frame(in: .named(CalendarZoomFrames.space))
                } action: { (rect: CGRect) in
                    frames.parts[part] = rect
                }
            }
        }
    }
}

/// Zooms between the calendar's month and year pages: the month shrinks onto
/// its own card in the year, and grows back out of the card that was tapped.
/// Under Reduce Motion, or when the card is out of sight, one page fades into
/// the other in place.
struct CalendarZoomStack<Month: View, Year: View>: View {
    let showsYear: Bool
    let monthID: String
    let frames: CalendarZoomFrames
    let cardRadius: CGFloat
    let reduceMotion: Bool
    /// Called before the year is laid out, never while it is still there.
    let onYear: () -> Void
    /// Called as a month starts to grow, once its card has been measured.
    let onReturn: () -> Void
    /// Asks for the year, or for the month, from a tap during the zoom.
    let onTurn: (Bool) -> Void
    let month: () -> Month
    let year: () -> Year

    @Environment(\.layoutDirection) private var layoutDirection
    @State private var state: CalendarZoomState
    @State private var progress: Double
    @State private var path: CalendarZoomPath?
    /// The month `path` leads to.
    @State private var pathMonthID: String?

    init(
        showsYear: Bool, monthID: String, frames: CalendarZoomFrames, cardRadius: CGFloat, reduceMotion: Bool,
        onYear: @escaping () -> Void = {}, onReturn: @escaping () -> Void = {},
        onTurn: @escaping (Bool) -> Void,
        @ViewBuilder month: @escaping () -> Month, @ViewBuilder year: @escaping () -> Year
    ) {
        self.showsYear = showsYear
        self.monthID = monthID
        self.frames = frames
        self.cardRadius = cardRadius
        self.reduceMotion = reduceMotion
        self.onYear = onYear
        self.onReturn = onReturn
        self.onTurn = onTurn
        self.month = month
        self.year = year
        _state = State(initialValue: CalendarZoomState(showsYear: showsYear))
        _progress = State(initialValue: showsYear ? 1 : 0)
    }

    var body: some View {
        let zooming = state.hasMonth && state.hasYear
        ZStack(alignment: .topLeading) {
            if state.hasYear {
                year()
                    .environment(\.layoutDirection, layoutDirection)
                    .coordinateSpace(.named(CalendarZoomFrames.space))
                    .modifier(CalendarYearZoom(progress: progress, path: path))
                    .allowsHitTesting(state.showsYear)
                    .accessibilityHidden(!state.showsYear)
                    .transition(.identity)
            }
            if state.hasMonth {
                month()
                    .environment(\.layoutDirection, layoutDirection)
                    .coordinateSpace(.named(CalendarZoomFrames.space))
                    .modifier(CalendarMonthZoom(progress: progress, path: path, coversYear: zooming))
                    .allowsHitTesting(!state.showsYear)
                    .accessibilityHidden(state.showsYear)
                    .transition(.identity)
                    .zIndex(1)
            }
            // The arriving page's own buttons are drawn elsewhere, or not yet,
            // until it lands. The one that turns back takes a tap from the
            // start where it will stand.
            if zooming, path != nil, let button = frames.turnButton(showsYear: state.showsYear) {
                Color.clear
                    .frame(width: button.width, height: button.height)
                    .contentShape(Rectangle())
                    .onTapGesture { onTurn(!state.showsYear) }
                    .offset(x: button.minX, y: button.minY)
                    .accessibilityHidden(true)
                    .transition(.identity)
                    .zIndex(2)
            }
        }
        // Measured rects count from the left, so the zoom is drawn left to
        // right in every language; the pages keep their own direction.
        .environment(\.layoutDirection, .leftToRight)
        .onGeometryChange(for: CGSize.self) { (proxy: GeometryProxy) -> CGSize in
            proxy.size
        } action: { (size: CGSize) in
            frames.bounds = CGRect(origin: .zero, size: size)
        }
        .clipShape(CalendarZoomSides(clips: zooming))
        .onChange(of: showsYear) { _, year in turn(toYear: year) }
        .task(id: state.isWaiting) {
            guard state.isWaiting else { return }
            // The arriving page is measured as it is laid out, normally within
            // a frame. A card that is out of sight never is.
            // Twice the same place: the year has also scrolled to the card.
            var measured = frames.path(monthID: monthID, cardRadius: cardRadius)
            for _ in 0..<10 where !reduceMotion {
                try? await Task.sleep(for: .milliseconds(10))
                let again = frames.path(monthID: monthID, cardRadius: cardRadius)
                if again != nil, again == measured { break }
                measured = again
            }
            guard !Task.isCancelled, state.isWaiting else { return }
            path = reduceMotion ? nil : measured
            pathMonthID = monthID
            move()
        }
    }

    private func turn(toYear year: Bool) {
        if !state.hasMonth { frames.parts = frames.parts.filter { $0.key != .grid && $0.key != .toYear } }
        if !state.hasYear {
            frames.parts = frames.parts.filter { $0.key == .grid || $0.key == .toYear }
            onYear()
        }
        guard state.aim(atYear: year, remeasures: pathMonthID != monthID) else { return }
        frames.isMoving = true
        guard !state.isWaiting else { return }
        // Turned around on the way: back along the same path.
        move()
    }

    private func move() {
        let number = state.start()
        let target: Double = state.showsYear ? 1 : 0
        if !state.showsYear { onReturn() }
        var transaction = Transaction(animation: path == nil ? Motion.fadeIn : Motion.move)
        transaction.addAnimationCompletion(criteria: .logicallyComplete) {
            if state.isLatest(number) { frames.isMoving = false }
        }
        transaction.addAnimationCompletion(criteria: .removed) {
            state.finish(number)
            if !(state.hasMonth && state.hasYear) { path = nil }
        }
        withTransaction(transaction) { progress = target }
    }
}

private struct CalendarYearZoom: ViewModifier, Animatable {
    var progress: Double
    let path: CalendarZoomPath?

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        content.calendarZoomPlaced(path?.frame(at: progress).year ?? .rest)
    }
}

private struct CalendarMonthZoom: ViewModifier, Animatable {
    var progress: Double
    let path: CalendarZoomPath?
    let coversYear: Bool

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let frame = path?.frame(at: progress)
        let window = CalendarZoomWindow(rect: frame?.window, radius: frame?.windowRadius ?? 0)
        content
            .calendarZoomPlaced(frame?.month ?? .rest)
            .background { if coversYear { window.fill(Paper.canvas) } }
            .clipShape(window)
            .opacity(frame?.monthOpacity ?? min(1, max(0, 1 - progress)))
    }
}

private extension View {
    func calendarZoomPlaced(_ placement: CalendarZoomPath.Placement) -> some View {
        scaleEffect(CGFloat(placement.scale), anchor: .topLeading)
            .offset(x: CGFloat(placement.x), y: CGFloat(placement.y))
    }
}

/// The part of the month page that shows; without a rect, all of it.
private struct CalendarZoomWindow: Shape {
    let rect: CGRect?
    let radius: Double

    func path(in bounds: CGRect) -> Path {
        guard let rect else { return Path(bounds.insetBy(dx: -2000, dy: -2000)) }
        let corner = min(CGFloat(radius), min(rect.width, rect.height) / 2)
        return Path(roundedRect: rect, cornerRadius: corner, style: .continuous)
    }
}

/// Keeps the enlarged year off whatever lies beside the calendar.
private struct CalendarZoomSides: Shape {
    let clips: Bool

    func path(in bounds: CGRect) -> Path {
        Path(bounds.insetBy(dx: clips ? 0 : -2000, dy: -2000))
    }
}
