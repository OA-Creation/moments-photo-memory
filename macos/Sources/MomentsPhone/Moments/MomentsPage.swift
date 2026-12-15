import MomentsCore
import SwiftUI

/// The Moments tab: every photo in the library grouped newest-first by chapter
/// (and daily life when present) in an Apple-Photos-native 4-tier pinch-to-zoom
/// grid (`1 ↔ 3 ↔ 5 ↔ 9` columns) on warm Paper canvas, with full-text search
/// in the system search field (`.searchable`, maple 2026-12-12) and the shared
/// Liquid Glass filter sheet.
/// Reads only from the environment (`ChapterShelf`, `PhoneStatus`,
/// `PhoneActions`, `PhoneThumbnails`, `PhoneRouter`); never touches SwiftData
/// or iCloud.
struct MomentsPage: View {
    @Environment(ChapterShelf.self) private var shelf
    @Environment(PhoneStatus.self) private var status
    @Environment(PhoneActions.self) private var actions
    @Environment(PhoneThumbnails.self) private var thumbnails
    @Environment(PhoneRouter.self) private var router: PhoneRouter?
    @Environment(PhonePeople.self) private var people: PhonePeople?
    @Environment(PhoneTabBarMinimizeController.self) private var tabBar: PhoneTabBarMinimizeController?
    @Environment(\.phonePhotoZoomRegistry) private var photoZoomRegistry
    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale

    @State private var searchText = ""
    @State private var isSearchPresented = false
    @State private var filter: ChapterFilter = .none
    @State private var isShowingFilter = false
    @State private var inputsCache = MomentsInputsCache()
    @State private var sectionsCache = MomentsGridSectionsCache<MomentsPageSectionsSnapshot>()
    @State private var zoomTier: MomentsGridZoomTier
    @State private var zoomHapticTrigger = 0
    @State private var isSelecting = false
    @State private var selectedPhotoIDs: Set<String> = []
    @State private var showSelectedOnly = false
    @State private var showSelectedSnapshotIDs: Set<String> = []
    @State private var isSlideDragging = false
    @State private var sharePayload: MomentsSharePayload?
    @State private var isPreparingShare = false
    @State private var shareTask: Task<Void, Never>?
    @State private var activeShareToken: UUID?
    @State private var activeShareTempDir: URL?

    init() {
        let initialTier: MomentsGridZoomTier = MomentsGridZoomPersistence.loadInitialTier()
        _zoomTier = State(initialValue: initialTier)
    }

