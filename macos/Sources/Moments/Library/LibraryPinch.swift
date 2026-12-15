import AppKit
import MomentsCore
import Observation
import QuartzCore
import SwiftUI

extension View {
    /// Pinching the Library grid on a trackpad, like Photos (maple
    /// 2026-12-12, 12-13): spreading the fingers shows fewer, larger photos
    /// per row, pinching shows more. It sets the same photos per row as the
    /// toolbar's slider and − and +.
    ///
    /// While the fingers are down, a pure-CALayer texture canvas covers the
    /// scroll view (showing the visible photos plus ~1 screen above and below)
    /// and scales on the GPU about the photo under the pointer, crossfading
    /// between tiers over `MotionStep.move` (~0.30 s) without ever reflowing
    /// SwiftUI's `LazyVGrid`. On release the real grid commits once to the
    /// target column count behind the opaque canvas in small budgeted batches
    /// and locks to the anchor before the canvas withdraws.
    func libraryPinchZoom(state: LibraryViewState, proxy: ScrollViewProxy, scrollID: @escaping (String) -> String) -> some View {
        modifier(LibraryPinch(state: state, proxy: proxy, scrollID: scrollID))
    }
}

private struct LibraryPinch: ViewModifier {
    @Environment(SelectionModel.self) private var selection
    @Environment(LibraryStore.self) private var store
    @Environment(PhotoNoteService.self) private var noteService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let state: LibraryViewState
    let proxy: ScrollViewProxy
    let scrollID: (String) -> String

    @StateObject private var geometry = ScrollReading()
    @StateObject private var driver = LibraryPinchDriver()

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
            .overlay {
                LibraryPinchCanvasHost(driver: driver)
            }
            .simultaneousGesture(
                MagnifyGesture(minimumScaleDelta: 0)
                    .onChanged { value in
                        driver.changed(
                            value,
                            environment: makeEnvironment()
                        )
                    }
                    .onEnded { _ in
                        driver.ended(environment: makeEnvironment())
                    },
                including: selection.viewerRequest == nil ? .all : .subviews
            )
            .onDisappear {
                driver.teardown(state: state)
            }
            #if DEBUG
            .background(alignment: .topLeading) {
                PinchDebugOverlay(debug: driver.debug)
            }
            #endif
    }

    private func makeEnvironment() -> LibraryPinchDriver.Environment {
        LibraryPinchDriver.Environment(
            state: state,
            selection: selection,
            store: store,
            noteService: noteService,
            geometry: geometry,
            proxy: proxy,
            scrollID: scrollID,
            reduceMotion: reduceMotion,
            chosenColumns: {
                if let live = state.chosenGridColumns, live > 0 { return live }
                let stored = UserDefaults.standard.integer(forKey: LibraryThumbnailSize.storageKey)
                return stored > 0 ? stored : LibraryThumbnailSize.defaultColumns
            },
            setChosenColumns: { next in
                state.chosenGridColumns = next
                // Write directly via CFPreferences so the preference persists
                // to the same defaults domain without broadcasting
                // `NSUserDefaultsDidChangeNotification` to every `@AppStorage`
                // filter binding on `LibraryView` during a pinch frame.
                CFPreferencesSetAppValue(
                    LibraryThumbnailSize.storageKey as CFString,
                    next as CFNumber,
                    kCFPreferencesCurrentApplication
                )
            }
        )
    }
}

/// Always-mounted non-interactive AppKit host overlaid strictly on the Library
/// `ScrollView` (never the whole window), holding the hidden/shown
/// `LibraryPinchCanvasView` and anchoring `CADisplayLink` cleanly.
private struct LibraryPinchCanvasHost: NSViewRepresentable {
    let driver: LibraryPinchDriver

    func makeNSView(context: Context) -> HostView {
        let host = HostView()
        driver.attach(host: host)
        return host
    }

    func updateNSView(_ host: HostView, context: Context) {
        driver.attach(host: host)
    }

    final class HostView: NSView {
        let canvas = LibraryPinchCanvasView()

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.backgroundColor = nil
            layer?.masksToBounds = true
            canvas.autoresizingMask = [.width, .height]
            canvas.frame = bounds
            addSubview(canvas)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            canvas.frame = bounds
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let scale = window?.backingScaleFactor {
                canvas.renderer.warmUp(scale: scale)
            }
        }
    }
}

/// Drives a trackpad pinch entirely outside SwiftUI `@State`: updates the pure
/// `CALayer` canvas at 60/120 Hz during active pinch and crossfade, then commits
/// the real `LazyVGrid` once in small budgeted batches behind the opaque canvas
/// during the settle glide before revealing the settled grid.
@MainActor
private final class LibraryPinchDriver: ObservableObject {
    struct Environment {
        let state: LibraryViewState
        let selection: SelectionModel
        let store: LibraryStore
        let noteService: PhotoNoteService
        let geometry: LibraryPinch.ScrollReading
        let proxy: ScrollViewProxy
        let scrollID: (String) -> String
        let reduceMotion: Bool
        let chosenColumns: () -> Int
        let setChosenColumns: (Int) -> Void
    }

    private struct Session {
        var startColumns: Int
        var startWidth: Double
        var anchor: LibraryPinchAnchor
        var photoID: String
        var pointer: CGPoint
        var context: LibraryPinchCanvasContext
        var layoutsByColumns: [Int: LibraryPinchWindowLayout] = [:]
    }

    private struct OutgoingFade {
        var photoWidth: Double
        var startedAt: CFTimeInterval
        var duration: Double
    }

    private enum CommitPhase {
        case dehydrating(ticks: Int)
        case dehydrateOffscreen
        case recolumn
        case initialScroll
        case persistColumns
        case hydrating(ticks: Int)
        case hydrateOffscreen
        case lockScroll
        case calibrateAnchor
        case done
    }

