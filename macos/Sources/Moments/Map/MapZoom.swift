import SwiftUI

/// Clicking a small map opens the large one: a sheet of map paper grows out
/// of the small map until it fills the page (`open`), the page changes
/// under it once it has nearly landed, and the sheet lifts away to show the
/// large map. MapKit's own view is never scaled; only a plain shape moves.
@MainActor
@Observable
final class MapZoom {
    /// The page under the sheet changes once it has nearly landed.
    static let swapDelay: Duration = .milliseconds(300)

    var shot: MapZoomShot?
    @ObservationIgnored private var opening: Task<Void, Never>?

    /// Opens the large map (`show`) from the small map at `rect`, in window
    /// coordinates. With Reduce Motion, without a place to grow from, or
    /// with the sheet out of sight (`covered`, under the photo viewer), it
    /// opens at once. A second click while the sheet grows does nothing.
    func open(from rect: CGRect?, reduceMotion: Bool, covered: Bool = false, show: @escaping @MainActor () -> Void) {
        guard opening == nil else { return }
        guard !reduceMotion, !covered, let rect, rect.width >= 1, rect.height >= 1 else {
            if reduceMotion, !covered {
                withAnimation(Motion.fadeIn) { show() }
            } else {
                show()
            }
            return
        }
        let shot = MapZoomShot(from: rect)
        self.shot = shot
        opening = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.swapDelay)
            guard let self, !Task.isCancelled else { return }
            self.opening = nil
            show()
        }
    }

    /// Somewhere else was chosen while the sheet grew: the map stays shut.
    func cancel() {
        guard let opening else { return }
        opening.cancel()
        self.opening = nil
        shot = nil
    }

    /// The large map coming in: with Reduce Motion it fades in (driven by
    /// `open`'s `withAnimation`, never attached to the transition itself);
    /// otherwise it appears under the sheet.
    static func mapTransition(reduceMotion: Bool) -> AnyTransition {
        // Leaving, it goes at once, so it never shares the column with the page.
        reduceMotion
            ? .asymmetric(insertion: .opacity, removal: .identity)
            : .identity
    }
}

struct MapZoomShot: Equatable, Identifiable {
    let id = UUID()
    /// The small map, in window coordinates.
    let from: CGRect
}

/// Over the page: the sheet growing out of the small map.
struct MapZoomLayer: View {
    @Environment(MapZoom.self) private var zoom: MapZoom?
    /// Where this layer is in the window.
    @State private var frame: CGRect = .zero

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let shot = zoom?.shot, frame.width >= 1 {
                MapZoomGrowth(
                    from: shot.from.offsetBy(dx: -frame.minX, dy: -frame.minY),
                    to: CGRect(origin: .zero, size: frame.size)
                ) {
                    if zoom?.shot == shot { zoom?.shot = nil }
                }
                .id(shot.id)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { frame in
            self.frame = frame
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct MapZoomGrowth: View {
    let from: CGRect
    let to: CGRect
    let landed: () -> Void
    @State private var rect: CGRect?
    @State private var opacity: Double = 1

    var body: some View {
        let shown: CGRect = rect ?? from
        RoundedRectangle(cornerRadius: rect == nil ? PaperRadius.photo : 0, style: .continuous)
            .fill(Paper.well)
            .frame(width: shown.width, height: shown.height)
            .offset(x: shown.minX, y: shown.minY)
            .opacity(opacity)
            .onAppear {
                withAnimation(Motion.open) {
                    rect = to
                } completion: {
                    withAnimation(Motion.fadeOut) {
                        opacity = 0
                    } completion: {
                        landed()
                    }
                }
            }
    }
}

/// A button on a small map: the large map it opens grows out of it.
struct MapZoomButton<Label: View>: View {
    let action: () -> Void
    @ViewBuilder let label: () -> Label
    @Environment(MapZoom.self) private var zoom: MapZoom?
    @Environment(SelectionModel.self) private var selection: SelectionModel?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Where it is in the window.
    @State private var frame: CGRect = .zero

    var body: some View {
        Button {
            if let zoom {
                zoom.open(from: frame, reduceMotion: reduceMotion, covered: selection?.viewerRequest != nil, show: action)
            } else {
                action()
            }
        } label: {
            label()
        }
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { frame in
            self.frame = frame
        }
    }
}
