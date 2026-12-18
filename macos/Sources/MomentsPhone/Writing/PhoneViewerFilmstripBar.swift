import MomentsCore
import SwiftUI
import UIKit

/// Configuration passed from `PhoneViewerFilmstripBar` into the UIKit strip.
@MainActor
struct PhoneFilmstripConfiguration {
    let itemIDs: [String]
    let currentID: String
    let activeAspectRatio: Double
    let reduceMotion: Bool
    let isRightToLeft: Bool
    let displayScale: CGFloat
    let thumbnails: PhoneThumbnails?
    let customImageLoader: PhoneLocalPhotoImageLoader?
    var policy: ViewerScrubberPolicy.Configuration = .approved
    var aspectRatioForPhoto: ((String) -> Double?)? = nil
    let onSelect: (String) -> Void
    let onScrubbingChange: (Bool) -> Void
}

/// Bottom thumbnail filmstrip scrubber for iPhone full-screen viewing on
/// `WritingPage` (Batch 5 P-Scrubber SC2): 36 pt warm-paper thumbnails in a
/// 40 pt bar sitting 10 pt above the memory card, O(1) virtualized via
/// `PhotoFilmstripLayout` + `ThumbnailSlot` with tap, drag-scrub, edge
/// auto-scroll, and bidirectional pager sync.
struct PhoneViewerFilmstripBar: View {
    let itemIDs: [String]
    let currentID: String
    let activeAspectRatio: Double
    let reduceMotion: Bool
    let thumbnails: PhoneThumbnails
    var customImageLoader: PhoneLocalPhotoImageLoader? = nil
    var policy: ViewerScrubberPolicy.Configuration = .approved
    let aspectRatioForPhoto: (String) -> Double?
    let onSelect: (String) -> Void
    let onScrubbingChange: (Bool) -> Void

    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let activePosition: Int = (itemIDs.firstIndex(of: currentID) ?? 0) + 1
        Representable(
            config: PhoneFilmstripConfiguration(
                itemIDs: itemIDs, currentID: currentID, activeAspectRatio: activeAspectRatio,
                reduceMotion: reduceMotion, isRightToLeft: layoutDirection == .rightToLeft,
                displayScale: displayScale, thumbnails: thumbnails, customImageLoader: customImageLoader,
                policy: policy, aspectRatioForPhoto: aspectRatioForPhoto,
                onSelect: onSelect, onScrubbingChange: onScrubbingChange
            )
        )
        .frame(height: CGFloat(policy.metrics.barHeight))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("writing.filmstrip")
        .accessibilityLabel(String(localized: "Photo filmstrip", table: "MainWindow"))
        .accessibilityValue("\(activePosition)/\(itemIDs.count)")
    }

    private struct Representable: UIViewRepresentable {
        let config: PhoneFilmstripConfiguration
        func makeUIView(context: Context) -> PhoneFilmstripContainerView {
            let view = PhoneFilmstripContainerView(); view.configure(config); return view
        }
        func updateUIView(_ uiView: PhoneFilmstripContainerView, context: Context) { uiView.configure(config) }
        static func dismantleUIView(_ uiView: PhoneFilmstripContainerView, coordinator: ()) { uiView.tearDown() }
    }
}

/// UIKit host for the virtualized horizontal filmstrip. Subclasses `UIControl`
/// so `PhoneInteractivePop` yields horizontal touches across the strip cleanly.
@MainActor
final class PhoneFilmstripContainerView: UIControl, UIGestureRecognizerDelegate {
    let scrollView = UIScrollView()
    private let documentView = UIView()

    private var config: PhoneFilmstripConfiguration?
    private(set) var itemIDs: [String] = []
    private var indexByID: [String: Int] = [:]
    private(set) var currentID: String = ""
    private(set) var activeIndex: Int?
    private var activeAspectRatio: Double = 4.0 / 3.0

    private var visibleTiles: [Int: PhoneFilmstripTileView] = [:]
    private var reusableTiles: [PhoneFilmstripTileView] = []
    private var hasPerformedInitialCenter = false
    private var lastViewportWidth: CGFloat = 0

