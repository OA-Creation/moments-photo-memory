import MomentsCore
import SwiftUI

extension View {
    /// Pinching the Library grid on a trackpad, like Photos (maple
    /// 2026-12-12): spreading the fingers shows fewer, larger photos per
    /// row, pinching shows more. It sets the same photos per row as the
    /// toolbar's slider and − and +, step by step while the fingers move,
    /// scales the grid about the pointer between two steps and keeps the
    /// photo under the pointer where it is. When the fingers lift, the
    /// grid settles on the step it shows. The rules are `LibraryPinchZoom`'s.
    ///
    /// On the grid's scroll view, with SwiftUI's own `MagnifyGesture` beside
    /// the photos' clicks, drags and two-finger scrolling. Not while the
    /// large viewer is open: its pinch zooms the photo.
    func libraryPinchZoom(state: LibraryViewState, proxy: ScrollViewProxy, scrollID: @escaping (String) -> String) -> some View {
        modifier(LibraryPinch(state: state, proxy: proxy, scrollID: scrollID))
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
    @State private var scale: CGFloat = 1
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
            .scaleEffect(scale, anchor: anchor)
            .clipped()
            .simultaneousGesture(
                MagnifyGesture(minimumScaleDelta: 0)
                    .onChanged { value in changed(value) }
                    .onEnded { _ in ended() },
                including: selection.viewerRequest == nil ? .all : .subviews
            )
            #if DEBUG
            .background(alignment: .topLeading) {
                // Tests read the live scale here; people see the grid.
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

    private func changed(_ value: MagnifyGesture.Value) {
        guard selection.viewerRequest == nil, !state.marquee.isDragging else { return }
        if session == nil { begin(at: value.startLocation) }
        guard let session else { return }
        let wanted = LibraryPinchZoom.wantedColumns(start: session.startColumns, magnification: value.magnification)
        let current = shownColumns
        let next = LibraryPinchZoom.step(for: wanted, current: current, steps: steps)
        if next != current {
            // The grid and the slider read these; set both now so the new
            // rows and the scroll below land in the same frame.
            chosen = next
            state.gridColumns = next
            keepAnchor(columns: next, session: session)
        }
        scale = LibraryPinchZoom.liveScale(wanted: wanted, shown: next, steps: steps)
    }

    private func begin(at location: CGPoint) {
        let size = geometry.size
        let top = geometry.insets.top
        let content = CGPoint(x: location.x + geometry.offset.x, y: location.y + geometry.offset.y)
        let photo = state.marquee.photo(near: content)
        let fraction = photo.map { (content.y - $0.frame.minY) / max($0.frame.height, 1) } ?? 0.5
        session = Session(
            startColumns: shownColumns,
            photoID: photo?.id,
            fractionInPhoto: min(max(Double(fraction), 0), 1),
            pointerY: Double(location.y - top)
        )
        if size.width > 0, size.height > 0 {
            anchor = UnitPoint(x: location.x / size.width, y: location.y / size.height)
        }
    }

    /// Scrolls so the photo under the pointer stays under it at the new
    /// count of photos per row.
    private func keepAnchor(columns: Int, session: Session) {
        guard let id = session.photoID else { return }
        let viewport = Double(geometry.size.height - geometry.insets.top - geometry.insets.bottom)
        let gridWidth = Double(geometry.size.width - 2 * PaperMetrics.screenInset)
        guard viewport > 0, gridWidth > 0 else { return }
        let height = LibraryPinchZoom.thumbnailHeight(columns: columns, gridWidth: gridWidth)
        let y = LibraryPinchZoom.scrollAnchorY(
            pointerY: session.pointerY, viewportHeight: viewport,
            photoHeight: height, fractionInPhoto: session.fractionInPhoto
        )
        proxy.scrollTo(scrollID(id), anchor: UnitPoint(x: 0.5, y: y))
    }

    private func ended() {
        guard session != nil else { return }
        session = nil
        // The grid already shows the nearest step; only the scale between
        // steps settles back.
        withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
            scale = 1
        }
    }
}
