import MomentsCore
import SwiftUI
import UIKit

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
    @State private var isPreservingSearchForSelection = false
    @State private var filter: ChapterFilter = .none
    @State private var isShowingFilter = false
    @State private var filterSheetInitialSubpage: ChaptersFilterSheet.Subpage?
    @State private var projection = MomentsAsyncProjectionController()
    @State private var zoomTier: MomentsGridZoomTier
    @State private var zoomHapticTrigger = 0
    @State private var isSelecting = false
    @State private var isTabBarHidden = false
    @State private var isSelectionBarVisible = false
    @State private var selectionBarTransitionTask: Task<Void, Never>?
    @State private var selectedPhotoIDs: Set<String> = []
    @State private var showSelectedOnly = false
    @State private var showSelectedSnapshotIDs: Set<String> = []
    @State private var isSlideDragging = false
    @State private var sharePayload: MomentsSharePayload?
    @State private var isPreparingShare = false
    @State private var shareProgress: (completed: Int, total: Int)?
    @State private var shareUnavailableNoticeVisible = false
    @State private var shareTask: Task<Void, Never>?
    @State private var activeShareToken: UUID?
    @State private var activeShareTempDir: URL?
    @State private var browseMode: PhoneMomentsBrowseMode

    init() {
        let initialTier: MomentsGridZoomTier = MomentsGridZoomPersistence.loadInitialTier()
        _zoomTier = State(initialValue: initialTier)
        _browseMode = State(initialValue: PhoneMomentsBrowseModePersistence.loadInitialMode())
    }

    private var effectiveReduceMotion: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-MomentsUITestReduceMotion") {
            return true
        }
        #endif
        return reduceMotion
    }

    private var searchTextBinding: Binding<String> {
        Binding(
            get: { searchText },
            set: { (updated: String) in
                guard !isSelecting, !isPreservingSearchForSelection else { return }
                searchText = updated
            }
        )
    }

    private var searchPresentedBinding: Binding<Bool> {
        Binding(
            get: { isSearchPresented },
            set: { (updated: Bool) in
                if isSelecting || isPreservingSearchForSelection {
                    if !updated { isSearchPresented = false }
                    return
                }
                isSearchPresented = updated
            }
        )
    }

    static func selectionTransitionAnimation(entering: Bool, reduceMotion: Bool) -> Animation {
        if reduceMotion {
            return entering ? Motion.fadeIn : Motion.fadeOut
        }
        return Motion.quick
    }

    var body: some View {
        let shelfState: ChaptersShelfState = status.shelf(hasChapters: shelf.mayHoldChapters)
        let normalizedDebouncedSearch: String = MomentsGridSearchQuery.normalized(from: projection.debouncedSearchText)
        let hasSearch: Bool = !normalizedDebouncedSearch.isEmpty
        let isSearchActive: Bool = isSearchPresented
            || !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || hasSearch
        // Only subscribe to `TranslationSearchFeeder.shared.revision` while
        // search is active so background pre-warming never triggers body
        // re-evaluations or MainActor snapshot rebuilds while browsing the grid.
        let observedTranslationRevision: Int = isSearchActive ? TranslationSearchFeeder.shared.revision : -1
        let calendarKey = MomentsGridCalendarKey(calendar)
        let inputsKey = MomentsInputsCacheKey(
            shelfRevision: shelf.revision,
            collectionMemoriesRevision: shelf.collectionMemoriesRevision,
            cardCount: shelf.cards.count,
            commentsRevision: actions.commentsRevision,
            favoritesRevision: actions.favoritesRevision,
            recentDayDraftVersion: actions.recentDayDraftVersion,
            mediaIndexVersion: actions.mediaIndexVersion,
            peopleRevision: people?.revision ?? 0,
            translationRevision: projection.effectiveTranslationRevision,
            voiceRevision: actions.isVoiceMemoriesEnabled ? actions.voiceRevision : 0,
            noSharedChapters: shelfState == .noSharedChapters,
            calendarKey: calendarKey
        )
        let sectionsKey = MomentsGridSectionsCacheKey(
            inputVersion: projection.inputsVersion,
            filter: filter,
            normalizedSearchQuery: normalizedDebouncedSearch,
            calendarKey: calendarKey
        )
        let totalLibraryPhotos: Int = projection.totalLibraryPhotos
        let sectionsSnapshot: MomentsPageSectionsSnapshot = projection.snapshot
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
            baseVersion: projection.sectionsVersion,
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
        let hasActiveQuery: Bool = filter.isActive || hasSearch || !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasPeople: Bool = !(people?.people.isEmpty ?? true)
        let canSelect: Bool = shelfState != .noSharedChapters && displayedCount > 0 && browseMode == .grid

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
                                text: searchTextBinding,
                                isPresented: searchPresentedBinding,
                                placement: .navigationBarDrawer(displayMode: .always),
                                prompt: Text("Search")
                            )
                            .searchPresentationToolbarBehavior(.avoidHidingContent)
                    }
                }
            }
        }
        .foregroundStyle(Paper.ink)
        .tint(Paper.accent)
        .sensoryFeedback(.impact(weight: .light), trigger: zoomHapticTrigger)
        .navigationTitle(String(localized: "page.moments", defaultValue: "Moments"))
        .navigationBarTitleDisplayMode(isSelecting || browseMode == .calendar ? .inline : .large)
        .toolbar(isTabBarHidden ? .hidden : .visible, for: .tabBar)
        .overlay(alignment: .bottom) {
            if isSelectionBarVisible {
                MomentsSelectionBar(
                    selectedCount: effectiveSelectedIDs.count,
                    showSelectedOnly: effectiveShowSelectedOnly,
                    targetFavorite: targetFavorite,
                    isPreparingShare: isPreparingShare,
                    onShare: {
                        prepareShare(photoIDs: allVisibleIDs.filter { effectiveSelectedIDs.contains($0) })
                    },
                    onToggleShowSelected: {
                        withAnimation(Self.selectionTransitionAnimation(entering: !effectiveShowSelectedOnly, reduceMotion: effectiveReduceMotion)) {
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
                .transition(effectiveReduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .overlay {
            if isPreparingShare {
                shareProgressOverlay
            }
        }
        .overlay(alignment: .bottom) {
            if shareUnavailableNoticeVisible {
                PhoneNotice(
                    String(localized: "Could not prepare photos"),
                    symbol: "icloud.slash",
                    message: Text("Offline photos cannot be shared until they download from iCloud.")
                ) {
                    PhoneActionButton("OK", kind: .plain, size: .small) {
                        withAnimation(Self.selectionTransitionAnimation(entering: false, reduceMotion: effectiveReduceMotion)) {
                            shareUnavailableNoticeVisible = false
                        }
                    }
                    .accessibilityIdentifier("moments.share.unavailable.ok")
                }
                .padding(.horizontal, PhoneMetrics.screenInset)
                .padding(.bottom, isSelectionBarVisible ? MomentsSelectionBar.reservedHeight + 12 : 16)
                .transition(effectiveReduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                .accessibilityIdentifier("moments.share.unavailable")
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
                            filterSheetInitialSubpage = nil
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
        .task(id: inputsKey) {
            await projection.rebuildInputsIfNeeded(
                key: inputsKey,
                shelf: shelf,
                actions: actions,
                people: people?.people ?? [],
                personIDsByPhoto: people?.personIDsByPhoto ?? [:],
                translatedTermsBySourceHash: TranslationSearchFeeder.shared.termsBySourceHash,
                filter: filter,
                searchQuery: projection.debouncedSearchText,
                calendar: calendar
            )
        }
        .task(id: sectionsKey) {
            await projection.recomputeSectionsIfNeeded(
                key: sectionsKey,
                searchQuery: projection.debouncedSearchText,
                shelfRevision: shelf.revision,
                calendar: calendar
            )
        }
        .onChange(of: searchText) { (_: String, updated: String) in
            projection.updateSearchText(updated)
            if !updated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                projection.syncTranslationRevisionForSearchIfNeeded(
                    latestRevision: TranslationSearchFeeder.shared.revision
                )
            }
        }
        .onChange(of: isSearchPresented) { (_: Bool, presented: Bool) in
            if presented {
                projection.syncTranslationRevisionForSearchIfNeeded(
                    latestRevision: TranslationSearchFeeder.shared.revision
                )
            } else if !isSearchActive {
                projection.cancelPendingTranslationCoalesce()
            }
        }
        .onChange(of: observedTranslationRevision) { (_: Int, updated: Int) in
            guard isSearchActive, updated >= 0 else { return }
            projection.noteTranslationRevisionChanged(updated, isSearchActive: true)
        }
        .onAppear {
            TranslationSearchFeeder.shared.start()
            projection.syncSearchTextOnAppear(searchText)
            if isSearchActive {
                projection.syncTranslationRevisionForSearchIfNeeded(
                    latestRevision: TranslationSearchFeeder.shared.revision
                )
            }
            consumePendingFilterRequestIfNeeded(shelfState: shelfState)
        }
        .onChange(of: router?.pendingMomentsFilterRequest) { (_: PhoneRouter.MomentsFilterSheetRequest?, _: PhoneRouter.MomentsFilterSheetRequest?) in
            consumePendingFilterRequestIfNeeded(shelfState: shelfState)
        }
        .onChange(of: router?.tab) { (_: PhoneTab?, _: PhoneTab?) in
            consumePendingFilterRequestIfNeeded(shelfState: shelfState)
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
        .onChange(of: browseMode) { (_: PhoneMomentsBrowseMode, updated: PhoneMomentsBrowseMode) in
            PhoneMomentsBrowseModePersistence.save(updated)
            if updated == .calendar && isSelecting {
                exitSelectionMode()
            }
            if updated == .grid {
                MomentsGridProjection.recordDisplayedPhotoIDs(allVisibleIDs, shelfRevision: shelf.revision)
            }
        }
        .onChange(of: projection.sectionsVersion) { (_: Int, _: Int) in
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
            selectionBarTransitionTask?.cancel()
            selectionBarTransitionTask = nil
            projection.cancelPendingSearchDebounce()
            cancelSharePreparation()
            shareUnavailableNoticeVisible = false
            isSelectionBarVisible = false
            isTabBarHidden = false
            isPreservingSearchForSelection = false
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
        .sheet(isPresented: $isShowingFilter, onDismiss: {
            filterSheetInitialSubpage = nil
        }) {
            ChaptersFilterSheet(
                entries: projection.filterEntries,
                people: people?.people ?? [],
                initialFilter: filter,
                initialSubpage: filterSheetInitialSubpage,
                onApply: { (next: ChapterFilter) in
                    withAnimation(Self.selectionTransitionAnimation(entering: true, reduceMotion: effectiveReduceMotion)) {
                        filter = next
                    }
                    isShowingFilter = false
                },
                onCancel: {
                    isShowingFilter = false
                }
            )
            .presentationDetents([hasPeople || filterSheetInitialSubpage == .people ? .fraction(0.75) : .fraction(0.62), .large])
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
            if browseMode == .calendar && !isSelecting {
                MomentsCalendarView(
                    sections: sections,
                    sectionsVersion: sectionsVersion,
                    browseMode: $browseMode
                )
            } else {
                MomentsGridView(
                sections: sections,
                sectionsVersion: sectionsVersion,
                listKey: gridListKey,
                tier: zoomTier,
                header: AnyView(gridHeader(state: state)),
                headerKey: gridHeaderKey(state: state),
                isPinchEnabled: !isShowingFilter,
                reduceMotion: effectiveReduceMotion,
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
                        withAnimation(Self.selectionTransitionAnimation(entering: false, reduceMotion: effectiveReduceMotion)) {
                            showSelectedOnly = false
                            showSelectedSnapshotIDs = []
                        }
                    }
                },
                onSlideDragChange: { (dragging: Bool) in
                    isSlideDragging = dragging
                    if !dragging && showSelectedOnly && selectedPhotoIDs.intersection(allVisibleIDSet).isEmpty {
                        withAnimation(Self.selectionTransitionAnimation(entering: false, reduceMotion: effectiveReduceMotion)) {
                            showSelectedOnly = false
                            showSelectedSnapshotIDs = []
                        }
                    }
                },
                onTierChange: { (next: MomentsGridZoomTier, _: MomentsGridZoomTier) in
                    zoomTier = next
                    if PhoneHapticPolicy.triggersHaptic(for: .gridZoomTier) {
                        zoomHapticTrigger += 1
                    }
                    MomentsGridZoomPersistence.save(next)
                }
                )
                .ignoresSafeArea()
                .phoneSyncLargeTitleScrollView()
                .background(Paper.canvas.ignoresSafeArea())
            }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if state == .joining {
                        JoiningBanner()
                    }
                    if totalLibraryPhotos > 0 && !isSelecting {
                        MomentsBrowseModeRow(selection: $browseMode)
                    }

                    if (!shelf.isBuilt || !projection.hasBuiltOnce) && totalLibraryPhotos == 0 {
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
    /// joining banner while joining (the page title lives in the native
    /// `NavigationStack` large title bar).
    @ViewBuilder
    private func gridHeader(state: ChaptersShelfState) -> some View {
        if state == .joining || !isSelecting {
            VStack(alignment: .leading, spacing: 10) {
                if state == .joining {
                    JoiningBanner()
                }
                if !isSelecting {
                    MomentsBrowseModeRow(selection: $browseMode)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(Paper.ink)
            .tint(Paper.accent)
            .environment(\.locale, locale)
            .environment(\.calendar, calendar)
        } else {
            EmptyView()
        }
    }

    private func gridHeaderKey(state: ChaptersShelfState) -> Int {
        var hasher = Hasher()
        hasher.combine(state == .joining)
        hasher.combine(isSelecting)
        hasher.combine(browseMode)
        hasher.combine(locale.identifier)
        return hasher.finalize()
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
                    withAnimation(Self.selectionTransitionAnimation(entering: true, reduceMotion: effectiveReduceMotion)) {
                        filter.clear()
                        searchText = ""
                        projection.updateSearchText("")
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

    private func consumePendingFilterRequestIfNeeded(shelfState: ChaptersShelfState) {
        guard router?.tab == .moments,
              let request = router?.consumePendingMomentsFilterRequest() else {
            return
        }
        guard shelfState != .noSharedChapters else { return }
        if isSelecting {
            exitSelectionMode()
        }
        switch request {
        case .people:
            filterSheetInitialSubpage = .people
        }
        isShowingFilter = true
    }

    private func selectionHeaderTitle(count: Int) -> String {
        if count > 0 {
            return String(localized: "\(count) items selected")
        }
        return String(localized: "Select photos")
    }

    private func enterSelectionMode() {
        selectionBarTransitionTask?.cancel()
        selectionBarTransitionTask = nil
        // Preserve the active search query and results while selecting (option B,
        // aligned with Apple Photos): commit any pending debounced text right away,
        // guard the `.searchable` text binding, and end search editing plus
        // deactivate any active `UISearchController` without animation BEFORE
        // toggling `isSelecting` (which unmounts `.searchable`), so UIKit never
        // orphans a blinking text cursor or unfinished search-dismissal animation.
        projection.commitSearchTextImmediately(searchText)
        isPreservingSearchForSelection = true
        isSearchPresented = false
        MomentsSearchEditing.endEditingAndDeactivateSearchControllers()
        if effectiveReduceMotion {
            withAnimation(Motion.fadeIn) {
                isSelecting = true
                isTabBarHidden = true
                isSlideDragging = false
                selectedPhotoIDs = []
                showSelectedOnly = false
                showSelectedSnapshotIDs = []
                router?.isSelectingMoments = true
            }
            selectionBarTransitionTask = Task { @MainActor in
                // Let the system TabBar finish fading out before fading in the
                // selection bar in the same bottom slot (zero overlap frames).
                try? await Task.sleep(for: .seconds(MotionTiming.settle))
                guard !Task.isCancelled, isSelecting else { return }
                withAnimation(Motion.fadeIn) {
                    isSelectionBarVisible = true
                }
                selectionBarTransitionTask = nil
            }
        } else {
            withAnimation(Motion.quick) {
                isSelecting = true
                isTabBarHidden = true
                isSelectionBarVisible = true
                isSlideDragging = false
                selectedPhotoIDs = []
                showSelectedOnly = false
                showSelectedSnapshotIDs = []
                router?.isSelectingMoments = true
            }
        }
        isPreservingSearchForSelection = false
    }

    private func exitSelectionMode() {
        selectionBarTransitionTask?.cancel()
        selectionBarTransitionTask = nil
        cancelSharePreparation()
        shareUnavailableNoticeVisible = false
        isSearchPresented = false
        if effectiveReduceMotion {
            withAnimation(Motion.fadeOut) {
                isSelecting = false
                isSelectionBarVisible = false
                isSlideDragging = false
                selectedPhotoIDs = []
                showSelectedOnly = false
                showSelectedSnapshotIDs = []
                router?.isSelectingMoments = false
            }
            selectionBarTransitionTask = Task { @MainActor in
                // Let `MomentsSelectionBar` finish fading out (`MotionTiming.fadeOut`)
                // before restoring the system TabBar so both bars never overlap.
                try? await Task.sleep(for: .seconds(MotionTiming.settle))
                guard !Task.isCancelled, !isSelecting else { return }
                isTabBarHidden = false
                selectionBarTransitionTask = nil
            }
        } else {
            withAnimation(Motion.quick) {
                isSelecting = false
                isTabBarHidden = false
                isSelectionBarVisible = false
                isSlideDragging = false
                selectedPhotoIDs = []
                showSelectedOnly = false
                showSelectedSnapshotIDs = []
                router?.isSelectingMoments = false
            }
        }
    }

    private func cancelSharePreparation() {
        activeShareToken = nil
        shareTask?.cancel()
        shareTask = nil
        isPreparingShare = false
        shareProgress = nil
        sharePayload = nil
        cleanupShareTempDirectory()
    }

    private var shareProgressOverlay: some View {
        let completed: Int = shareProgress?.completed ?? 0
        let total: Int = max(1, shareProgress?.total ?? 1)
        return ZStack {
            Paper.shadow.opacity(0.18)
                .ignoresSafeArea()
            VStack(spacing: 12) {
                WaitingIndicator()
                Text(String(localized: "Preparing photos (\(completed)/\(total))…"))
                    .font(.subheadline.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(Paper.ink)
                    .multilineTextAlignment(.center)
                PhoneActionButton("Cancel", kind: .plain, size: .small) {
                    cancelSharePreparation()
                }
                .accessibilityIdentifier("moments.share.cancel")
            }
            .frame(maxWidth: 260)
            .phoneGlassPanel(solid: true)
            .padding(.horizontal, PhoneMetrics.screenInset)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("moments.share.progress")
        }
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
        shareUnavailableNoticeVisible = false
        isPreparingShare = true
        shareProgress = (completed: 0, total: photoIDs.count)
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
                    shareProgress = nil
                    shareTask = nil
                }
            }
            let fileURLs: [URL] = await MomentsShareExporter.exportFiles(
                photoIDs: photoIDs,
                directory: tempDir,
                isStillActive: { isSelecting && activeShareToken == token },
                onProgress: { (completed: Int, total: Int) in
                    guard activeShareToken == token else { return }
                    shareProgress = (completed: completed, total: total)
                }
            ) { id in
                let fallback: UIImage? = thumbnails.bestCachedImage(for: id)
                return await thumbnails.image(for: id, longEdgePixels: targetLongEdge) ?? fallback
            }
            guard !Task.isCancelled, isSelecting, activeShareToken == token else {
                cleanupShareTempDirectory(matching: tempDir)
                return
            }
            guard !fileURLs.isEmpty else {
                cleanupShareTempDirectory(matching: tempDir)
                withAnimation(Self.selectionTransitionAnimation(entering: true, reduceMotion: effectiveReduceMotion)) {
                    shareUnavailableNoticeVisible = true
                }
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

    /// Which list the grid shows: the filter, the search, "Show Selected".
    private var gridListKey: Int {
        var hasher = Hasher()
        hasher.combine(filter)
        hasher.combine(MomentsGridSearchQuery.normalized(from: projection.debouncedSearchText))
        hasher.combine(isSelecting && showSelectedOnly)
        return hasher.finalize()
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
struct MomentsPageSectionsSnapshot: Sendable {
    let sections: [MomentsGridSection]
    let displayedCount: Int
    let allVisibleIDs: [String]
    let allVisibleIDSet: Set<String>

    static let empty = MomentsPageSectionsSnapshot(
        sections: [],
        displayedCount: 0,
        allVisibleIDs: [],
        allVisibleIDSet: []
    )
}

/// Exact invalidation key for `MomentsInputsCache` and `MomentsAsyncProjectionController`.
struct MomentsInputsCacheKey: Equatable, Hashable, Sendable {
    let shelfRevision: Int
    let collectionMemoriesRevision: Int
    let cardCount: Int
    let commentsRevision: Int
    let favoritesRevision: Int
    let recentDayDraftVersion: RecentActionsDayDraftVersion
    let mediaIndexVersion: RecentMediaIndexVersion
    let peopleRevision: Int
    var translationRevision: Int = 0
    var voiceRevision: Int = 0
    let noSharedChapters: Bool
    let calendarKey: MomentsGridCalendarKey
}

/// Drives off-main-thread Moments projection, pre-folded `PhotoSearchIndex`
/// construction, and debounced search filtering so `MomentsPage.body` never
/// iterates 50,000 photos synchronously on the main thread.
@MainActor
@Observable
final class MomentsAsyncProjectionController {
    /// Debounce delay for typed search queries on the Moments tab (clearing to
    /// empty bypasses the debounce immediately).
    static let searchDebounceDelay: Duration = .milliseconds(150)
    /// Coalescing window for bursts of background translation cache updates
    /// while search is active so N prewarm writes trigger at most one rebuild.
    static let translationCoalesceDelay: Duration = .milliseconds(300)

    private struct BuiltInputsPayload: Sendable {
        let inputs: [MomentsSectionInput]
        let searchIndex: PhotoSearchIndex
        let filterEntries: [ChapterFilterEntry]
        let totalPhotos: Int
        let sectionsSnapshot: MomentsPageSectionsSnapshot
    }

    private(set) var snapshot: MomentsPageSectionsSnapshot = .empty
    private(set) var totalLibraryPhotos: Int = 0
    private(set) var inputsVersion: Int = 0
    private(set) var sectionsVersion: Int = 0
    private(set) var filterEntries: [ChapterFilterEntry] = []
    private(set) var hasBuiltOnce: Bool = false
    private(set) var debouncedSearchText: String = ""
    /// Coalesced translation revision incorporated into `MomentsInputsCacheKey`
    /// only when search is active (or enters search), keeping non-search grid
    /// browsing unaffected by background pre-warm bursts.
    private(set) var effectiveTranslationRevision: Int = 0

    @ObservationIgnored private var inputs: [MomentsSectionInput] = []
    @ObservationIgnored private var searchIndex: PhotoSearchIndex?
    @ObservationIgnored private var lastInputsKey: MomentsInputsCacheKey?
    @ObservationIgnored private var lastSectionsKey: MomentsGridSectionsCacheKey?
    @ObservationIgnored private var inputsGeneration: UInt64 = 0
    @ObservationIgnored private var sectionsGeneration: UInt64 = 0
    @ObservationIgnored private var searchDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var latestTranslationRevision: Int = 0
    @ObservationIgnored private var translationCoalesceTask: Task<Void, Never>?
    @ObservationIgnored private var activeInputsBuildTask: Task<BuiltInputsPayload?, Never>?
    @ObservationIgnored private var activeSectionsBuildTask: Task<MomentsPageSectionsSnapshot?, Never>?
    @ObservationIgnored private(set) var translationRevisionCommitCount: Int = 0
    @ObservationIgnored private(set) var inputsBuildStartCount: Int = 0
    /// Optional async checkpoint hook invoked inside the detached rebuild task
    /// so tests can deterministically verify cancellation propagation.
    @ObservationIgnored var onBackgroundInputsBuildCheckpoint: (@Sendable () async -> Void)?

    /// Records a `TranslationSearchFeeder.revision` change. While search is
    /// inactive this never schedules a rebuild; while search is active, rapid
    /// bursts are coalesced so N pre-warm writes trigger at most one commit.
    func noteTranslationRevisionChanged(
        _ revision: Int,
        isSearchActive: Bool,
        delay: Duration = MomentsAsyncProjectionController.translationCoalesceDelay
    ) {
        latestTranslationRevision = revision
        guard isSearchActive else {
            translationCoalesceTask?.cancel()
            translationCoalesceTask = nil
            return
        }
        guard effectiveTranslationRevision != revision else {
            translationCoalesceTask?.cancel()
            translationCoalesceTask = nil
            return
        }
        translationCoalesceTask?.cancel()
        translationCoalesceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.translationCoalesceTask = nil
            let target = self.latestTranslationRevision
            if self.effectiveTranslationRevision != target {
                self.effectiveTranslationRevision = target
                self.translationRevisionCommitCount += 1
            }
        }
    }

    /// Commits any accumulated background translation revision once when search
    /// becomes active so cross-language search sees all pre-warmed entries.
    func syncTranslationRevisionForSearchIfNeeded(latestRevision: Int) {
        latestTranslationRevision = latestRevision
        translationCoalesceTask?.cancel()
        translationCoalesceTask = nil
        if effectiveTranslationRevision != latestRevision {
            effectiveTranslationRevision = latestRevision
            translationRevisionCommitCount += 1
        }
    }

    func cancelPendingTranslationCoalesce() {
        translationCoalesceTask?.cancel()
        translationCoalesceTask = nil
    }

    /// Schedules debounced propagation of `text` to `debouncedSearchText`
    /// (clearing to empty or whitespace-only applies immediately).
    func updateSearchText(
        _ text: String,
        delay: Duration = MomentsAsyncProjectionController.searchDebounceDelay
    ) {
        searchDebounceTask?.cancel()
        searchDebounceTask = nil
        let target: String = Self.effectiveSearchText(from: text)
        if target.isEmpty {
            if !debouncedSearchText.isEmpty {
                debouncedSearchText = ""
            }
            return
        }
        guard debouncedSearchText != target else { return }
        searchDebounceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.searchDebounceTask = nil
            self.debouncedSearchText = target
        }
    }

    /// Cancels any pending search debounce, translation coalesce, and in-flight
    /// background rebuild tasks when the Moments page disappears.
    func cancelPendingSearchDebounce() {
        searchDebounceTask?.cancel()
        searchDebounceTask = nil
        translationCoalesceTask?.cancel()
        translationCoalesceTask = nil
        activeInputsBuildTask?.cancel()
        activeInputsBuildTask = nil
        activeSectionsBuildTask?.cancel()
        activeSectionsBuildTask = nil
    }

    /// Commits `currentSearchText` synchronously and cancels any pending debounce
    /// task (used when entering selection mode from an active search so selection
    /// operates on the exact query currently shown, and on `onAppear` resync).
    func commitSearchTextImmediately(_ currentSearchText: String) {
        searchDebounceTask?.cancel()
        searchDebounceTask = nil
        let target: String = Self.effectiveSearchText(from: currentSearchText)
        if debouncedSearchText != target {
            debouncedSearchText = target
        }
    }

    /// Re-syncs `debouncedSearchText` immediately when returning to the Moments
    /// page (`onAppear`) if a prior `onDisappear` cancelled an in-flight debounce.
    func syncSearchTextOnAppear(_ currentSearchText: String) {
        commitSearchTextImmediately(currentSearchText)
    }

    private static func effectiveSearchText(from text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : text
    }

    func rebuildInputsIfNeeded(
        key: MomentsInputsCacheKey,
        shelf: ChapterShelf,
        actions: PhoneActions,
        people: [PhonePeople.Entry],
        personIDsByPhoto: [String: Set<String>],
        translatedTermsBySourceHash: [String: [String]] = [:],
        filter: ChapterFilter,
        searchQuery: String,
        calendar: Calendar
    ) async {
        guard lastInputsKey != key else { return }
        inputsGeneration &+= 1
        let generation: UInt64 = inputsGeneration
        activeInputsBuildTask?.cancel()
        activeInputsBuildTask = nil

        if key.noSharedChapters {
            lastInputsKey = key
            inputs = []
            searchIndex = nil
            filterEntries = []
            totalLibraryPhotos = 0
            inputsVersion &+= 1
            snapshot = .empty
            sectionsVersion &+= 1
            hasBuiltOnce = true
            MomentsGridProjection.recordDisplayedPhotoIDs([], shelfRevision: key.shelfRevision)
            return
        }

        inputsBuildStartCount += 1
        let sourceSnapshot: MomentsProjectionSourceSnapshot = MomentsGridProjection.captureSourceSnapshot(
            from: shelf,
            actions: actions,
            people: people,
            personIDsByPhoto: personIDsByPhoto,
            includeComments: true,
            translatedTermsBySourceHash: translatedTermsBySourceHash
        )
        let normalizedSearch: String = MomentsGridSearchQuery.normalized(from: searchQuery)
        let checkpoint = onBackgroundInputsBuildCheckpoint
        let buildTask = Task.detached(priority: .userInitiated) { () -> BuiltInputsPayload? in
            if Task.isCancelled { return nil }
            let projectedInputs = MomentsGridProjection.buildInputs(from: sourceSnapshot)
            if Task.isCancelled { return nil }
            if let checkpoint {
                await checkpoint()
                if Task.isCancelled { return nil }
            }
            let index = MomentsGridProjection.buildSearchIndex(from: projectedInputs, calendar: calendar)
            if Task.isCancelled { return nil }
            let entries = MomentsGridProjection.filterEntries(from: projectedInputs)
            let total = projectedInputs.reduce(0) { $0 + $1.photos.count }
            let builtSections = MomentsGridProjection.sections(
                from: projectedInputs,
                filter: filter,
                searchQuery: searchQuery,
                searchIndex: index,
                calendar: calendar
            )
            if Task.isCancelled { return nil }
            let orderedIDs = builtSections.flatMap(\.photos).map(\.id)
            let snap = MomentsPageSectionsSnapshot(
                sections: builtSections,
                displayedCount: orderedIDs.count,
                allVisibleIDs: orderedIDs,
                allVisibleIDSet: Set(orderedIDs)
            )
            return BuiltInputsPayload(
                inputs: projectedInputs,
                searchIndex: index,
                filterEntries: entries,
                totalPhotos: total,
                sectionsSnapshot: snap
            )
        }
        activeInputsBuildTask = buildTask
        let built: BuiltInputsPayload? = await withTaskCancellationHandler {
            await buildTask.value
        } onCancel: {
            buildTask.cancel()
        }
        if generation == inputsGeneration {
            activeInputsBuildTask = nil
        }

        guard let built, generation == inputsGeneration, !Task.isCancelled else { return }
        lastInputsKey = key
        inputs = built.inputs
        searchIndex = built.searchIndex
        filterEntries = built.filterEntries
        totalLibraryPhotos = built.totalPhotos
        inputsVersion &+= 1
        lastSectionsKey = MomentsGridSectionsCacheKey(
            inputVersion: inputsVersion,
            filter: filter,
            normalizedSearchQuery: normalizedSearch,
            calendarKey: MomentsGridCalendarKey(calendar)
        )
        snapshot = built.sectionsSnapshot
        sectionsVersion &+= 1
        hasBuiltOnce = true
        MomentsGridProjection.recordDisplayedPhotoIDs(
            built.sectionsSnapshot.allVisibleIDs,
            shelfRevision: key.shelfRevision
        )
    }

    func recomputeSectionsIfNeeded(
        key: MomentsGridSectionsCacheKey,
        searchQuery: String,
        shelfRevision: Int,
        calendar: Calendar
    ) async {
        guard hasBuiltOnce, lastSectionsKey != key else { return }
        sectionsGeneration &+= 1
        let generation: UInt64 = sectionsGeneration
        activeSectionsBuildTask?.cancel()
        activeSectionsBuildTask = nil
        let currentInputs: [MomentsSectionInput] = inputs
        let currentIndex: PhotoSearchIndex? = searchIndex

        let buildTask = Task.detached(priority: .userInitiated) { () -> MomentsPageSectionsSnapshot? in
            if Task.isCancelled { return nil }
            let builtSections = MomentsGridProjection.sections(
                from: currentInputs,
                filter: key.filter,
                searchQuery: searchQuery,
                searchIndex: currentIndex,
                calendar: calendar
            )
            if Task.isCancelled { return nil }
            let orderedIDs = builtSections.flatMap(\.photos).map(\.id)
            return MomentsPageSectionsSnapshot(
                sections: builtSections,
                displayedCount: orderedIDs.count,
                allVisibleIDs: orderedIDs,
                allVisibleIDSet: Set(orderedIDs)
            )
        }
        activeSectionsBuildTask = buildTask
        let builtSnapshot: MomentsPageSectionsSnapshot? = await withTaskCancellationHandler {
            await buildTask.value
        } onCancel: {
            buildTask.cancel()
        }
        if generation == sectionsGeneration {
            activeSectionsBuildTask = nil
        }

        guard let builtSnapshot, generation == sectionsGeneration, !Task.isCancelled else { return }
        lastSectionsKey = key
        snapshot = builtSnapshot
        sectionsVersion &+= 1
        MomentsGridProjection.recordDisplayedPhotoIDs(
            builtSnapshot.allVisibleIDs,
            shelfRevision: shelfRevision
        )
    }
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

/// Ends active search-bar editing and deactivates any active
/// `UISearchController` without animation before `.searchable` is unmounted
/// (entering selection mode from an active search), so UIKit never leaves a
/// blinking cursor or unfinished search dismissal animation behind.
@MainActor
enum MomentsSearchEditing {
    static func endEditingAndDeactivateSearchControllers() {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        for scene in scenes {
            for window in scene.windows {
                deactivateSearchControllers(in: window.rootViewController)
                window.endEditing(true)
            }
        }
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
    }

    static func deactivateSearchControllers(in root: UIViewController?) {
        guard let root else { return }
        var queue: [UIViewController] = [root]
        var visited: Set<ObjectIdentifier> = []
        while !queue.isEmpty {
            let vc = queue.removeFirst()
            guard visited.insert(ObjectIdentifier(vc)).inserted else { continue }
            if let searchController = vc.navigationItem.searchController {
                endSearchEditing(searchController)
            }
            if let searchController = vc as? UISearchController {
                endSearchEditing(searchController)
            }
            queue.append(contentsOf: vc.children)
            if let nav = vc as? UINavigationController {
                queue.append(contentsOf: nav.viewControllers)
            }
            if let tabs = vc as? UITabBarController, let tabVCs = tabs.viewControllers {
                queue.append(contentsOf: tabVCs)
            }
            if let presented = vc.presentedViewController {
                queue.append(presented)
            }
        }
    }

    private static func endSearchEditing(_ searchController: UISearchController) {
        searchController.searchBar.searchTextField.resignFirstResponder()
        searchController.searchBar.endEditing(true)
        if searchController.isActive {
            UIView.performWithoutAnimation {
                searchController.isActive = false
            }
        }
    }
}
