import AppKit
import MomentsCore
import QuartzCore
import SwiftUI

/// Pure Frame-0 geometry and normalized crop helpers shared by Mac GPU hero
/// flights (`ChapterFlight`, `ViewerFlight`, and `MapZoom`).
enum MacHeroLayout {
    /// Default `PhotoViewer` layout constants matching `PhotoViewer.swift`.
    static let viewerHeaderBarHeight: CGFloat = 46
    static let viewerInfoPanelWidth: CGFloat = 340
    static let viewerCardPaddingRatio: CGFloat = 0.03
    static let viewerCardPaddingMinimum: CGFloat = 12
    static let viewerCardPaddingMaximum: CGFloat = 40
    static let viewerPhotoInset: CGFloat = 32

    /// Proportional inset around the floating `PhotoViewer` card: 3% of the
    /// window's shorter side, clamped to 12–40 pt and rounded to whole points.
    static func viewerCardPadding(for size: CGSize) -> CGFloat {
        let shortSide = min(size.width, size.height)
        guard shortSide > 0 else { return viewerCardPaddingMinimum }
        let raw = (shortSide * viewerCardPaddingRatio).rounded()
        return min(max(raw, viewerCardPaddingMinimum), viewerCardPaddingMaximum)
    }

    static func viewerCardPadding(for bounds: CGRect) -> CGFloat {
        viewerCardPadding(for: bounds.size)
    }

    /// Predicts where `ChapterCover` lands on Frame 0 before `TripDetailView`
    /// mounts, subtracting the classic scrollbar width when macOS uses legacy
    /// scrollbars so the cover width matches to 0.0 pt without mid-air retargeting.
    static func predictedCoverFrame(
        pageBounds: CGRect,
        coverHeight: CGFloat,
        scrollerStyle: NSScroller.Style = NSScroller.preferredScrollerStyle,
        legacyScrollerWidth: CGFloat = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
    ) -> CGRect? {
        guard pageBounds.width >= 1, coverHeight >= 1 else { return nil }
        let scrollerInset: CGFloat = scrollerStyle == .legacy ? max(0, legacyScrollerWidth) : 0
        let width: CGFloat = max(1, pageBounds.width - scrollerInset)
        return CGRect(x: pageBounds.minX, y: pageBounds.minY, width: width, height: coverHeight)
    }

    /// Aspect-fit size of `size` inside `bounds`, matching `PhotoViewer.fittedSize`.
    static func fittedSize(_ size: CGSize, in bounds: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    /// Deterministically computes `PhotoViewer`'s image area size inside
    /// `windowBounds` on Frame 0 so `PhotoViewer` and `ViewerFlight` agree on
    /// layout immediately without a `.zero`-size intermediate frame.
    static func viewerImageAreaSize(
        in windowBounds: CGRect,
        headerBarHeight: CGFloat = viewerHeaderBarHeight,
        infoPanelWidth: CGFloat = viewerInfoPanelWidth,
        cardPadding: CGFloat? = nil,
        bottomInset: CGFloat = 0
    ) -> CGSize {
        let inset = cardPadding ?? viewerCardPadding(for: windowBounds)
        let areaWidth = max(0, windowBounds.width - 2 * inset - infoPanelWidth)
        let areaHeight = max(0, windowBounds.height - 2 * inset - headerBarHeight - bottomInset)
        return CGSize(width: areaWidth, height: areaHeight)
    }

    /// Deterministically predicts `PhotoViewer`'s fitted photo rect in window
    /// coordinates on Frame 0 so `ViewerFlight` launches immediately without
    /// waiting 2–3 frames for `GeometryReader`.
    static func predictedViewerPhotoRect(
        imageSize: CGSize,
        in windowBounds: CGRect,
        headerBarHeight: CGFloat = viewerHeaderBarHeight,
        infoPanelWidth: CGFloat = viewerInfoPanelWidth,
        cardPadding: CGFloat? = nil,
        photoInset: CGFloat = viewerPhotoInset,
        bottomInset: CGFloat = 0
    ) -> CGRect? {
        guard imageSize.width > 0, imageSize.height > 0,
              windowBounds.width > 0, windowBounds.height > 0 else { return nil }
        let inset = cardPadding ?? viewerCardPadding(for: windowBounds)
        let areaX = windowBounds.minX + inset
        let areaY = windowBounds.minY + inset + headerBarHeight
        let area = viewerImageAreaSize(
            in: windowBounds,
            headerBarHeight: headerBarHeight,
            infoPanelWidth: infoPanelWidth,
            cardPadding: inset,
            bottomInset: bottomInset
        )
        guard area.width > 2 * photoInset, area.height > 2 * photoInset else { return nil }
        let available = CGSize(width: area.width - 2 * photoInset, height: area.height - 2 * photoInset)
        let fitted = fittedSize(imageSize, in: available)
        guard fitted.width >= 1, fitted.height >= 1 else { return nil }
        let x = areaX + (area.width - fitted.width) / 2
        let y = areaY + (area.height - fitted.height) / 2
        return CGRect(x: x, y: y, width: fitted.width, height: fitted.height)
    }

    /// Normalized `[0, 1] × [0, 1]` top-left `CALayer.contentsRect` showing the
    /// exact aspect-filled sub-region of `imageSize` inside `boxSize` anchored
    /// around `focus` (matching `FocusedFill` and `CoverCrop.visibleNormalizedRect`).
    static func contentsRect(imageSize: CGSize, boxSize: CGSize, focus: CoverFocus) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0,
              boxSize.width > 0, boxSize.height > 0 else {
            return CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        let rect = CoverCrop.visibleNormalizedRect(
            imageSize: CoverCrop.Size(width: Double(imageSize.width), height: Double(imageSize.height)),
            boxSize: CoverCrop.Size(width: Double(boxSize.width), height: Double(boxSize.height)),
            focus: focus
        )
        return CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
    }

    /// Extracts a `CGImage` from an already-decoded `NSImage` in O(1) without
    /// touching disk.
    static func cgImage(from image: NSImage?) -> CGImage? {
        guard let image else { return nil }
        var proposed = CGRect(origin: .zero, size: image.size)
        return image.cgImage(forProposedRect: &proposed, context: nil, hints: nil)
    }

    /// Pixel size of a decoded image for exact aspect-ratio calculations.
    static func imageSize(of image: NSImage?, cgImage: CGImage?) -> CGSize {
        if let cgImage, cgImage.width > 0, cgImage.height > 0 {
            return CGSize(width: cgImage.width, height: cgImage.height)
        }
        if let image, image.size.width > 0, image.size.height > 0 {
            return image.size
        }
        return .zero
    }

    /// Within half a point on all four edges.
    static func isClose(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 0.5
            && abs(a.minY - b.minY) < 0.5
            && abs(a.width - b.width) < 0.5
            && abs(a.height - b.height) < 0.5
    }
}

/// One backing print card behind the hero photo during chapter open/close.
struct MacHeroBackPrint: Equatable {
    let id: String
    let image: NSImage?
    /// Local coordinates inside the compositor view.
    let rect: CGRect
    /// Resting angle in degrees.
    let rotation: Double
    /// `-1` steps left, `+1` steps right.
    let side: CGFloat
    let stepAside: CGFloat
    let extraTurn: Double
    let border: CGFloat

