import MomentsCore
import SwiftUI
import UIKit

/// Persists the user's chosen Moments grid zoom tier (`1 / 3 / 5 / 9` columns)
/// in `UserDefaults`, while always resetting cleanly to `.threeColumns` under
/// `-MomentsUITesting` without mutating `UserDefaults.standard`.
enum MomentsGridZoomPersistence {
    static func loadInitialTier(
        defaults: UserDefaults = .standard,
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> MomentsGridZoomTier {
        let stored: Int? = defaults.object(forKey: MomentsGridZoomTier.storageKey) as? Int
        return MomentsGridZoomTier.resolveInitialTier(
            storedRawValue: stored,
            launchArguments: arguments
        )
    }

    static func save(
        _ tier: MomentsGridZoomTier,
        defaults: UserDefaults = .standard,
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) {
        if defaults === UserDefaults.standard,
           arguments.contains(MomentsGridZoomTier.uiTestingLaunchArgument) {
            return
        }
        defaults.set(tier.rawValue, forKey: MomentsGridZoomTier.storageKey)
    }
}

/// The Moments grid (maple 2026-12-13): a `UICollectionView` whose layout
/// knows every photo's place from the counts alone (`MomentsGridGeometry`),
/// so changing tier on 4,000 photos lays out only the screenful, and a
/// pinch anywhere, on a photo too, scales the grid and fades between two
/// tiers as in Photos (`MomentsGridPinchDriver`).
///
/// The page works out what to show (sections, the tier it keeps, the header
/// above the photos); the grid only draws it and reports a settled tier.
struct MomentsGridView: UIViewControllerRepresentable {
    let sections: [MomentsGridSection]
    /// Changes whenever `sections` do, so comparing them is cheap.
    let sectionsVersion: Int
    /// Changes when the filter or search does, not when photos arrive.
    var listKey: Int = 0
    let tier: MomentsGridZoomTier
    /// The page's title and anything shown above the photos, scrolled with them.
    let header: AnyView
    /// Changes whenever what `header` shows does.
    let headerKey: Int
    let isPinchEnabled: Bool
    let reduceMotion: Bool
    let locale: Locale
    let calendar: Calendar
    let thumbnails: PhoneThumbnails
    let actions: PhoneActions?
    let shelf: ChapterShelf?
    let router: PhoneRouter?
    let tabBar: PhoneTabBarMinimizeController?
    var zoomSourceRegistry: PhonePhotoZoomSourceRegistry? = nil
    var isSelecting: Bool = false
    var selectedPhotoIDs: Set<String> = []
    var bottomSelectionInset: CGFloat = 0
    var onSelectionChange: (Set<String>) -> Void = { _ in }
    var onSlideDragChange: (Bool) -> Void = { _ in }
    /// A pinch or a tap settled on a new tier (new, then old).
    let onTierChange: (MomentsGridZoomTier, MomentsGridZoomTier) -> Void

    func makeUIViewController(context: Context) -> MomentsGridController {
        MomentsGridController()
    }

    func updateUIViewController(_ controller: MomentsGridController, context: Context) {
        controller.update(MomentsGridController.Inputs(
            sections: sections,
            sectionsVersion: sectionsVersion,
            listKey: listKey,
            tier: tier,
            header: header,
            headerKey: headerKey,
            isPinchEnabled: isPinchEnabled,
            reduceMotion: reduceMotion,
            locale: locale,
            calendar: calendar,
            thumbnails: thumbnails,
            actions: actions,
            shelf: shelf,
            router: router,
            tabBar: tabBar,
            zoomSourceRegistry: zoomSourceRegistry,
            isSelecting: isSelecting,
            selectedPhotoIDs: selectedPhotoIDs,
            bottomSelectionInset: bottomSelectionInset,
            onSelectionChange: onSelectionChange,
            onSlideDragChange: onSlideDragChange,
            onTierChange: onTierChange
        ))
    }
}

/// The words of the Moments grid that are worked out, not just shown: a
/// section's dates and counts, and what VoiceOver reads for a photo.
enum MomentsGridText {
    static func subtitle(for section: MomentsGridSection, locale: Locale, calendar: Calendar) -> String {
        var parts: [String] = []
        if let start = section.startDate {
            let end: Date = section.endDate ?? start
            parts.append(ChapterDateRange.text(from: start, to: end, locale: locale, calendar: calendar))
        }
        if section.photoCount > 0 || section.videoCount == 0 {
            parts.append(String(localized: "count.photos", defaultValue: "\(section.photoCount) photos"))
        }
        if section.videoCount > 0 {
            parts.append(String(localized: "\(section.videoCount) videos"))
        }
        return ChapterReadFormatting.dotJoin(parts)
    }

