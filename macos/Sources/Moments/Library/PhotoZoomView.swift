import AppKit
import MomentsCore
import SwiftUI

/// The viewer's photo in the system zoom container (maple 2026-12-12): an
/// `NSScrollView` with magnification does the pinch, the two-finger pan with
/// its momentum and edge rubber-band, and ⌘-scroll; what is ours is where the
/// photo sits (`PhotoZoomGeometry`), the double click (closes back to the grid,
/// as in Photos) and the mouse drag.
/// None of the continuous gestures goes through SwiftUI state.
struct PhotoZoomView: NSViewRepresentable {
    @Environment(SelectionModel.self) private var selection: SelectionModel?
    @Environment(ViewerFlight.self) private var flight: ViewerFlight?
    let controller: PhotoZoomController
    let photoID: String
    let image: NSImage
    let softImage: NSImage?
    let sharpOpacity: Double
    let fittedSize: CGSize
    let hidesPhoto: Bool
    let reduceMotion: Bool
    let title: String
    let canPressForLivePhoto: Bool
    /// Fit, zoomed or at the most, told only when it changes.
    let onZoomStateChange: (PhotoZoomState) -> Void
    /// The mouse went down (true) or up (false) on the photo at fit.
    let onPressAtFit: (Bool) -> Void
    /// Optional override for double-click dismissal; when omitted, closes the
    /// active viewer directly via `ViewerFlight` and `SelectionModel`.
    var onDoubleClickClose: (() -> Void)? = nil
    /// The photo itself is shown in a sheet.
    var isInSheet = false

    func makeNSView(context: Context) -> PhotoZoomScrollView {
        let scrollView = PhotoZoomScrollView()
        update(scrollView, animation: nil)
        controller.attach(scrollView)
        return scrollView
    }

    func updateNSView(_ scrollView: PhotoZoomScrollView, context: Context) {
        update(scrollView, animation: context.transaction.disablesAnimations ? nil : context.transaction.animation)
        controller.attach(scrollView)
    }

    private func update(_ scrollView: PhotoZoomScrollView, animation: Animation?) {
        scrollView.onZoomStateChange = onZoomStateChange
        scrollView.onPressAtFit = onPressAtFit
        scrollView.onDoubleClick = { isZoomed in
            handleDoubleClick(isZoomed: isZoomed)
        }
        scrollView.isInSheet = isInSheet
        scrollView.reduceMotion = reduceMotion
        scrollView.canPressForLivePhoto = canPressForLivePhoto
        scrollView.photoTitle = title
        if scrollView.photoID != photoID {
            scrollView.photoID = photoID
            scrollView.fit(animated: false)
        }
        scrollView.photo.show(image: image, softImage: softImage, sharpOpacity: sharpOpacity,
                              animation: Motion.animation(animation ?? Motion.fadeIn, reduceMotion: reduceMotion),
                              animated: animation != nil)
        scrollView.photo.isHidden = hidesPhoto
        scrollView.setFittedSize(fittedSize)
    }

    private func handleDoubleClick(isZoomed: Bool) {
        if let onDoubleClickClose {
            onDoubleClickClose()
            return
        }
        guard let selection, selection.viewerRequest != nil, !selection.hasViewerModal else { return }
        let cellID = selection.focusedItemID ?? photoID
        flight?.closeCurrent(photoID, into: cellID, image: image, reduceMotion: reduceMotion, isZoomed: isZoomed)
        selection.viewerRequest = nil
    }
}

/// Where the zoom is, as the zoom buttons and the Live Photo pill need it.
enum PhotoZoomState: Equatable {
    case fit, zoomed, maximum

    var isZoomed: Bool { self != .fit }

    init(scale: Double) {
        if scale >= PhotoZoomGeometry.maximumScale - 0.001 {
            self = .maximum
        } else {
            self = scale > PhotoZoomGeometry.zoomedThreshold ? .zoomed : .fit
        }
    }
}