    private(set) var isScrubbing = false
    private var scrubSession = ViewerScrubberPolicy.ScrubSession()
    private var lastPointerXInViewport: CGFloat?
    private var autoScrollLink: CADisplayLink?
    private lazy var selectionFeedback = UISelectionFeedbackGenerator()
    private let overscan = 4

    /// Test seam invoked whenever `ScrubSession` emits a haptic tick.
    var onHapticTick: (() -> Void)?

    private var policy: ViewerScrubberPolicy.Configuration { config?.policy ?? .approved }
    private var isRightToLeft: Bool { config?.isRightToLeft ?? false }
    private var reduceMotion: Bool { config?.reduceMotion ?? false }
    private var displayScale: CGFloat { max(config?.displayScale ?? 3, 1) }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear; clipsToBounds = false
        scrollView.backgroundColor = .clear; scrollView.clipsToBounds = true
        scrollView.showsHorizontalScrollIndicator = false; scrollView.showsVerticalScrollIndicator = false
        scrollView.alwaysBounceHorizontal = false; scrollView.alwaysBounceVertical = false
        scrollView.isScrollEnabled = false; scrollView.isUserInteractionEnabled = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.topEdgeEffect.isHidden = true; scrollView.bottomEdgeEffect.isHidden = true
        scrollView.leftEdgeEffect.isHidden = true; scrollView.rightEdgeEffect.isHidden = true
        addSubview(scrollView)
        documentView.backgroundColor = .clear; documentView.clipsToBounds = false
        scrollView.addSubview(documentView)
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(handleTap(_:))))
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleScrubPan(_:)))
        pan.maximumNumberOfTouches = 1; pan.delegate = self
        addGestureRecognizer(pan)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func willMove(toWindow newWindow: UIWindow?) { super.willMove(toWindow: newWindow); if newWindow == nil { tearDown() } }

    func tearDown() {
        stopEdgeAutoScroll()
        if isScrubbing { isScrubbing = false; lastPointerXInViewport = nil; config?.onScrubbingChange(false) }
        recycleAllTiles()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        scrollView.frame = bounds
        let width: CGFloat = bounds.width
        guard width > 0, abs(width - lastViewportWidth) > 0.5 else { return }
        lastViewportWidth = width
        updateDocumentFrame(viewportWidth: Double(width))
        let shouldCenter = !hasPerformedInitialCenter
            || ViewerScrubberPolicy.shouldFollowExternalPhotoChange(isScrubbing: isScrubbing)
        hasPerformedInitialCenter = true
        if shouldCenter, let activeIndex { scrollToCenter(index: activeIndex, viewportWidth: Double(width), animated: false) }
        syncVisibleTiles(animated: false)
    }

    var layoutModel: PhotoFilmstripLayout {
        PhotoFilmstripLayout(count: itemIDs.count, activeIndex: activeIndex, activeAspectRatio: activeAspectRatio, metrics: policy.metrics)
    }
    var materializedTileCount: Int { visibleTiles.count }
    var accessibleVisibleTiles: [PhoneFilmstripTileView] {
        visibleTiles.keys.sorted().compactMap { visibleTiles[$0] }.filter { $0.frame.intersects(scrollView.bounds) }
    }
    override var accessibilityElements: [Any]? { get { accessibleVisibleTiles } set {} }

    func configure(_ next: PhoneFilmstripConfiguration) {
        let policyChanged = next.policy != policy
        let rtlChanged = next.isRightToLeft != isRightToLeft
        config = next
        let idsChanged = next.itemIDs != itemIDs
        if idsChanged {
            itemIDs = next.itemIDs
            indexByID = Dictionary(itemIDs.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
            recycleAllTiles()
        }
        let newActiveIndex: Int? = indexByID[next.currentID]
        let selectionChanged = newActiveIndex != activeIndex || next.currentID != currentID
        let ratioChanged = abs(next.activeAspectRatio - activeAspectRatio) > 0.01
        let followExternal = ViewerScrubberPolicy.shouldFollowExternalPhotoChange(isScrubbing: isScrubbing)
        if followExternal || idsChanged {
            currentID = next.currentID; activeIndex = newActiveIndex; activeAspectRatio = next.activeAspectRatio
        }
        if policyChanged || ((followExternal || idsChanged) && (idsChanged || selectionChanged)) {
            scrubSession = ViewerScrubberPolicy.ScrubSession(initialPhotoID: currentID, configuration: next.policy)
        }
        let viewportWidth = Double(bounds.width)
        updateDocumentFrame(viewportWidth: viewportWidth)
        guard viewportWidth > 0 else { return }
        if !hasPerformedInitialCenter || idsChanged || rtlChanged || policyChanged {
            hasPerformedInitialCenter = true
            if let activeIndex { scrollToCenter(index: activeIndex, viewportWidth: viewportWidth, animated: false) }
            syncVisibleTiles(animated: false)
        } else if followExternal, selectionChanged || ratioChanged {
            let animate = selectionChanged && !reduceMotion
            if selectionChanged, let activeIndex { scrollToCenter(index: activeIndex, viewportWidth: viewportWidth, animated: animate) }
            syncVisibleTiles(animated: animate)
        }
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard !itemIDs.isEmpty else { return false }
        if let pan = gestureRecognizer as? UIPanGestureRecognizer {
            let v: CGPoint = pan.velocity(in: self)
            if v.y > 0 && abs(v.y) > abs(v.x) * 1.8 { return false }
        }
        return true
    }

    @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended, !itemIDs.isEmpty else { return }
        _ = selectAtViewportX(Double(recognizer.location(in: self).x), timestamp: CACurrentMediaTime(), animatedTiles: !reduceMotion, shouldRecenter: true)
    }

    @objc private func handleScrubPan(_ recognizer: UIPanGestureRecognizer) {
        guard !itemIDs.isEmpty else { return }
        let x: CGFloat = recognizer.location(in: self).x
        let viewportWidth = Double(bounds.width)
        switch recognizer.state {
        case .began:
            isScrubbing = true; lastPointerXInViewport = x
            scrubSession.reset(currentPhotoID: currentID)
            if policy.enablesSelectionHaptics { selectionFeedback.prepare() }
            config?.onScrubbingChange(true)
            fallthrough
        case .changed:
            lastPointerXInViewport = x
            _ = selectAtViewportX(Double(x), timestamp: CACurrentMediaTime())
            updateEdgeAutoScroll(pointerXInViewport: Double(x), viewportWidth: viewportWidth)
        case .ended, .cancelled, .failed:
            stopEdgeAutoScroll(); isScrubbing = false; lastPointerXInViewport = nil
            config?.onScrubbingChange(false)
            if let activeIndex, viewportWidth > 0 {
                scrollToCenter(index: activeIndex, viewportWidth: viewportWidth, animated: !reduceMotion)
                syncVisibleTiles(animated: !reduceMotion)
            }
        default: break
        }
    }

    @discardableResult
    func selectAtViewportX(_ viewportX: Double, timestamp: Double, animatedTiles: Bool = false, shouldRecenter: Bool = false) -> String? {
        let viewportWidth = Double(bounds.width)
        guard viewportWidth > 0 else { return nil }
        let visualX = Double(scrollView.contentOffset.x) + viewportX
        let logicalX = isRightToLeft ? (layoutModel.contentWidth(viewportWidth: viewportWidth) - visualX) : visualX
        guard let index = layoutModel.index(atContentX: logicalX, viewportWidth: viewportWidth) else { return nil }
        return applySelection(index: index, timestamp: timestamp, animatedTiles: animatedTiles, shouldRecenter: shouldRecenter)
    }

    @discardableResult
    func stepSelection(delta: Int, timestamp: Double = CACurrentMediaTime()) -> String? {
        guard let current = activeIndex,
              let next = ViewerScrubberPolicy.steppedIndex(from: current, delta: delta, count: itemIDs.count) else { return nil }
        return applySelection(index: next, timestamp: timestamp, animatedTiles: !reduceMotion, shouldRecenter: true)
    }

    @discardableResult
    private func applySelection(index: Int, timestamp: Double, animatedTiles: Bool, shouldRecenter: Bool) -> String? {
        guard let outcome = scrubSession.step(toIndex: index, in: itemIDs, timestamp: timestamp) else { return nil }
        guard outcome.shouldEmitSelection else { return outcome.photoID }
        activeIndex = outcome.index; currentID = outcome.photoID
        if let ratio = config?.aspectRatioForPhoto?(outcome.photoID), ratio.isFinite, ratio > 0 { activeAspectRatio = ratio }
        let viewportWidth = Double(bounds.width)
        updateDocumentFrame(viewportWidth: viewportWidth)
        if shouldRecenter, viewportWidth > 0 { scrollToCenter(index: outcome.index, viewportWidth: viewportWidth, animated: animatedTiles) }
        syncVisibleTiles(animated: animatedTiles)
        if outcome.shouldPlaySelectionHaptic { selectionFeedback.selectionChanged(); onHapticTick?() }
        config?.onSelect(outcome.photoID)
        return outcome.photoID
    }

    private func updateEdgeAutoScroll(pointerXInViewport: Double, viewportWidth: Double) {
        if abs(layoutModel.edgeAutoScrollSpeed(pointerXInViewport: pointerXInViewport, viewportWidth: viewportWidth)) > 0.1 {
            guard autoScrollLink == nil else { return }
            let link = CADisplayLink(target: self, selector: #selector(handleAutoScrollTick(_:)))
            link.add(to: .main, forMode: .common); autoScrollLink = link
        } else {
            stopEdgeAutoScroll()
        }
    }

    @objc private func handleAutoScrollTick(_ link: CADisplayLink) {
        guard isScrubbing, let pointerX = lastPointerXInViewport else { stopEdgeAutoScroll(); return }
        let speed = layoutModel.edgeAutoScrollSpeed(pointerXInViewport: Double(pointerX), viewportWidth: Double(bounds.width))
        guard abs(speed) > 0.1 else { stopEdgeAutoScroll(); return }
        let dt = min(max(link.targetTimestamp - link.timestamp, 1.0 / 120.0), 1.0 / 30.0)
        let maxOffset = max(0, scrollView.contentSize.width - scrollView.bounds.width)
        let nextOffsetX = min(max(scrollView.contentOffset.x + CGFloat(speed * dt), 0), maxOffset)
        if abs(nextOffsetX - scrollView.contentOffset.x) > 0.1 {
            scrollView.contentOffset = CGPoint(x: nextOffsetX, y: 0); syncVisibleTiles(animated: false)
        }
        _ = selectAtViewportX(Double(pointerX), timestamp: CACurrentMediaTime())
    }

    private func stopEdgeAutoScroll() { autoScrollLink?.invalidate(); autoScrollLink = nil }

    private func tileRect(at index: Int, layout: PhotoFilmstripLayout, viewportWidth: Double, totalWidth: Double, tileY: CGFloat) -> CGRect {
        let item = layout.frame(at: index, viewportWidth: viewportWidth)
        let x = isRightToLeft ? (totalWidth - item.maxX) : item.minX
        return CGRect(x: CGFloat(x), y: tileY, width: CGFloat(item.width), height: CGFloat(item.height))
    }

    private func updateDocumentFrame(viewportWidth: Double) {
        let newSize = CGSize(width: CGFloat(layoutModel.contentWidth(viewportWidth: viewportWidth)), height: CGFloat(policy.metrics.barHeight))
        if abs(scrollView.contentSize.width - newSize.width) > 0.5 || abs(scrollView.contentSize.height - newSize.height) > 0.5 { scrollView.contentSize = newSize }
        if abs(documentView.frame.width - newSize.width) > 0.5 || abs(documentView.frame.height - newSize.height) > 0.5 { documentView.frame = CGRect(origin: .zero, size: newSize) }
    }

    private func scrollToCenter(index: Int, viewportWidth: Double, animated: Bool) {
        let logicalOffset = layoutModel.scrollOffsetToCenter(index: index, viewportWidth: viewportWidth)
        let maxOffset = max(0, layoutModel.contentWidth(viewportWidth: viewportWidth) - viewportWidth)
        let targetX = CGFloat(isRightToLeft ? max(0, maxOffset - logicalOffset) : logicalOffset)
        guard abs(scrollView.contentOffset.x - targetX) > 0.5 else { return }
        if animated, window != nil {
            let oldX = scrollView.contentOffset.x
            if abs(targetX - oldX) <= CGFloat(viewportWidth) * 1.5 {
                syncVisibleTiles(animated: false, visualBoundsOverride: (Double(min(oldX, targetX)), Double(max(oldX, targetX)) + viewportWidth))
            }
            UIView.animate(Motion.quick) { self.scrollView.contentOffset = CGPoint(x: targetX, y: 0) } completion: { [weak self] in
                self?.syncVisibleTiles(animated: false)
            }
        } else {
            scrollView.contentOffset = CGPoint(x: targetX, y: 0)
        }
    }

    private func syncVisibleTiles(animated: Bool, visualBoundsOverride: (minX: Double, maxX: Double)? = nil) {
        let viewportWidth = Double(bounds.width)
        guard viewportWidth > 0, !itemIDs.isEmpty else { recycleAllTiles(); return }
        let layout = layoutModel
        let totalWidth = layout.contentWidth(viewportWidth: viewportWidth)
        let vMin = visualBoundsOverride?.minX ?? Double(scrollView.contentOffset.x)
        let vMax = visualBoundsOverride?.maxX ?? (vMin + viewportWidth)
        let lMin = isRightToLeft ? max(0, totalWidth - vMax) : vMin
        let lMax = isRightToLeft ? min(totalWidth, totalWidth - vMin) : vMax
        let range = layout.visibleIndexRange(visibleMinX: lMin, visibleMaxX: lMax, viewportWidth: viewportWidth, overscan: overscan)

        for index in visibleTiles.keys where !range.contains(index) {
            if let tile = visibleTiles.removeValue(forKey: index) { tile.prepareForReuse(); tile.removeFromSuperview(); reusableTiles.append(tile) }
        }
        let tileY = CGFloat((policy.metrics.barHeight - policy.metrics.thumbnailHeight) / 2)
        let decodeLongEdge = max(1, Int((policy.metrics.maxActiveWidth * displayScale).rounded()))
        var newlyCreated: Set<Int> = []
        for index in range {
            let rect = tileRect(at: index, layout: layout, viewportWidth: viewportWidth, totalWidth: totalWidth, tileY: tileY)
            let tile: PhoneFilmstripTileView = visibleTiles[index] ?? {
                let recycled = reusableTiles.popLast() ?? PhoneFilmstripTileView()
                recycled.frame = rect; documentView.addSubview(recycled); visibleTiles[index] = recycled; newlyCreated.insert(index)
                return recycled
            }()
            tile.configure(
                photoID: itemIDs[index], position: index + 1, totalCount: itemIDs.count,
                isCurrent: index == activeIndex, decodeLongEdge: decodeLongEdge,
                thumbnails: config?.thumbnails, customImageLoader: config?.customImageLoader,
                onActivate: { [weak self] id in
                    guard let self, let idx = self.indexByID[id] else { return }
                    _ = self.applySelection(index: idx, timestamp: CACurrentMediaTime(), animatedTiles: !self.reduceMotion, shouldRecenter: true)
                },
                onStep: { [weak self] delta in _ = self?.stepSelection(delta: delta) }
            )
        }
        if let activeIndex, let activeTile = visibleTiles[activeIndex] { documentView.bringSubviewToFront(activeTile) }
        let applyFrames: (Bool) -> Void = { skipNew in
            for index in range where !skipNew || !newlyCreated.contains(index) {
                guard let tile = self.visibleTiles[index] else { continue }
                let rect = self.tileRect(at: index, layout: layout, viewportWidth: viewportWidth, totalWidth: totalWidth, tileY: tileY)
                if tile.frame != rect { tile.frame = rect }
            }
        }
        if animated, window != nil { UIView.animate(Motion.quick) { applyFrames(true) } } else { applyFrames(false) }
    }

    private func recycleAllTiles() {
        for (_, tile) in visibleTiles { tile.prepareForReuse(); tile.removeFromSuperview(); reusableTiles.append(tile) }
        visibleTiles.removeAll()
    }
}