    static func accessibilityLabel(for photo: MomentsPhotoEntry, locale: Locale) -> String {
        var parts: [String] = []
        if let place = photo.primaryPlaceName, !place.isEmpty {
            parts.append(place)
        } else if !photo.title.isEmpty {
            parts.append(photo.title)
        } else if !photo.chapterName.isEmpty {
            parts.append(photo.chapterName)
        }
        if let date = photo.date {
            parts.append(date.formatted(.dateTime.month().day().hour().minute().locale(locale)))
        }
        if photo.isFavorite {
            parts.append(String(localized: "Favorite"))
        }
        if photo.hasWrittenMemory {
            parts.append(String(localized: "Written"))
        }
        return parts.isEmpty ? photo.id : parts.joined(separator: ", ")
    }
}

@MainActor
final class MomentsGridController: UIViewController,
    UICollectionViewDataSource,
    UICollectionViewDelegate,
    UICollectionViewDataSourcePrefetching,
    PhonePhotoZoomSourceProviding {
    struct Inputs {
        var sections: [MomentsGridSection]
        var sectionsVersion: Int
        var listKey: Int = 0
        var tier: MomentsGridZoomTier
        var header: AnyView
        var headerKey: Int
        var isPinchEnabled: Bool
        var reduceMotion: Bool
        var locale: Locale
        var calendar: Calendar
        var thumbnails: PhoneThumbnails
        var actions: PhoneActions?
        var shelf: ChapterShelf?
        var router: PhoneRouter?
        var tabBar: PhoneTabBarMinimizeController?
        var zoomSourceRegistry: PhonePhotoZoomSourceRegistry? = nil
        var isSelecting: Bool = false
        var selectedPhotoIDs: Set<String> = []
        var bottomSelectionInset: CGFloat = 0
        var onSelectionChange: (Set<String>) -> Void = { _ in }
        var onSlideDragChange: (Bool) -> Void = { _ in }
        var onTierChange: (MomentsGridZoomTier, MomentsGridZoomTier) -> Void
    }

    /// Below the page's header, above the first section (the page's
    /// `VStack` spacing).
    static let headerToSections: CGFloat = 20
    /// Above the page's header and below the last photo.
    static let topPadding: CGFloat = 8
    static let bottomPadding: CGFloat = 32

    private(set) var inputs: Inputs?
    private(set) var sections: [MomentsGridSection] = []
    private(set) var orderedPhotoIDs: [String] = []
    private var indexPathByPhotoID: [String: IndexPath] = [:]
    private var sectionsVersion: Int = .min
    private var listKey: Int = 0
    private(set) var tier: MomentsGridZoomTier = .defaultTier
    /// What the last pinch left before a chapter's first photo, until that
    /// chapter is scrolled away or the tier changes.
    private(set) var lead: GridLead?
    private(set) var isSelecting = false
    private(set) var selectedPhotoIDs: Set<String> = []
    let layout = MomentsGridLayout()
    private(set) lazy var collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
    private let headerHost = UIHostingController<AnyView>(rootView: AnyView(EmptyView()))
    private var headerKey: Int?
    private(set) var headerHeight: CGFloat = 0
    private var headerHeightWidth: CGFloat = 0
    private let sizingHeader = MomentsSectionHeaderView()
    private var sectionHeaderHeights: [Double] = []
    private var sectionHeaderHeightsWidth: CGFloat = 0
    private(set) var pinch: MomentsGridPinchDriver!
    private(set) var selectionDriver: MomentsGridSelectionDriver!
    private var lastScrollSample: PhoneVerticalScrollSample?
    private(set) var prefetchQueue: [String] = []
    private var prefetchTask: Task<Void, Never>?
    /// Bumped when prefetching stops, so a task that ends late leaves the
    /// next one alone.
    private var prefetchGeneration = 0
    /// What a closing pinch may bring on screen, warmed nearest the fingers
    /// first (`warmForPinch`).
    private(set) var pinchWarmIDs: [String] = []
    private var pinchWarmTask: Task<Void, Never>?
    /// What SwiftUI handed over during a pinch, applied when it settles
    /// (the pinch draws from the sections it began with).
    private(set) var pendingInputs: Inputs?
    private var isObservingEditions = false
    /// Suppresses spurious tab-bar scroll updates while switching tier
    /// programmatically jumps `contentOffset` to keep the anchor photo still.
    private var isAdoptingTier = false
    /// Tracks whether UIKit's built-in two-finger pan-to-select is running, plus
    /// the pre-gesture selection baseline so a pinch that takes over reverts any
    /// tiles UIKit's multi-select transiently touched before the pinch began.
    private var isInSystemMultiSelect = false
    private var systemMultiSelectBaseline: Set<String>?
    private var lastSystemMultiSelectRollback: (endedAt: CFTimeInterval, baseline: Set<String>)?

    // MARK: Building

    override func loadView() {
        let root = UIView()
        root.backgroundColor = UIColor(Paper.canvas)
        view = root

        collectionView.backgroundColor = UIColor(Paper.canvas)
        collectionView.alwaysBounceVertical = true
        collectionView.keyboardDismissMode = .interactive
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.prefetchDataSource = self
        collectionView.register(MomentsPhotoCell.self, forCellWithReuseIdentifier: MomentsPhotoCell.reuseIdentifier)
        collectionView.register(
            MomentsSectionHeaderCell.self,
            forSupplementaryViewOfKind: MomentsSectionHeaderCell.kind,
            withReuseIdentifier: MomentsSectionHeaderCell.reuseIdentifier
        )
        collectionView.register(
            MomentsGridTopView.self,
            forSupplementaryViewOfKind: MomentsGridTopView.kind,
            withReuseIdentifier: MomentsGridTopView.kind
        )
        collectionView.accessibilityIdentifier = "moments.grid"
        root.addSubview(collectionView)

        addChild(headerHost)
        headerHost.view.backgroundColor = .clear
        headerHost.safeAreaRegions = []
        headerHost.didMove(toParent: self)

        layout.source = self
        pinch = MomentsGridPinchDriver(controller: self)
        pinch.attach(to: collectionView)
        selectionDriver = MomentsGridSelectionDriver(controller: self)
        selectionDriver.attach(to: collectionView)
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (controller: MomentsGridController, _: UITraitCollection) in
            controller.textSizeChanged()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if collectionView.frame != view.bounds {
            collectionView.frame = view.bounds
        }
        pinch.layoutCanvas(in: view)
        if measureHeaderIfNeeded() {
            layout.rebuild()
        }
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        observeEditions()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if transitionCoordinator == nil {
            restoreVisibleZoomSourceCells()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        pinch?.cancelIfActive()
        selectionDriver?.cancelActiveDrag()
        stopPrefetching()
    }

    /// A new text size measures the headers again.
    private func textSizeChanged() {
        sectionHeaderHeights = []
        headerHeightWidth = 0
        _ = measureHeaderIfNeeded()
        layout.rebuild()
    }

    var displayScale: CGFloat {
        let scale: CGFloat = traitCollection.displayScale
        return scale > 0 ? scale : 3
    }

    // MARK: What SwiftUI hands over

    func update(_ next: Inputs) {
        loadViewIfNeeded()
        // A pinch draws from the sections and geometry it began with; what
        // changes meanwhile (an iCloud sync, a filter) waits for it to
        // settle, so no tile shows another photo and the anchor stays put.
        if pinch.isActive {
            pendingInputs = next
            return
        }
        let isFirst: Bool = inputs == nil
        let reduceMotionChanged: Bool = !isFirst && inputs?.reduceMotion != next.reduceMotion
        let selectionModeChanged: Bool = isSelecting != next.isSelecting
        let selectionSetChanged: Bool = selectedPhotoIDs != next.selectedPhotoIDs
        inputs = next
        if let registry = next.zoomSourceRegistry {
            registry.momentsGrid = self
        }
        pinch.isEnabled = next.isPinchEnabled
        isSelecting = next.isSelecting
        selectedPhotoIDs = next.selectedPhotoIDs
        selectionDriver.isSelecting = next.isSelecting
        collectionView.allowsMultipleSelection = next.isSelecting
        if !next.isSelecting {
            let wasSystemMultiSelect: Bool = isInSystemMultiSelect
            isInSystemMultiSelect = false
            systemMultiSelectBaseline = nil
            lastSystemMultiSelectRollback = nil
            if wasSystemMultiSelect {
                notifySlideDragStateChanged()
            }
        } else if selectionSetChanged {
            // An external selection change (e.g. Select All / Deselect All)
            // commits immediately and invalidates any prior handoff rollback.
            clearGestureRollbackBaselines()
        }
        if abs(collectionView.contentInset.bottom - next.bottomSelectionInset) > 0.5 {
            collectionView.contentInset.bottom = next.bottomSelectionInset
            collectionView.verticalScrollIndicatorInsets.bottom = next.bottomSelectionInset
        }
        headerHost.rootView = next.header
        if headerKey != next.headerKey {
            headerKey = next.headerKey
            headerHeightWidth = 0
            if measureHeaderIfNeeded() {
                layout.rebuild()
            }
        }
        if isFirst {
            tier = next.tier
            layout.tier = next.tier
            collectionView.accessibilityValue = "\(next.tier.columnCount)"
        }
        if next.sectionsVersion != sectionsVersion {
            let sameShape: Bool = !isFirst && Self.sameShape(sections, next.sections)
            sections = next.sections
            orderedPhotoIDs = next.sections.flatMap { $0.photos.map(\.id) }
            rebuildPhotoIndexLookup()
            let validIDs = Set(orderedPhotoIDs)
            selectedPhotoIDs = selectedPhotoIDs.intersection(validIDs)
            if selectionDriver.isDragging {
                selectionDriver.rebaseActiveSession(orderedIDs: orderedPhotoIDs)
            }
            sectionsVersion = next.sectionsVersion
            if listKey != next.listKey {
                // Another list (a filter, a search) starts at the left.
                listKey = next.listKey
                lead = nil
            }
            sectionHeaderHeights = []
            layout.rebuild()
            if sameShape {
                refreshVisible()
            } else {
                collectionView.reloadData()
            }
            syncCollectionViewSelection()
        } else if selectionModeChanged || selectionSetChanged {
            refreshVisibleSelectionState(refreshHeaders: selectionModeChanged)
        }
        if reduceMotionChanged {
            for cell in collectionView.visibleCells.compactMap({ $0 as? MomentsPhotoCell }) {
                cell.tile.setReduceMotion(next.reduceMotion)
            }
        }
        if !isFirst, next.tier != tier, !pinch.isActive {
            show(tier: next.tier, keeping: anchorAtViewportMiddle())
        }
        observeEditions()
    }

    /// The pinch settled: what SwiftUI handed over meanwhile applies now, in
    /// the tier the pinch settled on (the page hands that tier over next).
    func applyPendingInputs() {
        guard !pinch.isActive, var next = pendingInputs else { return }
        pendingInputs = nil
        next.tier = tier
        update(next)
    }

    /// Same sections with the same photos in the same order.
    static func sameShape(_ old: [MomentsGridSection], _ new: [MomentsGridSection]) -> Bool {
        guard old.count == new.count else { return false }
        for (lhs, rhs) in zip(old, new) {
            guard lhs.id == rhs.id, lhs.photos.count == rhs.photos.count else { return false }
            for (a, b) in zip(lhs.photos, rhs.photos) where a.id != b.id {
                return false
            }
        }
        return true
    }

    /// Draws the visible photos and headers again with what they show now.
    func refreshVisible() {
        for indexPath in collectionView.indexPathsForVisibleItems {
            if let cell = collectionView.cellForItem(at: indexPath) as? MomentsPhotoCell {
                configure(cell, at: indexPath)
            }
        }
        for indexPath in collectionView.indexPathsForVisibleSupplementaryElements(ofKind: MomentsSectionHeaderCell.kind) {
            if let header = collectionView.supplementaryView(
                forElementKind: MomentsSectionHeaderCell.kind,
                at: indexPath
            ) as? MomentsSectionHeaderCell {
                configure(header, section: indexPath.section)
            }
        }
    }

    // MARK: Geometry

    /// Measures the page's header at the grid's width; whether its height
    /// changed.
    private func measureHeaderIfNeeded() -> Bool {
        let width: CGFloat = collectionView.bounds.width
        guard width > 0, width != headerHeightWidth else { return false }
        headerHeightWidth = width
        let fitted: CGSize = headerHost.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
        let height: CGFloat = Self.topPadding + fitted.height.rounded(.up)
        guard abs(height - headerHeight) > 0.5 else { return false }
        headerHeight = height
        return true
    }

    func headerTitle(section: Int) -> (title: String, subtitle: String, opensChapter: Bool) {
        guard sections.indices.contains(section), let inputs else { return ("", "", false) }
        let entry: MomentsGridSection = sections[section]
        return (
            entry.title,
            MomentsGridText.subtitle(for: entry, locale: inputs.locale, calendar: inputs.calendar),
            entry.chapterID != nil
        )
    }

    private func sectionHeights(width: CGFloat) -> [Double] {
        if sectionHeaderHeights.count == sections.count, sectionHeaderHeightsWidth == width {
            return sectionHeaderHeights
        }
        sizingHeader.traitOverrides.preferredContentSizeCategory = traitCollection.preferredContentSizeCategory
        var heights: [Double] = []
        heights.reserveCapacity(sections.count)
        for index in sections.indices {
            let text = headerTitle(section: index)
            sizingHeader.configure(title: text.title, subtitle: text.subtitle, showsDisclosure: text.opensChapter)
            heights.append(Double(sizingHeader.height(forWidth: width)))
        }
        sectionHeaderHeights = heights
        sectionHeaderHeightsWidth = width
        return heights
    }

    /// The grid laid out in `tier` at `width`, with `lead` where it holds.
    func makeGeometry(tier: MomentsGridZoomTier, width: CGFloat, lead: GridLead?) -> MomentsGridGeometry {
        let heights: [Double] = sectionHeights(width: width)
        let inputs: [MomentsGridGeometry.Section] = zip(sections, heights).map { (section: MomentsGridSection, height: Double) in
            MomentsGridGeometry.Section(
                photoCount: section.photos.count,
                headerHeight: height,
                blanks: lead?.blanks(in: section.id, columns: tier.columnCount) ?? 0
            )
        }
        return MomentsGridGeometry(
            tier: tier,
            width: Double(width),
            top: Double(headerHeight + Self.headerToSections),
            bottom: Double(Self.bottomPadding),
            sections: inputs
        )
    }

    func photo(at indexPath: IndexPath) -> MomentsPhotoEntry? {
        guard sections.indices.contains(indexPath.section) else { return nil }
        let photos: [MomentsPhotoEntry] = sections[indexPath.section].photos
        return photos.indices.contains(indexPath.item) ? photos[indexPath.item] : nil
    }

    // MARK: Changing tier

    /// The photo in the middle of the screen.
    func anchorAtViewportMiddle() -> MomentsGridAnchor? {
        let bounds: CGRect = collectionView.bounds
        let insets: UIEdgeInsets = collectionView.adjustedContentInset
        let middle = CGPoint(x: bounds.midX, y: bounds.minY + insets.top + (bounds.height - insets.top - insets.bottom) / 2)
        return layout.geometry.anchor(at: middle)
    }

    /// Lays the grid out in `tier` at once, with `anchor` where it was on
    /// screen (the tier the page hands over; pinches and taps animate
    /// through `MomentsGridPinchDriver`).
    func show(tier next: MomentsGridZoomTier, keeping anchor: MomentsGridAnchor?) {
        let viewportY: CGFloat? = anchor.map { layout.geometry.point(of: $0).y - collectionView.contentOffset.y }
        adoptTier(next, keeping: anchor, atViewportY: viewportY)
        if anchor == nil {
            collectionView.layoutIfNeeded()
        }
        refreshVisible()
        collectionView.accessibilityValue = "\(next.columnCount)"
    }

    /// Scrolls so `anchor` sits `viewportY` below the top of the viewport,
    /// within the content; returns where it ended up.
    @discardableResult
    func place(_ anchor: MomentsGridAnchor, atViewportY viewportY: CGFloat) -> CGFloat {
        let target: CGPoint = layout.anchoredContentOffset(
            for: anchor,
            atViewportY: viewportY,
            in: collectionView
        )
        collectionView.setContentOffset(target, animated: false)
        return layout.geometry.point(of: anchor).y - collectionView.contentOffset.y
    }

    /// The pinch or tap settled on `next`.
    func settled(on next: MomentsGridZoomTier, from start: MomentsGridZoomTier) {
        collectionView.accessibilityValue = "\(next.columnCount)"
        guard next != start else { return }
        inputs?.onTierChange(next, start)
    }

    /// Puts the chapter a pinch left a lead in back at the left once it is
    /// out of sight and the grid is still; nothing on screen moves. Not with
    /// a finger down: where it landed was noted in the content, which moves.
    func dropLeadIfScrolledAway() {
        guard let lead, !pinch.isActive, pinch.recognizer?.isTouched != true,
              let section = sections.firstIndex(where: { $0.id == lead.sectionID }) else { return }
        let geometry: MomentsGridGeometry = layout.geometry
        let bounds: CGRect = collectionView.bounds
        guard !geometry.sections(meeting: Double(bounds.minY), Double(bounds.maxY)).contains(section),
              let anchor = anchorAtViewportMiddle(), anchor.section != section else { return }
        adoptTier(tier, keeping: anchor, atViewportY: geometry.point(of: anchor).y - bounds.minY)
    }

    /// Switches the grid to `next` in one layout pass, placing `anchor` at
    /// `viewportY` via `MomentsGridLayout.targetContentOffset` so the
    /// collection view never lays out at the previous tier's scroll offset.
    @discardableResult
    func adoptTier(
        _ next: MomentsGridZoomTier,
        lead nextLead: GridLead? = nil,
        keeping anchor: MomentsGridAnchor? = nil,
        atViewportY viewportY: CGFloat? = nil
    ) -> CGFloat? {
        isAdoptingTier = true
        defer {
            layout.clearPendingAnchor()
            isAdoptingTier = false
        }
        tier = next
        lead = nextLead?.ifAny
        layout.tier = next
        layout.rebuild(keeping: anchor, atViewportY: viewportY)
        guard let anchor, let viewportY else { return nil }
        let width: CGFloat = collectionView.bounds.width
        if width > 0 {
            layout.prepareGeometryIfNeeded(width: width)
            let target: CGPoint = layout.anchoredContentOffset(
                for: anchor,
                atViewportY: viewportY,
                in: collectionView
            )
            collectionView.setContentOffset(target, animated: false)
        }
        collectionView.layoutIfNeeded()
        let verified: CGPoint = layout.anchoredContentOffset(
            for: anchor,
            atViewportY: viewportY,
            in: collectionView
        )
        if abs(collectionView.contentOffset.y - verified.y) > 0.5
            || abs(collectionView.contentOffset.x - verified.x) > 0.5 {
            collectionView.setContentOffset(verified, animated: false)
            collectionView.layoutIfNeeded()
        }
        return layout.geometry.point(of: anchor).y - collectionView.contentOffset.y
    }

    // MARK: Data source

    func numberOfSections(in collectionView: UICollectionView) -> Int {
        sections.count
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        sections.indices.contains(section) ? sections[section].photos.count : 0
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(
            withReuseIdentifier: MomentsPhotoCell.reuseIdentifier,
            for: indexPath
        )
        if let photoCell = cell as? MomentsPhotoCell {
            configure(photoCell, at: indexPath)
        }
        return cell
    }

    func notifySlideDragStateChanged() {
        inputs?.onSlideDragChange(selectionDriver.isDragging || isInSystemMultiSelect)
    }

    func clearGestureRollbackBaselines() {
        selectionDriver.clearRecentDragRollback()
        lastSystemMultiSelectRollback = nil
    }

    /// Applies a selection update produced by `MomentsGridSelectionDriver`
    /// right away on visible cells before notifying SwiftUI.
    func applySelectionFromDriver(_ next: Set<String>) {
        guard isSelecting, next != selectedPhotoIDs else { return }
        selectedPhotoIDs = next
        refreshVisibleSelectionState()
        inputs?.onSelectionChange(next)
    }

    /// Updates only the selection overlay and accessibility traits on visible
    /// cells plus `collectionView`'s selected index paths, with zero reload.
    func refreshVisibleSelectionState(refreshHeaders: Bool = false) {
        for indexPath in collectionView.indexPathsForVisibleItems {
            guard let cell = collectionView.cellForItem(at: indexPath) as? MomentsPhotoCell,
                  let photo = photo(at: indexPath) else { continue }
            let selected: Bool = isSelecting && selectedPhotoIDs.contains(photo.id)
            cell.tile.setSelectionState(isSelecting: isSelecting, isSelected: selected)
            cell.applySelectionAccessibility(isSelecting: isSelecting, isSelected: selected)
        }
        if refreshHeaders {
            for indexPath in collectionView.indexPathsForVisibleSupplementaryElements(ofKind: MomentsSectionHeaderCell.kind) {
                if let header = collectionView.supplementaryView(
                    forElementKind: MomentsSectionHeaderCell.kind,
                    at: indexPath
                ) as? MomentsSectionHeaderCell {
                    configure(header, section: indexPath.section)
                }
            }
        }
        syncCollectionViewSelection()
    }

    private func syncCollectionViewSelection() {
        guard isSelecting else {
            for indexPath in collectionView.indexPathsForSelectedItems ?? [] {
                collectionView.deselectItem(at: indexPath, animated: false)
            }
            return
        }
        let current = Set(collectionView.indexPathsForSelectedItems ?? [])
        for indexPath in collectionView.indexPathsForVisibleItems {
            guard let photo = photo(at: indexPath) else { continue }
            let wanted: Bool = selectedPhotoIDs.contains(photo.id)
            if wanted, !current.contains(indexPath) {
                collectionView.selectItem(at: indexPath, animated: false, scrollPosition: [])
            } else if !wanted, current.contains(indexPath) {
                collectionView.deselectItem(at: indexPath, animated: false)
            }
        }
        for indexPath in current {
            guard let photo = photo(at: indexPath) else {
                collectionView.deselectItem(at: indexPath, animated: false)
                continue
            }
            if !selectedPhotoIDs.contains(photo.id) {
                collectionView.deselectItem(at: indexPath, animated: false)
            }
        }
    }

    private func configure(_ cell: MomentsPhotoCell, at indexPath: IndexPath) {
        guard let inputs, let photo = photo(at: indexPath) else { return }
        let selected: Bool = isSelecting && selectedPhotoIDs.contains(photo.id)
        cell.tile.configure(
            photo: photo,
            tier: tier,
            thumbnails: inputs.thumbnails,
            actions: inputs.actions,
            displayScale: displayScale,
            reduceMotion: inputs.reduceMotion,
            isSelecting: isSelecting,
            isSelected: selected
        )
        cell.accessibilityLabel = MomentsGridText.accessibilityLabel(for: photo, locale: inputs.locale)
        cell.applySelectionAccessibility(isSelecting: isSelecting, isSelected: selected)
        cell.configuredVersion = sectionsVersion
        cell.isHidden = false
        cell.alpha = 1
        cell.tile.isHidden = false
        cell.tile.alpha = 1
    }

    // MARK: System zoom transition source lookup (Apple Photos parity #1)

    private func rebuildPhotoIndexLookup() {
        var map: [String: IndexPath] = [:]
        map.reserveCapacity(orderedPhotoIDs.count)
        for (sectionIndex, section) in sections.enumerated() {
            for (itemIndex, photo) in section.photos.enumerated() where map[photo.id] == nil {
                map[photo.id] = IndexPath(item: itemIndex, section: sectionIndex)
            }
        }
        indexPathByPhotoID = map
    }

    func indexPath(forPhotoID photoID: String) -> IndexPath? {
        if let direct = indexPathByPhotoID[photoID] {
            return direct
        }
        if let canonical = inputs?.shelf?.primaryPhotoID(for: photoID),
           canonical != photoID,
           let resolved = indexPathByPhotoID[canonical] {
            return resolved
        }
        return nil
    }

    func zoomSourceView(for photoID: String, initialPhotoID: String?) -> UIView? {
        guard !pinch.isActive,
              collectionView.window != nil,
              let indexPath = indexPath(forPhotoID: photoID) else {
            return nil
        }
        let width: CGFloat = collectionView.bounds.width
        if width > 0 {
            layout.prepareGeometryIfNeeded(width: width)
        }
        let itemFrame: CGRect = layout.geometry.itemFrame(section: indexPath.section, item: indexPath.item)
        let insets: UIEdgeInsets = collectionView.adjustedContentInset
        let visibleRect: CGRect = collectionView.bounds.inset(by: insets)
        let canonicalCurrent: String = inputs?.shelf?.primaryPhotoID(for: photoID) ?? photoID
        let canonicalInitial: String? = initialPhotoID.map { inputs?.shelf?.primaryPhotoID(for: $0) ?? $0 }
        let isPagedAway: Bool = canonicalInitial != nil && canonicalInitial != canonicalCurrent

        let needsScroll: Bool = PhotoZoomTransitionGeometry.shouldScrollSourceCellIntoView(
            cellMinY: Double(itemFrame.minY),
            cellMaxY: Double(itemFrame.maxY),
            visibleMinY: Double(visibleRect.minY),
            visibleMaxY: Double(visibleRect.maxY),
            isPagedAwayFromInitial: isPagedAway
        )
        if needsScroll, collectionView.bounds.height > 0 {
            let targetY: Double = PhotoZoomTransitionGeometry.centeredScrollOffsetY(
                cellMidY: Double(itemFrame.midY),
                viewportHeight: Double(collectionView.bounds.height),
                insetTop: Double(insets.top),
                insetBottom: Double(insets.bottom),
                contentHeight: layout.geometry.contentHeight
            )
            isAdoptingTier = true
            collectionView.setContentOffset(CGPoint(x: -insets.left, y: CGFloat(targetY)), animated: false)
            collectionView.layoutIfNeeded()
            isAdoptingTier = false
        }

        var cell: MomentsPhotoCell? = collectionView.cellForItem(at: indexPath) as? MomentsPhotoCell
        if cell == nil {
            isAdoptingTier = true
            collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: false)
            collectionView.layoutIfNeeded()
            isAdoptingTier = false
            cell = collectionView.cellForItem(at: indexPath) as? MomentsPhotoCell
        }
        guard let cell else { return nil }
        cell.tile.refreshPicture()
        cell.isHidden = false
        cell.alpha = 1
        cell.tile.isHidden = false
        cell.tile.alpha = 1
        return cell.tile
    }

    func restoreVisibleZoomSourceCells() {
        for cell in collectionView.visibleCells {
            cell.isHidden = false
            cell.alpha = 1
            if let photoCell = cell as? MomentsPhotoCell {
                photoCell.tile.isHidden = false
                photoCell.tile.alpha = 1
            }
        }
    }

    func collectionView(
        _ collectionView: UICollectionView,
        viewForSupplementaryElementOfKind kind: String,
        at indexPath: IndexPath
    ) -> UICollectionReusableView {
        if kind == MomentsGridTopView.kind {
            let top = collectionView.dequeueReusableSupplementaryView(
                ofKind: kind,
                withReuseIdentifier: MomentsGridTopView.kind,
                for: indexPath
            )
            (top as? MomentsGridTopView)?.host(headerHost.view)
            return top
        }
        let view = collectionView.dequeueReusableSupplementaryView(
            ofKind: kind,
            withReuseIdentifier: MomentsSectionHeaderCell.reuseIdentifier,
            for: indexPath
        )
        if let header = view as? MomentsSectionHeaderCell {
            configure(header, section: indexPath.section)
        }
        return view
    }

    private func configure(_ header: MomentsSectionHeaderCell, section: Int) {
        let text = headerTitle(section: section)
        header.configure(
            title: text.title,
            subtitle: text.subtitle,
            opensChapter: text.opensChapter && !isSelecting
        )
        let chapterID: String? = sections.indices.contains(section) ? sections[section].chapterID : nil
        header.onTap = { [weak self] in
            guard let self, !self.isSelecting, let chapterID, let router = self.inputs?.router, !self.pinch.isActive else { return }
            MomentsGridProjection.openChapter(chapterID, on: router)
        }
    }

    // MARK: Taps & multi-selection

    func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        pinch.acceptsTaps
    }