/// What the zoom buttons, ⌘= / ⌘− and ⌘-scroll do, and the resets when the
/// photo changes. Holds the scroll view weakly; SwiftUI keeps it as state.
@MainActor
final class PhotoZoomController {
    weak var scrollView: PhotoZoomScrollView?
    /// Zoom actions triggered while `PhotoZoomView` is deferred during the open
    /// flight; replayed immediately once `makeNSView` attaches the scroll view.
    /// The `Bool` parameter tells each action whether animation is allowed
    /// (`false` for non-final queued actions so `magnification` compounds accurately).
    private var pendingActions: [(PhotoZoomScrollView, Bool) -> Void] = []

    var isZoomed: Bool { (scrollView?.magnification ?? 1) > PhotoZoomGeometry.zoomedThreshold }
    var scale: Double { Double(scrollView?.magnification ?? 1) }

    func attach(_ scrollView: PhotoZoomScrollView) {
        self.scrollView = scrollView
        guard !pendingActions.isEmpty else { return }
        let actions = pendingActions
        pendingActions.removeAll()
        for (index, action) in actions.enumerated() {
            action(scrollView, index == actions.count - 1)
        }
    }

    /// Runs `action` immediately if `scrollView` is mounted, or queues it to
    /// execute on the first frame `PhotoZoomView` attaches.
    func enqueueWhenReady(_ action: @escaping (PhotoZoomScrollView) -> Void) {
        enqueueWhenReadyWithAnimation { scrollView, _ in action(scrollView) }
    }

    private func enqueueWhenReadyWithAnimation(_ action: @escaping (PhotoZoomScrollView, Bool) -> Void) {
        if let scrollView {
            action(scrollView, true)
        } else {
            pendingActions.append(action)
        }
    }

    func clearPendingActions() {
        pendingActions.removeAll()
    }

    /// The buttons and ⌘= / ⌘−: zoom around the middle of what is shown.
    func zoom(by factor: Double) {
        enqueueWhenReadyWithAnimation { scrollView, animated in
            let current = Double(scrollView.magnification)
            let visible = scrollView.contentView.bounds
            let target = PhotoZoomGeometry.clampedScale(current * factor)
            scrollView.zoom(to: target < 1.02 ? 1 : target, at: CGPoint(x: visible.midX, y: visible.midY), animated: animated)
        }
    }

    /// ⌘ with the scroll wheel or two fingers zooms around the pointer.
    func zoom(byScrolling delta: Double, at windowPoint: CGPoint) {
        enqueueWhenReadyWithAnimation { scrollView, _ in
            let current = Double(scrollView.magnification)
            let target = PhotoZoomGeometry.clampedScale(current * exp(delta / 120))
            let point = scrollView.contentView.convert(windowPoint, from: nil)
            scrollView.zoom(to: target < 1.005 ? 1 : target, at: point, animated: false)
        }
    }

    /// Initial trackpad magnify delta received before `PhotoZoomScrollView`
    /// finishes mounting, applied around `windowPoint` as soon as it attaches.
    func zoom(byMagnification magnification: Double, at windowPoint: CGPoint) {
        enqueueWhenReadyWithAnimation { scrollView, _ in
            let current = Double(scrollView.magnification)
            let target = PhotoZoomGeometry.clampedScale(current * max(0.01, 1 + magnification))
            let point = scrollView.contentView.convert(windowPoint, from: nil)
            scrollView.zoom(to: target < 1.005 ? 1 : target, at: point, animated: false)
        }
    }

    func fit(clearPending: Bool = true) {
        if clearPending { pendingActions.removeAll() }
        scrollView?.fit(animated: false)
    }
}

/// The photo's document view: the soft image under the sharp one, both
/// stretched to the fitted size. Flipped, so its coordinates read from the top
/// left like `PhotoZoomGeometry`'s.
final class PhotoZoomDocumentView: NSView {
    private let softView = PhotoZoomDocumentView.imageView()
    private let sharpView = PhotoZoomDocumentView.imageView()

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        addSubview(softView)
        addSubview(sharpView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        softView.frame = bounds
        sharpView.frame = bounds
    }

