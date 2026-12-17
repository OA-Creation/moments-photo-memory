import AppKit
import MomentsCore
import QuartzCore
import SwiftUI

/// Appearance-aware styling for the Mac photo viewer's native HUD blur backdrop
/// and floating card chrome, matching `Paper`'s light warm-paper palette and
/// dark "paper at night" palette.
struct ViewerBackdropStyle: Equatable {
    let colorScheme: ColorScheme
    let appearanceName: NSAppearance.Name
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode
    let state: NSVisualEffectView.State

    let tintCanvasColor: Color
    let tintCanvasOpacity: Double
    let tintShadowColor: Color
    let tintShadowOpacity: Double

    let reducedTransparencyBaseColor: Color
    let reducedTransparencyBaseOpacity: Double
    let reducedTransparencyShadowOpacity: Double

    let cardCornerRadius: CGFloat
    let cardBorderColor: Color
    let cardBorderOpacity: Double

    let cardFillComponents: RGBAComponents
    let cardShadowComponents: RGBAComponents
    let cardShadowOpacity: Float
    let cardShadowRadius: CGFloat
    /// Core Animation shadow offset (Quartz bottom-up Y on macOS).
    let cardShadowOffset: CGSize

    struct RGBAComponents: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        var cgColor: CGColor {
            CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
        }
    }

    var cardFillColor: CGColor { cardFillComponents.cgColor }
    var cardShadowColor: CGColor { cardShadowComponents.cgColor }

    /// Exact "paper at night" dark values from `Paper.swift` / `docs/design/ui.md`,
    /// kept here because `Paper.pair` resolves to the light value on macOS.
    private static let darkCanvas = Color(red: 0.122, green: 0.102, blue: 0.090)
    private static let darkInk = Color(red: 0.941, green: 0.898, blue: 0.855)
    private static let darkShadow = Color(red: 0.000, green: 0.000, blue: 0.000)

    static func resolved(for colorScheme: ColorScheme) -> ViewerBackdropStyle {
        switch colorScheme {
        case .dark:
            return ViewerBackdropStyle(
                colorScheme: .dark,
                appearanceName: .darkAqua,
                material: .hudWindow,
                blendingMode: .withinWindow,
                state: .active,
                tintCanvasColor: darkCanvas,
                tintCanvasOpacity: 0.42,
                tintShadowColor: darkShadow,
                tintShadowOpacity: 0.28,
                reducedTransparencyBaseColor: darkCanvas,
                reducedTransparencyBaseOpacity: 0.95,
                reducedTransparencyShadowOpacity: 0.20,
                cardCornerRadius: PaperRadius.panel,
                cardBorderColor: darkInk,
                cardBorderOpacity: 0.10,
                cardFillComponents: RGBAComponents(red: 0.122, green: 0.102, blue: 0.090, alpha: 1),
                cardShadowComponents: RGBAComponents(red: 0, green: 0, blue: 0, alpha: 1),
                cardShadowOpacity: 0.48,
                cardShadowRadius: 28,
                cardShadowOffset: CGSize(width: 0, height: -10)
            )
        case .light:
            fallthrough
        @unknown default:
            return ViewerBackdropStyle(
                colorScheme: .light,
                appearanceName: .aqua,
                material: .hudWindow,
                blendingMode: .withinWindow,
                state: .active,
                tintCanvasColor: Paper.canvas,
                tintCanvasOpacity: 0.32,
                tintShadowColor: Paper.shadow,
                tintShadowOpacity: 0.10,
                reducedTransparencyBaseColor: Paper.well,
                reducedTransparencyBaseOpacity: 0.94,
                reducedTransparencyShadowOpacity: 0.08,
                cardCornerRadius: PaperRadius.panel,
                cardBorderColor: Paper.shadow,
                cardBorderOpacity: 0.10,
                cardFillComponents: RGBAComponents(red: 0.984, green: 0.945, blue: 0.918, alpha: 1),
                cardShadowComponents: RGBAComponents(red: 0.227, green: 0.165, blue: 0.141, alpha: 1),
                cardShadowOpacity: 0.20,
                cardShadowRadius: 24,
                cardShadowOffset: CGSize(width: 0, height: -8)
            )
        }
    }
}

/// Full-window native HUD blur backdrop behind the floating `PhotoViewer` card.
///
/// Uses `NSVisualEffectView(.hudWindow, .withinWindow, state: .active)` so
/// WindowServer blurs the app's grid and sidebar on the GPU without bleeding
/// desktop wallpaper or flashing sharp when the window loses focus. Binds
/// `NSAppearance` explicitly to `@Environment(\.colorScheme)` so light-only
/// macOS windows never show a mismatched dark frame in System Dark Mode, while
/// adapting automatically when rendered in a dark appearance. Falls back to an
/// opaque warm veil when Reduce Transparency is enabled.
struct ViewerBackdropView: View {
    @Environment(\.colorScheme) private var environmentColorScheme
    @Environment(\.accessibilityReduceTransparency) private var environmentReduceTransparency

