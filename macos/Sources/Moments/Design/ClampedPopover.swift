import AppKit
import SwiftUI

/// Computed placement for an in-window popover using Floating-UI center-first
/// + clamp positioning with a dynamically aligned top pointer arrow.
struct ClampedPopoverPlacement: Equatable {
    /// Left edge of the popover bubble in top-left container coordinates.
    let originX: CGFloat
    /// Top edge of the popover bubble (arrow tip) in top-left container coordinates.
    let originY: CGFloat
    /// Horizontal position of the arrow tip relative to the bubble's left edge.
    let arrowX: CGFloat
    /// Horizontal offset of the arrow tip from the bubble's horizontal center.
    let arrowOffsetX: CGFloat
}

/// Pure positioning math for wide in-window popovers (such as the toolbar
/// Filter bar). Centers beneath the trigger when space is sufficient, and
/// clamps inward to stay `margin` points inside the container bounds while
/// keeping the pointer arrow aimed straight at `triggerCenterX`.
enum ClampedPopoverLayout {
    static let defaultMargin: CGFloat = 16
    static let defaultArrowWidth: CGFloat = 18
    static let defaultArrowHeight: CGFloat = 8
    static let defaultGap: CGFloat = 4

    static func place(
        triggerCenterX: CGFloat,
        triggerBottomY: CGFloat,
        popoverWidth: CGFloat,
        containerWidth: CGFloat,
        margin: CGFloat = defaultMargin,
        cornerRadius: CGFloat = PaperRadius.panel,
        arrowHalfWidth: CGFloat = defaultArrowWidth / 2,
        gap: CGFloat = defaultGap
    ) -> ClampedPopoverPlacement {
        let idealX = triggerCenterX - popoverWidth / 2
        let maxX = containerWidth - margin - popoverWidth
        let clampedX: CGFloat
        if maxX >= margin {
            clampedX = max(margin, min(idealX, maxX))
        } else {
            clampedX = max(0, (containerWidth - popoverWidth) / 2)
        }

        let rawArrowX = triggerCenterX - clampedX
        let safeInset = cornerRadius + arrowHalfWidth + 2
        let minArrowX = min(popoverWidth / 2, safeInset)
        let maxArrowX = max(popoverWidth / 2, popoverWidth - safeInset)
        let arrowX = max(minArrowX, min(rawArrowX, maxArrowX))
        let arrowOffsetX = arrowX - popoverWidth / 2

        return ClampedPopoverPlacement(
            originX: clampedX,
            originY: triggerBottomY + gap,
            arrowX: arrowX,
            arrowOffsetX: arrowOffsetX
        )
    }

    /// Converts a trigger rect in a container view's local AppKit coordinates
    /// into top-left SwiftUI `(triggerCenterX, triggerBottomY)`.
    static func triggerGeometry(
        triggerRect: CGRect,
        containerBounds: CGRect,
        isFlipped: Bool
    ) -> (centerX: CGFloat, bottomY: CGFloat) {
        let centerX = triggerRect.midX - containerBounds.minX
        let bottomY: CGFloat
        if isFlipped {
            bottomY = triggerRect.maxY - containerBounds.minY
        } else {
            bottomY = containerBounds.maxY - triggerRect.minY
        }
        return (centerX: centerX, bottomY: bottomY)
    }
}

/// Shared presentation state for an in-window clamped toolbar popover.
@Observable
@MainActor
final class ClampedPopoverState {
    var isPresented = false
    var triggerIdentifier: String = "toolbar.filter"

    func toggle(triggerIdentifier: String = "toolbar.filter") {
        if isPresented && self.triggerIdentifier == triggerIdentifier {
            isPresented = false
        } else {
            self.triggerIdentifier = triggerIdentifier
            isPresented = true
        }
    }

    func dismiss() {
        if isPresented {
            isPresented = false
        }
    }
}

/// Rounded speech-bubble shape with a smooth top pointer arrow positioned
/// dynamically at `arrowX` from the leading edge.
struct ClampedPopoverBubbleShape: Shape {
    var cornerRadius: CGFloat = PaperRadius.panel
    var arrowX: CGFloat
    var arrowWidth: CGFloat = ClampedPopoverLayout.defaultArrowWidth
    var arrowHeight: CGFloat = ClampedPopoverLayout.defaultArrowHeight

