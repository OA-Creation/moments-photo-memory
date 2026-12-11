import MomentsCore
import SwiftUI

/// The Recent tab (mock-ups A1, A2, B4, C4, C5, N1):
/// - Stage 1: "What's new" (partner writes), "Not written yet" (shared chapters
///   waiting for memories), and the floating partner-arrival glass bar.
/// - Stage 2: people avatar strip below the title (hidden when empty), direct
///   iPhone Photos library grouped by day in 1-big + 2-small collages with `+N`
///   and writer dots, chapter glass chip navigation, "Write about this day…",
///   and the `.limited` / `.denied` Photos permission states.
///
/// Selection and grouping rules live in `MomentsCore` (`RecentFeed`,
/// `RecentStage2Feed`); this view only coordinates layout, navigation and
/// sheets.
struct RecentPage: View {
    @Environment(ChapterShelf.self) private var shelf
    @Environment(PhoneStatus.self) private var status
    @Environment(PhoneActions.self) private var actions
    @Environment(PhoneRouter.self) private var router
    @Environment(PhoneThumbnails.self) private var thumbnails
    @Environment(PhonePeople.self) private var people: PhonePeople?
    @Environment(\.recentPeople) private var injectedPeople
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(AuthorNames.partnerNameKey) private var storedPartnerName = ""

    @State private var knownPartnerMemoryIDs: Set<String>?
    @State private var partnerArrival: RecentPartnerArrival?
    @State private var photosController = RecentPhotosController()
    @State private var dayMemoryStore = RecentDayMemoryStore.liveOrInMemory()
    @State private var selectedPersonID: String?
    @State private var writingDayGroup: RecentDayGroup?
    @State private var writingLocalPhoto: RecentLocalPhoto?

