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
    /// SwiftUI's `LazyVGrid`. Once a step is crossed, hidden old cells begin
    /// dehydrating quietly behind the canvas; on release the visible viewport
    /// hydrates first inside the settle glide, reveals immediately, and any
    /// click/scroll/key interrupts the glide synchronously so the grid is
    /// interactive within < 100 ms.
    func libraryPinchZoom(state: LibraryViewState, proxy: ScrollViewProxy, scrollID: @escaping (String) -> String) -> some View {
        modifier(LibraryPinch(state: state, proxy: proxy, scrollID: scrollID))
    }
}

struct LibraryPinch: ViewModifier {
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

    private static func currentSystemReduceMotion() -> Bool {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-MomentsUITestReduceMotion") { return true }
        if args.contains("-MomentsUITestForceMotion") { return false }
        #endif
        return NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: Geometry.self) { scroll in
                Geometry(offset: scroll.contentOffset, size: scroll.containerSize,
                         top: scroll.contentInsets.top, bottom: scroll.contentInsets.bottom)
            } action: { [geometry, driver] _, now in
                geometry.offset = now.offset
                geometry.size = now.size
                geometry.insets = EdgeInsets(top: now.top, leading: 0, bottom: now.bottom, trailing: 0)
                driver.ensureGestureRecognizerIfNeeded()
            }
            .onScrollPhaseChange { [geometry, driver] _, phase in
                geometry.phase = phase
                if phase == .idle {
                    driver.dropLeadIfScrolledAway()
                }
                if phase == .interacting || phase == .decelerating {
                    driver.handleUserScrollDuringBackgroundHydration()
                }
            }
            .overlay {
                LibraryPinchCanvasHost(driver: driver, environment: makeEnvironment())
            }
            .onChange(of: selection.viewerRequest) { _, request in
                if request != nil {
                    driver.teardown(state: state, detachRecognizer: false)
                }
            }
            .onChange(of: reduceMotion) { _, _ in
                driver.handleAccessibilityDisplayOptionsChanged()
            }
            .onAppear {
                let currentDriver = driver
                currentDriver.updateEnvironment(makeEnvironment())
                state.onCancelPinchForInteraction = { [weak currentDriver] in
                    currentDriver?.interruptForExternalInteraction()
                }
                state.marquee.onContentWidthChanged = { [weak currentDriver] _ in
                    currentDriver?.ensureGestureRecognizerIfNeeded()
                    currentDriver?.handleContentWidthChanged()
                }
            }
            .onDisappear {
                state.onCancelPinchForInteraction = nil
                state.marquee.onContentWidthChanged = nil
                driver.teardown(state: state, detachRecognizer: true)
            }
            #if DEBUG
            .background(alignment: .topLeading) {
                PinchDebugOverlay(debug: driver.debug)
            }
            #endif
    }

    private func makeEnvironment() -> LibraryPinchDriver.Environment {
        let scrollProxy = proxy
        let makeScrollID = scrollID
        return LibraryPinchDriver.Environment(
            state: state,
            selection: selection,
            store: store,
            noteService: noteService,
            geometry: geometry,
            scrollTo: { id, anchor in
                scrollProxy.scrollTo(makeScrollID(id), anchor: anchor)
            },
            isReduceMotionEnabled: { Self.currentSystemReduceMotion() },
            chosenColumns: {
                if let live = state.chosenGridColumns, live > 0 { return live }
                let stored = UserDefaults.standard.integer(forKey: LibraryThumbnailSize.storageKey)
                if stored > 0 { return stored }
                return LibraryThumbnailSize.defaultColumns
            },
            setChosenColumns: { next in
                state.chosenGridColumns = next
            },
            persistChosenColumns: { next in
                if state.chosenGridColumns != next {
                    state.chosenGridColumns = next
                }
                if UserDefaults.standard.integer(forKey: LibraryThumbnailSize.storageKey) != next {
                    UserDefaults.standard.set(next, forKey: LibraryThumbnailSize.storageKey)
                }
            }
        )
    }
}

/// Always-mounted non-interactive AppKit host overlaid strictly on the Library
/// `ScrollView` (never the whole window), holding the hidden/shown
/// `LibraryPinchCanvasView` and anchoring `CADisplayLink` cleanly.
struct LibraryPinchCanvasHost: NSViewRepresentable {
    let driver: LibraryPinchDriver
    let environment: LibraryPinchDriver.Environment

    func makeNSView(context: Context) -> HostView {
        let host = HostView()
        driver.attach(host: host, environment: environment)
        return host
    }

    func updateNSView(_ host: HostView, context: Context) {
        driver.attach(host: host, environment: environment)
    }

    final class HostView: NSView {
        let canvas = LibraryPinchCanvasView()
        var onBoundsSizeChanged: ((CGSize) -> Void)?
        var onLayoutOrWindow: (() -> Void)?
        var onWindowChanged: ((NSWindow?) -> Void)?
        private var lastReportedSize: CGSize = .zero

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
            onLayoutOrWindow?()
            if abs(bounds.width - lastReportedSize.width) > 0.5
                || abs(bounds.height - lastReportedSize.height) > 0.5 {
                lastReportedSize = bounds.size
                onBoundsSizeChanged?(bounds.size)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChanged?(window)
            onLayoutOrWindow?()
            if let scale = window?.backingScaleFactor {
                canvas.renderer.warmUp(scale: scale)
            }
        }
    }
}

/// Zero-threshold AppKit magnification recognizer attached directly to the
/// Library `NSScrollView` so trackpad pinches work reliably regardless of
/// SwiftUI focus state (`isFocused` after clicking a photo) or responder
/// transitions, while staying strictly scoped to the grid's scroll view.
final class LibraryPinchGestureRecognizer: NSGestureRecognizer {
    var shouldBeginHandler: (() -> Bool)?
    var onChanged: ((_ magnification: Double, _ locationInWindow: CGPoint) -> Void)?
    var onEnded: (() -> Void)?
    var onCancelled: (() -> Void)?

    private var cumulativeDelta: Double = 0
    private var startLocationInWindow: CGPoint = .zero
    private(set) var isActive = false

    override func reset() {
        let wasActive = isActive
        super.reset()
        cumulativeDelta = 0
        isActive = false
        if wasActive {
            onCancelled?()
        }
    }

    func cancelIfActive() {
        guard isActive else { return }
        isActive = false
        cumulativeDelta = 0
        if state == .began || state == .changed {
            state = .cancelled
        }
    }

    override func magnify(with event: NSEvent) {
        if event.phase.contains(.mayBegin) && !isActive {
            return
        }
        if event.phase.contains(.cancelled) {
            if isActive {
                isActive = false
                cumulativeDelta = 0
                state = .cancelled
                if let onCancelled {
                    onCancelled()
                } else {
                    onEnded?()
                }
            } else {
                state = .failed
            }
            return
        }
        if event.phase.contains(.ended) {
            if isActive {
                isActive = false
                cumulativeDelta = 0
                state = .ended
                onEnded?()
            } else {
                state = .failed
            }
            return
        }
        if event.phase.contains(.began) || !isActive {
            guard shouldBeginHandler?() ?? true else {
                state = .failed
                return
            }
            isActive = true
            startLocationInWindow = event.locationInWindow
            cumulativeDelta = Double(event.magnification)
            state = .began
            onChanged?(max(0.01, 1.0 + cumulativeDelta), startLocationInWindow)
            return
        }
        cumulativeDelta += Double(event.magnification)
        state = .changed
        onChanged?(max(0.01, 1.0 + cumulativeDelta), startLocationInWindow)
    }
}

/// Step selection under macOS Reduce Motion: never continuously scales the
/// grid; instead switches cleanly to a new column step once fingers cross the
/// geometric midpoint plus a small hysteresis band (and settles directly on
/// `LibraryPinchZoom.restingStep` on lift).
enum LibraryPinchReduceMotionPolicy {
    static let stepHysteresis: Double = 1.02

    nonisolated static func stepDuringGesture(
        fingerWidth: Double,
        current: Int,
        steps: [Int],
        gridWidth: Double
    ) -> Int {
        guard fingerWidth.isFinite, fingerWidth > 0, gridWidth > 0 else { return current }
        let sorted = Array(Set(steps)).sorted()
        guard !sorted.isEmpty else { return current }
        guard let nearest = LibraryPinchZoom.restingStep(
            forWidth: fingerWidth,
            steps: sorted,
            gridWidth: gridWidth
        ) else { return current }
        guard nearest != current else { return current }
        guard sorted.contains(current) else { return nearest }
        let currentW = LibraryPinchZoom.photoWidth(columns: current, gridWidth: gridWidth)
        let nextW = LibraryPinchZoom.photoWidth(columns: nearest, gridWidth: gridWidth)
        let midpoint = sqrt(currentW * nextW)
        if nearest < current {
            return fingerWidth >= midpoint * stepHysteresis ? nearest : current
        } else {
            return fingerWidth <= midpoint / stepHysteresis ? nearest : current
        }
    }
}

/// Filters trackpad `.scrollWheel` noise (`.mayBegin`, `.cancelled`, `.ended`
/// without active momentum, or sub-pixel zero-delta resting events) so lifting
/// fingers from a trackpad pinch never prematurely aborts the 0.30 s glide.
enum LibraryPinchScrollFilter {
    nonisolated static func shouldInterruptSettle(
        phase: NSEvent.Phase,
        momentumPhase: NSEvent.Phase,
        deltaX: CGFloat,
        deltaY: CGFloat
    ) -> Bool {
        let hasActiveMomentum = momentumPhase.contains(.began) || momentumPhase.contains(.changed)
        if !hasActiveMomentum {
            if phase.contains(.mayBegin) || phase.contains(.cancelled) || phase.contains(.ended) {
                return false
            }
        }
        return abs(deltaX) > 0.5 || abs(deltaY) > 0.5
    }
}

/// Drives a trackpad pinch entirely outside SwiftUI `@State`: updates the pure
/// `CALayer` canvas at 60/120 Hz during active pinch and crossfade, pre-dehydrates
/// hidden cells once a step boundary is crossed, then commits the real `LazyVGrid`
/// visible-viewport-first inside the settle glide before revealing immediately
/// and finishing any offscreen prefetch rows in the background.
@MainActor
final class LibraryPinchDriver: ObservableObject {
    struct Environment {
        let state: LibraryViewState
        let selection: SelectionModel
        let store: LibraryStore
        let noteService: PhotoNoteService
        let geometry: LibraryPinch.ScrollReading
        let scrollTo: (String, UnitPoint) -> Void
        let isReduceMotionEnabled: () -> Bool
        var reduceMotion: Bool { isReduceMotionEnabled() }
        let chosenColumns: () -> Int
        let setChosenColumns: (Int) -> Void
        let persistChosenColumns: (Int) -> Void
    }

    private struct LayoutCacheKey: Hashable {
        let columns: Int
        let widthBucket: Int
    }

    private struct Session {
        var startColumns: Int
        var startWidth: Double
        /// Virtual photo width requested by fingers (`LibraryPinchZoom.fingerWidth`),
        /// tracked even when Reduce Motion locks visual `drawnWidth == laidOutWidth`.
        var fingerWidth: Double
        var anchor: LibraryPinchAnchor
        var photoID: String
        var pointer: CGPoint
        /// Pointer currently positioning `activeSheet` (equals `pointer` in normal
        /// motion; vertically clamped to resting bounds under Reduce Motion).
        var displayedPointer: CGPoint
        var context: LibraryPinchCanvasContext
        var layoutsByKey: [LayoutCacheKey: LibraryPinchWindowLayout] = [:]
        /// What each step is laid out with before the chapter's first photo,
        /// worked out when it is first drawn; the step the pinch began on
        /// keeps the one the grid has.
        var leads: [Int: GridLead] = [:]
        var didPreparePreDehydration = false
    }

