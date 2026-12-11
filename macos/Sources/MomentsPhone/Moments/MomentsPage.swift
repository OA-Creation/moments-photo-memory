import MomentsCore
import SwiftUI

/// The Moments tab: every photo in the library grouped newest-first by chapter
/// (and daily life when present) in a responsive 3-column grid on warm Paper
/// canvas, with full-text search and the shared Liquid Glass filter sheet.
/// Reads only from the environment (`ChapterShelf`, `PhoneStatus`,
/// `PhoneActions`, `PhoneThumbnails`); never touches SwiftData or iCloud.
struct MomentsPage: View {
    @Environment(ChapterShelf.self) private var shelf
    @Environment(PhoneStatus.self) private var status
    @Environment(PhoneActions.self) private var actions
    @Environment(PhonePeople.self) private var people: PhonePeople?
    @Environment(\.calendar) private var calendar
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var searchText = ""
    @State private var filter: ChapterFilter = .none
    @State private var isShowingFilter = false
    @State private var inputsCache = MomentsInputsCache()
    @FocusState private var isSearchFocused: Bool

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
                    LazyVStack(alignment: .leading, spacing: 24) {
                        ForEach(sections) { (section: MomentsGridSection) in
                            MomentsGridSectionView(section: section)
                        }
                    }
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Paper.canvas.ignoresSafeArea())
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
