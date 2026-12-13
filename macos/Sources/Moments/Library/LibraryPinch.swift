import AppKit
import MomentsCore
import QuartzCore
import SwiftUI

extension View {
    /// Pinching the Library grid on a trackpad, like Photos (maple
    /// 2026-12-12, 12-13): spreading the fingers shows fewer, larger photos
    /// per row, pinching shows more. It sets the same photos per row as the
    /// toolbar's slider and − and +. The photos are as wide as the fingers
    /// ask all the time: the grid is laid out in the denser of the two steps
    /// around that width and drawn larger about the pointer, so it never
    /// shows an empty edge. When the fingers cross a step the grid is laid
    /// out in the new step at once, drawn at the same size, while what it
    /// showed until then fades out over it, as in Photos (`PinchCrossfade`);
    /// should there be no layer to fade, every photo glides to its new place
    /// instead and the ones the new layout brings in fade in. The photo under
    /// the pointer stays under it. When the fingers lift, the grid settles on
    /// the nearest step. The rules are `LibraryPinchZoom`'s.
    ///
    /// On the grid's scroll view, with SwiftUI's own `MagnifyGesture` beside
    /// the photos' clicks, drags and two-finger scrolling. Not while the
    /// large viewer is open: its pinch zooms the photo.
    func libraryPinchZoom(state: LibraryViewState, proxy: ScrollViewProxy, scrollID: @escaping (String) -> String) -> some View {
        modifier(LibraryPinch(state: state, proxy: proxy, scrollID: scrollID))
    }