    private struct OutgoingFade {
        var photoWidth: Double
        var pointer: CGPoint?
        var lockedScaleOne: Bool
        var startedAt: CFTimeInterval
        var duration: Double
    }

    private enum CommitPhase {
        case dehydrating(ticks: Int)
        case dehydrateOffscreen
        case recolumn
        case initialScroll
        case persistColumns
        case hydratingVisible(ticks: Int)
        case lockScroll
        case calibrateAnchor
        case drawCalibrated
        case writeDefaults
        case readyToReveal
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
        /// Visible-first incremental commit state machine.
        var commitPhase: CommitPhase
        var visibleIDs: [String]
        var visibleIDSet: Set<String>
        var targetPlaceholderHeights: [String: CGFloat]
        var targetDefaultPlaceholderHeight: CGFloat
    }

    private struct BackgroundHydration {
        var targetColumns: Int
        var ticks: Int = 0
        var accelerated = false
    }

    private weak var hostView: LibraryPinchCanvasHost.HostView?
    private weak var hiddenDocumentView: NSView?
    private weak var recognizedScrollView: NSScrollView?
    private weak var observedWindow: NSWindow?
    private nonisolated(unsafe) var windowObservers: [NSObjectProtocol] = []
    private nonisolated(unsafe) var appObservers: [NSObjectProtocol] = []
    private nonisolated(unsafe) var workspaceObserver: NSObjectProtocol?
    private(set) var pinchRecognizer: LibraryPinchGestureRecognizer?
    private var recognizerDelegate: RecognizerDelegate?
    private var environment: Environment?

    private var session: Session?
    private var settle: Settle?
    private var outgoingFade: OutgoingFade?
    private var backgroundHydration: BackgroundHydration?

    private(set) var activeColumns: Int = LibraryThumbnailSize.defaultColumns
    private(set) var laidOutWidth: Double = 1
    private(set) var drawnWidth: Double = 1
    private var lastCrossfadeAt: CFTimeInterval = 0

    /// Fallback timeout when a trackpad pinch stops delivering events without
    /// ever sending `.ended` or `.cancelled` (e.g. abnormal lift, Bluetooth
    /// disconnect, or system gesture hijack). Overridable in unit tests.
    var abnormalLiftTimeout: TimeInterval = 2.0
    var hasActiveSession: Bool { session != nil }
    var hasActiveSettle: Bool { settle != nil }
    var hasActiveOutgoingFade: Bool { outgoingFade != nil }
    var activeOutgoingFadeDuration: Double? { outgoingFade?.duration }

    private nonisolated(unsafe) var displayLink: CADisplayLink?
    private var linkTarget: LinkTarget?
    private nonisolated(unsafe) var prewarmTask: Task<Void, Never>?
    private var prewarmTargetCompact: Bool?
    private nonisolated(unsafe) var settleEventMonitor: Any?
    private nonisolated(unsafe) var abnormalLiftTimer: Timer?
    /// One-shot monitor consuming the matching `.leftMouseDragged`/`.leftMouseUp`
    /// of a click whose `.leftMouseDown` was already handled directly during
    /// settle interrupt, so SwiftUI's `DragGesture(minimumDistance: 0)` never
    /// receives an orphan `leftMouseUp` and clears the new selection.
    private nonisolated(unsafe) var consumedClickMonitor: Any?