    func path(in rect: CGRect) -> Path {
        let topY = rect.minY + arrowHeight
        let bodyRect = CGRect(
            x: rect.minX,
            y: topY,
            width: rect.width,
            height: max(0, rect.height - arrowHeight)
        )
        let r = min(cornerRadius, min(bodyRect.width, bodyRect.height) / 2)
        let halfArrow = arrowWidth / 2
        let clampedArrowX = max(
            bodyRect.minX + r + halfArrow,
            min(rect.minX + arrowX, bodyRect.maxX - r - halfArrow)
        )

        var path = Path()
        // Start at top-left after corner curve
        path.move(to: CGPoint(x: bodyRect.minX + r, y: bodyRect.minY))

        // Top edge up to arrow base, smooth curved arrow tip, and down to right base
        let arrowLeft = clampedArrowX - halfArrow
        let arrowRight = clampedArrowX + halfArrow
        let tipRadius: CGFloat = 2
        path.addLine(to: CGPoint(x: arrowLeft, y: bodyRect.minY))
        path.addCurve(
            to: CGPoint(x: clampedArrowX - tipRadius, y: rect.minY + tipRadius * 0.6),
            control1: CGPoint(x: arrowLeft + halfArrow * 0.35, y: bodyRect.minY),
            control2: CGPoint(x: clampedArrowX - halfArrow * 0.45, y: rect.minY + arrowHeight * 0.25)
        )
        path.addQuadCurve(
            to: CGPoint(x: clampedArrowX + tipRadius, y: rect.minY + tipRadius * 0.6),
            control: CGPoint(x: clampedArrowX, y: rect.minY)
        )
        path.addCurve(
            to: CGPoint(x: arrowRight, y: bodyRect.minY),
            control1: CGPoint(x: clampedArrowX + halfArrow * 0.45, y: rect.minY + arrowHeight * 0.25),
            control2: CGPoint(x: arrowRight - halfArrow * 0.35, y: bodyRect.minY)
        )

        // Top-right corner
        path.addLine(to: CGPoint(x: bodyRect.maxX - r, y: bodyRect.minY))
        path.addArc(
            center: CGPoint(x: bodyRect.maxX - r, y: bodyRect.minY + r),
            radius: r,
            startAngle: .degrees(-90),
            endAngle: .degrees(0),
            clockwise: false
        )

        // Right edge & bottom-right corner
        path.addLine(to: CGPoint(x: bodyRect.maxX, y: bodyRect.maxY - r))
        path.addArc(
            center: CGPoint(x: bodyRect.maxX - r, y: bodyRect.maxY - r),
            radius: r,
            startAngle: .degrees(0),
            endAngle: .degrees(90),
            clockwise: false
        )

        // Bottom edge & bottom-left corner
        path.addLine(to: CGPoint(x: bodyRect.minX + r, y: bodyRect.maxY))
        path.addArc(
            center: CGPoint(x: bodyRect.minX + r, y: bodyRect.maxY - r),
            radius: r,
            startAngle: .degrees(90),
            endAngle: .degrees(180),
            clockwise: false
        )

        // Left edge & top-left corner
        path.addLine(to: CGPoint(x: bodyRect.minX, y: bodyRect.minY + r))
        path.addArc(
            center: CGPoint(x: bodyRect.minX + r, y: bodyRect.minY + r),
            radius: r,
            startAngle: .degrees(180),
            endAngle: .degrees(270),
            clockwise: false
        )
        path.closeSubpath()
        return path
    }
}

/// AppKit container that exposes `.popover` (`AXPopover`) accessibility role
/// while preserving all SwiftUI children inside its hosted view so XCUITest's
/// `app.popovers.firstMatch` and `popover.descendants(...)` keep working.
final class PopoverAccessibilityContainerView: NSView {
    var onLayoutSizeChange: (() -> Void)?

    override func isAccessibilityElement() -> Bool { true }

    override func accessibilityRole() -> NSAccessibility.Role? { .popover }

    override func accessibilityRoleDescription() -> String? {
        NSAccessibility.Role.popover.description(with: nil)
    }

    override func accessibilityChildren() -> [Any]? {
        NSAccessibility.unignoredChildren(from: subviews)
    }

    override func layout() {
        super.layout()
        onLayoutSizeChange?()
    }
}

/// Translucent warm-paper glass backing locked to light mode to match Moments'
/// palette on both light and dark macOS appearances.
private struct PopoverGlassBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .withinWindow
        view.state = .active
        view.appearance = NSAppearance(named: .aqua)
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.appearance = NSAppearance(named: .aqua)
    }
}

/// Hosts SwiftUI popover content inside `PopoverAccessibilityContainerView`
/// and reports its intrinsic size so the overlay clamps accurately as content
/// grows or shrinks (for example, when active filter chips appear).
private struct ClampedPopoverHost<Content: View>: NSViewRepresentable {
    let content: Content
    let holder: TrailingMenuAnchorHolder
    let onSizeChange: @MainActor (CGSize) -> Void

