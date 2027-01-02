import MomentsCore
import SwiftUI

/// The app's root: opening, the store that could not open, or the session.
struct PhoneRootView: View {
    let app: PhoneApp
    @State private var failureDiagnostics: StoreFailureDiagnostics?

    var body: some View {
        switch app.state {
        case .opening:
            WaitingIndicator()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Paper.canvas.ignoresSafeArea())
        case .failed:
            PaperEmptyState(
                symbol: "externaldrive.badge.exclamationmark",
                title: String(localized: "Moments store unavailable"),
                message: String(localized: "Moments could not open its local store. Your existing data was left untouched.")
            ) {
                VStack(spacing: 10) {
                    PhoneActionButton("Try Again", kind: .prominent, size: .large) {
                        Task { await app.reopenIfFailed() }
                    }
                    .accessibilityIdentifier("store.failed.retry")

                    PhoneActionButton("Send Diagnostics…", kind: .plain, size: .large) {
                        let report = PhoneDiagnosticsReportBuilder.build(
                            facts: SyncStatusFacts(account: .checking),
                            cards: [],
                            isOwner: false,
                            lastSync: nil,
                            isSyncing: false,
                            lastSyncError: app.lastOpenErrorCode,
                            lastSharingError: nil
                        )
                        failureDiagnostics = StoreFailureDiagnostics(report: report)
                    }
                    .accessibilityIdentifier("store.failed.diagnostics")
                }
                .padding(.top, 8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Paper.canvas.ignoresSafeArea())
            .sheet(item: $failureDiagnostics) { (shown: StoreFailureDiagnostics) in
                PhoneSendDiagnosticsSheet(report: shown.report)
            }
        case .open(let session):
            PhoneSessionView(session: session, router: app.router)
                .environment(session.shelf)
                .environment(session.status)
                .environment(session.thumbnails)
                .environment(session.actions)
                .environment(session.people)
                .environment(session.daily)
                .environment(session.exportService)
                .environment(session.shareInbox)
                .environment(\.recentPeople, session.people.recentPeople)
                .environment(\.writingSupplementary) { (photoID: String) in
                    session.actions.writingSupplementary(for: photoID)
                }
                .environment(\.translationCoordinator, session.translationCoordinator)
                .environment(\.openTranslationAISettings) {
                    app.router.showSettings()
                }
                .environment(app.router)
                .translationSessionHost(session.translationSessionHost)
                .foregroundStyle(Paper.ink)
                .tint(Paper.accent)
        }
    }
}

/// The first screen or the three ways into the app from the approved
/// mock-up (12-03, section 1), by how iCloud stands (`PhoneStatus.entry`);
/// the notices over every page; and the settings sheet. Every page is
/// pushed from here (`PhoneRoute`), so links land in one place
/// (`PhoneRouter`). Recent is U5, Chapters U1, Moments is the all-photos grid.
private struct PhoneSessionView: View {
    let session: PhoneSession
    @Bindable var router: PhoneRouter
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(AuthorNames.partnerNameKey) private var storedPartnerName = ""
    @AppStorage(AuthorNames.myNameKey) private var storedMyName = ""
    @Namespace private var chapterZoomNamespace

    @State private var knownPartnerActivityIDs: Set<String>?
    @State private var partnerToast: PhonePartnerToastPresentation?
    @State private var tabBarMinimizeController = PhoneTabBarMinimizeController()
    @State private var photoZoomRegistry = PhonePhotoZoomSourceRegistry()
    @State private var routeFreezeToken: TransitionFreezeGate.Token?
    @State private var routeFreezeTask: Task<Void, Never>?
    #if DEBUG
    @State private var didOpenLaunchYearRecapPDF = false
    #endif

