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
    var ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    var onImportHeldBatches: () -> Void = {}
    var onDiscardHeldBatches: (Set<String>) -> Void = { _ in }
    @Environment(PhoneRouter.self) private var router

    var body: some View {
        if ritualsEnabled {
            PhoneRecentRitualsHost(onOpenChapter: { router.recentPath.append(.chapter($0)) }) { overlay in
                RecentPageContent(ritualOverlay: overlay, onImportHeldBatches: onImportHeldBatches, onDiscardHeldBatches: onDiscardHeldBatches)
            }
        } else {
            RecentPageContent(ritualOverlay: nil, onImportHeldBatches: onImportHeldBatches, onDiscardHeldBatches: onDiscardHeldBatches)
        }
    }
}

private struct RecentPageContent: View {
    let ritualOverlay: PhoneRecentRitualOverlay?
    let onImportHeldBatches: () -> Void
    let onDiscardHeldBatches: (Set<String>) -> Void
    @Environment(ChapterShelf.self) private var shelf
    @Environment(PhoneStatus.self) private var status
    @Environment(PhoneActions.self) private var actions
    @Environment(ShareExtensionInbox.self) private var shareInbox: ShareExtensionInbox?
    @Environment(PhoneRouter.self) private var router
    @Environment(PhoneThumbnails.self) private var thumbnails
    @Environment(PhonePeople.self) private var people: PhonePeople?
    @Environment(PhoneDailyStore.self) private var daily
    @Environment(\.recentPeople) private var injectedPeople
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AppStorage(AuthorNames.myNameKey) private var storedMyName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var storedPartnerName = ""

    @State private var photosController = RecentPhotosController()
    @State private var dayMemoryStore = RecentDayMemoryStore.liveOrInMemory()
    @State private var todayDismissStore = RecentTodayCardDismissStore.liveOrInMemory()
    @State private var todayClockTick = 0
    @State private var derivedCache = RecentPageDerivedCache<
        RecentInputsSnapshot,
        RecentFeed,
        RecentDayGroupsSnapshot,
        [RecentSystemAsset]
    >()
    @State private var selectedPersonID: String?
    @State private var isShowingPeopleFilter = false
    /// The people panel's content plus its bar, so the sheet fits the row.
    @State private var peopleFilterHeight: CGFloat = 200
    @State private var pendingPeopleFilterDestination: PeopleFilterDestination?
    @State private var writingDayGroup: RecentDayGroup?
    @State private var writingDayMemory = EditedCollectionMemory()
    @State private var browsingDayGroup: RecentDayGroup?
    @State private var pendingDaySheetPhoto: RecentLocalPhoto?
    @State private var confirmsHeldDiscard = false
    @State private var heldBatchIDsAwaitingDiscard: Set<String> = []

    private enum PeopleFilterDestination {
        case momentsPeople
        case personBindings
    }

