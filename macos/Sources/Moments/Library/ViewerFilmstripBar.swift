import AppKit
import MomentsCore
import SwiftUI

/// User preference key for showing the bottom thumbnail strip in the Mac photo
/// viewer (`⌥S` / View › Show Thumbnails).
enum ViewerFilmstripStorage {
    static let key = "moments.viewer.showsFilmstrip"
}

/// Bottom filmstrip scrubber for the Mac photo viewer (`⌥S`), aligned 1:1 with
/// Apple Photos: packed narrow thumbnails, aspect-expanded active item with
/// breathing gaps and accent border, click and drag scrubbing, bidirectional
/// sync with arrow-key paging, and O(1) virtualization for 4,000+ photos.
struct ViewerFilmstripBar: View {
    let itemIDs: [String]
    let orderGeneration: Int
    let currentID: String
    let activeAspectRatio: Double
    let resolveItem: (String) -> MediaItem?
    let onSelect: (String) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            Paper.line
                .frame(height: 1)
            ViewerFilmstripRepresentable(
                itemIDs: itemIDs,
                orderGeneration: orderGeneration,
                currentID: currentID,
                activeAspectRatio: activeAspectRatio,
                reduceMotion: reduceMotion,
                resolveItem: resolveItem,
                onSelect: onSelect
            )
            .frame(height: PhotoFilmstripLayout.Metrics.mac.barHeight)
        }
        .background(Paper.well)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("viewer.filmstrip")
        .accessibilityLabel(String(localized: "Thumbnails"))
    }
}

private struct ViewerFilmstripRepresentable: NSViewRepresentable {
    let itemIDs: [String]
    let orderGeneration: Int
    let currentID: String
    let activeAspectRatio: Double
    let reduceMotion: Bool
    let resolveItem: (String) -> MediaItem?
    let onSelect: (String) -> Void

    func makeNSView(context: Context) -> FilmstripContainerView {
        let view = FilmstripContainerView()
        view.configure(
            itemIDs: itemIDs,
            orderGeneration: orderGeneration,
            currentID: currentID,
            activeAspectRatio: activeAspectRatio,
            reduceMotion: reduceMotion,
            resolveItem: resolveItem,
            onSelect: onSelect
        )
        return view
    }

    func updateNSView(_ nsView: FilmstripContainerView, context: Context) {
        nsView.configure(
            itemIDs: itemIDs,
            orderGeneration: orderGeneration,
            currentID: currentID,
            activeAspectRatio: activeAspectRatio,
            reduceMotion: reduceMotion,
            resolveItem: resolveItem,
            onSelect: onSelect
        )
    }
}

/// Horizontal scroll view that also translates vertical mouse-wheel scrolling
/// into horizontal movement when the pointer hovers over the filmstrip.
final class FilmstripScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        let isVerticalWheel = !event.hasPreciseScrollingDeltas
            && abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX)
        if isVerticalWheel, let documentView {
            let delta = event.isDirectionInvertedFromDevice ? event.scrollingDeltaY : -event.scrollingDeltaY
            let maxX = max(0, documentView.frame.width - contentView.bounds.width)
            let nextX = min(max(contentView.bounds.origin.x - delta * 12, 0), maxX)
            contentView.scroll(to: NSPoint(x: nextX, y: 0))
            reflectScrolledClipView(contentView)
            return
        }
        super.scrollWheel(with: event)
    }
}

/// Hosts the virtualized horizontal `NSScrollView` and exposes the filmstrip
/// and its visible thumbnails cleanly to VoiceOver and UI tests.
@MainActor
final class FilmstripContainerView: NSView {
    let scrollView = FilmstripScrollView()
    let documentView = FilmstripDocumentView()
    private var boundsObserver: NSObjectProtocol?
    private var lastViewportWidth: CGFloat = 0

    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    deinit {
        if let boundsObserver {
            NotificationCenter.default.removeObserver(boundsObserver)
        }
    }

