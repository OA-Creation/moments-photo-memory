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
    @Namespace private var chapterZoomNamespace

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
                }
                .task(id: session.people.buildKey) {
                    session.people.refresh()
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
        .sheet(isPresented: $router.isShowingSettings) {
            SettingsPage(partnerFace: session.people.partnerAvatarImage())
        }
        // Back from Settings, a sign-in made there shows without a relaunch.
        .onChange(of: scenePhase) { (_: ScenePhase, phase: ScenePhase) in
            if phase == .active { session.askAgain() }
        }
        // The first shared chapter on show asks to send notifications.
        .task(id: asksForNotifications) {
            if asksForNotifications { await session.askForNotificationsIfUndecided() }
        }
    }

    private var asksForNotifications: Bool {
        scenePhase == .active && PhoneStatusRule.asksForNotifications(session.status.facts, hasChapters: !session.shelf.cards.isEmpty)
    }

    private var tabs: some View {
        TabView(selection: $router.tab) {
            ForEach(PhoneTab.allCases) { (entry: PhoneTab) in
                Tab(entry.title, systemImage: entry.symbol, value: entry) {
                    NavigationStack(path: path(of: entry)) {
                        root(of: entry)
                            .safeAreaInset(edge: .top, spacing: 0) {
                                if path(of: entry).wrappedValue.isEmpty {
                                    StatusLayer(topPadding: 8, bottomPadding: 4)
                                }
                            }
                            .navigationDestination(for: PhoneRoute.self) { (route: PhoneRoute) in
                                destination(route, in: entry)
                            }
                            .toolbar {
                                ToolbarItem(placement: .topBarTrailing) {
                                    Button {
                                        router.showSettings()
                                    } label: {
                                        Label("Settings", systemImage: "person.crop.circle")
                                    }
                                    .accessibilityIdentifier("settings.open")
                                }
                            }
                    }
                    .background(Paper.canvas.ignoresSafeArea())
                }
                .accessibilityIdentifier(entry.identifier)
            }
        }
        .phoneTabBar()
        .background(Paper.canvas.ignoresSafeArea())
        .foregroundStyle(Paper.ink)
    }

    private func path(of tab: PhoneTab) -> Binding<[PhoneRoute]> {
        switch tab {
        case .recent: $router.recentPath
        case .chapters: $router.chaptersPath
        case .moments: $router.momentsPath
        }
    }

    @ViewBuilder
    private func root(of tab: PhoneTab) -> some View {
        switch tab {
        case .recent:
            RecentPage()
        case .chapters:
            ChaptersPage()
                .environment(\.chapterZoomNamespace, chapterZoomNamespace)
        case .moments:
            MomentsPage()
        }
    }

    @ViewBuilder
    private func destination(_ route: PhoneRoute, in tab: PhoneTab) -> some View {
        Group {
            switch route {
            case .chapter(let chapterID):
                if tab == .chapters {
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
