import MomentsCore
import SwiftUI

/// The app's root: opening, the store that could not open, or the session.
struct PhoneRootView: View {
    let app: PhoneApp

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
                EmptyView()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Paper.canvas.ignoresSafeArea())
        case .open(let session):
            PhoneSessionView(session: session, router: app.router)
                .environment(session.shelf)
                .environment(session.status)
                .environment(session.thumbnails)
                .environment(session.actions)
                .environment(session.people)
                .environment(\.recentPeople, session.people.recentPeople)
                .environment(\.writingSupplementary) { (photoID: String) in
                    session.actions.writingSupplementary(for: photoID)
                }
                .environment(app.router)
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
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(AuthorNames.partnerNameKey) private var storedPartnerName = ""
    @Namespace private var chapterZoomNamespace

    @State private var knownPartnerActivityIDs: Set<String>?
    @State private var partnerToast: PhonePartnerToastPresentation?
    @State private var tabSelectionHapticTrigger = 0
    @State private var scrolledTab: PhoneTab? = .recent
    @State private var pagerProgress = PhoneTabPagerProgress(initialTab: .recent)
    @State private var chaptersFilter: ChapterFilter = .none
    @State private var isShowingChaptersFilter = false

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
                    router.retryPending(in: session.shelf)
                    checkForNewPartnerActivity()
                }
                .task(id: session.people.buildKey) {
                    session.people.refresh()
                }
                .onChange(of: session.actions.commentsRevision) { (_: Int, _: Int) in
                    checkForNewPartnerActivity()
                }
                .onChange(of: session.shelf.revision) { (_: Int, _: Int) in
                    checkForNewPartnerActivity()
                }
                .onChange(of: session.sharing?.effectiveSharedTripIDs) { (_: Set<String>?, _: Set<String>?) in
                    session.syncSharedChapterIDs()
                }
                .onChange(of: session.sharing?.isOwnZoneActive) { (_: Bool?, active: Bool?) in
                    if active == true {
                        session.thumbnails.retryMissingSyncedPreviews()
                    }
                }
                .onChange(of: session.status.combinedLastSync) { (_: Date?, _: Date?) in
                    session.thumbnails.retryMissingSyncedPreviews()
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
        .sheet(isPresented: $router.isShowingSettings) {
            SettingsPage(partnerFace: session.people.partnerAvatarImage())
        }
        // Back from Settings, a sign-in made there shows without a relaunch.
        .onChange(of: scenePhase) { (_: ScenePhase, phase: ScenePhase) in
            if phase == .active { session.askAgain() }
        }
        // Freeze secondary decodes & fetches across route pushes / zoom flights
        // so navigation transitions run at locked 120Hz before destination work.
        .onChange(of: router.rootPath.count) { (old: Int, new: Int) in
            if new > old { _ = TransitionFreezeGate.shared.begin(maxDuration: .milliseconds(380)) }
        }
        // The first shared chapter on show asks to send notifications.
        .task(id: asksForNotifications) {
            if asksForNotifications { await session.askForNotificationsIfUndecided() }
        }
    }

    private var asksForNotifications: Bool {
        scenePhase == .active && PhoneStatusRule.asksForNotifications(session.status.facts, hasChapters: !session.shelf.cards.isEmpty)
    }

    private var toastTransition: AnyTransition {
        if reduceMotion {
            return .opacity
        }
        return .scale(scale: MotionTiming.minimumEntryScale).combined(with: .opacity)
    }

    private var isActiveRouteHidingTabBar: Bool {
        !router.rootPath.isEmpty
    }

    private var tabs: some View {
        let partnerName: String = AuthorNames.label(isOwn: false, myName: "", partnerName: storedPartnerName)
        let _ = session.people.revision
        let partnerFace: Image? = session.people.partnerAvatarImage()
        let bottomInset: CGFloat = PhonePartnerToastLayout.bottomClearance(tabBarHidden: isActiveRouteHidingTabBar)
        let shelfState: ChaptersShelfState = session.status.shelf(hasChapters: session.shelf.mayHoldChapters)
        let isRTL: Bool = layoutDirection == .rightToLeft

        return NavigationStack(path: $router.rootPath) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(PhoneTab.allCases) { (entry: PhoneTab) in
                        root(of: entry)
                            .background(
                                PhoneVerticalScrollObserver(
                                    isActive: router.tab == entry && router.rootPath.isEmpty
                                ) { (offsetY: Double) in
                                    pagerProgress.handleVerticalScroll(offsetY: offsetY)
                                }
                            )
                            .containerRelativeFrame(.horizontal)
                            .accessibilityHidden(router.tab != entry)
                            .id(entry)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $scrolledTab)
            .onScrollGeometryChange(for: Double.self) { geometry in
                guard geometry.containerSize.width > 1 else {
                    return PhoneTabPagerMath.progress(
                        forTabIndex: router.tab.index,
                        pageCount: PhoneTab.allCases.count
                    )
                }
                return PhoneTabPagerMath.normalizedProgress(
                    contentOffsetX: Double(geometry.contentOffset.x),
                    contentInsetLeading: Double(geometry.contentInsets.leading),
                    pageWidth: Double(geometry.containerSize.width),
                    pageCount: PhoneTab.allCases.count,
                    isRightToLeft: isRTL
                )
            } action: { (_: Double, nextProgress: Double) in
                guard router.rootPath.isEmpty else { return }
                pagerProgress.update(nextProgress)
                if pagerProgress.isCollapsed,
                   abs(nextProgress - Double(router.tab.index)) > 0.03 {
                    pagerProgress.expandTabBar()
                }
            }
            .overlay(alignment: .leading) {
                if router.rootPath.isEmpty {
                    PhoneRootLeadingEdgeGuard()
                        .frame(width: PhoneMetrics.screenInset)
                        .padding(.vertical, 12)
                        .accessibilityHidden(true)
                }
            }
            .background(PhoneToolbarItemVisibilityBridge(activeTab: router.tab))
            .background(Paper.canvas.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .top, spacing: 0) {
                StatusLayer(topPadding: 8, bottomPadding: 4)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                PhoneGlassTabBar(
                    progressStore: pagerProgress,
                    selectedTab: router.tab,
                    onSelect: selectTab,
                    onExpand: expandTabBar
                )
            }
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Color.clear
                        .frame(width: 1, height: 1)
                        .accessibilityHidden(true)
                }
                if router.tab == .chapters
                    && shelfState != .noSharedChapters
                    && (!session.shelf.cards.isEmpty || chaptersFilter.isActive) {
                    ToolbarItem(placement: .topBarTrailing) {
                        filterToolbarButton(
                            filter: chaptersFilter,
                            identifier: "chapters.filter.open"
                        ) {
                            isShowingChaptersFilter = true
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        router.showSettings()
                    } label: {
                        Label("Settings", systemImage: "person.crop.circle")
                    }
                    .accessibilityIdentifier("settings.open")
                }
            }
            .navigationDestination(for: PhoneRoute.self) { (route: PhoneRoute) in
                destination(route)
            }
        }
        .onAppear {
            scrolledTab = router.tab
            pagerProgress.snap(to: router.tab)
        }
        .onChange(of: scrolledTab) { (_: PhoneTab?, next: PhoneTab?) in
            guard let next, next != router.tab else { return }
            router.tab = next
            pagerProgress.resetScrollForTabSwitch()
            tabSelectionHapticTrigger += 1
        }
        .onChange(of: router.tab) { (_: PhoneTab, next: PhoneTab) in
            pagerProgress.resetScrollForTabSwitch()
            guard scrolledTab != next else { return }
            if reduceMotion || !router.rootPath.isEmpty {
                scrolledTab = next
                pagerProgress.snap(to: next)
            } else {
                withAnimation(Motion.animation(Motion.move, reduceMotion: false)) {
                    scrolledTab = next
                }
            }
        }
        .sensoryFeedback(.selection, trigger: tabSelectionHapticTrigger)
        .overlay(alignment: .bottom) {
            if let toast = partnerToast {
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
        .background(Paper.canvas.ignoresSafeArea())
        .foregroundStyle(Paper.ink)
    }

    private func filterToolbarButton(
        filter: ChapterFilter,
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        let title: String = filter.isActive
            ? String(localized: "Filter (\(filter.activeCount))")
            : String(localized: "Filter")
        return Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal.decrease")
                    .accessibilityHidden(true)
                Text(title)
                    .monospacedDigit()
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(filter.isActive ? Paper.accent : Paper.ink)
        }
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
    }

    private func selectTab(_ target: PhoneTab) {
        pagerProgress.expandTabBar()
        guard target != router.tab else { return }
        tabSelectionHapticTrigger += 1
        router.tab = target
        if reduceMotion {
            scrolledTab = target
            pagerProgress.snap(to: target)
        } else {
            withAnimation(Motion.animation(Motion.move, reduceMotion: false)) {
                scrolledTab = target
            }
        }
    }

    private func expandTabBar() {
        tabSelectionHapticTrigger += 1
        pagerProgress.expandTabBar()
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
            RecentPage()
        case .chapters:
            ChaptersPage(filter: $chaptersFilter, isShowingFilter: $isShowingChaptersFilter)
                .environment(\.chapterZoomNamespace, chapterZoomNamespace)
        case .moments:
            MomentsPage()
        }
    }

    @ViewBuilder
    private func destination(_ route: PhoneRoute) -> some View {
        let usesChapterZoom: Bool = (router.pathOwnerTab ?? router.tab) == .chapters
        Group {
            switch route {
            case .chapter(let chapterID):
                if usesChapterZoom {
                    ChapterReadPage(chapterID: chapterID)
                        .navigationTransition(.zoom(sourceID: chapterID, in: chapterZoomNamespace))
                        .phoneInteractivePopEnabled()
                } else {
                    ChapterReadPage(chapterID: chapterID)
                        .phoneInteractivePopEnabled()
                }
            case .photo(let photoID, let memoryID):
                WritingPage(photoID: photoID, memoryID: memoryID)
                    .phoneInteractivePopEnabled()
            }
        }
        .overlay(alignment: .top) {
            StatusLayer(topPadding: PhoneMetrics.control + 12)
        }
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
        actions: PhoneActions
    ) -> [RecentActivityInput] {
        var activities: [RecentActivityInput] = []
        let memoryDates: [String: Date] = actions.memoryUpdatedDates()
        let commentsByMemory: [String: [PhoneComment]] = actions.commentsByMemoryID()

        for card in shelf.cards {
            guard let chapter = shelf.chapter(id: card.id) else { continue }
            for photo in chapter.orderedItems {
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
        }
        return activities
    }

    static func partnerActivityIDs(in activities: [RecentActivityInput]) -> Set<String> {
        var ids: Set<String> = []
        for item in activities where !item.isOwn {
            if !RecentFeed.previewLine(item.text).isEmpty {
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
                  !RecentFeed.previewLine(item.text).isEmpty else {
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
            activityIDs: ordered.map(\.id)
        )
    }

    @MainActor
    static func isViewingPhoto(_ photoID: String, on router: PhoneRouter) -> Bool {
        if case .photo(let currentID, _) = router.rootPath.last {
            return currentID == photoID
        }
        return false
    }

    @MainActor
    static func navigate(to toast: PhonePartnerToastPresentation, on router: PhoneRouter) {
        router.isShowingSettings = false
        let route = PhoneRoute.photo(toast.arrival.photoID, memoryID: toast.arrival.memoryID)
        if router.rootPath.last != route {
            router.rootPath.append(route)
        }
    }
}