    var body: some View {
        Group {
            switch session.status.entry {
            case .checking:
                WaitingIndicator()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Paper.canvas.ignoresSafeArea())
            case .signInToICloud:
                WelcomePage()
            case .app:
                tabs
            }
        }
        // Builds the chapters again whenever the library moves, then opens
        // a link that was waiting for them.
        .background {
            Color.clear
                .task(id: session.shelf.buildKey) {
                    session.syncSharedChapterIDs()
                    await session.shelf.refresh()
                    session.noteChaptersLoaded()
                    router.retryPending(in: session.shelf, dailyCirclesEnabled: session.daily.isDailyCirclesEnabled)
                    checkForNewPartnerActivity()
                    #if DEBUG
                    session.offerDebugUnsentReply()
                    NotificationRound.startIfAsked(session.container)
                    if !didOpenLaunchYearRecapPDF,
                       ProcessInfo.processInfo.arguments.contains("-MomentsPhoneYearRecapPDF"),
                       router.yearRecapPDFRequest == nil,
                       let latestYear = session.exportService.availableRecapYears().first {
                        didOpenLaunchYearRecapPDF = true
                        let years = session.exportService.availableRecapYears()
                        let covers = Set(session.shelf.cards.compactMap { session.shelf.resolvedCoverPhotoID(for: $0.id) ?? session.shelf.chapter(id: $0.id)?.cover?.id })
                        router.showYearRecapPDF(initialYear: latestYear, availableYears: years, coverIDs: covers)
                    }
                    #endif
                }
                .task(id: session.people.buildKey) {
                    session.people.refreshIfNeeded()
                }
                .onChange(of: session.actions.commentsRevision) { (_: Int, _: Int) in
                    checkForNewPartnerActivity()
                }
                .onChange(of: session.actions.voiceRevision) { (_: Int, _: Int) in
                    if session.actions.isVoiceMemoriesEnabled {
                        checkForNewPartnerActivity()
                    }
                }
                .onChange(of: session.shelf.revision) { (_: Int, _: Int) in
                    checkForNewPartnerActivity()
                    session.daily.refresh()
                    session.publishShareInboxContext()
                }
                .onChange(of: session.store.dailyMomentRevision) { (_: Int, _: Int) in
                    session.daily.refresh()
                }
                .onChange(of: session.status.sharedTripIDs) { (_: Set<String>, _: Set<String>) in
                    session.syncSharedChapterIDs()
                }
                .onChange(of: session.status.connection) { (_: PhoneStatus.Connection, _: PhoneStatus.Connection) in
                    session.refreshHeldShareBatches()
                }
                .onChange(of: session.sharing?.phase) { (_: SharingController.Phase?, _: SharingController.Phase?) in
                    session.syncSharedChapterIDs()
                    session.publishShareInboxContext()
                }
                // A friend's link: the Chapters page opens the join page.
                .onChange(of: FriendChaptersHost.shared.openedLink, initial: true) { (_: FriendChapterLink?, link: FriendChapterLink?) in
                    if link != nil { router.showChaptersForJoining() }
                }
                .onChange(of: session.sharing?.isOwnZoneActive) { (_: Bool?, active: Bool?) in
                    if active == true {
                        session.thumbnails.retryMissingSyncedPreviews()
                    }
                }
                .onChange(of: session.status.combinedLastSync) { (_: Date?, _: Date?) in
                    session.thumbnails.retryMissingSyncedPreviews()
                    session.daily.refresh()
                }
                .onChange(of: session.status.facts.isOnline) { (_: Bool, isOnline: Bool) in
                    if isOnline {
                        session.thumbnails.retryMissingSyncedPreviews()
                    }
                }
        }
        .task(id: partnerToast) {
            guard partnerToast != nil else { return }
            try? await Task.sleep(for: .seconds(RecentFeed.toastLifetime))
            guard !Task.isCancelled else { return }
            withAnimation(Motion.fadeOut) {
                partnerToast = nil
            }
        }
        .sheet(isPresented: rootSettingsSheetBinding) {
            SettingsPage(partnerFace: session.people.partnerAvatarImage())
        }
        .sheet(item: $router.yearRecapPDFRequest) { (request: PhoneRouter.YearRecapPDFRequest) in
            PhoneYearRecapPDFSheet(
                initialYear: request.initialYear,
                availableYears: request.availableYears,
                coverIDs: request.coverIDs
            )
            .presentationDetents([.fraction(0.75), .large])
        }
        .unsentReplySheet(session) { momentsZoomPhotoRoute == nil }
        .onChange(of: storedPartnerName) { (_: String, _: String) in
            session.publishShareInboxContext()
        }
        // Not at a launch the system makes in the background.
        .task(id: scenePhase == .active) {
            if scenePhase == .active { session.actions.readWordsOfLastLaunch() }
        }
        // Back from Settings, a sign-in made there shows without a relaunch.
        .onChange(of: scenePhase) { (_: ScenePhase, phase: ScenePhase) in
            if phase == .active {
                session.askAgain()
                session.refreshHeldShareBatches()
                Task { await session.drainShareInbox() }
            }
        }
        // Freeze secondary decodes & fetches across route pushes for the exact
        // `MotionStep.open` duration on phone (240ms) and explicitly release
        // the token when settled or popped so high-res loads never stall.
        .onChange(of: router.recentPath.count) { (old: Int, new: Int) in
            handleRoutePathCountChange(old: old, new: new)
        }
        .onChange(of: router.chaptersPath.count) { (old: Int, new: Int) in
            handleRoutePathCountChange(old: old, new: new)
        }
        .onChange(of: router.momentsPath.count) { (old: Int, new: Int) in
            if new > old && !isMomentsRootPhotoRoute {
                beginRoutePushFreeze()
            } else if new < old {
                endRoutePushFreeze()
            }
        }
        .onChange(of: session.daily.quickSend?.activeUndoBanner?.draftID) { (_: String?, draftID: String?) in
            if draftID == nil {
                router.clearUndoRecentLocalDeck()
            }
        }
        .onDisappear {
            endRoutePushFreeze()
        }
        // The first shared chapter on show asks to send notifications.
        .task(id: asksForNotifications) {
            if asksForNotifications { await session.askForNotificationsIfUndecided() }
        }
    }

    private var asksForNotifications: Bool {
        scenePhase == .active && PhoneStatusRule.asksForNotifications(session.status.facts, hasChapters: !session.shelf.cards.isEmpty)
    }

    private func handleRoutePathCountChange(old: Int, new: Int) {
        if new > old {
            beginRoutePushFreeze()
        } else if new < old {
            endRoutePushFreeze()
        }
    }

    private func beginRoutePushFreeze() {
        endRoutePushFreeze()
        guard let duration = PhoneRoutePushFreezePolicy.freezeDuration(reduceMotion: reduceMotion) else {
            return
        }
        let token = TransitionFreezeGate.shared.begin(maxDuration: duration)
        routeFreezeToken = token
        routeFreezeTask = Task { @MainActor in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            if routeFreezeToken == token {
                routeFreezeToken = nil
                routeFreezeTask = nil
                TransitionFreezeGate.shared.end(token)
            }
        }
    }

    private func endRoutePushFreeze() {
        routeFreezeTask?.cancel()
        routeFreezeTask = nil
        if let token = routeFreezeToken {
            routeFreezeToken = nil
            TransitionFreezeGate.shared.end(token)
        }
    }

    private var toastTransition: AnyTransition {
        if reduceMotion {
            return .opacity
        }
        return .scale(scale: MotionTiming.minimumEntryScale).combined(with: .opacity)
    }

    /// True whenever `router.momentsPath` holds a single direct photo route
    /// from the Moments grid, regardless of the active tab, so switching tabs
    /// (for example via a deep link) never leaks a modal `.zoom` photo onto
    /// the underlying `NavigationStack`.
    private var isMomentsRootPhotoRoute: Bool {
        guard router.momentsPath.count == 1,
              case .photo = router.momentsPath[0] else {
            return false
        }
        return true
    }

    private var momentsZoomPhotoRoute: PhonePhotoZoomRoute? {
        guard router.tab == .moments,
              router.momentsPath.count == 1,
              case .photo(let photoID, let memoryID, _) = router.momentsPath[0] else {
            return nil
        }
        return PhonePhotoZoomRoute(photoID: photoID, memoryID: memoryID)
    }

    private var rootSettingsSheetBinding: Binding<Bool> {
        Binding(
            get: { router.isShowingSettings && momentsZoomPhotoRoute == nil },
            set: { router.isShowingSettings = $0 }
        )
    }

    private var momentsNavigationStackPath: Binding<[PhoneRoute]> {
        Binding(
            get: { isMomentsRootPhotoRoute ? [] : router.momentsPath },
            set: { (updated: [PhoneRoute]) in
                if isMomentsRootPhotoRoute && updated.isEmpty {
                    return
                }
                router.momentsPath = updated
            }
        )
    }

    private var isMomentsSelectionActive: Bool {
        router.tab == .moments && router.isSelectingMoments
    }

    private var isActiveRouteHidingTabBar: Bool {
        !router.isAtRoot || isMomentsSelectionActive
    }

    private var tabs: some View {
        let partnerName: String = AuthorNames.label(isOwn: false, myName: "", partnerName: storedPartnerName)
        let _ = session.people.revision
        let selfFace: Image? = session.people.selfAvatarImage()
        let partnerFace: Image? = session.people.partnerAvatarImage()
        let bottomInset: CGFloat = max(
            PhonePartnerToastLayout.bottomClearance(tabBarHidden: isActiveRouteHidingTabBar),
            isMomentsSelectionActive ? MomentsSelectionBar.reservedHeight : 0
        )

        return TabView(selection: $router.tab) {
            ForEach(PhoneTab.allCases) { (entry: PhoneTab) in
                Tab(entry.title, systemImage: entry.symbol, value: entry) {
                    NavigationStack(path: path(of: entry)) {
                        root(of: entry)
                            .phoneLargeTitleNavigationBar()
                            .phoneSidewaysSwipeGuard(isEnabled: !(entry == .moments && router.isSelectingMoments))
                            .safeAreaInset(edge: .top, spacing: 0) {
                                if path(of: entry).wrappedValue.isEmpty {
                                    StatusLayer(topPadding: 8, bottomPadding: 4)
                                }
                            }
                            .navigationDestination(for: PhoneRoute.self) { (route: PhoneRoute) in
                                destination(route, in: entry)
                            }
                            .toolbar {
                                if !(entry == .moments && router.isSelectingMoments) {
                                    ToolbarItem(placement: .topBarLeading) {
                                        Button {
                                            router.showSettings()
                                        } label: {
                                            Image(systemName: "gearshape")
                                        }
                                        .accessibilityLabel(Text("Settings"))
                                        .accessibilityIdentifier("settings.open")
                                    }
                                }
                            }
                    }
                    .background(Paper.canvas.ignoresSafeArea())
                    .phoneNativeTabInteractiveSwipe(
                        isAtRoot: {
                            router.isAtRoot(of: router.tab)
                                && !router.isShowingSettings
                                && !(router.tab == .moments && router.isSelectingMoments)
                        },
                        onTabCommitted: { (index: Int) in
                            let allTabs: [PhoneTab] = PhoneTab.allCases
                            guard allTabs.indices.contains(index) else { return }
                            let target: PhoneTab = allTabs[index]
                            if router.tab != target {
                                router.tab = target
                            }
                        },
                        minimizeController: tabBarMinimizeController
                    )
                }
                .accessibilityIdentifier(entry.identifier)
            }
        }
        .phoneTabBar()
        .environment(tabBarMinimizeController)
        .onAppear {
            tabBarMinimizeController.setActiveTab(router.tab)
        }
        .onChange(of: router.tab) { (_: PhoneTab, newTab: PhoneTab) in
            tabBarMinimizeController.setActiveTab(newTab)
            if newTab != .moments && router.isSelectingMoments {
                router.isSelectingMoments = false
            }
        }
        .overlay(alignment: .bottom) {
            ZStack {
                if let failed = failedDailySend {
                    FailedSendNotice(
                        words: failed.draft.remarkText,
                        canSendAgain: session.daily.quickSend?.canSendAgain(failed.draft, hasPartnerShare: hasPartnerShare) == true,
                        onSendAgain: { sendDailyAgain(failed.draft) },
                        onClose: { session.daily.quickSend?.dismissFailedSend(draftID: failed.id) }
                    )
                    .id(failed.id)
                    .padding(.horizontal, PhoneMetrics.screenInset)
                    .padding(.bottom, bottomInset)
                    .transition(toastTransition)
                }
            }
            .animation(reduceMotion ? Motion.fadeIn : Animation.tempo(.glass), value: failedDailySend?.id)
        }
        .overlay(alignment: .bottom) {
            if session.daily.isDailyCirclesEnabled, let undoBanner = session.daily.quickSend?.activeUndoBanner {
                UndoSendBanner(
                    state: undoBanner,
                    avatars: PhoneDailyUndoBannerAvatars.resolve(
                        for: undoBanner,
                        selfFace: selfFace,
                        partnerFace: partnerFace
                    )
                ) {
                    handleUndoDailySend()
                }
                .padding(.horizontal, PhoneMetrics.screenInset)
                .padding(.bottom, bottomInset)
                .transition(toastTransition)
            } else if let toast = partnerToast {
                RecentPartnerToastView(
                    arrival: toast.arrival,
                    partnerName: partnerName,
                    partnerFace: partnerFace,
                    activityKind: toast.kind
                ) {
                    openPartnerToast(toast)
                }
                .padding(.horizontal, PhoneMetrics.screenInset)
                .padding(.bottom, bottomInset)
                .transition(toastTransition)
            }
        }
        .background {
            PhonePhotoZoomPresenter(
                route: momentsZoomPhotoRoute,
                registry: photoZoomRegistry,
                aspectRatioProvider: { photoID in
                    session.thumbnails.displayAspectRatio(
                        for: photoID,
                        shelfAspectRatio: session.shelf.aspectRatio(for: photoID)
                    )
                },
                makeContent: { route, zoomSession in
                    AnyView(
                        WritingPage(
                            photoID: route.photoID,
                            memoryID: route.memoryID,
                            zoomSession: zoomSession
                        )
                        .overlay(alignment: .top) {
                            StatusLayer(topPadding: PhoneMetrics.control + 12)
                        }
                        .sheet(isPresented: $router.isShowingSettings) {
                            SettingsPage(partnerFace: session.people.partnerAvatarImage())
                        }
                        // The photo covers the root view, which cannot present over it.
                        .unsentReplySheet(session) { momentsZoomPhotoRoute != nil }
                        .environment(session.shelf)
                        .environment(session.status)
                        .environment(session.thumbnails)
                        .environment(session.actions)
                        .environment(session.people)
                        .environment(session.daily)
                        .environment(session.exportService)
                        .environment(\.recentPeople, session.people.recentPeople)
                        .environment(\.writingSupplementary) { (photoID: String) in
                            session.actions.writingSupplementary(for: photoID)
                        }
                        .environment(\.translationCoordinator, session.translationCoordinator)
                        .environment(\.openTranslationAISettings) {
                            router.showSettings()
                        }
                        .environment(router)
                        .foregroundStyle(Paper.ink)
                        .tint(Paper.accent)
                    )
                },
                onDismissed: { dismissed in
                    if router.momentsPath == [.photo(dismissed.photoID, memoryID: dismissed.memoryID)] {
                        router.momentsPath = []
                    }
                }
            )
        }
        .background(Paper.canvas.ignoresSafeArea())
        .foregroundStyle(Paper.ink)
    }

    private func path(of tab: PhoneTab) -> Binding<[PhoneRoute]> {
        switch tab {
        case .recent: $router.recentPath
        case .chapters: $router.chaptersPath
        case .moments: momentsNavigationStackPath
        }
    }

    private func checkForNewPartnerActivity() {
        guard session.shelf.isBuilt else { return }
        let activities: [RecentActivityInput] = PhonePartnerActivityTracker.partnerActivities(
            shelf: session.shelf,
            actions: session.actions
        )
        let currentIDs: Set<String> = PhonePartnerActivityTracker.partnerActivityIDs(in: activities)
        if knownPartnerActivityIDs == nil {
            knownPartnerActivityIDs = currentIDs
            return
        }
        let detected: PhonePartnerToastPresentation? = PhonePartnerActivityTracker.detectNewPartnerActivity(
            previousIDs: knownPartnerActivityIDs,
            current: activities
        )
        knownPartnerActivityIDs = knownPartnerActivityIDs?.union(currentIDs) ?? currentIDs
        guard let detected else { return }
        guard !PhonePartnerActivityTracker.isViewingPhoto(detected.arrival.photoID, on: router) else { return }
        let showAnimation: Animation = reduceMotion ? Motion.fadeIn : Animation.tempo(.glass)
        withAnimation(showAnimation) {
            partnerToast = detected
        }
    }

    private func handleUndoDailySend() {
        guard let restored = session.daily.quickSend?.undoActiveSend() else { return }
        PhoneDailyUndoRestorer.restore(
            restored: restored,
            shelf: session.shelf,
            router: router
        )
    }

    private var hasPartnerShare: Bool {
        session.status.facts.sharing == .joined || session.status.facts.sharing == .invited
    }

    /// The newest daily send that did not go out. It waits while another bar has
    /// the place, and while a photo is open: its page gives the words back itself.
    /// Never on show for another iCloud account than the one that sent it.
    private var failedDailySend: DailySendItem? {
        guard session.daily.isDailyCirclesEnabled, !session.daily.isLockedForForeignAccount,
              let quickSend = session.daily.quickSend, quickSend.activeUndoBanner == nil, partnerToast == nil else { return nil }
        switch router.rootPath.last {
        case .photo, .recentLocalPhoto: return nil
        case .chapter, .friendChapter, .dailyFeed, nil: return quickSend.failedSends.last
        }
    }

    private func sendDailyAgain(_ draft: DailySendDraft) {
        session.daily.quickSend?.sendAgain(
            draftID: draft.id,
            imageSource: .photo(
                of: draft, container: session.container, thumbnails: session.thumbnails, shelf: session.shelf
            ),
            hasPartnerShare: hasPartnerShare,
            myInitial: String(storedMyName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)),
            partnerInitial: String(storedPartnerName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1))
        )
    }

    private func openPartnerToast(_ toast: PhonePartnerToastPresentation) {
        session.actions.markRecentActivitiesRead(toast.activityIDs)
        withAnimation(Motion.fadeOut) {
            partnerToast = nil
        }
        PhonePartnerActivityTracker.navigate(to: toast, on: router)
    }

    @ViewBuilder
    private func root(of tab: PhoneTab) -> some View {
        switch tab {
        case .recent:
            RecentPage(
                onImportHeldBatches: { Task { await session.importHeldShareBatches() } },
                onDiscardHeldBatches: { session.discardHeldShareBatches(ids: $0) }
            )
        case .chapters:
            ChaptersPage()
                .environment(\.chapterZoomNamespace, chapterZoomNamespace)
        case .moments:
            MomentsPage()
                .environment(\.phonePhotoZoomRegistry, photoZoomRegistry)
        }
    }

    @ViewBuilder
    private func destination(_ route: PhoneRoute, in tab: PhoneTab) -> some View {
        Group {
            switch route {
            case .chapter(let chapterID, let searchQuery):
                if tab == .chapters {
                    ChapterReadPage(chapterID: chapterID, initialSearchQuery: searchQuery)
                        .navigationTransition(.zoom(sourceID: chapterID, in: chapterZoomNamespace))
                        .phoneInteractivePopEnabled()
                        .phoneSidewaysSwipeGuard()
                } else {
                    ChapterReadPage(chapterID: chapterID, initialSearchQuery: searchQuery)
                        .phoneInteractivePopEnabled()
                        .phoneSidewaysSwipeGuard()
                }
            case .photo(let photoID, let memoryID, let opensForWriting):
                WritingPage(photoID: photoID, memoryID: memoryID, opensForWriting: opensForWriting)
                    .phoneInteractivePopEnabled()
            case .dailyFeed(let momentID):
                if session.daily.isDailyCirclesEnabled {
                    DailyFeedPage(initialMomentID: momentID)
                        .phoneInteractivePopEnabled()
                        .phoneSidewaysSwipeGuard()
                }
            case .recentLocalPhoto(let localPhotoID, let opensForWriting):
                WritingPage(
                    photoID: localPhotoID,
                    memoryID: nil,
                    opensForWriting: opensForWriting,
                    localDeck: router.recentLocalDeck
                )
                .phoneInteractivePopEnabled()
            case .friendChapter(let zone):
                FriendChapterReadPage()
                    .navigationTransition(.zoom(sourceID: FriendChapterCardRow.zoomID(zone), in: chapterZoomNamespace))
                    .phoneInteractivePopEnabled()
                    .phoneSidewaysSwipeGuard()
            }
        }
        .overlay(alignment: .top) {
            StatusLayer(topPadding: PhoneMetrics.control + 12)
        }
    }
}