    static func == (lhs: MacHeroBackPrint, rhs: MacHeroBackPrint) -> Bool {
        lhs.id == rhs.id
            && lhs.image === rhs.image
            && lhs.rect == rhs.rect
            && lhs.rotation == rhs.rotation
            && lhs.side == rhs.side
            && lhs.stepAside == rhs.stepAside
            && lhs.extraTurn == rhs.extraTurn
            && lhs.border == rhs.border
    }
}

/// Where the paper and the photo of a chapter's flight are at one moment, in
/// the compositor view's own coordinates.
struct MacHeroPose: Equatable {
    let photo: CGRect
    let sheet: CGRect
    let sheetCornerRadius: CGFloat
    let sheetOpacity: Double
    /// How far the photo is from its start (0) to its end (1).
    let share: CGFloat
}

/// Declarative specification for one GPU-composited `CALayer` hero flight.
struct MacHeroCardSpec: Equatable {
    let id: String
    let image: NSImage?
    let solidFill: CGColor?
    /// Local coordinates inside the compositor view.
    let fromRect: CGRect
    let fromRotation: Double
    let fromBorder: CGFloat
    let fromCornerRadius: CGFloat
    let fromFocus: CoverFocus
    /// Local coordinates; `nil` while waiting for a late target frame.
    let toRect: CGRect?
    let toRotation: Double
    let toBorder: CGFloat
    let toCornerRadius: CGFloat
    let toFocus: CoverFocus
    let step: MotionStep
    let showsShadow: Bool
    let shadowOpacity: Float
    let shadowRadius: CGFloat
    /// SwiftUI top-down shadow offset (`+height` casts downward).
    let shadowOffset: CGSize
    let backs: [MacHeroBackPrint]
    /// `false` on open (backs start at rest and step aside/fade out);
    /// `true` on close (backs start stepped aside and return after `backsReturnDelay`).
    let backsStepAsideOnStart: Bool
    let backsReturnDelay: Double
    /// `true` for `MapZoom`: reveal destination on spring arrival, then fade out.
    let fadeOutOnArrival: Bool
    /// `true` when the flight gives up waiting and fades out cleanly.
    let isFadingOut: Bool
    /// `true` for a chapter card: nothing plays by itself; the paper and the
    /// photo stand still until `MacHeroCompositorView.play(_:duration:)`.
    var isPlaced: Bool = false
    /// `false` when only the paper flies.
    var showsPhoto: Bool = true

    static func == (lhs: MacHeroCardSpec, rhs: MacHeroCardSpec) -> Bool {
        lhs.id == rhs.id
            && lhs.image === rhs.image
            && lhs.solidFill == rhs.solidFill
            && lhs.fromRect == rhs.fromRect
            && lhs.fromRotation == rhs.fromRotation
            && lhs.fromBorder == rhs.fromBorder
            && lhs.fromCornerRadius == rhs.fromCornerRadius
            && lhs.fromFocus == rhs.fromFocus
            && lhs.toRect == rhs.toRect
            && lhs.toRotation == rhs.toRotation
            && lhs.toBorder == rhs.toBorder
            && lhs.toCornerRadius == rhs.toCornerRadius
            && lhs.toFocus == rhs.toFocus
            && lhs.step == rhs.step
            && lhs.showsShadow == rhs.showsShadow
            && lhs.shadowOpacity == rhs.shadowOpacity
            && lhs.shadowRadius == rhs.shadowRadius
            && lhs.shadowOffset == rhs.shadowOffset
            && lhs.backs == rhs.backs
            && lhs.backsStepAsideOnStart == rhs.backsStepAsideOnStart
            && lhs.backsReturnDelay == rhs.backsReturnDelay
            && lhs.fadeOutOnArrival == rhs.fadeOutOnArrival
            && lhs.isFadingOut == rhs.isFadingOut
            && lhs.isPlaced == rhs.isPlaced
            && lhs.showsPhoto == rhs.showsPhoto
    }
}

/// Unified AppKit `CALayer` GPU hero presenter shared by `ChapterFlight`,
/// `ViewerFlight`, and `MapZoom`.
///
/// Drives `bounds`, `position`, `transform.rotation.z`, `cornerRadius`,
/// `opacity`, and `contentsRect` with `CASpringAnimation(perceptualDuration:bounce:)`
/// sourced exclusively from `MotionStep.*.tempo(on: .mac)`. Core Animation runs
/// the spring directly in the Render Server at 120Hz, completely decoupled from
/// SwiftUI layout and view-graph diffing.
///
/// A chapter card is the exception (`isPlaced`): its page moves with it, so the
/// flight gives both the same keyframes in one transaction (`play(_:duration:)`).
struct MacHeroCompositor: NSViewRepresentable {
    let spec: MacHeroCardSpec
    /// Hands over the view, for a flight that places the layers itself.
    var onView: (@MainActor (MacHeroCompositorView) -> Void)? = nil
    /// Fires on the exact frame the spring lands (before any optional fade-out).
    var onReachedTarget: (@MainActor (_ flightID: String) -> Void)? = nil
    /// Fires when the full flight leg (and optional fade-out) finishes.
    var onComplete: (@MainActor (_ flightID: String, _ isClosing: Bool) -> Void)? = nil