    private func setup() {
        wantsLayer = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.horizontalScrollElasticity = .allowed
        scrollView.verticalScrollElasticity = .none
        scrollView.usesPredominantAxisScrolling = true
        scrollView.documentView = documentView
        scrollView.contentView.postsBoundsChangedNotifications = true
        addSubview(scrollView)

        documentView.scrollView = scrollView

        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.documentView.visibleRegionDidChange()
            }
        }
    }

    override func layout() {
        super.layout()
        scrollView.frame = bounds
        let width = bounds.width
        if abs(width - lastViewportWidth) > 0.5 {
            lastViewportWidth = width
            documentView.viewportDidResize(width: width)
        }
    }

    func configure(
        itemIDs: [String],
        orderGeneration: Int,
        currentID: String,
        activeAspectRatio: Double,
        reduceMotion: Bool,
        resolveItem: @escaping (String) -> MediaItem?,
        onSelect: @escaping (String) -> Void
    ) {
        documentView.configure(
            itemIDs: itemIDs,
            orderGeneration: orderGeneration,
            currentID: currentID,
            activeAspectRatio: activeAspectRatio,
            reduceMotion: reduceMotion,
            resolveItem: resolveItem,
            onSelect: onSelect
        )
    }

    override func accessibilityChildren() -> [Any]? {
        #if DEBUG
        return documentView.accessibleVisibleTiles + [debugMetricsElement]
        #else
        return documentView.accessibleVisibleTiles
        #endif
    }

    #if DEBUG
    private lazy var debugMetricsElement = FilmstripDebugAccessibilityElement(owner: self)

    func debugMetricsDescription() -> String {
        documentView.debugMetricsDescription()
    }
    #endif
}

#if DEBUG
private final class FilmstripDebugAccessibilityElement: NSAccessibilityElement {
    private weak var owner: FilmstripContainerView?

    init(owner: FilmstripContainerView) {
        self.owner = owner
        super.init()
    }

    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityIdentifier() -> String { "debug.viewerFilmstrip" }
    override func accessibilityLabel() -> String? {
        MainActor.assumeIsolated { owner?.debugMetricsDescription() }
    }
    override func accessibilityParent() -> Any? { owner }
    override func accessibilityFrame() -> NSRect {
        MainActor.assumeIsolated {
            guard let owner, let window = owner.window else { return .zero }
            let inWindow = owner.convert(NSRect(x: 0, y: 0, width: 1, height: 1), to: nil)
            return window.convertToScreen(inWindow)
        }
    }
}
#endif

/// Virtualized horizontal strip document view. Materializes and decodes only
/// the ~40–60 thumbnails currently intersecting the viewport (plus small
/// overscan), recycling offscreen tiles immediately so 4,000+ photo libraries
/// stay instant.
@MainActor
final class FilmstripDocumentView: NSView {
    weak var scrollView: NSScrollView?

    private(set) var itemIDs: [String] = []
    private var indexByID: [String: Int] = [:]
    private var lastOrderGeneration: Int = -1
    private(set) var currentID: String = ""
    private(set) var activeIndex: Int?
    private var activeAspectRatio: Double = 4.0 / 3.0
    private var reduceMotion: Bool = false
    private var resolveItem: ((String) -> MediaItem?)?
    private var onSelect: ((String) -> Void)?

    private var visibleTiles: [Int: FilmstripTileView] = [:]
    private var reusableTiles: [FilmstripTileView] = []
    private var hasPerformedInitialCenter = false

    private var isScrubbing = false
    private var lastPointerInScrollView: NSPoint?
    private var autoScrollTimer: Timer?

    private let metrics = PhotoFilmstripLayout.Metrics.mac
    private let overscan = 4
    private static let quickDuration: TimeInterval = MotionStep.quick.tempo(on: .mac)?.duration ?? 0.20

