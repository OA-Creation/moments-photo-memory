import MomentsCore
import SwiftUI

/// The Chapters tab: every shared chapter, newest first, with a glass filter
/// sheet (approved mock-ups A3, A6, N2 and N7). Its data comes from the shared
/// `ChapterShelf` and `PhoneActions`; iCloud state comes from `PhoneStatus`.
struct ChaptersPage: View {
    @Environment(ChapterShelf.self) private var shelf
    @Environment(PhoneStatus.self) private var status
    @Environment(PhoneActions.self) private var actions
    @Environment(PhonePeople.self) private var people: PhonePeople?
    @Environment(\.calendar) private var calendar
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var filter: ChapterFilter = .none
    @State private var isShowingFilter = false

    var body: some View {
        let state: ChaptersShelfState = status.shelf(hasChapters: shelf.mayHoldChapters)
        let filterResult: ChapterFilterResult? = filter.isActive
            ? filter.evaluate(entries: makeFilterEntries(includeFavorites: filter.favoritesOnly), calendar: calendar)
            : nil
        let displayedCards: [ChapterCard] = visibleCards(using: filterResult)

        Group {
            if state == .noSharedChapters {
                NoSharedChaptersView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Paper.canvas.ignoresSafeArea())
            } else {
                chaptersBody(state: state, displayedCards: displayedCards, filterResult: filterResult)
            }
        }
        .navigationTitle("Chapters")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Color.clear
                    .frame(width: 1, height: 1)
                    .accessibilityHidden(true)
            }
            if state != .noSharedChapters && (!shelf.cards.isEmpty || filter.isActive) {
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
                    .accessibilityIdentifier("chapters.filter.open")
                }
            }
        }
        .sheet(isPresented: $isShowingFilter) {
            let availablePeople: [PhonePeople.Entry] = people?.people ?? []
            ChaptersFilterSheet(
                entries: makeFilterEntries(includeFavorites: true),
                people: availablePeople,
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
            .presentationDetents([availablePeople.isEmpty ? .fraction(0.62) : .fraction(0.75), .large])
        }
    }

    @ViewBuilder
    private func chaptersBody(
        state: ChaptersShelfState,
        displayedCards: [ChapterCard],
        filterResult: ChapterFilterResult?
    ) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                pageHeader(count: displayedCards.count)

                if state == .joining {
                    JoiningBanner()
                }

                StatusNoticeStack(horizontalInset: PhoneMetrics.screenInset)

                Group {
                    if !shelf.isBuilt && shelf.cards.isEmpty {
                        WaitingIndicator()
                            .frame(maxWidth: .infinity, minHeight: 160)
                    } else if displayedCards.isEmpty {
                        emptyStateView
                            .frame(maxWidth: .infinity, minHeight: 240)
                    } else {
                        LazyVStack(spacing: 16) {
                            ForEach(displayedCards) { (card: ChapterCard) in
                                NavigationLink(value: PhoneRoute.chapter(card.id)) {
                                    ChapterCardRow(
                                        card: card,
                                        matchingPhotoCount: filterResult?.matchingPhotoCountByChapterID[card.id]
                                    )
                                }
                                .buttonStyle(ChapterCardButtonStyle())
                                .accessibilityIdentifier("chapters.card")
                            }
                        }
                    }
                }
                .padding(.horizontal, PhoneMetrics.screenInset)
            }
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .background(Paper.canvas.ignoresSafeArea())
        .foregroundStyle(Paper.ink)
        .tint(Paper.accent)
    }

    private func pageHeader(count: Int) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("Chapters")
                    .font(PaperType.hero)
                    .foregroundStyle(Paper.ink)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityAddTraits(.isHeader)
                if shelf.isBuilt || count > 0 {
                    Text(String(localized: "\(count) chapters"))
                        .font(.footnote)
                        .monospacedDigit()
                        .foregroundStyle(Paper.muted)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .accessibilityIdentifier("chapters.count")
                }
                Spacer(minLength: 0)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("Chapters")
                    .font(PaperType.hero)
                    .foregroundStyle(Paper.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                if shelf.isBuilt || count > 0 {
                    Text(String(localized: "\(count) chapters"))
                        .font(.footnote)
                        .monospacedDigit()
                        .foregroundStyle(Paper.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("chapters.count")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, PhoneMetrics.textInset)
    }

    @ViewBuilder
    private var emptyStateView: some View {
        if filter.isActive {
            PaperEmptyState(
                symbol: "line.3.horizontal.decrease.circle",
                title: String(localized: "No matching chapters")
            ) {
                PhoneActionButton("Clear filters", kind: .plain, size: .small) {
                    withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                        filter.clear()
                    }
                }
                .accessibilityIdentifier("chapters.filter.clear")
            }
            .accessibilityIdentifier("chapters.emptyFiltered")
        } else {
            PaperEmptyState(
                symbol: "book.closed",
                title: String(localized: "No chapters yet")
            ) {
                EmptyView()
            }
            .accessibilityIdentifier("chapters.empty")
        }
    }

    private var filterButtonTitle: String {
        if filter.isActive {
            return String(localized: "Filter (\(filter.activeCount))")
        }
        return String(localized: "Filter")
    }

    private func visibleCards(using result: ChapterFilterResult?) -> [ChapterCard] {
        guard let result else { return shelf.cards }
        let allowed: Set<String> = Set(result.matchingChapterIDs)
        return shelf.cards.filter { (card: ChapterCard) -> Bool in allowed.contains(card.id) }
    }

    /// Builds plain-value filter entries from the shared shelf and actions
    /// without reading SwiftData or the store.
    private func makeFilterEntries(includeFavorites: Bool) -> [ChapterFilterEntry] {
        shelf.cards.map { (card: ChapterCard) -> ChapterFilterEntry in
            guard let chapter: TimelineTrip = shelf.chapter(id: card.id) else {
                return ChapterFilterEntry(
                    id: card.id,
                    startDate: card.startDate,
                    endDate: card.endDate,
                    places: card.cityNames,
                    photos: []
                )
            }
            var chapterPlaces: [String] = card.cityNames
            var facts: [ChapterPhotoFilterFact] = []
            for day in chapter.days {
                for place in day.places {
                    var labels: [String] = []
                    if let city = place.cityName, !city.isEmpty {
                        labels.append(city)
                    }
                    if let name = place.name, !name.isEmpty, !labels.contains(name) {
                        labels.append(name)
                    }
                    for label in labels where !chapterPlaces.contains(label) {
                        chapterPlaces.append(label)
                    }
                    for item in place.items {
                        var photoPlaces: [String] = labels
                        if let hint = item.placeHint, !hint.isEmpty, !photoPlaces.contains(hint) {
                            photoPlaces.append(hint)
                        }
                        let hasWritten: Bool = item.memories.contains { (memory: TimelineMemorySnippet) -> Bool in
                            !memory.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        }
                        let isFav: Bool = includeFavorites ? actions.isFavorite(photoID: item.id) : false
                        let itemPeople: Set<String> = people?.personIDs(forPhoto: item.id) ?? []
                        facts.append(ChapterPhotoFilterFact(
                            id: item.id,
                            date: item.date,
                            places: photoPlaces,
                            hasWrittenMemory: hasWritten,
                            isFavorite: isFav,
                            personIDs: itemPeople,
                            isVideo: item.kindRaw == MediaKind.video.rawValue
                        ))
                    }
                }
            }
            return ChapterFilterEntry(
                id: card.id,
                startDate: card.startDate,
                endDate: card.endDate,
                places: chapterPlaces,
                photos: facts
            )
        }
    }
}