/// Resolves face avatars for `UndoSendBanner`: only passes couple face photos when
/// the active daily send targets `[.couple]` exclusively — never for a single friend
/// circle or multi-circle send.
enum PhoneDailyUndoBannerAvatars {
    static func resolve(
        for state: UndoSendBannerState,
        selfFace: Image?,
        partnerFace: Image?
    ) -> [Image] {
        guard state.isCoupleOnly else { return [] }
        return [selfFace, partnerFace].compactMap { $0 }
    }
}

/// Opens the photo of a daily send again when the person taps "Undo Send"
/// within the 5-second countdown, including local-only Recent photos whose
/// `recentLocalDeck` was released when `WritingPage` dismissed. `WritingPage`
/// gives the words back itself, untouched and with their recipients: words
/// for a friend circle must not slip into a chapter the partner reads.
enum PhoneDailyUndoRestorer {
    @MainActor
    @discardableResult
    static func restore(
        restored: DailySendDraft,
        shelf: ChapterShelf,
        router: PhoneRouter
    ) -> Bool {
        guard let photoID = restored.photosLocalIdentifier, !photoID.isEmpty else { return false }
        if shelf.photo(id: photoID) != nil {
            let route = PhoneRoute.photo(photoID, memoryID: nil, opensForWriting: true)
            if router.rootPath.last != route {
                router.rootPath.append(route)
            }
            return true
        }
        if let deck = router.consumeRecentLocalDeckForUndo(draftID: restored.id) ?? router.recentLocalDeck,
           deck.photo(for: photoID) != nil {
            router.openRecentLocalPhoto(photoID, deck: deck, opensForWriting: true)
            return true
        }
        return false
    }
}