    #if DEBUG
    private(set) var thumbnailLoadRequestCount = 0
    var materializedTileCount: Int { visibleTiles.count }
    var activeAutoScrollTimerForTests: Timer? { autoScrollTimer }
    func startEdgeAutoScrollForTests(pointerXInViewport: Double, viewportWidth: Double) {
        isScrubbing = true
        lastPointerInScrollView = NSPoint(x: pointerXInViewport, y: 10)
        updateEdgeAutoScroll(pointerXInViewport: pointerXInViewport, viewportWidth: viewportWidth)
    }
    #endif

    deinit {
        autoScrollTimer?.invalidate()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            stopEdgeAutoScroll()
            isScrubbing = false
            lastPointerInScrollView = nil
        }
    }

    override var isFlipped: Bool { true }

    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    var layoutModel: PhotoFilmstripLayout {
        PhotoFilmstripLayout(
            count: itemIDs.count,
            activeIndex: activeIndex,
            activeAspectRatio: activeAspectRatio,
            metrics: metrics
        )
    }

    var accessibilitySummary: String {
        guard !itemIDs.isEmpty else { return "0/0" }
        let position = (activeIndex ?? 0) + 1
        return "\(position)/\(itemIDs.count)"
    }

    var orderedVisibleTiles: [FilmstripTileView] {
        visibleTiles.keys.sorted().compactMap { visibleTiles[$0] }
    }

    /// Tiles currently inside the scroll clip rect (excluding clipped overscan
    /// tiles), so VoiceOver and UI tests only see interactive on-screen items.
    var accessibleVisibleTiles: [FilmstripTileView] {
        let clipRect = scrollView?.contentView.bounds ?? bounds
        return orderedVisibleTiles.filter { $0.frame.intersects(clipRect) }
    }

    #if DEBUG
    func debugMetricsDescription() -> String {
        "count=\(itemIDs.count) materialized=\(visibleTiles.count) active=\(activeIndex ?? -1) loads=\(thumbnailLoadRequestCount)"
    }
    #endif

    func configure(
        itemIDs: [String],
        orderGeneration: Int,
        currentID: String,
        activeAspectRatio: Double,
        reduceMotion: Bool,
        resolveItem: @escaping (String) -> MediaItem?,
        onSelect: @escaping (String) -> Void
    ) {
        self.resolveItem = resolveItem
        self.onSelect = onSelect
        self.reduceMotion = reduceMotion

        let orderChanged = orderGeneration != lastOrderGeneration || itemIDs.count != self.itemIDs.count
        if orderChanged {
            self.lastOrderGeneration = orderGeneration
            self.itemIDs = itemIDs
            var map: [String: Int] = [:]
            map.reserveCapacity(itemIDs.count)
            for (idx, id) in itemIDs.enumerated() {
                map[id] = idx
            }
            self.indexByID = map
            recycleAllTiles()
        }

        let newActiveIndex = indexByID[currentID]
        let selectionChanged = newActiveIndex != self.activeIndex || currentID != self.currentID
        let ratioChanged = abs(activeAspectRatio - self.activeAspectRatio) > 0.01

        self.currentID = currentID
        self.activeIndex = newActiveIndex
        self.activeAspectRatio = activeAspectRatio

        let viewportWidth = Double(scrollView?.contentView.bounds.width ?? bounds.width)
        updateDocumentFrame(viewportWidth: viewportWidth)

        if viewportWidth > 0 {
            if !hasPerformedInitialCenter {
                hasPerformedInitialCenter = true
                if let activeIndex {
                    scrollToCenter(index: activeIndex, viewportWidth: viewportWidth, animated: false)
                }
                syncVisibleTiles(animated: false)
            } else if orderChanged {
                if let activeIndex {
                    scrollToCenter(index: activeIndex, viewportWidth: viewportWidth, animated: false)
                }
                syncVisibleTiles(animated: false)
            } else if selectionChanged || ratioChanged {
                let shouldAnimate = selectionChanged && !reduceMotion && !isScrubbing
                syncVisibleTiles(animated: shouldAnimate)
                if selectionChanged, !isScrubbing, let activeIndex {
                    scrollToCenter(index: activeIndex, viewportWidth: viewportWidth, animated: !reduceMotion)
                }
            }
        }
    }

    func viewportDidResize(width: CGFloat) {
        let viewportWidth = Double(width)
        guard viewportWidth > 0 else { return }
        updateDocumentFrame(viewportWidth: viewportWidth)
        if !hasPerformedInitialCenter {
            hasPerformedInitialCenter = true
            if let activeIndex {
                scrollToCenter(index: activeIndex, viewportWidth: viewportWidth, animated: false)
            }
        } else if !isScrubbing, let activeIndex {
            scrollToCenter(index: activeIndex, viewportWidth: viewportWidth, animated: false)
        }
        syncVisibleTiles(animated: false)
    }

    func visibleRegionDidChange() {
        syncVisibleTiles(animated: false)
    }

    private func updateDocumentFrame(viewportWidth: Double) {
        let targetWidth = CGFloat(layoutModel.contentWidth(viewportWidth: viewportWidth))
        let targetHeight = CGFloat(metrics.barHeight)
        if abs(frame.width - targetWidth) > 0.5 || abs(frame.height - targetHeight) > 0.5 {
            frame = NSRect(x: 0, y: 0, width: targetWidth, height: targetHeight)
        }
    }

    private func scrollToCenter(index: Int, viewportWidth: Double, animated: Bool) {
        guard let scrollView else { return }
        let targetX = CGFloat(layoutModel.scrollOffsetToCenter(index: index, viewportWidth: viewportWidth))
        let clipView = scrollView.contentView
        guard abs(clipView.bounds.origin.x - targetX) > 0.5 else { return }
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Self.quickDuration
                context.timingFunction = CAMediaTimingFunction(name: CAMediaTimingFunctionName.easeOut)
                clipView.animator().setBoundsOrigin(NSPoint(x: targetX, y: 0))
            } completionHandler: { [weak scrollView] in
                MainActor.assumeIsolated {
                    if let scrollView {
                        scrollView.reflectScrolledClipView(scrollView.contentView)
                    }
                }
            }
        } else {
            clipView.scroll(to: NSPoint(x: targetX, y: 0))
            scrollView.reflectScrolledClipView(clipView)
        }
    }

    private func syncVisibleTiles(animated: Bool) {
        let viewportWidth = Double(scrollView?.contentView.bounds.width ?? bounds.width)
        guard viewportWidth > 0, !itemIDs.isEmpty else {
            recycleAllTiles()
            return
        }
        let visibleMinX = Double(scrollView?.contentView.bounds.minX ?? 0)
        let visibleMaxX = visibleMinX + viewportWidth
        let layout = layoutModel
        let range = layout.visibleIndexRange(
            visibleMinX: visibleMinX,
            visibleMaxX: visibleMaxX,
            viewportWidth: viewportWidth,
            overscan: overscan
        )

        // Recycle any tiles outside the visible window immediately.
        let toRemove = visibleTiles.keys.filter { !range.contains($0) }
        for index in toRemove {
            if let tile = visibleTiles.removeValue(forKey: index) {
                tile.prepareForReuse()
                tile.removeFromSuperview()
                reusableTiles.append(tile)
            }
        }

        let tileY = CGFloat((metrics.barHeight - metrics.thumbnailHeight) / 2)
        var newlyCreated: Set<Int> = []
        for index in range {
            let itemID = itemIDs[index]
            let isCurrent = index == activeIndex
            let itemFrame = layout.frame(at: index, viewportWidth: viewportWidth)
            let rect = NSRect(
                x: CGFloat(itemFrame.minX),
                y: tileY,
                width: CGFloat(itemFrame.width),
                height: CGFloat(itemFrame.height)
            )
            let tile: FilmstripTileView
            if let existing = visibleTiles[index] {
                tile = existing
            } else {
                tile = dequeueTile()
                tile.frame = rect
                addSubview(tile)
                visibleTiles[index] = tile
                newlyCreated.insert(index)
            }
            tile.configure(
                photoID: itemID,
                position: index + 1,
                totalCount: itemIDs.count,
                isCurrent: isCurrent,
                resolveItem: resolveItem,
                onPress: { [weak self] pressedID in
                    self?.selectFromAccessibility(id: pressedID)
                },
                onLoadStarted: { [weak self] in
                    #if DEBUG
                    self?.thumbnailLoadRequestCount += 1
                    #endif
                }
            )
        }

        // Bring the active tile in front so its accent border and soft shadow sit cleanly on top.
        if let activeIndex, let activeTile = visibleTiles[activeIndex] {
            addSubview(activeTile, positioned: .above, relativeTo: nil)
        }

        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Self.quickDuration
                context.timingFunction = CAMediaTimingFunction(name: CAMediaTimingFunctionName.easeOut)
                context.allowsImplicitAnimation = true
                for index in range where !newlyCreated.contains(index) {
                    guard let tile = visibleTiles[index] else { continue }
                    let itemFrame = layout.frame(at: index, viewportWidth: viewportWidth)
                    let rect = NSRect(
                        x: CGFloat(itemFrame.minX),
                        y: tileY,
                        width: CGFloat(itemFrame.width),
                        height: CGFloat(itemFrame.height)
                    )
                    tile.animator().frame = rect
                }
            }
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for index in range {
                guard let tile = visibleTiles[index] else { continue }
                let itemFrame = layout.frame(at: index, viewportWidth: viewportWidth)
                let rect = NSRect(
                    x: CGFloat(itemFrame.minX),
                    y: tileY,
                    width: CGFloat(itemFrame.width),
                    height: CGFloat(itemFrame.height)
                )
                if tile.frame != rect {
                    tile.frame = rect
                }
            }
            CATransaction.commit()
        }
    }

    private func dequeueTile() -> FilmstripTileView {
        if let recycled = reusableTiles.popLast() {
            return recycled
        }
        return FilmstripTileView()
    }

    private func recycleAllTiles() {
        for (_, tile) in visibleTiles {
            tile.prepareForReuse()
            tile.removeFromSuperview()
            reusableTiles.append(tile)
        }
        visibleTiles.removeAll()
    }

    // MARK: - Pointer click & drag-scrubbing

    override func mouseDown(with event: NSEvent) {
        guard !itemIDs.isEmpty else { return }
        isScrubbing = true
        let localPoint = convert(event.locationInWindow, from: nil)
        if let scrollView {
            lastPointerInScrollView = scrollView.convert(event.locationInWindow, from: nil)
        }
        selectAtContentX(Double(localPoint.x), animatedTiles: !reduceMotion)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isScrubbing, !itemIDs.isEmpty else { return }
        let localPoint = convert(event.locationInWindow, from: nil)
        selectAtContentX(Double(localPoint.x), animatedTiles: false)

        if let scrollView {
            let inScroll = scrollView.convert(event.locationInWindow, from: nil)
            lastPointerInScrollView = inScroll
            updateEdgeAutoScroll(pointerXInViewport: Double(inScroll.x), viewportWidth: Double(scrollView.contentView.bounds.width))
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard isScrubbing else { return }
        stopEdgeAutoScroll()
        isScrubbing = false
        lastPointerInScrollView = nil
        if let activeIndex {
            let viewportWidth = Double(scrollView?.contentView.bounds.width ?? bounds.width)
            scrollToCenter(index: activeIndex, viewportWidth: viewportWidth, animated: !reduceMotion)
        }
    }

    /// Programmatic click/drag helper used by unit tests and accessibility press.
    func selectAtContentX(_ contentX: Double, animatedTiles: Bool = false) {
        let viewportWidth = Double(scrollView?.contentView.bounds.width ?? bounds.width)
        guard let index = layoutModel.index(atContentX: contentX, viewportWidth: viewportWidth),
              itemIDs.indices.contains(index) else { return }
        applyUserSelection(index: index, animatedTiles: animatedTiles)
    }

    private func selectFromAccessibility(id: String) {
        guard let index = indexByID[id] else { return }
        applyUserSelection(index: index, animatedTiles: !reduceMotion)
        let viewportWidth = Double(scrollView?.contentView.bounds.width ?? bounds.width)
        scrollToCenter(index: index, viewportWidth: viewportWidth, animated: !reduceMotion)
    }

    private func applyUserSelection(index: Int, animatedTiles: Bool) {
        guard itemIDs.indices.contains(index) else { return }
        let targetID = itemIDs[index]
        guard index != activeIndex || targetID != currentID else { return }
        activeIndex = index
        currentID = targetID
        if let item = resolveItem?(targetID), item.width > 0, item.height > 0 {
            activeAspectRatio = Double(item.width) / Double(item.height)
        }
        let viewportWidth = Double(scrollView?.contentView.bounds.width ?? bounds.width)
        updateDocumentFrame(viewportWidth: viewportWidth)
        syncVisibleTiles(animated: animatedTiles)
        onSelect?(targetID)
    }

    private func updateEdgeAutoScroll(pointerXInViewport: Double, viewportWidth: Double) {
        let speed = layoutModel.edgeAutoScrollSpeed(pointerXInViewport: pointerXInViewport, viewportWidth: viewportWidth)
        if abs(speed) > 0.1 {
            if autoScrollTimer == nil {
                autoScrollTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
                    MainActor.assumeIsolated {
                        guard let self else {
                            timer.invalidate()
                            return
                        }
                        self.stepEdgeAutoScroll()
                    }
                }
            }
        } else {
            stopEdgeAutoScroll()
        }
    }

    private func stepEdgeAutoScroll() {
        guard isScrubbing, let scrollView, let pointer = lastPointerInScrollView else {
            stopEdgeAutoScroll()
            return
        }
        let viewportWidth = Double(scrollView.contentView.bounds.width)
        let speed = layoutModel.edgeAutoScrollSpeed(pointerXInViewport: Double(pointer.x), viewportWidth: viewportWidth)
        guard abs(speed) > 0.1 else {
            stopEdgeAutoScroll()
            return
        }
        let clipView = scrollView.contentView
        let maxOffset = max(0, frame.width - clipView.bounds.width)
        let nextX = min(max(clipView.bounds.origin.x + CGFloat(speed / 60.0), 0), maxOffset)
        if abs(nextX - clipView.bounds.origin.x) > 0.1 {
            clipView.scroll(to: NSPoint(x: nextX, y: 0))
            scrollView.reflectScrolledClipView(clipView)
            syncVisibleTiles(animated: false)
            let contentX = Double(nextX + pointer.x)
            selectAtContentX(contentX, animatedTiles: false)
        }
    }

    private func stopEdgeAutoScroll() {
        autoScrollTimer?.invalidate()
        autoScrollTimer = nil
    }
}