    var body: some View {
        let shelfState: ChaptersShelfState = status.shelf(hasChapters: shelf.mayHoldChapters)
        let inputs = buildInputs()
        let feed: RecentFeed = RecentFeed.build(
            activities: inputs.activities,
            chapters: inputs.chapters,
            readIDs: dayMemoryStore.readIDs
        )
        let partnerName: String = AuthorNames.label(isOwn: false, myName: "", partnerName: storedPartnerName)
        let currentPartnerIDs: Set<String> = RecentFeed.partnerMemoryIDs(in: inputs.activities)
        let peopleModel: RecentPeopleStripModel = RecentPeopleStripModel.build(
            from: injectedPeople.isEmpty ? photosController.syntheticPeople : injectedPeople
        )
        let dayResult = buildDayGroups(
            chapterLookup: inputs.chapterByDayKey,
            libraryPhotoByLocalID: inputs.libraryPhotoByLocalID
        )
        let dayGroups: [RecentDayGroup] = dayResult.groups
        let videoPhotoIDs: Set<String> = dayResult.videoPhotoIDs

        ZStack(alignment: .bottom) {
            Paper.canvas.ignoresSafeArea()
            content(
                shelfState: shelfState,
                feed: feed,
                partnerName: partnerName,
                peopleModel: peopleModel,
                dayGroups: dayGroups,
                videoPhotoIDs: videoPhotoIDs
            )
            if let arrival = partnerArrival {
                RecentPartnerToastView(arrival: arrival, partnerName: partnerName) {
                    openArrival(arrival)
                }
                .padding(.horizontal, PhoneMetrics.screenInset)
                .padding(.bottom, 12)
                .transition(toastTransition)
            }
        }
        .foregroundStyle(Paper.ink)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if shelf.isBuilt, knownPartnerMemoryIDs == nil {
                knownPartnerMemoryIDs = currentPartnerIDs
            }
        }
        .onChange(of: shelf.isBuilt) { (_: Bool, built: Bool) in
            if built {
                recordOrDetectPartnerMemories(currentIDs: currentPartnerIDs, activities: inputs.activities)
            }
        }
        .onChange(of: currentPartnerIDs) { (_: Set<String>, updated: Set<String>) in
            guard shelf.isBuilt else { return }
            recordOrDetectPartnerMemories(currentIDs: updated, activities: inputs.activities)
        }
        .task {
            await photosController.startIfNeeded()
        }
        .onChange(of: scenePhase) { (_: ScenePhase, phase: ScenePhase) in
            if phase == .active {
                Task { await photosController.refreshFromForeground() }
            }
        }
        .task(id: partnerArrival) {
            guard partnerArrival != nil else { return }
            try? await Task.sleep(for: .seconds(RecentFeed.toastLifetime))
            guard !Task.isCancelled else { return }
            withAnimation(Motion.fadeOut) {
                partnerArrival = nil
            }
        }
        .sheet(item: $writingDayGroup) { (group: RecentDayGroup) in
            RecentWriteDaySheet(
                dayGroup: group,
                dayTitle: RecentDayDateFormat.title(for: group.date, calendar: calendar, locale: locale),
                initialText: dayMemoryStore.dayMemory(for: group.dayKey),
                photosController: photosController,
                videoPhotoIDs: videoPhotoIDs
            ) { (savedText: String) in
                dayMemoryStore.saveDayMemory(savedText, for: group.dayKey)
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(item: $writingLocalPhoto) { (photo: RecentLocalPhoto) in
            RecentLocalPhotoSheet(
                photo: photo,
                initialText: dayMemoryStore.localPhotoMemory(for: photo.id),
                photosController: photosController,
                isVideo: videoPhotoIDs.contains(photo.id)
            ) { (savedText: String) in
                dayMemoryStore.saveLocalPhotoMemory(savedText, for: photo.id)
            }
            .presentationDetents([.medium, .large])
        }
    }

    @ViewBuilder
    private func content(
        shelfState: ChaptersShelfState,
        feed: RecentFeed,
        partnerName: String,
        peopleModel: RecentPeopleStripModel,
        dayGroups: [RecentDayGroup],
        videoPhotoIDs: Set<String>
    ) -> some View {
        if photosController.isActive {
            stage2ScrollContent(
                shelfState: shelfState,
                feed: feed,
                partnerName: partnerName,
                peopleModel: peopleModel,
                dayGroups: dayGroups,
                videoPhotoIDs: videoPhotoIDs
            )
        } else {
            stage1Content(
                shelfState: shelfState,
                feed: feed,
                partnerName: partnerName,
                peopleModel: peopleModel
            )
        }
    }

    @ViewBuilder
    private func stage1Content(
        shelfState: ChaptersShelfState,
        feed: RecentFeed,
        partnerName: String,
        peopleModel: RecentPeopleStripModel
    ) -> some View {
        if shelfState == .noSharedChapters {
            NoSharedChaptersView()
        } else if !shelf.isBuilt {
            WaitingIndicator()
        } else if shelf.cards.isEmpty {
            VStack(spacing: 0) {
                Color.clear.frame(height: 0)
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        if shelfState == .joining {
                            JoiningBanner()
                        }
                        pageHeader
                        PaperEmptyState(
                            symbol: "clock",
                            title: String(localized: "No chapters yet")
                        )
                        .padding(.horizontal, PhoneMetrics.screenInset)
                        .accessibilityIdentifier("recent.empty")
                    }
                    .padding(.top, 12)
                    .padding(.bottom, 32)
                }
                .scrollDismissesKeyboard(.interactively)
                .clipped()
            }
        } else {
            ScrollViewReader { (proxy: ScrollViewProxy) in
                VStack(spacing: 0) {
                    Color.clear.frame(height: 0)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 24) {
                            if shelfState == .joining {
                                JoiningBanner()
                            }
                            pageHeader
                            peopleStrip(model: peopleModel)
                            if !feed.updates.isEmpty {
                                whatsNewSection(updates: feed.updates, partnerName: partnerName)
                            }
                            if !feed.unwritten.isEmpty {
                                unwrittenSection(chapters: feed.unwritten)
                            }
                        }
                        .padding(.top, 12)
                        .padding(.bottom, 32)
                        .id("recent.top")
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .clipped()
                }
                .onChange(of: selectedPersonID) {
                    withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                        proxy.scrollTo("recent.top", anchor: .top)
                    }
                }
            }
        }
    }

    private func stage2ScrollContent(
        shelfState: ChaptersShelfState,
        feed: RecentFeed,
        partnerName: String,
        peopleModel: RecentPeopleStripModel,
        dayGroups: [RecentDayGroup],
        videoPhotoIDs: Set<String>
    ) -> some View {
        ScrollViewReader { (proxy: ScrollViewProxy) in
            VStack(spacing: 0) {
                Color.clear.frame(height: 0)
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        if shelfState == .joining {
                            JoiningBanner()
                        }

                        VStack(alignment: .leading, spacing: 12) {
                            pageHeader
                            peopleStrip(model: peopleModel)
                        }

                        if photosController.authorization.showsLimitedNotice {
                            RecentPhotosLimitedBanner(
                                photoCount: photosController.assets.count,
                                onAllowAll: { photosController.openAppSettings() },
                                onChooseMore: { photosController.presentLimitedLibraryPicker() }
                            )
                            .padding(.horizontal, PhoneMetrics.screenInset)
                        }

                        if !feed.updates.isEmpty {
                            whatsNewSection(updates: feed.updates, partnerName: partnerName)
                        }
                        if !feed.unwritten.isEmpty {
                            unwrittenSection(chapters: feed.unwritten)
                        }

                        localPhotosSection(feed: feed, dayGroups: dayGroups, videoPhotoIDs: videoPhotoIDs)
                    }
                    .padding(.top, 12)
                    .padding(.bottom, 32)
                    .id("recent.top")
                }
                .scrollDismissesKeyboard(.interactively)
                .clipped()
            }
            .onChange(of: selectedPersonID) {
                withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                    proxy.scrollTo("recent.top", anchor: .top)
                }
            }
        }
    }

    @ViewBuilder
    private func localPhotosSection(
        feed: RecentFeed,
        dayGroups: [RecentDayGroup],
        videoPhotoIDs: Set<String>
    ) -> some View {
        if photosController.authorization.showsDeniedNotice {
            RecentPhotosDeniedView {
                photosController.openAppSettings()
            }
            .padding(.horizontal, PhoneMetrics.screenInset)
        } else if !dayGroups.isEmpty {
            LazyVStack(alignment: .leading, spacing: 20) {
                ForEach(dayGroups) { (group: RecentDayGroup) in
                    RecentDayCardView(
                        group: group,
                        dayTitle: RecentDayDateFormat.title(for: group.date, calendar: calendar, locale: locale),
                        photosController: photosController,
                        videoPhotoIDs: videoPhotoIDs,
                        onOpenPhoto: { openDayPhoto($0) },
                        onOpenChapter: { openChapter(id: $0) },
                        onWriteDay: { writingDayGroup = $0 }
                    )
                }
            }
            .padding(.horizontal, PhoneMetrics.screenInset)
            .accessibilityIdentifier("recent.days.list")
        } else if photosController.isLoading && !photosController.hasLoadedOnce {
            HStack {
                Spacer(minLength: 0)
                WaitingIndicator()
                Spacer(minLength: 0)
            }
            .padding(.vertical, 24)
        } else if feed.updates.isEmpty && feed.unwritten.isEmpty {
            PaperEmptyState(
                symbol: "photo",
                title: String(localized: "No photos yet")
            )
            .padding(.horizontal, PhoneMetrics.screenInset)
            .accessibilityIdentifier("recent.empty")
        }
    }

    @ViewBuilder
    private func peopleStrip(model: RecentPeopleStripModel) -> some View {
        if model.isVisible {
            RecentPeopleStripView(
                model: model,
                selectedPersonID: selectedPersonID,
                photosController: photosController,
                onSelectPerson: { (person: RecentPersonItem) in
                    withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                        selectedPersonID = selectedPersonID == person.id ? nil : person.id
                    }
                },
                onShowAll: {
                    if selectedPersonID != nil {
                        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                            selectedPersonID = nil
                        }
                    } else {
                        router.tab = .moments
                    }
                }
            )
        }
    }

    private var pageHeader: some View {
        Text("Recent")
            .font(PaperType.hero)
            .foregroundStyle(Paper.ink)
            .padding(.horizontal, PhoneMetrics.textInset)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("recent.title")
    }

    private func whatsNewSection(updates: [RecentUpdateRow], partnerName: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("What's new")
                .font(.footnote.weight(.medium))
                .foregroundStyle(Paper.muted)
                .padding(.horizontal, PhoneMetrics.textInset)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("recent.whatsNew.heading")

            VStack(spacing: 0) {
                ForEach(Array(updates.enumerated()), id: \.element.id) { (index: Int, row: RecentUpdateRow) in
                    if index > 0 {
                        Rectangle()
                            .fill(Paper.line)
                            .frame(height: 0.5)
                            .padding(.horizontal, 14)
                            .accessibilityHidden(true)
                    }
                    RecentUpdateRowView(row: row, partnerName: partnerName) {
                        openUpdate(row)
                    }
                }
            }
            .phoneCard(padding: 0)
            .padding(.horizontal, PhoneMetrics.screenInset)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("recent.whatsNew.card")
        }
    }

    private func unwrittenSection(chapters: [RecentUnwrittenChapter]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Not written yet")
                .font(.footnote.weight(.medium))
                .foregroundStyle(Paper.muted)
                .padding(.horizontal, PhoneMetrics.textInset)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("recent.unwritten.heading")

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
                    ForEach(chapters) { (chapter: RecentUnwrittenChapter) in
                        RecentUnwrittenCardView(chapter: chapter) {
                            router.recentPath.append(.photo(chapter.photoID, memoryID: nil))
                        }
                    }
                }
                .padding(.horizontal, PhoneMetrics.screenInset)
            }
        }
    }

    private var toastTransition: AnyTransition {
        if reduceMotion {
            return .opacity
        }
        return .scale(scale: MotionTiming.minimumEntryScale).combined(with: .opacity)
    }

    private func openUpdate(_ row: RecentUpdateRow) {
        dayMemoryStore.markRead(row.itemIDs)
        switch row {
        case .single(let item):
            router.recentPath.append(.photo(item.photoID, memoryID: item.memoryID))
        case .chapterSummary(let summary):
            router.recentPath.append(.chapter(summary.chapterID))
        }
    }

    private func openArrival(_ arrival: RecentPartnerArrival) {
        dayMemoryStore.markRead([arrival.memoryID])
        withAnimation(Motion.fadeOut) {
            partnerArrival = nil
        }
        router.recentPath.append(.photo(arrival.photoID, memoryID: arrival.memoryID))
    }

    private func openChapter(id chapterID: String) {
        router.recentPath.append(.chapter(chapterID))
    }

    private func openDayPhoto(_ photo: RecentLocalPhoto) {
        if let libraryPhotoID = photo.libraryPhotoID, shelf.photo(id: libraryPhotoID) != nil {
            router.recentPath.append(.photo(libraryPhotoID, memoryID: nil))
        } else {
            writingLocalPhoto = photo
        }
    }

    private func recordOrDetectPartnerMemories(currentIDs: Set<String>, activities: [RecentActivityInput]) {
        if knownPartnerMemoryIDs == nil {
            knownPartnerMemoryIDs = currentIDs
            return
        }
        let arrived: RecentPartnerArrival? = RecentFeed.detectNewPartnerMemories(
            previousIDs: knownPartnerMemoryIDs,
            current: activities
        )
        knownPartnerMemoryIDs = knownPartnerMemoryIDs?.union(currentIDs) ?? currentIDs
        if let arrived {
            let showAnimation: Animation = reduceMotion ? Motion.fadeIn : Animation.tempo(.glass)
            withAnimation(showAnimation) {
                partnerArrival = arrived
            }
        }
    }

    private func buildDayGroups(
        chapterLookup: [String: (id: String, name: String)],
        libraryPhotoByLocalID: [String: RecentLibraryPhotoLink]
    ) -> (groups: [RecentDayGroup], videoPhotoIDs: Set<String>) {
        guard photosController.isActive, photosController.authorization.canShowPhotos else {
            return ([], [])
        }
        _ = dayMemoryStore.revision
        var videoPhotoIDs: Set<String> = []
        let photos: [RecentLocalPhoto] = photosController.assets.map { (asset: RecentSystemAsset) -> RecentLocalPhoto in
            let dayKey: String? = asset.creationDate.map { RecentStage2Feed.dayKey(for: $0, calendar: calendar) }
            let shelfChapter: (id: String, name: String)? = dayKey.flatMap { chapterLookup[$0] }
            let matchedLibrary: RecentLibraryPhotoLink? = libraryPhotoByLocalID[asset.localIdentifier]
            let resolvedLibraryPhotoID: String? = asset.libraryPhotoID ?? matchedLibrary?.photoID
            let resolvedChapterID: String? = asset.chapterID ?? matchedLibrary?.chapterID ?? shelfChapter?.id
            let resolvedChapterName: String? = asset.chapterName ?? matchedLibrary?.chapterName ?? shelfChapter?.name

            let libraryPhoto: TimelineItemSnapshot? = resolvedLibraryPhotoID.flatMap { shelf.photo(id: $0) }
            let libraryMemories: [TimelineMemorySnippet] = libraryPhoto?.memories.filter { (memory: TimelineMemorySnippet) -> Bool in
                !memory.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            } ?? []
            let hasLibraryOwn: Bool = libraryMemories.contains(where: \.isOwn)
            let hasLibraryPartner: Bool = libraryMemories.contains { !$0.isOwn }
            let hasLocalOwn: Bool = !dayMemoryStore.localPhotoMemory(for: asset.id).isEmpty
            let mergedWriters: RecentPhotoWriter = RecentPhotoWriter.resolve(
                hasOwnMemory: hasLibraryOwn || hasLocalOwn || asset.writers == .me || asset.writers == .both,
                hasPartnerMemory: hasLibraryPartner || asset.writers == .partner || asset.writers == .both
            )
            let syncedPeople: Set<String> = resolvedLibraryPhotoID.map { people?.personIDs(forPhoto: $0) ?? [] } ?? []
            if asset.isVideo || matchedLibrary?.isVideo == true || libraryPhoto?.kindRaw == MediaKind.video.rawValue {
                videoPhotoIDs.insert(asset.id)
            }
            return RecentLocalPhoto(
                id: asset.id,
                localAssetID: asset.localIdentifier,
                libraryPhotoID: resolvedLibraryPhotoID,
                date: asset.creationDate,
                chapterID: resolvedChapterID,
                chapterName: resolvedChapterName,
                writers: mergedWriters,
                personIDs: asset.personIDs.union(syncedPeople)
            )
        }
        let groups: [RecentDayGroup] = RecentStage2Feed.groupByDay(
            photos: photos,
            dayMemories: dayMemoryStore.dayMemories,
            filterPersonID: selectedPersonID,
            calendar: calendar
        )
        return (groups, videoPhotoIDs)
    }

    private func buildInputs() -> (
        activities: [RecentActivityInput],
        chapters: [RecentChapterInput],
        chapterByDayKey: [String: (id: String, name: String)],
        libraryPhotoByLocalID: [String: RecentLibraryPhotoLink]
    ) {
        var activities: [RecentActivityInput] = []
        var chapters: [RecentChapterInput] = []
        var chapterByDayKey: [String: (id: String, name: String)] = [:]
        var libraryPhotoByLocalID: [String: RecentLibraryPhotoLink] = [:]
        let memoryDates: [String: Date] = actions.memoryUpdatedDates()
        let commentsByMemory: [String: [PhoneComment]] = actions.commentsByMemoryID()

        for card in shelf.cards {
            guard let chapter = shelf.chapter(id: card.id) else { continue }
            var photoInputs: [RecentPhotoInput] = []
            photoInputs.reserveCapacity(chapter.orderedItems.count)

            for photo in chapter.orderedItems {
                if let key = photo.dayKey, chapterByDayKey[key] == nil {
                    chapterByDayKey[key] = (id: chapter.id, name: chapter.name)
                }
                if let localID = thumbnails.source(for: photo.id)?.photosLocalIdentifier,
                   !localID.isEmpty,
                   libraryPhotoByLocalID[localID] == nil {
                    libraryPhotoByLocalID[localID] = RecentLibraryPhotoLink(
                        photoID: photo.id,
                        chapterID: chapter.id,
                        chapterName: chapter.name,
                        isVideo: photo.kindRaw == MediaKind.video.rawValue
                    )
                }
                let hasWritten: Bool = photo.memories.contains { (memory: TimelineMemorySnippet) -> Bool in
                    !memory.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
                photoInputs.append(RecentPhotoInput(id: photo.id, hasWrittenMemory: hasWritten))

                for memory in photo.memories {
                    let resolvedMemoryID: String = memory.memoryID.isEmpty ? memory.id : memory.memoryID
                    if !memory.isOwn {
                        let writtenAt: Date? = memory.memoryID.isEmpty ? nil : memoryDates[memory.memoryID]
                        activities.append(RecentActivityInput(
                            id: resolvedMemoryID,
                            kind: .memory,
                            isOwn: false,
                            chapterID: chapter.id,
                            chapterName: chapter.name,
                            photoID: photo.id,
                            memoryID: resolvedMemoryID,
                            text: memory.text,
                            writtenAt: writtenAt,
                            sortDate: photo.date ?? chapter.startDate
                        ))
                    }
                    guard !memory.memoryID.isEmpty else { continue }
                    let comments: [PhoneComment] = commentsByMemory[memory.memoryID] ?? []
                    activities.append(contentsOf: RecentPartnerCommentActivity.activities(
                        from: comments,
                        memoryID: memory.memoryID,
                        memoryIsOwn: memory.isOwn,
                        chapterID: chapter.id,
                        chapterName: chapter.name,
                        photoID: photo.id
                    ))
                }
            }

            chapters.append(RecentChapterInput(
                chapterID: chapter.id,
                chapterName: chapter.name,
                photos: photoInputs
            ))
        }

        return (activities, chapters, chapterByDayKey, libraryPhotoByLocalID)
    }
}