private struct StoreFailureDiagnostics: Identifiable {
    let id = UUID()
    let report: DiagnosticsReport
}

/// Unified iPhone haptic policy (Product #45, `docs/design/motion.md` §6.7 & §8).
/// Only three meaningful moments produce a light tap; tab switching is silent.
enum PhoneHapticEvent: CaseIterable, Equatable, Hashable, Sendable {
    case memorySent
    case closeThreshold
    case gridZoomTier
    case tabSwitch
}

enum PhoneHapticPolicy {
    static let activeEvents: Set<PhoneHapticEvent> = [
        .memorySent,
        .closeThreshold,
        .gridZoomTier,
    ]

    static func triggersHaptic(for event: PhoneHapticEvent) -> Bool {
        activeEvents.contains(event)
    }
}

/// Freeze window policy for iPhone `NavigationStack` route pushes: aligned to
/// `MotionStep.open` on phone (240ms) and skipped under Reduce Motion so
/// destination high-res image loads never wait an extra 140ms.
enum PhoneRoutePushFreezePolicy {
    static let duration: Duration = .milliseconds(Int(((MotionStep.open.tempo(on: .phone)?.duration ?? 0.24) * 1000).rounded()))

    static func freezeDuration(reduceMotion: Bool) -> Duration? {
        reduceMotion ? nil : duration
    }
}