    deinit {
        for observer in windowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        for observer in appObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
        }
        prewarmTask?.cancel()
        abnormalLiftTimer?.invalidate()
        if let monitor = settleEventMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = consumedClickMonitor {
            NSEvent.removeMonitor(monitor)
        }
        displayLink?.invalidate()
    }

    #if DEBUG
    let debug = PinchDebugState()
    private let frameClock = PinchFrameClock()
    private var lastLiftAt: CFTimeInterval = 0
    #endif

    func updateEnvironment(_ env: Environment) {
        environment = env
        ensureGlobalObservers()
        ensureGestureRecognizerIfNeeded()
    }

    func attach(host: LibraryPinchCanvasHost.HostView, environment env: Environment) {
        hostView = host
        environment = env
        ensureGlobalObservers()
        host.onBoundsSizeChanged = { [weak self] newSize in
            self?.handleHostSizeChanged(newSize)
        }
        host.onLayoutOrWindow = { [weak self] in
            self?.ensureGestureRecognizerIfNeeded()
        }
        host.onWindowChanged = { [weak self] newWindow in
            self?.handleHostWindowChanged(newWindow)
        }
        handleHostWindowChanged(host.window)
        ensureGestureRecognizerIfNeeded()
    }

    private func ensureGlobalObservers() {
        if appObservers.isEmpty {
            let names: [Notification.Name] = [
                NSApplication.didResignActiveNotification,
                NSApplication.didHideNotification,
                NSMenu.didBeginTrackingNotification
            ]
            appObservers = names.map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.handleGestureCancelledIfNeeded()
                    }
                }
            }
        }
        if workspaceObserver == nil {
            workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleAccessibilityDisplayOptionsChanged()
                }
            }
        }
    }

    private func removeGlobalObservers() {
        for observer in appObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        appObservers.removeAll(keepingCapacity: false)
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
            self.workspaceObserver = nil
        }
    }

    func handleAccessibilityDisplayOptionsChanged() {
        guard let hostView, let env = environment, env.reduceMotion else { return }
        if var currentSettle = settle, var currentSession = session {
            currentSettle.duration = 0
            currentSettle.fromDrawn = currentSettle.toDrawn
            currentSettle.fromPointer = currentSettle.toPointer
            currentSettle.pendingSparserCrossfade = false
            drawnWidth = laidOutWidth
            currentSession.pointer = currentSettle.toPointer
            currentSession.displayedPointer = currentSettle.toPointer
            if var fade = outgoingFade {
                fade.lockedScaleOne = true
                if fade.pointer == nil { fade.pointer = currentSettle.toPointer }
                outgoingFade = fade
            }
            session = currentSession
            settle = currentSettle
            redrawCanvas(in: hostView, session: currentSession, now: CACurrentMediaTime(), renderDeferredFooters: false)
            #if DEBUG
            debug.setScale(1.0, force: true)
            #endif
            return
        }
        guard var currentSession = session else { return }
        let clamped = hostView.canvas.activeLayout.map {
            Self.clampedPointer(for: $0, wanted: currentSession.pointer, in: hostView, environment: env)
        } ?? currentSession.pointer
        let needsReset = abs(drawnWidth - laidOutWidth) > 1e-4
            || abs(currentSession.displayedPointer.x - clamped.x) > 0.5
            || abs(currentSession.displayedPointer.y - clamped.y) > 0.5
            || outgoingFade != nil
        drawnWidth = laidOutWidth
        currentSession.displayedPointer = clamped
        if var fade = outgoingFade {
            fade.lockedScaleOne = true
            if fade.pointer == nil { fade.pointer = clamped }
            outgoingFade = fade
        }
        session = currentSession
        if needsReset {
            redrawCanvas(in: hostView, session: currentSession, now: CACurrentMediaTime(), renderDeferredFooters: false)
            #if DEBUG
            debug.setScale(1.0, force: true)
            #endif
        }
    }

    private func handleHostWindowChanged(_ window: NSWindow?) {
        if observedWindow === window { return }
        removeWindowObservers()
        if window == nil {
            handleGestureCancelledIfNeeded()
            if let env = environment {
                finishBackgroundHydrationImmediately(environment: env)
            }
            return
        }
        guard let window else { return }
        observedWindow = window
        let names: [Notification.Name] = [
            NSWindow.didResignKeyNotification,
            NSWindow.didResignMainNotification,
            NSWindow.willBeginSheetNotification,
            NSWindow.willMiniaturizeNotification,
            NSWindow.willCloseNotification
        ]
        windowObservers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleGestureCancelledIfNeeded()
                }
            }
        }
    }

    private func removeWindowObservers() {
        for observer in windowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        windowObservers.removeAll(keepingCapacity: false)
        observedWindow = nil
    }

    private func armAbnormalLiftWatchdog() {
        guard abnormalLiftTimeout > 0 else {
            cancelAbnormalLiftWatchdog()
            return
        }
        let nextFireDate = Date(timeIntervalSinceNow: abnormalLiftTimeout)
        if let existing = abnormalLiftTimer, existing.isValid {
            existing.fireDate = nextFireDate
            return
        }
        let timer = Timer(fire: nextFireDate, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.abnormalLiftTimer = nil
                if self.session != nil, self.settle == nil {
                    self.handleGestureCancelledIfNeeded()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        abnormalLiftTimer = timer
    }

    private func cancelAbnormalLiftWatchdog() {
        abnormalLiftTimer?.invalidate()
        abnormalLiftTimer = nil
    }

    func ensureGestureRecognizerIfNeeded() {
        guard let scrollView = environment?.state.marquee.anchorView?.enclosingScrollView else { return }
        if recognizedScrollView === scrollView, pinchRecognizer != nil { return }
        detachGestureRecognizer()
        let recognizer = LibraryPinchGestureRecognizer()
        let delegate = RecognizerDelegate(driver: self)
        recognizer.delegate = delegate
        recognizer.shouldBeginHandler = { [weak self] in
            self?.canBeginPinchGesture() ?? false
        }
        recognizer.onChanged = { [weak self] magnification, windowPoint in
            self?.handleMagnifyChanged(magnification: magnification, windowPoint: windowPoint)
        }
        recognizer.onEnded = { [weak self] in
            self?.handleMagnifyEnded()
        }
        recognizer.onCancelled = { [weak self] in
            self?.handleGestureCancelledIfNeeded()
        }
        scrollView.addGestureRecognizer(recognizer)
        recognizedScrollView = scrollView
        pinchRecognizer = recognizer
        recognizerDelegate = delegate
    }

    private func detachGestureRecognizer() {
        if let recognizer = pinchRecognizer, let scrollView = recognizedScrollView {
            scrollView.removeGestureRecognizer(recognizer)
        }
        pinchRecognizer = nil
        recognizerDelegate = nil
        recognizedScrollView = nil
    }

    fileprivate func canBeginPinchGesture() -> Bool {
        guard let env = environment, let window = hostView?.window else { return false }
        return window.isKeyWindow
            && window.attachedSheet == nil
            && NSApp.isActive
            && env.selection.viewerRequest == nil
            && !env.state.marquee.isDragging
    }

    private func handleMagnifyChanged(magnification: Double, windowPoint: CGPoint) {
        guard let hostView, let env = environment else { return }
        let localPoint = hostView.convert(windowPoint, from: nil)
        changed(magnification: magnification, startLocation: localPoint, environment: env)
    }

    private func handleMagnifyEnded() {
        guard let env = environment else { return }
        ended(environment: env)
    }

    private func resetActiveResources() {
        removeSettleEventMonitor()
        removeConsumedClickMonitor()
        stopDisplayLink()
        cancelPrewarm()
        backgroundHydration = nil
        restoreHiddenDocumentView()
        hostView?.canvas.end()
        session = nil
        settle = nil
        outgoingFade = nil
        drawnWidth = laidOutWidth
        #if DEBUG
        _ = frameClock.stop()
        _ = PinchScaleWatch.stop()
        debug.canvasActive = "0"
        debug.setScale(1.0, force: true)
        debug.publishScaleRange()
        #endif
    }

    func teardown(state: LibraryViewState, detachRecognizer: Bool = true) {
        pinchRecognizer?.cancelIfActive()
        cancelAbnormalLiftWatchdog()
        if detachRecognizer {
            detachGestureRecognizer()
            removeWindowObservers()
            removeGlobalObservers()
        }
        if let activeSettle = settle,
           state.gridColumns == activeSettle.targetColumns || state.chosenGridColumns == activeSettle.targetColumns {
            let legalTarget = LibraryThumbnailSize.shown(chosen: activeSettle.targetColumns, windowWidth: state.windowWidth).columns
            if state.gridColumns != legalTarget {
                var instant = Transaction(); instant.disablesAnimations = true
                withTransaction(instant) { state.gridColumns = legalTarget }
            }
            environment?.persistChosenColumns(legalTarget)
        }
        ensureLegalGridColumns(state: state)
        state.endPinchHydration()
        state.pinchPreviewColumns = nil
        state.isCanvasPinching = false
        activeColumns = state.gridColumns
        resetActiveResources()
        if detachRecognizer { environment = nil }
    }

    private func ensureLegalGridColumns(state: LibraryViewState) {
        let legal = LibraryThumbnailSize.shown(chosen: state.gridColumns, windowWidth: state.windowWidth).columns
        if state.gridColumns != legal {
            var instant = Transaction(); instant.disablesAnimations = true
            withTransaction(instant) { state.gridColumns = legal }
        }
        if let chosen = state.chosenGridColumns {
            let legalChosen = LibraryThumbnailSize.shown(chosen: chosen, windowWidth: state.windowWidth).columns
            if legalChosen != chosen { environment?.persistChosenColumns(legalChosen) }
        }
    }

    func handleGestureCancelledIfNeeded(environment env: Environment? = nil) {
        let resolvedEnv = env ?? environment
        pinchRecognizer?.cancelIfActive()
        cancelAbnormalLiftWatchdog()
        guard session != nil || settle != nil else { return }
        guard let resolvedEnv else {
            resetActiveResources()
            return
        }
        if settle == nil, session != nil {
            ended(environment: resolvedEnv)
        }
        if let hostView, settle != nil {
            _ = interruptSettleForImmediateInteraction(in: hostView, environment: resolvedEnv)
        } else {
            ensureLegalGridColumns(state: resolvedEnv.state)
            teardown(state: resolvedEnv.state, detachRecognizer: false)
        }
    }

    func interruptForExternalInteraction() {
        guard let hostView, let env = environment else {
            pinchRecognizer?.cancelIfActive()
            cancelAbnormalLiftWatchdog()
            return
        }
        if settle != nil {
            pinchRecognizer?.cancelIfActive()
            cancelAbnormalLiftWatchdog()
            _ = interruptSettleForImmediateInteraction(in: hostView, environment: env)
        } else if session != nil {
            // Active pinch interrupted by toolbar/keyboard: cancel the recognizer
            // so residual trackpad deltas cannot restart a pinch, snap cleanly to
            // a legal step, and immediately restore interactivity.
            handleGestureCancelledIfNeeded(environment: env)
        } else if backgroundHydration != nil {
            finishBackgroundHydrationImmediately(environment: env)
        }
    }

    func handleUserScrollDuringBackgroundHydration() {
        guard backgroundHydration != nil else { return }
        backgroundHydration?.accelerated = true
    }

    func handleContentWidthChanged() {
        guard let hostView else { return }
        handleHostSizeChanged(hostView.bounds.size)
    }

    private func handleHostSizeChanged(_ newSize: CGSize) {
        guard let hostView, let env = environment, newSize.width > 1 else { return }
        let newGridWidth = Self.gridWidth(for: env.geometry, environment: env, hostView: hostView)
        guard newGridWidth > 0 else { return }

        // During post-lift settle, flush immediately so the real SwiftUI grid
        // adapts to the resized window / toggled sidebar without clipping.
        if let currentSettle = settle,
           abs(newGridWidth - currentSettle.targetLayout.gridWidth) > 0.5 {
            _ = interruptSettleForImmediateInteraction(in: hostView, environment: env)
            return
        }

        // During active pinch, rebuild the active canvas sheet at the new width
        // while preserving the current visual scale ratio and pointer anchor.
        guard var currentSession = session, settle == nil,
              abs(newGridWidth - currentSession.context.gridWidth) > 0.5 else { return }

        let oldStartStepWidth = LibraryPinchZoom.photoWidth(
            columns: currentSession.startColumns,
            gridWidth: currentSession.context.gridWidth
        )
        let startScaleRatio = currentSession.startWidth / max(oldStartStepWidth, 1e-6)
        let fingerRatio = currentSession.fingerWidth / max(oldStartStepWidth, 1e-6)
        let currentScaleRatio = env.reduceMotion ? 1.0 : (drawnWidth / max(laidOutWidth, 1e-6))

        currentSession.context = currentSession.context.withGridWidth(newGridWidth, renderer: hostView.canvas.renderer)
        currentSession.layoutsByKey.removeAll(keepingCapacity: false)
        currentSession.pointer = CGPoint(
            x: currentSession.pointer.x,
            y: min(max(currentSession.pointer.y, 0), newSize.height)
        )
        let newStartStepWidth = LibraryPinchZoom.photoWidth(columns: currentSession.startColumns, gridWidth: newGridWidth)
        currentSession.startWidth = newStartStepWidth * startScaleRatio
        currentSession.fingerWidth = newStartStepWidth * fingerRatio

        let oldAnchorX = hostView.canvas.activeLayout?.anchorPoint.x
        let rebuiltLayout = layout(for: activeColumns, session: &currentSession, in: hostView, environment: env, gridWidth: newGridWidth)
        if let oldAnchorX {
            // As far from the photo's place as before, so the page stays put sideways.
            currentSession.pointer.x += rebuiltLayout.anchorPoint.x - oldAnchorX
        }
        // When the library is scrolled to the top (or the live SwiftUI grid has
        // already re-laid out at the new width for the same tier), keep the top
        // of the canvas locked to `contentOrigin.y` so collapsing/opening the
        // sidebar mid-pinch does not push the first section off-screen and jump
        // on release.
        let originNow = Self.contentOrigin(in: hostView, environment: env)
        if activeColumns == env.state.gridColumns,
           let liveFrame = env.state.marquee.liveFrame(of: currentSession.photoID),
           abs(Double(liveFrame.width) - rebuiltLayout.photoWidth) < 4.0 {
            let liveY = Double(originNow.y + liveFrame.minY) + Double(currentSession.anchor.fraction.y) * Double(liveFrame.height)
            currentSession.pointer.y = CGFloat(liveY)
        } else if rebuiltLayout.reachedTop,
                  let topY = rebuiltLayout.contentTopY,
                  abs(Double(env.geometry.offset.y + env.geometry.insets.top)) < 2.0 {
            let topAlignedY = Double(originNow.y) + currentScaleRatio * (Double(rebuiltLayout.anchorPoint.y) - topY)
            currentSession.pointer.y = CGFloat(topAlignedY)
        }
        currentSession.displayedPointer = env.reduceMotion
            ? Self.clampedPointer(for: rebuiltLayout, wanted: currentSession.pointer, in: hostView, environment: env)
            : currentSession.pointer
        laidOutWidth = rebuiltLayout.photoWidth
        drawnWidth = env.reduceMotion ? laidOutWidth : (laidOutWidth * currentScaleRatio)
        outgoingFade = nil
        session = currentSession

        hostView.canvas.begin(
            layout: rebuiltLayout,
            scale: currentScaleRatio,
            pointer: currentSession.displayedPointer,
            context: currentSession.context
        )
        #if DEBUG
        debug.recordScale(currentScaleRatio)
        #endif
    }

    // MARK: Gesture entry points

    func changed(magnification: Double, startLocation: CGPoint, environment env: Environment) {
        self.environment = env
        guard env.selection.viewerRequest == nil,
              !env.state.marquee.isDragging,
              let hostView else { return }
        let gridWidth = Self.gridWidth(for: env.geometry, environment: env, hostView: hostView)
        guard gridWidth > 0 else { return }

        if session == nil {
            guard begin(at: startLocation, in: hostView, environment: env, gridWidth: gridWidth) else { return }
        }
        guard var session else { return }
        armAbnormalLiftWatchdog()

        if abs(gridWidth - session.context.gridWidth) > 0.5 {
            handleHostSizeChanged(hostView.bounds.size)
            guard let refreshed = self.session else { return }
            session = refreshed
        }

        let steps = LibraryThumbnailSize.steps(windowWidth: env.state.windowWidth)
        let width = LibraryPinchZoom.fingerWidth(
            startWidth: session.startWidth,
            magnification: magnification,
            steps: steps,
            gridWidth: gridWidth
        )
        let previousDrawnWidth = drawnWidth
        let previousDisplayedPointer = session.displayedPointer
        let isReduceMotion = env.reduceMotion
        session.fingerWidth = width
        drawnWidth = isReduceMotion ? laidOutWidth : width
        if isReduceMotion, let activeLayout = hostView.canvas.activeLayout {
            session.displayedPointer = Self.clampedPointer(for: activeLayout, wanted: session.pointer, in: hostView, environment: env)
        } else if !isReduceMotion {
            session.displayedPointer = session.pointer
        }
        let didResetForReduceMotion = isReduceMotion && (
            abs(previousDrawnWidth - laidOutWidth) > 1e-4
            || abs(previousDisplayedPointer.x - session.displayedPointer.x) > 0.5
            || abs(previousDisplayedPointer.y - session.displayedPointer.y) > 0.5
        )

        // Prewarm the destination thumbnail size outward from the anchor once
        // the pinch moves past a ±2% deadband, staying active across 5↔6 tier
        // transitions and deeper compact zoom-out (`6→8→12`) without polluting
        // stationary 1.000x sheets.
        if let targetCompact = LibraryPinchZoom.prewarmTargetCompact(
            activeColumns: activeColumns,
            width: width,
            startWidth: session.startWidth
        ) {
            prewarmThumbnailsIfNeeded(around: session.photoID, compact: targetCompact, environment: env, hostView: hostView)
        } else if prewarmTask != nil {
            cancelPrewarm()
        }

        #if DEBUG
        frameClock.markPhase("changed")
        #endif
        let next: Int
        if isReduceMotion {
            next = LibraryPinchReduceMotionPolicy.stepDuringGesture(
                fingerWidth: width,
                current: activeColumns,
                steps: steps,
                gridWidth: gridWidth
            )
        } else {
            next = LibraryPinchZoom.layoutStep(
                forWidth: width,
                current: activeColumns,
                steps: steps,
                gridWidth: gridWidth
            )
        }
        let didCrossfade = next != activeColumns
        if didCrossfade {
            #if DEBUG
            frameClock.markPhase("crossfade-\(activeColumns)-to-\(next)")
            #endif
            crossfade(to: next, session: &session, in: hostView, environment: env, gridWidth: gridWidth)
            // Once the user genuinely crosses a step boundary, begin quietly
            // dehydrating hidden old cells while fingers are still down so lift
            // needs almost zero teardown work.
            if next != env.state.gridColumns, !session.didPreparePreDehydration {
                preparePreDehydration(session: &session, in: hostView, environment: env, gridWidth: gridWidth)
            }
            self.session = session
        } else {
            self.session = session
            if !isReduceMotion || didResetForReduceMotion || outgoingFade != nil || hostView.canvas.hasPendingVisibleFooters {
                redrawCanvas(in: hostView, session: session, now: CACurrentMediaTime(), renderDeferredFooters: false)
            }
            if hostView.canvas.hasPendingVisibleFooters {
                ensureDisplayLink(on: hostView)
            }
        }

        #if DEBUG
        let scale = drawnWidth / max(laidOutWidth, 1e-6)
        debug.recordScale(scale)
        debug.setScale(scale, force: didCrossfade || didResetForReduceMotion)
        #endif
    }

    func ended(environment env: Environment) {
        self.environment = env
        cancelAbnormalLiftWatchdog()
        guard let session else { return }
        guard let hostView else {
            teardown(state: env.state, detachRecognizer: false)
            return
        }
        let gridWidth = Self.gridWidth(for: env.geometry, environment: env, hostView: hostView)
        guard gridWidth > 0 else {
            finishSettle(in: hostView, environment: env, startBackgroundTail: false)
            return
        }

        let steps = LibraryThumbnailSize.steps(windowWidth: env.state.windowWidth)
        let targetWidth = env.reduceMotion ? session.fingerWidth : drawnWidth
        let rawResting = LibraryPinchZoom.restingStep(forWidth: targetWidth, steps: steps, gridWidth: gridWidth) ?? activeColumns
        let resting = LibraryThumbnailSize.shown(chosen: rawResting, windowWidth: env.state.windowWidth).columns
        let restingWidth = LibraryPinchZoom.photoWidth(columns: resting, gridWidth: gridWidth)

        #if DEBUG
        lastLiftAt = CACurrentMediaTime()
        PinchScaleWatch.watch()
        PinchScaleWatch.drew(scale: drawnWidth / max(laidOutWidth, 1e-6))
        #endif

        var mutableSession = session
        let restingLayout = layout(for: resting, session: &mutableSession, in: hostView, environment: env, gridWidth: gridWidth)
        self.session = mutableSession

        let viewportHeight = max(Double(hostView.bounds.height), Double(env.geometry.size.height), 400)
        let toPointer = Self.clampedPointer(for: restingLayout, wanted: mutableSession.pointer, in: hostView, environment: env)

        let pendingSparser = resting < activeColumns && !env.reduceMotion
        if !pendingSparser, resting != activeColumns {
            crossfade(to: resting, session: &mutableSession, in: hostView, environment: env, gridWidth: gridWidth)
            self.session = mutableSession
            #if DEBUG
            PinchScaleWatch.drew(scale: drawnWidth / max(laidOutWidth, 1e-6))
            #endif
        }

        let realColumns = env.state.gridColumns
        let needsRealCommit = resting != realColumns || mutableSession.leads[resting]?.ifAny != env.state.gridLead
        let needsGateRestore = !needsRealCommit && env.state.hasDehydratedPinchGates
        let needsGlide = !env.reduceMotion && (
            abs(drawnWidth - restingWidth) >= 0.5
            || abs(Double(mutableSession.pointer.x) - Double(toPointer.x)) >= 0.5
            || abs(Double(mutableSession.pointer.y) - Double(toPointer.y)) >= 0.5
            || pendingSparser
        )

        var targetPlaceholderHeights: [String: CGFloat] = [:]
        var targetDefaultPlaceholderHeight: CGFloat = 140
        var visibleIDs: [String] = []
        let initialCommitPhase: CommitPhase

        if needsRealCommit {
            if !mutableSession.didPreparePreDehydration {
                preparePreDehydration(session: &mutableSession, in: hostView, environment: env, gridWidth: gridWidth)
                self.session = mutableSession
            }
            let targetMetrics = Self.placeholderMetrics(
                for: restingLayout,
                snapshot: mutableSession.context.snapshot,
                columns: resting
            )
            targetPlaceholderHeights = targetMetrics.heights
            targetDefaultPlaceholderHeight = targetMetrics.defaultHeight
            // Hydrate ONLY the actual visible viewport before reveal; offscreen
            // prefetch rows finish in the background once the user can interact.
            visibleIDs = Self.viewportItemIDs(
                in: restingLayout,
                snapshot: mutableSession.context.snapshot,
                pointerY: Double(toPointer.y),
                viewportHeight: viewportHeight,
                margin: 8
            )
            initialCommitPhase = env.state.hasHydratedMountedCells
                ? .dehydrating(ticks: 0)
                : .dehydrateOffscreen
        } else if needsGateRestore {
            env.state.pinchPreviewColumns = nil
            visibleIDs = Self.viewportItemIDs(
                in: restingLayout,
                snapshot: mutableSession.context.snapshot,
                pointerY: Double(toPointer.y),
                viewportHeight: viewportHeight,
                margin: 8
            )
            initialCommitPhase = .hydratingVisible(ticks: 0)
        } else {
            env.state.pinchPreviewColumns = nil
            // Calibrate against the real grid's live anchor frame during a
            // same-tier glide so any tiny scroll offset drift aligns cleanly
            // before canvas withdrawal.
            initialCommitPhase = needsGlide ? .calibrateAnchor : .done
        }

        if env.reduceMotion {
            drawnWidth = restingWidth
            mutableSession.displayedPointer = toPointer
            self.session = mutableSession
        }

        let glideDuration: Double = needsGlide ? LibraryPinchCrossfadeCurve.duration : 0
        settle = Settle(
            sourceColumns: realColumns,
            targetColumns: resting,
            targetLayout: restingLayout,
            fromDrawn: env.reduceMotion ? restingWidth : drawnWidth,
            toDrawn: restingWidth,
            fromPointer: env.reduceMotion ? toPointer : mutableSession.pointer,
            toPointer: toPointer,
            startedAt: CACurrentMediaTime(),
            duration: glideDuration,
            pendingSparserCrossfade: pendingSparser,
            commitPhase: initialCommitPhase,
            visibleIDs: visibleIDs,
            visibleIDSet: Set(visibleIDs),
            targetPlaceholderHeights: targetPlaceholderHeights,
            targetDefaultPlaceholderHeight: targetDefaultPlaceholderHeight
        )

        if !needsGlide, case .done = initialCommitPhase, outgoingFade == nil {
            drawnWidth = restingWidth
            #if DEBUG
            PinchScaleWatch.drew(scale: 1.0)
            #endif
            finishSettle(in: hostView, environment: env, startBackgroundTail: false)
            return
        }

        installSettleEventMonitor()
        ensureDisplayLink(on: hostView)
    }

    private static func clampedPointer(
        for layout: LibraryPinchWindowLayout,
        wanted: CGPoint,
        in hostView: NSView,
        environment env: Environment
    ) -> CGPoint {
        let viewportHeight = max(Double(hostView.bounds.height), Double(env.geometry.size.height), 400)
        let visibleTopInset = Self.visibleTopInset(in: hostView, environment: env)
        let clampedY = layout.clampedRestingPointerY(
            wantedY: Double(wanted.y),
            viewportHeight: viewportHeight,
            insetTop: visibleTopInset,
            insetBottom: Double(env.geometry.insets.bottom)
        )
        return CGPoint(x: layout.anchorPoint.x, y: CGFloat(clampedY))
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

        // Start timing at the very entry of `begin()` so context setup, anchor
        // resolution, and initial sheet configuration are honestly measured.
        #if DEBUG
        frameClock.start(on: hostView)
        frameClock.markPhase("begin")
        #endif

        // Pause any leftover background offscreen hydration cleanly; a new pinch
        // will either commit a fresh column count or restore remaining gates.
        backgroundHydration = nil
        lastCrossfadeAt = 0

        // Interrupting an active settle glide anchors directly on what the user
        // currently sees on the canvas and preserves the current visual scale
        // (`drawnWidth`) without jumping back to 1.000.
        if let activeSettle = settle, let existing = session {
            removeSettleEventMonitor()
            stopDisplayLink()
            settle = nil
            outgoingFade = nil

            let currentScale = env.reduceMotion ? 1.0 : (drawnWidth / max(laidOutWidth, 1e-6))
            let startColumns = activeColumns
            let preservedDrawn = env.reduceMotion
                ? LibraryPinchZoom.photoWidth(columns: startColumns, gridWidth: gridWidth)
                : drawnWidth
            let activeLayout = hostView.canvas.activeLayout ?? activeSettle.targetLayout
            let visualAnchor = activeLayout.visualAnchor(
                atViewportPoint: location,
                scale: currentScale,
                pointer: existing.displayedPointer
            ) ?? existing.anchor
            // Where that photo is now, so nothing jumps when the pointer is
            // between photos.
            let held = activeLayout.viewportPoint(of: visualAnchor, scale: currentScale, pointer: existing.displayedPointer) ?? location
            let photoID = Self.photoID(for: visualAnchor, in: snapshot) ?? existing.photoID

            let context = abs(existing.context.gridWidth - gridWidth) > 0.5
                ? existing.context.withGridWidth(gridWidth, renderer: hostView.canvas.renderer)
                : existing.context

            var resumed = Session(
                startColumns: startColumns,
                startWidth: preservedDrawn,
                fingerWidth: preservedDrawn,
                anchor: visualAnchor,
                photoID: photoID,
                pointer: held,
                displayedPointer: held,
                context: context,
                leads: existing.leads.filter { $0.key == startColumns },
                didPreparePreDehydration: existing.didPreparePreDehydration
            )
            let resumedLayout = layout(for: startColumns, session: &resumed, in: hostView, environment: env, gridWidth: gridWidth)
            let preservedScale = env.reduceMotion ? 1.0 : (preservedDrawn / max(resumedLayout.photoWidth, 1e-6))
            if env.reduceMotion {
                resumed.displayedPointer = Self.clampedPointer(for: resumedLayout, wanted: held, in: hostView, environment: env)
            }
            session = resumed
            laidOutWidth = resumedLayout.photoWidth
            drawnWidth = env.reduceMotion ? resumedLayout.photoWidth : preservedDrawn
            env.state.isCanvasPinching = true
            env.state.pinchPreviewColumns = startColumns
            hideDocumentViewIfPossible(environment: env)
            hostView.canvas.begin(layout: resumedLayout, scale: preservedScale, pointer: resumed.displayedPointer, context: resumed.context)
            installSettleEventMonitor()
            armAbnormalLiftWatchdog()
            #if DEBUG
            frameClock.markPhase("begin-resume-\(startColumns)")
            debug.canvasActive = "1"
            debug.recordScale(preservedScale)
            debug.setScale(preservedScale, force: true)
            #endif
            return true
        }

        let startColumns = LibraryThumbnailSize.shown(
            chosen: env.chosenColumns(),
            windowWidth: env.state.windowWidth
        ).columns
        let contentOrigin = Self.contentOrigin(in: hostView, environment: env)
        let contentPoint = CGPoint(
            x: location.x - contentOrigin.x,
            y: location.y - contentOrigin.y
        )

        let resolvedAnchor: LibraryPinchAnchor
        let anchorPhotoID: String
        var calibratedPointer: CGPoint

        if let photo = env.state.marquee.photo(near: contentPoint),
           let indices = env.state.pinchSectionLookup[photo.id] {
            let visibleRect = CGRect(
                x: photo.frame.minX + contentOrigin.x,
                y: photo.frame.minY + contentOrigin.y,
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
        let reminders: [String: LibraryPinchAIReminder]
        let aiEnabled = AISettings.store.object(forKey: AISettings.enabledKey) as? Bool ?? true
        if aiEnabled && !env.noteService.reminders.isEmpty {
            var map: [String: LibraryPinchAIReminder] = [:]
            map.reserveCapacity(env.noteService.reminders.count)
            for entry in env.noteService.reminders.values {
                if map[entry.mediaID] == nil {
                    map[entry.mediaID] = LibraryPinchAIReminder(
                        fixesItself: entry.failure.fixesItself,
                        shortReason: entry.failure.shortReason
                    )
                }
            }
            reminders = map
        } else {
            reminders = [:]
        }

        let backingScale = hostView.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let context = LibraryPinchCanvasContext(
            snapshot: snapshot,
            placeNotesByKey: env.state.placeNotesByKey,
            commentCounts: env.state.commentCounts?.countsByMemoryID ?? [:],
            memoryDrafts: env.state.memoryDrafts,
            selectedIDs: env.selection.selectedItemIDs,
            aiPlaceFixIDs: aiFixIDs,
            notOrganizedReminders: reminders,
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
            fingerWidth: startWidth,
            anchor: resolvedAnchor,
            photoID: anchorPhotoID,
            pointer: calibratedPointer,
            displayedPointer: calibratedPointer,
            context: context
        )
        let startLead = env.state.gridLead.flatMap { $0.columns == startColumns ? $0 : nil }
        newSession.leads[startColumns] = startLead ?? GridLead(sectionID: "", columns: startColumns, blanks: 0)
        let startLayout = layout(for: startColumns, session: &newSession, in: hostView, environment: env, gridWidth: gridWidth)
        // The canvas takes over exactly where the grid is.
        calibratedPointer.x = startLayout.anchorPoint.x
        newSession.pointer = calibratedPointer
        newSession.displayedPointer = calibratedPointer

        session = newSession
        activeColumns = startColumns
        laidOutWidth = startLayout.photoWidth
        drawnWidth = startLayout.photoWidth
        outgoingFade = nil

        env.state.isCanvasPinching = true
        env.state.pinchPreviewColumns = startColumns

        #if DEBUG
        debug.resetScaleRange()
        frameClock.markPhase("begin-\(startColumns)")
        if ProcessInfo.processInfo.arguments.contains("-MomentsUITestPinchSamples") {
            let clip = env.state.marquee.anchorView?.enclosingScrollView?.contentView
            let clipW = clip?.bounds.width ?? -1
            let clipInsetL = clip?.contentInsets.left ?? -1
            let clipInsetR = clip?.contentInsets.right ?? -1
            let originDbg = startLayout.layerOrigin(scale: 1.0, pointer: calibratedPointer)
            debug.geomLog = String(
                format: "begin cols=%d gridW=%.1f vpW=%.1f marqW=%.1f hostW=%.1f clipW=%.1f(L=%.1f,R=%.1f) org=(%.1f,%.1f) loc=(%.1f,%.1f) ptr=(%.1f,%.1f) anc=(%d,%d) ancPt=(%.1f,%.1f) layerOrg=(%.1f,%.1f) topH=%.1f",
                startColumns, gridWidth, startLayout.viewportWidth,
                Double(env.state.marquee.contentWidth), Double(hostView.bounds.width),
                Double(clipW), Double(clipInsetL), Double(clipInsetR),
                Double(contentOrigin.x), Double(contentOrigin.y),
                Double(location.x), Double(location.y),
                Double(calibratedPointer.x), Double(calibratedPointer.y),
                resolvedAnchor.section, resolvedAnchor.item,
                Double(startLayout.anchorPoint.x), Double(startLayout.anchorPoint.y),
                Double(originDbg.x), Double(originDbg.y),
                Double(env.state.peopleStripTopHeight)
            )
        }
        #endif

        hostView.canvas.begin(layout: startLayout, scale: 1.0, pointer: calibratedPointer, context: context)
        hideDocumentViewIfPossible(environment: env)
        installSettleEventMonitor()
        armAbnormalLiftWatchdog()

        #if DEBUG
        debug.canvasActive = "1"
        debug.recordScale(1.0)
        debug.setScale(1.0, force: true)
        #endif
        return true
    }

    private func preparePreDehydration(
        session: inout Session,
        in hostView: LibraryPinchCanvasHost.HostView,
        environment env: Environment,
        gridWidth: Double
    ) {
        let realColumns = env.state.gridColumns
        let oldLayout = layout(for: realColumns, session: &session, in: hostView, environment: env, gridWidth: gridWidth)
        let oldMetrics = Self.placeholderMetrics(
            for: oldLayout,
            snapshot: session.context.snapshot,
            columns: realColumns
        )
        env.state.setPinchPlaceholderHeights(oldMetrics.heights, defaultHeight: oldMetrics.defaultHeight)
        session.didPreparePreDehydration = true
        ensureDisplayLink(on: hostView)
    }

    private func layout(
        for columns: Int,
        session: inout Session,
        in hostView: LibraryPinchCanvasHost.HostView,
        environment env: Environment,
        gridWidth: Double
    ) -> LibraryPinchWindowLayout {
        let key = LayoutCacheKey(columns: columns, widthBucket: Int((gridWidth * 2).rounded()))
        if let cached = session.layoutsByKey[key] {
            return cached
        }
        let viewportHeight = max(Double(env.geometry.size.height), Double(hostView.bounds.height), 400)
        // Visible region plus 1 screen above and below (bounded tile budget so
        // memory and build time stay O(visible) regardless of library size).
        let bufferDistance = max(viewportHeight, 600)
        let context = session.context
        let renderer = hostView.canvas.renderer
        let tileWidth = LibraryPinchZoom.photoWidth(columns: columns, gridWidth: gridWidth)
        let sections = context.snapshot.sections
        if session.leads[columns] == nil, sections.indices.contains(session.anchor.section) {
            session.leads[columns] = LibraryPinchWindowLayout.lead(
                keeping: session.anchor,
                atX: Double(session.pointer.x),
                sectionID: sections[session.anchor.section].id,
                columns: columns,
                gridWidth: gridWidth,
                horizontalInset: Double(PaperMetrics.screenInset)
            )
        }
        let lead = session.leads[columns]?.ifAny.flatMap { lead in
            sections.firstIndex { $0.id == lead.sectionID }.map { (section: $0, blanks: lead.blanks) }
        }
        let built = LibraryPinchWindowLayout.build(
            sections: context.sectionSpecs,
            anchor: session.anchor,
            columns: columns,
            gridWidth: gridWidth,
            horizontalInset: Double(PaperMetrics.screenInset),
            topContentHeight: context.topContentHeight,
            sectionSpacing: LibraryPinchWindowLayout.defaultSectionSpacing,
            lead: lead,
            maxUpDistance: bufferDistance,
            maxDownDistance: bufferDistance,
            maxTiles: 520,
            headerHeight: { sec in
                context.headerHeight(for: sec, renderer: renderer)
            },
            footerHeight: { sec, itemIdx in
                guard columns <= 5, let item = context.item(section: sec, index: itemIdx) else { return 0 }
                return renderer.measureFooterHeight(item: item, width: tileWidth, context: context)
            }
        )
        session.layoutsByKey[key] = built
        return built
    }

    /// What the grid gets with `columns`: as drawn, for where the pinched
    /// photo is now if photos came or went meanwhile.
    private static func lead(for columns: Int, of session: Session, in state: LibraryViewState) -> GridLead? {
        guard let drawn = session.leads[columns] else { return nil }
        guard let now = state.pinchSectionLookup[session.photoID], now.section == session.anchor.section else { return drawn.ifAny }
        return drawn.following(from: session.anchor.item, to: now.item).ifAny
    }

    /// Puts the chapter a pinch left a lead in back at the left once it is
    /// out of sight and the grid is still. A chapter further up whose height
    /// would change waits, or everything on screen would move: one that would
    /// lose a row, and prints, whose rows are as tall as their longest words.
    /// So does a drag that selects, which counts the photos it has passed.
    func dropLeadIfScrolledAway() {
        guard session == nil, settle == nil, let hostView, let env = environment, !env.state.marquee.isPressed, let lead = env.state.gridLead,
              let section = env.state.pinchSnapshot?.sections.firstIndex(where: { $0.id == lead.sectionID }) else { return }
        let originY = Self.contentOrigin(in: hostView, environment: env).y
        let onScreen = env.state.marquee.liveItemIDs.compactMap { id -> Int? in
            guard let frame = env.state.marquee.liveFrame(of: id),
                  frame.maxY + originY > 0, frame.minY + originY < hostView.bounds.height else { return nil }
            return env.state.pinchSectionLookup[id]?.section
        }
        guard let first = onScreen.min(), !onScreen.contains(section) else { return }
        let last = (env.state.gridSections.indices.contains(section) ? env.state.gridSections[section].count : 0) - 1
        let keepsItsHeight = lead.columns > 5 && (last + lead.blanks) / lead.columns == last / lead.columns
        guard first < section || keepsItsHeight else { return }
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { env.state.gridLead = nil }
        env.state.marquee.layoutChanged()
    }

    private func crossfade(
        to nextColumns: Int,
        session: inout Session,
        in hostView: LibraryPinchCanvasHost.HostView,
        environment env: Environment,
        gridWidth: Double
    ) {
        let oldPhotoWidth = laidOutWidth
        let oldDisplayedPointer = session.displayedPointer
        let nextLayout = layout(for: nextColumns, session: &session, in: hostView, environment: env, gridWidth: gridWidth)
        let nextScale: Double
        let oldScale: Double
        let nextPointer: CGPoint
        let outgoingPointer: CGPoint?
        let fadeDuration: Double
        if env.reduceMotion {
            nextScale = 1.0
            oldScale = 1.0
            nextPointer = Self.clampedPointer(for: nextLayout, wanted: session.pointer, in: hostView, environment: env)
            outgoingPointer = oldDisplayedPointer
            fadeDuration = MotionTiming.fadeIn
        } else {
            nextScale = drawnWidth / max(nextLayout.photoWidth, 1e-6)
            oldScale = drawnWidth / max(oldPhotoWidth, 1e-6)
            nextPointer = session.pointer
            outgoingPointer = nil
            fadeDuration = LibraryPinchCrossfadeCurve.duration
        }
        session.displayedPointer = nextPointer

        hostView.canvas.crossfade(
            to: nextLayout,
            activeScale: nextScale,
            outgoingScale: oldScale,
            pointer: nextPointer,
            outgoingPointer: outgoingPointer,
            context: session.context
        )

        activeColumns = nextColumns
        laidOutWidth = nextLayout.photoWidth
        if env.reduceMotion {
            drawnWidth = nextLayout.photoWidth
        }
        let now = CACurrentMediaTime()
        lastCrossfadeAt = now
        outgoingFade = OutgoingFade(
            photoWidth: oldPhotoWidth,
            pointer: outgoingPointer,
            lockedScaleOne: env.reduceMotion,
            startedAt: now,
            duration: fadeDuration
        )
        env.state.pinchPreviewColumns = nextColumns
        #if DEBUG
        PinchCrossfade.count += 1
        debug.recordScale(nextScale)
        debug.recordScale(oldScale)
        #endif
        ensureDisplayLink(on: hostView)
    }

    @discardableResult
    private func redrawCanvas(
        in hostView: LibraryPinchCanvasHost.HostView,
        session: Session,
        now: CFTimeInterval,
        renderDeferredFooters: Bool = true
    ) -> Bool {
        let activeScale = drawnWidth / max(laidOutWidth, 1e-6)
        var outScale: Double? = nil
        var outOpacity: Float = 0
        var outPointer: CGPoint? = nil
        if let fade = outgoingFade {
            let elapsed = now - fade.startedAt
            if LibraryPinchCrossfadeCurve.isDone(elapsed: elapsed, duration: fade.duration) {
                outgoingFade = nil
            } else {
                outScale = fade.lockedScaleOne ? 1.0 : (drawnWidth / max(fade.photoWidth, 1e-6))
                outOpacity = Float(LibraryPinchCrossfadeCurve.outgoingOpacity(elapsed: elapsed, duration: fade.duration))
                outPointer = fade.pointer
            }
        }
        #if DEBUG
        debug.recordScale(activeScale)
        if let outScale { debug.recordScale(outScale) }
        #endif
        return hostView.canvas.update(
            activeScale: activeScale,
            outgoingScale: outScale,
            pointer: session.displayedPointer,
            outgoingPointer: outPointer,
            outgoingOpacity: outOpacity,
            context: session.context,
            renderDeferredFooters: renderDeferredFooters
        )
    }

    // MARK: Immediate post-lift interaction (< 100 ms)

    private func installSettleEventMonitor() {
        guard settleEventMonitor == nil else { return }
        settleEventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .keyDown]
        ) { [weak self] event in
            // Local monitors run on the main thread; return Bool across
            // `MainActor.assumeIsolated` to avoid Swift 6 NSEvent Sendable warnings.
            let consumed = MainActor.assumeIsolated {
                self?.handleSettleInteractionEvent(event) ?? false
            }
            return consumed ? nil : event
        }
    }

    private func removeSettleEventMonitor() {
        if let monitor = settleEventMonitor {
            NSEvent.removeMonitor(monitor)
            settleEventMonitor = nil
        }
    }

    private func installConsumedClickMonitor(eventNumber: Int) {
        removeConsumedClickMonitor()
        let installedAt = CACurrentMediaTime()
        consumedClickMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDragged, .leftMouseUp, .leftMouseDown]
        ) { [weak self] event in
            let type = event.type
            let number = event.eventNumber
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let self else { return false }
                if type == .leftMouseDown || (CACurrentMediaTime() - installedAt) > 1.0 {
                    self.removeConsumedClickMonitor()
                    return false
                }
                if type == .leftMouseUp {
                    self.removeConsumedClickMonitor()
                    return true
                }
                return type == .leftMouseDragged && number == eventNumber
            }
            return consumed ? nil : event
        }
    }

    private func removeConsumedClickMonitor() {
        if let monitor = consumedClickMonitor {
            NSEvent.removeMonitor(monitor)
            consumedClickMonitor = nil
        }
    }

    /// Returns `true` when the event was handled directly and should be
    /// consumed, `false` to pass the event through unchanged.
    private func handleSettleInteractionEvent(_ event: NSEvent) -> Bool {
        guard let hostView, let env = environment else { return false }
        guard let window = hostView.window, event.window === window else { return false }

        // While a pinch session is active (or if an abnormal trackpad lift
        // dropped `.ended`), ignore `.scrollWheel` noise from simultaneous
        // two-finger motion, but let any mouse click or keypress cleanly end
        // and flush the pinch immediately so the canvas never locks the grid.
        var preResolvedHitPhotoID: String? = nil
        if settle == nil {
            guard let activeSession = session else { return false }
            guard event.type != .scrollWheel else { return false }
            if event.type != .keyDown {
                let localPoint = hostView.convert(event.locationInWindow, from: nil)
                guard hostView.bounds.contains(localPoint) else {
                    handleGestureCancelledIfNeeded(environment: env)
                    return false
                }
                // Hit-test against the currently visible canvas layout BEFORE
                // `ended()` can switch tiers (e.g. Reduce Motion hysteresis band).
                if event.type == .leftMouseDown, let activeLayout = hostView.canvas.activeLayout {
                    let currentScale = drawnWidth / max(laidOutWidth, 1e-6)
                    if let hitTile = activeLayout.tile(
                        atViewportPoint: localPoint,
                        scale: currentScale,
                        pointer: activeSession.displayedPointer
                    ) {
                        preResolvedHitPhotoID = Self.photoID(
                            for: LibraryPinchAnchor(section: hitTile.section, item: hitTile.item, fraction: .zero),
                            in: activeSession.context.snapshot
                        )
                    }
                }
            }
            pinchRecognizer?.cancelIfActive()
            cancelAbnormalLiftWatchdog()
            ended(environment: env)
            guard settle != nil else { return false }
        }

        guard let currentSettle = settle, let currentSession = session else { return false }

        if event.type == .scrollWheel {
            guard LibraryPinchScrollFilter.shouldInterruptSettle(
                phase: event.phase,
                momentumPhase: event.momentumPhase,
                deltaX: event.scrollingDeltaX,
                deltaY: event.scrollingDeltaY
            ) else { return false }
        }

        var hitPhotoID: String? = preResolvedHitPhotoID
        if event.type != .keyDown {
            let localPoint = hostView.convert(event.locationInWindow, from: nil)
            guard hostView.bounds.contains(localPoint) else { return false }
            if event.type == .leftMouseDown, hitPhotoID == nil {
                let activeLayout = hostView.canvas.activeLayout ?? currentSettle.targetLayout
                let currentScale = drawnWidth / max(laidOutWidth, 1e-6)
                if let hitTile = activeLayout.tile(
                    clickedAt: localPoint,
                    scale: currentScale,
                    pointer: currentSession.displayedPointer,
                    resting: currentSettle.targetLayout,
                    restingPointer: currentSettle.toPointer
                ) {
                    hitPhotoID = Self.photoID(for: LibraryPinchAnchor(section: hitTile.section, item: hitTile.item, fraction: .zero), in: currentSession.context.snapshot)
                }
            }
        }

        let tInterruptStart = CACurrentMediaTime()
        let willHandleClickDirectly = event.type == .leftMouseDown && hitPhotoID != nil
        let didMutateGrid = interruptSettleForImmediateInteraction(
            in: hostView,
            environment: env,
            skipFinalWindowLayout: willHandleClickDirectly
        )

        // When interrupting an active settle glide on `leftMouseDown`, apply the
        // click directly to the visually hit photo and consume this mouseDown so
        // SwiftUI's deferred display-cycle swap / unhidden document view never
        // swallows the tap or clears selection via the background marquee view.
        if event.type == .leftMouseDown, let photoID = hitPhotoID {
            if NSApp.keyWindow?.firstResponder is NSTextView {
                NSApp.keyWindow?.makeFirstResponder(nil)
            }
            if event.clickCount >= 2 {
                env.selection.select(photoID)
                env.selection.anchorItemID = photoID
                env.selection.openViewer(photoID, in: env.state.viewerItemIDs)
            } else {
                let flags = event.modifierFlags
                env.selection.click(
                    photoID,
                    command: flags.contains(.command),
                    shift: flags.contains(.shift),
                    order: env.state.orderedItemIDs
                )
            }
            #if DEBUG
            let now = CACurrentMediaTime()
            let elapsedMs = (now - tInterruptStart) * 1000
            let fromLiftMs = lastLiftAt > 0 ? (now - lastLiftAt) * 1000 : -1
            let payload = String(format: "hit=%@ mutated=%d elapsed=%.1f fromLift=%.1f sel=%d", photoID, didMutateGrid ? 1 : 0, elapsedMs, fromLiftMs, env.selection.selectedItemIDs.count)
            debug.geomLog = "interact " + payload
            if ProcessInfo.processInfo.arguments.contains("-MomentsUITestGestures") {
                DistributedNotificationCenter.default().postNotificationName(
                    Notification.Name("moments.uitest.click.done"),
                    object: payload,
                    userInfo: nil,
                    deliverImmediately: true
                )
            }
            #endif
            installConsumedClickMonitor(eventNumber: event.eventNumber)
            return true
        }
        #if DEBUG
        let now = CACurrentMediaTime()
        let elapsedMs = (now - tInterruptStart) * 1000
        let fromLiftMs = lastLiftAt > 0 ? (now - lastLiftAt) * 1000 : -1
        let payload = String(format: "hit=nil type=%d mutated=%d elapsed=%.1f fromLift=%.1f sel=%d", event.type.rawValue, didMutateGrid ? 1 : 0, elapsedMs, fromLiftMs, env.selection.selectedItemIDs.count)
        debug.geomLog = "interact " + payload
        if event.type == .leftMouseDown, ProcessInfo.processInfo.arguments.contains("-MomentsUITestGestures") {
            DistributedNotificationCenter.default().postNotificationName(
                Notification.Name("moments.uitest.click.done"),
                object: payload,
                userInfo: nil,
                deliverImmediately: true
            )
        }
        #endif
        return false
    }

    /// Synchronously finishes the visible viewport commit, reveals the real
    /// `LazyVGrid`, withdraws the canvas, and flushes AppKit layout BEFORE the
    /// incoming mouse/scroll/key event is hit-tested, ensuring immediate
    /// interactivity within < 100 ms of lifting fingers. Returns true if the
    /// grid needed synchronous column or placeholder hydration mutations.
    @discardableResult
    private func interruptSettleForImmediateInteraction(
        in hostView: LibraryPinchCanvasHost.HostView,
        environment env: Environment,
        skipFinalWindowLayout: Bool = false
    ) -> Bool {
        removeSettleEventMonitor()
        guard let currentSettle = settle, let currentSession = session else { return false }
        let gridWidth = Self.gridWidth(for: env.geometry, environment: env, hostView: hostView)
        var mutated = false

        var instant = Transaction()
        instant.disablesAnimations = true

        let commitChosen: () -> Void = {
            if skipFinalWindowLayout {
                env.setChosenColumns(currentSettle.targetColumns)
                let persist = env.persistChosenColumns
                let state = env.state
                let cols = currentSettle.targetColumns
                DispatchQueue.main.async {
                    if state.chosenGridColumns == cols {
                        persist(cols)
                    }
                }
            } else {
                env.persistChosenColumns(currentSettle.targetColumns)
            }
        }

        switch currentSettle.commitPhase {
        case .dehydrating, .dehydrateOffscreen:
            mutated = true
            env.state.setAllPinchGates(hydrated: false)
            env.state.setPinchPlaceholderHeights(
                currentSettle.targetPlaceholderHeights,
                defaultHeight: currentSettle.targetDefaultPlaceholderHeight
            )
            withTransaction(instant) {
                env.state.setGrid(columns: currentSettle.targetColumns, lead: Self.lead(for: currentSettle.targetColumns, of: currentSession, in: env.state))
                commitChosen()
                env.state.pinchPreviewColumns = nil
            }
            env.state.marquee.layoutChanged()
        case .recolumn:
            mutated = true
            env.state.setPinchPlaceholderHeights(
                currentSettle.targetPlaceholderHeights,
                defaultHeight: currentSettle.targetDefaultPlaceholderHeight
            )
            withTransaction(instant) {
                env.state.setGrid(columns: currentSettle.targetColumns, lead: Self.lead(for: currentSettle.targetColumns, of: currentSession, in: env.state))
                commitChosen()
                env.state.pinchPreviewColumns = nil
            }
            env.state.marquee.layoutChanged()
        case .initialScroll, .persistColumns:
            mutated = true
            withTransaction(instant) {
                commitChosen()
                env.state.pinchPreviewColumns = nil
            }
        case .hydratingVisible:
            mutated = true
            commitChosen()
        case .lockScroll, .calibrateAnchor, .drawCalibrated, .writeDefaults:
            commitChosen()
        case .readyToReveal, .done:
            break
        }

        // Hydrate visible viewport cells immediately (and flush any remaining
        // offscreen gates into the background tail so this click stays < 100 ms).
        if !skipFinalWindowLayout {
            let scrollView = env.state.marquee.anchorView?.enclosingScrollView
            scrollView?.layoutSubtreeIfNeeded()
        }
        if env.state.hydrateMountedPlaceholders(matching: currentSettle.visibleIDSet) > 0 {
            mutated = true
        }
        if !env.state.pinchMountedPlaceholders.isEmpty, env.state.pinchMountedPlaceholders.count <= 24 {
            env.state.setAllPinchGates(hydrated: true)
            mutated = true
        }
        if gridWidth > 0 {
            withTransaction(instant) {
                scrollToAnchor(
                    columns: currentSettle.targetColumns,
                    photoID: currentSession.photoID,
                    anchor: currentSession.anchor,
                    fractionY: Double(currentSession.anchor.fraction.y),
                    pointerY: Double(currentSettle.toPointer.y),
                    in: hostView,
                    environment: env,
                    gridWidth: gridWidth
                )
            }
        }

        drawnWidth = currentSettle.toDrawn
        let targetCols = currentSettle.targetColumns
        finishSettle(in: hostView, environment: env, startBackgroundTail: true, backgroundColumns: targetCols)
        if !skipFinalWindowLayout {
            hostView.window?.layoutIfNeeded()
        }
        return mutated
    }

    // MARK: Display link tick (crossfade + pre-dehydrate + settle + background tail)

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

        // Mode A: Post-reveal background hydration of offscreen prefetch cells
        // (canvas is already gone and the real grid is 100% interactive).
        if session == nil && settle == nil {
            tickBackgroundHydration(environment: env)
            return
        }

        // Mode B: Active pinch (fingers still down): advance outgoing crossfade,
        // finish deferred print footers, and quietly pre-dehydrate 1 hidden old
        // cell per cool non-crossfade tick once a step boundary is crossed.
        if settle == nil {
            guard let session else {
                stopDisplayLink()
                return
            }
            let hadFade = outgoingFade != nil
            var didRenderFooter = false
            if hadFade || hostView.canvas.hasPendingVisibleFooters {
                didRenderFooter = redrawCanvas(in: hostView, session: session, now: now, renderDeferredFooters: true)
            }
            var didPreDehydrate = false
            if session.didPreparePreDehydration
                && outgoingFade == nil
                && !hostView.canvas.hasPendingVisibleFooters
                && !didRenderFooter
                && (now - lastCrossfadeAt) > 0.035 {
                if env.state.dehydrateNextMountedCells(maxCells: 1) > 0 {
                    #if DEBUG
                    frameClock.markPhase("pre-dehydrate")
                    #endif
                    didPreDehydrate = true
                }
            }
            if outgoingFade == nil && !hostView.canvas.hasPendingVisibleFooters && !didPreDehydrate {
                stopDisplayLink()
            }
            return
        }

        // Mode C: Settling after finger lift: advance visible-first commit + glide.
        guard var currentSettle = settle, var currentSession = session else {
            finishSettle(in: hostView, environment: env, startBackgroundTail: false)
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

        // 2. Advance ONE lightweight commit step behind the opaque canvas.
        if !runSparserCrossfadeThisTick {
            switch currentSettle.commitPhase {
            case .dehydrating(let ticks):
                let batch = currentSettle.sourceColumns > 5 ? 3 : 1
                let flipped = ticks < LibraryViewState.maxPinchHydrationTicks
                    ? env.state.dehydrateNextMountedCells(maxCells: batch)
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
                var instant = Transaction()
                instant.disablesAnimations = true
                withTransaction(instant) {
                    env.state.setGrid(columns: currentSettle.targetColumns, lead: Self.lead(for: currentSettle.targetColumns, of: currentSession, in: env.state))
                }
                env.state.marquee.layoutChanged()
                currentSettle.commitPhase = .initialScroll
            case .initialScroll:
                #if DEBUG
                frameClock.markPhase("init-scroll-\(currentSettle.targetColumns)")
                #endif
                let gridWidth = Self.gridWidth(for: env.geometry, environment: env, hostView: hostView)
                if gridWidth > 0 {
                    var instant = Transaction()
                    instant.disablesAnimations = true
                    withTransaction(instant) {
                        scrollToAnchor(
                            columns: currentSettle.targetColumns,
                            photoID: currentSession.photoID,
                            anchor: currentSession.anchor,
                            fractionY: Double(currentSession.anchor.fraction.y),
                            pointerY: Double(currentSettle.toPointer.y),
                            in: hostView,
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
                currentSettle.commitPhase = .hydratingVisible(ticks: 0)
            case .hydratingVisible(let ticks):
                // Hydrate ONLY mounted placeholders intersecting the visible
                // viewport with per-item collision-free gates: keep the first
                // two ticks after `init-scroll` at 1 cell while the settle
                // glide is launching, then step 2 compact cells (or 1 print
                // cell) per tick inside the 16.7 / 33 ms budget.
                let batch = (currentSettle.targetColumns > 5 && ticks >= 2) ? 2 : 1
                let flipped = ticks < LibraryViewState.maxPinchHydrationTicks
                    ? env.state.hydrateNextMountedPlaceholders(
                        maxCells: batch,
                        allowedIDs: currentSettle.visibleIDSet,
                        priorityOrder: currentSettle.visibleIDs
                    )
                    : 0
                if flipped > 0 {
                    #if DEBUG
                    frameClock.markPhase("hydrate-vis-\(currentSettle.targetColumns)-\(ticks)")
                    #endif
                    currentSettle.commitPhase = .hydratingVisible(ticks: ticks + 1)
                } else {
                    currentSettle.commitPhase = .lockScroll
                }
            case .lockScroll:
                #if DEBUG
                frameClock.markPhase("lock-scroll-\(currentSettle.targetColumns)")
                #endif
                let gridWidth = Self.gridWidth(for: env.geometry, environment: env, hostView: hostView)
                if gridWidth > 0 {
                    var instant = Transaction()
                    instant.disablesAnimations = true
                    withTransaction(instant) {
                        scrollToAnchor(
                            columns: currentSettle.targetColumns,
                            photoID: currentSession.photoID,
                            anchor: currentSession.anchor,
                            fractionY: Double(currentSession.anchor.fraction.y),
                            pointerY: Double(currentSettle.toPointer.y),
                            in: hostView,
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
                let liveID = resolveLivePhotoID(preferred: currentSession.photoID, anchor: currentSession.anchor, environment: env)
                if let liveID, let liveFrame = env.state.marquee.liveFrame(of: liveID) {
                    let origin = Self.contentOrigin(in: hostView, environment: env)
                    let realViewportY = Double(liveFrame.minY + origin.y)
                        + Double(currentSession.anchor.fraction.y) * Double(liveFrame.height)
                    if realViewportY.isFinite, abs(realViewportY - Double(currentSettle.toPointer.y)) > 0.5 {
                        currentSettle.toPointer.y = CGFloat(realViewportY)
                        currentSettle.didDrawRestingFrame = false
                        currentSettle.commitPhase = .drawCalibrated
                    } else {
                        currentSettle.commitPhase = .writeDefaults
                    }
                } else {
                    currentSettle.commitPhase = .writeDefaults
                }
            case .drawCalibrated:
                // Allow one display tick for the calibrated canvas position to
                // present before writing UserDefaults and withdrawing the canvas.
                currentSettle.commitPhase = .writeDefaults
            case .writeDefaults:
                // Wait for the settle glide and crossfade to finish before
                // broadcasting `UserDefaults.didChangeNotification`, then
                // separate canvas withdrawal onto the next vSync frame so
                // notification observers never stack with `canvas.end()`.
                if glideDone && outgoingFade == nil && !hostView.canvas.hasPendingVisibleFooters {
                    #if DEBUG
                    frameClock.markPhase("write-defaults-\(currentSettle.targetColumns)")
                    #endif
                    env.persistChosenColumns(currentSettle.targetColumns)
                    currentSettle.commitPhase = .readyToReveal
                }
            case .readyToReveal:
                currentSettle.commitPhase = .done
            case .done:
                break
            }
        }

        // 3. Advance the settle glide & crossfade smoothly; once the canvas
        //    has reached its resting frame with no active crossfade or pending
        //    visible footers, skip redundant Core Animation commits.
        let eased = 1 - (1 - rawT) * (1 - rawT)
        if env.reduceMotion {
            drawnWidth = laidOutWidth
            currentSession.pointer = currentSettle.toPointer
            currentSession.displayedPointer = currentSettle.toPointer
        } else {
            drawnWidth = currentSettle.fromDrawn + (currentSettle.toDrawn - currentSettle.fromDrawn) * eased
            currentSession.pointer = CGPoint(
                x: currentSettle.fromPointer.x + (currentSettle.toPointer.x - currentSettle.fromPointer.x) * eased,
                y: currentSettle.fromPointer.y + (currentSettle.toPointer.y - currentSettle.fromPointer.y) * eased
            )
            currentSession.displayedPointer = currentSession.pointer
        }

        if runSparserCrossfadeThisTick {
            currentSettle.didPerformSparserCrossfade = true
            currentSettle.didDrawRestingFrame = false
            drawnWidth = currentSettle.toDrawn
            let gridWidth = Self.gridWidth(for: env.geometry, environment: env, hostView: hostView)
            #if DEBUG
            frameClock.markPhase("sparser-crossfade-\(currentSettle.targetColumns)")
            #endif
            crossfade(to: currentSettle.targetColumns, session: &currentSession, in: hostView, environment: env, gridWidth: gridWidth)
            #if DEBUG
            PinchScaleWatch.drew(scale: 1.0)
            #endif
        } else if !glideDone || outgoingFade != nil || hostView.canvas.hasPendingVisibleFooters || !currentSettle.didDrawRestingFrame {
            #if DEBUG
            PinchScaleWatch.drew(scale: drawnWidth / max(laidOutWidth, 1e-6))
            #endif
            redrawCanvas(in: hostView, session: currentSession, now: now)
            if glideDone && outgoingFade == nil && !hostView.canvas.hasPendingVisibleFooters {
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
        let fadeReady = outgoingFade == nil && !hostView.canvas.hasPendingVisibleFooters

        if glideDone && commitReady && fadeReady {
            finishSettle(
                in: hostView,
                environment: env,
                startBackgroundTail: true,
                backgroundColumns: currentSettle.targetColumns
            )
        }
    }

    private func tickBackgroundHydration(environment env: Environment) {
        guard var bg = backgroundHydration else {
            stopDisplayLink()
            return
        }
        let batch = bg.accelerated
            ? (bg.targetColumns > 5 ? 4 : 1)
            : (bg.targetColumns > 5 ? 2 : 1)
        let flipped = bg.ticks < LibraryViewState.maxPinchHydrationTicks
            ? env.state.hydrateNextMountedPlaceholders(maxCells: batch, allowedIDs: nil, priorityOrder: [])
            : 0
        if flipped > 0 {
            #if DEBUG
            frameClock.markPhase("bg-hydrate-\(bg.targetColumns)-\(bg.ticks)")
            #endif
            bg.ticks += 1
            backgroundHydration = bg
        } else {
            finishBackgroundHydrationImmediately(environment: env)
        }
    }

    private func finishBackgroundHydrationImmediately(environment env: Environment) {
        env.state.setAllPinchGates(hydrated: true)
        env.state.clearPinchPlaceholderHeights()
        backgroundHydration = nil
        if session == nil && settle == nil {
            stopDisplayLink()
        }
    }

    private func finishSettle(
        in hostView: LibraryPinchCanvasHost.HostView,
        environment env: Environment,
        startBackgroundTail: Bool,
        backgroundColumns: Int = LibraryThumbnailSize.defaultColumns
    ) {
        removeSettleEventMonitor()
        cancelAbnormalLiftWatchdog()
        cancelPrewarm()

        #if DEBUG
        frameClock.markPhase("reveal")
        #endif

        env.state.pinchPreviewColumns = nil
        env.state.isCanvasPinching = false

        restoreHiddenDocumentView()
        hostView.canvas.end()

        session = nil
        settle = nil
        outgoingFade = nil
        drawnWidth = laidOutWidth

        if startBackgroundTail && hostView.window != nil && env.state.hasDehydratedPinchGates {
            backgroundHydration = BackgroundHydration(targetColumns: backgroundColumns)
            ensureDisplayLink(on: hostView)
        } else {
            env.state.setAllPinchGates(hydrated: true)
            env.state.clearPinchPlaceholderHeights()
            backgroundHydration = nil
            stopDisplayLink()
        }

        #if DEBUG
        debug.canvasActive = "0"
        debug.setScale(1.0, force: true)
        debug.publishScaleRange()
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

    private func resolveLivePhotoID(
        preferred: String,
        anchor: LibraryPinchAnchor,
        environment env: Environment
    ) -> String? {
        if env.state.pinchSectionLookup[preferred] != nil {
            return preferred
        }
        let sections = env.state.gridSections
        if sections.indices.contains(anchor.section) {
            let ids = sections[anchor.section]
            if !ids.isEmpty {
                return ids[min(max(anchor.item, 0), ids.count - 1)]
            }
        }
        return env.state.orderedItemIDs.first
    }

    private func scrollToAnchor(
        columns: Int,
        photoID: String,
        anchor: LibraryPinchAnchor,
        fractionY: Double,
        pointerY: Double,
        in hostView: NSView,
        environment env: Environment,
        gridWidth: Double
    ) {
        let topInset = Self.visibleTopInset(in: hostView, environment: env)
        let hostHeight = hostView.bounds.height > 1 ? Double(hostView.bounds.height) : Double(env.geometry.size.height)
        let viewport = hostHeight - topInset - Double(env.geometry.insets.bottom)
        guard viewport > 0, gridWidth > 0,
              let targetID = resolveLivePhotoID(preferred: photoID, anchor: anchor, environment: env) else { return }
        let height = LibraryPinchZoom.thumbnailHeight(columns: columns, gridWidth: gridWidth)
        let y = LibraryPinchZoom.scrollAnchorY(
            pointerY: pointerY - topInset,
            viewportHeight: viewport,
            photoHeight: height,
            fractionInPhoto: fractionY
        )
        env.scrollTo(targetID, UnitPoint(x: 0.5, y: y))
    }

    private func prewarmThumbnailsIfNeeded(
        around anchorID: String,
        compact: Bool,
        environment env: Environment,
        hostView: LibraryPinchCanvasHost.HostView
    ) {
        if prewarmTask != nil, prewarmTargetCompact == compact { return }
        cancelPrewarm()
        let ordered = env.state.orderedItemIDs
        guard !ordered.isEmpty else { return }
        let center = ordered.firstIndex(of: anchorID) ?? 0
        let count = compact ? 24 : 12
        let start = max(0, center - count / 2)
        let end = min(ordered.count, start + count)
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
        prewarmTargetCompact = compact
        let w = compact ? 280 : 560
        let h = compact ? 280 : 420
        prewarmTask = ThumbnailCache.shared.prewarm(sources, width: w, height: h) { [weak hostView] id, image in
            hostView?.canvas.refreshThumbnail(itemID: id, image: image, isCompactImage: compact)
        }
    }

    private func cancelPrewarm() {
        prewarmTask?.cancel()
        prewarmTask = nil
        prewarmTargetCompact = nil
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

    /// Exact inner scroll viewport width (excluding sidebar safe-area underlap
    /// on macOS 26/27 `NavigationSplitView` and excluding any classic vertical
    /// scroller) matching `LazyVGrid`'s horizontal layout width to 0 px.
    private static func contentViewportWidth(
        for geometry: LibraryPinch.ScrollReading,
        environment env: Environment,
        hostView: NSView
    ) -> Double {
        let hostW = Double(hostView.bounds.width)
        let marqueeW = Double(env.state.marquee.contentWidth)
        if marqueeW > 1, (hostW <= 1 || abs(marqueeW - hostW) <= 28) {
            return marqueeW
        }
        if let clip = env.state.marquee.anchorView?.enclosingScrollView?.contentView {
            let visibleClipW = Double(clip.bounds.width - clip.contentInsets.left - clip.contentInsets.right)
            if visibleClipW > 1, (hostW <= 1 || abs(visibleClipW - hostW) <= 28) {
                return visibleClipW
            }
        }
        if geometry.size.width > 1, (hostW <= 1 || abs(Double(geometry.size.width) - hostW) <= 28) {
            return Double(geometry.size.width)
        }
        return hostW > 1 ? hostW : max(marqueeW, Double(geometry.size.width))
    }

    private static func gridWidth(
        for geometry: LibraryPinch.ScrollReading,
        environment env: Environment,
        hostView: NSView
    ) -> Double {
        contentViewportWidth(for: geometry, environment: env, hostView: hostView) - 2 * Double(PaperMetrics.screenInset)
    }

    /// Top-leading origin of `LibraryMarquee.space` (scroll content) expressed
    /// in `hostView`'s flipped coordinate space, automatically accounting for
    /// scroll offset, toolbar safe-area insets, and sidebar splits.
    private static func contentOrigin(in hostView: NSView, environment env: Environment) -> CGPoint {
        if let anchorView = env.state.marquee.anchorView, anchorView.window === hostView.window {
            let topLeftInAnchor = anchorView.isFlipped
                ? CGPoint.zero
                : CGPoint(x: 0, y: anchorView.bounds.height)
            return hostView.convert(topLeftInAnchor, from: anchorView)
        }
        return CGPoint(
            x: -env.geometry.offset.x,
            y: -(env.geometry.offset.y + env.geometry.insets.top)
        )
    }

    /// Distance from `hostView`'s top edge (`y = 0`) to the top of the scroll
    /// view's visible content area (`0` when `hostView` already starts below
    /// the toolbar safe area, or `insets.top` if it extends underneath it).
    private static func visibleTopInset(in hostView: NSView, environment env: Environment) -> Double {
        if let clip = env.state.marquee.anchorView?.enclosingScrollView?.contentView,
           clip.window === hostView.window {
            let clipVisibleTop = clip.isFlipped
                ? CGPoint(x: 0, y: clip.bounds.minY + clip.contentInsets.top)
                : CGPoint(x: 0, y: clip.bounds.maxY - clip.contentInsets.top)
            let inHost = hostView.convert(clipVisibleTop, from: clip)
            return max(0, Double(inHost.y))
        }
        return 0
    }

    private static func photoID(for anchor: LibraryPinchAnchor, in snapshot: LibraryPinchSnapshot) -> String? {
        guard snapshot.sections.indices.contains(anchor.section) else { return nil }
        let ids = snapshot.sections[anchor.section].itemIDs
        guard ids.indices.contains(anchor.item) else { return nil }
        return ids[anchor.item]
    }

    private final class RecognizerDelegate: NSObject, NSGestureRecognizerDelegate {
        weak var driver: LibraryPinchDriver?

        init(driver: LibraryPinchDriver) {
            self.driver = driver
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: NSGestureRecognizer) -> Bool {
            MainActor.assumeIsolated { driver?.canBeginPinchGesture() ?? false }
        }

        func gestureRecognizer(
            _ gestureRecognizer: NSGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: NSGestureRecognizer
        ) -> Bool {
            true
        }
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
    var scaleRange: String = "1.000 1.000"
    var report: String = "0 0.0 0.0 nan 0"
    var geomLog: String = ""
    var canvasActive: String = "0"
    @ObservationIgnored private var lastPublishedScale: Double = 1.0
    @ObservationIgnored private var sessionMinScale: Double = 1.0
    @ObservationIgnored private var sessionMaxScale: Double = 1.0

    func setScale(_ scale: Double, force: Bool = false) {
        guard force || abs(scale - lastPublishedScale) >= 0.005 else { return }
        lastPublishedScale = scale
        let formatted = String(format: "%.3f", scale)
        if scaleText != formatted {
            scaleText = formatted
        }
    }

    func resetScaleRange() {
        sessionMinScale = 1.0
        sessionMaxScale = 1.0
        if scaleRange != "1.000 1.000" {
            scaleRange = "1.000 1.000"
        }
    }

    func recordScale(_ scale: Double) {
        guard scale.isFinite else { return }
        if scale < sessionMinScale { sessionMinScale = scale }
        if scale > sessionMaxScale { sessionMaxScale = scale }
    }

    func publishScaleRange() {
        let formatted = String(format: "%.3f %.3f", sessionMinScale, sessionMaxScale)
        if scaleRange != formatted {
            scaleRange = formatted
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
            Text(verbatim: debug.scaleRange)
                .font(.system(size: 1)) // design-allow: font-size 给测试读的隐形文字
                .foregroundStyle(.clear)
                .allowsHitTesting(false)
                .accessibilityValue(debug.scaleRange)
                .accessibilityIdentifier("debug.libraryPinchScaleRange")
            Text(verbatim: debug.report)
                .font(.system(size: 1)) // design-allow: font-size 给测试读的隐形文字
                .foregroundStyle(.clear)
                .allowsHitTesting(false)
                .accessibilityValue(debug.report)
                .accessibilityIdentifier("debug.libraryPinchFrames")
            Text(verbatim: debug.geomLog)
                .font(.system(size: 1)) // design-allow: font-size 给测试读的隐形文字
                .foregroundStyle(.clear)
                .allowsHitTesting(false)
                .accessibilityValue(debug.geomLog)
                .accessibilityIdentifier("debug.libraryPinchGeom")
            Text(verbatim: debug.canvasActive)
                .font(.system(size: 1)) // design-allow: font-size 给测试读的隐形文字
                .foregroundStyle(.clear)
                .allowsHitTesting(false)
                .accessibilityValue(debug.canvasActive)
                .accessibilityIdentifier("debug.libraryPinchActive")
        }
    }
}
#endif

/// Tracks step crossfades for debug instrumentation and tests.
@MainActor
enum PinchCrossfade {
    #if DEBUG
    static var count = 0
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
        let startTime = CACurrentMediaTime()
        last = startTime
        longest = 0
        lastStep = startTime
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
