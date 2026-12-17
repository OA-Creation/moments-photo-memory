import Foundation
import MomentsCore
import SwiftData
import SwiftUI

/// Centralised product rules for the Mac landing page and single-person Recent
/// behaviour (2026-12-16 Section 5 item 2).
///
/// Keeping both conditions in one struct lets a small follow-up PR flip either
/// rule without touching call sites across the app.
enum MacRecentPolicy {
    struct Rules: Equatable, Hashable, Sendable {
        /// Page opened at launch when the library already has photos.
        let defaultLandingPage: SidebarDestination
        /// When `true`, an empty library opens `.library` (Moments with the
        /// import guide) instead of an empty Recent page.
        let opensMomentsWhenLibraryEmpty: Bool
        /// When `true` and sharing is not active (with no partner items yet),
        /// Recent hides the empty partner feed and shows only On This Day and
        /// unwritten memories.
        let hidesEmptyPartnerFeedWhenNotSharing: Bool

        init(
            defaultLandingPage: SidebarDestination = .recent,
            opensMomentsWhenLibraryEmpty: Bool = true,
            hidesEmptyPartnerFeedWhenNotSharing: Bool = true
        ) {
            self.defaultLandingPage = defaultLandingPage
            self.opensMomentsWhenLibraryEmpty = opensMomentsWhenLibraryEmpty
            self.hidesEmptyPartnerFeedWhenNotSharing = hidesEmptyPartnerFeedWhenNotSharing
        }

        static let current = Rules()
    }

    static func initialDestination(
        hasLibraryItems: Bool,
        isInitialLoadInProgress: Bool,
        rules: Rules = .current
    ) -> SidebarDestination {
        if rules.opensMomentsWhenLibraryEmpty && !hasLibraryItems && !isInitialLoadInProgress {
            return .library
        }
        return rules.defaultLandingPage
    }

    static func showsPartnerFeedSection(
        isSharingActive: Bool,
        hasPartnerActivity: Bool,
        rules: Rules = .current
    ) -> Bool {
        if hasPartnerActivity || isSharingActive { return true }
        return !rules.hidesEmptyPartnerFeedWhenNotSharing
    }

    /// Suppresses the quiet empty state while the library is still hydrating
    /// asynchronously so large-library launches never flash "All caught up".
    static func showsQuietEmptyState(
        hasLoaded: Bool,
        isInitialLoadInProgress: Bool,
        showsToday: Bool,
        showsDailyFeed: Bool = false,
        showsPartnerFeed: Bool,
        showsUnwritten: Bool
    ) -> Bool {
        hasLoaded && !isInitialLoadInProgress && !showsToday && !showsDailyFeed && !showsPartnerFeed && !showsUnwritten
    }
}

/// Pure, thread-safe builder for `MacRecentView`'s On This Day and unwritten
/// chapter sections. Runs off `@MainActor` over `PhotoReplica` snapshots so
/// launching on `Recent` faults zero SwiftData `MediaItem` or `Memory` rows on
/// the main thread, excludes `TimelineBuilder.unassignedTripID`, and bounds the
/// unwritten strip.
enum MacRecentSectionBuilder {
    static let maxUnwrittenChapters = 12

    struct PhotoSummary: Sendable {
        let id: String
        let localDayKey: String?
        let tripID: String?
        let effectiveCaptureDate: Date?
        let isFavorite: Bool
        let hasWrittenMemory: Bool
        let namedPlace: String?
    }

    struct MemorySummary: Sendable {
        let text: String
        let isOwn: Bool
    }

    struct Output: Equatable, Sendable {
        let onThisDayEntries: [OnThisDayEngine.Entry]
        let unwrittenChapters: [RecentUnwrittenChapter]
    }

