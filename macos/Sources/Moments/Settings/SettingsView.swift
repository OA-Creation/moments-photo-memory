import SwiftUI

/// The four tabs of the Mac Settings window, shown as the system's toolbar tabs.
enum SettingsTab: String, CaseIterable, Identifiable, Hashable {
    case general
    case sharing
    case aiFilms
    case backupAbout

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: String(localized: "General")
        case .sharing: String(localized: "Sharing & iCloud")
        case .aiFilms: String(localized: "AI & Films")
        case .backupAbout: String(localized: "Backup & About")
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .sharing: "icloud"
        case .aiFilms: "film"
        case .backupAbout: "archivebox"
        }
    }

    var selectedSymbol: String {
        "\(symbol).fill"
    }

    func symbol(selected: Bool) -> String {
        selected ? selectedSymbol : symbol
    }

    var accessibilityIdentifier: String {
        switch self {
        case .general: "settings.tab.general"
        case .sharing: "settings.tab.sharing"
        case .aiFilms: "settings.tab.aiFilms"
        case .backupAbout: "settings.tab.backupAbout"
        }
    }

    var shortcutKey: KeyEquivalent {
        switch self {
        case .general: "1"
        case .sharing: "2"
        case .aiFilms: "3"
        case .backupAbout: "4"
        }
    }

    /// Maps any `SettingsJump` section identifier to the tab hosting that card.
    static func tab(forJumpSection section: String) -> SettingsTab {
        switch section {
        case SettingsJump.ai, SettingsJump.film:
            return .aiFilms
        case SettingsJump.sharing:
            return .sharing
        case SettingsJump.backup, SettingsJump.about:
            return .backupAbout
        case SettingsJump.language, SettingsJump.places, SettingsJump.chapterKinds:
            return .general
        default:
            if section.hasPrefix("settings.section.sharing") { return .sharing }
            if section.hasPrefix("settings.section.ai") || section.hasPrefix("settings.section.film") { return .aiFilms }
            if section.hasPrefix("settings.section.backup") || section.hasPrefix("settings.section.about") { return .backupAbout }
            return .general
        }
    }
}

extension SettingsJump {
    static let language = "settings.section.language"
    static let places = "settings.section.places"
    static let chapterKinds = "settings.section.chapterKinds"
    static let sharing = "settings.section.sharing"
    static let backup = "settings.section.backup"
    static let about = "settings.section.about"
}

/// Top-tabbed Mac Settings window (4 tabs: General, Sharing & iCloud, AI & Films,
/// Backup & About). What the two of you are called comes from your names in the
/// photos (the people marked "Me" and "Sweetheart"), so it is not set here.
struct SettingsView: View {
    /// Without a store there is nothing to share yet; a backup can still be
    /// restored, which is how a library that can't be opened comes back.
    var hasStore = true
    @State private var selectedTab: SettingsTab
    /// Times the page was closed, so a section can tell Settings opening
    /// again from its rows scrolling back into sight (a grouped Form drops
    /// the rows it doesn't show).
    @State private var closings = 0
    /// Target section from `SettingsJump` awaiting a single layout-settled scroll.
    @State private var pendingScrollSection: String?
    @State private var scrollNonce = 0

    private let languageLaunch: AppLanguage
    private let languageLoad: () -> AppLanguage
    private let languageSave: (AppLanguage) -> Void
    private let languageRelaunch: @MainActor () -> Void

    @MainActor
    init(
        hasStore: Bool = true,
        initialTab: SettingsTab = .general,
        launchLanguage: AppLanguage = AppLanguage.atLaunch,
        loadLanguage: @escaping () -> AppLanguage = { AppLanguage.chosen() },
        saveLanguage: @escaping (AppLanguage) -> Void = { AppLanguage.choose($0) },
        relaunch: @escaping @MainActor () -> Void = { AppLanguage.relaunch() }
    ) {
        self.hasStore = hasStore
        self._selectedTab = State(initialValue: initialTab)
        self.languageLaunch = launchLanguage
        self.languageLoad = loadLanguage
        self.languageSave = saveLanguage
        self.languageRelaunch = relaunch
    }

    var body: some View {
        // The system's own Settings tabs (icon + label in the window toolbar),
        // as on every Mac (maple, 2026-12-12). Each tab keeps its own Form.
        TabView(selection: $selectedTab) {
            ForEach(SettingsTab.allCases) { tab in
                ScrollViewReader { proxy in
                    Form {
                        tabContent(for: tab)
                    }
                    .formStyle(.grouped)
                    .scrollContentBackground(.hidden)
                    .background(Paper.canvas)
                    .task(id: scrollNonce) {
                        guard selectedTab == tab, let section = pendingScrollSection else { return }
                        await Task.yield()
                        guard !Task.isCancelled else { return }
                        proxy.scrollTo(section, anchor: .top)
                        pendingScrollSection = nil
                    }
                }
                .tabItem {
                    Label(tab.title, systemImage: tab.symbol(selected: selectedTab == tab))
                        .accessibilityIdentifier(tab.accessibilityIdentifier)
                }
                .tag(tab)
            }
        }
        .background(Paper.canvas)
        .background { tabShortcuts }
        .tint(Paper.accent)
        .frame(width: SettingsLayout.width, height: SettingsLayout.height)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.page")
        // A section asked for elsewhere ("Go to Settings" under a
        // memory, or Chapter Films setup), when Settings opens or while open.
        .onAppear { consumeJump() }
        .onDisappear { closings += 1 }
        .onReceive(NotificationCenter.default.publisher(for: SettingsJump.notification)) { _ in
            consumeJump()
        }
    }

    /// ⌘1 to ⌘4 still pick a tab; the system tabs do not bind them.
    private var tabShortcuts: some View {
        ZStack {
            ForEach(SettingsTab.allCases) { tab in
                Button(tab.title) { selectedTab = tab }
                    .keyboardShortcut(tab.shortcutKey, modifiers: .command)
            }
        }
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func tabContent(for tab: SettingsTab) -> some View {
        switch tab {
        case .general:
            LanguageSettingsSection(
                launchLanguage: languageLaunch,
                loadLanguage: languageLoad,
                saveLanguage: languageSave,
                relaunch: languageRelaunch
            )
            if hasStore {
                KnownPlacesSettingsSection()
                    .id(SettingsJump.places)
                ChapterJudgeSettingsSection()
                    .id(SettingsJump.chapterKinds)
            }
        case .sharing:
            SharingSettingsSections(hasStore: hasStore)
                .id(SettingsJump.sharing)
        case .aiFilms:
            AISettingsSections(opening: closings)
            if hasStore {
                FilmSettingsSection()
            }
        case .backupAbout:
            BackupSettingsSection(hasStore: hasStore)
                .id(SettingsJump.backup)
            AboutSettingsSection(hasStore: hasStore)
                .id(SettingsJump.about)
        }
    }

    private func consumeJump() {
        guard let section = SettingsJump.take() else { return }
        let targetTab = SettingsTab.tab(forJumpSection: section)
        if selectedTab != targetTab {
            selectedTab = targetTab
        }
        pendingScrollSection = section
        scrollNonce &+= 1
    }
}

/// Settings is its own window, as on every Mac, at one fixed size.
enum SettingsLayout {
    static let width: CGFloat = 600
    /// Content height under the system toolbar tabs (the toolbar sits outside
    /// this frame); longer expanded states scroll.
    static let height: CGFloat = 516
}