    func collectionView(_ collectionView: UICollectionView, shouldDeselectItemAt indexPath: IndexPath) -> Bool {
        pinch.acceptsTaps
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard pinch.acceptsTaps, let inputs, let photo = photo(at: indexPath) else {
            collectionView.deselectItem(at: indexPath, animated: false)
            return
        }
        if isSelecting {
            if isInSystemMultiSelect {
                if selectedPhotoIDs.insert(photo.id).inserted {
                    refreshVisibleSelectionState()
                    inputs.onSelectionChange(selectedPhotoIDs)
                }
                return
            }
            // Ignore stray single-item selection callbacks that UIKit emits
            // while two live fingers are already on the grid or right as a
            // second finger cancels slide-select to hand off to a grid pinch.
            if pinch.hasMultipleLiveTouches || selectionDriver.isInMultiTouchHandoff {
                collectionView.deselectItem(at: indexPath, animated: false)
                return
            }
            selectionDriver.clearRecentDragRollback()
            lastSystemMultiSelectRollback = nil
            if selectedPhotoIDs.contains(photo.id) {
                // Defensive toggle: even if UIKit had not marked an offscreen
                // selected indexPath internally yet, the first tap deselects it.
                selectedPhotoIDs.remove(photo.id)
                collectionView.deselectItem(at: indexPath, animated: false)
                refreshVisibleSelectionState()
                inputs.onSelectionChange(selectedPhotoIDs)
            } else {
                selectedPhotoIDs.insert(photo.id)
                refreshVisibleSelectionState()
                inputs.onSelectionChange(selectedPhotoIDs)
            }
            return
        }
        collectionView.deselectItem(at: indexPath, animated: false)
        guard pinch.recognizer?.isTapFromTwoTouches != true else { return }
        switch tier.tapAction(for: photo.id) {
        case .stepDownToFiveColumns:
            pinch.step(to: .fiveColumns, around: indexPath)
        case .openPhoto(let photoID):
            if let image = (collectionView.cellForItem(at: indexPath) as? MomentsPhotoCell)?.tile.shownImage {
                inputs.thumbnails.registerHotTexture(for: photoID, image: image)
            }
            if let router = inputs.router {
                MomentsGridProjection.openPhoto(photoID, on: router)
            }
        }
    }

