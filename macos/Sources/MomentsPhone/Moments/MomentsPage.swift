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
    @Environment(\.calendar) private var calendar
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var searchText = ""
    @State private var filter: ChapterFilter = .none
    @State private var isShowingFilter = false
    @State private var inputsCache = MomentsInputsCache()
    @State private var sectionsCache = MomentsGridSectionsCache<MomentsGridSectionsSnapshot>()
    @State private var zoomTier: MomentsGridZoomTier
    @State private var isPinching = false
    @State private var pinchFrames = MomentsPinchFrames()
    @State private var pinchPrefetchTask: Task<Void, Never>?
    @State private var lastPinchEndedAt: Date = .distantPast
    @State private var zoomHapticTrigger = 0
    @State private var visibleTracker = MomentsVisiblePhotoTracker()
    @State private var prefetchController = MomentsGridPrefetchController()
    @State private var anchorScrollTask: Task<Void, Never>?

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
        let sectionsSnapshot: MomentsGridSectionsSnapshot = sectionsCache.value(for: sectionsKey) {
            let built: [MomentsGridSection] = MomentsGridProjection.sections(
                from: inputs,
                filter: filter,
                searchQuery: searchText,
                calendar: calendar
            )
            let count: Int = built.reduce(0) { (sum: Int, section: MomentsGridSection) -> Int in
                sum + section.totalCount
            }
            return MomentsGridSectionsSnapshot(sections: built, displayedCount: count)
        }
        let sections: [MomentsGridSection] = sectionsSnapshot.sections
        let displayedCount: Int = sectionsSnapshot.displayedCount
        let hasActiveQuery: Bool = filter.isActive || hasSearch
        let hasPeople: Bool = !(people?.people.isEmpty ?? true)

        Group {
            if shelfState == .noSharedChapters {
                NoSharedChaptersView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Paper.canvas.ignoresSafeArea())
            } else {
                momentsBody(
                    state: shelfState,
                    sections: sections,
                    totalLibraryPhotos: totalLibraryPhotos,
                    displayedCount: displayedCount,
                    hasActiveQuery: hasActiveQuery
                )
                // Always shown: a drawer that hides would collapse on the way back
                // from a photo and make the page jump.
                .searchable(
                    text: $searchText,
                    placement: .navigationBarDrawer(displayMode: .always),
                    prompt: Text("Search")
                )
            }
        }
        .foregroundStyle(Paper.ink)
        .tint(Paper.accent)
        .sensoryFeedback(.impact(weight: .light), trigger: zoomHapticTrigger)
        .navigationTitle(String(localized: "page.moments", defaultValue: "Moments"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Color.clear
                    .frame(width: 1, height: 1)
                    .accessibilityHidden(true)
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
        .onChange(of: zoomTier) {
            prefetchController.schedule(
                sections: sections,
                sectionsVersion: sectionsCache.computeCount,
                visibleTracker: visibleTracker,
                tier: zoomTier,
                scale: displayScale,
                thumbnails: thumbnails
            )
        }
        .onDisappear {
            anchorScrollTask?.cancel()
            anchorScrollTask = nil
            pinchPrefetchTask?.cancel()
            pinchPrefetchTask = nil
            prefetchController.cancel()
        }
    }

    @ViewBuilder
    private func momentsBody(
        state: ChaptersShelfState,
        sections: [MomentsGridSection],
        totalLibraryPhotos: Int,
        displayedCount: Int,
        hasActiveQuery: Bool
    ) -> some View {
        ScrollViewReader { (scrollProxy: ScrollViewProxy) in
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
                    } else if sections.isEmpty {
                        filteredEmptyState(hasActiveQuery: hasActiveQuery)
                            .frame(maxWidth: .infinity, minHeight: 240)
                            .padding(.horizontal, PhoneMetrics.screenInset)
                    } else {
                        LazyVStack(alignment: .leading, spacing: CGFloat(zoomTier.sectionSpacing)) {
                            ForEach(sections) { (section: MomentsGridSection) in
                                MomentsGridSectionView(
                                    section: section,
                                    tier: zoomTier,
                                    onPhotoTap: { (photo: MomentsPhotoEntry, preview: ThumbnailImage?) in
                                        handlePhotoTap(
                                            photo,
                                            preview: preview,
                                            scrollProxy: scrollProxy
                                        )
                                    },
                                    onPhotoVisibilityChange: { (photoID: String, isVisible: Bool) in
                                        if isVisible {
                                            visibleTracker.markVisible(photoID)
                                        } else {
                                            visibleTracker.markHidden(photoID)
                                        }
                                        prefetchController.schedule(
                                            sections: sections,
                                            sectionsVersion: sectionsCache.computeCount,
                                            visibleTracker: visibleTracker,
                                            tier: zoomTier,
                                            scale: displayScale,
                                            thumbnails: thumbnails
                                        )
                                    }
                                )
                            }
                        }
                        .environment(pinchFrames)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("moments.grid")
                        .accessibilityValue(Text(verbatim: "\(zoomTier.columnCount)"))
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
            .scrollDismissesKeyboard(.interactively)
            .phoneTabBarScrollTracking(for: .moments)
            .background(Paper.canvas.ignoresSafeArea())
            .momentsPinchZoom(
                frames: pinchFrames,
                currentTier: { zoomTier },
                isEnabled: { !sections.isEmpty && !isShowingFilter },
                reduceMotion: reduceMotion,
                onEvent: { (event: MomentsPinchEvent) in
                    handlePinchEvent(event, sections: sections, scrollProxy: scrollProxy)
                }
            )
        }
    }

    private func handlePhotoTap(
        _ photo: MomentsPhotoEntry,
        preview: ThumbnailImage?,
        scrollProxy: ScrollViewProxy
    ) {
        guard !isPinching,
              Date().timeIntervalSince(lastPinchEndedAt) >= MomentsGridPinchPolicy.postPinchTapSuppressionInterval else {
            return
        }
        switch zoomTier.tapAction(for: photo.id) {
        case .stepDownToFiveColumns(let anchorPhotoID):
            applyTierChange(.fiveColumns, anchorPhotoID: anchorPhotoID, scrollProxy: scrollProxy)
        case .openPhoto(let photoID):
            if let preview {
                thumbnails.registerHotTexture(for: photoID, image: preview)
            }
            if let router {
                MomentsGridProjection.openPhoto(photoID, on: router)
            }
        }
    }

    private func handlePinchEvent(
        _ event: MomentsPinchEvent,
        sections: [MomentsGridSection],
        scrollProxy: ScrollViewProxy
    ) {
        switch event {
        case .began:
            isPinching = true
            anchorScrollTask?.cancel()
            anchorScrollTask = nil
            pinchPrefetchTask?.cancel()
            pinchPrefetchTask = nil

        case .warm(let anchorPhotoID):
            warmForPinch(sections: sections, around: anchorPhotoID)

        case .layout(let tier, let anchorPhotoID, let anchorY):
            // The pinch holds the grid in place while it is laid out again,
            // so nothing here animates.
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                zoomTier = tier
                scrollProxy.scrollTo(anchorPhotoID, anchor: UnitPoint(x: 0.5, y: anchorY))
            }

        case .settled(let tier, let startTier, let anchorPhotoID, let anchorY):
            isPinching = false
            lastPinchEndedAt = Date()
            // The grid rests in the tier it was last laid out in; when the
            // photo under the fingers never reported its place there, it is
            // brought under them here.
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                if zoomTier != tier {
                    zoomTier = tier
                }
                if let anchorPhotoID {
                    scrollProxy.scrollTo(anchorPhotoID, anchor: UnitPoint(x: 0.5, y: anchorY))
                }
            }
            if tier != .nineColumns {
                // Only the nine-column grid shows the photos warmed for it.
                pinchPrefetchTask?.cancel()
                pinchPrefetchTask = nil
            }
            if tier != startTier {
                zoomHapticTrigger += 1
                MomentsGridZoomPersistence.save(tier)
            }
        }
    }

    /// Warms the photos a closing pinch may bring on screen, at the
    /// nine-column size and nearest the photo under the fingers first, so
    /// they arrive with their pictures as the grid shrinks.
    private func warmForPinch(sections: [MomentsGridSection], around anchorPhotoID: String?) {
        let candidates: [String] = MomentsGridPrefetchPolicy.pinchCandidatePhotoIDs(
            sectionPhotoIDs: sections.map { (section: MomentsGridSection) -> [String] in section.photos.map(\.id) },
            visiblePhotoIDs: visibleTracker.visibleIDs,
            startColumns: zoomTier.columnCount,
            centerPhotoID: anchorPhotoID
        )
        guard !candidates.isEmpty else { return }
        let side = CGFloat(MomentsGridZoomTier.nineColumns.thumbnailTargetSidePoints)
        let pixelSize: (width: Int, height: Int) = PhoneThumbnails.pixelSize(
            for: CGSize(width: side, height: side),
            scale: displayScale
        )
        pinchPrefetchTask?.cancel()
        pinchPrefetchTask = Task { @MainActor [thumbnails] in
            await thumbnails.prefetch(
                photoIDs: candidates,
                pixelSize: pixelSize,
                maxConcurrency: MomentsGridPrefetchPolicy.defaultConcurrency
            )
        }
    }

    private func applyTierChange(
        _ nextTier: MomentsGridZoomTier,
        anchorPhotoID: String?,
        scrollProxy: ScrollViewProxy
    ) {
        guard nextTier != zoomTier else { return }
        zoomHapticTrigger += 1
        MomentsGridZoomPersistence.save(nextTier)
        withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
            zoomTier = nextTier
            if let anchorPhotoID {
                scrollProxy.scrollTo(anchorPhotoID, anchor: .center)
            }
        }
        guard let anchorPhotoID else { return }
        schedulePostLayoutAnchorScroll(anchorPhotoID, scrollProxy: scrollProxy)
    }

    private func schedulePostLayoutAnchorScroll(_ photoID: String, scrollProxy: ScrollViewProxy) {
        anchorScrollTask?.cancel()
        anchorScrollTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled else { return }
            scrollProxy.scrollTo(photoID, anchor: .center)
        }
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