/// One recycled thumbnail tile inside `PhoneFilmstripContainerView`.
@MainActor
final class PhoneFilmstripTileView: UIView {
    private let imageView = UIImageView()
    private var slot = ThumbnailSlot<UIImage>()
    private var loadTask: Task<Void, Never>?
    private(set) var photoID: String = ""
    private var onActivate: ((String) -> Void)?
    private var onStep: ((Int) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear; clipsToBounds = false
        imageView.contentMode = .scaleAspectFill; imageView.clipsToBounds = true
        imageView.layer.cornerCurve = .continuous; imageView.backgroundColor = UIColor(Paper.wellHover)
        addSubview(imageView); isAccessibilityElement = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
    override func layoutSubviews() { super.layoutSubviews(); imageView.frame = bounds }

    func configure(
        photoID: String, position: Int, totalCount: Int, isCurrent: Bool, decodeLongEdge: Int,
        thumbnails: PhoneThumbnails?, customImageLoader: PhoneLocalPhotoImageLoader?,
        onActivate: @escaping (String) -> Void, onStep: @escaping (Int) -> Void
    ) {
        let idChanged = photoID != self.photoID
        self.photoID = photoID; self.onActivate = onActivate; self.onStep = onStep
        imageView.alpha = isCurrent ? 1.0 : 0.88
        imageView.layer.cornerRadius = isCurrent ? PaperRadius.photo : PaperRadius.mark
        imageView.layer.borderWidth = isCurrent ? 1.5 : 0.5
        imageView.layer.borderColor = isCurrent ? Paper.cgColor(Paper.accent) : Paper.cgColor(Paper.shadow, opacity: 0.14)
        layer.shadowColor = isCurrent ? Paper.cgColor(Paper.shadow) : nil
        layer.shadowOpacity = isCurrent ? 0.24 : 0
        layer.shadowRadius = 4; layer.shadowOffset = CGSize(width: 0, height: 1.5)
        accessibilityIdentifier = "writing.filmstrip.item.\(photoID)"
        accessibilityLabel = String(localized: "Photo \(position) of \(totalCount)")
        accessibilityTraits = isCurrent ? [.button, .selected, .adjustable] : [.button]

        if idChanged { loadTask?.cancel(); loadTask = nil; slot.begin(photoID) }
        let exact: UIImage? = customImageLoader?.exactCachedImage(photoID, decodeLongEdge)
            ?? thumbnails?.cachedImage(for: photoID, longEdgePixels: decodeLongEdge)
        let best: UIImage? = exact == nil ? (customImageLoader?.bestCachedImage(photoID) ?? thumbnails?.bestCachedImage(for: photoID)) : nil
        if let shown = slot.shown(for: photoID, exact: exact, best: best) {
            if imageView.image !== shown { imageView.image = shown }
        } else if idChanged {
            imageView.image = nil
        }
        if let exact { slot.finish(photoID, loaded: exact); return }
        guard loadTask == nil, customImageLoader != nil || thumbnails != nil else { return }
        let targetID = photoID
        loadTask = Task { @MainActor [weak self, weak thumbnails] in
            let loaded: UIImage? = if let customImageLoader { await customImageLoader.loadImage(targetID, decodeLongEdge) }
                else { await thumbnails?.image(for: targetID, longEdgePixels: decodeLongEdge) }
            guard !Task.isCancelled, let self, self.photoID == targetID else { return }
            self.loadTask = nil
            if let loaded { self.slot.finish(targetID, loaded: loaded); self.imageView.image = loaded }
        }
    }

    func prepareForReuse() { loadTask?.cancel(); loadTask = nil }
    override func accessibilityActivate() -> Bool { onActivate?(photoID); return true }
    override func accessibilityIncrement() { onStep?(1) }
    override func accessibilityDecrement() { onStep?(-1) }
}
