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
    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var searchText = ""
    @State private var filter: ChapterFilter = .none
    @State private var isShowingFilter = false
    @State private var inputsCache = MomentsInputsCache()
    @State private var sectionsCache = MomentsGridSectionsCache<MomentsGridSectionsSnapshot>()
    @State private var zoomTier: MomentsGridZoomTier
    @State private var zoomHapticTrigger = 0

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
            let orderedIDs: [String] = built.flatMap(\.photos).map(\.id)
            MomentsGridProjection.recordDisplayedPhotoIDs(orderedIDs, shelfRevision: shelf.revision)
            return MomentsGridSectionsSnapshot(sections: built, displayedCount: orderedIDs.count)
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
                    sectionsVersion: sectionsCache.computeCount,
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
    }

    @ViewBuilder
    private func momentsBody(
        state: ChaptersShelfState,
        sections: [MomentsGridSection],
        sectionsVersion: Int,
        totalLibraryPhotos: Int,
        displayedCount: Int,
        hasActiveQuery: Bool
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