    static func build(
        photos: [PhotoSummary],
        tripNames: [String: String],
        dayMemoriesByKey: [String: MemorySummary],
        tripMemoriesByID: [String: MemorySummary],
        onThisDayMemoryByPhotoID: [String: MemorySummary],
        currentYear: Int,
        month: Int,
        day: Int,
        onThisDayDismissed: Bool,
        fallbackChapterName: String,
        maxUnwrittenChapters: Int = Self.maxUnwrittenChapters
    ) -> Output {
        let cleanTripNames = tripNames.filter { $0.key != TimelineBuilder.unassignedTripID }
        let suffix = String(format: "-%02d-%02d", month, day)

        // 1. On This Day (only photos matching today's -MM-dd in earlier years).
        var onThisDayEntries: [OnThisDayEngine.Entry] = []
        if !onThisDayDismissed {
            var candidates: [OnThisDayEngine.Candidate] = []
            for photo in photos {
                guard let key = photo.localDayKey, key.hasSuffix(suffix), key.count >= 4,
                      let year = Int(key.prefix(4)), year < currentYear else { continue }
                let photoMemory = onThisDayMemoryByPhotoID[photo.id]
                let fallback = dayMemoriesByKey[key] ?? photo.tripID.flatMap { tripMemoriesByID[$0] }
                let memoryText = photoMemory?.text ?? fallback?.text
                let isOwnMemory = photoMemory?.isOwn ?? fallback?.isOwn ?? true
                guard (memoryText != nil && !(memoryText?.isEmpty ?? true)) || photo.isFavorite else { continue }
                let title = photo.tripID.flatMap { cleanTripNames[$0] } ?? photo.namedPlace ?? ""
                candidates.append(OnThisDayEngine.Candidate(
                    photoID: photo.id, dayKey: key, year: year, title: title,
                    memoryText: memoryText, isOwnMemory: isOwnMemory, isFavorite: photo.isFavorite, tripID: photo.tripID
                ))
            }
            onThisDayEntries = OnThisDayEngine.select(candidates: candidates, currentYear: currentYear, month: month, day: day)
        }

        // 2. Bounded unwritten chapters, excluding TimelineBuilder.unassignedTripID.
        var grouped: [String: (latest: Date, photos: [PhotoSummary])] = [:]
        for photo in photos {
            guard let tripID = photo.tripID,
                  !tripID.isEmpty,
                  tripID != TimelineBuilder.unassignedTripID else { continue }
            let date = photo.effectiveCaptureDate ?? .distantPast
            if var existing = grouped[tripID] {
                if existing.latest < date { existing.latest = date }
                existing.photos.append(photo)
                grouped[tripID] = existing
            } else {
                grouped[tripID] = (latest: date, photos: [photo])
            }
        }
        let sortedTripIDs = grouped.keys.sorted { lhs, rhs in
            let lDate = grouped[lhs]?.latest ?? .distantPast
            let rDate = grouped[rhs]?.latest ?? .distantPast
            if lDate != rDate { return rDate < lDate }
            return lhs < rhs
        }
        let limit = max(0, maxUnwrittenChapters)
        var chapterInputs: [RecentChapterInput] = []
        chapterInputs.reserveCapacity(min(limit, sortedTripIDs.count))
        for tripID in sortedTripIDs {
            if chapterInputs.count >= limit { break }
            guard let bucket = grouped[tripID] else { continue }
            guard bucket.photos.contains(where: { !$0.hasWrittenMemory }) else { continue }
            let name = cleanTripNames[tripID]
                ?? bucket.photos.compactMap(\.namedPlace).first
                ?? fallbackChapterName
            let ordered = bucket.photos.sorted { lhs, rhs in
                let lDate = lhs.effectiveCaptureDate ?? .distantPast
                let rDate = rhs.effectiveCaptureDate ?? .distantPast
                if lDate != rDate { return lDate < rDate }
                return lhs.id < rhs.id
            }
            let inputs = ordered.map { RecentPhotoInput(id: $0.id, hasWrittenMemory: $0.hasWrittenMemory) }
            chapterInputs.append(RecentChapterInput(chapterID: tripID, chapterName: name, photos: inputs))
        }
        let unwritten = RecentFeed.build(activities: [], chapters: chapterInputs).unwritten
        return Output(onThisDayEntries: onThisDayEntries, unwrittenChapters: unwritten)
    }