    private struct Settle {
        var sourceColumns: Int
        var targetColumns: Int
        var targetLayout: LibraryPinchWindowLayout
        var fromDrawn: Double
        var toDrawn: Double
        var fromPointer: CGPoint
        var toPointer: CGPoint
        var startedAt: CFTimeInterval
        var duration: Double
        /// Set when lifting nearer a sparser step than the active denser sheet:
        /// stays on the denser sheet while gliding up to `toDrawn` (scale >= 1),
        /// then crossfades to `targetLayout` at scale = 1.000.
        var pendingSparserCrossfade: Bool
        var didPerformSparserCrossfade = false
        /// Set once the final resting frame (`rawT == 1`, `outgoingFade == nil`)
        /// has been committed to Core Animation so subsequent hydration ticks
        /// skip redundant `CATransaction.commit` work on the static canvas.
        var didDrawRestingFrame = false
        /// Incremental mounted-cell teardown -> empty recolumn -> mounted-placeholder
        /// hydration state machine so no frame ever tears down or mounts a burst.
        var commitPhase: CommitPhase
        var hydratePriorityIDs: [String]
        var targetPlaceholderHeights: [String: CGFloat]
        var targetDefaultPlaceholderHeight: CGFloat
    }

    private weak var hostView: LibraryPinchCanvasHost.HostView?
    private weak var hiddenDocumentView: NSView?
    private var environment: Environment?

    private var session: Session?
    private var settle: Settle?
    private var outgoingFade: OutgoingFade?

    private var activeColumns: Int = LibraryThumbnailSize.defaultColumns
    private var laidOutWidth: Double = 1
    private var drawnWidth: Double = 1

    private var displayLink: CADisplayLink?
    private var linkTarget: LinkTarget?
    private var printPrewarmTask: Task<Void, Never>?

    #if DEBUG
    let debug = PinchDebugState()
    private let frameClock = PinchFrameClock()
    #endif

    func attach(host: LibraryPinchCanvasHost.HostView) {
        hostView = host
    }

    func teardown(state: LibraryViewState) {
        stopDisplayLink()
        printPrewarmTask?.cancel()
        printPrewarmTask = nil
        state.endPinchHydration()
        state.pinchPreviewColumns = nil
        state.isCanvasPinching = false
        restoreHiddenDocumentView()
        hostView?.canvas.end()
        session = nil
        settle = nil
        outgoingFade = nil
        environment = nil
        #if DEBUG
        _ = frameClock.stop()
        _ = PinchScaleWatch.stop()
        debug.setScale(1.0, force: true)
        #endif
    }

    // MARK: Gesture entry points

    func changed(_ value: MagnifyGesture.Value, environment env: Environment) {
        self.environment = env
        guard env.selection.viewerRequest == nil,
              !env.state.marquee.isDragging,
              let hostView else { return }
        let gridWidth = Self.gridWidth(for: env.geometry)
        guard gridWidth > 0 else { return }

        if session == nil {
            guard begin(at: value.startLocation, in: hostView, environment: env, gridWidth: gridWidth) else { return }
        }
        guard var session else { return }

        let steps = LibraryThumbnailSize.steps(windowWidth: env.state.windowWidth)
        let width = LibraryPinchZoom.fingerWidth(
            startColumns: session.startColumns,
            magnification: value.magnification,
            steps: steps,
            gridWidth: gridWidth
        )
        drawnWidth = width

        if activeColumns > 5 {
            if width > session.startWidth {
                prewarmPrintThumbnailsIfNeeded(around: session.photoID, environment: env)
            } else if printPrewarmTask != nil {
                printPrewarmTask?.cancel()
                printPrewarmTask = nil
            }
        }

        #if DEBUG
        frameClock.markPhase("changed")
        #endif
        let next = LibraryPinchZoom.layoutStep(
            forWidth: width,
            current: activeColumns,
            steps: steps,
            gridWidth: gridWidth
        )
        if next != activeColumns {
            #if DEBUG
            frameClock.markPhase("crossfade-\(activeColumns)-to-\(next)")
            #endif
            crossfade(to: next, session: &session, in: hostView, environment: env, gridWidth: gridWidth)
            self.session = session
        } else {
            redrawCanvas(in: hostView, session: session, now: CACurrentMediaTime())
        }

        #if DEBUG
        let scale = drawnWidth / max(laidOutWidth, 1e-6)
        debug.setScale(scale, force: next != activeColumns)
        #endif
    }

