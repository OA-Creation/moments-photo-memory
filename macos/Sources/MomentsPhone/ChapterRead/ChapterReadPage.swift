import AVFoundation
import AVKit
import MomentsCore
import Observation
import SwiftUI
import UIKit

/// Isolated scroll-tracking state for `ChapterReadPage` (Item 106 M2):
/// Observed ONLY by the floating top bar and bottom "Write about <day>…" bar
/// so 120Hz vertical scrolling triggers ZERO `ChapterReadPage.chapterContent`
/// body rebuilds and ZERO SwiftData fetches.
@MainActor
@Observable
final class ChapterScrollTracker {
    private(set) var isHeaderCollapsed = false
    private(set) var dayPositions: [String: Double] = [:]

    func updateHeaderCollapsed(_ collapsed: Bool) {
        if collapsed != isHeaderCollapsed {
            isHeaderCollapsed = collapsed
        }
    }

    func updateDayPosition(dayID: String, minY: Double) {
        if let existing = dayPositions[dayID], abs(existing - minY) < 1.0 {
            return
        }
        dayPositions[dayID] = minY
    }

    func activeDay(
        in visibleDays: [TimelineDay],
        safeTop: Double,
        containerHeight: Double
    ) -> TimelineDay? {
        guard !visibleDays.isEmpty else { return nil }
        let positions: [ChapterReadDayPosition] = visibleDays.compactMap { (day: TimelineDay) -> ChapterReadDayPosition? in
            guard let minY = dayPositions[day.id] else { return nil }
            return ChapterReadDayPosition(dayID: day.id, dayKey: day.memoryKey, date: day.date, minY: minY)
        }
        let threshold: Double = safeTop + max(180, containerHeight * 0.35)
        guard let active = ChapterReadDayPosition.activeDay(in: positions, thresholdY: threshold) else {
            return visibleDays.first
        }
        return visibleDays.first { (day: TimelineDay) -> Bool in day.id == active.dayID } ?? visibleDays.first
    }
}

/// Physical window metrics for `ChapterReadPage` (Item 106 M2c):
/// Read strictly from `UIWindowScene` window bounds and window top safe area
/// (never from child `GeometryProxy.size` or child `safeAreaInsets`), so
/// NavigationBar / TabBar visibility transitions during push or pop can never
/// alter `coverHeight` or yank scroll content vertically.
struct ChapterReadWindowMetrics: Equatable, Sendable {
    let height: Double
    let safeTop: Double

    static let fallback = ChapterReadWindowMetrics(height: 852, safeTop: 59)

    func updating(from candidate: ChapterReadWindowMetrics, tolerance: Double = 0.5) -> ChapterReadWindowMetrics {
        let nextHeight: Double = (candidate.height > 0 && abs(candidate.height - height) > tolerance)
            ? candidate.height
            : height
        let nextSafeTop: Double = (candidate.safeTop >= 0 && abs(candidate.safeTop - safeTop) > tolerance)
            ? candidate.safeTop
            : safeTop
        return ChapterReadWindowMetrics(height: nextHeight, safeTop: nextSafeTop)
    }

    @MainActor
    static func current() -> ChapterReadWindowMetrics {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        let keyWindow: UIWindow? = activeScene?.keyWindow ?? activeScene?.windows.first
        if let window = keyWindow {
            let height = Double(window.bounds.height)
            let safeTop = Double(window.safeAreaInsets.top)
            if height > 0 {
                return ChapterReadWindowMetrics(height: height, safeTop: safeTop)
            }
        }
        if let screenHeight = activeScene?.screen.bounds.height, screenHeight > 0 {
            return ChapterReadWindowMetrics(height: Double(screenHeight), safeTop: Self.fallback.safeTop)
        }
        return .fallback
    }
}

/// One chapter to read: full-bleed cover photo at top with focus-aware framing,
/// optional on-demand Chapter Film playback, whole-chapter and day-by-day
/// `CollectionMemory` reading and editing, large featured photos with both
/// people's words and inline replies, 2-up rows with burst-stack collapse and
/// full-width framing for trailing odd photos, light chapter management
/// (rename + set cover), an in-chapter filter sheet, and a context-aware bottom
/// "Write about <day>…" bar once scrolled past the cover (mock-ups A4, A4b, N3).
///
/// Reads only from the environment (`ChapterShelf`, `PhoneActions`,
/// `PhoneThumbnails`, `PhoneStatus`); never touches SwiftData, iCloud or Photos.
struct ChapterReadPage: View {
    let chapterID: String
    /// Whole-chapter and day-level memories supplied by the shared layer once
    /// wired in `MomentsPhone/App/` (empty until then).
    var collectionMemories: [ChapterReadCollectionMemory] = []
    /// Optional search keyword carried in from `ChaptersPage` (Product #18).
    var initialSearchQuery: String? = nil

    @Environment(ChapterShelf.self) private var shelf
    @Environment(PhoneActions.self) private var actions
    @Environment(PhoneStatus.self) private var status: PhoneStatus?
    @Environment(PhoneRouter.self) private var router: PhoneRouter?
    @Environment(PhonePeople.self) private var people: PhonePeople?
    @Environment(\.translationCoordinator) private var translationCoordinator
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""

    @State private var filter = ChapterReadFilter()
    @State private var activeSearchQuery: String?
    @State private var rawSearchMatch: ChapterSearchMatchResult?
    @State private var isResolvingSearchMatch: Bool
    @State private var isShowingFilter = false