    final class Coordinator {
        var hostingView: NSHostingView<Content>?
        var lastReportedSize: CGSize = .zero
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> PopoverAccessibilityContainerView {
        let container = PopoverAccessibilityContainerView()
        container.clipsToBounds = false
        let hosting = NSHostingView(rootView: content)
        hosting.clipsToBounds = false
        hosting.sizingOptions = .intrinsicContentSize
        hosting.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: container.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        context.coordinator.hostingView = hosting
        container.onLayoutSizeChange = { [weak hosting] in
            guard let hosting else { return }
            reportSize(of: hosting, coordinator: context.coordinator, asynchronous: true)
        }
        holder.view = container
        // Measure initial fittingSize synchronously before first paint so the
        // container never lays out at 0×0 on Frame 0.
        hosting.layoutSubtreeIfNeeded()
        let initialFitting = hosting.fittingSize
        if initialFitting.width > 0, initialFitting.height > 0 {
            container.setFrameSize(initialFitting)
            context.coordinator.lastReportedSize = initialFitting
        }
        reportSize(of: hosting, coordinator: context.coordinator, asynchronous: true)
        return container
    }

    func updateNSView(_ nsView: PopoverAccessibilityContainerView, context: Context) {
        holder.view = nsView
        guard let hosting = context.coordinator.hostingView else { return }
        hosting.rootView = content
        reportSize(of: hosting, coordinator: context.coordinator, asynchronous: true)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: PopoverAccessibilityContainerView, context: Context) -> CGSize? {
        guard let fitting = context.coordinator.hostingView?.fittingSize,
              fitting.width > 0, fitting.height > 0 else {
            return nil
        }
        return fitting
    }

    private func reportSize(of hosting: NSHostingView<Content>, coordinator: Coordinator, asynchronous: Bool) {
        let fitting = hosting.fittingSize
        guard fitting.width > 0, fitting.height > 0, fitting != coordinator.lastReportedSize else { return }
        coordinator.lastReportedSize = fitting
        if asynchronous {
            DispatchQueue.main.async {
                onSizeChange(fitting)
            }
        } else {
            onSizeChange(fitting)
        }
    }
}

/// Flipped container probe view that measures the overlay bounds and listens
/// for window resize events so the clamped popover re-positions live.
private final class ClampedPopoverCanvasView: NSView {
    override var isFlipped: Bool { true }
    var onLayout: (() -> Void)?

    override func layout() {
        super.layout()
        onLayout?()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onLayout?()
    }
}

private struct ClampedPopoverCanvasAnchor: NSViewRepresentable {
    let holder: TrailingMenuAnchorHolder
    let onLayout: @MainActor () -> Void

    func makeNSView(context: Context) -> ClampedPopoverCanvasView {
        let view = ClampedPopoverCanvasView()
        holder.view = view
        view.onLayout = { DispatchQueue.main.async { onLayout() } }
        return view
    }

    func updateNSView(_ nsView: ClampedPopoverCanvasView, context: Context) {
        holder.view = nsView
        nsView.onLayout = { DispatchQueue.main.async { onLayout() } }
    }
}

/// Renders a center-first, window-clamped warm glass popover anchored to a
/// toolbar button (identified by `state.triggerIdentifier`), handling click-outside
/// dismissal, Escape dismissal (respecting nested popovers), and window resizes.
struct ClampedPopoverOverlay<Content: View>: View {
    let state: ClampedPopoverState
    let margin: CGFloat
    let cornerRadius: CGFloat
    @ViewBuilder let content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var canvasHolder = TrailingMenuAnchorHolder()
    @State private var bubbleHolder = TrailingMenuAnchorHolder()
    @State private var containerWidth: CGFloat = 0
    @State private var triggerCenterX: CGFloat = 0
    @State private var triggerBottomY: CGFloat = 52
    @State private var bubbleSize: CGSize = .zero
    @State private var eventMonitor: Any?

    init(
        state: ClampedPopoverState,
        margin: CGFloat = ClampedPopoverLayout.defaultMargin,
        cornerRadius: CGFloat = PaperRadius.panel,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.state = state
        self.margin = margin
        self.cornerRadius = cornerRadius
        self.content = content
    }