    static func buildFromReplica(
        regularIDs: [String],
        tables: ReplicaTables,
        tripNames: [String: String],
        dayMemoriesByKey: [String: MemorySummary],
        tripMemoriesByID: [String: MemorySummary],
        currentYear: Int,
        month: Int,
        day: Int,
        onThisDayDismissed: Bool,
        fallbackChapterName: String,
        maxUnwrittenChapters: Int = Self.maxUnwrittenChapters
    ) -> Output {
        var mergedTripNames = tripNames
        for (tripID, record) in tables.tripByID where tripID != TimelineBuilder.unassignedTripID && mergedTripNames[tripID] == nil {
            let trimmed = record.effectiveName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { mergedTripNames[tripID] = trimmed }
        }

        let suffix = String(format: "-%02d-%02d", month, day)
        var photos: [PhotoSummary] = []
        photos.reserveCapacity(regularIDs.count)
        var onThisDayMemoryByPhotoID: [String: MemorySummary] = [:]

        for id in regularIDs {
            guard let record = tables.record(for: id), !record.isDeleted else { continue }
            let isOnThisDayMatch: Bool
            if !onThisDayDismissed,
               let key = record.localDayKey, key.hasSuffix(suffix), key.count >= 4,
               let year = Int(key.prefix(4)), year < currentYear {
                isOnThisDayMatch = true
            } else {
                isOnThisDayMatch = false
            }
            if isOnThisDayMatch {
                if let memory = tables.memories(ofPhoto: id).first(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                    onThisDayMemoryByPhotoID[id] = MemorySummary(
                        text: memory.text.trimmingCharacters(in: .whitespacesAndNewlines),
                        isOwn: memory.isOwn
                    )
                }
            }
            let needsPlaceName = isOnThisDayMatch
                || (record.tripID != nil && record.tripID != TimelineBuilder.unassignedTripID && mergedTripNames[record.tripID ?? ""] == nil)
            let namedPlace = needsPlaceName ? tables.placeNames(of: record).named : nil
            photos.append(PhotoSummary(
                id: record.id,
                localDayKey: record.localDayKey,
                tripID: record.tripID,
                effectiveCaptureDate: record.effectiveCaptureDate,
                isFavorite: record.isFavorite,
                hasWrittenMemory: record.hasWrittenMemory,
                namedPlace: namedPlace
            ))
        }

        return build(
            photos: photos,
            tripNames: mergedTripNames,
            dayMemoriesByKey: dayMemoriesByKey,
            tripMemoriesByID: tripMemoriesByID,
            onThisDayMemoryByPhotoID: onThisDayMemoryByPhotoID,
            currentYear: currentYear,
            month: month,
            day: day,
            onThisDayDismissed: onThisDayDismissed,
            fallbackChapterName: fallbackChapterName,
            maxUnwrittenChapters: maxUnwrittenChapters
        )
    }
}

/// Top-level Mac "Recent" page (`sidebar.recent`), aligned with the iPhone
/// Recent tab (2026-12-16 IA):
/// - Single-slot Today card governed by `TodayCardPolicy` (currently hosting
///   `Moments.OnThisDayCard`; due time capsules and anniversaries slot here
///   in `CA1b`).
/// - Partner feed ("What's new"), hidden when not sharing and empty
///   (`MacRecentPolicy.showsPartnerFeedSection`; daily feed slots here in
///   `S6-Mac`).
/// - Horizontal "Not written yet" strip backed by `MomentsCore.RecentFeed`.
struct MacRecentView: View {
    let partnerActivity: PartnerActivityModel
    let onOpenChapter: (String) -> Void