    /// A photo the grid builds while a pinch glides it to another step
    /// fades in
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
    /// Fades what the grid showed into the next step.
    @State private var crossfade = PinchCrossfade()
    #if DEBUG
    @State private var frameClock = PinchFrameClock()
    /// The last pinch, for tests: cross-fades so far, its longest frame and
    /// the main thread's longest stall.
    @State private var report = "0 0.0 0.0"
    #endif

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
            // Beside the grid, outside its scale: where the cross-fade
            // finds the page to fade.
            .background { PinchCrossfadeAnchor(crossfade: crossfade) }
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
            .background(alignment: .topLeading) {
                // How many step changes cross-faded, and the longest frame
                // and the main thread's longest stall (ms) of the last pinch,
                // from the fingers down to settled.
                Text(verbatim: report)
                    .font(.system(size: 1)) // design-allow: font-size 给测试读的隐形文字
                    .foregroundStyle(.clear)
                    .allowsHitTesting(false)
                    .accessibilityValue(report)
                    .accessibilityIdentifier("debug.libraryPinchFrames")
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
        if next != current, !crossfaded(into: next, session: session) {
            glide(into: next, session: session)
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
        #if DEBUG
        frameClock.start(on: crossfade.anchor)
        #endif
    }

    /// Photos' change of step: the grid is laid out in `columns` at once,
    /// drawn at the fingers' size with the photo under the pointer still
    /// under it, while what it showed until now fades out over it. False,
    /// with nothing changed, when there is no layer to fade.
    private func crossfaded(into columns: Int, session: Session) -> Bool {
        guard crossfade.fade() else { return false }
        // The fade covers the change: no photo fades in on its own.
        state.pinchFadesInNewPhotos = false
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { lay(out: columns, session: session) }
        return true
    }

    /// The fallback, as a collection view changes its layout: one
    /// transaction in which the photos glide from their places to their
    /// places in the new step, the scroll keeps the photo under the pointer,
    /// and the drawing's correction shrinks as the photos grow, so what is on
    /// screen keeps the fingers' size throughout. Photos the new layout
    /// brings in fade in.
    private func glide(into columns: Int, session: Session) {
        state.pinchFadesInNewPhotos = true
        withAnimation(motion) { lay(out: columns, session: session) }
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
        // The grid settles on the nearest step, laid out there if it is not
        // the step it has (cross-fading, or else gliding), and is drawn back
        // at its own size.
        let glides = resting != shownColumns && !crossfaded(into: resting, session: session)
        withAnimation(motion, completionCriteria: .logicallyComplete) {
            if glides {
                state.pinchFadesInNewPhotos = true
                lay(out: resting, session: session)
            }
            laidOut = width
            drawn = width
        } completion: { [state] in
            // A pinch may have begun again meanwhile.
            guard self.session == nil else { return }
            state.pinchFadesInNewPhotos = false
            #if DEBUG
            let longest = frameClock.stop()
            report = String(format: "%d %.1f %.1f", PinchCrossfade.count, longest.frame, longest.busy)
            #endif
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

/// Photos' change of step, cross-faded by Core Animation itself
/// (`CATransition`): added to the page's layer just before the grid is laid
/// out in the new step, it keeps the frame the page showed and blends it
/// into the new one as the window server draws, so nothing is drawn again
/// for it on the main thread (a picture of the grid drawn by the app took
/// 75 to 358 ms in a VM). The old frame keeps the size it was shown at
/// while the new layout follows the fingers, and fades out in `settle`.
/// With Reduce Motion it still fades: a fade moves nothing.
@MainActor
final class PinchCrossfade {
    /// An empty view beside the grid, outside its scale
    /// (`PinchCrossfadeAnchor`).
    weak var anchor: NSView?

    #if DEBUG
    /// Step changes cross-faded since launch, for tests.
    static var count = 0
    #endif

    /// Starts the fade; the grid's next change is what it fades into. False
    /// when there is no page layer to fade.
    func fade() -> Bool {
        #if DEBUG
        // Glide instead, to compare the two frame by frame.
        if ProcessInfo.processInfo.arguments.contains("-MomentsPinchGlide") { return false }
        #endif
        guard let layer = page()?.layer else { return false }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = MotionTiming.settle
        fade.timingFunction = CAMediaTimingFunction(name: CAMediaTimingFunctionName.easeOut)
        // A step crossed while the last fade runs starts from what it
        // shows now.
        layer.add(fade, forKey: "moments.libraryPinch.step")
        #if DEBUG
        Self.count += 1
        #endif
        return true
    }

    /// The page the grid is on: the nearest hosting view holding the
    /// anchor, so the fade sits above the grid's scale and keeps the old
    /// frame at the size it was shown. Not the whole window when the page
    /// has its own: the sidebar's material is drawn by the window server
    /// and need not be faded.
    private func page() -> NSView? {
        var view = anchor?.superview
        while let current = view {
            if String(describing: type(of: current)).contains("HostingView") { return current }
            view = current.superview
        }
        return nil
    }
}

/// An empty view as big as the grid's scroll view that gives
/// `PinchCrossfade` its place in the window.
private struct PinchCrossfadeAnchor: NSViewRepresentable {
    let crossfade: PinchCrossfade

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        crossfade.anchor = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        crossfade.anchor = view
    }
}

#if DEBUG
/// While a pinch runs, from the fingers down until the grid has settled:
/// the longest frame (the gap between two display frames, which a busy
/// main thread or a slow window server makes) and the main thread's
/// longest stall, one piece of work between two steps of its run loop
/// (an event, SwiftUI's update, Core Animation's commit), not counting the
/// time it sleeps (the Mac's limit for a stall is 100 ms,
/// `docs/design/motion.md` 10).
@MainActor
final class PinchFrameClock {
    private var link: CADisplayLink?
    private var target: Target?
    private var observer: CFRunLoopObserver?
    private var last: CFTimeInterval = 0
    private var longest: CFTimeInterval = 0
    private var lastStep: CFTimeInterval = 0
    private var lastActivity: CFRunLoopActivity = .entry
    private var longestBusy: CFTimeInterval = 0

    func start(on view: NSView?) {
        guard link == nil, let view else { return }
        last = 0
        longest = 0
        lastStep = CACurrentMediaTime()
        lastActivity = .entry
        longestBusy = 0
        let target = Target(clock: self)
        let link = view.displayLink(target: target, selector: #selector(Target.tick(_:)))
        link.add(to: .main, forMode: .common)
        self.target = target
        self.link = link
        // Every step of the main run loop; last of the observers, so the
        // step before sleeping includes Core Animation's commit (which draws
        // SwiftUI's changes).
        let observer = CFRunLoopObserverCreateWithHandler(
            nil, CFRunLoopActivity.allActivities.rawValue, true, CFIndex.max
        ) { [weak self] _, activity in
            MainActor.assumeIsolated { self?.observe(activity) }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
    }

    /// Stops and gives the longest frame and the main thread's longest
    /// stall, in ms.
    func stop() -> (frame: Double, busy: Double) {
        link?.invalidate()
        link = nil
        target = nil
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        observer = nil
        return (longest * 1000, longestBusy * 1000)
    }

    private func observe(_ activity: CFRunLoopActivity) {
        let now = CACurrentMediaTime()
        // From going to sleep to waking is not work.
        if lastActivity != .beforeWaiting {
            longestBusy = max(longestBusy, now - lastStep)
        }
        lastStep = now
        lastActivity = activity
    }

    fileprivate func tick(_ link: CADisplayLink) {
        if last > 0 { longest = max(longest, link.timestamp - last) }
        last = link.timestamp
    }

    private final class Target: NSObject {
        weak var clock: PinchFrameClock?

        init(clock: PinchFrameClock) {
            self.clock = clock
        }

        @objc func tick(_ link: CADisplayLink) {
            MainActor.assumeIsolated { clock?.tick(link) }
        }
    }
}
#endif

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