    func collectionView(_ collectionView: UICollectionView, didDeselectItemAt indexPath: IndexPath) {
        guard isSelecting, pinch.acceptsTaps, let inputs, let photo = photo(at: indexPath) else { return }
        if !isInSystemMultiSelect && (pinch.hasMultipleLiveTouches || selectionDriver.isInMultiTouchHandoff) {
            if selectedPhotoIDs.contains(photo.id) {
                collectionView.selectItem(at: indexPath, animated: false, scrollPosition: [])
            }
            return
        }
        selectionDriver.clearRecentDragRollback()
        if !isInSystemMultiSelect {
            lastSystemMultiSelectRollback = nil
        }
        if selectedPhotoIDs.remove(photo.id) != nil {
            refreshVisibleSelectionState()
            inputs.onSelectionChange(selectedPhotoIDs)
        }
    }

    func collectionView(_ collectionView: UICollectionView, shouldBeginMultipleSelectionInteractionAt indexPath: IndexPath) -> Bool {
        isSelecting && !pinch.isActive && pinch.acceptsTaps
    }

    func collectionView(_ collectionView: UICollectionView, didBeginMultipleSelectionInteractionAt indexPath: IndexPath) {
        let trueBaseline: Set<String> = selectionDriver.currentOrRecentBaselineSelection() ?? selectedPhotoIDs
        isInSystemMultiSelect = true
        systemMultiSelectBaseline = trueBaseline
        lastSystemMultiSelectRollback = nil
        selectionDriver.cancelActiveDrag()
        notifySlideDragStateChanged()
    }

