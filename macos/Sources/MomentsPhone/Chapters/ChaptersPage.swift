import MomentsCore
import SwiftUI

/// The Chapters tab: every shared chapter, newest first, with the system
/// search field (`.searchable`, maple 2026-12-12), light chapter management
/// (rename & reset cover, in the long-press menu with the chapter lifted
/// above it), and a glass filter sheet (approved mock-ups A3, A6, N2 and
/// N7). Its data comes from the shared `ChapterShelf` and `PhoneActions`;
/// iCloud state comes from `PhoneStatus`.
struct ChaptersPage: View {
    @Environment(ChapterShelf.self) private var shelf
    @Environment(PhoneStatus.self) private var status
    @Environment(PhoneActions.self) private var actions
    @Environment(PhonePeople.self) private var people: PhonePeople?
    @Environment(PhoneRouter.self) private var router: PhoneRouter?
    @Environment(\.translationCoordinator) private var translationCoordinator
    @Environment(\.calendar) private var calendar
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""

    @State private var mode: PhoneChaptersMode = .shelf
    @State private var selectedRecapYear: Int?
    @State private var availableRecapYears: Set<Int> = []
    @State private var dismissedRecapHintYears: Set<Int> = PhoneYearRecapHintStore.dismissedYears()
    @State private var filter: ChapterFilter = .none
    @State private var isShowingFilter = false
    @State private var isShowingFootprintsMap = false
    @State private var footprintsWorld: PhoneFootprintsWorld = .empty
    @State private var searchText = ""
    @State private var searchController = ChaptersSearchController()
    @State private var renamingTarget: ChapterRenameTarget?
    @State private var chapterToUnshare: ChapterCard?
    @State private var aliasTarget: PhoneChapterAliasTarget?
    @State private var chapterToShare: ChapterCard?
    @Environment(\.peopleSharing) private var peopleSharing

    private var trimmedSearchText: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        let state: ChaptersShelfState = status.shelf(hasChapters: shelf.mayHoldChapters)
        let filterResult: ChapterFilterResult? = filter.isActive
            ? filter.evaluate(entries: makeFilterEntries(includeFavorites: filter.favoritesOnly), calendar: calendar)
            : nil
        let displayedCards: [ChapterCard] = visibleCards(
            using: filterResult,
            matchingSearchIDs: searchController.matchingChapterIDs
        )