    func show(image: NSImage, softImage: NSImage?, sharpOpacity: Double, animation: Animation?, animated: Bool) {
        if softView.image !== softImage { softView.image = softImage }
        softView.isHidden = softImage == nil
        if sharpView.image !== image {
            sharpView.image = image
        }
        let alpha = CGFloat(sharpOpacity)
        guard abs(sharpView.alphaValue - alpha) > 0.001 else { return }
        if animated, alpha > sharpView.alphaValue, let animation {
            // The sharp image fades in over the soft one, as before.
            NSAnimationContext.animate(animation) { sharpView.animator().alphaValue = alpha }
        } else {
            sharpView.alphaValue = alpha
        }
    }

    private static func imageView() -> NSImageView {
        let view = NSImageView()
        view.imageScaling = .scaleAxesIndependently
        view.wantsLayer = true
        view.setAccessibilityElement(false)
        return view
    }
}

/// Keeps the photo where `PhotoZoomGeometry` says: centred across any
/// direction where it is smaller than the window, and while a pinch is on,
/// the point that was under the fingers stays under them.
final class PhotoZoomClipView: NSClipView {
    struct PinchAnchor {
        let point: CGPoint
        let startOrigin: CGPoint
        let startScale: Double
    }

    var pinchAnchor: PinchAnchor?

    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let documentView, rect.width > 0 else { return rect }
        let content = documentView.frame.size
        if let anchor = pinchAnchor {
            let scale = Double(frame.width / rect.width)
            let free = PhotoZoomGeometry.anchoredOrigin(anchor: anchor.point, startOrigin: anchor.startOrigin,
                                                        startScale: anchor.startScale, scale: scale)
            rect.origin = PhotoZoomGeometry.clampedOrigin(free, visible: rect.size, content: content)
        } else {
            // Only centre here: where the photo is bigger than the window,
            // leave the system's own result, which lets the edges rubber-band.
            let centred = PhotoZoomGeometry.clampedOrigin(rect.origin, visible: rect.size, content: content)
            if rect.width >= content.width { rect.origin.x = centred.x }
            if rect.height >= content.height { rect.origin.y = centred.y }
        }
        return rect
    }
}

final class PhotoZoomScrollView: NSScrollView {
    let photo = PhotoZoomDocumentView(frame: .zero)
    var photoID: String?
    var photoTitle = ""
    var reduceMotion = false
    var canPressForLivePhoto = false
    var onZoomStateChange: (PhotoZoomState) -> Void = { _ in }
    var onPressAtFit: (Bool) -> Void = { _ in }
    /// The photo itself is shown in a sheet.
    var isInSheet = false
    var onDoubleClick: (Bool) -> Void = { _ in }

    private var clip: PhotoZoomClipView { contentView as! PhotoZoomClipView } // swiftlint:disable:this force_cast
    private var reportedState = PhotoZoomState.fit
    private var dragStart: CGPoint?
    private var dragOrigin: CGPoint = .zero
    private var pressingAtFit = false
    #if DEBUG
    /// For the interface tests: how far the photo got from centre across a
    /// direction where it was smaller than the window, during the last pinch.
    private(set) var lastPinchOffCentre: CGFloat = 0
    /// Where the point that was under the fingers ended up, in window points
    /// away from them, at the end of the last pinch.
    private(set) var lastPinchDrift: CGFloat = 0
    #endif

    init() {
        super.init(frame: .zero)
        contentView = PhotoZoomClipView()
        drawsBackground = false
        contentView.drawsBackground = false
        borderType = .noBorder
        hasHorizontalScroller = false
        hasVerticalScroller = false
        horizontalScrollElasticity = .automatic
        verticalScrollElasticity = .automatic
        allowsMagnification = true
        minMagnification = 1
        maxMagnification = PhotoZoomGeometry.maximumScale
        documentView = photo
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(boundsChanged),
                                               name: NSView.boundsDidChangeNotification, object: contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(liveMagnifyEnded),
                                               name: NSScrollView.didEndLiveMagnifyNotification, object: self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setFittedSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0,
              abs(photo.frame.width - size.width) > 0.5 || abs(photo.frame.height - size.height) > 0.5 else { return }
        photo.frame = NSRect(origin: .zero, size: size)
        settle()
    }

    override func layout() {
        super.layout()
        settle()
    }