    func ended(environment env: Environment) {
        self.environment = env
        guard let session, let hostView else { return }
        let gridWidth = Self.gridWidth(for: env.geometry)
        guard gridWidth > 0 else {
            finishSettle(in: hostView, environment: env)
            return
        }

        let steps = LibraryThumbnailSize.steps(windowWidth: env.state.windowWidth)
        let resting = LibraryPinchZoom.restingStep(forWidth: drawnWidth, steps: steps, gridWidth: gridWidth) ?? activeColumns
        let restingWidth = LibraryPinchZoom.photoWidth(columns: resting, gridWidth: gridWidth)

        #if DEBUG
        PinchScaleWatch.watch()
        PinchScaleWatch.drew(scale: drawnWidth / max(laidOutWidth, 1e-6))
        #endif

        var mutableSession = session
        let restingLayout = layout(for: resting, session: &mutableSession, in: hostView, environment: env, gridWidth: gridWidth)
        self.session = mutableSession

        let clampedY = restingLayout.clampedRestingPointerY(
            wantedY: mutableSession.pointer.y,
            viewportHeight: Double(env.geometry.size.height),
            insetTop: Double(env.geometry.insets.top),
            insetBottom: Double(env.geometry.insets.bottom)
        )
        let toPointer = CGPoint(x: mutableSession.pointer.x, y: clampedY)

        let pendingSparser = resting < activeColumns && !env.reduceMotion
        if !pendingSparser, resting != activeColumns {
            crossfade(to: resting, session: &mutableSession, in: hostView, environment: env, gridWidth: gridWidth)
            self.session = mutableSession
            #if DEBUG
            PinchScaleWatch.drew(scale: drawnWidth / max(laidOutWidth, 1e-6))
            #endif
        }

        let realColumns = env.state.gridColumns
        let needsRealCommit = resting != realColumns
        let needsGateRestore = !needsRealCommit && env.state.hasDehydratedPinchGates

        var targetPlaceholderHeights: [String: CGFloat] = [:]
        var targetDefaultPlaceholderHeight: CGFloat = 140
        var hydratePriorityIDs: [String] = []
        let initialCommitPhase: CommitPhase
        let viewportHeight = max(Double(env.geometry.size.height), 400)

        if needsRealCommit {
            // Keep the document view hidden (`doc.isHidden = true`) while the
            // mounted-cell teardown -> empty recolumn -> mounted-placeholder
            // hydration state machine runs underneath the opaque canvas, so
            // Core Animation skips rasterizing/compositing hidden sublayers on
            // every commit tick until `finishSettle()` unhides the settled grid.

            // Preserve exact cell heights of the start layout during dehydration
            // so dehydrating 1 cell/tick never shifts rows below it or pulls
            // offscreen rows into the viewport.
            let oldLayout = layout(for: realColumns, session: &mutableSession, in: hostView, environment: env, gridWidth: gridWidth)
            let oldMetrics = Self.placeholderMetrics(
                for: oldLayout,
                snapshot: mutableSession.context.snapshot,
                columns: realColumns
            )
            env.state.setPinchPlaceholderHeights(oldMetrics.heights, defaultHeight: oldMetrics.defaultHeight)

            let targetMetrics = Self.placeholderMetrics(
                for: restingLayout,
                snapshot: mutableSession.context.snapshot,
                columns: resting
            )
            targetPlaceholderHeights = targetMetrics.heights
            targetDefaultPlaceholderHeight = targetMetrics.defaultHeight
            hydratePriorityIDs = Self.viewportItemIDs(
                in: restingLayout,
                snapshot: mutableSession.context.snapshot,
                pointerY: Double(toPointer.y),
                viewportHeight: viewportHeight,
                margin: viewportHeight * 1.25
            )
            initialCommitPhase = .dehydrating(ticks: 0)
        } else if needsGateRestore {
            env.state.pinchPreviewColumns = nil
            hydratePriorityIDs = Self.viewportItemIDs(
                in: restingLayout,
                snapshot: mutableSession.context.snapshot,
                pointerY: Double(toPointer.y),
                viewportHeight: viewportHeight,
                margin: viewportHeight * 1.25
            )
            initialCommitPhase = env.state.pinchMountedPlaceholders.isEmpty ? .hydrateOffscreen : .hydrating(ticks: 0)
        } else {
            env.state.pinchPreviewColumns = nil
            initialCommitPhase = .done
        }

        let glideDuration: Double = env.reduceMotion ? 0 : LibraryPinchCrossfadeCurve.duration
        settle = Settle(
            sourceColumns: realColumns,
            targetColumns: resting,
            targetLayout: restingLayout,
            fromDrawn: drawnWidth,
            toDrawn: restingWidth,
            fromPointer: mutableSession.pointer,
            toPointer: toPointer,
            startedAt: CACurrentMediaTime(),
            duration: glideDuration,
            pendingSparserCrossfade: pendingSparser,
            commitPhase: initialCommitPhase,
            hydratePriorityIDs: hydratePriorityIDs,
            targetPlaceholderHeights: targetPlaceholderHeights,
            targetDefaultPlaceholderHeight: targetDefaultPlaceholderHeight
        )

        if env.reduceMotion, case .done = initialCommitPhase {
            drawnWidth = restingWidth
            #if DEBUG
            PinchScaleWatch.drew(scale: 1.0)
            #endif
            finishSettle(in: hostView, environment: env)
            return
        }

        ensureDisplayLink(on: hostView)
    }

    // MARK: Begin & layout building