        Group {
            if state == .noSharedChapters {
                NoSharedChaptersView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Paper.canvas.ignoresSafeArea())
            } else if mode == .recap {
                PhoneYearRecapView(selectedYear: $selectedRecapYear, modeBinding: $mode)
            } else {
                chaptersBody(state: state, displayedCards: displayedCards, filterResult: filterResult)
                    // Always shown: a drawer that hides would collapse on the way back
                    // from a photo and make the page jump.
                    .searchable(
                        text: $searchText,
                        placement: .navigationBarDrawer(displayMode: .always),
                        prompt: Text("Search")
                    )
            }
        }
        .navigationTitle("Chapters")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            if state != .noSharedChapters && mode == .shelf && (!shelf.cards.isEmpty || filter.isActive) {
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
        .chapterRenameAlert(target: $renamingTarget) { (target: ChapterRenameTarget, updatedName: String) in
            _ = shelf.renameChapter(id: target.id, to: updatedName)
        }
        .chapterUnshareConfirmationDialog(chapter: $chapterToUnshare) { card in
            status.setTrip(card.id, shared: false)
        }
        .sheet(item: $chapterToShare) { (card: ChapterCard) in
            if let peopleSharing { ShareWithSheet(card: card, sharing: peopleSharing) }
        }
        .sheet(item: $aliasTarget) { (target: PhoneChapterAliasTarget) in
            PhoneChapterAliasSheet(
                target: target,
                ownerDisplayName: PhoneChapterAliasOwnerName.resolve(partnerName: partnerName, people: people?.people)
            ) { (updatedAlias: String?) in
                _ = shelf.setPrivateChapterName(updatedAlias, forChapter: target.id)
            }
        }
        .task(id: footprintsTaskKey) {
            let input = PhoneFootprintsBuilder.collectInput(shelf: shelf, status: status, people: people)
            let built = await PhoneFootprintsBuilder.buildAsync(input: input)
            guard !Task.isCancelled else { return }
            footprintsWorld = built
        }
        .task(id: shelf.revision) {
            availableRecapYears = Set(PhoneYearRecapHintStore.availableYears(in: shelf, calendar: calendar))
        }
        .onChange(of: searchText) { (_: String, updated: String) in
            searchController.updateQuery(updated)
        }
        .onAppear {
            TranslationSearchFeeder.shared.start()
            searchController.resyncOnAppear(searchText)
        }
        .onDisappear {
            searchController.cancelAll()
        }
        .task(id: searchTaskKey) {
            let query = searchController.debouncedQuery
            guard !query.isEmpty else { return }
            let translatedTerms = await PhoneChapterSearchTranslationCache.shared.loadOnceIfNeeded(
                coordinator: translationCoordinator
            )
            guard !Task.isCancelled else { return }
            let commentsByMemory: [String: [String]] = actions.commentTextsByMemoryID()
            let peopleByID: [String: PhonePeople.Entry] = Dictionary(
                (people?.people ?? []).map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            let docs: [ChapterSearchDocument] = shelf.cards.map { card in
                makeSearchDocument(
                    for: card,
                    commentsByMemory: commentsByMemory,
                    peopleByID: peopleByID,
                    translatedTermsBySourceHash: translatedTerms
                )
            }
            await searchController.evaluate(documents: docs, query: query, calendar: calendar)
        }
        .fullScreenCover(isPresented: $isShowingFootprintsMap) {
            PhoneFootprintsMapView(
                world: footprintsWorld,
                isOffline: !status.facts.isOnline,
                selfAvatar: people?.selfAvatarImage(),
                partnerAvatar: people?.partnerAvatarImage(),
                onOpenChapter: { (chapterID: String) in
                    isShowingFootprintsMap = false
                    router?.chaptersPath.append(.chapter(chapterID))
                },
                onClose: { isShowingFootprintsMap = false }
            )
        }
    }

    private var activeRecapHint: YearRecapShelfHint? {
        PhoneYearRecapHintStore.activeHint(
            availableYears: availableRecapYears,
            surface: .chaptersShelf,
            calendar: calendar,
            dismissedYears: dismissedRecapHintYears
        )
    }

    private var footprintsTaskKey: Int {
        PhoneFootprintsBuilder.taskKey(
            shelfRevision: shelf.revision,
            cardCount: shelf.cards.count,
            sharedChapterIDs: shelf.sharedChapterIDs,
            peopleRevision: people?.revision ?? 0,
            sharing: status.facts.sharing
        )
    }

    @ViewBuilder
    private func chaptersBody(
        state: ChaptersShelfState,
        displayedCards: [ChapterCard],
        filterResult: ChapterFilterResult?
    ) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if state == .joining {
                    JoiningBanner()
                }

                StatusNoticeStack(horizontalInset: PhoneMetrics.screenInset)

                if !shelf.cards.isEmpty || filter.isActive {
                    PhoneChaptersModeRow(selection: $mode)
                }

                if trimmedSearchText.isEmpty, !filter.isActive,
                   let hint = activeRecapHint {
                    PhoneYearRecapHintBar(
                        hint: hint,
                        onOpen: { year in
                            selectedRecapYear = year
                            withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                                mode = .recap
                            }
                        },
                        onDismiss: { year in
                            withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                                dismissedRecapHintYears = PhoneYearRecapHintStore.dismiss(year: year)
                            }
                        }
                    )
                    .padding(.horizontal, PhoneMetrics.screenInset)
                }

                if trimmedSearchText.isEmpty, !filter.isActive, footprintsWorld.compactBarState.isVisible {
                    PhoneFootprintsBar(state: footprintsWorld.compactBarState) {
                        isShowingFootprintsMap = true
                    }
                    .padding(.horizontal, PhoneMetrics.screenInset)
                }

                Group {
                    if !shelf.isBuilt && shelf.cards.isEmpty {
                        WaitingIndicator()
                            .frame(maxWidth: .infinity, minHeight: 160)
                    } else if displayedCards.isEmpty {
                        if state == .joining && trimmedSearchText.isEmpty && !filter.isActive {
                            VStack(spacing: 16) {
                                JoiningPlaceholderCard()
                                JoiningPlaceholderCard()
                            }
                            .accessibilityIdentifier("chapters.joiningPlaceholders")
                        } else {
                            emptyStateView
                                .frame(maxWidth: .infinity, minHeight: 240)
                        }
                    } else {
                        LazyVStack(spacing: 16) {
                            ForEach(displayedCards) { (card: ChapterCard) in
                                NavigationLink(value: PhoneRoute.chapter(
                                    card.id,
                                    searchQuery: trimmedSearchText.isEmpty ? nil : trimmedSearchText
                                )) {
                                    ChapterCardRow(
                                        card: card,
                                        matchingPhotoCount: filterResult?.matchingPhotoCountByChapterID[card.id]
                                    )
                                }
                                .buttonStyle(ChapterCardButtonStyle())
                                .chapterCardContextMenu(card: card) {
                                    let menuPolicy = PhoneChapterMenuPolicy.availability(
                                        canSetPrivateAlias: shelf.canSetPrivateChapterName(for: card.id),
                                        isReceivedByPartner: shelf.isReceivedByPartner(card.id)
                                    )
                                    if menuPolicy.showsRenameForMe {
                                        Button {
                                            aliasTarget = PhoneChapterAliasTarget(
                                                id: card.id, currentDisplayName: card.name, realName: card.realName, hasAlias: card.isAliased
                                            )
                                        } label: {
                                            Label { Text("Rename for me…", tableName: "MainWindow") } icon: { Image(systemName: "pencil") }
                                        }
                                        .accessibilityIdentifier("chapters.card.menu.renameForMe")
                                    }
                                    if menuPolicy.showsRename {
                                        Button {
                                            renamingTarget = ChapterRenameTarget(id: card.id, currentName: card.name)
                                        } label: {
                                            Label("Rename", systemImage: "pencil")
                                        }
                                    }
                                    if menuPolicy.showsCoverControls && shelf.hasManualCover(for: card.id) {
                                        Button {
                                            shelf.setChapterCover(nil, forChapter: card.id)
                                        } label: {
                                            Label("Use automatic cover", systemImage: "sparkles")
                                        }
                                    }
                                    // A chapter received from the partner never offers sharing (PS-6 menu policy).
                                    if PeopleSharingText.showsPeople(peopleSharing) {
                                        if PeopleSharingText.canChoosePeople(peopleSharing) && menuPolicy.showsRename && PhoneShareChapterOwnership.isOwnChapter(card, shelf: shelf, actions: actions) {
                                            Divider()
                                            Button { chapterToShare = card } label: {
                                                Label(String(localized: "Share this chapter", table: "Settings"), systemImage: "person.badge.plus")
                                            }
                                            .accessibilityIdentifier("chapters.card.menu.sharePeople")
                                        }
                                    } else if menuPolicy.showsRename && (status.isShareOwner || status.canStartSharing) && PhoneShareChapterOwnership.isOwnChapter(card, shelf: shelf, actions: actions) {
                                        Divider()
                                        if status.isShareOwner && status.sharedTripIDs.contains(card.id) {
                                            Button(role: .destructive) {
                                                chapterToUnshare = card
                                            } label: {
                                                Label(String(localized: "Stop sharing this chapter…", table: "Settings"), systemImage: "person.badge.minus")
                                            }
                                        } else {
                                            Button {
                                                if status.isShareOwner {
                                                    status.setTrip(card.id, shared: true)
                                                } else {
                                                    router?.showSharingSettings(preselectedTripID: card.id)
                                                }
                                            } label: {
                                                Label(String(localized: "Share this chapter", table: "Settings"), systemImage: "person.badge.plus")
                                            }
                                        }
                                    }
                                }
                                .accessibilityIdentifier("chapters.card")
                            }
                            if state == .joining && trimmedSearchText.isEmpty && !filter.isActive {
                                JoiningPlaceholderCard()
                                    .accessibilityIdentifier("chapters.joiningPlaceholders")
                            }
                        }
                    }
                }
                .padding(.horizontal, PhoneMetrics.screenInset)
            }
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .scrollDismissesKeyboard(.interactively)
        .phoneTabBarScrollTracking(for: .chapters)
        .background(Paper.canvas.ignoresSafeArea())
        .foregroundStyle(Paper.ink)
        .tint(Paper.accent)
    }

    @ViewBuilder
    private var emptyStateView: some View {
        if !trimmedSearchText.isEmpty {
            PaperEmptyState(
                symbol: "magnifyingglass",
                title: String(localized: "No matching chapters")
            ) {
                PhoneActionButton("Clear", kind: .plain, size: .small) {
                    withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                        searchText = ""
                        if filter.isActive { filter.clear() }
                    }
                }
                .accessibilityIdentifier("chapters.search.clear")
            }
            .accessibilityIdentifier("chapters.emptySearch")
        } else if filter.isActive {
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

    private var searchTaskKey: String {
        Self.makeSearchTaskKey(
            searchController: searchController,
            shelfRevision: shelf.revision,
            commentsRevision: actions.commentsRevision,
            peopleRevision: people?.revision ?? 0,
            translationCache: PhoneChapterSearchTranslationCache.shared,
            translationFeeder: TranslationSearchFeeder.shared
        )
    }

    static func makeSearchTaskKey(
        searchController: ChaptersSearchController,
        shelfRevision: @autoclosure () -> Int,
        commentsRevision: @autoclosure () -> Int,
        peopleRevision: @autoclosure () -> Int,
        translationCache: PhoneChapterSearchTranslationCache,
        translationFeeder: TranslationSearchFeeder
    ) -> String {
        let query = searchController.debouncedQuery
        guard !query.isEmpty else { return "" }
        return "\(query)|\(searchController.resyncRevision)|\(shelfRevision())|\(commentsRevision())|\(peopleRevision())|\(translationCache.revision)|\(translationFeeder.revision)"
    }

    private func visibleCards(using result: ChapterFilterResult?, matchingSearchIDs: Set<String>?) -> [ChapterCard] {
        let afterFilter: [ChapterCard]
        if let result {
            let allowed: Set<String> = Set(result.matchingChapterIDs)
            afterFilter = shelf.cards.filter { (card: ChapterCard) -> Bool in allowed.contains(card.id) }
        } else {
            afterFilter = shelf.cards
        }
        guard let matchingSearchIDs else { return afterFilter }
        return afterFilter.filter { matchingSearchIDs.contains($0.id) }
    }

    private func makeSearchDocument(
        for card: ChapterCard,
        commentsByMemory: [String: [String]],
        peopleByID: [String: PhonePeople.Entry],
        translatedTermsBySourceHash: [String: [String]] = [:]
    ) -> ChapterSearchDocument {
        let chapter: TimelineTrip? = shelf.chapter(id: card.id)
        let dayKeys: Set<String> = Set(chapter?.days.compactMap(\.memoryKey) ?? [])
        let collectionMems: [ChapterReadCollectionMemory] = chapter.map {
            actions.collectionMemories(forChapter: $0.id, dayKeys: dayKeys)
        } ?? []
        return Self.makeSearchDocument(
            for: card,
            chapter: chapter,
            offlinePlaces: shelf.offlinePlaceNames(forChapter: card.id),
            commentsByMemory: commentsByMemory,
            collectionMemories: collectionMems,
            personIDsForPhoto: { photoID in people?.personIDs(forPhoto: photoID) },
            peopleByID: peopleByID,
            translatedTermsBySourceHash: translatedTermsBySourceHash
        )
    }

    static func makeSearchDocument(
        for card: ChapterCard,
        chapter: TimelineTrip?,
        offlinePlaces: [String] = [],
        commentsByMemory: [String: [String]] = [:],
        collectionMemories: [ChapterReadCollectionMemory] = [],
        personIDsForPhoto: (String) -> Set<String>? = { _ in nil },
        peopleByID: [String: PhonePeople.Entry] = [:],
        translatedTermsBySourceHash: [String: [String]] = [:]
    ) -> ChapterSearchDocument {
        var places: [String] = card.cityNames + offlinePlaces
        var peopleNames: [String] = []
        var relationWords: [String] = []
        var memories: [String] = []
        var dayKeys: [String] = []
        var seenPersonIDs = Set<String>()

        if let chapter {
            var dayKeySet = Set<String>()
            for day in chapter.days {
                if let key = day.memoryKey, dayKeySet.insert(key).inserted {
                    dayKeys.append(key)
                }
                for place in day.places {
                    if let city = place.cityName, !city.isEmpty { places.append(city) }
                    if let name = place.name, !name.isEmpty { places.append(name) }
                    for item in place.items {
                        if let hint = item.placeHint, !hint.isEmpty { places.append(hint) }
                        for memory in item.searchableMemories {
                            memories.append(memory.text)
                            if !memory.memoryID.isEmpty, let comments = commentsByMemory[memory.memoryID] {
                                memories.append(contentsOf: comments)
                            }
                        }
                        if let photoPeople = personIDsForPhoto(item.id) {
                            for personID in photoPeople where seenPersonIDs.insert(personID).inserted {
                                if let entry = peopleByID[personID] {
                                    peopleNames.append(entry.name)
                                    if let relation = entry.relation {
                                        peopleNames.append(contentsOf: relation.searchWords)
                                        relationWords.append(contentsOf: relation.wordBoundarySearchWords)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            for mem in collectionMemories {
                memories.append(mem.text)
            }
        }

        return ChapterSearchDocument(
            chapterID: card.id,
            title: card.name,
            alternateTitles: card.isAliased ? [card.realName] : [],
            placeNames: places,
            peopleNames: peopleNames,
            relationExactWords: relationWords,
            memoryTexts: memories,
            dayKeys: dayKeys,
            startDate: card.startDate,
            endDate: card.endDate,
            translatedTermsBySourceHash: translatedTermsBySourceHash
        )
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

/// Identifies a chapter being renamed in the native rename alert.
struct ChapterRenameTarget: Identifiable, Equatable {
    let id: String
    let currentName: String
}

/// Pure decision helper for chapter renaming (Product #46).
enum ChapterRenamePolicy {
    static func normalizedName(_ draft: String) -> String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func canSave(draft: String, original: String) -> Bool {
        let trimmed: String = normalizedName(draft)
        return !trimmed.isEmpty && trimmed != normalizedName(original)
    }
}

extension View {
    /// Presents a native `.alert` with a text field to rename a chapter
    /// (Product #46, matching Apple Photos album renaming).
    func chapterRenameAlert(
        target: Binding<ChapterRenameTarget?>,
        onSave: @escaping (ChapterRenameTarget, String) -> Void
    ) -> some View {
        modifier(ChapterRenameAlertModifier(target: target, onSave: onSave))
    }
}

private struct ChapterRenameAlertModifier: ViewModifier {
    @Binding var target: ChapterRenameTarget?
    let onSave: (ChapterRenameTarget, String) -> Void

    @State private var draft = ""

    private var isPresented: Binding<Bool> {
        Binding(
            get: { target != nil },
            set: { (presented: Bool) in
                if !presented { target = nil }
            }
        )
    }

    func body(content: Content) -> some View {
        let currentTarget: ChapterRenameTarget? = target
        let canSave: Bool = currentTarget.map {
            ChapterRenamePolicy.canSave(draft: draft, original: $0.currentName)
        } ?? false
        content
            .onChange(of: target) { (_: ChapterRenameTarget?, updated: ChapterRenameTarget?) in
                if let updated {
                    draft = updated.currentName
                }
            }
            .alert("Rename", isPresented: isPresented) {
                TextField("Chapter name", text: $draft)
                    .accessibilityIdentifier("chapter.rename.field")
                Button("Cancel", role: .cancel) {
                    target = nil
                }
                .accessibilityIdentifier("chapter.rename.close")
                Button("Save") {
                    if let currentTarget, ChapterRenamePolicy.canSave(draft: draft, original: currentTarget.currentName) {
                        onSave(currentTarget, ChapterRenamePolicy.normalizedName(draft))
                    }
                    target = nil
                }
                .disabled(!canSave)
                .accessibilityIdentifier("chapter.rename.save")
            }
    }
}