    func makeNSView(context: Context) -> MacHeroCompositorView {
        let view = MacHeroCompositorView()
        view.onReachedTarget = onReachedTarget
        view.onComplete = onComplete
        view.apply(spec: spec)
        onView?(view)
        return view
    }

    func updateNSView(_ nsView: MacHeroCompositorView, context: Context) {
        nsView.onReachedTarget = onReachedTarget
        nsView.onComplete = onComplete
        nsView.apply(spec: spec)
        onView?(nsView)
    }

    static func dismantleNSView(_ nsView: MacHeroCompositorView, coordinator: ()) {
        nsView.reset()
    }
}

/// Flipped, non-interactive `NSView` owning the GPU `CALayer` sublayers for one
/// active hero flight.
final class MacHeroCompositorView: NSView {
    override var isFlipped: Bool { true }

    var onReachedTarget: (@MainActor (_ flightID: String) -> Void)?
    var onComplete: (@MainActor (_ flightID: String, _ isClosing: Bool) -> Void)?

    private struct HeroStartSnapshot {
        let bounds: CGRect
        let position: CGPoint
        let rotation: CGFloat
        let containerCornerRadius: CGFloat
        let photoBounds: CGRect
        let photoPosition: CGPoint
        let photoContentsRect: CGRect
        let photoCornerRadius: CGFloat
        let paperBounds: CGRect
        let paperPosition: CGPoint
        let paperOpacity: Float
    }

    private var activeFlightID: String?
    private var activeLegID: Int = 0
    private var currentSpec: MacHeroCardSpec?
    private var pendingSpec: MacHeroCardSpec?
    private var currentTargetRect: CGRect?
    private var currentTargetFocus: CoverFocus?
    private var currentTargetBorder: CGFloat = 0
    private var currentTargetRotation: Double = 0
    private var currentStep: MotionStep = .open
    private var hasAnimatedHero: Bool = false
    private var firstLegStartedAt: CFTimeInterval = 0
    #if DEBUG
    private var activeLegStartedAt: CFTimeInterval = 0
    #endif
    private var activeLegStart: HeroStartSnapshot?
    private var backsMountedCount: Int = 0
    private var backsAnimated: Bool = false
    private var hasStartedFadeOut: Bool = false

    private var imagePixelSize: CGSize = .zero
    private var backContainers: [CALayer] = []
    private let sheetLayer = CALayer()
    private let heroContainer = CALayer()
    private let heroPaperLayer = CALayer()
    private let heroPhotoLayer = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateLayerScales()
        if window != nil, let pending = pendingSpec {
            pendingSpec = nil
            apply(spec: pending)
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateLayerScales()
    }

    /// Current unrotated hero container rect (`position` ± `bounds.size / 2`)
    /// in this view's flipped local coordinates, matching `fromRect`/`toRect`.
    var currentHeroLocalFrame: CGRect {
        Self.unrotatedRect(of: heroContainer)
    }

    /// Current unrotated hero container presentation rect in flipped local coordinates.
    var currentHeroPresentationFrame: CGRect {
        Self.unrotatedRect(of: heroContainer.presentation() ?? heroContainer)
    }

    /// Current hero container presentation bounding frame (`presentation()?.frame`) in flipped local coordinates.
    var currentHeroPresentationBoundingFrame: CGRect {
        (heroContainer.presentation() ?? heroContainer).frame
    }

    /// Current normalized `contentsRect` of the flying photo presentation layer.
    var currentHeroPhotoPresentationContentsRect: CGRect {
        (heroPhotoLayer.presentation() ?? heroPhotoLayer).contentsRect
    }

    /// True when Core Animation has live presentation layers for the hero flight.
    var hasActiveHeroPresentationLayer: Bool {
        heroContainer.presentation() != nil && heroPhotoLayer.presentation() != nil
    }

    /// Current unrotated back-print frames in this view's flipped local coordinates.
    var currentBackLocalFrames: [CGRect] {
        backContainers.map(Self.unrotatedRect(of:))
    }

    private static func unrotatedRect(of layer: CALayer) -> CGRect {
        CGRect(
            x: layer.position.x - layer.bounds.width / 2,
            y: layer.position.y - layer.bounds.height / 2,
            width: layer.bounds.width,
            height: layer.bounds.height
        )
    }

    /// Converts the hero container rect into top-down window coordinates
    /// (matching SwiftUI's `.global` coordinate space) using AppKit's live
    /// `convert(_:to: nil)` transform.
    func currentHeroWindowRectTopDown(usePresentation: Bool = false) -> CGRect? {
        guard let contentHeight = window?.contentView?.bounds.height, contentHeight > 0 else { return nil }
        let localRect = usePresentation ? currentHeroPresentationFrame : currentHeroLocalFrame
        let appKitWinRect = convert(localRect, to: nil)
        return CGRect(
            x: appKitWinRect.minX,
            y: contentHeight - appKitWinRect.maxY,
            width: appKitWinRect.width,
            height: appKitWinRect.height
        )
    }

    private var currentBackingScale: CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }

    private func updateLayerScales() {
        let scale = currentBackingScale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contentsScale = scale
        heroContainer.contentsScale = scale
        heroPaperLayer.contentsScale = scale
        heroPhotoLayer.contentsScale = scale
        for back in backContainers {
            back.contentsScale = scale
            back.sublayers?.forEach { $0.contentsScale = scale }
        }
        CATransaction.commit()
    }

    func reset() {
        activeLegID &+= 1
        activeFlightID = nil
        currentSpec = nil
        pendingSpec = nil
        currentTargetRect = nil
        currentTargetFocus = nil
        hasAnimatedHero = false
        firstLegStartedAt = 0
        #if DEBUG
        activeLegStartedAt = 0
        #endif
        activeLegStart = nil
        backsAnimated = false
        hasStartedFadeOut = false
        backsMountedCount = 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        heroContainer.removeAllAnimations()
        heroPaperLayer.removeAllAnimations()
        heroPhotoLayer.removeAllAnimations()
        heroContainer.removeFromSuperlayer()
        sheetLayer.removeAllAnimations()
        sheetLayer.removeFromSuperlayer()
        for back in backContainers {
            back.removeAllAnimations()
            back.removeFromSuperlayer()
        }
        backContainers.removeAll()
        layer?.removeAllAnimations()
        layer?.opacity = 1
        CATransaction.commit()
    }

    func apply(spec: MacHeroCardSpec) {
        guard let root = layer else { return }

        if activeFlightID != spec.id {
            setupFreshFlight(spec, in: root)
        }

        if spec.isPlaced {
            currentSpec = spec
            return
        }

        // Late-arriving back prints (off-screen close landing once shelf reports card).
        if backsMountedCount == 0, !spec.backs.isEmpty {
            mountBackLayers(spec.backs, steppedAside: spec.backsStepAsideOnStart, in: root)
        }

        // Do not ignite Core Animation springs before the view attaches to a
        // window's `CAContext`; hold cleanly at `fromRect` and ignite inside
        // `viewDidMoveToWindow()` so 100% of the spring plays visibly on screen.
        guard window != nil else {
            currentSpec = spec
            pendingSpec = spec
            return
        }
        pendingSpec = nil

        if spec.isFadingOut {
            guard !hasStartedFadeOut else { return }
            hasStartedFadeOut = true
            startFadeOut(flightID: spec.id, isClosing: spec.step == .close, in: root)
            return
        }

        // Open flights animate backing prints stepping aside right away on Frame 0,
        // even if `toRect` were deferred.
        if !spec.backsStepAsideOnStart, !backsAnimated, !backContainers.isEmpty {
            animateBacksForOpen(spec.backs)
        }

        guard let targetRect = spec.toRect, targetRect.width >= 1, targetRect.height >= 1 else {
            currentSpec = spec
            return
        }

        let targetChanged: Bool = {
            guard let existing = currentTargetRect else { return true }
            if !MacHeroLayout.isClose(existing, targetRect) { return true }
            if currentStep != spec.step { return true }
            if abs(currentTargetBorder - spec.toBorder) >= 0.25 { return true }
            if abs(currentTargetRotation - spec.toRotation) >= 0.1 { return true }
            if currentTargetFocus != spec.toFocus { return true }
            return false
        }()

        guard targetChanged else {
            currentSpec = spec
            return
        }

        currentSpec = spec
        currentTargetRect = targetRect
        currentTargetFocus = spec.toFocus
        currentTargetBorder = spec.toBorder
        currentTargetRotation = spec.toRotation
        currentStep = spec.step

        animateHero(to: targetRect, spec: spec)
    }

    private func setupFreshFlight(_ spec: MacHeroCardSpec, in root: CALayer) {
        reset()
        activeFlightID = spec.id
        currentSpec = spec
        currentStep = spec.step

        let cgImage = MacHeroLayout.cgImage(from: spec.image)
        imagePixelSize = MacHeroLayout.imageSize(of: spec.image, cgImage: cgImage)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.opacity = 1

        if spec.isPlaced {
            sheetLayer.cornerCurve = .continuous
            sheetLayer.backgroundColor = Paper.cgColor(Paper.canvas)
            sheetLayer.opacity = 0
            sheetLayer.shadowColor = Paper.cgColor(Paper.shadow)
            sheetLayer.shadowOpacity = 0.14
            sheetLayer.shadowRadius = 6
            // Core Animation shadowOffset uses Quartz bottom-up Y on macOS.
            sheetLayer.shadowOffset = CGSize(width: 0, height: -3)
            root.addSublayer(sheetLayer)
        }

        if !spec.backs.isEmpty {
            mountBackLayers(spec.backs, steppedAside: spec.backsStepAsideOnStart, in: root)
        }

        heroContainer.removeAllAnimations()
        heroPaperLayer.removeAllAnimations()
        heroPhotoLayer.removeAllAnimations()
        heroPaperLayer.removeFromSuperlayer()
        heroPhotoLayer.removeFromSuperlayer()

        let fromBounds = CGRect(origin: .zero, size: spec.fromRect.size)
        let fromPosition = CGPoint(x: spec.fromRect.midX, y: spec.fromRect.midY)
        let fromRadians = CGFloat(spec.fromRotation * .pi / 180)

        heroContainer.bounds = fromBounds
        heroContainer.position = fromPosition
        heroContainer.transform = CATransform3DMakeRotation(fromRadians, 0, 0, 1)
        heroContainer.opacity = 1
        heroContainer.cornerCurve = .continuous

        if let cgImage {
            let usesPaperBacking = spec.fromBorder > 0 || spec.toBorder > 0
            heroContainer.backgroundColor = nil
            heroContainer.masksToBounds = false
            heroContainer.cornerRadius = 0

            if usesPaperBacking {
                heroContainer.shadowOpacity = 0
                heroPaperLayer.bounds = fromBounds
                heroPaperLayer.position = CGPoint(x: fromBounds.midX, y: fromBounds.midY)
                heroPaperLayer.backgroundColor = Paper.cgColor(Paper.printPaper)
                heroPaperLayer.opacity = spec.fromBorder > 0 ? 1 : 0
                heroPaperLayer.shadowColor = Paper.cgColor(Paper.shadow)
                heroPaperLayer.shadowOpacity = 0.14
                heroPaperLayer.shadowRadius = 6
                // Core Animation shadowOffset uses Quartz bottom-up Y on macOS.
                heroPaperLayer.shadowOffset = CGSize(width: 0, height: -3)
                heroContainer.addSublayer(heroPaperLayer)
            } else if spec.showsShadow {
                heroContainer.shadowColor = Paper.cgColor(Paper.shadow)
                heroContainer.shadowOpacity = spec.shadowOpacity
                heroContainer.shadowRadius = spec.shadowRadius
                heroContainer.shadowOffset = CGSize(width: spec.shadowOffset.width, height: -spec.shadowOffset.height)
            } else {
                heroContainer.shadowOpacity = 0
            }

            let photoFrame = insetRect(in: fromBounds, by: spec.fromBorder)
            heroPhotoLayer.bounds = CGRect(origin: .zero, size: photoFrame.size)
            heroPhotoLayer.position = CGPoint(x: photoFrame.midX, y: photoFrame.midY)
            heroPhotoLayer.contents = cgImage
            heroPhotoLayer.contentsGravity = .resize
            heroPhotoLayer.contentsRect = MacHeroLayout.contentsRect(
                imageSize: imagePixelSize,
                boxSize: photoFrame.size,
                focus: spec.fromFocus
            )
            heroPhotoLayer.backgroundColor = Paper.cgColor(Paper.well)
            heroPhotoLayer.cornerRadius = spec.fromCornerRadius
            heroPhotoLayer.cornerCurve = .continuous
            heroPhotoLayer.masksToBounds = true
            heroContainer.addSublayer(heroPhotoLayer)
        } else {
            // Solid warm-paper card (e.g. MapZoom) or fallback when image is nil.
            heroContainer.backgroundColor = spec.solidFill ?? Paper.cgColor(Paper.well)
            heroContainer.cornerRadius = spec.fromCornerRadius
            heroContainer.masksToBounds = true
            heroContainer.shadowOpacity = 0
        }

        if spec.showsPhoto { root.addSublayer(heroContainer) }
        updateLayerScales()
        CATransaction.commit()
    }