    private var placement: ClampedPopoverPlacement {
        let effectiveContainerWidth = containerWidth > 0 ? containerWidth : max(bubbleSize.width + margin * 2, 600)
        let effectiveTriggerX = containerWidth > 0 ? triggerCenterX : effectiveContainerWidth / 2
        return ClampedPopoverLayout.place(
            triggerCenterX: effectiveTriggerX,
            triggerBottomY: triggerBottomY,
            popoverWidth: bubbleSize.width,
            containerWidth: effectiveContainerWidth,
            margin: margin,
            cornerRadius: cornerRadius
        )
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ClampedPopoverCanvasAnchor(holder: canvasHolder) {
                refreshTriggerGeometry()
            }
            .allowsHitTesting(false)

            if state.isPresented {
                let current = placement
                let shape = ClampedPopoverBubbleShape(
                    cornerRadius: cornerRadius,
                    arrowX: current.arrowX
                )
                ClampedPopoverHost(
                    content: bubbleBody(shape: shape),
                    holder: bubbleHolder,
                    onSizeChange: { newSize in
                        bubbleSize = newSize
                        refreshTriggerGeometry()
                    }
                )
                .fixedSize()
                .offset(x: current.originX, y: current.originY)
                .opacity(bubbleSize.width > 0 ? 1 : 0)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
                .onAppear {
                    refreshTriggerGeometry()
                    measureInitialSizeIfNeeded()
                    installMonitors()
                }
                .onDisappear {
                    removeMonitors()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .ignoresSafeArea(.container, edges: .top)
        .animation(Motion.animation(Motion.quick, reduceMotion: reduceMotion), value: state.isPresented)
        .onChange(of: state.isPresented) { _, presented in
            if presented {
                refreshTriggerGeometry()
                measureInitialSizeIfNeeded()
            } else {
                removeMonitors()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResizeNotification)) { _ in
            if state.isPresented {
                refreshTriggerGeometry()
            }
        }
    }

    private func bubbleBody(shape: ClampedPopoverBubbleShape) -> some View {
        content()
            .padding(.top, ClampedPopoverLayout.defaultArrowHeight)
            .background {
                ZStack {
                    PopoverGlassBackground()
                    Paper.raised.opacity(0.68)
                }
                .clipShape(shape)
            }
            .overlay {
                shape.stroke(Paper.ink.opacity(0.08), lineWidth: 0.5)
            }
            .shadow(color: Paper.shadow.opacity(0.14), radius: 14, y: 6)
            .shadow(color: Paper.shadow.opacity(0.06), radius: 3, y: 1)
    }

    /// Synchronously measures intrinsic popover content size before the first
    /// paint so `offset` and `arrowX` land accurately on Frame 0 with zero jump.
    private func measureInitialSizeIfNeeded() {
        guard bubbleSize.width <= 0 || bubbleSize.height <= 0 else { return }
        let probeShape = ClampedPopoverBubbleShape(cornerRadius: cornerRadius, arrowX: 120)
        let probe = NSHostingView(rootView: bubbleBody(shape: probeShape))
        probe.sizingOptions = .intrinsicContentSize
        probe.layoutSubtreeIfNeeded()
        let fitting = probe.fittingSize
        if fitting.width > 0, fitting.height > 0 {
            bubbleSize = fitting
        }
    }

    private func refreshTriggerGeometry() {
        guard let canvas = canvasHolder.view else { return }
        let bounds = canvas.bounds
        if bounds.width > 0 {
            containerWidth = bounds.width
        }
        guard let window = canvas.window,
              let trigger = TrailingMenuPresenter.findView(identifier: state.triggerIdentifier, in: window) else {
            return
        }
        let triggerRect = canvas.convert(trigger.bounds, from: trigger)
        let geometry = ClampedPopoverLayout.triggerGeometry(
            triggerRect: triggerRect,
            containerBounds: bounds,
            isFlipped: canvas.isFlipped
        )
        triggerCenterX = geometry.centerX
        triggerBottomY = geometry.bottomY
    }

    private func installMonitors() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { event in
            let shouldPassThrough: Bool = MainActor.assumeIsolated {
                handleLocalEvent(event)
            }
            return shouldPassThrough ? event : nil
        }
    }

    private func removeMonitors() {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
    }

    /// Returns `true` to pass the event through, or `false` to consume it.
    private func handleLocalEvent(_ event: NSEvent) -> Bool {
        guard state.isPresented else { return true }
        let hostWindow = canvasHolder.view?.window

        if event.type == .keyDown {
            // Escape (keyCode 53): let any nested child popover (such as DateFilterPicker)
            // dismiss first before dismissing the Filter bar itself.
            if event.keyCode == 53 {
                let hasVisibleChildPopover = hostWindow?.childWindows?.contains(where: { $0.isVisible }) ?? false
                if !hasVisibleChildPopover {
                    state.dismiss()
                    return false
                }
            }
            return true
        }

        // Mouse down: ignore clicks in child popovers/menus (different window).
        guard let hostWindow, event.window === hostWindow else { return true }

        // Ignore clicks inside the popover bubble itself.
        if let bubble = bubbleHolder.view {
            let pointInBubble = bubble.convert(event.locationInWindow, from: nil)
            if bubble.bounds.contains(pointInBubble) {
                return true
            }
        }

        // Ignore clicks directly on the trigger button so its own toggle() closes cleanly.
        if let trigger = TrailingMenuPresenter.findView(identifier: state.triggerIdentifier, in: hostWindow) {
            let pointInTrigger = trigger.convert(event.locationInWindow, from: nil)
            if trigger.bounds.contains(pointInTrigger) {
                return true
            }
        }

        state.dismiss()
        return true
    }
}