    private func begin(
        at location: CGPoint,
        in hostView: LibraryPinchCanvasHost.HostView,
        environment env: Environment,
        gridWidth: Double
    ) -> Bool {
        brakeScrollInertiaIfNeeded(environment: env)
        guard let snapshot = env.state.pinchSnapshot, !snapshot.sections.isEmpty else { return false }

        // Interrupting an active settle glide anchors directly on what the user
        // currently sees on the canvas rather than the real grid underneath.
        // Partially dehydrated gates stay as-is until the next settle finishes,
        // avoiding any sudden burst on interrupt.
        if let activeSettle = settle, let existing = session {
            stopDisplayLink()
            settle = nil
            outgoingFade = nil

            let viewportWidth = Double(env.geometry.size.width)
            let currentScale = drawnWidth / max(laidOutWidth, 1e-6)
            let activeLayout = hostView.canvas.activeLayout ?? activeSettle.targetLayout
            let visualAnchor = activeLayout.visualAnchor(
                atViewportPoint: location,
                scale: currentScale,
                pointer: existing.pointer,
                viewportWidth: viewportWidth
            ) ?? existing.anchor
            let photoID = Self.photoID(for: visualAnchor, in: snapshot) ?? existing.photoID
            let startColumns = activeColumns
            let startWidth = LibraryPinchZoom.photoWidth(columns: startColumns, gridWidth: gridWidth)

            var resumed = Session(
                startColumns: startColumns,
                startWidth: startWidth,
                anchor: visualAnchor,
                photoID: photoID,
                pointer: location,
                context: existing.context
            )
            let resumedLayout = layout(for: startColumns, session: &resumed, in: hostView, environment: env, gridWidth: gridWidth)
            session = resumed
            laidOutWidth = resumedLayout.photoWidth
            drawnWidth = startWidth
            env.state.isCanvasPinching = true
            env.state.pinchPreviewColumns = startColumns
            hideDocumentViewIfPossible(environment: env)
            hostView.canvas.begin(layout: resumedLayout, scale: 1.0, pointer: location, context: resumed.context)
            #if DEBUG
            frameClock.start(on: hostView)
            debug.setScale(1.0, force: true)
            #endif
            return true
        }

        let startColumns = LibraryThumbnailSize.shown(
            chosen: env.chosenColumns(),
            windowWidth: env.state.windowWidth
        ).columns
        let contentPoint = CGPoint(
            x: location.x + env.geometry.offset.x,
            y: location.y + env.geometry.offset.y
        )

        let resolvedAnchor: LibraryPinchAnchor
        let anchorPhotoID: String
        let calibratedPointer: CGPoint

        if let photo = env.state.marquee.photo(near: contentPoint),
           let indices = env.state.pinchSectionLookup[photo.id] {
            let visibleRect = CGRect(
                x: photo.frame.minX - env.geometry.offset.x,
                y: photo.frame.minY - env.geometry.offset.y,
                width: photo.frame.width,
                height: photo.frame.height
            )
            let fx = min(max(Double((location.x - visibleRect.minX) / max(visibleRect.width, 1)), 0), 1)
            let fy = min(max(Double((location.y - visibleRect.minY) / max(visibleRect.height, 1)), 0), 1)
            resolvedAnchor = LibraryPinchAnchor(section: indices.section, item: indices.item, fraction: CGPoint(x: fx, y: fy))
            anchorPhotoID = photo.id
            calibratedPointer = CGPoint(
                x: visibleRect.minX + CGFloat(fx) * visibleRect.width,
                y: visibleRect.minY + CGFloat(fy) * visibleRect.height
            )
        } else if let firstSection = snapshot.sections.firstIndex(where: { !$0.itemIDs.isEmpty }) {
            resolvedAnchor = LibraryPinchAnchor(section: firstSection, item: 0, fraction: CGPoint(x: 0.5, y: 0.5))
            anchorPhotoID = snapshot.sections[firstSection].itemIDs[0]
            calibratedPointer = location
        } else {
            return false
        }

        let aiFixIDs: Set<String> = env.noteService.placeFixes.isEmpty
            ? []
            : Set(env.noteService.placeFixes.keys)
        let backingScale = hostView.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let context = LibraryPinchCanvasContext(
            snapshot: snapshot,
            placeNotesByKey: env.state.placeNotesByKey,
            commentCounts: env.state.commentCounts?.countsByMemoryID ?? [:],
            memoryDrafts: env.state.memoryDrafts,
            selectedIDs: env.selection.selectedItemIDs,
            aiPlaceFixIDs: aiFixIDs,
            floatingMemoryItemID: env.state.floatingMemoryItemID,
            floatingMemoryLayoutText: env.state.floatingMemoryLayoutText,
            peopleEntries: env.state.peopleEntries,
            topContentHeight: Double(env.state.peopleStripTopHeight),
            backingScale: backingScale,
            gridWidth: gridWidth,
            renderer: hostView.canvas.renderer
        )

        let startWidth = LibraryPinchZoom.photoWidth(columns: startColumns, gridWidth: gridWidth)
        var newSession = Session(
            startColumns: startColumns,
            startWidth: startWidth,
            anchor: resolvedAnchor,
            photoID: anchorPhotoID,
            pointer: calibratedPointer,
            context: context
        )
        let startLayout = layout(for: startColumns, session: &newSession, in: hostView, environment: env, gridWidth: gridWidth)

        session = newSession
        activeColumns = startColumns
        laidOutWidth = startLayout.photoWidth
        drawnWidth = startWidth
        outgoingFade = nil

        env.state.isCanvasPinching = true
        env.state.pinchPreviewColumns = startColumns

        #if DEBUG
        frameClock.start(on: hostView)
        frameClock.markPhase("begin-\(startColumns)")
        #endif

        hostView.canvas.begin(layout: startLayout, scale: 1.0, pointer: calibratedPointer, context: context)
        hideDocumentViewIfPossible(environment: env)

        #if DEBUG
        debug.setScale(1.0, force: true)
        #endif
        return true
    }

    private func layout(
        for columns: Int,
        session: inout Session,
        in hostView: LibraryPinchCanvasHost.HostView,
        environment env: Environment,
        gridWidth: Double
    ) -> LibraryPinchWindowLayout {
        if let cached = session.layoutsByColumns[columns] {
            return cached
        }
        let viewportHeight = max(Double(env.geometry.size.height), 400)
        // Visible region plus ~1 screen above and below (bounded tile budget so
        // memory and build time stay O(visible) regardless of library size).
        let bufferDistance = max(viewportHeight * 1.25, 800)
        let context = session.context
        let renderer = hostView.canvas.renderer
        let tileWidth = LibraryPinchZoom.photoWidth(columns: columns, gridWidth: gridWidth)
        let built = LibraryPinchWindowLayout.build(
            sections: context.sectionSpecs,
            anchor: session.anchor,
            columns: columns,
            gridWidth: gridWidth,
            horizontalInset: Double(PaperMetrics.screenInset),
            topContentHeight: context.topContentHeight,
            sectionSpacing: LibraryPinchWindowLayout.defaultSectionSpacing,
            maxUpDistance: bufferDistance,
            maxDownDistance: bufferDistance,
            maxTiles: 520,
            footerHeight: { sec, itemIdx in
                guard columns <= 5, let item = context.item(section: sec, index: itemIdx) else { return 0 }
                return renderer.measureFooterHeight(item: item, width: tileWidth, context: context)
            }
        )
        session.layoutsByColumns[columns] = built
        return built
    }

