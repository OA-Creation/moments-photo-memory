import MomentsCore
import SwiftUI

/// The slideshow's prints: the shown one is drawn away to the left and the
/// next lies ready under it; going back, it returns and lands on top.
/// Under Reduce Motion the photo simply changes.
///
/// Takes the size of the shown print alone, so nothing around it moves when a
/// print that has left is taken away.
struct SlideshowPileView<Sheet: View>: View {
    let shownID: String
    let turn: SlideshowTurn
    /// How wide a print is, by photo. A slide with words has a smaller one.
    let width: (String) -> CGFloat
    let stageWidth: CGFloat
    let reduceMotion: Bool
    /// The photo, and what it keeps showing once it has left; nil for the one shown.
    let sheet: (String, SlideshowTurn?) -> Sheet

    @Environment(\.layoutDirection) private var layoutDirection
    @State private var pile: SlideshowPile

    init(
        shownID: String, turn: SlideshowTurn, stageWidth: CGFloat, reduceMotion: Bool,
        width: @escaping (String) -> CGFloat, @ViewBuilder sheet: @escaping (String, SlideshowTurn?) -> Sheet
    ) {
        self.shownID = shownID
        self.turn = turn
        self.stageWidth = stageWidth
        self.reduceMotion = reduceMotion
        self.width = width
        self.sheet = sheet
        _pile = State(initialValue: SlideshowPile(showing: shownID))
    }

    var body: some View {
        let prints = pile.prints
        SlideshowPileLayout {
            ForEach(Array(prints.enumerated()), id: \.element.id) { index, item in
                let isShown = item.place == .on
                let held: SlideshowTurn? = item.held ?? (item.id == shownID ? nil : turn)
                SlideshowPrintPlace(
                    place: item.place, start: item.start,
                    distance: (stageWidth + width(item.id)) / 2 + 60,
                    underScale: underScale(index, in: prints),
                    // Animated for a print still lying under the one that is gone, which may now be larger.
                    onLanded: { withAnimation(Motion.move) { pile.landed(item.id) } },
                    content: sheet(item.id, held).environment(\.layoutDirection, layoutDirection)
                )
                .allowsHitTesting(isShown)
                .accessibilityHidden(!isShown)
                .transition(.identity)
                .zIndex(Double(prints.count - index))
                .layoutValue(key: ShownPrintKey.self, value: isShown)
            }
        }
        // Next is a swipe to the left in every language, so prints go left.
        .environment(\.layoutDirection, .leftToRight)
        .onChange(of: shownID) { _, id in
            // Animated for what lies around the pile, when the next print is another size.
            if reduceMotion {
                pile = SlideshowPile(showing: id)
            } else {
                withAnimation(Motion.move) { pile.show(id, turn: turn) }
            }
        }
    }

    private func underScale(_ index: Int, in prints: [SlideshowPile.Print]) -> CGFloat {
        let covers: [Double] = prints[..<index].map { Double(width($0.id)) }
        return CGFloat(SlideshowPile.underScale(width: Double(width(prints[index].id)), covers: covers))
    }
}

/// One print on its way to its place, from wherever it is now.
private struct SlideshowPrintPlace<Content: View>: View {
    let place: SlideshowPile.Place
    let distance: CGFloat
    let underScale: CGFloat
    let onLanded: () -> Void
    let content: Content

    /// 0 on the pile, 1 all the way out.
    @State private var out: Double
    /// 0 on top, 1 under another print.
    @State private var under: Double
    @State private var trip = 0

    init(
        place: SlideshowPile.Place, start: SlideshowPile.Place, distance: CGFloat, underScale: CGFloat,
        onLanded: @escaping () -> Void, content: Content
    ) {
        self.place = place
        self.distance = distance
        self.underScale = underScale
        self.onLanded = onLanded
        self.content = content
        _out = State(initialValue: start == .out ? 1 : 0)
        _under = State(initialValue: start == .under ? 1 : 0)
    }

    var body: some View {
        content
            .scaleEffect(1 + (underScale - 1) * CGFloat(under))
            .rotationEffect(.degrees(-MotionTiming.slidePrintTurn * out))
            .offset(x: -distance * CGFloat(out))
            .onAppear { go() }
            .onChange(of: place) { _, _ in go() }
    }

    private func go() {
        let nextOut: Double = place == .out ? 1 : 0
        let nextUnder: Double = place == .under ? 1 : 0
        guard nextOut != out || nextUnder != under else { return }
        trip += 1
        let number = trip
        withAnimation(Motion.move, completionCriteria: .removed) {
            out = nextOut
            under = nextUnder
        } completion: {
            // Turned around since: this trip no longer counts.
            if number == trip { onLanded() }
        }
    }
}

private struct ShownPrintKey: LayoutValueKey {
    static let defaultValue = false
}

private struct SlideshowPileLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let shown = subviews.first { $0[ShownPrintKey.self] } ?? subviews.first
        return shown?.sizeThatFits(.unspecified) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            subview.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center, proposal: .unspecified)
        }
    }
}