    func collectionViewDidEndMultipleSelectionInteraction(_ collectionView: UICollectionView) {
        let wasSystemMultiSelect: Bool = isInSystemMultiSelect
        isInSystemMultiSelect = false
        // Only retain a rollback baseline when UIKit aborted multi-select while
        // two live fingers are still on screen transitioning into a grid pinch.
        // Normal finger lift commits the selection with zero rollback window.
        if pinch.hasMultipleLiveTouches, let baseline = systemMultiSelectBaseline {
            lastSystemMultiSelectRollback = (CACurrentMediaTime(), baseline)
        } else {
            lastSystemMultiSelectRollback = nil
        }
        systemMultiSelectBaseline = nil
        if wasSystemMultiSelect {
            notifySlideDragStateChanged()
        }
    }

    /// Reverts any tiles UIKit's built-in two-finger multi-select transiently
    /// touched right before a grid pinch took over.
    func cancelSystemMultiSelectAndRevertIfNeeded() {
        let wasSystemMultiSelect: Bool = isInSystemMultiSelect
        let now: CFTimeInterval = CACurrentMediaTime()
        let baselineToRestore: Set<String>?
        if isInSystemMultiSelect, let activeBaseline = systemMultiSelectBaseline {
            baselineToRestore = activeBaseline
        } else if let recent = lastSystemMultiSelectRollback,
                  pinch.hasMultipleLiveTouches,
                  now - recent.endedAt < 0.25 {
            baselineToRestore = recent.baseline
        } else {
            baselineToRestore = nil
        }
        isInSystemMultiSelect = false
        systemMultiSelectBaseline = nil
        lastSystemMultiSelectRollback = nil
        if let baseline = baselineToRestore, isSelecting {
            let valid = Set(orderedPhotoIDs)
            let restored: Set<String> = baseline.intersection(valid)
            if restored != selectedPhotoIDs {
                selectedPhotoIDs = restored
                refreshVisibleSelectionState()
                inputs?.onSelectionChange(restored)
            }
        }
        if wasSystemMultiSelect {
            notifySlideDragStateChanged()
        }
    }