    @Environment(LibraryStore.self) private var store
    @Environment(SelectionModel.self) private var selection
    @Environment(SharingController.self) private var sharing: SharingController?
    @Environment(\.locale) private var locale
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""
    @Query private var trips: [Trip]
    @Query(sort: \CollectionMemory.createdAt) private var collectionMemories: [CollectionMemory]
    @Query(filter: #Predicate<DailyMoment> { $0.deletedAt == nil }) private var dailyMoments: [DailyMoment]
    @Query private var dailyCircles: [DailyCircle]
    @Query private var dailyReplies: [DailyReply]
    @Query private var dailyReactions: [DailyReaction]

    @State private var onThisDayEntries: [OnThisDayEngine.Entry] = []
    @State private var onThisDayDismissed = OnThisDayEngine.isDismissedToday()
    @State private var unwrittenChapters: [RecentUnwrittenChapter] = []
    @State private var hasLoaded = false

    private var isSharingActive: Bool {
        if case .shared = sharing?.phase { return true }
        return false
    }

    private var showsPartnerFeed: Bool {
        MacRecentPolicy.showsPartnerFeedSection(
            isSharingActive: isSharingActive,
            hasPartnerActivity: !partnerActivity.items.isEmpty
        )
    }

    private var showsDailyFeed: Bool {
        MacDailyFeedPolicy.showsDailyFeedSection(
            isDailyCirclesEnabled: DailyCirclesFlag.isEnabled,
            hasMoments: !dailyMoments.isEmpty,
            hasCircles: !dailyCircles.isEmpty,
            isSharingActive: isSharingActive
        )
    }

    private var dailyFeedSnapshot: MacDailyFeedSnapshot {
        var namesByID: [String: String] = [:]
        for trip in trips where trip.id != TimelineBuilder.unassignedTripID {
            namesByID[trip.id] = trip.effectiveName
        }
        return MacDailyFeedSnapshot.build(
            moments: dailyMoments,
            circles: dailyCircles,
            replies: dailyReplies,
            reactions: dailyReactions,
            tripNamesByID: namesByID,
            myName: myName,
            partnerName: partnerName
        )
    }

    private var activeTodayCard: TodayCardKind? {
        let dismissed: Set<TodayCardKind> = onThisDayDismissed ? [.onThisDay] : []
        return TodayCardPolicy.select(
            inputs: TodayCardInputs(hasOnThisDay: !onThisDayEntries.isEmpty),
            now: .now,
            dismissedKinds: dismissed
        )
    }

    private var refreshKey: Int {
        var hasher = Hasher()
        hasher.combine(store.serial)
        hasher.combine(store.isInitialLoadInProgress)
        hasher.combine(store.revision)
        hasher.combine(store.favoriteRevision)
        hasher.combine(store.writtenTextRevision)
        hasher.combine(trips.count)
        hasher.combine(collectionMemories.count)
        hasher.combine(onThisDayDismissed)
        hasher.combine(OnThisDayEngine.todayKey())
        return hasher.finalize()
    }

    var body: some View {
        let todayCard = activeTodayCard
        let showsToday = todayCard == .onThisDay && !onThisDayEntries.isEmpty
        let showsDaily = showsDailyFeed
        let showsUnwritten = !unwrittenChapters.isEmpty
        let isLoading = store.isInitialLoadInProgress || !hasLoaded
        let isAllQuiet = MacRecentPolicy.showsQuietEmptyState(
            hasLoaded: hasLoaded,
            isInitialLoadInProgress: store.isInitialLoadInProgress,
            showsToday: showsToday,
            showsDailyFeed: showsDaily,
            showsPartnerFeed: showsPartnerFeed,
            showsUnwritten: showsUnwritten
        )

        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                header

                if isLoading && !showsToday && !showsDaily && !showsPartnerFeed && !showsUnwritten {
                    ZStack {
                        Color.clear
                        WaitingIndicator()
                    }
                    .frame(maxWidth: .infinity, minHeight: 180)
                    .accessibilityIdentifier("recent.loading")
                } else {
                    if showsToday {
                        Moments.OnThisDayCard(
                            entries: onThisDayEntries,
                            itemByID: store.itemsByID,
                            onOpenPhoto: { photoID in openPhoto(photoID, forWriting: false) },
                            onDismiss: {
                                OnThisDayEngine.dismissToday()
                                onThisDayDismissed = true
                                onThisDayEntries = []
                            },
                            accessibilityPrefix: "recent.onThisDay"
                        )
                    }

                    if showsDaily {
                        MacDailyFeedView(
                            snapshot: dailyFeedSnapshot,
                            sharingScope: .selectedTrips(sharing?.effectiveSharedTripIDs ?? []),
                            onOpenChapter: onOpenChapter
                        )
                    }

                    if showsPartnerFeed {
                        partnerFeedSection
                    }

                    if showsUnwritten {
                        unwrittenSection
                    }

                    if isAllQuiet {
                        PaperEmptyState(
                            symbol: "clock",
                            title: String(localized: "All caught up", table: "Recent"),
                            message: String(localized: "New memories, On This Day highlights, and unwritten photos will appear here.", table: "Recent")
                        ) {
                            Button(String(localized: "Browse Moments", table: "Recent")) {
                                selection.requestedDestination = .library
                            }
                            .accessibilityIdentifier("recent.empty.moments")
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 24)
                        .accessibilityIdentifier("recent.empty")
                    }
                }
            }
            .frame(maxWidth: 880, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.horizontal, PaperMetrics.screenInset)
            .padding(.top, PaperMetrics.screenTopInset)
            .padding(.bottom, 32)
        }
        .scrollIndicators(.automatic)
        .background(Paper.canvas)
        .navigationTitle(String(localized: "Recent"))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recent.page")
        #if DEBUG
        .onAppear {
            PageProbe.shellReady(token: PageProbe.phaseToken)
        }
        #endif
        .task(id: refreshKey) {
            if store.isInitialLoadInProgress { return }
            #if DEBUG
            let probeToken = PageProbe.phaseToken
            #endif
            let startSerial = store.serial
            let startRevision = store.revision
            let output = await loadSections(startSerial: startSerial)
            guard !Task.isCancelled,
                  !store.isInitialLoadInProgress,
                  store.serial == startSerial,
                  store.revision == startRevision,
                  let output else { return }
            onThisDayEntries = output.onThisDayEntries
            unwrittenChapters = output.unwrittenChapters
            hasLoaded = true
            #if DEBUG
            PageProbe.contentReady(token: probeToken)
            #endif
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(String(localized: "Recent"))
                .font(PaperType.hero)
                .foregroundStyle(Paper.ink)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("recent.title")
            Text(Date.now.formatted(.dateTime.weekday(.wide).month(.wide).day().locale(locale)))
                .font(.callout)
                .foregroundStyle(Paper.muted)
        }
    }

    private var partnerFeedSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(String(localized: "What's new"))
                    .font(PaperType.heading)
                    .foregroundStyle(Paper.ink)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("recent.whatsNew.heading")
                Spacer(minLength: 8)
                if partnerActivity.unreadCount > 0 {
                    Button(String(localized: "Mark all read", table: "Recent")) {
                        partnerActivity.markAllRead()
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                    .foregroundStyle(Paper.partner)
                    .accessibilityIdentifier("recent.whatsNew.markAllRead")
                }
            }

            if partnerActivity.items.isEmpty {
                Text(String(localized: "No recent memories or replies yet.", table: "Recent"))
                    .font(.callout)
                    .foregroundStyle(Paper.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .paperCard(padding: 16)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(partnerActivity.items.prefix(6))) { entry in
                        PartnerActivityRow(
                            entry: entry,
                            media: entry.mediaID.flatMap { store.liveItem(id: $0) },
                            kindLabel: partnerKindLabel(entry.kind),
                            locale: locale
                        ) {
                            openPartnerEntry(entry)
                        }
                    }
                }
                .paperCard(padding: 8)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recent.whatsNew")
    }

    private var unwrittenSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(String(localized: "Not written yet"))
                .font(PaperType.heading)
                .foregroundStyle(Paper.ink)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("recent.unwritten.heading")

            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(unwrittenChapters) { chapter in
                        unwrittenCard(chapter)
                    }
                }
            }
            .scrollIndicators(.never)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recent.unwritten")
    }

    private func unwrittenCard(_ chapter: RecentUnwrittenChapter) -> some View {
        let shape = RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous)
        return Button {
            openPhoto(chapter.photoID, forWriting: true)
        } label: {
            ZStack(alignment: .bottomLeading) {
                Group {
                    if let media = store.liveItem(id: chapter.photoID) {
                        ThumbnailView(item: media, width: 440, height: 330)
                    } else {
                        Rectangle().fill(Paper.well)
                    }
                }
                .frame(width: 220, height: 165)

                LinearGradient(
                    colors: [.clear, Paper.shadow.opacity(0.68)],
                    startPoint: .center,
                    endPoint: .bottom
                )

                Text(String(localized: "\(chapter.chapterName) · \(chapter.unwrittenCount) not written yet"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
            }
            .frame(width: 220, height: 165)
            .clipShape(shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("recent.unwritten.\(chapter.chapterID)")
    }

    private func partnerKindLabel(_ kind: PartnerActivityItem.Kind) -> String {
        switch kind {
        case .memory: return String(localized: "Memory")
        case .reply: return String(localized: "Reply")
        case .collectionMemory: return String(localized: "Chapter")
        }
    }

    private func openPartnerEntry(_ entry: PartnerActivityItem) {
        partnerActivity.markRead(entry.id)
        if let mediaID = entry.mediaID {
            let order = store.regularIDs
            selection.select(mediaID)
            selection.openViewer(mediaID, in: order.contains(mediaID) ? order : [mediaID], showInfo: true, initialFocus: .reply)
        } else if let tripID = entry.tripID {
            onOpenChapter(tripID)
        }
    }

    private func openPhoto(_ photoID: String, forWriting: Bool) {
        let order = store.regularIDs
        selection.select(photoID)
        selection.openViewer(photoID, in: order.contains(photoID) ? order : [photoID], showInfo: forWriting, initialFocus: forWriting ? .memory : nil)
    }

    /// Hands a `ReplicaSnapshot` to the detached task so the background thread
    /// drops the last reference to the copied tables, never the main thread.
    private final class SnapshotHandOff: @unchecked Sendable {
        private var snapshot: ReplicaSnapshot?
        init(_ snapshot: ReplicaSnapshot) { self.snapshot = snapshot }
        func take() -> ReplicaSnapshot? {
            defer { snapshot = nil }
            return snapshot
        }
    }

    private func loadSections(startSerial: Int) async -> MacRecentSectionBuilder.Output? {
        let dismissed = onThisDayDismissed || OnThisDayEngine.isDismissedToday()
        if dismissed && !onThisDayDismissed {
            onThisDayDismissed = true
        }
        let todayParts = Calendar.autoupdatingCurrent.dateComponents([.year, .month, .day], from: .now)
        let currentYear = todayParts.year ?? 0
        let month = todayParts.month ?? 0
        let day = todayParts.day ?? 0
        let fallbackChapterName = String(localized: "Chapter")

        var tripNames: [String: String] = [:]
        for trip in trips where trip.id != TimelineBuilder.unassignedTripID {
            let override = trip.overrideName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (override?.isEmpty == false ? override : nil) ?? trip.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { tripNames[trip.id] = name }
        }

        var dayMemoriesByKey: [String: MacRecentSectionBuilder.MemorySummary] = [:]
        var tripMemoriesByID: [String: MacRecentSectionBuilder.MemorySummary] = [:]
        if !dismissed {
            for memory in collectionMemories {
                let trimmed = memory.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let summary = MacRecentSectionBuilder.MemorySummary(
                    text: trimmed,
                    isOwn: AuthorNames.isLocal(memory.authorAccountID)
                )
                if memory.scope == .trip {
                    if tripMemoriesByID[memory.scopeKey] == nil { tripMemoriesByID[memory.scopeKey] = summary }
                } else if dayMemoriesByKey[memory.scopeKey] == nil {
                    dayMemoriesByKey[memory.scopeKey] = summary
                }
            }
        }

        // Primary path: read plain records off-main from PhotoReplica (zero
        // SwiftData faulting on @MainActor).
        let replica = store.photoReplica
        if replica.isReady {
            if !replica.photosAreCurrent {
                let clock = ContinuousClock()
                let deadline = clock.now.advanced(by: .milliseconds(400))
                while !replica.photosAreCurrent, clock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(20))
                    if Task.isCancelled || store.isInitialLoadInProgress || store.serial != startSerial { return nil }
                }
            }
            if let handOff = replica.photosSnapshot().map(SnapshotHandOff.init) {
                let regularIDs = store.regularIDs
                let snapshotTripNames = tripNames
                let snapshotDayMemories = dayMemoriesByKey
                let snapshotTripMemories = tripMemoriesByID
                return await Task.detached(priority: .userInitiated) {
                    guard let snapshot = handOff.take() else { return nil }
                    return MacRecentSectionBuilder.buildFromReplica(
                        regularIDs: regularIDs,
                        tables: snapshot.tables,
                        tripNames: snapshotTripNames,
                        dayMemoriesByKey: snapshotDayMemories,
                        tripMemoriesByID: snapshotTripMemories,
                        currentYear: currentYear,
                        month: month,
                        day: day,
                        onThisDayDismissed: dismissed || currentYear == 0,
                        fallbackChapterName: fallbackChapterName
                    )
                }.value
            }
        }

        // Fallback when PhotoReplica is off or not yet ready (e.g. small
        // in-memory test stores): bounded chapter scan that excludes
        // TimelineBuilder.unassignedTripID and touches item.memories only for
        // On This Day matches and up to maxUnwrittenChapters newest chapters.
        return buildSectionsFromModels(
            tripNames: tripNames,
            dayMemoriesByKey: dayMemoriesByKey,
            tripMemoriesByID: tripMemoriesByID,
            currentYear: currentYear,
            month: month,
            day: day,
            onThisDayDismissed: dismissed || currentYear == 0,
            fallbackChapterName: fallbackChapterName
        )
    }

    private func buildSectionsFromModels(
        tripNames: [String: String],
        dayMemoriesByKey: [String: MacRecentSectionBuilder.MemorySummary],
        tripMemoriesByID: [String: MacRecentSectionBuilder.MemorySummary],
        currentYear: Int,
        month: Int,
        day: Int,
        onThisDayDismissed: Bool,
        fallbackChapterName: String
    ) -> MacRecentSectionBuilder.Output {
        let suffix = String(format: "-%02d-%02d", month, day)

        // 1. On This Day: only touch item.memories for the ~0.3% matching today.
        var onThisDayEntries: [OnThisDayEngine.Entry] = []
        if !onThisDayDismissed {
            var candidates: [OnThisDayEngine.Candidate] = []
            for item in store.regularItems {
                guard let key = item.localDayKey, key.hasSuffix(suffix), key.count >= 4,
                      let year = Int(key.prefix(4)), year < currentYear else { continue }
                let photoMemory = item.memories.first { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                let fallback = dayMemoriesByKey[key] ?? item.tripID.flatMap { tripMemoriesByID[$0] }
                let memoryText = photoMemory?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? fallback?.text
                let isOwnMemory = photoMemory?.isOwn ?? fallback?.isOwn ?? true
                guard (memoryText != nil && !(memoryText?.isEmpty ?? true)) || item.isFavorite else { continue }
                let title = item.tripID.flatMap { tripNames[$0] } ?? item.namedPlace ?? ""
                candidates.append(OnThisDayEngine.Candidate(
                    photoID: item.id, dayKey: key, year: year, title: title,
                    memoryText: memoryText, isOwnMemory: isOwnMemory, isFavorite: item.isFavorite, tripID: item.tripID
                ))
            }
            onThisDayEntries = OnThisDayEngine.select(candidates: candidates, currentYear: currentYear, month: month, day: day)
        }

        // 2. Bounded unwritten chapters, excluding unassignedTripID.
        var grouped: [String: (latest: Date, items: [MediaItem])] = [:]
        for item in store.regularItems {
            guard let tripID = item.tripID,
                  !tripID.isEmpty,
                  tripID != TimelineBuilder.unassignedTripID else { continue }
            let date = item.effectiveCaptureDate ?? .distantPast
            if var existing = grouped[tripID] {
                if existing.latest < date { existing.latest = date }
                existing.items.append(item)
                grouped[tripID] = existing
            } else {
                grouped[tripID] = (latest: date, items: [item])
            }
        }
        let sortedTripIDs = grouped.keys.sorted { lhs, rhs in
            let lDate = grouped[lhs]?.latest ?? .distantPast
            let rDate = grouped[rhs]?.latest ?? .distantPast
            if lDate != rDate { return rDate < lDate }
            return lhs < rhs
        }
        var chapterInputs: [RecentChapterInput] = []
        for tripID in sortedTripIDs {
            if chapterInputs.count >= MacRecentSectionBuilder.maxUnwrittenChapters { break }
            guard let bucket = grouped[tripID] else { continue }
            let ordered = bucket.items.sorted { lhs, rhs in
                let lDate = lhs.effectiveCaptureDate ?? .distantPast
                let rDate = rhs.effectiveCaptureDate ?? .distantPast
                if lDate != rDate { return lDate < rDate }
                return lhs.id < rhs.id
            }
            var hasUnwritten = false
            var photos: [RecentPhotoInput] = []
            photos.reserveCapacity(ordered.count)
            for item in ordered {
                let written = item.memories.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                if !written { hasUnwritten = true }
                photos.append(RecentPhotoInput(id: item.id, hasWrittenMemory: written))
            }
            guard hasUnwritten else { continue }
            let name = tripNames[tripID]
                ?? bucket.items.compactMap(\.namedPlace).first
                ?? fallbackChapterName
            chapterInputs.append(RecentChapterInput(chapterID: tripID, chapterName: name, photos: photos))
        }
        let unwritten = RecentFeed.build(activities: [], chapters: chapterInputs).unwritten
        return MacRecentSectionBuilder.Output(onThisDayEntries: onThisDayEntries, unwrittenChapters: unwritten)
    }
}