    var isVisible: Bool = true
    var clearsImmediatelyOnClose: Bool = false
    var colorSchemeOverride: ColorScheme?
    var reduceTransparencyOverride: Bool?

    private var effectiveColorScheme: ColorScheme {
        colorSchemeOverride ?? environmentColorScheme
    }

    private var effectiveReduceTransparency: Bool {
        reduceTransparencyOverride ?? environmentReduceTransparency
    }

    private var veilAnimation: Animation? {
        if isVisible { return Motion.fadeIn }
        return clearsImmediatelyOnClose ? nil : Motion.fadeOut
    }

    var body: some View {
        let style = ViewerBackdropStyle.resolved(for: effectiveColorScheme)
        ZStack {
            if effectiveReduceTransparency {
                ZStack {
                    style.reducedTransparencyBaseColor
                        .opacity(style.reducedTransparencyBaseOpacity)
                    style.tintShadowColor
                        .opacity(style.reducedTransparencyShadowOpacity)
                }
                .opacity(isVisible ? 1 : 0)
                .animation(veilAnimation, value: isVisible)
            } else {
                ViewerBackdropVisualEffectView(style: style, isVisible: isVisible)
                ZStack {
                    style.tintCanvasColor
                        .opacity(style.tintCanvasOpacity)
                    style.tintShadowColor
                        .opacity(style.tintShadowOpacity)
                }
                .opacity(isVisible ? 1 : 0)
                .animation(veilAnimation, value: isVisible)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// `NSVisualEffectView` wrapper configured for `ViewerBackdropStyle`.
///
/// Kept mounted with `isHidden = true` and `state = .inactive` while closed
/// for zero idle GPU blur cost and zero Frame-0 allocation on open. Because
/// WindowServer's `CABackdropLayer` does not blend intermediate `alphaValue`
/// during either entrance or exit animations, the visual effect view stays
/// hidden while the SwiftUI warm veil and floating card fade in over
/// `MotionTiming.fadeIn` (preventing a Frame-0 full-window blur snap over dark
/// surfaces such as the satellite map), activates once the card has landed,
/// and hides immediately on close.
struct ViewerBackdropVisualEffectView: NSViewRepresentable {
    let style: ViewerBackdropStyle
    var isVisible: Bool = true

    func makeNSView(context: Context) -> PassThroughVisualEffectView {
        let view = PassThroughVisualEffectView()
        view.apply(style: style, isVisible: isVisible)
        return view
    }

    func updateNSView(_ nsView: PassThroughVisualEffectView, context: Context) {
        nsView.apply(style: style, isVisible: isVisible)
    }

    func apply(_ style: ViewerBackdropStyle, to view: NSVisualEffectView) {
        if let passThrough = view as? PassThroughVisualEffectView {
            passThrough.apply(style: style, isVisible: isVisible)
            return
        }
        if view.material != style.material {
            view.material = style.material
        }
        if view.blendingMode != style.blendingMode {
            view.blendingMode = style.blendingMode
        }
        let targetState: NSVisualEffectView.State = isVisible ? style.state : .inactive
        if view.state != targetState {
            view.state = targetState
        }
        if view.appearance?.name != style.appearanceName {
            view.appearance = NSAppearance(named: style.appearanceName)
        }
    }
}

final class PassThroughVisualEffectView: NSVisualEffectView {
    private var hasConfiguredVisibility = false
    private var isBackdropVisible = false
    private var currentStyle: ViewerBackdropStyle = .resolved(for: .light)
    private var openRevealTask: Task<Void, Never>?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        openRevealTask?.cancel()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            openRevealTask?.cancel()
            openRevealTask = nil
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, isBackdropVisible, isHidden, openRevealTask == nil {
            scheduleOpenReveal()
        }
    }

    func apply(style: ViewerBackdropStyle, isVisible: Bool) {
        currentStyle = style
        if material != style.material {
            material = style.material
        }
        if blendingMode != style.blendingMode {
            blendingMode = style.blendingMode
        }
        if appearance?.name != style.appearanceName {
            appearance = NSAppearance(named: style.appearanceName)
        }

        if !hasConfiguredVisibility {
            hasConfiguredVisibility = true
            isBackdropVisible = isVisible
            state = isVisible ? style.state : .inactive
            isHidden = !isVisible
            alphaValue = isVisible ? 1 : 0
            return
        }

        guard isBackdropVisible != isVisible else {
            if isVisible && !isHidden && state != style.state {
                state = style.state
            }
            return
        }

        isBackdropVisible = isVisible
        openRevealTask?.cancel()
        openRevealTask = nil

        if !isVisible {
            // Hide immediately so WindowServer never leaves a 100% opaque
            // `CABackdropLayer` curtain behind the dismissing viewer/photo.
            isHidden = true
            state = .inactive
            alphaValue = 0
            return
        }

        // Headless unit tests without a host window update synchronously.
        guard window != nil else {
            state = style.state
            isHidden = false
            alphaValue = 1
            return
        }

        scheduleOpenReveal()
    }

    private func scheduleOpenReveal() {
        // Keep `CABackdropLayer` hidden while the SwiftUI warm veil and floating
        // card fade in (`MotionTiming.fadeIn`), then reveal the HUD blur behind
        // the already-opaque card so opening over dark surfaces (e.g. the map)
        // never snaps a bright blur curtain across the full window on Frame 0.
        isHidden = true
        state = .inactive
        alphaValue = 0
        openRevealTask?.cancel()
        openRevealTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(MotionTiming.fadeIn))
            guard let self, !Task.isCancelled, self.isBackdropVisible, self.window != nil else { return }
            self.openRevealTask = nil
            self.state = self.currentStyle.state
            self.isHidden = false
            self.alphaValue = 1
        }
    }
}

/// Hardware-composited rounded card backdrop with an explicit `CALayer.shadowPath`
/// so `.scale(0.985 -> 1.0)` entrance and exit transitions scale on the GPU
/// without forcing RenderBox to software-blur a full-window shadow every frame.
struct ViewerCardShadow: NSViewRepresentable {
    let style: ViewerBackdropStyle
    var isVisible: Bool = true