    // MARK: The long-press menu (the photo lifted above it, as in Photos)

    func collectionView(
        _ collectionView: UICollectionView,
        contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
        point: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard !isSelecting, indexPaths.count == 1, let indexPath = indexPaths.first, !pinch.isActive,
              let inputs, let photo = photo(at: indexPath) else { return nil }
        let thumbnails: PhoneThumbnails = inputs.thumbnails
        let shelf: ChapterShelf? = inputs.shelf
        let actions: PhoneActions? = inputs.actions
        return UIContextMenuConfiguration(
            identifier: photo.id as NSString,
            previewProvider: {
                Self.makePreview(photoID: photo.id, thumbnails: thumbnails, shelf: shelf)
            },
            actionProvider: { (_: [UIMenuElement]) -> UIMenu? in
                guard let actions else { return nil }
                let favorite = UIAction(
                    title: photo.isFavorite ? String(localized: "Unfavorite") : String(localized: "Favorite"),
                    image: UIImage(systemName: photo.isFavorite ? "heart.slash" : "heart"),
                    identifier: UIAction.Identifier(Self.favoriteActionIdentifier)
                ) { (_: UIAction) in
                    _ = actions.toggleFavorite(
                        for: photo.id,
                        foldedIDs: shelf?.foldedPhotoIDs(for: photo.id) ?? [photo.id]
                    )
                }
                favorite.accessibilityIdentifier = Self.favoriteActionIdentifier
                return UIMenu(children: [favorite])
            }
        )
    }

    /// The favourite item of the long-press menu, for the UI tests and the
    /// release tour (as the SwiftUI menu had it).
    static let favoriteActionIdentifier = "moments.photo.favorite"

    static func makePreview(photoID: String, thumbnails: PhoneThumbnails, shelf: ChapterShelf?) -> UIViewController {
        let preview = UIHostingController(rootView: AnyView(
            PhonePhotoContextPreview(photoID: photoID)
                .environment(thumbnails)
                .environment(shelf)
        ))
        let ratio: CGFloat = PhonePhotoContextPreview.aspectRatio(
            known: shelf?.aspectRatio(for: photoID).map { CGFloat($0) },
            imageSize: thumbnails.bestCachedImage(for: photoID)?.size,
            fallback: 1
        )
        preview.preferredContentSize = CGSize(
            width: PhonePhotoContextPreview.width,
            height: PhonePhotoContextPreview.width / ratio
        )
        preview.view.backgroundColor = UIColor(Paper.well)
        return preview
    }

    func collectionView(
        _ collectionView: UICollectionView,
        contextMenuConfiguration configuration: UIContextMenuConfiguration,
        highlightPreviewForItemAt indexPath: IndexPath
    ) -> UITargetedPreview? {
        targetedPreview(at: indexPath)
    }

    func collectionView(
        _ collectionView: UICollectionView,
        contextMenuConfiguration configuration: UIContextMenuConfiguration,
        dismissalPreviewForItemAt indexPath: IndexPath
    ) -> UITargetedPreview? {
        targetedPreview(at: indexPath)
    }

