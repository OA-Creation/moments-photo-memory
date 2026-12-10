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

    var body: some View {
        let shelfState: ChaptersShelfState = status.shelf(hasChapters: shelf.mayHoldChapters)
        let hasSearch: Bool = !MomentsGridProjection.searchTokens(from: searchText).isEmpty
        let inputs: [MomentsSectionInput] = shelfState == .noSharedChapters
            ? []
            : MomentsGridProjection.inputs(
                from: shelf,
                actions: actions,
                personIDsByPhoto: people?.personIDsByPhoto ?? [:],
                includeComments: hasSearch
            )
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
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .automatic),
            prompt: Text("Search")
        )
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
            .presentationDetents([.fraction(0.62), .large])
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
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                pageHeader(count: displayedCount)

                if state == .joining {
                    JoiningBanner()
                        .padding(.horizontal, PhoneMetrics.screenInset)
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
        .background(Paper.canvas.ignoresSafeArea())
    }

    private func pageHeader(count: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(String(localized: "page.moments", defaultValue: "Moments"))
                .font(PaperType.hero)
                .foregroundStyle(Paper.ink)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("moments.title")
            if shelf.isBuilt || count > 0 {
                Text(String(localized: "count.photos", defaultValue: "\(count) photos"))
                    .font(.footnote)
                    .monospacedDigit()
                    .foregroundStyle(Paper.muted)
                    .accessibilityIdentifier("moments.count")
            }
            Spacer(minLength: 0)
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