    func makeNSView(context: Context) -> ViewerCardShadowView {
        ViewerCardShadowView(style: style, isVisible: isVisible)
    }

    func updateNSView(_ nsView: ViewerCardShadowView, context: Context) {
        nsView.apply(style: style, isVisible: isVisible)
    }
}

final class ViewerCardShadowView: NSView {
    private var currentStyle: ViewerBackdropStyle
    private var isShadowVisible: Bool
    private var lastShadowSize: CGSize = .zero
    private var lastShadowRadius: CGFloat = .zero
    private var hasScheduledReveal = false
    private var openRevealTask: Task<Void, Never>?

    init(style: ViewerBackdropStyle, isVisible: Bool = true) {
        self.currentStyle = style
        self.isShadowVisible = isVisible
        super.init(frame: .zero)
        wantsLayer = true
        isHidden = !isVisible
        alphaValue = isVisible ? 1 : 0
        configureLayer()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        openRevealTask?.cancel()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            openRevealTask?.cancel()
            openRevealTask = nil
            if isHidden {
                hasScheduledReveal = false
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        guard isShadowVisible else {
            isHidden = true
            alphaValue = 0
            return
        }
        guard !hasScheduledReveal else { return }
        scheduleReveal()
    }

    func apply(style: ViewerBackdropStyle, isVisible: Bool = true) {
        if currentStyle != style {
            currentStyle = style
            configureLayer()
            updateShadowPathIfNeeded()
        }

        guard isShadowVisible != isVisible else { return }
        isShadowVisible = isVisible
        openRevealTask?.cancel()
        openRevealTask = nil

        if !isVisible {
            // Cancel any pending reveal and hide at once when dismissal starts
            // so `Motion.fadeOut` never pops the opaque card fill/shadow back in.
            hasScheduledReveal = false
            isHidden = true
            alphaValue = 0
            return
        }

        // Headless unit tests without a host window update synchronously.
        guard window != nil else {
            hasScheduledReveal = false
            isHidden = false
            alphaValue = 1
            return
        }

        scheduleReveal()
    }

    private func scheduleReveal() {
        hasScheduledReveal = true
        // Keep the opaque card-fill shadow layer hidden while the SwiftUI card
        // fades in (`MotionTiming.fadeIn`) so its backing never double-stacks
        // opacity behind the translucent card over dark surfaces such as the map.
        isHidden = true
        alphaValue = 0
        openRevealTask?.cancel()
        openRevealTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(MotionTiming.fadeIn))
            guard let self, !Task.isCancelled, self.isShadowVisible, self.window != nil else { return }
            self.openRevealTask = nil
            self.isHidden = false
            self.alphaValue = 1
        }
    }

    override func layout() {
        super.layout()
        configureLayer()
        updateShadowPathIfNeeded()
    }

    private func updateShadowPathIfNeeded() {
        guard let layer else { return }
        let size = bounds.size
        let radius = currentStyle.cardCornerRadius
        guard size.width > 0, size.height > 0,
              size != lastShadowSize || radius != lastShadowRadius else { return }
        lastShadowSize = size
        lastShadowRadius = radius
        let r = min(radius, min(size.width, size.height) / 2)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.shadowPath = CGPath(roundedRect: bounds, cornerWidth: r, cornerHeight: r, transform: nil)
        CATransaction.commit()
    }

    private func configureLayer() {
        guard let layer else { return }
        layer.masksToBounds = false
        layer.backgroundColor = currentStyle.cardFillColor
        layer.cornerRadius = currentStyle.cardCornerRadius
        layer.cornerCurve = .continuous
        layer.shadowColor = currentStyle.cardShadowColor
        layer.shadowOpacity = currentStyle.cardShadowOpacity
        layer.shadowRadius = currentStyle.cardShadowRadius
        // Core Animation shadowOffset uses Quartz bottom-up Y on macOS.
        layer.shadowOffset = currentStyle.cardShadowOffset
    }
}