/// An entry of the tab bar.
enum PhoneTab: String, CaseIterable, Identifiable, Hashable {
    case recent
    case chapters
    case moments

    var id: String { rawValue }

    var index: Int {
        switch self {
        case .recent: 0
        case .chapters: 1
        case .moments: 2
        }
    }

    var title: String {
        switch self {
        case .recent: String(localized: "Recent")
        case .chapters: String(localized: "Chapters")
        case .moments: String(localized: "page.moments", defaultValue: "Moments")
        }
    }

    var symbol: String {
        switch self {
        case .recent: "clock"
        case .chapters: "book.closed"
        case .moments: "square.grid.2x2"
        }
    }

    var identifier: String { "tab.\(rawValue)" }
}

/// Pure decision rules for root-tab horizontal swipe switching
/// (`Recent ↔ Chapters ↔ Moments`, Item 106 Approved 2A).
enum PhoneRootTabSwipePolicy {
    static let minimumDistance: CGFloat = 24
    static let commitDistance: CGFloat = 56
    static let commitVelocity: CGFloat = 420
    static let horizontalAngleRatio: CGFloat = 1.6

    /// Returns the adjacent destination tab when a horizontal root-tab swipe
    /// clears the angle-lock and distance/velocity commit thresholds, or `nil`
    /// when blocked (not at root, vertical/diagonal drag, below threshold, or
    /// already at the leading/trailing edge tab).
    static func nextTab(
        from current: PhoneTab,
        translationX: CGFloat,
        translationY: CGFloat = 0,
        velocityX: CGFloat,
        isAtRoot: Bool,
        isRightToLeft: Bool
    ) -> PhoneTab? {
        guard isAtRoot,
              translationX.isFinite,
              translationY.isFinite,
              velocityX.isFinite else {
            return nil
        }
        let absX: CGFloat = abs(translationX)
        let absY: CGFloat = abs(translationY)
        guard absX >= minimumDistance,
              absX > absY * horizontalAngleRatio else {
            return nil
        }
        let passesDistance: Bool = absX >= commitDistance
        let passesFlick: Bool = abs(velocityX) >= commitVelocity && (velocityX * translationX) > 0
        guard passesDistance || passesFlick else {
            return nil
        }
        let movesNext: Bool = isRightToLeft ? (translationX > 0) : (translationX < 0)
        let allTabs: [PhoneTab] = PhoneTab.allCases
        guard let currentIndex = allTabs.firstIndex(of: current) else {
            return nil
        }
        let targetIndex: Int = currentIndex + (movesNext ? 1 : -1)
        guard allTabs.indices.contains(targetIndex) else {
            return nil
        }
        return allTabs[targetIndex]
    }
}