/// Synced library photo metadata keyed by Apple Photos `localIdentifier`,
/// linking local `Recent` assets to their `ChapterShelf` photo, chapter,
/// writers, people, and video type.
struct RecentLibraryPhotoLink: Equatable, Sendable {
    let photoID: String
    let chapterID: String
    let chapterName: String
    let isVideo: Bool
}

/// Pure selection of partner comments and nested replies for `Recent` "What's
/// new": walks `parentCommentID` ancestor chains so chained partner replies
/// under a thread involving the current user (or under an own memory) are never
/// silently dropped.
enum RecentPartnerCommentActivity {
    static func activities(
        from comments: [PhoneComment],
        memoryID: String,
        memoryIsOwn: Bool,
        chapterID: String,
        chapterName: String,
        photoID: String
    ) -> [RecentActivityInput] {
        guard !comments.isEmpty else { return [] }
        let byID: [String: PhoneComment] = Dictionary(
            comments.map { ($0.id, $0) },
            uniquingKeysWith: { (first: PhoneComment, _: PhoneComment) -> PhoneComment in first }
        )

        func hasOwnAncestor(startingFrom parentID: String) -> Bool {
            var currentID: String? = parentID
            var seen: Set<String> = []
            while let id = currentID, seen.insert(id).inserted, let ancestor = byID[id] {
                if ancestor.isOwn {
                    return true
                }
                currentID = ancestor.parentCommentID
            }
            return false
        }

        var result: [RecentActivityInput] = []
        for comment in comments where !comment.isOwn {
            if let parentID = comment.parentCommentID {
                guard memoryIsOwn || hasOwnAncestor(startingFrom: parentID) else { continue }
                result.append(RecentActivityInput(
                    id: comment.id,
                    kind: .reply,
                    isOwn: false,
                    chapterID: chapterID,
                    chapterName: chapterName,
                    photoID: photoID,
                    memoryID: memoryID,
                    text: comment.text,
                    writtenAt: comment.createdAt,
                    sortDate: comment.createdAt
                ))
            } else if memoryIsOwn {
                result.append(RecentActivityInput(
                    id: comment.id,
                    kind: .comment,
                    isOwn: false,
                    chapterID: chapterID,
                    chapterName: chapterName,
                    photoID: photoID,
                    memoryID: memoryID,
                    text: comment.text,
                    writtenAt: comment.createdAt,
                    sortDate: comment.createdAt
                ))
            }
        }
        return result
    }
}