/// One recycled thumbnail cell inside `FilmstripDocumentView`.
/// Uses `ThumbnailSlot` semantics so reloading the same photo never blanks out
/// an already-rendered picture, and cancels in-flight decodes on reuse.
@MainActor
final class FilmstripTileView: NSView {
    private let imageLayer = CALayer()
    private var slot = ThumbnailSlot<NSImage>()
    private var loadTask: Task<Void, Never>?
    private var photoID: String = ""
    private var position: Int = 0
    private var totalCount: Int = 0
    private var isCurrent: Bool = false
    private var onPress: ((String) -> Void)?

    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        wantsLayer = true
        layer?.masksToBounds = false

        imageLayer.masksToBounds = true
        imageLayer.cornerRadius = PaperRadius.mark
        imageLayer.cornerCurve = .continuous
        imageLayer.contentsGravity = .resizeAspectFill
        imageLayer.backgroundColor = Paper.cgColor(Paper.wellHover)
        layer?.addSublayer(imageLayer)
    }

    /// Mouse events pass straight through to `FilmstripDocumentView` so clicks
    /// and drags never lose tracking if tiles are recycled during auto-scroll.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.frame = bounds
        imageLayer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        CATransaction.commit()
    }

    func configure(
        photoID: String,
        position: Int,
        totalCount: Int,
        isCurrent: Bool,
        resolveItem: ((String) -> MediaItem?)?,
        onPress: @escaping (String) -> Void,
        onLoadStarted: @escaping () -> Void
    ) {
        let idChanged = photoID != self.photoID
        self.photoID = photoID
        self.position = position
        self.totalCount = totalCount
        self.isCurrent = isCurrent
        self.onPress = onPress

        applySelectionAppearance()

        if idChanged {
            loadTask?.cancel()
            loadTask = nil
            slot.begin(photoID)
        }

        let cache = ThumbnailCache.shared
        let exact = cache.cachedImage(for: photoID, width: 120, height: 120)
        let best = exact == nil ? cache.bestCachedImage(for: photoID) : nil
        if let shown = slot.shown(for: photoID, exact: exact, best: best) {
            applyImage(shown)
        } else if idChanged {
            applyImage(nil)
        }

        if let exact {
            slot.finish(photoID, loaded: exact)
            return
        }

        guard loadTask == nil else { return }
        guard let item = resolveItem?(photoID) else { return }
        let source = ThumbnailSource.forScreensOnly(ThumbnailSource(item: item))
        let targetID = photoID
        onLoadStarted()
        loadTask = Task { @MainActor [weak self] in
            let loaded = await ThumbnailCache.shared.image(
                for: source,
                width: 120,
                height: 120,
                allowNetworkAccess: true
            )
            guard !Task.isCancelled, let self, self.photoID == targetID else { return }
            self.loadTask = nil
            if let loaded {
                self.slot.finish(targetID, loaded: loaded)
                self.applyImage(loaded)
            }
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        loadTask?.cancel()
        loadTask = nil
    }

    private func applyImage(_ image: NSImage?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let image {
            let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
            imageLayer.contents = cg ?? image
        } else {
            imageLayer.contents = nil
        }
        CATransaction.commit()
    }

    private func applySelectionAppearance() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if isCurrent {
            imageLayer.opacity = 1
            imageLayer.borderWidth = 2
            imageLayer.borderColor = Paper.cgColor(Paper.accent)
            layer?.shadowColor = Paper.cgColor(Paper.shadow)
            layer?.shadowOpacity = 0.22
            layer?.shadowRadius = 4
            layer?.shadowOffset = CGSize(width: 0, height: -1)
        } else {
            imageLayer.opacity = 0.84
            imageLayer.borderWidth = 0.5
            imageLayer.borderColor = Paper.cgColor(Paper.shadow, opacity: 0.14)
            layer?.shadowOpacity = 0
        }
        CATransaction.commit()
    }

    // MARK: - Accessibility

    override func isAccessibilityElement() -> Bool { true }
    override func isAccessibilityEnabled() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityIdentifier() -> String { "viewer.filmstrip.item.\(photoID)" }
    override func accessibilityLabel() -> String? { String(localized: "Photo \(position) of \(totalCount)") }
    override func accessibilityValue() -> Any? { isCurrent ? "Current" : "" }
    override func isAccessibilitySelected() -> Bool { isCurrent }
    override func accessibilityPerformPress() -> Bool {
        onPress?(photoID)
        return true
    }
}
