import MomentsCore
import SwiftUI

/// Clicking a small map opens the large one: a warm-paper `CALayer` sheet grows
/// out of the small map on GPU (`MacHeroCompositor`, `MotionStep.open`), swaps
/// the large map underneath on the exact landing frame (`CATransaction`
/// completion), and fades away to reveal it. MapKit's own view is never scaled.
@MainActor
@Observable
final class MapZoom {
    var shot: MapZoomShot?
    @ObservationIgnored private var pendingShow: (@MainActor () -> Void)?
    @ObservationIgnored private var fallbackReveal: Task<Void, Never>?
    @ObservationIgnored private var freezeToken: TransitionFreezeGate.Token?

    /// Opens the large map (`show`) from the small map at `rect`, in window
    /// coordinates. With Reduce Motion, without a place to grow from, or
    /// with the sheet out of sight (`covered`, under the photo viewer), it
    /// opens at once. A second click while the sheet grows does nothing.
    func open(from rect: CGRect?, reduceMotion: Bool, covered: Bool = false, show: @escaping @MainActor () -> Void) {
        guard pendingShow == nil else { return }
        guard !reduceMotion, !covered, let rect, rect.width >= 1, rect.height >= 1 else {
            if reduceMotion, !covered {
                withAnimation(Motion.fadeIn) { show() }
            } else {
                show()
            }
            return
        }
        let next = MapZoomShot(from: rect)
        shot = next
        pendingShow = show
        beginFreezeWindow()
        // Fallback when no `MapZoomLayer` is mounted (e.g. headless unit tests
        // or a hidden window): guarantees `show()` still fires once cleanly.
        let fallbackDuration = MotionStep.open.tempo(on: .mac)?.duration ?? MotionTiming.settle
        fallbackReveal = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(fallbackDuration))
            guard let self, !Task.isCancelled else { return }
            self.reveal(next.id)
        }
    }

    /// Invoked by `MacHeroCompositor` on the exact frame the GPU spring reaches
    /// full page bounds so the large map swaps in without an arbitrary sleep.
    func reveal(_ shotID: UUID) {
        guard shot?.id == shotID else { return }
        fallbackReveal?.cancel()
        fallbackReveal = nil
        endFreezeWindow()
        let action = pendingShow
        pendingShow = nil
        action?()
    }

    /// Invoked once the post-arrival fade-out completes cleanly.
    func finished(_ shotID: UUID) {
        guard shot?.id == shotID else { return }
        reveal(shotID)
        shot = nil
    }

    /// Somewhere else was chosen while the sheet grew: the map stays shut.
    func cancel() {
        guard pendingShow != nil || fallbackReveal != nil || shot != nil || freezeToken != nil else { return }
        fallbackReveal?.cancel()
        fallbackReveal = nil
        pendingShow = nil
        shot = nil
        endFreezeWindow()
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

    private func beginFreezeWindow() {
        endFreezeWindow()
        freezeToken = TransitionFreezeGate.shared.begin(maxDuration: .milliseconds(900))
    }

    private func endFreezeWindow() {
        guard let token = freezeToken else { return }
        freezeToken = nil
        TransitionFreezeGate.shared.end(token)
    }
}

struct MapZoomShot: Equatable, Identifiable {
    let id = UUID()
    /// The small map, in window coordinates.
    let from: CGRect
}

/// Over the page: the warm-paper sheet growing out of the small map on GPU.
struct MapZoomLayer: View {
    @Environment(MapZoom.self) private var zoom: MapZoom?
    /// Where this layer is in the window.
    @State private var frame: CGRect = .zero

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let shot = zoom?.shot, frame.width >= 1, frame.height >= 1 {
                MacHeroCompositor(
                    spec: MacHeroCardSpec(
                        id: "map-\(shot.id.uuidString)",
                        image: nil,
                        solidFill: Paper.cgColor(Paper.well),
                        fromRect: shot.from.offsetBy(dx: -frame.minX, dy: -frame.minY),
                        fromRotation: 0,
                        fromBorder: 0,
                        fromCornerRadius: PaperRadius.photo,
                        fromFocus: CoverFocus(x: 0.5, y: 0.5),
                        toRect: CGRect(origin: .zero, size: frame.size),
                        toRotation: 0,
                        toBorder: 0,
                        toCornerRadius: 0,
                        toFocus: CoverFocus(x: 0.5, y: 0.5),
                        step: .open,
                        showsShadow: false,
                        shadowOpacity: 0,
                        shadowRadius: 0,
                        shadowOffset: .zero,
                        backs: [],
                        backsStepAsideOnStart: false,
                        backsReturnDelay: 0,
                        fadeOutOnArrival: true,
                        isFadingOut: false
                    ),
                    onReachedTarget: { _ in
                        zoom?.reveal(shot.id)
                    },
                    onComplete: { _, _ in
                        zoom?.finished(shot.id)
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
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

/// The detail column: the large map in front of the page, or the page, in
/// one container that stays the same view when the map swaps in, with the
/// sheet growing out of the small map (`MapZoomLayer`) over it.
///
/// A `Group` here would hand every modifier on it to each branch: the sheet
/// would belong to the page, and on the frame it lands (`reveal`) the map's
/// branch would mount a sheet of its own that grows out of the small map a
/// second time, over the map (maple 12-12: "进入地图时，会闪一下").
struct MapZoomStack<Map: View, Page: View>: View {
    let showsMap: Bool
    let reduceMotion: Bool
    @ViewBuilder let map: () -> Map
    @ViewBuilder let page: () -> Page

    var body: some View {
        ZStack {
            if showsMap {
                map()
                    .transition(MapZoom.mapTransition(reduceMotion: reduceMotion))
            } else {
                page()
            }
        }
        .overlay { MapZoomLayer() }
    }
}

/// A button on a small map: the large map it opens grows out of it.
private final class MapZoomFrameBox {
    var rect: CGRect = .zero
}

struct MapZoomButton<Label: View>: View {
    let action: () -> Void
    @ViewBuilder let label: () -> Label
    @Environment(MapZoom.self) private var zoom: MapZoom?
    @Environment(SelectionModel.self) private var selection: SelectionModel?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Where it is in the window, kept out of SwiftUI observation so ancestor
    /// entrance/scale animations never trigger redundant label/Canvas redraws.
    @State private var frameBox = MapZoomFrameBox()

    var body: some View {
        Button {
            if let zoom {
                zoom.open(from: frameBox.rect, reduceMotion: reduceMotion, covered: selection?.viewerRequest != nil, show: action)
            } else {
                action()
            }
        } label: {
            label()
        }
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { frame in
            frameBox.rect = frame
        }
    }
}