    init(
        chapterID: String,
        collectionMemories: [ChapterReadCollectionMemory] = [],
        initialSearchQuery: String? = nil
    ) {
        self.chapterID = chapterID
        self.collectionMemories = collectionMemories
        self.initialSearchQuery = initialSearchQuery
        let normalized = ChapterSearchMatch.Policy.normalizedQuery(initialSearchQuery)
        _activeSearchQuery = State(initialValue: normalized)
        _isResolvingSearchMatch = State(initialValue: normalized != nil)
    }
    @State private var scrollTracker = ChapterScrollTracker()
    /// Going to a day picked on the route; a finger on the page ends it.
    @State private var dayJump: Task<Void, Never>?
    /// Measured: with a filter on, the bar at the top grows with the text.
    @State private var topBarHeight: Double = 60
    @State private var windowMetrics: ChapterReadWindowMetrics = ChapterReadWindowMetrics.current()
    @State private var expandedStackIDs: Set<String> = []
    @State private var editingCollectionMemory: ChapterCollectionMemoryTarget?
    @State private var renamingTarget: ChapterRenameTarget?
    @State private var aliasTarget: PhoneChapterAliasTarget?
    @State private var isLoadingFilm = false
    @State private var playingFilm: ChapterFilmPlaybackItem?
    @State private var filmLoadFailed = false
    @State private var slideshowModel: PhoneChapterSlideshowModel?
    @State private var slideshowSettingsHandoff = PhoneSlideshowSettingsHandoff()
    @State private var isShowingStoryCard = false
    @State private var isShowingMemoryBook = false
    @Environment(\.chapterFriends) private var chapterFriends
    @State private var isSharingWithFriends = false

    private let scrollSpaceName = "chapter.read.scroll"