/// Root-level presentation payload for the all-tab partner arrival toast (`A-15`).
struct PhonePartnerToastPresentation: Equatable, Hashable, Sendable {
    let arrival: RecentPartnerArrival
    let kind: RecentActivityKind
    let activityIDs: [String]
    var isMasked: Bool = false
}

/// Bottom clearance keeping the root partner toast above the floating Liquid-Glass
/// tab bar across all tabs without obscuring page titles or buttons.
enum PhonePartnerToastLayout {
    static func bottomClearance(tabBarHidden: Bool) -> CGFloat {
        tabBarHidden ? 16 : 76
    }
}

/// Pure detection & routing helper for hoisting partner memory/reply arrival
/// toasts to `PhoneRootView` across `Recent`, `Chapters`, and `Moments` (`A-15`).
enum PhonePartnerActivityTracker {
    @MainActor
    static func partnerActivities(
        shelf: ChapterShelf,
        actions: PhoneActions,
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> [RecentActivityInput] {
        var activities: [RecentActivityInput] = []
        let memoryDates: [String: Date] = actions.memoryUpdatedDates()
        let commentsByMemory: [String: [PhoneComment]] = actions.commentsByMemoryID()
        let voicesByPhoto = actions.voiceRecordsByPhotoID()
        let voiceEnabled = actions.isVoiceMemoriesEnabled

        for card in shelf.cards {
            guard let chapter = shelf.chapter(id: card.id) else { continue }
            for photo in chapter.orderedItems {
                activities.append(contentsOf: PhoneRecentBlindBoxSupport.partnerActivities(
                    for: photo,
                    chapterID: chapter.id,
                    chapterName: chapter.name,
                    chapterStartDate: chapter.startDate,
                    memoryDates: memoryDates,
                    commentsByMemory: commentsByMemory,
                    voicesByPhotoID: voicesByPhoto,
                    ritualsEnabled: ritualsEnabled,
                    voiceMemoriesEnabled: voiceEnabled
                ))
            }
        }
        return activities
    }

    static func partnerActivityIDs(in activities: [RecentActivityInput]) -> Set<String> {
        var ids: Set<String> = []
        for item in activities where !item.isOwn {
            if item.kind == .voiceMemory || !RecentFeed.previewLine(item.text).isEmpty {
                ids.insert(item.id)
            }
        }
        return ids
    }

    /// Detects newly synced partner memories AND partner replies/comments after
    /// launch baseline `previousIDs` is recorded.
    static func detectNewPartnerActivity(
        previousIDs: Set<String>?,
        current activities: [RecentActivityInput]
    ) -> PhonePartnerToastPresentation? {
        guard let previousIDs else { return nil }
        var seen: Set<String> = []
        let fresh: [RecentActivityInput] = activities.filter { (item: RecentActivityInput) -> Bool in
            guard !item.isOwn,
                  !previousIDs.contains(item.id),
                  (item.kind == .voiceMemory || !RecentFeed.previewLine(item.text).isEmpty) else {
                return false
            }
            return seen.insert(item.id).inserted
        }
        guard !fresh.isEmpty else { return nil }
        let ordered: [RecentActivityInput] = fresh.sorted { (lhs: RecentActivityInput, rhs: RecentActivityInput) -> Bool in
            let lDate: Date = lhs.writtenAt ?? lhs.sortDate ?? .distantPast
            let rDate: Date = rhs.writtenAt ?? rhs.sortDate ?? .distantPast
            if lDate != rDate { return lDate > rDate }
            return lhs.id < rhs.id
        }
        guard let newest = ordered.first else { return nil }
        let arrival = RecentPartnerArrival(
            count: ordered.count,
            photoID: newest.photoID,
            memoryID: newest.memoryID,
            chapterID: newest.chapterID
        )
        return PhonePartnerToastPresentation(
            arrival: arrival,
            kind: newest.kind,
            activityIDs: ordered.map(\.id),
            isMasked: newest.isMasked
        )
    }

    @MainActor
    static func isViewingPhoto(_ photoID: String, on router: PhoneRouter) -> Bool {
        switch router.rootPath.last {
        case .photo(let currentID, _, _):
            return currentID == photoID
        case .recentLocalPhoto(let localID, _):
            return localID == photoID || router.recentLocalDeck?.photo(for: localID)?.libraryPhotoID == photoID
        case .chapter, .dailyFeed, .friendChapter, nil:
            return false
        }
    }

    @MainActor
    static func navigate(to toast: PhonePartnerToastPresentation, on router: PhoneRouter) {
        router.isShowingSettings = false
        let route = PhoneRoute.photo(
            toast.arrival.photoID,
            memoryID: toast.isMasked ? nil : toast.arrival.memoryID
        )
        if router.rootPath.last != route {
            router.rootPath.append(route)
        }
    }
}
