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
    /// showed until then fades out over it, as in Photos (`PinchCrossfade`;
    /// should there be no layer to fade, the new step simply replaces the
    /// old). The photo under the pointer stays under it. When the fingers
    /// lift, the grid settles on the nearest step. The rules are
    /// `LibraryPinchZoom`'s.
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
    @Environment(LibraryStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(LibraryThumbnailSize.storageKey) private var chosen = LibraryThumbnailSize.defaultColumns
    let state: LibraryViewState
    let proxy: ScrollViewProxy
    let scrollID: (String) -> String

    // The helpers below are objects made once for the page (`StateObject`
    // makes them only when the page first appears, not each time SwiftUI
    // rebuilds this modifier) and never redraw anything themselves.
    /// The scroll view's size and where it is scrolled, kept without
    /// redrawing anything while it scrolls.
    @StateObject private var geometry = ScrollReading()
    @State private var session: Session?
    /// How wide the photos are drawn (as the fingers ask) and how wide the
    /// layout has them, in points. The grid is drawn `drawn / laidOut`
    /// times its size (`PinchScale`); the layout's changes at once with the
    /// step, the fingers' animates back when they lift.
    @State private var drawn: Double = 1
    @State private var laidOut: Double = 1
    /// The width both are measured against (the step's at the start of the
    /// pinch), so each effect's own scale stays near 1.
    @State private var reference: Double = 1
    @State private var anchor: UnitPoint = .center
    /// The sparser step the grid takes once it has grown to that step's
    /// size, after the fingers lifted nearer it than the step it is laid
    /// out in.
    @State private var settling: Settling?
    /// Fades what the grid showed into the next step.
    @StateObject private var crossfade = PinchCrossfade()
    /// Low-priority pre-warm of 560×420 print thumbnails around the pointer
    /// while spreading out of the compact grid, cancelled if the pinch turns
    /// back or the page disappears.
    @State private var printPrewarmTask: Task<Void, Never>?
    /// Separates a final settling `step(to:)` frame from restoring interactive
    /// print-cell controls so both never pile into one frame.
    @State private var settleRestoreTask: Task<Void, Never>?
    #if DEBUG
    @StateObject private var frameClock = PinchFrameClock()
    /// The last pinch, for tests: cross-fades so far, its longest frame,
    /// the main thread's longest stall, the smallest the grid was drawn
    /// after the fingers lifted, and 1 if the fade had only the whole
    /// window to fade.
    @State private var report = "0 0.0 0.0 nan 0"
    #endif

    private struct Session {
        var startColumns: Int
        /// The photo under the pointer, and how far down it the pointer is.
        var photoID: String?
        var fractionInPhoto: Double
        /// The pointer in the scroll view, from the top of what it shows.
        var pointerY: Double
    }

    private struct Settling {
        let id = UUID()
        var columns: Int
        var session: Session
    }

    final class ScrollReading: ObservableObject {
        var offset: CGPoint = .zero
        var size: CGSize = .zero
        var insets = EdgeInsets()
        var phase: ScrollPhase = .idle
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
            .onScrollPhaseChange { [geometry] _, phase in
                geometry.phase = phase
            }
            // Two effects: the correction for the layout's width, which
            // changes at once with the step, and the fingers' width, which
            // animates back when they lift. Scales about one point multiply.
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
            .onDisappear {
                printPrewarmTask?.cancel()
                printPrewarmTask = nil
                settleRestoreTask?.cancel()
                settleRestoreTask = nil
                state.pinchFrozenCompactThumbnails = nil
                if state.isPinching { state.isPinching = false }
            }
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
        if current > 5 {
            if width > reference {
                prewarmPrintThumbnailsIfNeeded(around: session.photoID)
            } else if printPrewarmTask != nil {
                printPrewarmTask?.cancel()
                printPrewarmTask = nil
            }
        }
        let next = LibraryPinchZoom.layoutStep(forWidth: width, current: current, steps: steps, gridWidth: gridWidth)
        if next != current {
            step(to: next, session: session)
        }
        // The fingers' size, at once.
        drawn = width
    }

    /// Pre-decodes up to 16 print-size (560×420) thumbnails around the anchor
    /// photo at `.utility` priority while spreading out of the compact grid,
    /// so crossing 6→5 hits RAM immediately without a synchronous decode storm.
    private func prewarmPrintThumbnailsIfNeeded(around anchorID: String?) {
        guard printPrewarmTask == nil else { return }
        let ordered = state.orderedItemIDs
        guard !ordered.isEmpty else { return }
        let center = anchorID.flatMap { ordered.firstIndex(of: $0) } ?? 0
        let start = max(0, center - 8)
        let end = min(ordered.count, start + 16)
        var sources: [ThumbnailSource] = []
        sources.reserveCapacity(end - start)
        // Center outward so the photo directly under the fingers warms first.
        var offset = 0
        var seen = Set<Int>()
        while sources.count < (end - start) {
            for candidate in [center + offset, center - offset] where candidate >= start && candidate < end {
                if seen.insert(candidate).inserted, let item = store.itemsByID[ordered[candidate]] {
                    sources.append(ThumbnailSource(item: item))
                }
            }
            offset += 1
            if center - offset < start && center + offset >= end { break }
        }
        guard !sources.isEmpty else { return }
        printPrewarmTask = ThumbnailCache.shared.prewarm(sources, width: 560, height: 420)
    }

    /// Brakes an ongoing momentum or animated scroll before anchoring a pinch
    /// so the grid does not keep drifting under the fingers while zooming.
    private func brakeScrollInertiaIfNeeded() {
        guard geometry.phase == .decelerating || geometry.phase == .animating,
              let scrollView = state.marquee.anchorView?.enclosingScrollView else { return }
        let clip = scrollView.contentView
        let insets = scrollView.contentInsets
        let documentHeight = scrollView.documentView?.frame.height ?? 0
        let minY = -insets.top
        let maxY = max(minY, documentHeight - clip.bounds.height + insets.bottom)
        let clampedY = min(max(clip.bounds.origin.y, minY), maxY)
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: clampedY))
        scrollView.reflectScrolledClipView(clip)
    }

    private func begin(at location: CGPoint) {
        brakeScrollInertiaIfNeeded()
        // The fingers came down again while the grid was still growing to
        // a sparser step: it takes that step now, and the new pinch starts
        // from it at the fingers' next move, once the scroll view has
        // caught up.
        settleRestoreTask?.cancel()
        settleRestoreTask = nil
        if let settling {
            self.settling = nil
            step(to: settling.columns, session: settling.session)
            return
        }
        if !state.isPinching {
            state.pinchFrozenCompactThumbnails = shownColumns > 5
            state.isPinching = true
        }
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
    /// under it, while what it showed until now fades out over it. Never an
    /// animated layout: animating the grid's frames while the scroll view
    /// kept the photo under the pointer sent AppKit's constraint passes
    /// round and round until the app was stopped (Tart, 3 runs in 3).
    private func step(to columns: Int, session: Session) {
        crossfade.fade()
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { lay(out: columns, session: session) }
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

    /// The grid settles on the nearest step, never drawn smaller than its
    /// layout on the way (which would show an empty edge round it). The
    /// layout is the denser of the two steps about the fingers, so the
    /// nearest is that step, or the sparser one when the fingers lifted
    /// nearer it. The layout's own step: drawn back at its size. The
    /// sparser: drawn on in the layout it has, larger, until it is that
    /// step's size, and only then laid out in it, cross-faded as when the
    /// fingers cross a step. Laying it out first would draw it smaller than
    /// the window until it had grown back (0.85 to 0.96 of its size).
    private func ended() {
        guard let session else { return }
        self.session = nil
        let resting = LibraryPinchZoom.restingStep(forWidth: drawn, steps: steps, gridWidth: gridWidth) ?? shownColumns
        let width = LibraryPinchZoom.photoWidth(columns: resting, gridWidth: gridWidth)
        #if DEBUG
        PinchScaleWatch.watch()
        #endif
        let settle = Settling(columns: resting, session: session)
        if resting < shownColumns, motion != nil {
            settling = settle
        } else {
            settling = nil
            // A denser step is laid out at once, drawn no smaller than
            // before; without motion the size changes at once with it.
            if resting != shownColumns { step(to: resting, session: session) }
        }
        withAnimation(motion, completionCriteria: .logicallyComplete) {
            drawn = width
        } completion: {
            // A pinch may have begun again meanwhile; it took the step then.
            guard self.session == nil else { return }
            let steppedOnSettle: Bool
            if let settling = self.settling, settling.id == settle.id {
                self.settling = nil
                step(to: settling.columns, session: settling.session)
                steppedOnSettle = true
            } else {
                steppedOnSettle = false
            }
            printPrewarmTask?.cancel()
            printPrewarmTask = nil
            if steppedOnSettle {
                settleRestoreTask?.cancel()
                settleRestoreTask = Task {
                    try? await Task.sleep(for: .milliseconds(40))
                    guard !Task.isCancelled, self.session == nil, self.settling == nil else { return }
                    state.pinchFrozenCompactThumbnails = nil
                    if state.isPinching { state.isPinching = false }
                }
            } else if state.isPinching {
                state.pinchFrozenCompactThumbnails = nil
                state.isPinching = false
            }
            #if DEBUG
            // Measured on until the last change has been drawn and faded.
            frameClock.stop(after: MotionTiming.settle) { frame, busy in
                report = String(format: "%d %.1f %.1f %.3f %d", PinchCrossfade.count, frame, busy,
                                PinchScaleWatch.stop(), PinchCrossfade.fadedTheWholeWindow ? 1 : 0)
            }
            #endif
        }
    }
}

/// Draws the grid `width / reference` (or, `inverted`, `reference / width`)
/// times its size about `anchor`, the width animating in points.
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
        #if DEBUG
        PinchScaleWatch.drew(width, layout: inverted)
        #endif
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
final class PinchCrossfade: ObservableObject {
    /// An empty view beside the grid, outside its scale
    /// (`PinchCrossfadeAnchor`).
    weak var anchor: NSView?

    #if DEBUG
    /// Step changes cross-faded since launch, for tests.
    static var count = 0
    /// Whether the last fade found no page of its own and faded the whole
    /// window, sidebar and all, for tests.
    static var fadedTheWholeWindow = false
    #endif

    /// Starts the fade; the grid's next change is what it fades into. False
    /// when there is no page layer to fade.
    @discardableResult
    func fade() -> Bool {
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
    /// and need not be faded. Found by the hosting views' type name, which
    /// SwiftUI does not promise, so a debug build checks that the page is
    /// not the window's outermost one and logs it once when it is.
    private func page() -> NSView? {
        var view = anchor?.superview
        while let current = view {
            if String(describing: type(of: current)).contains("HostingView") {
                #if DEBUG
                checkPage(current)
                #endif
                return current
            }
            view = current.superview
        }
        return nil
    }

    #if DEBUG
    private static var loggedTheWholeWindow = false

    private func checkPage(_ page: NSView) {
        var above = page.superview
        while let current = above, !String(describing: type(of: current)).contains("HostingView") {
            above = current.superview
        }
        Self.fadedTheWholeWindow = above == nil
        if Self.fadedTheWholeWindow, !Self.loggedTheWholeWindow {
            Self.loggedTheWholeWindow = true
            MomentsLog.notice(.app, "library-pinch-fades-whole-window")
        }
    }
    #endif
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
final class PinchFrameClock: ObservableObject {
    private var link: CADisplayLink?
    private var target: Target?
    private var observer: CFRunLoopObserver?
    private var last: CFTimeInterval = 0
    private var longest: CFTimeInterval = 0
    private var lastStep: CFTimeInterval = 0
    private var lastActivity: CFRunLoopActivity = .entry
    private var longestBusy: CFTimeInterval = 0
    /// When to stop, and who to tell (`stop(after:then:)`).
    private var deadline: CFTimeInterval?
    private var finished: ((Double, Double) -> Void)?

    func start(on view: NSView?) {
        // A pinch begun while the last one settled: measured as one.
        deadline = nil
        finished = nil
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

    /// Stops `seconds` from now, at a display frame, and gives `done` the
    /// longest frame and the main thread's longest stall, in ms.
    func stop(after seconds: CFTimeInterval, then done: @escaping (_ frame: Double, _ busy: Double) -> Void) {
        guard link != nil else {
            let longest = stop()
            done(longest.frame, longest.busy)
            return
        }
        deadline = CACurrentMediaTime() + seconds
        finished = done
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
        if let deadline, link.timestamp >= deadline, let finished {
            self.deadline = nil
            self.finished = nil
            let longest = stop()
            finished(longest.frame, longest.busy)
        }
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

#if DEBUG
/// For tests: the scale the grid is drawn at, frame by frame, from the two
/// `PinchScale`s as they draw, and the smallest from the fingers lifting
/// until the grid has settled (fingers that came down again before it
/// settled count with it). Not a number when nothing was drawn meanwhile.
enum PinchScaleWatch {
    nonisolated(unsafe) private static var drawn = 1.0
    nonisolated(unsafe) private static var laidOut = 1.0
    nonisolated(unsafe) private static var smallest: Double?

    static func drew(_ width: Double, layout: Bool) {
        if layout { laidOut = width } else { drawn = width }
        if let low = smallest { smallest = min(low, drawn / max(laidOut, 1e-6)) }
    }

    /// From the fingers lifting, unless already watching.
    static func watch() {
        if smallest == nil { smallest = .infinity }
    }

    static func stop() -> Double {
        defer { smallest = nil }
        guard let low = smallest, low.isFinite else { return .nan }
        return low
    }
}
#endif