    private func crossfade(
        to nextColumns: Int,
        session: inout Session,
        in hostView: LibraryPinchCanvasHost.HostView,
        environment env: Environment,
        gridWidth: Double
    ) {
        let oldPhotoWidth = laidOutWidth
        let nextLayout = layout(for: nextColumns, session: &session, in: hostView, environment: env, gridWidth: gridWidth)
        let nextScale = drawnWidth / max(nextLayout.photoWidth, 1e-6)
        let oldScale = drawnWidth / max(oldPhotoWidth, 1e-6)

        hostView.canvas.crossfade(
            to: nextLayout,
            activeScale: nextScale,
            outgoingScale: oldScale,
            pointer: session.pointer,
            context: session.context
        )

        activeColumns = nextColumns
        laidOutWidth = nextLayout.photoWidth
        outgoingFade = OutgoingFade(
            photoWidth: oldPhotoWidth,
            startedAt: CACurrentMediaTime(),
            duration: LibraryPinchCrossfadeCurve.duration
        )
        env.state.pinchPreviewColumns = nextColumns
        #if DEBUG
        PinchCrossfade.count += 1
        #endif
        ensureDisplayLink(on: hostView)
    }

    private func redrawCanvas(in hostView: LibraryPinchCanvasHost.HostView, session: Session, now: CFTimeInterval) {
        let activeScale = drawnWidth / max(laidOutWidth, 1e-6)
        var outScale: Double? = nil
        var outOpacity: Float = 0
        if let fade = outgoingFade {
            let elapsed = now - fade.startedAt
            if LibraryPinchCrossfadeCurve.isDone(elapsed: elapsed, duration: fade.duration) {
                outgoingFade = nil
            } else {
                outScale = drawnWidth / max(fade.photoWidth, 1e-6)
                outOpacity = Float(LibraryPinchCrossfadeCurve.outgoingOpacity(elapsed: elapsed, duration: fade.duration))
            }
        }
        hostView.canvas.update(
            activeScale: activeScale,
            outgoingScale: outScale,
            pointer: session.pointer,
            outgoingOpacity: outOpacity,
            context: session.context
        )
    }

    // MARK: Display link tick (crossfade + settle glide + budgeted hydration)

    private func ensureDisplayLink(on view: NSView) {
        guard displayLink == nil else { return }
        let target = LinkTarget(driver: self)
        let link = view.displayLink(target: target, selector: #selector(LinkTarget.tick(_:)))
        link.add(to: .main, forMode: .common)
        linkTarget = target
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        linkTarget = nil
    }

    fileprivate func tick(_ link: CADisplayLink) {
        guard let hostView, let env = environment else {
            stopDisplayLink()
            return
        }
        let now = CACurrentMediaTime()

        // Active pinch (fingers still down): only advancing outgoing crossfade opacity.
        if settle == nil {
            guard let session else {
                stopDisplayLink()
                return
            }
            redrawCanvas(in: hostView, session: session, now: now)
            if outgoingFade == nil {
                stopDisplayLink()
            }
            return
        }

        // Settling after finger lift: advance budgeted hydration + glide + crossfade.
        guard var currentSettle = settle, var currentSession = session else {
            finishSettle(in: hostView, environment: env)
            return
        }

        // 1. Compute glide progress first so the single tick that fires a
        //    pending sparser crossfade never ALSO runs a SwiftUI commit step
        //    in the same vSync frame.
        let elapsed = max(0, now - currentSettle.startedAt)
        let rawT = currentSettle.duration > 0 ? min(elapsed / currentSettle.duration, 1) : 1
        let glideDone = rawT >= 1 - 1e-6
        let runSparserCrossfadeThisTick = glideDone
            && currentSettle.pendingSparserCrossfade
            && !currentSettle.didPerformSparserCrossfade

        // 2. Advance ONE lightweight commit step behind the opaque canvas
        //    (skipped on the single tick that triggers the sparser crossfade).
        if !runSparserCrossfadeThisTick {
        switch currentSettle.commitPhase {
        case .dehydrating(let ticks):
            // Tear down 1 mounted cell per display tick from `marquee.liveItemIDs`
            // so even dense 8–12 column viewports stay inside a single vSync.
            let flipped = ticks < LibraryViewState.pinchGateCount
                ? env.state.dehydrateNextMountedCells(maxCells: 1)
                : 0
            if flipped > 0 {
                #if DEBUG
                frameClock.markPhase("dehydrate-\(ticks)")
                #endif
                currentSettle.commitPhase = .dehydrating(ticks: ticks + 1)
            } else {
                currentSettle.commitPhase = .dehydrateOffscreen
            }
        case .dehydrateOffscreen:
            #if DEBUG
            frameClock.markPhase("dehydrate-rest-\(currentSettle.sourceColumns)")
            #endif
            env.state.setAllPinchGates(hydrated: false)
            currentSettle.commitPhase = .recolumn
        case .recolumn:
            #if DEBUG
            frameClock.markPhase("recolumn-\(currentSettle.targetColumns)")
            #endif
            env.state.setPinchPlaceholderHeights(
                currentSettle.targetPlaceholderHeights,
                defaultHeight: currentSettle.targetDefaultPlaceholderHeight
            )
            // Keep UserDefaults / toolbar persistence on its own separate tick
            // so `.recolumn` only re-grids empty `Color.clear` placeholders.
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) {
                env.state.gridColumns = currentSettle.targetColumns
            }
            env.state.marquee.layoutChanged()
            currentSettle.commitPhase = .initialScroll
        case .initialScroll:
            #if DEBUG
            frameClock.markPhase("init-scroll-\(currentSettle.targetColumns)")
            #endif
            let gridWidth = Self.gridWidth(for: env.geometry)
            if gridWidth > 0 {
                var instant = Transaction()
                instant.disablesAnimations = true
                withTransaction(instant) {
                    scrollToAnchor(
                        columns: currentSettle.targetColumns,
                        photoID: currentSession.photoID,
                        fractionY: Double(currentSession.anchor.fraction.y),
                        pointerY: Double(currentSettle.toPointer.y),
                        environment: env,
                        gridWidth: gridWidth
                    )
                }
            }
            currentSettle.commitPhase = .persistColumns
        case .persistColumns:
            #if DEBUG
            frameClock.markPhase("persist-\(currentSettle.targetColumns)")
            #endif
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) {
                env.setChosenColumns(currentSettle.targetColumns)
                env.state.pinchPreviewColumns = nil
            }
            currentSettle.commitPhase = .hydrating(ticks: 0)
        case .hydrating(let ticks):
            // Hydrate ONLY actually mounted `Color.clear` placeholders (visible
            // AND prefetched), 1 cell per display tick, closest-to-anchor first,
            // so no single frame ever exceeds 1 vSync.
            let flipped = ticks < LibraryViewState.pinchGateCount
                ? env.state.hydrateNextMountedPlaceholders(
                    maxCells: 1,
                    priorityOrder: currentSettle.hydratePriorityIDs
                )
                : 0
            if flipped > 0 {
                #if DEBUG
                frameClock.markPhase("hydrate-\(currentSettle.targetColumns)-\(ticks)")
                #endif
                currentSettle.commitPhase = .hydrating(ticks: ticks + 1)
            } else {
                currentSettle.commitPhase = .hydrateOffscreen
            }
        case .hydrateOffscreen:
            #if DEBUG
            frameClock.markPhase("hydrate-rest-\(currentSettle.targetColumns)")
            #endif
            env.state.setAllPinchGates(hydrated: true)
            currentSettle.commitPhase = .lockScroll
        case .lockScroll:
            #if DEBUG
            frameClock.markPhase("lock-scroll-\(currentSettle.targetColumns)")
            #endif
            let gridWidth = Self.gridWidth(for: env.geometry)
            if gridWidth > 0 {
                var instant = Transaction()
                instant.disablesAnimations = true
                withTransaction(instant) {
                    scrollToAnchor(
                        columns: currentSettle.targetColumns,
                        photoID: currentSession.photoID,
                        fractionY: Double(currentSession.anchor.fraction.y),
                        pointerY: Double(currentSettle.toPointer.y),
                        environment: env,
                        gridWidth: gridWidth
                    )
                }
            }
            currentSettle.commitPhase = .calibrateAnchor
        case .calibrateAnchor:
            #if DEBUG
            frameClock.markPhase("calibrate-\(currentSettle.targetColumns)")
            #endif
            if let liveFrame = env.state.marquee.liveFrame(of: currentSession.photoID) {
                let realViewportY = Double(liveFrame.minY - env.geometry.offset.y)
                    + Double(currentSession.anchor.fraction.y) * Double(liveFrame.height)
                if realViewportY.isFinite, abs(realViewportY - Double(currentSettle.toPointer.y)) > 0.5 {
                    currentSettle.toPointer.y = CGFloat(realViewportY)
                    currentSettle.didDrawRestingFrame = false
                }
            }
            currentSettle.commitPhase = .done
        case .done:
            break
        }
        }