    /// Scrolls until the day's heading lies just below the bar at the top. The
    /// days in between are laid out only as they come by, so the first try can
    /// stop short or go too far; what is off is then set right.
    private func jump(toDay dayID: String, with proxy: ScrollViewProxy, safeTop: Double, containerHeight: Double) {
        let anchorID: String = PhoneChapterRoutePolicy.dayAnchorID(dayID)
        dayJump?.cancel()
        dayJump = Task { @MainActor in
            var isLaidOut: Bool = scrollTracker.dayPositions[dayID] != nil
            var hasMoved: Bool = false
            var visibleHeight: Double = containerHeight - PhoneChapterRoutePolicy.usualBottomInset
            for _ in 0..<3 {
                let anchor: UnitPoint = PhoneChapterRoutePolicy.dayJumpAnchor(topBarBottom: safeTop + topBarHeight, visibleHeight: visibleHeight)
                let wentToDay: Bool = !isLaidOut
                if wentToDay {
                    // Only the day itself can be found before it is laid out;
                    // its heading's anchor comes with it.
                    proxy.scrollTo(dayID, anchor: .top)
                    try? await Task.sleep(for: .milliseconds(50))
                }
                guard !Task.isCancelled else { return }
                let before: Double? = scrollTracker.dayPositions[dayID]
                withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) { proxy.scrollTo(anchorID, anchor: anchor) }
                try? await Task.sleep(for: .milliseconds(400))
                await waitUntilStill(dayID)
                guard !Task.isCancelled else { return }
                let after: Double? = scrollTracker.dayPositions[dayID]
                // Nothing moved: the position is from an earlier visit, even
                // if it is the right one, and the day has been put away since.
                if let after, wentToDay || after != before {
                    if PhoneChapterRoutePolicy.isDayJumpDone(minY: after, topBarBottom: safeTop + topBarHeight) { return }
                    visibleHeight = PhoneChapterRoutePolicy.visibleHeight(landedAt: after, fraction: Double(anchor.y), containerHeight: containerHeight) ?? visibleHeight
                }
                if after != before { hasMoved = true }
                // At rest on the page after moving, only the anchor is left to
                // correct: going to the day again would throw the page up and
                // back.
                let isOnPage: Bool = after.map { (minY: Double) -> Bool in minY >= 0 && minY <= containerHeight } ?? false
                isLaidOut = after != before || (hasMoved && isOnPage)
            }
        }
    }

    /// Waits until the day's heading has not moved for 100 ms, at most half a
    /// second. A heading still gliding passes the right place on its way to
    /// one under the bar at the top.
    @MainActor
    private func waitUntilStill(_ dayID: String) async {
        var last: Double? = scrollTracker.dayPositions[dayID]
        var stillCount: Int = 0
        for _ in 0..<10 {
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled else { return }
            let now: Double? = scrollTracker.dayPositions[dayID]
            stillCount = now == last ? stillCount + 1 : 0
            if stillCount == 2 { return }
            last = now
        }
    }

    var body: some View {
        Group {
            if let chapter: TimelineTrip = shelf.chapter(id: chapterID) {
                chapterContent(chapter)
            } else if !shelf.isBuilt {
                ZStack(alignment: .topLeading) {
                    WaitingIndicator()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Paper.canvas.ignoresSafeArea())
                    standaloneBackButton
                }
            } else {
                ZStack(alignment: .topLeading) {
                    PaperEmptyState(
                        symbol: "book.closed",
                        title: String(localized: "No photos yet")
                    ) {
                        EmptyView()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Paper.canvas.ignoresSafeArea())
                    standaloneBackButton
                }
            }
        }
        .onChange(of: shelf.chapter(id: chapterID) == nil) { (_: Bool, isMissing: Bool) in
            if isMissing && isShowingFilter {
                isShowingFilter = false
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            refreshWindowMetrics()
        }
        .toolbar(.hidden, for: .navigationBar)
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .tabBar)
        .phoneInteractivePopEnabled()
    }

    private var standaloneBackButton: some View {
        PhoneGlassButton(
            "Back",
            symbol: "chevron.backward",
            glass: .regular,
            iconOnly: true,
            action: { dismiss() }
        )
        .padding(.horizontal, PhoneMetrics.screenInset)
        .padding(.top, 6)
        .accessibilityIdentifier("chapter.back")
    }

    private func chapterContent(_ chapter: TimelineTrip) -> some View {
        let _ = shelf.collectionMemoriesRevision
        let card: ChapterCard? = shelf.cards.first { (entry: ChapterCard) -> Bool in entry.id == chapterID }
        let isShared: Bool = card?.isShared ?? false
        let isPartnerNamedTitle: Bool = !(card?.isAliased ?? false) && actions.isChapterNamedByPartner(
            chapter.id,
            isShared: isShared,
            isShareOwner: status?.isShareOwner ?? true
        )
        let translationGlossary: TranslationGlossary = people?.translationGlossary(
            myName: myName,
            partnerName: partnerName
        ) ?? PhoneTranslationGlossary.make(people: [], myName: myName, partnerName: partnerName)
        // The real name, never her private one, stands in for a place (it can reach translation).
        let placeFallbackName: String = card?.realName ?? chapter.name
        let chapterPlaceName: String? = chapter.cityNames.first ?? (placeFallbackName.isEmpty ? nil : placeFallbackName)
        let openAISettings: (@MainActor () -> Void)? = router.map { activeRouter in
            { activeRouter.showSettings() }
        }
        let resolvedCoverID: String? = shelf.resolvedCoverPhotoID(for: chapter.id) ?? chapter.cover?.id
        let resolvedCoverFocus: CoverFocus? = resolvedCoverID.flatMap { shelf.coverFocus(for: chapter.id, photoID: $0) }
        let hasManualCover: Bool = shelf.hasManualCover(for: chapter.id)
        let hasFilm: Bool = shelf.availableFilm(forChapter: chapter.id) != nil
        let drawsFilms: Bool = DrawnFilmDesk.shared.isOpen && !chapter.isUnsorted
        let photoInputs: [ChapterReadPhotoInput] = makePhotoInputs(for: chapter)
        let matchingIDs: Set<String>? = filter.isEmpty ? nil : filter.matchingIDs(in: photoInputs)
        let visibleDays: [TimelineDay] = filteredDays(of: chapter, matchingIDs: matchingIDs)
        let photosByID: [String: TimelineItemSnapshot] = Dictionary(
            chapter.orderedItems.map { ($0.id, $0) },
            uniquingKeysWith: { (first: TimelineItemSnapshot, _: TimelineItemSnapshot) -> TimelineItemSnapshot in first }
        )
        let placeNameByPhotoID: [String: String] = makePlaceNames(for: chapter)
        let inputsByID: [String: ChapterReadPhotoInput] = Dictionary(
            photoInputs.map { ($0.id, $0) },
            uniquingKeysWith: { (first: ChapterReadPhotoInput, _: ChapterReadPhotoInput) -> ChapterReadPhotoInput in first }
        )
        let dayKeys: Set<String> = Set(chapter.days.compactMap(\.memoryKey))
        let resolvedCollectionMemories: [ChapterReadCollectionMemory] = collectionMemories.isEmpty
            ? actions.collectionMemories(forChapter: chapter.id, dayKeys: dayKeys)
            : collectionMemories
        let tripMemories: [ChapterReadCollectionMemory] = resolvedCollectionMemories.filter { (memory: ChapterReadCollectionMemory) -> Bool in
            memory.scope == .trip && memory.scopeKey == chapter.id
        }
        let dayMemoriesByKey: [String: [ChapterReadCollectionMemory]] = Dictionary(
            grouping: resolvedCollectionMemories.filter { (memory: ChapterReadCollectionMemory) -> Bool in memory.scope == .day },
            by: \.scopeKey
        )
        let chapterPartnerItems: [TranslationItemInput] = ChapterReadTranslationSupport.partnerTranslationItems(
            tripMemories: tripMemories,
            days: visibleDays,
            dayMemoriesByKey: dayMemoriesByKey,
            glossary: translationGlossary,
            commentsByMemoryID: { (id: String) in actions.comments(for: id) }
        )
        let containerHeight: Double = windowMetrics.height
        let safeTop: Double = windowMetrics.safeTop
        let coverHeight: CGFloat = CGFloat(ChapterReadCoverMetrics.height(forScreenHeight: containerHeight))
        let availablePeople: [PhonePeople.Entry] = chapterPeople(for: photoInputs)
        let searchMatchResult: ChapterSearchMatchResult? = rawSearchMatch.flatMap { raw in
            guard ChapterSearchMatch.Policy.shouldShowLocateMode(query: activeSearchQuery, hitCount: raw.count) else { return nil }
            return matchingIDs.map { raw.filtering(by: $0) } ?? raw
        }
        let searchMatchTaskKey: String = "\(chapter.id)|\(activeSearchQuery ?? "")|\(shelf.revision)|\(actions.commentsRevision)|\(people?.revision ?? 0)|\(PhoneChapterSearchTranslationCache.shared.revision)"
        let startSlideshow: (() -> Void)? = chapter.orderedItems.isEmpty ? nil : {
            slideshowModel = PhoneChapterSlideshowModel.make(
                chapter: chapter, shelf: shelf, actions: actions, people: people,
                collectionMemories: resolvedCollectionMemories, isShared: isShared,
                isPartnerNamedTitle: isPartnerNamedTitle, myName: myName, partnerName: partnerName,
                calendar: calendar, locale: locale, reduceMotion: reduceMotion
            )
        }
        let menuPolicy = PhoneChapterMenuPolicy.availability(
            canSetPrivateAlias: shelf.canSetPrivateChapterName(for: chapter.id), isReceivedByPartner: shelf.isReceivedByPartner(chapter.id)
        )
        let makeTopBar: (Bool) -> ChapterReadScrollAwareTopBar = { forceCollapsed in
            ChapterReadScrollAwareTopBar(
                tracker: scrollTracker, forceCollapsed: forceCollapsed, chapterID: chapter.id,
                title: chapter.name, isPartnerNamedTitle: isPartnerNamedTitle, translationGlossary: translationGlossary,
                activeFilterCount: filter.activeCount, onBack: { dismiss() }, onFilter: { isShowingFilter = true },
                onSlideshow: startSlideshow,
                onRename: menuPolicy.showsRename ? { renamingTarget = ChapterRenameTarget(id: chapter.id, currentName: chapter.name) } : nil,
                onRenameForMe: menuPolicy.showsRenameForMe ? {
                    aliasTarget = PhoneChapterAliasTarget(
                        id: chapter.id,
                        currentDisplayName: chapter.name,
                        realName: card?.realName ?? shelf.realChapterName(for: chapter.id) ?? chapter.name,
                        hasAlias: card?.isAliased ?? false
                    )
                } : nil,
                onWriteTripMemory: {
                    let existing = tripMemories.first(where: \.isOwn)
                    editingCollectionMemory = ChapterCollectionMemoryTarget(scope: .trip, scopeKey: chapter.id, title: chapter.name, initialText: existing?.text ?? "", edited: EditedCollectionMemory(id: existing?.id, sourceNoteID: existing?.sourceNoteID))
                },
                hasManualCover: menuPolicy.showsCoverControls && hasManualCover,
                onUseAutomaticCover: menuPolicy.showsCoverControls ? { shelf.setChapterCover(nil, forChapter: chapter.id) } : nil,
                onMakeStoryCard: { isShowingStoryCard = true },
                onMakeMemoryBook: { isShowingMemoryBook = true },
                onWatchEarlierFilm: drawsFilms && hasFilm ? { startFilmPlayback(for: chapter.id) } : nil,
                onShareWithFriends: chapterFriends?.isEnabled == true && !chapter.isUnsorted && !shelf.isReceivedByPartner(chapter.id) ? { isSharingWithFriends = true } : nil
            )
        }

        return Group {
            if isResolvingSearchMatch && searchMatchResult == nil {
                VStack(spacing: 0) {
                    makeTopBar(true)
                    Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else if let searchMatchResult {
                VStack(spacing: 0) {
                    makeTopBar(true)
                    ScrollView {
                        ChapterReadSearchLocateView(
                            result: searchMatchResult, partnerName: partnerName, isFilterActive: !filter.isEmpty,
                            onClearFilter: { withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) { filter = ChapterReadFilter() } },
                            onShowAll: {
                                withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                                    activeSearchQuery = nil
                                    rawSearchMatch = nil
                                    isResolvingSearchMatch = false
                                    scrollTracker.updateHeaderCollapsed(false)
                                }
                            }
                        )
                        .padding(.top, 8).padding(.bottom, 48)
                    }
                    .scrollDismissesKeyboard(.interactively)
                }
            } else {
            ZStack(alignment: .top) {
            ScrollViewReader { scrollProxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ChapterReadCover(
                        chapterID: chapter.id,
                        coverPhotoID: resolvedCoverID,
                        coverFocus: resolvedCoverFocus,
                        title: chapter.name,
                        isPartnerNamedTitle: isPartnerNamedTitle,
                        translationGlossary: translationGlossary,
                        subtitle: coverSubtitle(for: chapter),
                        isShared: isShared,
                        hasFilm: hasFilm,
                        isLoadingFilm: isLoadingFilm,
                        onWatchFilm: hasFilm ? { startFilmPlayback(for: chapter.id) } : nil,
                        drawnFilm: drawsFilms ? PhoneDrawnFilmButton(chapter: chapter, title: placeFallbackName, onOpenAISettings: openAISettings) : nil,
                        height: coverHeight,
                        topClearance: CGFloat(safeTop) + PhoneMetrics.control + 20,
                        scrollSpaceName: scrollSpaceName
                    ) { (coverMaxY: Double) in
                        let collapsed: Bool = ChapterReadCoverMetrics.isHeaderCollapsed(coverMaxY: coverMaxY, safeTop: safeTop)
                        scrollTracker.updateHeaderCollapsed(collapsed)
                    }

                    VStack(alignment: .leading, spacing: 24) {
                        if !tripMemories.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                ForEach(tripMemories) { (memory: ChapterReadCollectionMemory) in
                                    if memory.isOwn {
                                        Button {
                                            editingCollectionMemory = ChapterCollectionMemoryTarget(
                                                scope: .trip,
                                                scopeKey: chapter.id,
                                                title: chapter.name,
                                                initialText: memory.text,
                                                edited: EditedCollectionMemory(id: memory.id, sourceNoteID: memory.sourceNoteID)
                                            )
                                        } label: {
                                            ChapterReadCollectionMemoryRow(
                                                memory: memory,
                                                authorName: AuthorNames.label(isOwn: memory.isOwn, myName: myName, partnerName: partnerName),
                                                suffix: String(localized: "Whole trip")
                                            )
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                    } else {
                                        ChapterReadCollectionMemoryRow(
                                            memory: memory,
                                            authorName: AuthorNames.label(isOwn: memory.isOwn, myName: myName, partnerName: partnerName),
                                            suffix: String(localized: "Whole trip"),
                                            glossary: translationGlossary,
                                            coarsePlaceName: chapterPlaceName,
                                            chapterPartnerItems: chapterPartnerItems,
                                            onOpenAISettings: openAISettings
                                        )
                                    }
                                }
                            }
                        }

                        if !visibleDays.isEmpty {
                            PhoneChapterRouteSection(chapter: chapter, visibleDays: visibleDays, shelfRevision: shelf.revision, calendar: calendar) { (dayID: String) in
                                jump(toDay: dayID, with: scrollProxy, safeTop: safeTop, containerHeight: containerHeight)
                            }
                        }

                        if visibleDays.isEmpty {
                            PaperEmptyState(
                                symbol: "line.3.horizontal.decrease.circle",
                                title: String(localized: "No matching photos"),
                                message: String(localized: "Try changing your filters.")
                            ) {
                                if !filter.isEmpty {
                                    PhoneActionButton("Clear filters", kind: .plain, size: .small) {
                                        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                                            filter = ChapterReadFilter()
                                        }
                                    }
                                    .accessibilityIdentifier("chapter.filter.clear")
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 32)
                            .accessibilityIdentifier("chapter.noMatches")
                        } else {
                            LazyVStack(alignment: .leading, spacing: 32) {
                                ForEach(visibleDays) { (day: TimelineDay) in
                                    let orderedDayPhotos: [TimelineItemSnapshot] = day.places.flatMap(\.items)
                                    let orderedIDs: [String] = orderedDayPhotos.map(\.id)
                                    let unpackedIDs = Set(orderedIDs.filter { id in
                                        guard let input = inputsByID[id] else { return false }
                                        return input.hasAnyMemory || input.isFavorite
                                    })
                                    let slots: [ChapterDaySlot] = shelf.daySlots(
                                        orderedPhotoIDs: orderedIDs,
                                        unpackedPhotoIDs: unpackedIDs,
                                        expandedStackIDs: expandedStackIDs
                                    )
                                    let slotsByPhotoID: [String: ChapterDaySlot] = Dictionary(
                                        slots.map { ($0.photoID, $0) },
                                        uniquingKeysWith: { first, _ in first }
                                    )
                                    let collapseLeaders: [String: String] = expandedStackLeaders(
                                        orderedIDs: orderedIDs,
                                        unpackedIDs: unpackedIDs
                                    )
                                    let visibleDayInputs: [ChapterReadPhotoInput] = slots.compactMap { inputsByID[$0.photoID] }
                                    let blocks: [ChapterReadDayBlock] = ChapterReadDayBlock.arrange(visibleDayInputs)
                                    let thisDayMemories: [ChapterReadCollectionMemory] = day.memoryKey.flatMap { dayMemoriesByKey[$0] } ?? []

                                    ChapterReadDaySection(
                                        day: day,
                                        blocks: blocks,
                                        photosByID: photosByID,
                                        placeNameByPhotoID: placeNameByPhotoID,
                                        dayMemories: thisDayMemories,
                                        myName: myName,
                                        partnerName: partnerName,
                                        scrollSpaceName: scrollSpaceName,
                                        slotsByPhotoID: slotsByPhotoID,
                                        collapseStackIDByLeaderPhotoID: collapseLeaders,
                                        currentCoverPhotoID: resolvedCoverID,
                                        hasManualCover: menuPolicy.showsCoverControls && hasManualCover,
                                        translationGlossary: translationGlossary,
                                        chapterPlaceName: chapterPlaceName,
                                        chapterPartnerItems: chapterPartnerItems,
                                        onOpenAISettings: openAISettings,
                                        onToggleStack: { (stackID: String) in
                                            if expandedStackIDs.contains(stackID) {
                                                expandedStackIDs.remove(stackID)
                                            } else {
                                                expandedStackIDs.insert(stackID)
                                            }
                                        },
                                        onEditDayMemory: { (memory: ChapterReadCollectionMemory) in
                                            editingCollectionMemory = ChapterCollectionMemoryTarget(
                                                scope: .day,
                                                scopeKey: memory.scopeKey,
                                                title: dayEditorTitle(for: day),
                                                initialText: memory.text,
                                                edited: EditedCollectionMemory(id: memory.id, sourceNoteID: memory.sourceNoteID)
                                            )
                                        },
                                        onSetAsCover: menuPolicy.showsCoverControls ? { (photoID: String) in
                                            shelf.setChapterCover(photoID, forChapter: chapter.id)
                                        } : nil,
                                        onUseAutomaticCover: menuPolicy.showsCoverControls ? {
                                            shelf.setChapterCover(nil, forChapter: chapter.id)
                                        } : nil
                                    ) { (minY: Double) in
                                        scrollTracker.updateDayPosition(dayID: day.id, minY: minY)
                                    }
                                    .id(day.id)
                                    .phoneChapterRouteDayAnchor(dayID: day.id)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, PhoneMetrics.screenInset)
                    .padding(.top, 20)
                    .padding(.bottom, 48)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .coordinateSpace(name: scrollSpaceName)
            .onScrollPhaseChange { (_: ScrollPhase, phase: ScrollPhase) in
                if phase == .tracking || phase == .interacting { dayJump?.cancel() }
            }
            .onDisappear { dayJump?.cancel() }
            .ignoresSafeArea(.container, edges: .top)
            .safeAreaInset(edge: .bottom) {
                ChapterReadScrollAwareWriteDayBar(
                    tracker: scrollTracker,
                    visibleDays: visibleDays,
                    safeTop: safeTop,
                    containerHeight: containerHeight,
                    locale: locale,
                    onWriteDay: { (day: TimelineDay) in
                        if let dayKey = day.memoryKey {
                            let existing = dayMemoriesByKey[dayKey]?.first(where: \.isOwn)
                            editingCollectionMemory = ChapterCollectionMemoryTarget(
                                scope: .day,
                                scopeKey: dayKey,
                                title: dayEditorTitle(for: day),
                                initialText: existing?.text ?? "",
                                edited: EditedCollectionMemory(id: existing?.id, sourceNoteID: existing?.sourceNoteID)
                            )
                        } else {
                            let existing = tripMemories.first(where: \.isOwn)
                            editingCollectionMemory = ChapterCollectionMemoryTarget(
                                scope: .trip,
                                scopeKey: chapter.id,
                                title: chapter.name,
                                initialText: existing?.text ?? "",
                                edited: EditedCollectionMemory(id: existing?.id, sourceNoteID: existing?.sourceNoteID)
                            )
                        }
                    }
                )
            }
            }

            makeTopBar(false)
                .onGeometryChange(for: Double.self) { (proxy: GeometryProxy) -> Double in
                    Double(proxy.size.height)
                } action: { (height: Double) in
                    topBarHeight = height
                }
            }
            }
        }
        .background(Paper.canvas.ignoresSafeArea())
        .background {
            if initialSearchQuery != nil {
                ChapterReadSearchNavBarHider()
            }
        }
        .task(id: searchMatchTaskKey) {
            guard let query = activeSearchQuery else {
                rawSearchMatch = nil
                isResolvingSearchMatch = false
                return
            }
            let matched = await PhoneChapterSearchBuilder.matchAsync(
                chapter: chapter,
                query: query,
                actions: actions,
                people: people,
                placeNameByPhotoID: placeNameByPhotoID,
                translationCoordinator: translationCoordinator,
                glossary: translationGlossary,
                calendar: calendar
            )
            guard !Task.isCancelled else { return }
            rawSearchMatch = matched
            isResolvingSearchMatch = false
            if !ChapterSearchMatch.Policy.shouldShowLocateMode(query: query, hitCount: matched.count) {
                activeSearchQuery = nil
            }
        }
        .onAppear {
            refreshWindowMetrics()
        }
        .sheet(isPresented: $isShowingFilter) {
            ChapterReadFilterSheet(
                initialFilter: filter,
                photos: photoInputs,
                people: availablePeople,
                dayOptions: dayFilterOptions(for: chapter),
                placeOptions: placeFilterOptions(for: chapter)
            ) { (updated: ChapterReadFilter) in
                filter = updated
            }
            .presentationDetents([availablePeople.isEmpty ? .medium : .fraction(0.75), .large])
        }
        .sheet(item: $editingCollectionMemory) { (target: ChapterCollectionMemoryTarget) in
            ChapterCollectionMemorySheet(
                title: target.title,
                initialText: target.initialText
            ) { (text: String) in
                _ = shelf.saveCollectionMemory(scope: target.scope, scopeKey: target.scopeKey, text: text, edited: target.edited)
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $isShowingStoryCard) {
            PhoneStoryCardSheet(
                chapterTitle: chapter.name,
                coverPhotoID: resolvedCoverID,
                coverFocus: resolvedCoverFocus,
                input: makeStoryCardInput(for: chapter, tripMemories: tripMemories, placeName: chapterPlaceName)
            )
            .presentationDetents([.fraction(0.75), .large])
        }
        .sheet(isPresented: $isSharingWithFriends) { PhoneOwnerChapterSheet(chapterID: chapter.id) }
        .sheet(isPresented: $isShowingMemoryBook) {
            PhoneChapterBookSheet(
                chapter: chapter,
                coverPhotoID: resolvedCoverID,
                coverFocus: resolvedCoverFocus
            )
            .presentationDetents([.fraction(0.75), .large])
        }
        .sheet(item: $aliasTarget) { (target: PhoneChapterAliasTarget) in
            PhoneChapterAliasSheet(
                target: target,
                ownerDisplayName: PhoneChapterAliasOwnerName.resolve(partnerName: partnerName, people: people?.people)
            ) { (updatedAlias: String?) in
                _ = shelf.setPrivateChapterName(updatedAlias, forChapter: target.id)
            }
        }
        .chapterRenameAlert(target: $renamingTarget) { (target: ChapterRenameTarget, updatedName: String) in
            _ = shelf.renameChapter(id: target.id, to: updatedName)
        }
        .fullScreenCover(item: $playingFilm) { (item: ChapterFilmPlaybackItem) in
            ChapterFilmPlayerView(url: item.url)
                .ignoresSafeArea()
        }
        .fullScreenCover(item: $slideshowModel, onDismiss: {
            slideshowSettingsHandoff.consumeOnDismiss { openAISettings?() }
        }) { (activeModel: PhoneChapterSlideshowModel) in
            let slideshowOpenAISettings: (@MainActor () -> Void)? = openAISettings.map { _ in
                { slideshowSettingsHandoff.requestOpen { slideshowModel = nil } }
            }
            PhoneChapterSlideshowView(
                model: activeModel,
                onOpenAISettings: slideshowOpenAISettings,
                onClose: { slideshowModel = nil }
            )
        }
        .alert("The film could not be loaded.", isPresented: $filmLoadFailed) {
            Button("Retry") {
                startFilmPlayback(for: chapter.id)
            }
            Button("Close", role: .cancel) {}
        }
    }

    // MARK: On-demand Chapter Film playback (C-03)

    private func startFilmPlayback(for chapterID: String) {
        guard !isLoadingFilm else { return }
        isLoadingFilm = true
        Task {
            defer { isLoadingFilm = false }
            do {
                guard let url = try await shelf.fetchFilm(forChapter: chapterID) else {
                    filmLoadFailed = true
                    return
                }
                let session = AVAudioSession.sharedInstance()
                AudioSessionOrder.shared.waitForEarlier()
                try? session.setCategory(.playback, mode: .moviePlayback)
                try? session.setActive(true)
                playingFilm = ChapterFilmPlaybackItem(url: url)
            } catch {
                MomentsLog.error(.trips, "phone-film-fetch-failed", error: error)
                filmLoadFailed = true
            }
        }
    }

    // MARK: Frame-0 Window Seeding & Helpers

    private func refreshWindowMetrics() {
        let updated: ChapterReadWindowMetrics = windowMetrics.updating(from: ChapterReadWindowMetrics.current())
        if updated != windowMetrics {
            windowMetrics = updated
        }
    }

    private func dayEditorTitle(for day: TimelineDay) -> String {
        if let date = day.date {
            return date.formatted(.dateTime.month().day().weekday(.abbreviated).locale(locale))
        }
        return String(localized: "Write about this day…")
    }

    private func expandedStackLeaders(
        orderedIDs: [String],
        unpackedIDs: Set<String>
    ) -> [String: String] {
        guard !expandedStackIDs.isEmpty else { return [:] }
        let collapsed = shelf.daySlots(
            orderedPhotoIDs: orderedIDs,
            unpackedPhotoIDs: unpackedIDs,
            expandedStackIDs: []
        )
        var leaders: [String: String] = [:]
        for slot in collapsed {
            if let stackID = slot.stackID,
               slot.isCollapsedStack,
               expandedStackIDs.contains(stackID),
               let firstMember = slot.memberIDs.first {
                leaders[firstMember] = stackID
            }
        }
        return leaders
    }

    // MARK: Pure view-model projections

    static func makeStoryCardInput(
        for chapter: TimelineTrip,
        tripMemories: [ChapterReadCollectionMemory],
        placeName: String?,
        myName: String,
        partnerName: String,
        calendar: Calendar = .autoupdatingCurrent,
        locale: Locale = .autoupdatingCurrent,
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> StoryCardInput {
        var quotes = tripMemories.map { StoryCardQuoteCandidate(text: $0.text, isOwn: $0.isOwn, isChapterMemory: true) }
        for item in chapter.orderedItems {
            quotes += item.unmaskedMemories(surface: .chapterRead, enabled: ritualsEnabled).map {
                StoryCardQuoteCandidate(text: $0.text, isOwn: $0.isOwn)
            }
        }
        let dateText = chapter.chapterDays(calendar: calendar).map { ChapterDateRange.text($0, locale: locale) } ?? ""
        return StoryCardInput(
            title: chapter.name, dateRangeText: dateText, statsText: String(localized: "count.photos", defaultValue: "\(chapter.media.photos) photos"),
            placeName: placeName, myName: myName, partnerName: partnerName, quotes: quotes
        )
    }

    private func makeStoryCardInput(for chapter: TimelineTrip, tripMemories: [ChapterReadCollectionMemory], placeName: String?) -> StoryCardInput {
        Self.makeStoryCardInput(
            for: chapter, tripMemories: tripMemories, placeName: placeName,
            myName: myName, partnerName: partnerName, calendar: calendar, locale: locale
        )
    }

    private func coverSubtitle(for chapter: TimelineTrip) -> String {
        var parts: [String] = []
        if let days: ChapterDays = chapter.chapterDays(calendar: calendar) {
            parts.append(ChapterDateRange.text(days, locale: locale))
            parts.append(String(localized: "\(days.count) days"))
        }
        let media: MediaCounts = chapter.media
        if media.photos > 0 || media.videos == 0 {
            parts.append(String(localized: "count.photos", defaultValue: "\(media.photos) photos"))
        }
        if media.videos > 0 {
            parts.append(String(localized: "\(media.videos) videos"))
        }
        return ChapterReadFormatting.dotJoin(parts)
    }

    private func makePlaceNames(for chapter: TimelineTrip) -> [String: String] {
        var names: [String: String] = [:]
        for day in chapter.days {
            for place in day.places {
                guard let name = place.name, !name.isEmpty else { continue }
                for item in place.items where names[item.id] == nil {
                    names[item.id] = name
                }
            }
        }
        return names
    }

    private func makePhotoInputs(for chapter: TimelineTrip) -> [ChapterReadPhotoInput] {
        let placeNames: [String: String] = makePlaceNames(for: chapter)
        let voicesByPhoto = actions.voiceRecordsByPhotoID()
        return chapter.orderedItems.map { (item: TimelineItemSnapshot) -> ChapterReadPhotoInput in
            let written: [TimelineMemorySnippet] = item.memories.filter { (memory: TimelineMemorySnippet) -> Bool in
                !memory.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            let photoVoices = voicesByPhoto[item.id] ?? []
            return ChapterReadPhotoInput(
                id: item.id,
                dayKey: item.dayKey,
                placeName: placeNames[item.id] ?? item.placeHint,
                isFavorite: actions.isFavorite(photoID: item.id),
                hasOwnMemory: written.contains(where: \.isOwn) || photoVoices.contains(where: \.isOwn),
                hasPartnerMemory: written.contains { !$0.isOwn } || photoVoices.contains { !$0.isOwn },
                personIDs: people?.personIDs(forPhoto: item.id) ?? [],
                isVideo: item.kindRaw == MediaKind.video.rawValue
            )
        }
    }

    private func chapterPeople(for photoInputs: [ChapterReadPhotoInput]) -> [PhonePeople.Entry] {
        guard let allPeople = people?.people, !allPeople.isEmpty else { return [] }
        let present = photoInputs.reduce(into: Set<String>()) { result, photo in
            result.formUnion(photo.personIDs)
        }
        guard !present.isEmpty else { return [] }
        return allPeople.filter { present.contains($0.id) }
    }

    private func filteredDays(of chapter: TimelineTrip, matchingIDs: Set<String>?) -> [TimelineDay] {
        guard let matchingIDs else { return chapter.days }
        return chapter.days.compactMap { (day: TimelineDay) -> TimelineDay? in
            day.passing(matchingIDs)
        }
    }

    private func dayFilterOptions(for chapter: TimelineTrip) -> [ChapterReadFilterSheet.DayOption] {
        var seen: Set<String> = []
        var options: [ChapterReadFilterSheet.DayOption] = []
        for day in chapter.days {
            guard let key = day.memoryKey, seen.insert(key).inserted else { continue }
            options.append(ChapterReadFilterSheet.DayOption(key: key, date: day.date))
        }
        return options
    }

    private func placeFilterOptions(for chapter: TimelineTrip) -> [String] {
        var seen: Set<String> = []
        var places: [String] = []
        for day in chapter.days {
            for place in day.places {
                guard let name = place.name?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.isEmpty,
                      seen.insert(name).inserted else { continue }
                places.append(name)
            }
        }
        return places
    }
}

/// Leaf observer of `ChapterScrollTracker` for the floating top bar so scroll
/// state transitions never rebuild `ChapterReadPage.chapterContent`.
private struct ChapterReadScrollAwareTopBar: View {
    let tracker: ChapterScrollTracker
    var forceCollapsed: Bool = false
    var chapterID: String = ""
    let title: String
    var isPartnerNamedTitle: Bool = false
    var translationGlossary: TranslationGlossary = .empty
    let activeFilterCount: Int
    let onBack: () -> Void
    let onFilter: () -> Void
    var onSlideshow: (() -> Void)? = nil
    var onRename: (() -> Void)? = nil
    var onRenameForMe: (() -> Void)? = nil
    var onWriteTripMemory: (() -> Void)? = nil
    var hasManualCover: Bool = false
    var onUseAutomaticCover: (() -> Void)? = nil
    var onMakeStoryCard: (() -> Void)? = nil
    var onMakeMemoryBook: (() -> Void)? = nil
    var onWatchEarlierFilm: (() -> Void)? = nil
    var onShareWithFriends: (() -> Void)? = nil

    var body: some View {
        ChapterReadTopBar(
            chapterID: chapterID,
            title: title,
            isPartnerNamedTitle: isPartnerNamedTitle,
            translationGlossary: translationGlossary,
            isCollapsed: forceCollapsed || tracker.isHeaderCollapsed,
            activeFilterCount: activeFilterCount,
            onBack: onBack,
            onFilter: onFilter,
            onSlideshow: onSlideshow,
            onRename: onRename,
            onRenameForMe: onRenameForMe,
            onWriteTripMemory: onWriteTripMemory,
            hasManualCover: hasManualCover,
            onUseAutomaticCover: onUseAutomaticCover,
            onMakeStoryCard: onMakeStoryCard,
            onMakeMemoryBook: onMakeMemoryBook,
            onWatchEarlierFilm: onWatchEarlierFilm,
            onShareWithFriends: onShareWithFriends
        )
    }
}

/// Leaf observer of `ChapterScrollTracker` for the bottom "Write about <day>…"
/// glass capsule so per-frame day positions never rebuild the scroll content.
private struct ChapterReadScrollAwareWriteDayBar: View {
    let tracker: ChapterScrollTracker
    let visibleDays: [TimelineDay]
    let safeTop: Double
    let containerHeight: Double
    let locale: Locale
    let onWriteDay: (TimelineDay) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let collapsed: Bool = tracker.isHeaderCollapsed
        let activeDay: TimelineDay? = collapsed
            ? tracker.activeDay(in: visibleDays, safeTop: safeTop, containerHeight: containerHeight)
            : nil

        Group {
            if let day = activeDay {
                Button {
                    onWriteDay(day)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "pencil")
                            .foregroundStyle(Paper.accent)
                            .accessibilityHidden(true)
                        writeDayLabel(for: day)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Paper.ink.opacity(0.85))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .frame(minHeight: PhoneMetrics.control)
                    .contentShape(Capsule())
                    .glassEffect(.regular.tint(Paper.raised.opacity(0.82)).interactive(), in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, PhoneMetrics.screenInset)
                .padding(.bottom, 8)
                .accessibilityIdentifier("chapter.writeDay")
                .transition(.opacity)
            }
        }
        .animation(Motion.animation(Motion.quick, reduceMotion: reduceMotion), value: collapsed)
    }

    @ViewBuilder
    private func writeDayLabel(for day: TimelineDay) -> some View {
        if let date = day.date {
            let formatted: String = date.formatted(.dateTime.month().day().locale(locale))
            Text(String(localized: "Write about \(formatted)…"))
        } else {
            Text("Write about this day…")
        }
    }
}

/// Identifies a day-level or chapter-level `CollectionMemory` being edited.
private struct ChapterCollectionMemoryTarget: Identifiable, Equatable {
    let scope: NoteMemoryScope
    let scopeKey: String
    let title: String
    let initialText: String
    let edited: EditedCollectionMemory

    var id: String { "\(scope.rawValue):\(scopeKey):\(edited.id ?? "")" }
}

/// Warm-paper `PhoneNavigationSheet` editor for writing or editing a real
/// `CollectionMemory` (whole day or whole trip) from `ChapterReadPage`.
private struct ChapterCollectionMemorySheet: View {
    let title: String
    let initialText: String
    let onSave: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var path: [Int] = []
    @State private var text: String
    @State private var lastPersistedText: String
    @State private var hasEdited = false
    @State private var didExplicitlyFinish = false
    @FocusState private var isEditorFocused: Bool

    init(title: String, initialText: String, onSave: @escaping (String) -> Void) {
        self.title = title
        self.initialText = initialText
        self.onSave = onSave
        _text = State(initialValue: initialText)
        _lastPersistedText = State(initialValue: initialText)
    }

    private var hasUnsavedEdits: Bool {
        hasEdited && text.trimmingCharacters(in: .whitespacesAndNewlines) != lastPersistedText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous)
        PhoneNavigationSheet(path: $path) {
            PhoneSheetPage {
                TextField("Write a memory…", text: $text, axis: .vertical)
                    .font(PaperType.memory)
                    .foregroundStyle(Paper.ink)
                    .lineLimit(5...12)
                    .focused($isEditorFocused)
                    .padding(14)
                    .frame(maxWidth: .infinity, minHeight: 160, alignment: .topLeading)
                    .background(Paper.well, in: shape)
                    .accessibilityIdentifier("chapter.collectionMemory.editor")
            }
            .navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(role: .close) {
                        flushIfNonEmpty()
                        dismiss()
                    }
                    .accessibilityIdentifier("chapter.collectionMemory.close")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        didExplicitlyFinish = true
                        lastPersistedText = text
                        onSave(text)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(!hasUnsavedEdits)
                    .accessibilityIdentifier("chapter.collectionMemory.done")
                }
            }
        } destination: { _ in
            EmptyView()
        }
        .interactiveDismissDisabled(hasUnsavedEdits)
        .onAppear {
            isEditorFocused = true
        }
        .onChange(of: text) { (_: String, updated: String) in
            if updated != lastPersistedText {
                hasEdited = true
            }
        }
        .onChange(of: scenePhase) { (_: ScenePhase, phase: ScenePhase) in
            if phase != .active {
                flushIfNonEmpty()
            }
        }
        .onDisappear {
            if !didExplicitlyFinish {
                flushIfNonEmpty()
            }
        }
    }

    private func flushIfNonEmpty() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hasEdited, !trimmed.isEmpty, text != lastPersistedText else { return }
        lastPersistedText = text
        onSave(text)
    }
}

/// Identifies a local `.mp4` Chapter Film ready for native fullscreen playback.
private struct ChapterFilmPlaybackItem: Identifiable, Equatable {
    let url: URL
    var id: String { url.path }
}

/// Native fullscreen `AVPlayerViewController` wrapper for Chapter Film playback.
private struct ChapterFilmPlayerView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        let player = AVPlayer(url: url)
        controller.player = player
        controller.entersFullScreenWhenPlaybackBegins = false
        controller.exitsFullScreenWhenPlaybackEnds = false
        player.play()
        return controller
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {}

    static func dismantleUIViewController(_ uiViewController: AVPlayerViewController, coordinator: ()) {
        uiViewController.player?.pause()
        uiViewController.player = nil
    }
}
