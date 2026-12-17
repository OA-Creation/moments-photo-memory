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
    @Query private var trips: [Trip]
    @Query(sort: \CollectionMemory.createdAt) private var collectionMemories: [CollectionMemory]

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
        let showsUnwritten = !unwrittenChapters.isEmpty
        let isAllQuiet = hasLoaded && !showsToday && !showsPartnerFeed && !showsUnwritten

        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                header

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
            #if DEBUG
            let probeToken = PageProbe.phaseToken
            #endif
            rebuildSections()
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
            let order = store.regularItems.map(\.id)
            selection.select(mediaID)
            selection.openViewer(mediaID, in: order.contains(mediaID) ? order : [mediaID], showInfo: true, initialFocus: .reply)
        } else if let tripID = entry.tripID {
            onOpenChapter(tripID)
        }
    }

    private func openPhoto(_ photoID: String, forWriting: Bool) {
        let order = store.regularItems.map(\.id)
        selection.select(photoID)
        selection.openViewer(photoID, in: order.contains(photoID) ? order : [photoID], showInfo: forWriting, initialFocus: forWriting ? .memory : nil)
    }

    private func rebuildSections() {
        var tripNames: [String: String] = [:]
        for trip in trips {
            let override = trip.overrideName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (override?.isEmpty == false ? override : nil) ?? trip.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { tripNames[trip.id] = name }
        }

        // 1. On This Day (single-slot Today card via TodayCardPolicy).
        let todayParts = Calendar.autoupdatingCurrent.dateComponents([.year, .month, .day], from: .now)
        if onThisDayDismissed || OnThisDayEngine.isDismissedToday() {
            onThisDayDismissed = true
            onThisDayEntries = []
        } else if let currentYear = todayParts.year, let month = todayParts.month, let day = todayParts.day {
            let suffix = String(format: "-%02d-%02d", month, day)
            var dayMemoriesByKey: [String: (text: String, isOwn: Bool)] = [:]
            var tripMemoriesByID: [String: (text: String, isOwn: Bool)] = [:]
            for memory in collectionMemories {
                let trimmed = memory.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let isOwn = AuthorNames.isLocal(memory.authorAccountID)
                if memory.scope == .trip {
                    if tripMemoriesByID[memory.scopeKey] == nil { tripMemoriesByID[memory.scopeKey] = (trimmed, isOwn) }
                } else if dayMemoriesByKey[memory.scopeKey] == nil {
                    dayMemoriesByKey[memory.scopeKey] = (trimmed, isOwn)
                }
            }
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
        } else {
            onThisDayEntries = []
        }

        // 2. Unwritten chapters via MomentsCore.RecentFeed.
        var grouped: [String: (latest: Date, items: [MediaItem])] = [:]
        for item in store.regularItems {
            guard let tripID = item.tripID, !tripID.isEmpty else { continue }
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
        let chapterInputs: [RecentChapterInput] = sortedTripIDs.compactMap { tripID in
            guard let bucket = grouped[tripID] else { return nil }
            let name = tripNames[tripID]
                ?? bucket.items.compactMap(\.namedPlace).first
                ?? String(localized: "Chapter")
            let ordered = bucket.items.sorted { lhs, rhs in
                let lDate = lhs.effectiveCaptureDate ?? .distantPast
                let rDate = rhs.effectiveCaptureDate ?? .distantPast
                if lDate != rDate { return lDate < rDate }
                return lhs.id < rhs.id
            }
            let photos = ordered.map { item in
                let written = item.memories.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                return RecentPhotoInput(id: item.id, hasWrittenMemory: written)
            }
            return RecentChapterInput(chapterID: tripID, chapterName: name, photos: photos)
        }
        unwrittenChapters = RecentFeed.build(activities: [], chapters: chapterInputs).unwritten
    }
}