    var body: some View {
        let shelfState: ChaptersShelfState = status.shelf(hasChapters: shelf.mayHoldChapters)
        let inputsKey = RecentPageInputsCacheKey(
            shelfRevision: shelf.revision,
            cardCount: shelf.cards.count,
            activityVersion: actions.recentActivityVersion,
            mediaIndexVersion: actions.mediaIndexVersion,
            partnerBindingCount: PartnerAssetBindingStore.shared.savedBindingCount()
        )
        let inputsResult: (value: RecentInputsSnapshot, version: Int) = derivedCache.inputs(for: inputsKey) {
            buildInputs()
        }
        let inputs: RecentInputsSnapshot = inputsResult.value
        let feedKey = RecentPageFeedCacheKey(
            inputsVersion: inputsResult.version,
            dayMemoryStoreRevision: dayMemoryStore.revision,
            readStateVersion: actions.recentReadStateVersion
        )
        let feed: RecentFeed = derivedCache.feed(for: feedKey) {
            let mergedReadIDs: Set<String> = dayMemoryStore.readIDs.union(actions.syncedReadActivityIDs())
            return RecentFeed.build(
                activities: inputs.activities,
                chapters: inputs.chapters,
                readIDs: mergedReadIDs
            )
        }
        let myName = AuthorNames.label(isOwn: true, myName: storedMyName, partnerName: "")
        let partnerName = AuthorNames.label(isOwn: false, myName: "", partnerName: storedPartnerName)
        let _ = todayClockTick
        let onThisDayNow = Self.onThisDayReferenceDate(calendar: calendar)
        let todaySlot = OnThisDayPicker.selectCard(
            candidates: inputs.onThisDayCandidates, now: onThisDayNow, calendar: calendar,
            favoritePhotoIDs: actions.favoritePhotoIDs(), dismissedDayKey: todayDismissStore.dismissedDayKey,
            isFiltered: selectedPersonID != nil
        ).map { RecentTodaySlot(selection: $0, now: onThisDayNow, myName: myName, partnerName: partnerName) }
        let peopleModel: RecentPeopleStripModel = RecentPeopleStripModel.build(
            from: injectedPeople.isEmpty ? photosController.syntheticPeople : injectedPeople
        )
        let dayGroupsKey = RecentPageDayGroupsCacheKey<[RecentSystemAsset]>(
            inputsVersion: inputsResult.version,
            isActive: photosController.isActive,
            authorization: photosController.authorization,
            assetsKey: photosController.assets,
            dayMemoryStoreRevision: dayMemoryStore.revision,
            dayDraftVersion: actions.recentDayDraftVersion,
            peopleRevision: people?.revision ?? 0,
            selectedPersonID: selectedPersonID,
            calendarKey: MomentsGridCalendarKey(calendar)
        )
        let dayResult: RecentDayGroupsSnapshot = derivedCache.dayGroups(for: dayGroupsKey) {
            buildDayGroups(
                chapterLookup: inputs.chapterByDayKey,
                libraryPhotoByLocalID: inputs.libraryPhotoByLocalID,
                libraryPhotoByCloudID: inputs.libraryPhotoByCloudID
            )
        }
        let dayGroups: [RecentDayGroup] = dayResult.groups
        let videoPhotoIDs: Set<String> = dayResult.videoPhotoIDs
        let videoDurationsByPhotoID: [String: Double] = dayResult.videoDurationsByPhotoID
        let livePhotoIDs: Set<String> = dayResult.livePhotoIDs

        content(
            shelfState: shelfState,
            feed: feed,
            partnerName: partnerName,
            todaySlot: todaySlot,
            dayGroups: dayGroups,
            videoPhotoIDs: videoPhotoIDs,
            videoDurationsByPhotoID: videoDurationsByPhotoID,
            livePhotoIDs: livePhotoIDs
        )
        .foregroundStyle(Paper.ink)
        .navigationTitle("Recent")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            if peopleModel.isVisible {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        isShowingPeopleFilter = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "line.3.horizontal.decrease")
                                .accessibilityHidden(true)
                            Text(filterButtonTitle)
                                .monospacedDigit()
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(selectedPersonID == nil ? Paper.ink : Paper.accent)
                    }
                    .accessibilityLabel(filterButtonTitle)
                    .accessibilityValue(peopleModel.visiblePeople.first { $0.id == selectedPersonID }?.name ?? "")
                    .accessibilityIdentifier("recent.people.filter.open")
                }
            }
            if let ritualOverlay {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button(String(localized: "Time Capsules", table: "Recent"), systemImage: "envelope", action: ritualOverlay.onOpenCapsuleList)
                            .accessibilityIdentifier("recent.more.capsules")
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .accessibilityLabel("More")
                    .accessibilityIdentifier("recent.more")
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if let inbox = shareInbox, !inbox.heldBatchIDs.isEmpty {
                heldShareBanner
                    .padding(.horizontal, PhoneMetrics.screenInset)
                    .padding(.top, 6)
                    .padding(.bottom, 4)
            }
        }
        .confirmationDialog(
            String(localized: "Discard these photos?", table: "Recent"),
            isPresented: $confirmsHeldDiscard,
            titleVisibility: .visible
        ) {
            Button(String(localized: "Discard held photos", table: "Recent"), role: .destructive) {
                onDiscardHeldBatches(heldBatchIDsAwaitingDiscard)
                heldBatchIDsAwaitingDiscard = []
            }
            Button(String(localized: "Keep these photos", table: "Recent"), role: .cancel) {
                heldBatchIDsAwaitingDiscard = []
            }
        } message: {
            Text(String(localized: "Only photos that have not been imported will be removed.", table: "Recent"))
        }
        .task {
            dayMemoryStore.forgetCopies(of: actions.savedRecentDayMemories())
            await photosController.prepareIfNeeded()
        }
        .task(id: "\(shelf.revision)|\(photosController.assets.count)") {
            let graduated: [String] = actions.reconcilePendingRecentDrafts(
                localToCloudID: photosController.localToCloudIdentifiers
            )
            if !graduated.isEmpty {
                let graduatedSet = Set(graduated)
                for asset in photosController.assets {
                    if let matched = inputs.libraryPhotoByLocalID[asset.localIdentifier]
                        ?? asset.cloudIdentifier.flatMap({ inputs.libraryPhotoByCloudID[$0] }),
                       graduatedSet.contains(matched.photoID) {
                        dayMemoryStore.saveLocalPhotoMemory("", for: asset.id)
                    }
                }
            }
        }
        .onChange(of: scenePhase) { (_: ScenePhase, phase: ScenePhase) in
            if phase == .active {
                todayClockTick &+= 1
                Task { await photosController.refreshFromForeground() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            todayClockTick &+= 1
        }
        .sheet(item: $writingDayGroup) { (group: RecentDayGroup) in
            let syncedDay: String = actions.typedDayMemory(for: group.dayKey)?.text ?? ""
            let initialDayText: String = syncedDay.isEmpty
                ? dayMemoryStore.dayMemory(for: group.dayKey)
                : syncedDay
            RecentWriteDaySheet(
                dayGroup: group,
                dayTitle: RecentDayDateFormat.title(for: group.date, calendar: calendar, locale: locale),
                initialText: initialDayText,
                photosController: photosController,
                videoPhotoIDs: videoPhotoIDs
            ) { (savedText: String) in
                // Only here while it can't be saved.
                let isSaved: Bool = actions.saveRecentDayMemory(savedText, for: group.dayKey, edited: writingDayMemory)
                dayMemoryStore.saveDayMemory(isSaved ? "" : savedText, for: group.dayKey, source: writingDayMemory.sourceNoteID)
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(item: $browsingDayGroup, onDismiss: {
            if let pending = pendingDaySheetPhoto {
                pendingDaySheetPhoto = nil
                openDayPhoto(
                    pending,
                    in: dayGroups,
                    videoPhotoIDs: videoPhotoIDs,
                    videoDurationsByPhotoID: videoDurationsByPhotoID,
                    livePhotoIDs: livePhotoIDs
                )
            }
        }) { (group: RecentDayGroup) in
            RecentDayAllPhotosSheet(
                dayGroup: group,
                dayTitle: RecentDayDateFormat.title(for: group.date, calendar: calendar, locale: locale),
                photosController: photosController,
                videoPhotoIDs: videoPhotoIDs,
                videoDurationsByPhotoID: videoDurationsByPhotoID,
                livePhotoIDs: livePhotoIDs
            ) { (selected: RecentLocalPhoto) in
                pendingDaySheetPhoto = selected
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $isShowingPeopleFilter, onDismiss: openPendingPeopleFilterDestination) {
            peopleFilterSheet(model: peopleModel)
        }
    }

    private var heldShareBanner: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(String(localized: "These photos haven't been imported yet", table: "Recent"))
                .font(PaperType.heading)
                .foregroundStyle(Paper.ink)
                .accessibilityIdentifier("recent.heldShare.title")
            HStack(spacing: 10) {
                PhoneActionButton(String(localized: "Import", table: "Recent"), kind: .prominent, size: .large, action: onImportHeldBatches)
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("recent.heldShare.import")
                PhoneActionButton(String(localized: "Discard held photos", table: "Recent"), kind: .plain, size: .large) {
                    heldBatchIDsAwaitingDiscard = shareInbox?.heldBatchIDs ?? []
                    confirmsHeldDiscard = true
                }
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("recent.heldShare.discard")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .phoneCard(padding: 14)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recent.heldShare.banner")
    }

    @ViewBuilder
    private func content(
        shelfState: ChaptersShelfState,
        feed: RecentFeed,
        partnerName: String,
        todaySlot: RecentTodaySlot?,
        dayGroups: [RecentDayGroup],
        videoPhotoIDs: Set<String>,
        videoDurationsByPhotoID: [String: Double],
        livePhotoIDs: Set<String>
    ) -> some View {
        if photosController.isActive {
            stage2ScrollContent(
                shelfState: shelfState,
                feed: feed,
                partnerName: partnerName,
                todaySlot: todaySlot,
                dayGroups: dayGroups,
                videoPhotoIDs: videoPhotoIDs,
                videoDurationsByPhotoID: videoDurationsByPhotoID,
                livePhotoIDs: livePhotoIDs
            )
        } else {
            stage1Content(
                shelfState: shelfState,
                feed: feed,
                partnerName: partnerName,
                todaySlot: todaySlot
            )
        }
    }

    @ViewBuilder
    private func stage1Content(
        shelfState: ChaptersShelfState,
        feed: RecentFeed,
        partnerName: String,
        todaySlot: RecentTodaySlot?
    ) -> some View {
        if shelfState == .noSharedChapters {
            NoSharedChaptersView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Paper.canvas.ignoresSafeArea())
        } else if !shelf.isBuilt {
            WaitingIndicator()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Paper.canvas.ignoresSafeArea())
        } else if shelf.cards.isEmpty {
            let todayKind = activeTodayCardKind(todaySlot: todaySlot)
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if shelfState == .joining {
                        JoiningBanner()
                    }
                    ritualOverlay?.daysCapsuleView()
                    ritualOverlay?.todayCardView(kind: todayKind, reduceMotion: reduceMotion)
                    dailyPreviewSection(partnerName: partnerName)
                    let hasRitualContent = todayKind != nil
                    if (!daily.isDailyCirclesEnabled || daily.moments.isEmpty) && !hasRitualContent {
                        PaperEmptyState(
                            symbol: "clock",
                            title: String(localized: "No chapters yet")
                        )
                        .padding(.horizontal, PhoneMetrics.screenInset)
                        .accessibilityIdentifier("recent.empty")
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
            .scrollDismissesKeyboard(.interactively)
            .phoneTabBarScrollTracking(for: .recent)
            .background(Paper.canvas.ignoresSafeArea())
        } else {
            let todayKind = activeTodayCardKind(todaySlot: todaySlot)
            ScrollViewReader { (proxy: ScrollViewProxy) in
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        if shelfState == .joining {
                            JoiningBanner()
                        }
                        ritualOverlay?.daysCapsuleView()
                        ritualOverlay?.todayCardView(kind: todayKind, reduceMotion: reduceMotion)
                        dailyPreviewSection(partnerName: partnerName)
                        if todayKind == .onThisDay {
                            todayCardSlot(todaySlot)
                        }
                        if !feed.updates.isEmpty {
                            whatsNewSection(updates: feed.updates, partnerName: partnerName)
                        }
                        if !feed.unwritten.isEmpty {
                            unwrittenSection(chapters: feed.unwritten)
                        }
                    }
                    .padding(.top, 8)
                    .padding(.bottom, 32)
                    .id("recent.top")
                }
                .scrollDismissesKeyboard(.interactively)
                .phoneTabBarScrollTracking(for: .recent)
                .background(Paper.canvas.ignoresSafeArea())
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
        todaySlot: RecentTodaySlot?,
        dayGroups: [RecentDayGroup],
        videoPhotoIDs: Set<String>,
        videoDurationsByPhotoID: [String: Double],
        livePhotoIDs: Set<String>
    ) -> some View {
        let todayKind = activeTodayCardKind(todaySlot: todaySlot)
        let hasTodayCard = todayKind != nil
        return ScrollViewReader { (proxy: ScrollViewProxy) in
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if shelfState == .joining {
                        JoiningBanner()
                    }
                    ritualOverlay?.daysCapsuleView()
                    ritualOverlay?.todayCardView(kind: todayKind, reduceMotion: reduceMotion)

                    dailyPreviewSection(partnerName: partnerName)
                    if todayKind == .onThisDay {
                        todayCardSlot(todaySlot)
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

                    localPhotosSection(
                        feed: feed,
                        hasTodayCard: hasTodayCard,
                        dayGroups: dayGroups,
                        videoPhotoIDs: videoPhotoIDs,
                        videoDurationsByPhotoID: videoDurationsByPhotoID,
                        livePhotoIDs: livePhotoIDs
                    )
                }
                .padding(.top, 8)
                .padding(.bottom, 32)
                .id("recent.top")
            }
            .scrollDismissesKeyboard(.interactively)
            .phoneTabBarScrollTracking(for: .recent)
            .background(Paper.canvas.ignoresSafeArea())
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
        hasTodayCard: Bool,
        dayGroups: [RecentDayGroup],
        videoPhotoIDs: Set<String>,
        videoDurationsByPhotoID: [String: Double],
        livePhotoIDs: Set<String>
    ) -> some View {
        if photosController.authorization.showsSoftPrompt {
            RecentPhotosSoftPromptView(
                isRequesting: photosController.isRequestingAuthorization
            ) {
                Task { await photosController.requestAuthorizationAndLoad() }
            }
            .padding(.horizontal, PhoneMetrics.screenInset)
        } else if photosController.authorization.showsDeniedNotice {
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
                        videoDurationsByPhotoID: videoDurationsByPhotoID,
                        livePhotoIDs: livePhotoIDs,
                        onOpenPhoto: {
                            openDayPhoto(
                                $0,
                                in: dayGroups,
                                videoPhotoIDs: videoPhotoIDs,
                                videoDurationsByPhotoID: videoDurationsByPhotoID,
                                livePhotoIDs: livePhotoIDs
                            )
                        },
                        onOpenChapter: { openChapter(id: $0) },
                        onWriteDay: { (group: RecentDayGroup) in
                            writingDayMemory = dayMemoryStore.edited(for: group.dayKey, saved: actions.editedDayMemory(for: group.dayKey))
                            writingDayGroup = group
                        },
                        onOpenDayGrid: { browsingDayGroup = $0 }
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
        } else if feed.updates.isEmpty && feed.unwritten.isEmpty && !hasTodayCard {
            PaperEmptyState(
                symbol: "photo",
                title: String(localized: "No photos yet")
            )
            .padding(.horizontal, PhoneMetrics.screenInset)
            .accessibilityIdentifier("recent.empty")
        }
    }

    private func peopleFilterSheet(model: RecentPeopleStripModel) -> some View {
        PhoneNavigationSheet {
            PhoneSheetPage {
                RecentPeopleStripView(
                    model: model,
                    selectedPersonID: selectedPersonID,
                    photosController: photosController,
                    bindingMenu: makePersonBindingMenuState(),
                    horizontalInset: 0,
                    onSelectPerson: { (person: RecentPersonItem) in
                        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                            selectedPersonID = selectedPersonID == person.id ? nil : person.id
                        }
                        isShowingPeopleFilter = false
                    },
                    onShowAll: {
                        if selectedPersonID != nil {
                            withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                                selectedPersonID = nil
                            }
                            isShowingPeopleFilter = false
                        } else {
                            pendingPeopleFilterDestination = .momentsPeople
                            isShowingPeopleFilter = false
                        }
                    }
                )
            }
            .scrollBounceBehavior(.basedOnSize)
            .onScrollGeometryChange(for: CGFloat.self) { (geometry: ScrollGeometry) -> CGFloat in
                (geometry.contentInsets.top + geometry.contentSize.height).rounded(.up)
            } action: { _, height in
                peopleFilterHeight = height
            }
            .navigationTitle(Text("People"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) {
                        isShowingPeopleFilter = false
                    }
                    .accessibilityIdentifier("recent.people.filter.close")
                }
            }
        }
        .presentationDetents(
            dynamicTypeSize.isAccessibilitySize
                ? [.height(peopleFilterHeight), .large]
                : [.height(peopleFilterHeight)]
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recent.people.filter.sheet")
    }

    private var filterButtonTitle: String {
        guard selectedPersonID != nil else { return String(localized: "Filter") }
        return String(localized: "Filter (\(1))")
    }

    private func activeTodayCardKind(todaySlot: RecentTodaySlot?) -> TodayCardKind? {
        guard let overlay = ritualOverlay else { return todaySlot != nil ? .onThisDay : nil }
        return TodayCardPolicy.select(
            inputs: TodayCardInputs(hasDueCapsule: overlay.dueCapsule != nil, hasAnniversaryToday: overlay.anniversaryToday != nil, hasOnThisDay: todaySlot != nil, isFiltered: selectedPersonID != nil),
            now: todaySlot?.now ?? .now, calendar: calendar, dismissedKinds: overlay.dismissedRitualKinds
        )
    }

    private func makePersonBindingMenuState() -> RecentPersonBindingMenuState? {
        guard daily.isBindingsAvailable else { return nil }
        _ = daily.bindingsRevision
        let entries = people?.people ?? []
        let summaries = entries.map { PersonBindingPersonSummary(id: $0.id, name: $0.name, relation: $0.relation, photoCount: $0.photoCount) }
        let relationByID = Dictionary(
            entries.compactMap { e in e.relation.map { (e.id, $0) } },
            uniquingKeysWith: { first, _ in first }
        )
        let targets = PersonBindingListModel.build(
            people: summaries, circles: daily.bindingCircles, bindings: daily.personBindings
        ).targetOptions
        return RecentPersonBindingMenuState(
            targets: targets,
            currentBinding: { daily.binding(for: $0) },
            canBind: { PersonBindingListModel.canBind(personID: $0, in: summaries) },
            canToggleAutoSend: { PersonBindingListModel.canToggleAutoSend(for: daily.binding(for: $0), relation: relationByID[$0]) },
            targetDisplayName: { target in
                switch target {
                case .partner: String(localized: "Us two", table: "Recent")
                case .circle(let id): daily.circleName(for: id) ?? String(localized: "Circle", table: "Settings")
                }
            },
            onBind: { personID, target in
                let relation = relationByID[personID]
                let keepAuto = (daily.binding(for: personID)?.autoSend ?? false)
                    && PersonRecipientBindings.canEnableAutoSend(relation: relation, target: target)
                _ = try? daily.setPersonBinding(for: personID, target: target, autoSend: keepAuto, relation: relation)
            },
            onToggleAutoSend: { _ = try? daily.setPartnerAutoSend($1, for: $0, relation: relationByID[$0]) },
            onUnbind: { _ = daily.removePersonBinding(for: $0) },
            onManageBindings: {
                pendingPeopleFilterDestination = .personBindings
                isShowingPeopleFilter = false
            }
        )
    }

    private func openPendingPeopleFilterDestination() {
        guard let destination = pendingPeopleFilterDestination else { return }
        pendingPeopleFilterDestination = nil
        switch destination {
        case .momentsPeople:
            router.showMomentsPeopleFilter()
        case .personBindings:
            router.showPersonBindingsSettings()
        }
    }

    @ViewBuilder
    private func todayCardSlot(_ slot: RecentTodaySlot?) -> some View {
        if let slot {
            RecentOnThisDayCardView(
                selection: slot.selection,
                myName: slot.myName,
                partnerName: slot.partnerName,
                onOpenHighlight: { router.recentPath.append(.photo($0.photoID, memoryID: nil)) },
                onDismiss: {
                    withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                        todayDismissStore.dismissToday(now: slot.now, calendar: calendar)
                    }
                }
            )
            .padding(.horizontal, PhoneMetrics.screenInset)
            .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: MotionTiming.minimumEntryScale)))
        }
    }

    private static func onThisDayReferenceDate(calendar: Calendar) -> Date {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let index = args.firstIndex(of: "-MomentsPhoneOnThisDayDate"),
           index + 1 < args.count,
           let override = OnThisDayPicker.referenceDate(fromDayKey: args[index + 1], calendar: calendar) {
            return override
        }
        #endif
        return .now
    }

    private var recentTranslationGlossary: TranslationGlossary {
        people?.translationGlossary(
            myName: storedMyName,
            partnerName: storedPartnerName
        ) ?? PhoneTranslationGlossary.make(people: [], myName: storedMyName, partnerName: storedPartnerName)
    }

    @ViewBuilder
    private func dailyPreviewSection(partnerName: String) -> some View {
        let previewMoments = daily.previewMoments()
        if daily.isDailyCirclesEnabled && !previewMoments.isEmpty {
            let myName = AuthorNames.label(isOwn: true, myName: storedMyName, partnerName: storedPartnerName)
            RecentDailyPreviewSectionView(
                preview: daily.preview,
                moments: previewMoments,
                myName: myName,
                partnerName: partnerName,
                glossary: recentTranslationGlossary,
                onOpenAll: {
                    router.recentPath.append(.dailyFeed(momentID: nil))
                },
                onOpenMoment: { moment in
                    daily.markMomentRead(moment.id)
                    router.recentPath.append(.dailyFeed(momentID: moment.id))
                }
            )
        }
    }

    private func whatsNewSection(updates: [RecentUpdateRow], partnerName: String) -> some View {
        let translationGlossary: TranslationGlossary = recentTranslationGlossary
        let sharedChapterIDs = Set(shelf.cards.filter(\.isShared).map(\.id))

        return VStack(alignment: .leading, spacing: 10) {
            Text("What's new")
                .font(.footnote.weight(.medium))
                .foregroundStyle(Paper.muted)
                .padding(.horizontal, PhoneMetrics.textInset)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("recent.whatsNew.heading")

            LazyVStack(spacing: 0) {
                ForEach(Array(updates.enumerated()), id: \.element.id) { (index: Int, row: RecentUpdateRow) in
                    if index > 0 {
                        Rectangle()
                            .fill(Paper.line)
                            .frame(height: 0.5)
                            .padding(.horizontal, 14)
                            .accessibilityHidden(true)
                    }
                    let isPartnerChapter: Bool = {
                        switch row {
                        case .single:
                            return false
                        case .chapterSummary(let summary):
                            return actions.isChapterNamedByPartner(
                                summary.chapterID,
                                isShared: sharedChapterIDs.contains(summary.chapterID),
                                isShareOwner: status.isShareOwner
                            )
                        }
                    }()
                    RecentUpdateRowView(
                        row: row,
                        partnerName: partnerName,
                        glossary: translationGlossary,
                        isPartnerNamedChapter: isPartnerChapter
                    ) {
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
        let translationGlossary: TranslationGlossary = recentTranslationGlossary
        let sharedChapterIDs = Set(shelf.cards.filter(\.isShared).map(\.id))

        return VStack(alignment: .leading, spacing: 10) {
            Text("Not written yet")
                .font(.footnote.weight(.medium))
                .foregroundStyle(Paper.muted)
                .padding(.horizontal, PhoneMetrics.textInset)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("recent.unwritten.heading")

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
                    ForEach(chapters) { (chapter: RecentUnwrittenChapter) in
                        let isPartnerChapter: Bool = actions.isChapterNamedByPartner(
                            chapter.chapterID,
                            isShared: sharedChapterIDs.contains(chapter.chapterID),
                            isShareOwner: status.isShareOwner
                        )
                        RecentUnwrittenCardView(
                            chapter: chapter,
                            glossary: translationGlossary,
                            isPartnerNamedChapter: isPartnerChapter
                        ) {
                            router.recentPath.append(.photo(chapter.photoID, memoryID: nil, opensForWriting: true))
                        }
                    }
                }
                .padding(.horizontal, PhoneMetrics.screenInset)
            }
        }
    }

    private func openUpdate(_ row: RecentUpdateRow) {
        dayMemoryStore.markRead(row.itemIDs)
        actions.markRecentActivitiesRead(row.itemIDs)
        switch row {
        case .single(let item):
            router.recentPath.append(.photo(item.photoID, memoryID: item.isMasked ? nil : item.memoryID))
        case .chapterSummary(let summary):
            router.recentPath.append(.chapter(summary.chapterID))
        }
    }

    private func openChapter(id chapterID: String) {
        router.recentPath.append(.chapter(chapterID))
    }

    private func openDayPhoto(
        _ photo: RecentLocalPhoto,
        in dayGroups: [RecentDayGroup],
        videoPhotoIDs: Set<String>,
        videoDurationsByPhotoID: [String: Double],
        livePhotoIDs: Set<String>
    ) {
        var ordered: [RecentLocalPhoto] = dayGroups.flatMap(\.photos)
        if !ordered.contains(where: { $0.id == photo.id }) {
            ordered.insert(photo, at: 0)
        }
        let deck = PhoneRecentPhotoDeck(
            photos: ordered,
            videoPhotoIDs: videoPhotoIDs,
            videoDurationsByPhotoID: videoDurationsByPhotoID,
            livePhotoIDs: livePhotoIDs,
            photosController: photosController,
            dayMemoryStore: dayMemoryStore,
            actions: actions
        )
        router.openRecentLocalPhoto(photo.id, deck: deck)
    }

    private func buildDayGroups(
        chapterLookup: [String: (id: String, name: String)],
        libraryPhotoByLocalID: [String: RecentLibraryPhotoLink],
        libraryPhotoByCloudID: [String: RecentLibraryPhotoLink]
    ) -> RecentDayGroupsSnapshot {
        guard photosController.isActive, photosController.authorization.canShowPhotos else {
            return RecentDayGroupsSnapshot(groups: [], videoPhotoIDs: [], videoDurationsByPhotoID: [:], livePhotoIDs: [])
        }
        _ = dayMemoryStore.revision
        let syncedDayMemories: [String: String] = actions.recentDayMemories()
        var mergedDayMemories: [String: String] = dayMemoryStore.dayMemories
        for (dayKey, text) in syncedDayMemories where !text.isEmpty {
            mergedDayMemories[dayKey] = text
        }

        var videoPhotoIDs: Set<String> = []
        var videoDurationsByPhotoID: [String: Double] = [:]
        var livePhotoIDs: Set<String> = []

        let photos: [RecentLocalPhoto] = photosController.assets.map { (asset: RecentSystemAsset) -> RecentLocalPhoto in
            let dayKey: String? = asset.creationDate.map { RecentStage2Feed.dayKey(for: $0, calendar: calendar) }
            let shelfChapter: (id: String, name: String)? = dayKey.flatMap { chapterLookup[$0] }
            let matchedLibrary: RecentLibraryPhotoLink? = libraryPhotoByLocalID[asset.localIdentifier]
                ?? asset.cloudIdentifier.flatMap { libraryPhotoByCloudID[$0] }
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
                || !actions.recentLocalPhotoDraft(forCloudIdentifier: asset.cloudIdentifier).isEmpty
            let mergedWriters: RecentPhotoWriter = RecentPhotoWriter.resolve(
                hasOwnMemory: hasLibraryOwn || hasLocalOwn || asset.writers == .me || asset.writers == .both,
                hasPartnerMemory: hasLibraryPartner || asset.writers == .partner || asset.writers == .both
            )
            let syncedPeople: Set<String> = resolvedLibraryPhotoID.map { people?.personIDs(forPhoto: $0) ?? [] } ?? []
            let isVideo: Bool = asset.isVideo || matchedLibrary?.isVideo == true || libraryPhoto?.kindRaw == MediaKind.video.rawValue
            if isVideo {
                videoPhotoIDs.insert(asset.id)
                if let duration = asset.duration ?? matchedLibrary?.duration, duration > 0 {
                    videoDurationsByPhotoID[asset.id] = duration
                }
            }
            if asset.isLivePhoto || matchedLibrary?.isLivePhoto == true || libraryPhoto?.kindRaw == MediaKind.live.rawValue {
                livePhotoIDs.insert(asset.id)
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
            dayMemories: mergedDayMemories,
            filterPersonID: selectedPersonID,
            calendar: calendar
        )
        return RecentDayGroupsSnapshot(
            groups: groups,
            videoPhotoIDs: videoPhotoIDs,
            videoDurationsByPhotoID: videoDurationsByPhotoID,
            livePhotoIDs: livePhotoIDs
        )
    }

    private func buildInputs() -> RecentInputsSnapshot {
        #if DEBUG
        let probeStarted: CFTimeInterval = CACurrentMediaTime()
        defer { RecentInputsProbe.note(milliseconds: (CACurrentMediaTime() - probeStarted) * 1_000) }
        #endif
        var activities: [RecentActivityInput] = []
        var chapters: [RecentChapterInput] = []
        var onThisDayCandidates: [OnThisDayPicker.Candidate] = []
        var chapterByDayKey: [String: (id: String, name: String)] = [:]
        var libraryPhotoByLocalID: [String: RecentLibraryPhotoLink] = [:]
        var libraryPhotoByCloudID: [String: RecentLibraryPhotoLink] = [:]
        let memoryDates: [String: Date] = actions.memoryUpdatedDates()
        let commentsByMemory: [String: [PhoneComment]] = actions.commentsByMemoryID()
        let voicesByPhoto: [String: [PhoneActions.PhoneVoiceRecord]] = actions.voiceRecordsByPhotoID()
        let voiceEnabled: Bool = actions.isVoiceMemoriesEnabled
        let mediaIndex: PhoneRecentMediaIndex = actions.recentMediaIndex()
        var localIDsByMediaID: [String: [String]] = [:]
        localIDsByMediaID.reserveCapacity(mediaIndex.mediaIDByLocalID.count)
        for (localID, mediaID) in mediaIndex.mediaIDByLocalID where !localID.isEmpty {
            localIDsByMediaID[mediaID, default: []].append(localID)
        }

        var chapterByPhotoID: [String: (id: String, name: String)] = [:]
        for card in shelf.cards {
            guard let chapter = shelf.chapter(id: card.id) else { continue }
            var photoInputs: [RecentPhotoInput] = []
            photoInputs.reserveCapacity(chapter.orderedItems.count)

            for photo in chapter.orderedItems {
                if chapterByPhotoID[photo.id] == nil {
                    chapterByPhotoID[photo.id] = (id: chapter.id, name: chapter.name)
                }
                if let key = photo.dayKey, chapterByDayKey[key] == nil {
                    chapterByDayKey[key] = (id: chapter.id, name: chapter.name)
                }
                let badge: PhoneMediaBadge? = mediaIndex.badgesByMediaID[photo.id]
                let link = RecentLibraryPhotoLink(
                    photoID: photo.id,
                    chapterID: chapter.id,
                    chapterName: chapter.name,
                    isVideo: photo.kindRaw == MediaKind.video.rawValue || badge?.isVideo == true,
                    duration: badge?.duration,
                    isLivePhoto: photo.kindRaw == MediaKind.live.rawValue || badge?.isLivePhoto == true
                )
                for candidateID in shelf.foldedPhotoIDs(for: photo.id) {
                    if let localIDs = localIDsByMediaID[candidateID] {
                        for localID in localIDs where libraryPhotoByLocalID[localID] == nil {
                            libraryPhotoByLocalID[localID] = link
                        }
                    }
                    if let boundLocalID = PartnerAssetBindingStore.shared.localIdentifier(for: candidateID),
                       !boundLocalID.isEmpty,
                       libraryPhotoByLocalID[boundLocalID] == nil {
                        libraryPhotoByLocalID[boundLocalID] = link
                    }
                }
                let hasWritten: Bool = photo.memories.contains { (memory: TimelineMemorySnippet) -> Bool in
                    !memory.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
                photoInputs.append(RecentPhotoInput(id: photo.id, hasWrittenMemory: hasWritten))
                onThisDayCandidates.append(OnThisDayPicker.Candidate(
                    photoID: photo.id, chapterID: chapter.id, chapterName: chapter.name, placeName: photo.placeHint,
                    captureDate: photo.date, localDayKey: photo.dayKey,
                    memoryLines: PhoneRecentBlindBoxSupport.onThisDayMemoryLines(for: photo)
                ))

                activities.append(contentsOf: PhoneRecentBlindBoxSupport.partnerActivities(
                    for: photo,
                    chapterID: chapter.id,
                    chapterName: chapter.name,
                    chapterStartDate: chapter.startDate,
                    memoryDates: memoryDates,
                    commentsByMemory: commentsByMemory,
                    voicesByPhotoID: voicesByPhoto,
                    voiceMemoriesEnabled: voiceEnabled
                ))
            }

            chapters.append(RecentChapterInput(
                chapterID: chapter.id,
                chapterName: chapter.name,
                photos: photoInputs
            ))
        }

        for (localID, mediaID) in mediaIndex.mediaIDByLocalID where libraryPhotoByLocalID[localID] == nil {
            let canonicalID: String = shelf.primaryPhotoID(for: mediaID)
            let chapterInfo = chapterByPhotoID[canonicalID] ?? chapterByPhotoID[mediaID]
            let badge = mediaIndex.badgesByMediaID[canonicalID] ?? mediaIndex.badgesByMediaID[mediaID]
            libraryPhotoByLocalID[localID] = RecentLibraryPhotoLink(
                photoID: canonicalID,
                chapterID: chapterInfo?.id,
                chapterName: chapterInfo?.name,
                isVideo: badge?.isVideo ?? false,
                duration: badge?.duration,
                isLivePhoto: badge?.isLivePhoto ?? false
            )
        }
        for (cloudID, mediaID) in mediaIndex.mediaIDByCloudID where libraryPhotoByCloudID[cloudID] == nil {
            let canonicalID: String = shelf.primaryPhotoID(for: mediaID)
            let chapterInfo = chapterByPhotoID[canonicalID] ?? chapterByPhotoID[mediaID]
            let badge = mediaIndex.badgesByMediaID[canonicalID] ?? mediaIndex.badgesByMediaID[mediaID]
            libraryPhotoByCloudID[cloudID] = RecentLibraryPhotoLink(
                photoID: canonicalID,
                chapterID: chapterInfo?.id,
                chapterName: chapterInfo?.name,
                isVideo: badge?.isVideo ?? false,
                duration: badge?.duration,
                isLivePhoto: badge?.isLivePhoto ?? false
            )
        }

        return RecentInputsSnapshot(
            activities: activities,
            chapters: chapters,
            onThisDayCandidates: onThisDayCandidates,
            chapterByDayKey: chapterByDayKey,
            libraryPhotoByLocalID: libraryPhotoByLocalID,
            libraryPhotoByCloudID: libraryPhotoByCloudID
        )
    }
}

private struct RecentTodaySlot {
    let selection: OnThisDayPicker.Selection; let now: Date; let myName: String; let partnerName: String
}

#if DEBUG
/// How often Recent went over the whole library, and how long each pass held
/// the main thread, for `PhonePerfI123Tests`.
@MainActor
enum RecentInputsProbe {
    private(set) static var milliseconds: [Double] = []
    static func note(milliseconds value: Double) { milliseconds.append(value) }
    static func reset() { milliseconds = [] }
}
#endif

/// Cached output of `RecentPage.buildInputs()` held in `RecentPageDerivedCache`.
private struct RecentInputsSnapshot {
    let activities: [RecentActivityInput]
    let chapters: [RecentChapterInput]
    let onThisDayCandidates: [OnThisDayPicker.Candidate]
    let chapterByDayKey: [String: (id: String, name: String)]
    let libraryPhotoByLocalID: [String: RecentLibraryPhotoLink]
    let libraryPhotoByCloudID: [String: RecentLibraryPhotoLink]
}

/// Cached output of `RecentPage.buildDayGroups(...)` held in `RecentPageDerivedCache`.
private struct RecentDayGroupsSnapshot {
    let groups: [RecentDayGroup]
    let videoPhotoIDs: Set<String>
    let videoDurationsByPhotoID: [String: Double]
    let livePhotoIDs: Set<String>
}

/// Synced library photo metadata keyed by Apple Photos `localIdentifier` or
/// `cloudIdentifier`, linking local `Recent` assets to their `ChapterShelf`
/// photo, chapter, writers, people, video duration, and Live Photo flag.
struct RecentLibraryPhotoLink: Equatable, Sendable {
    let photoID: String
    let chapterID: String?
    let chapterName: String?
    let isVideo: Bool
    var duration: Double? = nil
    var isLivePhoto: Bool = false
}

/// Shared blind-box helpers for Recent ("What's new" & "On This Day") and
/// `PhoneRootView`'s all-tab partner arrival tracker (`MemoryDisplaySurface.recentFeed`).
enum PhoneRecentBlindBoxSupport {
    static func onThisDayMemoryLines(
        for photo: TimelineItemSnapshot,
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> [OnThisDayPicker.MemoryLine] {
        photo.memories.map { (snippet: TimelineMemorySnippet) -> OnThisDayPicker.MemoryLine in
            let masked = photo.isMasked(snippet, surface: .recentFeed, enabled: ritualsEnabled)
            return OnThisDayPicker.MemoryLine(
                text: masked ? BlindBoxVisibility.sealedPartnerPlaceholder : snippet.text,
                isOwn: snippet.isOwn,
                isMasked: masked
            )
        }
    }

    static func partnerActivities(
        for photo: TimelineItemSnapshot,
        chapterID: String,
        chapterName: String,
        chapterStartDate: Date?,
        memoryDates: [String: Date],
        commentsByMemory: [String: [PhoneComment]],
        voicesByPhotoID: [String: [PhoneActions.PhoneVoiceRecord]] = [:],
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled,
        voiceMemoriesEnabled: Bool = VoiceMemoriesFlag.isEnabled
    ) -> [RecentActivityInput] {
        var activities: [RecentActivityInput] = []
        var photoHasMaskedPartnerMemory = false
        for memory in photo.memories {
            let masked = photo.isMasked(memory, surface: .recentFeed, enabled: ritualsEnabled)
            if !memory.isOwn && masked { photoHasMaskedPartnerMemory = true }
            let resolvedMemoryID: String = memory.memoryID.isEmpty ? memory.id : memory.memoryID
            if !memory.isOwn {
                let writtenAt: Date? = memory.memoryID.isEmpty ? nil : memoryDates[memory.memoryID]
                activities.append(RecentActivityInput(
                    id: resolvedMemoryID,
                    kind: .memory,
                    isOwn: false,
                    chapterID: chapterID,
                    chapterName: chapterName,
                    photoID: photo.id,
                    memoryID: resolvedMemoryID,
                    text: masked ? BlindBoxVisibility.sealedPartnerPlaceholder : memory.text,
                    writtenAt: writtenAt,
                    sortDate: photo.date ?? chapterStartDate,
                    isMasked: masked
                ))
            }
            if masked { continue }
            guard !memory.memoryID.isEmpty else { continue }
            let comments: [PhoneComment] = commentsByMemory[memory.memoryID] ?? []
            activities.append(contentsOf: RecentPartnerCommentActivity.activities(
                from: comments,
                memoryID: memory.memoryID,
                memoryIsOwn: memory.isOwn,
                chapterID: chapterID,
                chapterName: chapterName,
                photoID: photo.id
            ))
        }
        if voiceMemoriesEnabled {
            for voice in (voicesByPhotoID[photo.id] ?? []) where !voice.isOwn {
                activities.append(RecentActivityInput(
                    id: "voice-\(voice.id)",
                    kind: .voiceMemory,
                    isOwn: false,
                    chapterID: chapterID,
                    chapterName: chapterName,
                    photoID: photo.id,
                    memoryID: "",
                    text: photoHasMaskedPartnerMemory ? BlindBoxVisibility.sealedPartnerPlaceholder : (voice.transcript ?? ""),
                    writtenAt: voice.createdAt,
                    sortDate: photo.date ?? chapterStartDate,
                    isMasked: photoHasMaskedPartnerMemory,
                    voiceDurationSeconds: photoHasMaskedPartnerMemory ? nil : voice.durationSeconds
                ))
            }
        }
        return activities
    }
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