    private func targetedPreview(at indexPath: IndexPath) -> UITargetedPreview? {
        guard let cell = collectionView.cellForItem(at: indexPath) as? MomentsPhotoCell else { return nil }
        let parameters = UIPreviewParameters()
        parameters.visiblePath = UIBezierPath(
            roundedRect: cell.bounds,
            cornerRadius: MomentsPhotoTileView.tileCornerRadius(for: tier)
        )
        parameters.backgroundColor = .clear
        return UITargetedPreview(view: cell, parameters: parameters)
    }

    // MARK: Loading pictures

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        guard let photoCell = cell as? MomentsPhotoCell else { return }
        // A cell made ahead of time (the collection view prepares the next
        // ones) missed a refresh of the photos on screen since
        // (`refreshVisible`): it shows what is true now.
        if photoCell.configuredVersion != sectionsVersion || photoCell.tile.tier != tier {
            configure(photoCell, at: indexPath)
        }
        if let photo = photo(at: indexPath) {
            let selected: Bool = isSelecting && selectedPhotoIDs.contains(photo.id)
            photoCell.tile.setSelectionState(isSelecting: isSelecting, isSelected: selected)
            photoCell.applySelectionAccessibility(isSelecting: isSelecting, isSelected: selected)
            if selected, !photoCell.isSelected {
                collectionView.selectItem(at: indexPath, animated: false, scrollPosition: [])
                photoCell.isSelected = true
            } else if !selected, photoCell.isSelected {
                collectionView.deselectItem(at: indexPath, animated: false)
                photoCell.isSelected = false
            }
        }
        photoCell.tile.resumeLoading()
    }

    func collectionView(
        _ collectionView: UICollectionView,
        didEndDisplaying cell: UICollectionViewCell,
        forItemAt indexPath: IndexPath
    ) {
        (cell as? MomentsPhotoCell)?.tile.cancelLoad()
    }

    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        let ids: [String] = indexPaths.compactMap { (indexPath: IndexPath) -> String? in photo(at: indexPath)?.id }
        guard !ids.isEmpty else { return }
        let queued = Set(prefetchQueue)
        prefetchQueue.append(contentsOf: ids.filter { !queued.contains($0) })
        drainPrefetchQueue()
    }

    func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
        let ids = Set(indexPaths.compactMap { (indexPath: IndexPath) -> String? in photo(at: indexPath)?.id })
        prefetchQueue.removeAll { ids.contains($0) }
    }

    /// Warms the photos about to scroll in, a dozen at a time with the
    /// thumbnails' own concurrency limit; photos that scroll away before
    /// their turn are dropped.
    private func drainPrefetchQueue() {
        guard prefetchTask == nil, let thumbnails = inputs?.thumbnails else { return }
        let generation: Int = prefetchGeneration
        prefetchTask = Task { @MainActor [weak self, weak thumbnails] in
            while true {
                guard let self, let thumbnails, !Task.isCancelled, self.prefetchGeneration == generation,
                      !self.prefetchQueue.isEmpty else { break }
                let batch: [String] = Array(self.prefetchQueue.prefix(12))
                self.prefetchQueue.removeFirst(batch.count)
                let side = CGFloat(self.tier.thumbnailTargetSidePoints)
                await thumbnails.prefetch(
                    photoIDs: batch,
                    size: CGSize(width: side, height: side),
                    scale: self.displayScale
                )
            }
            guard let self, self.prefetchGeneration == generation else { return }
            self.prefetchTask = nil
        }
    }

    /// The page went away: warming stops, and what was queued is dropped.
    func stopPrefetching() {
        prefetchGeneration += 1
        prefetchTask?.cancel()
        prefetchTask = nil
        prefetchQueue.removeAll()
        pinchWarmTask?.cancel()
        pinchWarmTask = nil
    }

    /// The fingers began closing: warms, at the nine-column size and
    /// nearest the fingers first, the photos the grid will bring on screen
    /// as it shrinks (the nine-column grid with `anchor` under the fingers,
    /// `fingersY` below the top of the grid), leaving out those on screen
    /// (loaded already), so they come with their pictures rather than as
    /// grey tiles (as #583 did). Smaller tiers use these pictures until
    /// their own arrive.
    func warmForPinch(around anchor: MomentsGridAnchor, fingersY: CGFloat) {
        guard tier != .nineColumns, let thumbnails = inputs?.thumbnails else { return }
        let width: CGFloat = collectionView.bounds.width
        guard width > 0 else { return }
        let dense: MomentsGridGeometry = makeGeometry(tier: .nineColumns, width: width, lead: nil)
        let center: CGPoint = dense.point(of: anchor)
        let minY = Double(center.y - fingersY)
        let maxY: Double = minY + Double(collectionView.bounds.height)
        let onScreen = Set(collectionView.indexPathsForVisibleItems)
        var candidates: [(distance: Double, id: String)] = []
        for section in dense.sections(meeting: minY, maxY) {
            for item in dense.items(inSection: section, meeting: minY, maxY) {
                let indexPath = IndexPath(item: item, section: section)
                guard !onScreen.contains(indexPath), let photo = photo(at: indexPath) else { continue }
                let frame: CGRect = dense.itemFrame(section: section, item: item)
                candidates.append((Double(hypot(frame.midX - center.x, frame.midY - center.y)), photo.id))
            }
        }
        pinchWarmIDs = candidates.sorted { $0.distance < $1.distance }.map(\.id)
        pinchWarmTask?.cancel()
        guard !pinchWarmIDs.isEmpty else { return }
        let side = CGFloat(MomentsGridZoomTier.nineColumns.thumbnailTargetSidePoints)
        let pixelSize: (width: Int, height: Int) = PhoneThumbnails.pixelSize(
            for: CGSize(width: side, height: side),
            scale: displayScale
        )
        let ids: [String] = pinchWarmIDs
        pinchWarmTask = Task { @MainActor [weak thumbnails] in
            await thumbnails?.prefetch(photoIDs: ids, pixelSize: pixelSize)
        }
    }

    /// When a photo is edited in Apple Photos, the tiles showing it load
    /// again (`ThumbnailEditions`).
    private func observeEditions() {
        guard !isObservingEditions, let thumbnails = inputs?.thumbnails else { return }
        isObservingEditions = true
        withObservationTracking {
            _ = thumbnails.edition(of: "")
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isObservingEditions = false
                for cell in self.collectionView.visibleCells {
                    (cell as? MomentsPhotoCell)?.tile.refreshPicture()
                }
                self.observeEditions()
            }
        }
    }

    // MARK: Scrolling (the tab bar shrinks as in the other tabs)

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !isAdoptingTier, !pinch.isActive, !isSelecting else { return }
        let insets: UIEdgeInsets = scrollView.adjustedContentInset
        let offset: Double = Double(scrollView.contentOffset.y + insets.top)
        let maximum: Double = Double(scrollView.contentSize.height + insets.top + insets.bottom - scrollView.bounds.height)
        let sample = PhoneVerticalScrollSample(
            offsetY: offset.isFinite ? (offset * 2).rounded() / 2 : 0,
            maxOffsetY: maximum.isFinite ? (maximum * 2).rounded() / 2 : 0
        )
        guard sample != lastScrollSample else { return }
        lastScrollSample = sample
        inputs?.tabBar?.updateScroll(sample, for: .moments)
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        isInSystemMultiSelect = false
        guard !isSelecting else { return }
        inputs?.tabBar?.updatePhase(.interacting, for: .moments)
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate {
            // Once the lifting finger is gone.
            DispatchQueue.main.async { [weak self] in self?.dropLeadIfScrolledAway() }
        }
        guard !isSelecting else { return }
        inputs?.tabBar?.updatePhase(decelerate ? .decelerating : .idle, for: .moments)
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        dropLeadIfScrolledAway()
        guard !isSelecting else { return }
        inputs?.tabBar?.updatePhase(.idle, for: .moments)
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        dropLeadIfScrolledAway()
        guard !isSelecting else { return }
        inputs?.tabBar?.updatePhase(.idle, for: .moments)
    }

    func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
        dropLeadIfScrolledAway()
        guard !isSelecting else { return }
        inputs?.tabBar?.updatePhase(.idle, for: .moments)
    }
}

