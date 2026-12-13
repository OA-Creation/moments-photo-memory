import MomentsCore
import SwiftUI

extension View {
    /// Pinching the Library grid on a trackpad, like Photos (maple
    /// 2026-12-12, 12-13): spreading the fingers shows fewer, larger photos
    /// per row, pinching shows more. It sets the same photos per row as the
    /// toolbar's slider and − and +. The photos are as wide as the fingers
    /// ask all the time: the grid is laid out in the denser of the two steps
    /// around that width and drawn larger about the pointer, so it never
    /// shows an empty edge. When the fingers cross a step the grid reflows
    /// with SwiftUI's own layout animation, every photo gliding from its old
    /// place to its new one while the drawing makes up the difference in
    /// size, so nothing jumps; photos the new layout brings in fade in. The
    /// photo under the pointer stays under it. When the fingers lift, the
    /// grid settles on the nearest step. The rules are `LibraryPinchZoom`'s.
    ///
    /// On the grid's scroll view, with SwiftUI's own `MagnifyGesture` beside
    /// the photos' clicks, drags and two-finger scrolling. Not while the
    /// large viewer is open: its pinch zooms the photo.
    func libraryPinchZoom(state: LibraryViewState, proxy: ScrollViewProxy, scrollID: @escaping (String) -> String) -> some View {
        modifier(LibraryPinch(state: state, proxy: proxy, scrollID: scrollID))
    }

    /// A photo the grid builds while a pinch reflows it fades in
    /// (`LibraryViewState.pinchFadesInNewPhotos`); at any other time it is
    /// simply there, as scrolling never animates the photos it brings in.
    func libraryPinchFadeIn(state: LibraryViewState) -> some View {
        modifier(LibraryPinchFadeIn(fades: state.pinchFadesInNewPhotos))
    }
}

private struct LibraryPinch: ViewModifier {
    @Environment(SelectionModel.self) private var selection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(LibraryThumbnailSize.storageKey) private var chosen = LibraryThumbnailSize.defaultColumns
    let state: LibraryViewState
    let proxy: ScrollViewProxy
    let scrollID: (String) -> String

    /// The scroll view's size and where it is scrolled, kept without
    /// redrawing anything while it scrolls.
    @State private var geometry = ScrollReading()
    @State private var session: Session?
    /// How wide the photos are drawn (as the fingers ask) and how wide the
    /// layout has them, in points. The grid is drawn `drawn / laidOut`
    /// times its size; both animate, each on its own (`PinchScale`).
    @State private var drawn: Double = 1
    @State private var laidOut: Double = 1
    /// The width both are measured against (the step's at the start of the
    /// pinch), so each effect's own scale stays near 1.
    @State private var reference: Double = 1
    @State private var anchor: UnitPoint = .center

    private struct Session {
        var startColumns: Int
        /// The photo under the pointer, and how far down it the pointer is.
        var photoID: String?
        var fractionInPhoto: Double
        /// The pointer in the scroll view, from the top of what it shows.
        var pointerY: Double
    }

    final class ScrollReading {
        var offset: CGPoint = .zero
        var size: CGSize = .zero
        var insets = EdgeInsets()
    }