    var body: some View {
        let shelfState: ChaptersShelfState = status.shelf(hasChapters: shelf.mayHoldChapters)
        let normalizedSearch: String = MomentsGridSearchQuery.normalized(from: searchText)
        let hasSearch: Bool = !normalizedSearch.isEmpty
        let cacheKey = MomentsInputsCacheKey(
            shelfRevision: shelf.revision,
            cardCount: shelf.cards.count,
            commentsRevision: actions.commentsRevision,
            favoritesRevision: actions.favoritesRevision,
            peopleRevision: people?.revision ?? 0,
            noSharedChapters: shelfState == .noSharedChapters
        )
        let inputs: [MomentsSectionInput] = inputsCache.inputs(key: cacheKey) {
            shelfState == .noSharedChapters
                ? []
                : MomentsGridProjection.inputs(
                    from: shelf,
                    actions: actions,
                    personIDsByPhoto: people?.personIDsByPhoto ?? [:],
                    includeComments: true
                )
        }
        let totalLibraryPhotos: Int = inputsCache.totalPhotoCount
        let sectionsKey = MomentsGridSectionsCacheKey(
            inputVersion: inputsCache.buildCount,
            filter: filter,
            normalizedSearchQuery: normalizedSearch,
            calendarKey: MomentsGridCalendarKey(calendar)
        )
        let sectionsSnapshot: MomentsPageSectionsSnapshot = sectionsCache.value(for: sectionsKey) {
            let built: [MomentsGridSection] = MomentsGridProjection.sections(
                from: inputs,
                filter: filter,
                searchQuery: searchText,
                calendar: calendar
            )
            let orderedIDs: [String] = built.flatMap(\.photos).map(\.id)
            MomentsGridProjection.recordDisplayedPhotoIDs(orderedIDs, shelfRevision: shelf.revision)
            return MomentsPageSectionsSnapshot(
                sections: built,
                displayedCount: orderedIDs.count,
                allVisibleIDs: orderedIDs,
                allVisibleIDSet: Set(orderedIDs)
            )
        }
        let sections: [MomentsGridSection] = sectionsSnapshot.sections
        let displayedCount: Int = sectionsSnapshot.displayedCount
        let allVisibleIDs: [String] = sectionsSnapshot.allVisibleIDs
        let allVisibleIDSet: Set<String> = sectionsSnapshot.allVisibleIDSet
        let effectiveSelectedIDs: Set<String> = isSelecting
            ? MomentsGridSelectionBatchPolicy.prunedSelection(selectedPhotoIDs, validIDs: allVisibleIDSet)
            : []
        // Freeze the visible subset while "Show Selected" is active so unchecking
        // or sweeping across tiles never removes cells mid-drag or cascades reloads.
        let effectiveShowSelectedSnapshotIDs: Set<String> = (isSelecting && showSelectedOnly)
            ? showSelectedSnapshotIDs.intersection(allVisibleIDSet)
            : []
        let effectiveShowSelectedOnly: Bool = isSelecting
            && showSelectedOnly
            && !effectiveShowSelectedSnapshotIDs.isEmpty
        let gridSections: [MomentsGridSection] = effectiveShowSelectedOnly
            ? Self.selectedOnlySections(from: sections, selectedIDs: effectiveShowSelectedSnapshotIDs)
            : sections
        let gridDisplayedCount: Int = effectiveShowSelectedOnly
            ? effectiveShowSelectedSnapshotIDs.count
            : displayedCount
        let gridSectionsVersion: Int = Self.gridVersion(
            baseVersion: sectionsCache.computeCount,
            showSelectedOnly: effectiveShowSelectedOnly,
            snapshotIDs: effectiveShowSelectedSnapshotIDs
        )
        let favoriteIDs: Set<String> = isSelecting ? actions.favoritePhotoIDs() : []
        let targetFavorite: Bool = Self.resolvedTargetFavorite(
            isSelecting: isSelecting,
            selectedIDs: effectiveSelectedIDs,
            favoriteIDs: favoriteIDs,
            shelf: shelf
        )
        let hasActiveQuery: Bool = filter.isActive || hasSearch
        let hasPeople: Bool = !(people?.people.isEmpty ?? true)
        let canSelect: Bool = shelfState != .noSharedChapters && displayedCount > 0

        Group {
            if shelfState == .noSharedChapters {
                NoSharedChaptersView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Paper.canvas.ignoresSafeArea())
            } else {
                momentsBody(
                    state: shelfState,
                    sections: gridSections,
                    sectionsVersion: gridSectionsVersion,
                    totalLibraryPhotos: totalLibraryPhotos,
                    displayedCount: gridDisplayedCount,
                    hasActiveQuery: hasActiveQuery,
                    effectiveSelectedIDs: effectiveSelectedIDs,
                    allVisibleIDSet: allVisibleIDSet
                )
                // Always shown while browsing: a drawer that hides would collapse
                // on the way back from a photo and make the page jump. Attached on
                // a sibling background view so toggling it off during selection
                // never changes `MomentsGridView`'s structural identity.
                .background {
                    if !isSelecting {
                        Color.clear
                            .searchable(
                                text: $searchText,
                                isPresented: $isSearchPresented,
                                placement: .navigationBarDrawer(displayMode: .always),
                                prompt: Text("Search")
                            )
                    }
                }
            }
        }
        .foregroundStyle(Paper.ink)
        .tint(Paper.accent)
        .sensoryFeedback(.impact(weight: .light), trigger: zoomHapticTrigger)
        .navigationTitle(String(localized: "page.moments", defaultValue: "Moments"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(isSelecting ? .hidden : .visible, for: .tabBar)
        .overlay(alignment: .bottom) {
            if isSelecting {
                MomentsSelectionBar(
                    selectedCount: effectiveSelectedIDs.count,
                    showSelectedOnly: effectiveShowSelectedOnly,
                    targetFavorite: targetFavorite,
                    isPreparingShare: isPreparingShare,
                    onShare: {
                        prepareShare(photoIDs: allVisibleIDs.filter { effectiveSelectedIDs.contains($0) })
                    },
                    onToggleShowSelected: {
                        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                            if effectiveShowSelectedOnly {
                                showSelectedOnly = false
                                showSelectedSnapshotIDs = []
                            } else if !effectiveSelectedIDs.isEmpty {
                                showSelectedSnapshotIDs = effectiveSelectedIDs
                                showSelectedOnly = true
                            }
                        }
                    },
                    onToggleFavorite: {
                        applyBatchFavorite(
                            targetFavorite,
                            photoIDs: allVisibleIDs.filter { effectiveSelectedIDs.contains($0) }
                        )
                    }
                )
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .overlay {
            if isPreparingShare {
                WaitingIndicator()
                    .allowsHitTesting(false)
            }
        }
        .toolbar {
            if isSelecting {
                ToolbarItem(placement: .topBarLeading) {
                    let allSelected: Bool = !allVisibleIDSet.isEmpty
                        && effectiveSelectedIDs.count == allVisibleIDSet.count
                    Button(allSelected ? String(localized: "Deselect All") : String(localized: "Select All")) {
                        let next: Set<String> = MomentsGridSelectionBatchPolicy.toggledSelectAll(
                            currentSelection: effectiveSelectedIDs,
                            allVisibleIDs: allVisibleIDs
                        )
                        selectedPhotoIDs = next
                        if showSelectedOnly {
                            showSelectedOnly = false
                            showSelectedSnapshotIDs = []
                        }
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Paper.ink)
                    .accessibilityIdentifier("moments.select.toggleAll")
                }
                ToolbarItem(placement: .principal) {
                    Text(selectionHeaderTitle(count: effectiveSelectedIDs.count))
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(Paper.ink)
                        .accessibilityIdentifier("moments.select.count")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        exitSelectionMode()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Paper.ink)
                    }
                    .accessibilityLabel(String(localized: "Close"))
                    .accessibilityIdentifier("moments.select.done")
                }
            } else {
                ToolbarItem(placement: .principal) {
                    Color.clear
                        .frame(width: 1, height: 1)
                        .accessibilityHidden(true)
                }
                if canSelect {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(String(localized: "Select")) {
                            enterSelectionMode()
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Paper.ink)
                        .accessibilityIdentifier("moments.select.enter")
                    }
                }
                if shelfState != .noSharedChapters && (totalLibraryPhotos > 0 || filter.isActive) {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            isShowingFilter = true
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "line.3.horizontal.decrease")
                                    .accessibilityHidden(true)
                                Text(filterButtonTitle)
                                    .monospacedDigit()
                            }
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(filter.isActive ? Paper.accent : Paper.ink)
                        }
                        .accessibilityLabel(filterButtonTitle)
                        .accessibilityIdentifier("moments.filter.open")
                    }
                }
            }
        }
        .onChange(of: canSelect) { (_: Bool, nowCanSelect: Bool) in
            if isSelecting && !nowCanSelect {
                exitSelectionMode()
            }
        }
        .onChange(of: router?.isSelectingMoments ?? false) { (_: Bool, active: Bool) in
            if !active && isSelecting {
                exitSelectionMode()
            }
        }
        .onChange(of: sectionsCache.computeCount) { (_: Int, _: Int) in
            guard isSelecting else { return }
            if !canSelect {
                exitSelectionMode()
                return
            }
            let pruned: Set<String> = MomentsGridSelectionBatchPolicy.prunedSelection(
                selectedPhotoIDs,
                validIDs: allVisibleIDSet
            )
            if pruned != selectedPhotoIDs {
                selectedPhotoIDs = pruned
            }
            if showSelectedOnly {
                let prunedSnapshot: Set<String> = showSelectedSnapshotIDs.intersection(allVisibleIDSet)
                if prunedSnapshot != showSelectedSnapshotIDs {
                    showSelectedSnapshotIDs = prunedSnapshot
                }
                if prunedSnapshot.isEmpty || (pruned.isEmpty && !isSlideDragging) {
                    showSelectedOnly = false
                    showSelectedSnapshotIDs = []
                }
            }
        }
        .onDisappear {
            cancelSharePreparation()
            if isSelecting {
                isSelecting = false
                isSlideDragging = false
                selectedPhotoIDs = []
                showSelectedOnly = false
                showSelectedSnapshotIDs = []
                router?.isSelectingMoments = false
            }
        }
        .sheet(item: $sharePayload, onDismiss: {
            cleanupShareTempDirectory()
        }) { (payload: MomentsSharePayload) in
            MomentsShareActivityBridge(items: payload.fileURLs)
                .ignoresSafeArea()
        }
        .sheet(isPresented: $isShowingFilter) {
            ChaptersFilterSheet(
                entries: MomentsGridProjection.filterEntries(from: inputs),
                people: people?.people ?? [],
                initialFilter: filter,
                onApply: { (next: ChapterFilter) in
                    withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                        filter = next
                    }
                    isShowingFilter = false
                },
                onCancel: {
                    isShowingFilter = false
                }
            )
            .presentationDetents([hasPeople ? .fraction(0.75) : .fraction(0.62), .large])
        }
    }

    @ViewBuilder
    private func momentsBody(
        state: ChaptersShelfState,
        sections: [MomentsGridSection],
        sectionsVersion: Int,
        totalLibraryPhotos: Int,
        displayedCount: Int,
        hasActiveQuery: Bool,
        effectiveSelectedIDs: Set<String>,
        allVisibleIDSet: Set<String>
    ) -> some View {
        if totalLibraryPhotos > 0 && !sections.isEmpty {
            MomentsGridView(
                sections: sections,
                sectionsVersion: sectionsVersion,
                tier: zoomTier,
                header: AnyView(gridHeader(state: state, count: displayedCount)),
                headerKey: gridHeaderKey(state: state, count: displayedCount),
                isPinchEnabled: !isShowingFilter,
                reduceMotion: reduceMotion,
                locale: locale,
                calendar: calendar,
                thumbnails: thumbnails,
                actions: actions,
                shelf: shelf,
                router: router,
                tabBar: tabBar,
                zoomSourceRegistry: photoZoomRegistry,
                isSelecting: isSelecting,
                selectedPhotoIDs: effectiveSelectedIDs,
                bottomSelectionInset: isSelecting ? MomentsSelectionBar.reservedHeight : 0,
                onSelectionChange: { (updated: Set<String>) in
                    selectedPhotoIDs = updated
                    if updated.isEmpty && showSelectedOnly && !isSlideDragging {
                        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                            showSelectedOnly = false
                            showSelectedSnapshotIDs = []
                        }
                    }
                },
                onSlideDragChange: { (dragging: Bool) in
                    isSlideDragging = dragging
                    if !dragging && showSelectedOnly && selectedPhotoIDs.intersection(allVisibleIDSet).isEmpty {
                        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                            showSelectedOnly = false
                            showSelectedSnapshotIDs = []
                        }
                    }
                },
                onTierChange: { (next: MomentsGridZoomTier, _: MomentsGridZoomTier) in
                    zoomTier = next
                    zoomHapticTrigger += 1
                    MomentsGridZoomPersistence.save(next)
                }
            )
            .ignoresSafeArea()
            .background(Paper.canvas.ignoresSafeArea())
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    pageHeader(count: displayedCount)

                    if state == .joining {
                        JoiningBanner()
                    }

                    if !shelf.isBuilt && totalLibraryPhotos == 0 {
                        WaitingIndicator()
                            .frame(maxWidth: .infinity, minHeight: 160)
                            .padding(.horizontal, PhoneMetrics.screenInset)
                    } else if totalLibraryPhotos == 0 {
                        PaperEmptyState(
                            symbol: "photo.on.rectangle.angled",
                            title: String(localized: "No photos yet")
                        ) {
                            EmptyView()
                        }
                        .frame(maxWidth: .infinity, minHeight: 240)
                        .padding(.horizontal, PhoneMetrics.screenInset)
                        .accessibilityIdentifier("moments.empty")
                    } else {
                        filteredEmptyState(hasActiveQuery: hasActiveQuery)
                            .frame(maxWidth: .infinity, minHeight: 240)
                            .padding(.horizontal, PhoneMetrics.screenInset)
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
            .scrollDismissesKeyboard(.interactively)
            .phoneTabBarScrollTracking(for: .moments)
            .background(Paper.canvas.ignoresSafeArea())
        }
    }

    /// What the grid shows above its photos, scrolled with them: the
    /// page's title and count, and the banner while joining.
    private func gridHeader(state: ChaptersShelfState, count: Int) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            pageHeader(count: count)
            if state == .joining {
                JoiningBanner()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(Paper.ink)
        .tint(Paper.accent)
        .environment(\.locale, locale)
        .environment(\.calendar, calendar)
    }

    private func gridHeaderKey(state: ChaptersShelfState, count: Int) -> Int {
        var hasher = Hasher()
        hasher.combine(count)
        hasher.combine(shelf.isBuilt)
        hasher.combine(state == .joining)
        hasher.combine(locale.identifier)
        return hasher.finalize()
    }

    private func pageHeader(count: Int) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(String(localized: "page.moments", defaultValue: "Moments"))
                    .font(PaperType.hero)
                    .foregroundStyle(Paper.ink)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("moments.title")
                if shelf.isBuilt || count > 0 {
                    Text(String(localized: "count.photos", defaultValue: "\(count) photos"))
                        .font(.footnote)
                        .monospacedDigit()
                        .foregroundStyle(Paper.muted)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .accessibilityIdentifier("moments.count")
                }
                Spacer(minLength: 0)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(String(localized: "page.moments", defaultValue: "Moments"))
                    .font(PaperType.hero)
                    .foregroundStyle(Paper.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("moments.title")
                if shelf.isBuilt || count > 0 {
                    Text(String(localized: "count.photos", defaultValue: "\(count) photos"))
                        .font(.footnote)
                        .monospacedDigit()
                        .foregroundStyle(Paper.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("moments.count")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, PhoneMetrics.textInset)
    }

    @ViewBuilder
    private func filteredEmptyState(hasActiveQuery: Bool) -> some View {
        let message: String = filter.isActive
            ? String(localized: "Try changing your filters.")
            : String(localized: "Try other words.")
        PaperEmptyState(
            symbol: filter.isActive ? "line.3.horizontal.decrease.circle" : "magnifyingglass",
            title: String(localized: "No matching photos"),
            message: message
        ) {
            if hasActiveQuery {
                PhoneActionButton(
                    filter.isActive ? "Clear filters" : "Clear",
                    kind: .plain,
                    size: .small
                ) {
                    withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                        filter.clear()
                        searchText = ""
                    }
                }
                .accessibilityIdentifier("moments.filter.clear")
            }
        }
        .accessibilityIdentifier("moments.emptyFiltered")
    }

    private var filterButtonTitle: String {
        if filter.isActive {
            return String(localized: "Filter (\(filter.activeCount))")
        }
        return String(localized: "Filter")
    }

    private func selectionHeaderTitle(count: Int) -> String {
        if count > 0 {
            return String(localized: "\(count) items selected")
        }
        return String(localized: "Select photos")
    }

    private func enterSelectionMode() {
        isSearchPresented = false
        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
            isSelecting = true
            isSlideDragging = false
            selectedPhotoIDs = []
            showSelectedOnly = false
            showSelectedSnapshotIDs = []
            router?.isSelectingMoments = true
        }
    }

    private func exitSelectionMode() {
        cancelSharePreparation()
        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
            isSelecting = false
            isSlideDragging = false
            selectedPhotoIDs = []
            showSelectedOnly = false
            showSelectedSnapshotIDs = []
            router?.isSelectingMoments = false
        }
    }

    private func cancelSharePreparation() {
        activeShareToken = nil
        shareTask?.cancel()
        shareTask = nil
        isPreparingShare = false
        sharePayload = nil
        cleanupShareTempDirectory()
    }

    private func cleanupShareTempDirectory(matching expectedDir: URL? = nil) {
        if let expectedDir {
            try? FileManager.default.removeItem(at: expectedDir)
            if activeShareTempDir == expectedDir {
                activeShareTempDir = nil
            }
            return
        }
        guard let dir = activeShareTempDir else { return }
        activeShareTempDir = nil
        try? FileManager.default.removeItem(at: dir)
    }

    private func applyBatchFavorite(_ value: Bool, photoIDs: [String]) {
        guard !photoIDs.isEmpty else { return }
        var folded: [String: [String]] = [:]
        folded.reserveCapacity(photoIDs.count)
        for id in photoIDs {
            folded[id] = shelf.foldedPhotoIDs(for: id)
        }
        _ = actions.setFavorites(value, for: photoIDs, foldedIDsByPhoto: folded)
    }

    private func prepareShare(photoIDs: [String]) {
        guard !photoIDs.isEmpty, !isPreparingShare else { return }
        cleanupShareTempDirectory()
        isPreparingShare = true
        let token = UUID()
        activeShareToken = token
        let targetLongEdge: Int = MomentsShareExporter.targetLongEdge(
            photoCount: photoIDs.count,
            displayScale: displayScale
        )
        let tempDir: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("moments-share-\(UUID().uuidString)", isDirectory: true)
        activeShareTempDir = tempDir
        shareTask = Task { @MainActor in
            defer {
                if activeShareToken == token {
                    isPreparingShare = false
                    shareTask = nil
                }
            }
            let fileURLs: [URL] = await MomentsShareExporter.exportFiles(
                photoIDs: photoIDs,
                directory: tempDir,
                isStillActive: { isSelecting && activeShareToken == token }
            ) { id in
                let fallback: UIImage? = thumbnails.bestCachedImage(for: id)
                return await thumbnails.image(for: id, longEdgePixels: targetLongEdge) ?? fallback
            }
            guard !Task.isCancelled, isSelecting, activeShareToken == token, !fileURLs.isEmpty else {
                cleanupShareTempDirectory(matching: tempDir)
                return
            }
            sharePayload = MomentsSharePayload(fileURLs: fileURLs, tempDirectory: tempDir)
        }
    }

    @MainActor
    private static func resolvedTargetFavorite(
        isSelecting: Bool,
        selectedIDs: Set<String>,
        favoriteIDs: Set<String>,
        shelf: ChapterShelf
    ) -> Bool {
        guard isSelecting, !selectedIDs.isEmpty, !favoriteIDs.isEmpty else {
            return true
        }
        let allFavorited: Bool = selectedIDs.allSatisfy { id in
            favoriteIDs.contains(id) || shelf.foldedPhotoIDs(for: id).contains { favoriteIDs.contains($0) }
        }
        return MomentsGridSelectionBatchPolicy.targetFavoriteState(
            selectedIDs: selectedIDs,
            favoriteIDs: allFavorited ? selectedIDs : []
        )
    }

    private static func selectedOnlySections(
        from sections: [MomentsGridSection],
        selectedIDs: Set<String>
    ) -> [MomentsGridSection] {
        sections.compactMap { (section: MomentsGridSection) -> MomentsGridSection? in
            let kept: [MomentsPhotoEntry] = section.photos.filter { selectedIDs.contains($0.id) }
            guard !kept.isEmpty else { return nil }
            return MomentsGridSection(
                id: section.id,
                chapterID: section.chapterID,
                title: section.title,
                startDate: section.startDate,
                endDate: section.endDate,
                isShared: section.isShared,
                photos: kept
            )
        }
    }

    private static func gridVersion(
        baseVersion: Int,
        showSelectedOnly: Bool,
        snapshotIDs: Set<String>
    ) -> Int {
        guard showSelectedOnly else { return baseVersion }
        var hasher = Hasher()
        hasher.combine(baseVersion)
        hasher.combine(true)
        hasher.combine(snapshotIDs.count)
        for id in snapshotIDs.sorted() {
            hasher.combine(id)
        }
        return hasher.finalize()
    }
}

