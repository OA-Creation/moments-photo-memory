import MomentsCore
import SwiftUI

/// The Moments tab: every photo in the library grouped newest-first by chapter
/// (and daily life when present) in an Apple-Photos-native 4-tier pinch-to-zoom
/// grid (`1 ↔ 3 ↔ 5 ↔ 9` columns) on warm Paper canvas, with full-text search
/// and the shared Liquid Glass filter sheet.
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var searchText = ""
    @State private var filter: ChapterFilter = .none
    @State private var isShowingFilter = false
    @State private var inputsCache = MomentsInputsCache()
    @State private var zoomTier: MomentsGridZoomTier
    @State private var pinchSession: MomentsPinchSession
    @State private var pinchAnchorPoint: UnitPoint = .center
    @State private var lastPinchEndedAt: Date = .distantPast
    @State private var zoomHapticTrigger = 0
    @State private var visibleTracker = MomentsVisiblePhotoTracker()
    @State private var anchorScrollTask: Task<Void, Never>?
    @FocusState private var isSearchFocused: Bool

    init() {
        let initialTier: MomentsGridZoomTier = MomentsGridZoomPersistence.loadInitialTier()
        _zoomTier = State(initialValue: initialTier)
        _pinchSession = State(initialValue: MomentsPinchSession(tier: initialTier))
    }

    var body: some View {
        let shelfState: ChaptersShelfState = status.shelf(hasChapters: shelf.mayHoldChapters)
        let hasSearch: Bool = !MomentsGridProjection.searchTokens(from: searchText).isEmpty
        let cacheKey: Int = inputsCacheKey(shelfState: shelfState)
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
        let totalLibraryPhotos: Int = inputs.reduce(0) { (sum: Int, input: MomentsSectionInput) -> Int in
            sum + input.photos.count
        }
        let sections: [MomentsGridSection] = MomentsGridProjection.sections(
            from: inputs,
            filter: filter,
            searchQuery: searchText,
            calendar: calendar
        )
        let displayedCount: Int = sections.reduce(0) { (sum: Int, section: MomentsGridSection) -> Int in
            sum + section.totalCount
        }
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
        .onDisappear {
            anchorScrollTask?.cancel()
            anchorScrollTask = nil
        }
    }

    private func inputsCacheKey(shelfState: ChaptersShelfState) -> Int {
        var hasher = Hasher()
        hasher.combine(shelf.revision)
        hasher.combine(shelf.cards.count)
        hasher.combine(actions.commentsRevision)
        hasher.combine(actions.favoritesRevision)
        hasher.combine(people?.revision ?? 0)
        hasher.combine(shelfState == .noSharedChapters)
        return hasher.finalize()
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

                    if totalLibraryPhotos > 0 || !searchText.isEmpty {
                        searchBar
                            .padding(.horizontal, PhoneMetrics.screenInset)
                    }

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
                                    }
                                )
                            }
                        }
                        .scaleEffect(
                            reduceMotion ? 1 : CGFloat(pinchSession.interactiveScale),
                            anchor: pinchAnchorPoint
                        )
                        .animation(
                            Motion.animation(Motion.move, reduceMotion: reduceMotion),
                            value: zoomTier
                        )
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
                isEnabled: { !sections.isEmpty && !isShowingFilter },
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
        guard !pinchSession.isActive,
              Date().timeIntervalSince(lastPinchEndedAt) >= MomentsGridZoomPolicy.postPinchTapSuppressionInterval else {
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
        case .began(let centroid):
            let anchorID: String? = visibleTracker.anchorPhotoID(
                in: sections,
                tier: zoomTier,
                normalizedCentroid: centroid
            )
            pinchAnchorPoint = UnitPoint(x: centroid.x, y: centroid.y)
            pinchSession.begin(tier: zoomTier, anchorPhotoID: anchorID)

        case .changed(let scale, let centroid):
            if !pinchSession.isActive {
                let anchorID: String? = visibleTracker.anchorPhotoID(
                    in: sections,
                    tier: zoomTier,
                    normalizedCentroid: centroid
                )
                pinchAnchorPoint = UnitPoint(x: centroid.x, y: centroid.y)
                pinchSession.begin(tier: zoomTier, anchorPhotoID: anchorID)
            }
            let result: MomentsPinchStepResult = pinchSession.update(scale: Double(scale))
            if !result.steppedTiers.isEmpty {
                applyTierChange(
                    result.tier,
                    anchorPhotoID: pinchSession.anchorPhotoID,
                    scrollProxy: scrollProxy
                )
            }

        case .ended:
            lastPinchEndedAt = Date()
            withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
                pinchSession.end()
            }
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
            pinchSession.syncTier(nextTier)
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

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline)
                .foregroundStyle(Paper.muted)
                .accessibilityHidden(true)

            TextField("Search", text: $searchText)
                .textFieldStyle(.plain)
                .font(.body)
                .foregroundStyle(Paper.ink)
                .submitLabel(.search)
                .focused($isSearchFocused)
                .accessibilityAddTraits(.isSearchField)
                .accessibilityIdentifier("moments.search")

            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.body)
                        .foregroundStyle(Paper.muted)
                        .frame(minWidth: PhoneMetrics.control, minHeight: PhoneMetrics.control)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear")
                .accessibilityIdentifier("moments.search.clear")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, searchText.isEmpty ? 14 : 4)
        .frame(minHeight: PhoneMetrics.control)
        .background(Paper.well, in: Capsule())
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

/// Caches projected `MomentsSectionInput` across search keystrokes so typing
/// filters in-memory entries with zero SwiftData fetches per character.
@MainActor
final class MomentsInputsCache {
    private var lastKey: Int?
    private var cached: [MomentsSectionInput] = []
    private(set) var buildCount = 0

    func inputs(key: Int, build: () -> [MomentsSectionInput]) -> [MomentsSectionInput] {
        if lastKey == key {
            return cached
        }
        let built: [MomentsSectionInput] = build()
        lastKey = key
        cached = built
        buildCount += 1
        return built
    }
}