    private struct Geometry: Equatable {
        var offset: CGPoint
        var size: CGSize
        var top: CGFloat
        var bottom: CGFloat
    }

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: Geometry.self) { scroll in
                Geometry(offset: scroll.contentOffset, size: scroll.containerSize,
                         top: scroll.contentInsets.top, bottom: scroll.contentInsets.bottom)
            } action: { [geometry] _, now in
                geometry.offset = now.offset
                geometry.size = now.size
                geometry.insets = EdgeInsets(top: now.top, leading: 0, bottom: now.bottom, trailing: 0)
            }
            // Two effects, each animating on its own: the layout's width
            // animates with the grid's reflow, the fingers' only when the
            // grid settles. Scales about one point multiply.
            .modifier(PinchScale(width: laidOut, reference: reference, inverted: true, anchor: anchor))
            .modifier(PinchScale(width: drawn, reference: reference, inverted: false, anchor: anchor))
            .clipped()
            .simultaneousGesture(
                MagnifyGesture(minimumScaleDelta: 0)
                    .onChanged { value in changed(value) }
                    .onEnded { _ in ended() },
                including: selection.viewerRequest == nil ? .all : .subviews
            )
            #if DEBUG
            .background(alignment: .topLeading) {
                // Tests read the scale here; people see the grid.
                let scale = drawn / max(laidOut, 1e-6)
                Text(verbatim: String(format: "%.3f", scale))
                    .font(.system(size: 1)) // design-allow: font-size 给测试读的隐形文字
                    .foregroundStyle(.clear)
                    .allowsHitTesting(false)
                    .accessibilityValue(String(format: "%.3f", scale))
                    .accessibilityIdentifier("debug.libraryPinchScale")
            }
            #endif
    }

    private var steps: [Int] { LibraryThumbnailSize.steps(windowWidth: state.windowWidth) }

    private var shownColumns: Int {
        LibraryThumbnailSize.shown(chosen: chosen, windowWidth: state.windowWidth).columns
    }

    /// The grid's width: the scroll view less the page's side insets.
    private var gridWidth: Double {
        Double(geometry.size.width - 2 * PaperMetrics.screenInset)
    }

    private var motion: Animation? {
        Motion.animation(Motion.move, reduceMotion: reduceMotion)
    }

    private func changed(_ value: MagnifyGesture.Value) {
        guard selection.viewerRequest == nil, !state.marquee.isDragging, gridWidth > 0 else { return }
        if session == nil { begin(at: value.startLocation) }
        guard let session else { return }
        let width = LibraryPinchZoom.fingerWidth(
            startColumns: session.startColumns, magnification: value.magnification,
            steps: steps, gridWidth: gridWidth
        )
        let current = shownColumns
        let next = LibraryPinchZoom.layoutStep(forWidth: width, current: current, steps: steps, gridWidth: gridWidth)
        if next != current {
            // One transaction, as a collection view changes its layout: the
            // photos glide from their places to their places in the new
            // step, the scroll keeps the photo under the pointer, and the
            // drawing's correction shrinks as the photos grow, so what is on
            // screen keeps the fingers' size throughout. Photos the new
            // layout brings in fade in.
            state.pinchFadesInNewPhotos = true
            withAnimation(motion) { lay(out: next, session: session) }
        }
        // The fingers' size, at once.
        drawn = width
    }

    private func begin(at location: CGPoint) {
        let size = geometry.size
        let top = geometry.insets.top
        let content = CGPoint(x: location.x + geometry.offset.x, y: location.y + geometry.offset.y)
        let photo = state.marquee.photo(near: content)
        let fraction = photo.map { (content.y - $0.frame.minY) / max($0.frame.height, 1) } ?? 0.5
        let start = shownColumns
        session = Session(
            startColumns: start,
            photoID: photo?.id,
            fractionInPhoto: min(max(Double(fraction), 0), 1),
            pointerY: Double(location.y - top)
        )
        if size.width > 0, size.height > 0 {
            anchor = UnitPoint(x: location.x / size.width, y: location.y / size.height)
        }
        // Unscaled, as before: both widths are the step's own.
        let width = LibraryPinchZoom.photoWidth(columns: start, gridWidth: gridWidth)
        reference = width
        laidOut = width
        drawn = width
    }

    /// Lays the grid out in `columns` per row and scrolls so the photo
    /// under the pointer stays under it.
    private func lay(out columns: Int, session: Session) {
        // The grid and the slider read these.
        chosen = columns
        state.gridColumns = columns
        laidOut = LibraryPinchZoom.photoWidth(columns: columns, gridWidth: gridWidth)
        keepAnchor(columns: columns, session: session)
    }

    /// Scrolls so the photo under the pointer stays under it at the new
    /// count of photos per row.
    private func keepAnchor(columns: Int, session: Session) {
        guard let id = session.photoID else { return }
        let viewport = Double(geometry.size.height - geometry.insets.top - geometry.insets.bottom)
        guard viewport > 0, gridWidth > 0 else { return }
        let height = LibraryPinchZoom.thumbnailHeight(columns: columns, gridWidth: gridWidth)
        let y = LibraryPinchZoom.scrollAnchorY(
            pointerY: session.pointerY, viewportHeight: viewport,
            photoHeight: height, fractionInPhoto: session.fractionInPhoto
        )
        proxy.scrollTo(scrollID(id), anchor: UnitPoint(x: 0.5, y: y))
    }

    private func ended() {
        guard let session else { return }
        self.session = nil
        let resting = LibraryPinchZoom.restingStep(forWidth: drawn, steps: steps, gridWidth: gridWidth) ?? shownColumns
        let width = LibraryPinchZoom.photoWidth(columns: resting, gridWidth: gridWidth)
        // The grid settles on the nearest step, gliding there if it is not
        // the step it has, and is drawn back at its own size.
        withAnimation(motion, completionCriteria: .logicallyComplete) {
            if resting != shownColumns {
                state.pinchFadesInNewPhotos = true
                lay(out: resting, session: session)
            }
            laidOut = width
            drawn = width
        } completion: { [state] in
            // A pinch may have begun again meanwhile.
            if self.session == nil { state.pinchFadesInNewPhotos = false }
        }
    }
}

/// Draws the grid `width / reference` (or, `inverted`, `reference / width`)
/// times its size about `anchor`, the width animating in points as the
/// grid's frames do: the layout's photos and the correction for them change
/// together, so the product stays the fingers' size throughout a reflow.
private struct PinchScale: GeometryEffect {
    var width: Double
    let reference: Double
    let inverted: Bool
    let anchor: UnitPoint

    var animatableData: Double {
        get { width }
        set { width = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        let ratio = max(width, 1e-6) / max(reference, 1e-6)
        let scale = CGFloat(inverted ? 1 / ratio : ratio)
        let x = anchor.x * size.width
        let y = anchor.y * size.height
        let transform = CGAffineTransform(translationX: x, y: y)
            .scaledBy(x: scale, y: scale)
            .translatedBy(x: -x, y: -y)
        return ProjectionTransform(transform)
    }
}

/// See `View.libraryPinchFadeIn(state:)`.
private struct LibraryPinchFadeIn: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown: Bool

    init(fades: Bool) {
        _shown = State(initialValue: !fades)
    }

    func body(content: Content) -> some View {
        content
            // With Reduce Motion it is simply there.
            .opacity(shown || reduceMotion ? 1 : 0)
            .onAppear {
                guard !shown else { return }
                withAnimation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)) { shown = true }
            }
    }
}