/// Cached section projection plus precomputed ordered IDs and set so selection
/// updates in 4,000+ photo libraries never re-flatten or rebuild `Set` per frame.
private struct MomentsPageSectionsSnapshot {
    let sections: [MomentsGridSection]
    let displayedCount: Int
    let allVisibleIDs: [String]
    let allVisibleIDSet: Set<String>
}

/// Exact invalidation key for `MomentsInputsCache`.
private struct MomentsInputsCacheKey: Equatable, Hashable {
    let shelfRevision: Int
    let cardCount: Int
    let commentsRevision: Int
    let favoritesRevision: Int
    let peopleRevision: Int
    let noSharedChapters: Bool
}

/// Caches projected `MomentsSectionInput` across search keystrokes so typing
/// filters in-memory entries with zero SwiftData fetches per character.
@MainActor
final class MomentsInputsCache {
    private var lastKey: AnyHashable?
    private var cached: [MomentsSectionInput] = []
    private(set) var totalPhotoCount = 0
    private(set) var buildCount = 0

    func inputs<Key: Hashable>(key: Key, build: () -> [MomentsSectionInput]) -> [MomentsSectionInput] {
        let wrapped = AnyHashable(key)
        if lastKey == wrapped {
            return cached
        }
        let built: [MomentsSectionInput] = build()
        lastKey = wrapped
        cached = built
        totalPhotoCount = built.reduce(0) { (sum: Int, input: MomentsSectionInput) -> Int in
            sum + input.photos.count
        }
        buildCount += 1
        return built
    }
}