        // 3. Advance the settle glide & crossfade smoothly; once the canvas
        //    has reached its resting frame with no active crossfade, skip
        //    redundant Core Animation commits while remaining cells hydrate.
        let eased = 1 - (1 - rawT) * (1 - rawT)
        drawnWidth = currentSettle.fromDrawn + (currentSettle.toDrawn - currentSettle.fromDrawn) * eased
        currentSession.pointer = CGPoint(
            x: currentSettle.fromPointer.x + (currentSettle.toPointer.x - currentSettle.fromPointer.x) * eased,
            y: currentSettle.fromPointer.y + (currentSettle.toPointer.y - currentSettle.fromPointer.y) * eased
        )

        if runSparserCrossfadeThisTick {
            currentSettle.didPerformSparserCrossfade = true
            currentSettle.didDrawRestingFrame = false
            drawnWidth = currentSettle.toDrawn
            let gridWidth = Self.gridWidth(for: env.geometry)
            #if DEBUG
            frameClock.markPhase("sparser-crossfade-\(currentSettle.targetColumns)")
            #endif
            crossfade(to: currentSettle.targetColumns, session: &currentSession, in: hostView, environment: env, gridWidth: gridWidth)
            #if DEBUG
            PinchScaleWatch.drew(scale: 1.0)
            #endif
        } else if !glideDone || outgoingFade != nil || !currentSettle.didDrawRestingFrame {
            #if DEBUG
            PinchScaleWatch.drew(scale: drawnWidth / max(laidOutWidth, 1e-6))
            #endif
            redrawCanvas(in: hostView, session: currentSession, now: now)
            if glideDone && outgoingFade == nil {
                currentSettle.didDrawRestingFrame = true
            }
        }

        session = currentSession
        settle = currentSettle

        let commitReady: Bool
        if case .done = currentSettle.commitPhase {
            commitReady = true
        } else {
            commitReady = false
        }
        let fadeReady = outgoingFade == nil

