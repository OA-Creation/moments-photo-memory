import MomentsCore
import SwiftUI

/// One chapter to read: full-bleed cover photo at top, whole-chapter and
/// day-by-day memories, large featured photos with both people's words and
/// indented replies underneath, 2-up rows for consecutive plain photos, an
/// in-chapter filter sheet, and a context-aware bottom "Write about <day>…"
/// bar once scrolled past the cover (mock-ups A4, A4b, N3).
///
/// Reads only from the environment (`ChapterShelf`, `PhoneActions`,
/// `PhoneThumbnails`, `PhoneStatus`); never touches SwiftData, iCloud or Photos.
struct ChapterReadPage: View {
    let chapterID: String
    /// Whole-chapter and day-level memories supplied by the shared layer once
    /// wired in `MomentsPhone/App/` (empty until then).
    var collectionMemories: [ChapterReadCollectionMemory] = []

    @Environment(ChapterShelf.self) private var shelf
    @Environment(PhoneActions.self) private var actions
    @Environment(PhonePeople.self) private var people: PhonePeople?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""

    @State private var filter = ChapterReadFilter()
    @State private var isShowingFilter = false
    @State private var isHeaderCollapsed = false
    @State private var containerHeight: Double = 0
    @State private var safeTop: Double = 0
    @State private var dayPositions: [String: Double] = [:]
    @State private var bodyShown = false

    private let scrollSpaceName = "chapter.read.scroll"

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
        .toolbar(.hidden, for: .navigationBar)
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
        let card: ChapterCard? = shelf.cards.first { (entry: ChapterCard) -> Bool in entry.id == chapterID }
        let isShared: Bool = card?.isShared ?? true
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
        let coverHeight: CGFloat = CGFloat(ChapterReadCoverMetrics.height(forScreenHeight: containerHeight))
        let activeDay: TimelineDay? = currentReadingDay(in: visibleDays)
        let availablePeople: [PhonePeople.Entry] = chapterPeople(for: photoInputs)

        return ZStack(alignment: .top) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ChapterReadCover(
                        coverPhotoID: chapter.cover?.id,
                        title: chapter.name,
                        subtitle: coverSubtitle(for: chapter),
                        isShared: isShared,
                        height: coverHeight,
                        topClearance: CGFloat(safeTop) + PhoneMetrics.control + 20,
                        scrollSpaceName: scrollSpaceName
                    ) { (coverMaxY: Double) in
                        let collapsed: Bool = ChapterReadCoverMetrics.isHeaderCollapsed(coverMaxY: coverMaxY, safeTop: safeTop)
                        if collapsed != isHeaderCollapsed {
                            isHeaderCollapsed = collapsed
                        }
                    }

                    VStack(alignment: .leading, spacing: 24) {
                        if !tripMemories.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                ForEach(tripMemories) { (memory: ChapterReadCollectionMemory) in
                                    ChapterReadCollectionMemoryRow(
                                        memory: memory,
                                        authorName: AuthorNames.label(isOwn: memory.isOwn, myName: myName, partnerName: partnerName),
                                        suffix: String(localized: "Whole trip")
                                    )
                                }
                            }
                            .padding(.horizontal, PhoneMetrics.textInset - PhoneMetrics.screenInset)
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
                                    let dayInputs: [ChapterReadPhotoInput] = orderedDayPhotos.compactMap { inputsByID[$0.id] }
                                    let blocks: [ChapterReadDayBlock] = ChapterReadDayBlock.arrange(dayInputs)
                                    ChapterReadDaySection(
                                        day: day,
                                        blocks: blocks,
                                        photosByID: photosByID,
                                        placeNameByPhotoID: placeNameByPhotoID,
                                        dayMemories: day.memoryKey.flatMap { dayMemoriesByKey[$0] } ?? [],
                                        myName: myName,
                                        partnerName: partnerName,
                                        scrollSpaceName: scrollSpaceName
                                    ) { (minY: Double) in
                                        dayPositions[day.id] = minY
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, PhoneMetrics.screenInset)
                    .padding(.top, 20)
                    .padding(.bottom, 48)
                    .opacity(bodyShown ? 1 : 0)
                    .offset(y: bodyShown || reduceMotion ? 0 : CGFloat(MotionTiming.chapterBodyRise))
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .coordinateSpace(name: scrollSpaceName)
            .ignoresSafeArea(.container, edges: .top)
            .safeAreaInset(edge: .bottom) {
                if isHeaderCollapsed, let day = activeDay, let targetPhoto = writeTargetPhoto(in: day) {
                    writeDayAccessory(day: day, targetPhotoID: targetPhoto.id)
                        .transition(.opacity)
                }
            }

            ChapterReadTopBar(
                title: chapter.name,
                isCollapsed: isHeaderCollapsed,
                activeFilterCount: filter.activeCount,
                onBack: { dismiss() },
                onFilter: { isShowingFilter = true }
            )
        }
        .background(Paper.canvas.ignoresSafeArea())
        .onGeometryChange(for: CGSize.self) { (proxy: GeometryProxy) -> CGSize in
            proxy.size
        } action: { (size: CGSize) in
            containerHeight = Double(size.height) + safeTop
        }
        .onGeometryChange(for: Double.self) { (proxy: GeometryProxy) -> Double in
            Double(proxy.safeAreaInsets.top)
        } action: { (top: Double) in
            safeTop = top
        }
        .animation(Motion.animation(Motion.quick, reduceMotion: reduceMotion), value: isHeaderCollapsed)
        .onAppear {
            guard !bodyShown else { return }
            if reduceMotion {
                withAnimation(Motion.fadeIn) { bodyShown = true }
            } else {
                withAnimation(Motion.move.delay(MotionTiming.chapterBodyDelay)) { bodyShown = true }
            }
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
    }

    // MARK: Scrolled bottom "Write about <day>…" bar (mock-up A4b)

    private func writeDayAccessory(day: TimelineDay, targetPhotoID: String) -> some View {
        NavigationLink(value: PhoneRoute.photo(targetPhotoID, memoryID: nil)) {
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

    // MARK: Pure view-model projections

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
        return chapter.orderedItems.map { (item: TimelineItemSnapshot) -> ChapterReadPhotoInput in
            let written: [TimelineMemorySnippet] = item.memories.filter { (memory: TimelineMemorySnippet) -> Bool in
                !memory.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return ChapterReadPhotoInput(
                id: item.id,
                dayKey: item.dayKey,
                placeName: placeNames[item.id] ?? item.placeHint,
                isFavorite: actions.isFavorite(photoID: item.id),
                hasOwnMemory: written.contains(where: \.isOwn),
                hasPartnerMemory: written.contains { (memory: TimelineMemorySnippet) -> Bool in !memory.isOwn },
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

    private func currentReadingDay(in visibleDays: [TimelineDay]) -> TimelineDay? {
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

    /// Picks the first photo without an own memory in `day`, falling back to
    /// the day's first photo so tapping "Write about <day>…" always lands on a
    /// writable moment from that day.
    private func writeTargetPhoto(in day: TimelineDay) -> TimelineItemSnapshot? {
        let items: [TimelineItemSnapshot] = day.places.flatMap(\.items)
        return items.first { (item: TimelineItemSnapshot) -> Bool in
            !item.memories.contains { (memory: TimelineMemorySnippet) -> Bool in
                memory.isOwn && !memory.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        } ?? items.first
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