    /// Puts the window back where `PhotoZoomGeometry` wants it.
    private func settle() {
        let constrained = contentView.constrainBoundsRect(contentView.bounds)
        if constrained.origin != contentView.bounds.origin {
            contentView.setBoundsOrigin(constrained.origin)
            reflectScrolledClipView(contentView)
        }
    }

    func fit(animated: Bool) {
        zoom(to: 1, at: CGPoint(x: photo.bounds.midX, y: photo.bounds.midY), animated: animated)
    }

    /// Zooms to `scale`, keeping the photo's `point` where it is.
    func zoom(to scale: Double, at point: CGPoint, animated: Bool) {
        let target = CGFloat(PhotoZoomGeometry.clampedScale(scale))
        let point = CGPoint(x: min(max(point.x, 0), photo.bounds.width), y: min(max(point.y, 0), photo.bounds.height))
        if animated, !reduceMotion, abs(target - magnification) > 0.001 {
            NSAnimationContext.animate(Motion.quick) {
                animator().setMagnification(target, centeredAt: point)
            } completion: { [weak self] in
                self?.settle()
                self?.reportState()
            }
        } else {
            setMagnification(target, centeredAt: point)
            settle()
            reportState()
        }
    }

    @objc private func boundsChanged() {
        reportState()
    }

    private func reportState() {
        let state = PhotoZoomState(scale: Double(magnification))
        guard state != reportedState else { return }
        reportedState = state
        // Not while SwiftUI may be updating this view.
        DispatchQueue.main.async { [onZoomStateChange] in onZoomStateChange(state) }
    }

    // MARK: Pinch