/// Holds the page's SwiftUI header (title, count, banner) at the top of the
/// grid, scrolling with the photos.
@MainActor
final class MomentsGridTopView: UICollectionReusableView {
    static let kind = "moments.top"

    func host(_ content: UIView) {
        if content.superview !== self {
            content.removeFromSuperview()
            addSubview(content)
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        for subview in subviews {
            subview.frame = CGRect(
                x: 0,
                y: MomentsGridController.topPadding,
                width: bounds.width,
                height: max(bounds.height - MomentsGridController.topPadding, 0)
            )
        }
    }
}

/// Lays the Moments grid out from `MomentsGridGeometry`: only what meets
/// the asked-for rectangle is worked out, so the cost is the screenful,
/// whatever the library's size.
@MainActor
final class MomentsGridLayout: UICollectionViewLayout {
    struct PendingAnchor: Equatable {
        let anchor: MomentsGridAnchor
        let viewportY: CGFloat
    }

    weak var source: MomentsGridController?
    var tier: MomentsGridZoomTier = .defaultTier
    private(set) var geometry = MomentsGridGeometry(tier: .defaultTier, width: 1, top: 0, bottom: 0, sections: [])
    private var needsGeometry = true
    private(set) var pendingAnchor: PendingAnchor?
    /// Counts how many layout passes ran `layoutAttributesForElements(in:)`
    /// (diagnostic hook for unit tests).
    private(set) var layoutAttributesPassCount = 0

    /// Works the geometry out again before the next layout pass, optionally
    /// anchoring `anchor` at `viewportY` in the new tier.
    func rebuild(keeping anchor: MomentsGridAnchor? = nil, atViewportY viewportY: CGFloat? = nil) {
        if let anchor, let viewportY {
            pendingAnchor = PendingAnchor(anchor: anchor, viewportY: viewportY)
        }
        needsGeometry = true
        invalidateLayout()
    }

    func clearPendingAnchor() {
        pendingAnchor = nil
    }

    func prepareGeometryIfNeeded(width: CGFloat) {
        guard width > 0, let source else { return }
        if needsGeometry || geometry.width != Double(width) || geometry.tier != tier {
            geometry = source.makeGeometry(tier: tier, width: width, lead: source.lead)
            needsGeometry = false
        }
    }

    func anchoredContentOffset(
        for anchor: MomentsGridAnchor,
        atViewportY viewportY: CGFloat,
        in collectionView: UICollectionView
    ) -> CGPoint {
        let insets: UIEdgeInsets = collectionView.adjustedContentInset
        let offsetY: Double = geometry.offset(
            putting: Double(geometry.point(of: anchor).y),
            at: Double(viewportY),
            viewportHeight: Double(collectionView.bounds.height),
            insetTop: Double(insets.top),
            insetBottom: Double(insets.bottom)
        )
        return CGPoint(x: -insets.left, y: offsetY)
    }

    override func prepare() {
        super.prepare()
        guard let collectionView else { return }
        prepareGeometryIfNeeded(width: collectionView.bounds.width)
    }

    override func targetContentOffset(forProposedContentOffset proposedContentOffset: CGPoint) -> CGPoint {
        guard let pending = pendingAnchor, let collectionView else {
            return super.targetContentOffset(forProposedContentOffset: proposedContentOffset)
        }
        return anchoredContentOffset(for: pending.anchor, atViewportY: pending.viewportY, in: collectionView)
    }

    override var collectionViewContentSize: CGSize {
        CGSize(width: geometry.width, height: geometry.contentHeight)
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        Double(newBounds.width) != geometry.width
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        layoutAttributesPassCount += 1
        var found: [UICollectionViewLayoutAttributes] = []
        let minY = Double(rect.minY)
        let maxY = Double(rect.maxY)
        if geometry.sectionCount > 0, let top = topAttributes(), top.frame.intersects(rect) {
            found.append(top)
        }
        for section in geometry.sections(meeting: minY, maxY) {
            let header = headerAttributes(section: section)
            if header.frame.intersects(rect) {
                found.append(header)
            }
            for item in geometry.items(inSection: section, meeting: minY, maxY) {
                found.append(itemAttributes(IndexPath(item: item, section: section)))
            }
        }
        return found
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard indexPath.section < geometry.sectionCount,
              indexPath.item < geometry.photoCount(inSection: indexPath.section) else { return nil }
        return itemAttributes(indexPath)
    }

    override func layoutAttributesForSupplementaryView(
        ofKind elementKind: String,
        at indexPath: IndexPath
    ) -> UICollectionViewLayoutAttributes? {
        if elementKind == MomentsGridTopView.kind {
            return topAttributes()
        }
        guard indexPath.section < geometry.sectionCount else { return nil }
        return headerAttributes(section: indexPath.section)
    }

    private func itemAttributes(_ indexPath: IndexPath) -> UICollectionViewLayoutAttributes {
        let attributes = UICollectionViewLayoutAttributes(forCellWith: indexPath)
        attributes.frame = geometry.itemFrame(section: indexPath.section, item: indexPath.item)
        return attributes
    }

    private func headerAttributes(section: Int) -> UICollectionViewLayoutAttributes {
        let attributes = UICollectionViewLayoutAttributes(
            forSupplementaryViewOfKind: MomentsSectionHeaderCell.kind,
            with: IndexPath(item: 0, section: section)
        )
        attributes.frame = geometry.headerFrame(section: section)
        return attributes
    }

    private func topAttributes() -> UICollectionViewLayoutAttributes? {
        guard let source else { return nil }
        let attributes = UICollectionViewLayoutAttributes(
            forSupplementaryViewOfKind: MomentsGridTopView.kind,
            with: IndexPath(item: 0, section: 0)
        )
        attributes.frame = CGRect(x: 0, y: 0, width: geometry.width, height: Double(source.headerHeight))
        return attributes
    }
}