        if glideDone && commitReady && fadeReady {
            finishSettle(in: hostView, environment: env)
        }
    }

    private func finishSettle(in hostView: LibraryPinchCanvasHost.HostView, environment env: Environment) {
        stopDisplayLink()
        printPrewarmTask?.cancel()
        printPrewarmTask = nil

        env.state.clearPinchPlaceholderHeights()
        env.state.pinchPreviewColumns = nil
        env.state.isCanvasPinching = false

        restoreHiddenDocumentView()
        hostView.canvas.end()

        session = nil
        settle = nil
        outgoingFade = nil
        drawnWidth = laidOutWidth

        #if DEBUG
        frameClock.markPhase("reveal")
        debug.setScale(1.0, force: true)
        frameClock.stop(after: MotionTiming.settle) { [weak self] frame, busy, worstFramePhase, worstBusyPhase in
            guard let self else { return }
            self.debug.report = String(
                format: "%d %.1f %.1f %.3f %d %@ %@",
                PinchCrossfade.count,
                frame,
                busy,
                PinchScaleWatch.stop(),
                0,
                worstFramePhase,
                worstBusyPhase
            )
        }
        #endif
    }

    // MARK: Placeholder height metrics

    private static func placeholderMetrics(
        for layout: LibraryPinchWindowLayout,
        snapshot: LibraryPinchSnapshot,
        columns: Int
    ) -> (heights: [String: CGFloat], defaultHeight: CGFloat) {
        var heights: [String: CGFloat] = [:]
        heights.reserveCapacity(layout.tiles.count)
        for tile in layout.tiles {
            guard snapshot.sections.indices.contains(tile.section) else { continue }
            let ids = snapshot.sections[tile.section].itemIDs
            guard ids.indices.contains(tile.item) else { continue }
            heights[ids[tile.item]] = CGFloat(max(tile.rowHeight, layout.thumbnailHeight))
        }
        let defaultHeight = CGFloat(columns <= 5 ? (layout.thumbnailHeight + 56) : layout.thumbnailHeight)
        return (heights, defaultHeight)
    }

    /// Item IDs whose tiles intersect the viewport (`[-margin, viewportHeight + margin]`),
    /// ordered closest-to-anchor first so visible rows hydrate cleanly before any edge buffer.
    private static func viewportItemIDs(
        in layout: LibraryPinchWindowLayout,
        snapshot: LibraryPinchSnapshot,
        pointerY: Double,
        viewportHeight: Double,
        margin: Double
    ) -> [String] {
        let shiftY = pointerY - Double(layout.anchorPoint.y)
        let minY = -margin
        let maxY = viewportHeight + margin
        var entries: [(dist: Double, id: String)] = []
        entries.reserveCapacity(layout.tiles.count)
        for tile in layout.tiles {
            let top = Double(tile.thumbnailFrame.minY) + shiftY
            let bottom = Double(tile.thumbnailFrame.minY) + max(Double(tile.thumbnailFrame.height), tile.rowHeight) + shiftY
            guard bottom >= minY && top <= maxY else { continue }
            guard snapshot.sections.indices.contains(tile.section) else { continue }
            let ids = snapshot.sections[tile.section].itemIDs
            guard ids.indices.contains(tile.item) else { continue }
            let dist = abs(Double(tile.thumbnailFrame.midY) - Double(layout.anchorPoint.y))
            entries.append((dist, ids[tile.item]))
        }
        entries.sort { $0.dist < $1.dist }
        return entries.map(\.id)
    }

    // MARK: Scroll & prewarm helpers

    private func scrollToAnchor(
        columns: Int,
        photoID: String,
        fractionY: Double,
        pointerY: Double,
        environment env: Environment,
        gridWidth: Double
    ) {
        let viewport = Double(env.geometry.size.height - env.geometry.insets.top - env.geometry.insets.bottom)
        guard viewport > 0, gridWidth > 0 else { return }
        let height = LibraryPinchZoom.thumbnailHeight(columns: columns, gridWidth: gridWidth)
        let y = LibraryPinchZoom.scrollAnchorY(
            pointerY: pointerY - Double(env.geometry.insets.top),
            viewportHeight: viewport,
            photoHeight: height,
            fractionInPhoto: fractionY
        )
        env.proxy.scrollTo(env.scrollID(photoID), anchor: UnitPoint(x: 0.5, y: y))
    }

    private func prewarmPrintThumbnailsIfNeeded(around anchorID: String, environment env: Environment) {
        guard printPrewarmTask == nil else { return }
        let ordered = env.state.orderedItemIDs
        guard !ordered.isEmpty else { return }
        let center = ordered.firstIndex(of: anchorID) ?? 0
        let start = max(0, center - 8)
        let end = min(ordered.count, start + 16)
        var sources: [ThumbnailSource] = []
        sources.reserveCapacity(end - start)
        var offset = 0
        var seen = Set<Int>()
        while sources.count < (end - start) {
            for candidate in [center + offset, center - offset] where candidate >= start && candidate < end {
                if seen.insert(candidate).inserted, let item = env.store.itemsByID[ordered[candidate]] {
                    sources.append(ThumbnailSource(item: item))
                }
            }
            offset += 1
            if center - offset < start && center + offset >= end { break }
        }
        guard !sources.isEmpty else { return }
        printPrewarmTask = ThumbnailCache.shared.prewarm(sources, width: 560, height: 420)
    }

    private func brakeScrollInertiaIfNeeded(environment env: Environment) {
        guard env.geometry.phase == .decelerating || env.geometry.phase == .animating,
              let scrollView = env.state.marquee.anchorView?.enclosingScrollView else { return }
        let clip = scrollView.contentView
        let insets = scrollView.contentInsets
        let documentHeight = scrollView.documentView?.frame.height ?? 0
        let minY = -insets.top
        let maxY = max(minY, documentHeight - clip.bounds.height + insets.bottom)
        let clampedY = min(max(clip.bounds.origin.y, minY), maxY)
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: clampedY))
        scrollView.reflectScrolledClipView(clip)
    }

    private func hideDocumentViewIfPossible(environment env: Environment) {
        guard hiddenDocumentView == nil,
              let doc = env.state.marquee.anchorView?.enclosingScrollView?.documentView else { return }
        doc.isHidden = true
        hiddenDocumentView = doc
    }

    private func restoreHiddenDocumentView() {
        hiddenDocumentView?.isHidden = false
        hiddenDocumentView = nil
    }

    private static func gridWidth(for geometry: LibraryPinch.ScrollReading) -> Double {
        Double(geometry.size.width - 2 * PaperMetrics.screenInset)
    }

    private static func photoID(for anchor: LibraryPinchAnchor, in snapshot: LibraryPinchSnapshot) -> String? {
        guard snapshot.sections.indices.contains(anchor.section) else { return nil }
        let ids = snapshot.sections[anchor.section].itemIDs
        guard ids.indices.contains(anchor.item) else { return nil }
        return ids[anchor.item]
    }

    private final class LinkTarget: NSObject {
        weak var driver: LibraryPinchDriver?

        init(driver: LibraryPinchDriver) {
            self.driver = driver
        }

        @objc func tick(_ link: CADisplayLink) {
            MainActor.assumeIsolated { driver?.tick(link) }
        }
    }
}