    override func magnify(with event: NSEvent) {
        if event.phase.contains(.began) || clip.pinchAnchor == nil {
            let point = contentView.convert(event.locationInWindow, from: nil)
            clip.pinchAnchor = .init(point: point, startOrigin: contentView.bounds.origin, startScale: Double(magnification))
            #if DEBUG
            lastPinchOffCentre = 0
            #endif
        }
        super.magnify(with: event)
        if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            endPinch()
        } else if clip.pinchAnchor != nil {
            // AppKit may pass through in-between positions while it applies
            // one step; the frame drawn after this event is ours.
            settle()
            #if DEBUG
            measureOffCentre()
            #endif
        }
    }

    @objc private func liveMagnifyEnded() {
        endPinch()
    }

    private func endPinch() {
        guard let anchor = clip.pinchAnchor else { return }
        // The pinch may end while AppKit is still between two steps of its
        // own; put the window where the fingers left it before letting go.
        settle()
        #if DEBUG
        let finger = CGPoint(x: (anchor.point.x - anchor.startOrigin.x) * CGFloat(anchor.startScale),
                             y: (anchor.point.y - anchor.startOrigin.y) * CGFloat(anchor.startScale))
        let now = CGPoint(x: (anchor.point.x - contentView.bounds.origin.x) * magnification,
                          y: (anchor.point.y - contentView.bounds.origin.y) * magnification)
        lastPinchDrift = hypot(now.x - finger.x, now.y - finger.y)
        #endif
        clip.pinchAnchor = nil
        let settled = PhotoZoomGeometry.settledScale(afterPinch: Double(magnification))
        if abs(CGFloat(settled) - magnification) > 0.001 {
            zoom(to: settled, at: anchor.point, animated: true)
        } else {
            settle()
            reportState()
        }
    }

    #if DEBUG
    private func measureOffCentre() {
        let visible = contentView.bounds
        let content = photo.frame.size
        var off: CGFloat = 0
        if visible.width >= content.width { off = max(off, abs(visible.midX - content.width / 2) * magnification) }
        if visible.height >= content.height { off = max(off, abs(visible.midY - content.height / 2) * magnification) }
        lastPinchOffCentre = max(lastPinchOffCentre, off)
    }
    #endif

    // MARK: Wheel, double click and drag

    override func scrollWheel(with event: NSEvent) {
        // At fit the viewer's own event monitor turns pages; the photo must
        // not move under a stray scroll.
        guard magnification > PhotoZoomGeometry.zoomedThreshold else {
            nextResponder?.scrollWheel(with: event)
            return
        }
        super.scrollWheel(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            guard window?.attachedSheet == nil, isInSheet || window?.sheetParent == nil, NSApp.modalWindow == nil else { return }
            endPress()
            if dragStart != nil {
                dragStart = nil
                NSCursor.pop()
            }
            onDoubleClick(magnification > PhotoZoomGeometry.zoomedThreshold)
            return
        }
        if magnification > PhotoZoomGeometry.zoomedThreshold {
            // A zoomed photo moves with the mouse, as in Preview.
            dragStart = convert(event.locationInWindow, from: nil)
            dragOrigin = contentView.bounds.origin
            NSCursor.closedHand.push()
            return
        }
        if canPressForLivePhoto {
            pressingAtFit = true
            onPressAtFit(true)
        }
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragStart else { return super.mouseDragged(with: event) }
        let now = convert(event.locationInWindow, from: nil)
        let flip: CGFloat = isFlipped ? 1 : -1
        let origin = CGPoint(x: dragOrigin.x - (now.x - dragStart.x) / magnification,
                             y: dragOrigin.y - flip * (now.y - dragStart.y) / magnification)
        let visible = contentView.bounds.size
        contentView.scroll(to: PhotoZoomGeometry.clampedOrigin(origin, visible: visible, content: photo.frame.size))
        reflectScrolledClipView(contentView)
    }

    override func mouseUp(with event: NSEvent) {
        if dragStart != nil {
            dragStart = nil
            NSCursor.pop()
            return
        }
        endPress()
        super.mouseUp(with: event)
    }

    private func endPress() {
        guard pressingAtFit else { return }
        pressingAtFit = false
        onPressAtFit(false)
    }

    // MARK: Accessibility

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .image }
    override func accessibilityIdentifier() -> String { "viewer.image" }
    override func accessibilityLabel() -> String? { photoTitle }
    override func accessibilityValue() -> Any? { PhotoZoomGeometry.percent(Double(magnification)) }
    override func accessibilityChildren() -> [Any]? {
        #if DEBUG
        return [debugElement]
        #else
        return nil
        #endif
    }

    #if DEBUG
    /// `debug.viewerZoom`, read by the interface tests: the scale, the part of
    /// the photo shown (0…1 of its width and height, from the top left), the
    /// photo's fitted frame in this view, and the last pinch's numbers.
    private lazy var debugElement = PhotoZoomDebugElement(owner: self)

    func debugDescriptionForTests() -> String {
        let visible = contentView.bounds
        let content = photo.frame.size
        guard content.width > 0, content.height > 0 else { return "zoom none" }
        let x = visible.minX / content.width, y = visible.minY / content.height
        let w = visible.width / content.width, h = visible.height / content.height
        let fitted = NSRect(x: (bounds.width - content.width) / 2, y: (bounds.height - content.height) / 2,
                            width: content.width, height: content.height)
        return String(format: "zoom s=%.3f vis=%.4f,%.4f,%.4f,%.4f fit=%.1f,%.1f,%.1f,%.1f view=%.1f,%.1f pinchOffCentre=%.2f pinchDrift=%.2f",
                      magnification, x, y, w, h, fitted.minX, fitted.minY, fitted.width, fitted.height,
                      bounds.width, bounds.height, lastPinchOffCentre, lastPinchDrift)
    }
    #endif
}

#if DEBUG
private final class PhotoZoomDebugElement: NSAccessibilityElement {
    private weak var owner: PhotoZoomScrollView?

    init(owner: PhotoZoomScrollView) {
        self.owner = owner
        super.init()
        setAccessibilityRole(.staticText)
        setAccessibilityParent(owner)
    }

    override func accessibilityIdentifier() -> String { "debug.viewerZoom" }
    override func accessibilityLabel() -> String? { MainActor.assumeIsolated { owner?.debugDescriptionForTests() } }
    override func accessibilityFrame() -> NSRect {
        MainActor.assumeIsolated {
            guard let owner, let window = owner.window else { return .zero }
            return window.convertToScreen(owner.convert(NSRect(x: 0, y: 0, width: 1, height: 1), to: nil))
        }
    }
}
#endif
