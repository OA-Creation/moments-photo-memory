import AVFoundation
import AVKit
import MomentsCore
import SwiftUI
import UIKit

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
    @State private var expandedStackIDs: Set<String> = []
    @State private var editingCollectionMemory: ChapterCollectionMemoryTarget?
    @State private var renamingTarget: ChapterRenameTarget?
    @State private var isLoadingFilm = false
    @State private var playingFilm: ChapterFilmPlaybackItem?
    @State private var filmLoadFailed = false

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
        let _ = shelf.collectionMemoriesRevision
        let card: ChapterCard? = shelf.cards.first { (entry: ChapterCard) -> Bool in entry.id == chapterID }
        let isShared: Bool = card?.isShared ?? true
        let resolvedCoverID: String? = shelf.resolvedCoverPhotoID(for: chapter.id) ?? chapter.cover?.id
        let resolvedCoverFocus: CoverFocus? = resolvedCoverID.flatMap { shelf.coverFocus(for: chapter.id, photoID: $0) }
        let hasManualCover: Bool = shelf.hasManualCover(for: chapter.id)
        let hasFilm: Bool = shelf.availableFilm(forChapter: chapter.id) != nil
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
                        coverPhotoID: resolvedCoverID,
                        coverFocus: resolvedCoverFocus,
                        title: chapter.name,
                        subtitle: coverSubtitle(for: chapter),
                        isShared: isShared,
                        hasFilm: hasFilm,
                        isLoadingFilm: isLoadingFilm,
                        onWatchFilm: hasFilm ? { startFilmPlayback(for: chapter.id) } : nil,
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
                                    if memory.isOwn {
                                        Button {
                                            editingCollectionMemory = ChapterCollectionMemoryTarget(
                                                scope: .trip,
                                                scopeKey: chapter.id,
                                                title: chapter.name,
                                                initialText: memory.text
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
                                            suffix: String(localized: "Whole trip")
                                        )
                                    }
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
                                        hasManualCover: hasManualCover,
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
                                                initialText: memory.text
                                            )
                                        },
                                        onSetAsCover: { (photoID: String) in
                                            shelf.setChapterCover(photoID, forChapter: chapter.id)
                                        },
                                        onUseAutomaticCover: {
                                            shelf.setChapterCover(nil, forChapter: chapter.id)
                                        }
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
                if isHeaderCollapsed, let day = activeDay {
                    writeDayAccessory(
                        day: day,
                        chapter: chapter,
                        dayMemoriesByKey: dayMemoriesByKey,
                        tripMemories: tripMemories
                    )
                    .transition(.opacity)
                }
            }

            ChapterReadTopBar(
                title: chapter.name,
                isCollapsed: isHeaderCollapsed,
                activeFilterCount: filter.activeCount,
                onBack: { dismiss() },
                onFilter: { isShowingFilter = true },
                onRename: {
                    renamingTarget = ChapterRenameTarget(id: chapter.id, currentName: chapter.name)
                },
                onWriteTripMemory: {
                    let existing = tripMemories.first(where: \.isOwn)?.text ?? ""
                    editingCollectionMemory = ChapterCollectionMemoryTarget(
                        scope: .trip,
                        scopeKey: chapter.id,
                        title: chapter.name,
                        initialText: existing
                    )
                },
                hasManualCover: hasManualCover,
                onUseAutomaticCover: {
                    shelf.setChapterCover(nil, forChapter: chapter.id)
                }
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
        .sheet(item: $editingCollectionMemory) { (target: ChapterCollectionMemoryTarget) in
            ChapterCollectionMemorySheet(
                title: target.title,
                initialText: target.initialText
            ) { (text: String) in
                _ = shelf.saveCollectionMemory(scope: target.scope, scopeKey: target.scopeKey, text: text)
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(item: $renamingTarget) { (target: ChapterRenameTarget) in
            ChapterRenameSheet(initialName: target.currentName) { (updatedName: String) in
                _ = shelf.renameChapter(id: target.id, to: updatedName)
            }
            .presentationDetents([.fraction(0.32), .medium])
        }
        .fullScreenCover(item: $playingFilm) { (item: ChapterFilmPlaybackItem) in
            ChapterFilmPlayerView(url: item.url)
                .ignoresSafeArea()
        }
        .alert("The chapter could not be read.", isPresented: $filmLoadFailed) {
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
                try? session.setCategory(.playback, mode: .moviePlayback)
                try? session.setActive(true)
                playingFilm = ChapterFilmPlaybackItem(url: url)
            } catch {
                MomentsLog.error(.trips, "phone-film-fetch-failed", error: error)
                filmLoadFailed = true
            }
        }
    }

    // MARK: Scrolled bottom "Write about <day>…" bar (mock-up A4b + A-14)

    private func writeDayAccessory(
        day: TimelineDay,
        chapter: TimelineTrip,
        dayMemoriesByKey: [String: [ChapterReadCollectionMemory]],
        tripMemories: [ChapterReadCollectionMemory]
    ) -> some View {
        Button {
            if let dayKey = day.memoryKey {
                let existing = dayMemoriesByKey[dayKey]?.first(where: \.isOwn)?.text ?? ""
                editingCollectionMemory = ChapterCollectionMemoryTarget(
                    scope: .day,
                    scopeKey: dayKey,
                    title: dayEditorTitle(for: day),
                    initialText: existing
                )
            } else {
                let existing = tripMemories.first(where: \.isOwn)?.text ?? ""
                editingCollectionMemory = ChapterCollectionMemoryTarget(
                    scope: .trip,
                    scopeKey: chapter.id,
                    title: chapter.name,
                    initialText: existing
                )
            }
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

/// Identifies a day-level or chapter-level `CollectionMemory` being edited.
private struct ChapterCollectionMemoryTarget: Identifiable, Equatable {
    let scope: NoteMemoryScope
    let scopeKey: String
    let title: String
    let initialText: String

    var id: String { "\(scope.rawValue):\(scopeKey)" }
}

/// Warm-paper `PhoneSheet` editor for writing or editing a real
/// `CollectionMemory` (whole day or whole trip) from `ChapterReadPage`.
private struct ChapterCollectionMemorySheet: View {
    let title: String
    let initialText: String
    let onSave: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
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
        PhoneSheet(title) {
            ZStack(alignment: .topLeading) {
                TextEditor(text: $text)
                    .font(PaperType.memory)
                    .foregroundStyle(Paper.ink)
                    .scrollContentBackground(.hidden)
                    .focused($isEditorFocused)
                    .frame(minHeight: 160)
                    .accessibilityIdentifier("chapter.collectionMemory.editor")

                if text.isEmpty {
                    Text("Write a memory…")
                        .font(PaperType.memory)
                        .foregroundStyle(Paper.muted)
                        .padding(.top, 8)
                        .padding(.leading, 5)
                        .allowsHitTesting(false)
                }
            }
            .padding(12)
            .background(Paper.well, in: shape)
        } leading: {
            PhoneGlassButton("Close", symbol: "xmark", iconOnly: true) {
                flushIfNonEmpty()
                dismiss()
            }
            .accessibilityIdentifier("chapter.collectionMemory.close")
        } trailing: {
            PhoneGlassButton("Done", glass: .prominent) {
                didExplicitlyFinish = true
                lastPersistedText = text
                onSave(text)
                dismiss()
            }
            .accessibilityIdentifier("chapter.collectionMemory.done")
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