/// Non-observable bounded prefetch coordinator for `MomentsPage`. Coalesces
/// per-tile visibility callbacks within a runloop turn, computes only the
/// +/-2-row offscreen window via `MomentsGridPrefetchPolicy`, cancels stale
/// offscreen work when the viewport moves or disappears, and never triggers
/// SwiftUI body recomputations or PhotoKit preheating.
@MainActor
final class MomentsGridPrefetchController {
    private var coalesceTask: Task<Void, Never>?
    private var prefetchTask: Task<Void, Never>?
    private var cachedSectionsVersion = -1
    private var cachedSectionPhotoIDs: [[String]] = []
    private var activeCandidates: [String] = []
    private var activePixelSize: (width: Int, height: Int) = (0, 0)
    private(set) var scheduledRunCount = 0
    private(set) var cancelledRunCount = 0

    func schedule(
        sections: [MomentsGridSection],
        sectionsVersion: Int,
        visibleTracker: MomentsVisiblePhotoTracker,
        tier: MomentsGridZoomTier,
        scale: CGFloat,
        thumbnails: PhoneThumbnails
    ) {
        let side = CGFloat(tier.thumbnailTargetSidePoints)
        let pixelSize: (width: Int, height: Int) = PhoneThumbnails.pixelSize(
            for: CGSize(width: side, height: side),
            scale: scale
        )
        guard pixelSize.width > 0, pixelSize.height > 0, !sections.isEmpty else {
            cancel()
            return
        }
        if cachedSectionsVersion != sectionsVersion {
            cachedSectionsVersion = sectionsVersion
            cachedSectionPhotoIDs = sections.map { (section: MomentsGridSection) -> [String] in
                section.photos.map(\.id)
            }
        }
        let columnCount: Int = tier.columnCount

        coalesceTask?.cancel()
        coalesceTask = Task { @MainActor [weak self, weak visibleTracker, weak thumbnails] in
            await Task.yield()
            guard !Task.isCancelled, let self, let visibleTracker, let thumbnails else { return }
            let visibleIDs: Set<String> = visibleTracker.visibleIDs
            guard !visibleIDs.isEmpty else {
                self.cancelPrefetchOnly()
                return
            }
            let candidates: [String] = MomentsGridPrefetchPolicy.candidatePhotoIDs(
                sectionPhotoIDs: self.cachedSectionPhotoIDs,
                visiblePhotoIDs: visibleIDs,
                columnCount: columnCount
            )
            guard !candidates.isEmpty else {
                self.cancelPrefetchOnly()
                return
            }
            if candidates == self.activeCandidates
                && pixelSize.width == self.activePixelSize.width
                && pixelSize.height == self.activePixelSize.height {
                return
            }
            if self.prefetchTask != nil {
                self.prefetchTask?.cancel()
                self.cancelledRunCount += 1
            }
            self.activeCandidates = candidates
            self.activePixelSize = pixelSize
            self.scheduledRunCount += 1
            self.prefetchTask = Task { @MainActor [weak self, weak thumbnails] in
                guard let thumbnails else { return }
                await thumbnails.prefetch(
                    photoIDs: candidates,
                    pixelSize: pixelSize,
                    maxConcurrency: MomentsGridPrefetchPolicy.defaultConcurrency
                )
                guard !Task.isCancelled else { return }
                self?.prefetchTask = nil
            }
        }
    }

    func cancel() {
        coalesceTask?.cancel()
        coalesceTask = nil
        cancelPrefetchOnly()
    }

    private func cancelPrefetchOnly() {
        if prefetchTask != nil {
            prefetchTask?.cancel()
            prefetchTask = nil
            cancelledRunCount += 1
        }
        activeCandidates = []
        activePixelSize = (0, 0)
    }
}