#if DEBUG
/// Isolated observable state read only by `PinchDebugOverlay` so updating the
/// live scale or final frame report never invalidates `LibraryPinch` or the
/// `ScrollView`.
@MainActor
@Observable
final class PinchDebugState {
    var scaleText: String = "1.000"
    var report: String = "0 0.0 0.0 nan 0"
    @ObservationIgnored private var lastPublishedScale: Double = 1.0

    func setScale(_ scale: Double, force: Bool = false) {
        guard force || abs(scale - lastPublishedScale) >= 0.005 else { return }
        lastPublishedScale = scale
        let formatted = String(format: "%.3f", scale)
        if scaleText != formatted {
            scaleText = formatted
        }
    }
}

private struct PinchDebugOverlay: View {
    let debug: PinchDebugState

    var body: some View {
        ZStack(alignment: .topLeading) {
            Text(verbatim: debug.scaleText)
                .font(.system(size: 1)) // design-allow: font-size 给测试读的隐形文字
                .foregroundStyle(.clear)
                .allowsHitTesting(false)
                .accessibilityValue(debug.scaleText)
                .accessibilityIdentifier("debug.libraryPinchScale")
            Text(verbatim: debug.report)
                .font(.system(size: 1)) // design-allow: font-size 给测试读的隐形文字
                .foregroundStyle(.clear)
                .allowsHitTesting(false)
                .accessibilityValue(debug.report)
                .accessibilityIdentifier("debug.libraryPinchFrames")
        }
    }
}
#endif

/// Tracks step crossfades for debug instrumentation and tests.
@MainActor
enum PinchCrossfade {
    #if DEBUG
    static var count = 0
    static var fadedTheWholeWindow = false
    #endif
}

#if DEBUG
/// While a pinch runs, from the fingers down until the grid has settled:
/// the longest frame (the gap between two display frames) and the main thread's
/// longest stall, one piece of work between two steps of its run loop, not
/// counting the time it sleeps.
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
    private var currentPhase: String = "idle"
    private var worstFramePhase: String = "none"
    private var worstBusyPhase: String = "none"
    private var deadline: CFTimeInterval?
    private var finished: ((Double, Double, String, String) -> Void)?

    func markPhase(_ phase: String) {
        currentPhase = phase
    }

    func start(on view: NSView?) {
        deadline = nil
        finished = nil
        guard link == nil, let view else { return }
        last = 0
        longest = 0
        lastStep = CACurrentMediaTime()
        lastActivity = .entry
        longestBusy = 0
        currentPhase = "start"
        worstFramePhase = "none"
        worstBusyPhase = "none"
        let target = Target(clock: self)
        let link = view.displayLink(target: target, selector: #selector(Target.tick(_:)))
        link.add(to: .main, forMode: .common)
        self.target = target
        self.link = link
        let observer = CFRunLoopObserverCreateWithHandler(
            nil, CFRunLoopActivity.allActivities.rawValue, true, CFIndex.max
        ) { [weak self] _, activity in
            MainActor.assumeIsolated { self?.observe(activity) }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
    }

    func stop() -> (frame: Double, busy: Double, worstFramePhase: String, worstBusyPhase: String) {
        link?.invalidate()
        link = nil
        target = nil
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        observer = nil
        return (longest * 1000, longestBusy * 1000, worstFramePhase, worstBusyPhase)
    }

    func stop(after seconds: CFTimeInterval, then done: @escaping (_ frame: Double, _ busy: Double, _ worstFramePhase: String, _ worstBusyPhase: String) -> Void) {
        guard link != nil else {
            let longest = stop()
            done(longest.frame, longest.busy, longest.worstFramePhase, longest.worstBusyPhase)
            return
        }
        deadline = CACurrentMediaTime() + seconds
        finished = done
    }

    private func observe(_ activity: CFRunLoopActivity) {
        let now = CACurrentMediaTime()
        if lastActivity != .beforeWaiting {
            let delta = now - lastStep
            if delta > longestBusy {
                longestBusy = delta
                worstBusyPhase = "\(currentPhase)@a\(lastActivity.rawValue)"
            }
        }
        lastStep = now
        lastActivity = activity
    }

    fileprivate func tick(_ link: CADisplayLink) {
        if last > 0 {
            let delta = link.timestamp - last
            if delta > longest {
                longest = delta
                worstFramePhase = currentPhase
            }
        }
        last = link.timestamp
        if let deadline, link.timestamp >= deadline, let finished {
            self.deadline = nil
            self.finished = nil
            let longest = stop()
            finished(longest.frame, longest.busy, longest.worstFramePhase, longest.worstBusyPhase)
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

/// For tests: tracks the smallest scale the active canvas tier was drawn at
/// from the fingers lifting until the grid has settled.
enum PinchScaleWatch {
    nonisolated(unsafe) private static var smallest: Double?

    static func drew(scale: Double) {
        guard scale.isFinite else { return }
        if let low = smallest { smallest = min(low, scale) }
    }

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