    private func mountBackLayers(_ backs: [MacHeroBackPrint], steppedAside: Bool, in root: CALayer) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for back in backs {
            let container = CALayer()
            let size = back.rect.size
            let bounds = CGRect(origin: .zero, size: size)
            let dx = steppedAside ? back.side * back.stepAside : 0
            let angleDeg = back.rotation + (steppedAside ? Double(back.side) * back.extraTurn : 0)
            container.bounds = bounds
            container.position = CGPoint(x: back.rect.midX + dx, y: back.rect.midY)
            container.transform = CATransform3DMakeRotation(CGFloat(angleDeg * .pi / 180), 0, 0, 1)
            container.backgroundColor = Paper.cgColor(Paper.printPaper)
            container.shadowColor = Paper.cgColor(Paper.shadow)
            container.shadowOpacity = 0.14
            container.shadowRadius = 6
            // Core Animation shadowOffset uses Quartz bottom-up Y on macOS.
            container.shadowOffset = CGSize(width: 0, height: -3)
            container.opacity = steppedAside ? 0 : 1

            let photoLayer = CALayer()
            let inner = insetRect(in: bounds, by: back.border)
            photoLayer.frame = inner
            photoLayer.backgroundColor = Paper.cgColor(Paper.well)
            photoLayer.masksToBounds = true
            if let cgImage = MacHeroLayout.cgImage(from: back.image) {
                let pixelSize = MacHeroLayout.imageSize(of: back.image, cgImage: cgImage)
                photoLayer.contents = cgImage
                photoLayer.contentsGravity = .resize
                photoLayer.contentsRect = MacHeroLayout.contentsRect(
                    imageSize: pixelSize,
                    boxSize: inner.size,
                    focus: CoverFocus(x: 0.5, y: 0.5)
                )
            }
            container.addSublayer(photoLayer)
            if heroContainer.superlayer === root {
                root.insertSublayer(container, below: heroContainer)
            } else {
                root.addSublayer(container)
            }
            backContainers.append(container)
        }
        backsMountedCount = backContainers.count
        updateLayerScales()
        CATransaction.commit()
    }

    private func animateBacksForOpen(_ backs: [MacHeroBackPrint]) {
        backsAnimated = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, back) in backs.enumerated() where index < backContainers.count {
            let container = backContainers[index]
            let fromX = container.presentation()?.position.x ?? container.position.x
            let toX = back.rect.midX + back.side * back.stepAside
            let fromRot = currentRotationZ(of: container)
            let toRot = CGFloat((back.rotation + Double(back.side) * back.extraTurn) * .pi / 180)
            let fromOpacity = container.presentation()?.opacity ?? container.opacity

            let moveX = Self.springFloat(keyPath: "position.x", from: fromX, to: toX, step: .open)
            let spin = Self.springFloat(keyPath: "transform.rotation.z", from: fromRot, to: toRot, step: .open)
            let fade = Self.springFloat(keyPath: "opacity", from: CGFloat(fromOpacity), to: 0, step: .quick)

            container.position.x = toX
            container.transform = CATransform3DMakeRotation(toRot, 0, 0, 1)
            container.opacity = 0

            container.add(moveX, forKey: "hero.back.x")
            container.add(spin, forKey: "hero.back.rot")
            container.add(fade, forKey: "hero.back.opacity")
        }
        CATransaction.commit()
    }

    private func animateHero(to targetRect: CGRect, spec: MacHeroCardSpec) {
        activeLegID &+= 1
        let legID = activeLegID
        let flightID = spec.id
        let isClosing = spec.step == .close
        let fadeOutOnArrival = spec.fadeOutOnArrival
        let now = CACurrentMediaTime()

        // Capture the true visual start state:
        // - Before the first animation leg starts (`!hasAnimatedHero`), the model
        //   layers hold `fromRect` / `fromFocus` / `fromBorder` from `setupFreshFlight`.
        // - If a retarget arrives before the FIRST leg has committed and rendered
        //   at least one frame (`now - firstLegStartedAt < 0.016`, e.g. a same-frame
        //   layout pass before Core Animation commits), fall back to `activeLegStart`
        //   rather than the already-mutated model layer (`targetRect`), which would
        //   otherwise erase the takeoff flight.
        // - Once at least one frame has elapsed (`useLivePresentation`), sample the
        //   live `presentation()` layer, or continue from the current model layer if
        //   `presentation()` is nil (never snap back to `activeLegStart`, which
        //   would restart the flight from the small origin card mid-air).
        #if DEBUG
        let prevLegStartedAt = activeLegStartedAt
        #endif
        let useLivePresentation = hasAnimatedHero && (now - firstLegStartedAt) >= 0.016
        let heroPres = useLivePresentation ? heroContainer.presentation() : nil
        let photoPres = useLivePresentation ? heroPhotoLayer.presentation() : nil
        let paperPres = useLivePresentation ? heroPaperLayer.presentation() : nil
        let priorStart = (hasAnimatedHero && !useLivePresentation) ? activeLegStart : nil

        let currentBounds = heroPres?.bounds ?? priorStart?.bounds ?? heroContainer.bounds
        let currentPos = heroPres?.position ?? priorStart?.position ?? heroContainer.position
        let currentRot: CGFloat = {
            if let heroPres {
                return (heroPres.value(forKeyPath: "transform.rotation.z") as? NSNumber).map { CGFloat($0.doubleValue) } ?? 0
            }
            if let priorStart {
                return priorStart.rotation
            }
            return currentRotationZ(of: heroContainer)
        }()
        let curContainerCorner = heroPres?.cornerRadius ?? priorStart?.containerCornerRadius ?? heroContainer.cornerRadius

        let curInnerBounds = photoPres?.bounds ?? priorStart?.photoBounds ?? heroPhotoLayer.bounds
        let curInnerPos = photoPres?.position ?? priorStart?.photoPosition ?? heroPhotoLayer.position
        let curContentsRect = photoPres?.contentsRect ?? priorStart?.photoContentsRect ?? heroPhotoLayer.contentsRect
        let curPhotoCorner = photoPres?.cornerRadius ?? priorStart?.photoCornerRadius ?? heroPhotoLayer.cornerRadius

        let curPaperBounds = paperPres?.bounds ?? priorStart?.paperBounds ?? heroPaperLayer.bounds
        let curPaperPos = paperPres?.position ?? priorStart?.paperPosition ?? heroPaperLayer.position
        let curPaperOpacity = paperPres?.opacity ?? priorStart?.paperOpacity ?? heroPaperLayer.opacity

        activeLegStart = HeroStartSnapshot(
            bounds: currentBounds,
            position: currentPos,
            rotation: currentRot,
            containerCornerRadius: curContainerCorner,
            photoBounds: curInnerBounds,
            photoPosition: curInnerPos,
            photoContentsRect: curContentsRect,
            photoCornerRadius: curPhotoCorner,
            paperBounds: curPaperBounds,
            paperPosition: curPaperPos,
            paperOpacity: curPaperOpacity
        )
        if !hasAnimatedHero {
            firstLegStartedAt = now
        }
        hasAnimatedHero = true
        #if DEBUG
        activeLegStartedAt = now
        #endif

        let targetBounds = CGRect(origin: .zero, size: targetRect.size)
        let targetPos = CGPoint(x: targetRect.midX, y: targetRect.midY)
        let targetRot = CGFloat(spec.toRotation * .pi / 180)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.activeFlightID == flightID, self.activeLegID == legID else { return }
                self.onReachedTarget?(flightID)
                if fadeOutOnArrival, let root = self.layer {
                    self.startFadeOut(flightID: flightID, isClosing: isClosing, in: root)
                } else {
                    self.onComplete?(flightID, isClosing)
                }
            }
        }

        // Container bounds, position, rotation.
        let boundsAnim = Self.springRect(keyPath: "bounds", from: currentBounds, to: targetBounds, step: spec.step)
        let posAnim = Self.springPoint(keyPath: "position", from: currentPos, to: targetPos, step: spec.step)
        let rotAnim = Self.springFloat(keyPath: "transform.rotation.z", from: currentRot, to: targetRot, step: spec.step)
        #if DEBUG
        ViewerOpenMetrics.shared.recordAnimateHero(
            legID: legID,
            dtMs: prevLegStartedAt > 0 ? (now - prevLegStartedAt) * 1000 : -1,
            useLivePres: useLivePresentation,
            fromW: currentBounds.width,
            toW: targetBounds.width,
            target: targetRect,
            settlingDuration: boundsAnim.settlingDuration
        )
        #endif

        heroContainer.bounds = targetBounds
        heroContainer.position = targetPos
        heroContainer.transform = CATransform3DMakeRotation(targetRot, 0, 0, 1)

        heroContainer.add(boundsAnim, forKey: "hero.bounds")
        heroContainer.add(posAnim, forKey: "hero.position")
        heroContainer.add(rotAnim, forKey: "hero.rotation")

        if heroPhotoLayer.superlayer === heroContainer {
            let targetInner = insetRect(in: targetBounds, by: spec.toBorder)
            let targetInnerBounds = CGRect(origin: .zero, size: targetInner.size)
            let targetInnerPos = CGPoint(x: targetInner.midX, y: targetInner.midY)
            let targetContentsRect = MacHeroLayout.contentsRect(
                imageSize: imagePixelSize,
                boxSize: targetInner.size,
                focus: spec.toFocus
            )

            heroPhotoLayer.bounds = targetInnerBounds
            heroPhotoLayer.position = targetInnerPos
            heroPhotoLayer.contentsRect = targetContentsRect
            heroPhotoLayer.cornerRadius = spec.toCornerRadius

            heroPhotoLayer.add(Self.springRect(keyPath: "bounds", from: curInnerBounds, to: targetInnerBounds, step: spec.step), forKey: "hero.photo.bounds")
            heroPhotoLayer.add(Self.springPoint(keyPath: "position", from: curInnerPos, to: targetInnerPos, step: spec.step), forKey: "hero.photo.position")
            heroPhotoLayer.add(Self.springRect(keyPath: "contentsRect", from: curContentsRect, to: targetContentsRect, step: spec.step), forKey: "hero.photo.contentsRect")
            if abs(curPhotoCorner - spec.toCornerRadius) > 0.05 {
                heroPhotoLayer.add(Self.springFloat(keyPath: "cornerRadius", from: curPhotoCorner, to: spec.toCornerRadius, step: spec.step), forKey: "hero.photo.cornerRadius")
            }

            if heroPaperLayer.superlayer === heroContainer {
                let targetPaperOpacity: Float = spec.toBorder > 0 ? 1 : 0
                let targetPaperPos = CGPoint(x: targetBounds.midX, y: targetBounds.midY)

                heroPaperLayer.bounds = targetBounds
                heroPaperLayer.position = targetPaperPos
                heroPaperLayer.opacity = targetPaperOpacity

                heroPaperLayer.add(Self.springRect(keyPath: "bounds", from: curPaperBounds, to: targetBounds, step: spec.step), forKey: "hero.paper.bounds")
                heroPaperLayer.add(Self.springPoint(keyPath: "position", from: curPaperPos, to: targetPaperPos, step: spec.step), forKey: "hero.paper.position")
                heroPaperLayer.add(Self.springFloat(keyPath: "opacity", from: CGFloat(curPaperOpacity), to: CGFloat(targetPaperOpacity), step: spec.step), forKey: "hero.paper.opacity")
            }
        } else {
            heroContainer.cornerRadius = spec.toCornerRadius
            if abs(curContainerCorner - spec.toCornerRadius) > 0.05 {
                heroContainer.add(Self.springFloat(keyPath: "cornerRadius", from: curContainerCorner, to: spec.toCornerRadius, step: spec.step), forKey: "hero.cornerRadius")
            }
        }

        // Closing chapter flight: return backing prints into place after `backsReturnDelay`
        // inside the SAME transaction so completion fires only after everything settles.
        if spec.backsStepAsideOnStart, !backsAnimated, !backContainers.isEmpty {
            backsAnimated = true
            let delay = spec.backsReturnDelay
            for (index, back) in spec.backs.enumerated() where index < backContainers.count {
                let container = backContainers[index]
                let fromX = container.presentation()?.position.x ?? container.position.x
                let toX = back.rect.midX
                let fromRot = currentRotationZ(of: container)
                let toRot = CGFloat(back.rotation * .pi / 180)
                let fromOpacity = container.presentation()?.opacity ?? container.opacity

                let moveX = Self.springFloat(keyPath: "position.x", from: fromX, to: toX, step: .move, delay: delay)
                let spin = Self.springFloat(keyPath: "transform.rotation.z", from: fromRot, to: toRot, step: .move, delay: delay)
                let fade = Self.springFloat(keyPath: "opacity", from: CGFloat(fromOpacity), to: 1, step: .quick, delay: delay)

                container.position.x = toX
                container.transform = CATransform3DMakeRotation(toRot, 0, 0, 1)
                container.opacity = 1

                container.add(moveX, forKey: "hero.back.x")
                container.add(spin, forKey: "hero.back.rot")
                container.add(fade, forKey: "hero.back.opacity")
            }
        }

        CATransaction.commit()
    }

    /// Puts the paper and the photo of a placed flight (`isPlaced`) somewhere.
    func place(_ pose: MacHeroPose) {
        guard let spec = currentSpec, spec.isPlaced else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for change in changes(for: pose, spec: spec) {
            change.layer.removeAnimation(forKey: ChapterFlightKeyframes.key(change.keyPath))
            change.layer.setValue(change.value, forKeyPath: change.keyPath)
        }
        CATransaction.commit()
    }

    /// Takes them through `poses`, evenly spaced in time, to the last one.
    func play(_ poses: [MacHeroPose], duration: Double) {
        guard let spec = currentSpec, spec.isPlaced, let last = poses.last else { return }
        let frames: [[PoseChange]] = poses.map { (pose: MacHeroPose) -> [PoseChange] in changes(for: pose, spec: spec) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, change) in changes(for: last, spec: spec).enumerated() {
            change.layer.setValue(change.value, forKeyPath: change.keyPath)
            let values: [Any] = frames.map { (frame: [PoseChange]) -> Any in frame[index].value }
            ChapterFlightKeyframes.add(change.keyPath, values: values, duration: duration, to: change.layer)
        }
        CATransaction.commit()
    }

    private struct PoseChange {
        let layer: CALayer
        let keyPath: String
        let value: NSValue
    }

    /// The same layers and key paths in the same order for every pose.
    private func changes(for pose: MacHeroPose, spec: MacHeroCardSpec) -> [PoseChange] {
        func mix(_ from: CGFloat, _ to: CGFloat) -> CGFloat { from + (to - from) * pose.share }
        func number(_ value: CGFloat) -> NSNumber { NSNumber(value: Double(value)) }

        let bounds = CGRect(origin: .zero, size: pose.photo.size)
        let middle = NSValue(point: CGPoint(x: bounds.midX, y: bounds.midY))
        let inner: CGRect = insetRect(in: bounds, by: mix(spec.fromBorder, spec.toBorder))
        let crop: CGRect = MacHeroLayout.contentsRect(
            imageSize: imagePixelSize,
            boxSize: inner.size,
            focus: CoverFocus(
                x: Double(mix(CGFloat(spec.fromFocus.x), CGFloat(spec.toFocus.x))),
                y: Double(mix(CGFloat(spec.fromFocus.y), CGFloat(spec.toFocus.y)))
            )
        )
        let turn: CGFloat = mix(CGFloat(spec.fromRotation), CGFloat(spec.toRotation)) * .pi / 180
        return [
            PoseChange(layer: sheetLayer, keyPath: "bounds", value: NSValue(rect: CGRect(origin: .zero, size: pose.sheet.size))),
            PoseChange(layer: sheetLayer, keyPath: "position", value: NSValue(point: CGPoint(x: pose.sheet.midX, y: pose.sheet.midY))),
            PoseChange(layer: sheetLayer, keyPath: "cornerRadius", value: number(pose.sheetCornerRadius)),
            PoseChange(layer: sheetLayer, keyPath: "opacity", value: NSNumber(value: pose.sheetOpacity)),
            PoseChange(layer: heroContainer, keyPath: "bounds", value: NSValue(rect: bounds)),
            PoseChange(layer: heroContainer, keyPath: "position", value: NSValue(point: CGPoint(x: pose.photo.midX, y: pose.photo.midY))),
            PoseChange(layer: heroContainer, keyPath: "transform.rotation.z", value: number(turn)),
            PoseChange(layer: heroPaperLayer, keyPath: "bounds", value: NSValue(rect: bounds)),
            PoseChange(layer: heroPaperLayer, keyPath: "position", value: middle),
            PoseChange(layer: heroPaperLayer, keyPath: "opacity", value: number(mix(spec.fromBorder > 0 ? 1 : 0, spec.toBorder > 0 ? 1 : 0))),
            PoseChange(layer: heroPhotoLayer, keyPath: "bounds", value: NSValue(rect: CGRect(origin: .zero, size: inner.size))),
            PoseChange(layer: heroPhotoLayer, keyPath: "position", value: middle),
            PoseChange(layer: heroPhotoLayer, keyPath: "contentsRect", value: NSValue(rect: crop)),
        ]
    }

    private func startFadeOut(flightID: String, isClosing: Bool, in root: CALayer) {
        activeLegID &+= 1
        let legID = activeLegID
        let fromOpacity = root.presentation()?.opacity ?? root.opacity

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.activeFlightID == flightID, self.activeLegID == legID else { return }
                self.onComplete?(flightID, isClosing)
            }
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = NSNumber(value: fromOpacity)
        fade.toValue = NSNumber(value: Float(0))
        fade.duration = MotionTiming.fadeOut
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        fade.fillMode = .backwards
        root.opacity = 0
        root.add(fade, forKey: "hero.fadeOut")
        CATransaction.commit()
    }

    private func insetRect(in bounds: CGRect, by border: CGFloat) -> CGRect {
        let clamped = max(0, min(border, min(bounds.width, bounds.height) / 2))
        return bounds.insetBy(dx: clamped, dy: clamped)
    }

    private func currentRotationZ(of layer: CALayer) -> CGFloat {
        let source = layer.presentation() ?? layer
        return (source.value(forKeyPath: "transform.rotation.z") as? NSNumber).map { CGFloat($0.doubleValue) } ?? 0
    }

    /// Creates a `CGRect` Core Animation spring explicitly boxed as `NSValue(rect:)`
    /// so QuartzCore interpolates `bounds` / `contentsRect` instead of receiving `_SwiftValue`.
    static func springRect(
        keyPath: String,
        from: CGRect,
        to: CGRect,
        step: MotionStep,
        delay: Double = 0
    ) -> CASpringAnimation {
        makeSpring(
            keyPath: keyPath,
            fromValue: NSValue(rect: from),
            toValue: NSValue(rect: to),
            step: step,
            delay: delay
        )
    }

    /// Creates a `CGPoint` Core Animation spring explicitly boxed as `NSValue(point:)`
    /// so QuartzCore interpolates `position` instead of receiving `_SwiftValue`.
    static func springPoint(
        keyPath: String,
        from: CGPoint,
        to: CGPoint,
        step: MotionStep,
        delay: Double = 0
    ) -> CASpringAnimation {
        makeSpring(
            keyPath: keyPath,
            fromValue: NSValue(point: from),
            toValue: NSValue(point: to),
            step: step,
            delay: delay
        )
    }

    /// Creates a scalar Core Animation spring explicitly boxed as `NSNumber`.
    static func springFloat(
        keyPath: String,
        from: CGFloat,
        to: CGFloat,
        step: MotionStep,
        delay: Double = 0
    ) -> CASpringAnimation {
        makeSpring(
            keyPath: keyPath,
            fromValue: NSNumber(value: Double(from)),
            toValue: NSNumber(value: Double(to)),
            step: step,
            delay: delay
        )
    }

    /// Shared Core Animation spring builder matching `MotionStep.tempo(on: .mac)`
    /// (`docs/design/motion.md`).
    private static func makeSpring(
        keyPath: String,
        fromValue: AnyObject,
        toValue: AnyObject,
        step: MotionStep,
        delay: Double = 0
    ) -> CASpringAnimation {
        let tempo = step.tempo(on: .mac) ?? MotionTempo(duration: MotionTiming.settle, bounce: 0)
        let animation = CASpringAnimation(perceptualDuration: tempo.duration, bounce: tempo.bounce)
        animation.keyPath = keyPath
        animation.fromValue = fromValue
        animation.toValue = toValue
        animation.duration = animation.settlingDuration
        // Always clamp `t <= beginTime` to `fromValue` so Core Animation never
        // renders the destination model frame (`targetBounds`) for one frame
        // before the spring begins on newly attached layers.
        animation.fillMode = .backwards
        if delay > 0 {
            animation.beginTime = CACurrentMediaTime() + delay
        }
        return animation
    }
}
