import MomentsCore
import SwiftUI
import SwiftData

@main
struct MomentsApp: App {
    #if DEBUG
    // This must precede the delegate and all @State initializers. Several
    // read standard defaults before the first statement of init() runs.
    private let hostIdentityCheck: Void = {
        let isolatedHost = Bundle.main.bundleIdentifier == AppIdentityMigration.unitTestHostID
        precondition(UnitTestHostDelegate.isUnitTestHost == isolatedHost,
                     "MomentsTests must run only in the dedicated unit-test host.")
    }()
    @NSApplicationDelegateAdaptor(UnitTestHostDelegate.self) private var unitTestHostDelegate
    #else
    @NSApplicationDelegateAdaptor(MomentsAppDelegate.self) private var appDelegate
    #endif
    private let modelContainer: ModelContainer?
    /// Why the library could not be opened; nil once it is open.
    private let openProblem: StoreOpenProblem?
    @State private var selection: SelectionModel
    @State private var libraryState = LibraryViewState()
    #if DEBUG
    @State private var importController = PageProbe.makeImportController()
    #else
    @State private var importController = ImportController()
    #endif
    @State private var noteService: PhotoNoteService
    @State private var peopleController = PeopleScanController()
    @State private var photoStacks = PhotoStackModel()
    @State private var stackAnalyzer = PhotoStackAnalyzer()
    @State private var libraryStore = LibraryStore()
    #if DEBUG
    @State private var photosImportController = PageProbe.makePhotosImportController()
    #else
    @State private var photosImportController = PhotosImportController(importer: PhotosImporter(source: PhotoKitAssetSource.shared))
    #endif
    @State private var showingPhotosImport = false
    @State private var sharing: SharingController
    @State private var backups = BackupController()
    /// Built-in updates (Sparkle): Moments › Check for Updates… and the
    /// switch in Settings › About.
    @State private var updates = AppUpdates.makeForApp()
    @State private var viewerCommands = ViewerCommands()
    @State private var libraryZoomCommands = LibraryZoomCommands()
    @State private var mainWindowCommands = MainWindowCommands()
    @State private var shownDiagnostics: MenuDiagnosticsReport?
    @State private var translationSessionHost: TranslationSessionHostController
    @State private var translationCoordinator: TranslationCoordinator?

    #if DEBUG
    private var isUITestSmallWindow: Bool {
        ProcessInfo.processInfo.arguments.contains("-MomentsUITestSmallWindow")
    }

    /// -MomentsUITestStartSmall: opens at 900 × 600 but, unlike
    /// -MomentsUITestSmallWindow, can be resized and zoomed afterwards.
    private var isUITestStartSmall: Bool {
        ProcessInfo.processInfo.arguments.contains("-MomentsUITestStartSmall")
    }

    /// -MomentsUITestWindowWidth <points>: a fixed window width, e.g. maple's 1111.
    private var uiTestWindowWidth: CGFloat? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-MomentsUITestWindowWidth"), index + 1 < arguments.count,
              let width = Double(arguments[index + 1]) else { return nil }
        return CGFloat(width)
    }

    private var isUITestDarkMode: Bool {
        ProcessInfo.processInfo.arguments.contains("-MomentsUITestDarkMode")
    }

    private static var uiTestStoreDirectory: URL? {
        guard let index = ProcessInfo.processInfo.arguments.firstIndex(of: "-MomentsUITestStoreDirectory"),
              index + 1 < ProcessInfo.processInfo.arguments.count else {
            return nil
        }
        let path = ProcessInfo.processInfo.arguments[index + 1]
        guard path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// `-MomentsUITestStressCount <n>` adds n synthetic items for scrolling checks.
    private static var uiTestStressCount: Int? {
        guard let index = ProcessInfo.processInfo.arguments.firstIndex(of: "-MomentsUITestStressCount"),
              index + 1 < ProcessInfo.processInfo.arguments.count else { return nil }
        return Int(ProcessInfo.processInfo.arguments[index + 1])
    }

    /// `-MomentsUITestBackupFailure <reason>`: Settings shows the backup row
    /// as after a backup that failed for that reason.
    private static var uiTestBackupFailure: String? {
        guard let index = ProcessInfo.processInfo.arguments.firstIndex(of: "-MomentsUITestBackupFailure"),
              index + 1 < ProcessInfo.processInfo.arguments.count else { return nil }
        return ProcessInfo.processInfo.arguments[index + 1]
    }

    /// `-MomentsUITestStressSpacing <seconds>` spaces them out in time (two
    /// minutes apart otherwise), so grouping by month gives many small sections.
    private static var uiTestStressSpacing: TimeInterval {
        guard let index = ProcessInfo.processInfo.arguments.firstIndex(of: "-MomentsUITestStressSpacing"),
              index + 1 < ProcessInfo.processInfo.arguments.count else { return 120 }
        return TimeInterval(ProcessInfo.processInfo.arguments[index + 1]) ?? 120
    }

    /// The launch argument after `flag`, if any.
    private static func launchValue(after flag: String) -> String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    /// `-MomentsUITestOpenProblem newer|other`: the test's library is not
    /// opened, for that reason, so a UI test sees the page that says why.
    private static var uiTestOpenProblem: StoreOpenProblem? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-MomentsUITestOpenProblem"), index + 1 < arguments.count else { return nil }
        switch arguments[index + 1] {
        case "newer": return .madeByNewerVersion
        case "other": return .other
        default: return nil
        }
    }

    private struct UITestOpenFailure: Error {
        let problem: StoreOpenProblem
    }
    #endif

    init() {
        // First, before anything reads user defaults: settings from the
        // builds that used a placeholder bundle identifier.
        AppIdentityMigration.runAtLaunch()
        _ = AppLanguage.atLaunch
        // macOS answers whether the Mac is online a moment after it is asked.
        _ = NetworkStatus.shared
        #if DEBUG
        // Each UI test starts at the default photos per row (or its launch
        // argument), whatever an earlier test chose with − and +.
        if ProcessInfo.processInfo.arguments.contains("-MomentsUITesting") {
            UserDefaults.standard.removeObject(forKey: LibraryThumbnailSize.storageKey)
            UserDefaults.standard.removeObject(forKey: LibraryThumbnailSize.legacyLevelKey)
            UserDefaults.standard.removeObject(forKey: ViewerFilmstripStorage.key)
            // A test that relaunches the app reads what the first launch
            // left in the test's own AI settings.
            if !ProcessInfo.processInfo.arguments.contains("-MomentsUITestKeepAISettings") {
                AISettings.emptyTestStore()
            }
            // A made-up key for the test's own service on this Mac, kept in
            // memory like every key under UI testing.
            if let key = Self.launchValue(after: "-MomentsUITestAIKey") {
                AIKeychain.setKey(key, for: .openAICompatible)
            }
            // The notice after an unreadable library was set aside shows only
            // when a test asks for it, never left over from another test.
            UserDefaults.standard.removeObject(forKey: StoreRecoveryNotice.defaultsKey)
            if ProcessInfo.processInfo.arguments.contains("-MomentsUITestLibrarySetAside") {
                let folder: URL = (Self.uiTestStoreDirectory ?? FileManager.default.temporaryDirectory)
                    .appending(path: "Backups/synthetic-set-aside", directoryHint: .isDirectory)
                StoreRecoveryNotice.record(StoreRecovery(backupFolder: folder))
            }
        }
        #endif
        // The AI key kept before keys were tied to a host stays with the
        // address it was used with (12-05 review, item 25). Skip migrations
        // in the unit-test host.
        #if DEBUG
        if !UnitTestHostDelegate.isUnitTestHost {
            AISettings.tieKeptKey()
            LibraryThumbnailSize.migrateLegacyLevel()
        }
        #else
        AISettings.tieKeptKey()
        LibraryThumbnailSize.migrateLegacyLevel()
        #endif
        #if DEBUG
        // First of the probes, so a launch that hangs before the window
        // shows still leaves the main thread's stack.
        StuckWatchdog.startIfAsked()
        FlashProbe.startIfRequested()
        ScrollProbe.startIfRequested()
        ResizeProbe.startIfRequested()
        PageProbe.startIfRequested()
        UITestGestures.startIfRequested()
        StressLibrary.prepareIfRequested()
        SharingLab.restartHelperIfAsked()
        #endif
        // One budget for background work on the main thread. Unit tests keep
        // the plain yields their timings were written for.
        #if DEBUG
        if !UnitTestHostDelegate.isUnitTestHost { MainThreadTurns.start() }
        #else
        MainThreadTurns.start()
        #endif
        FilmNotifier.prepare()
        let sharing = SharingController()
        _sharing = State(initialValue: sharing)
        #if DEBUG
        if !UnitTestHostDelegate.isUnitTestHost { FriendChaptersHost.shared.attach(to: sharing) }
        FriendChaptersDemo.startIfAsked()
        FriendStartDemo.startIfAsked()
        #else
        FriendChaptersHost.shared.attach(to: sharing)
        #endif
        let backups = BackupController()
        _backups = State(initialValue: backups)
        #if DEBUG
        // UI tests write synthetic memories; none of them goes to a model,
        // except to the test's own service on this Mac when it asks.
        let arguments = ProcessInfo.processInfo.arguments
        let noteService = arguments.contains("-MomentsUITesting") && !arguments.contains("-MomentsUITestOrganizeWithAI")
            ? PhotoNoteService(makeOrganizers: { [] })
            : PhotoNoteService()
        #else
        let noteService = PhotoNoteService()
        #endif
        _noteService = State(initialValue: noteService)
        let sessionHost = TranslationSessionHostController()
        _translationSessionHost = State(initialValue: sessionHost)
        #if DEBUG
        let usesIsolatedTranslation = ProcessInfo.processInfo.arguments.contains("-MomentsUITesting")
            || Self.uiTestStoreDirectory != nil
            || UnitTestHostDelegate.isUnitTestHost
        #else
        let usesIsolatedTranslation = false
        #endif
        do {
            // Cold launch clears filters left over from an earlier session so
            // reopening Moments never silently hides half the library.
            #if DEBUG
            if !UnitTestHostDelegate.isUnitTestHost { LibraryFilterState.resetOnLaunch() }
            #else
            LibraryFilterState.resetOnLaunch()
            #endif
            #if DEBUG
            // Tests must never touch the user's store: -MomentsUITesting
            // uses an in-memory store, -MomentsUITestStoreDirectory a
            // throwaway on-disk store that survives relaunches.
            // A unit-test host must not open the user's store either.
            let isUnitTestHost = UnitTestHostDelegate.isUnitTestHost
            let testStoreDirectory = Self.uiTestStoreDirectory
            let testStoreURL = testStoreDirectory?.appending(path: "Moments.store")
            let isUITesting = ProcessInfo.processInfo.arguments.contains("-MomentsUITesting")
                || (isUnitTestHost && testStoreURL == nil)
            let container: ModelContainer
            let hasReconciledTranslationStore: Bool
            if isUITesting || testStoreURL != nil {
                // A throwaway on-disk test store lists its own backups; an
                // in-memory one has none. Neither runs the daily schedule.
                if let testStoreURL, let testStoreDirectory {
                    backups.configure(location: LibraryLocation(storeURL: testStoreURL, correctionLogURL: testStoreDirectory.appending(path: "trip-corrections.jsonl")))
                }
                if let problem = Self.uiTestOpenProblem { throw UITestOpenFailure(problem: problem) }
                // With both flags (the page probe), the test behaviours of
                // -MomentsUITesting on the on-disk store, so a second launch
                // opens the library the first one imported.
                container = try MomentsPersistence.makeContainer(inMemory: isUITesting && testStoreURL == nil, url: testStoreURL)
                hasReconciledTranslationStore = false
                if let reason = Self.uiTestBackupFailure { backups.showFailureForTesting(reason) }
            } else {
                let opened = try Self.openUserStore(backups: backups)
                container = opened.container
                hasReconciledTranslationStore = opened.translationCacheReconciled
            }
            #else
            let opened = try Self.openUserStore(backups: backups)
            let container = opened.container
            let hasReconciledTranslationStore = opened.translationCacheReconciled
            #endif
            // Covers, hand-placed photos and People answers live in the store
            // (V9). The user's store copies them from user defaults once; test
            // stores start empty.
            #if DEBUG
            let importsDecisions = !(isUITesting || testStoreURL != nil)
            #else
            let importsDecisions = true
            #endif
            LibraryDecisions.shared.configure(container: container, importingFrom: importsDecisions ? .standard : nil)
            #if DEBUG
            // The on-disk UI-test store holds only what the test imports;
            // a sharing-lab library holds only what the lab seeds.
            if Self.uiTestStoreDirectory == nil && !SharingLab.isEnabled {
                try? DemoSeeder.seedIfNeeded(context: container.mainContext)
                if ProcessInfo.processInfo.arguments.contains("-MomentsUITestPeople") {
                    try? DemoSeeder.seedPeopleForUITests(context: container.mainContext)
                }
                if ProcessInfo.processInfo.arguments.contains("-MomentsUITestPinchSamples") {
                    try? Self.seedPinchParitySamples(context: container.mainContext)
                }
                if ProcessInfo.processInfo.arguments.contains("-MomentsUITestTranslation") {
                    try? Self.seedTranslationSamples(context: container.mainContext)
                }
                if ProcessInfo.processInfo.arguments.contains("-MomentsUITestMacDailyFeed") {
                    try? Self.seedMacDailyFeedSamples(context: container.mainContext)
                }
                if ProcessInfo.processInfo.arguments.contains("-MomentsUITestCrowd") {
                    try? DemoSeeder.addSyntheticCrowd(context: container.mainContext)
                }
                if ProcessInfo.processInfo.arguments.contains("-MomentsUITestBurst") {
                    try? DemoSeeder.addSyntheticBurst(context: container.mainContext)
                }
                if ProcessInfo.processInfo.arguments.contains("-MomentsUITestLongStay") {
                    try? DemoSeeder.addSyntheticLongStayYear(context: container.mainContext)
                }
                if ProcessInfo.processInfo.arguments.contains("-MomentsUITestUnlocated") {
                    try? DemoSeeder.addSyntheticUnlocatedPhoto(context: container.mainContext)
                }
                if ProcessInfo.processInfo.arguments.contains("-MomentsUITestBrokenVideo") {
                    try? DemoSeeder.addSyntheticBrokenVideo(context: container.mainContext)
                }
                if ProcessInfo.processInfo.arguments.contains("-MomentsUITestVideo") {
                    try? DemoSeeder.addSyntheticVideo(context: container.mainContext)
                }
                if ProcessInfo.processInfo.arguments.contains("-MomentsUITestPlaceSamples") {
                    try? DemoSeeder.addSyntheticPlaceSamples(context: container.mainContext)
                }
                if ProcessInfo.processInfo.arguments.contains("-MomentsUITestHiddenScreenImage") {
                    try? DemoSeeder.addSyntheticHiddenScreenImage(context: container.mainContext)
                }
                if let count = Self.launchValue(after: "-MomentsUITestChapters").flatMap({ (value: String) -> Int? in Int(value) }) {
                    try? DemoSeeder.addSyntheticChapters(count: count, context: container.mainContext)
                }
            }
            // With an on-disk store too, for what must survive a relaunch.
            if Self.uiTestStoreDirectory != nil, ProcessInfo.processInfo.arguments.contains("-MomentsUITestMacDailyFeed") {
                try? Self.seedMacDailyFeedSamples(context: container.mainContext)
            }
            if isUITesting || testStoreURL != nil, let count = Self.uiTestStressCount {
                // -MomentsUITestStressNoTrip: no chapter, so the Library lists them by month.
                let inTrip: Bool = !ProcessInfo.processInfo.arguments.contains("-MomentsUITestStressNoTrip")
                try? DemoSeeder.generateSyntheticLibrary(count: count, spacing: Self.uiTestStressSpacing, inTrip: inTrip, context: container.mainContext)
            }
            #endif
            #if DEBUG
            if isUITesting || testStoreURL != nil {
                DrawnFilmTrial.openDeskIfAsked(container: container)
            } else {
                DrawnFilmDesk.openOwn(container: container, folder: MomentsPersistence.defaultStoreFolder())
            }
            #else
            DrawnFilmDesk.openOwn(container: container, folder: MomentsPersistence.defaultStoreFolder())
            #endif
            // Once: words saved before they became memories right away. Test
            // stores start empty, and must not mark the real Mac's flag.
            #if DEBUG
            if !isUITesting && testStoreURL == nil {
                PhotoNoteService.writeEarlierWords(context: container.mainContext)
            }
            #else
            PhotoNoteService.writeEarlierWords(context: container.mainContext)
            #endif
            noteService.loadPlaceFixes(context: container.mainContext)
            // Words the AI couldn't organize before are tried again; the
            // unit-test host's tests start services of their own.
            #if DEBUG
            if !UnitTestHostDelegate.isUnitTestHost { noteService.start(context: container.mainContext) }
            #else
            noteService.start(context: container.mainContext)
            #endif
            modelContainer = container
            // Instantiate TranslationCoordinator AFTER Moments.store is open
            // and TranslationCache.shared.reconcileLibraryIdentity(...) has run,
            // and BEFORE LibraryStore.start(...) reads the cache.
            _translationCoordinator = State(
                initialValue: Self.makeTranslationCoordinator(
                    sessionHost: sessionHost,
                    isolated: usesIsolatedTranslation,
                    hasReconciledStore: hasReconciledTranslationStore
                )
            )
            // The store is ready before the first page body runs, so no page
            // sees an empty library (which would flash the import screen and
            // clear a selection the Library publishes on its first regroup).
            let store = LibraryStore()
            #if DEBUG
            // The unit-test host shows no page, so nothing reads the store
            // there; tests start stores of their own.
            if !UnitTestHostDelegate.isUnitTestHost {
                store.start(context: container.mainContext)
            }
            #else
            store.start(context: container.mainContext)
            #endif
            _libraryStore = State(initialValue: store)
            let initialPage = MacRecentPolicy.initialDestination(
                hasLibraryItems: !store.items.isEmpty,
                isInitialLoadInProgress: store.isInitialLoadInProgress
            )
            _selection = State(initialValue: SelectionModel(initialPage: initialPage))
            // An answer to a notification may launch the app without a window.
            MacNotificationReplies.shared.open(container) { sharing.configure(container: container) }
            #if DEBUG
            // The sharing lab starts at launch, not when the window appears.
            // In a test user's background session macOS sometimes restores
            // the app with no window at all (it then also counts the app as
            // idle), and the lab needs none: runs waited three minutes for
            // an app that never opened its window. The window's own call
            // later finds both already done.
            if SharingLab.isEnabled {
                Task { @MainActor in
                    sharing.configure(container: container)
                    SharingLabRemote.startIfRequested(sharing: sharing, container: container)
                }
            }
            #endif
            openProblem = nil
        } catch let error as MomentsStoreError {
            // Never open `TranslationCache.shared` when the library store
            // failed to open (both Debug and Release builds).
            _selection = State(initialValue: SelectionModel())
            _translationCoordinator = State(initialValue: nil)
            modelContainer = nil
            switch error {
            case .protectedLegacyStore: openProblem = .protectedLegacyStore
            }
        } catch {
            // Never open `TranslationCache.shared` when the library store
            // failed to open (both Debug and Release builds).
            _selection = State(initialValue: SelectionModel())
            _translationCoordinator = State(initialValue: nil)
            modelContainer = nil
            openProblem = Self.openingProblem(for: error, location: backups.location)
        }
    }

    /// Why the library could not be opened, as far as the schema that last
    /// opened it tells (a newer version's library is left as it is for that
    /// version), or in a UI test, the reason the test asked for.
    private static func openingProblem(for error: Error, location: LibraryLocation?) -> StoreOpenProblem {
        #if DEBUG
        if let simulated = error as? UITestOpenFailure { return simulated.problem }
        #endif
        guard let location else { return .other }
        switch BackupPolicy.openProblem(lastOpenedSchema: LibraryBackup.lastOpenedSchema(location), currentSchema: LibraryBackup.currentSchemaVersion) {
        case .madeByNewerVersion: return .madeByNewerVersion
        case .other: return .other
        }
    }

    /// Opens the user's store; an unreadable store is backed up and replaced
    /// with a new empty one, and the user is told once where the backup is.
    /// Before it opens, a restore asked for in Settings is carried out, and a
    /// library about to be upgraded to a newer schema is backed up.
    private static func openUserStore(
        backups: BackupController
    ) throws -> (container: ModelContainer, translationCacheReconciled: Bool) {
        let location = try LibraryLocation.live()
        backups.configure(location: location)
        try LibraryBackup.cleanUpLeftovers(location: location)
        if LibraryBackup.performPendingRestore(location: location, defaults: .standard)?.failure != nil {
            // A failed swap may still need rollback. Never open a partial
            // library or let corruption recovery replace a missing database.
            try LibraryBackup.cleanUpLeftovers(location: location)
        }
        try LibrarySaves.startOverIfReplaced(location: location, defaults: .standard)
        LibraryBackup.backUpBeforeUpgradeIfNeeded(location: location, defaults: .standard)
        let container = try MomentsPersistence.openWithRecovery(url: location.storeURL).container
        // Reconcile before any view or search feeder reads the cache (T2 #613).
        TranslationCache.shared.reconcileLibraryIdentity(
            storeFolder: location.folder,
            storeName: location.storeName,
            defaults: .standard
        )
        LibraryBackup.recordOpened(location: location)
        // This library goes with the sync progress, checked above. An upgrade
        // may have started its history afresh, so the note is made again.
        try? LibrarySaves.note(storeURL: location.storeURL)
        backups.refresh()
        backups.startSchedule()
        return (container, true)
    }

    @ViewBuilder
    private var appContent: some View {
        // The B1 paper design is light only; sheets inherit the window's appearance.
        Group {
            if let modelContainer {
                ContentView(libraryState: libraryState, initialSelection: selection.page)
                    .environment(selection)
                    .environment(importController)
                    .environment(noteService)
                    .environment(peopleController)
                    .environment(photoStacks)
                    .environment(libraryStore)
                    .environment(photosImportController)
                    .environment(sharing)
                    .environment(viewerCommands)
                    .environment(libraryZoomCommands)
                    .environment(\.translationCoordinator, translationCoordinator)
                    .modifier(TranslationSettingsOpenerModifier())
                    .translationSessionHost(translationSessionHost)
                    .focusedSceneValue(\.mainWindowCommands, mainWindowCommands)
                    .background { MainWindowFocusTracker(commands: mainWindowCommands) }
                    .onAppear {
                        sharing.configure(container: modelContainer)
                        importController.configure(container: modelContainer)
                        importController.makeOwner = { [sharing] in sharing.folderImportOwner }
                        peopleController.configure(container: modelContainer)
                        photosImportController.configure(container: modelContainer)
                        // New photos from Apple Photos wait for a folder import.
                        photosImportController.otherImportIsRunning = { [importController] in importController.isRunning }
                        // An import holds the main thread: decorations skip
                        // straight to their result meanwhile.
                        InkReveal.isBusy = { [importController, photosImportController] in
                            importController.isRunning || photosImportController.isRunning
                        }
                        // New and deleted photos in Apple Photos while Moments was closed.
                        if PhotoKitAccess.isEnabled {
                            Task { await photosImportController.catchUpAtLaunch() }
                        }
                        stackAnalyzer.configure(container: modelContainer)
                        stackAnalyzer.analyzeIfNeeded()
                        // Resume any in-progress film/character runs, clean stale
                        // temp files & orphaned film folders, and watch partner
                        // requests only when linked.
                        FilmDirector.shared.resumeAtLaunch(container: modelContainer)
                        if let pendingLink = MacNotificationRouter.shared.consumePendingLink() {
                            Self.openPageLink(pendingLink, selection: selection, container: modelContainer)
                        }
                        WidgetSnapshotCoordinator.shared.configure(container: modelContainer)
                        // Order pages, forwarded screenshots and the like that
                        // Photos did not mark as screenshots.
                        ScreenImageSweeper.shared.start(container: modelContainer)
                        // A face scan cut short by quitting picks up here;
                        // there is no People page or button to start it.
                        peopleController.resumeIfInterrupted()
                        photoStacks.refresh(container: modelContainer)
                        WorldOutline.prewarm()
                        #if DEBUG
                        PageProbe.attach(container: modelContainer, selection: selection, people: peopleController, stacks: stackAnalyzer, importer: importController, photos: photosImportController)
                        StressLibrary.startIfRequested(container: modelContainer)
                        SharingLabRemote.startIfRequested(sharing: sharing, container: modelContainer)
                        #endif
                    }
                    // Map and Chapters only read the stacks, so new results
                    // are folded in here, whichever screen is showing.
                    .onChange(of: photoStacks.analysisRevision) {
                        photoStacks.analysisChanged()
                    }
                    // Posted after every import: new photos may be bursts.
                    .onReceive(NotificationCenter.default.publisher(for: .momentsPeopleScanRequested)) { _ in
                        peopleController.scanIfNeeded()
                        stackAnalyzer.analyzeIfNeeded()
                        ScreenImageSweeper.shared.start(container: modelContainer)
                        photoStacks.refresh(container: modelContainer)
                    }
                    .onReceive(NotificationCenter.default.publisher(for: .momentsShowPhotosImport)) { _ in
                        showingPhotosImport = true
                    }
                    .onReceive(NotificationCenter.default.publisher(for: .momentsOwnZoneDidFetch)) { _ in
                        if PhotoKitAccess.isEnabled {
                            Task { await photosImportController.rebindSyncedPhotosIfNeeded() }
                        }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: .momentsOpenPageLink)) { notification in
                        guard let link = (notification.object as? PageLink) ?? MacNotificationRouter.shared.consumePendingLink() else { return }
                        _ = MacNotificationRouter.shared.consumePendingLink()
                        Self.openPageLink(link, selection: selection, container: modelContainer)
                    }
                    .onOpenURL { url in
                        _ = MacNotificationRouter.shared.handleDeepLinkURL(url)
                    }
                    // A friend's link: the Chapters page opens the join page.
                    .onChange(of: FriendChaptersHost.shared.openedLink, initial: true) { (_: FriendChapterLink?, link: FriendChapterLink?) in
                        if link != nil { selection.showChapters() }
                    }
                    .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                    // Builds Chapters ahead of time while the app is quiet,
                    // so the first visit reuses a finished build. The trigger lives in its own tiny view,
                    // so values that move on every import save re-evaluate
                    // only that view, not this whole root view.
                    // Who is "me" and the sweetheart: the names next to
                    // what each of you writes follow them.
                    .background { PeopleIdentityDriver(store: libraryStore) }
                    .background {
                        PagePrebuildDriver(
                            container: modelContainer,
                            store: libraryStore,
                            importController: importController,
                            photosImportController: photosImportController,
                            stackAnalyzer: stackAnalyzer
                        )
                    }
                    .sheet(isPresented: $showingPhotosImport) {
                        PhotosImportSheet(controller: photosImportController)
                    }
                    .macUnsentReplySheet(MacNotificationReplies.shared.unsent)
                    .modifier(StoreRecoveryAlert(backups: backups))
                    // Last, so the views beside the content (the people
                    // driver in the background, the import sheet) read the
                    // store too: an environment value reaches only what it
                    // wraps, and a query without it is silently empty.
                    .modelContainer(modelContainer)
                    #if DEBUG
                    .frame(width: uiTestWindowWidth ?? (isUITestSmallWindow ? 900 : nil), height: isUITestSmallWindow ? 600 : nil)
                    .onAppear {
                        // Simulates a Mac in Dark Mode; the window below must stay light.
                        if isUITestDarkMode { NSApp.appearance = NSAppearance(named: .darkAqua) }
                        if isUITestStartSmall {
                            DispatchQueue.main.async {
                                NSApp.windows.first { $0.isVisible }?.setContentSize(NSSize(width: 900, height: 600))
                            }
                        }
                    }
                    #endif
            } else {
                StoreUnavailableView(problem: openProblem ?? .other, backups: backups)
            }
        }
        .modifier(BackupRestoreAlert())
        .sheet(item: $shownDiagnostics) { shown in
            SendDiagnosticsSheet(report: shown.report)
        }
        .preferredColorScheme(.light)
    }

    #if DEBUG
    /// UI tests (`-MomentsUITestPinchSamples`): seeds synthetic partner
    /// memories, a 2-line CJK wrapped memory, an AI place correction badge,
    /// a trip memory, and section faces on the top visible `journeyB` row so
    /// 1.000x pinch-canvas pixel-parity tests exercise every rich footer and
    /// header element live in the window.
    @MainActor
    private static func seedPinchParitySamples(context: ModelContext) throws {
        let items = try context.fetch(FetchDescriptor<MediaItem>())
            .filter { $0.tripID == "journeyB" }
            .sorted { ($0.captureDate ?? .distantPast, $0.id) < ($1.captureDate ?? .distantPast, $1.id) }
        guard items.count >= 3 else { return }

        // Item 0: partner memory + own 2-line wrapped memory + reply count.
        let item0 = items[0]
        let partnerMem0 = Memory(
            id: "pinch-sample-partner-0",
            text: "傍晚海风很大，我们在渡口边喝热茶边等船。",
            author: .partner,
            authorAccountID: "partner-synthetic",
            updatedBy: "partner-synthetic",
            mediaItem: item0
        )
        context.insert(partnerMem0)
        context.insert(Comment(
            id: "pinch-sample-comment-0",
            memoryID: partnerMem0.id,
            text: "那天热茶特别香。",
            authorAccountID: MomentsAccount.localID
        ))
        context.insert(Memory(
            id: "pinch-sample-own-0",
            text: "灯光照在水面上像一条长长的金色小路。",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            updatedBy: MomentsAccount.localID,
            mediaItem: item0
        ))

        // Item 1: AI correction badge (`AI · was … Undo`) + partner memory.
        let item1 = items[1]
        let override = PlaceOverride(
            id: "pinch-sample-override-1",
            mediaID: item1.id,
            nameOverride: "West Pier",
            mediaItem: item1
        )
        context.insert(override)
        item1.placeOverrides.append(override)
        let aiNote = PhotoNote(
            id: "pinch-sample-ai-note-1",
            mediaID: item1.id,
            authorAccountID: MomentsAccount.localID,
            text: "Actually taken at West Pier.",
            createdAt: .now,
            status: .done
        )
        var undo = PhotoNoteUndoRecord()
        undo.overrides = [
            PhotoNoteUndoRecord.OverrideChange(
                mediaID: item1.id,
                previousName: nil,
                created: true,
                writtenName: "West Pier"
            )
        ]
        aiNote.undoRecord = undo
        context.insert(aiNote)
        context.insert(Memory(
            id: "pinch-sample-partner-1",
            text: "The lighthouse blinked twice right when you clicked.",
            author: .partner,
            authorAccountID: "partner-synthetic",
            updatedBy: "partner-synthetic",
            mediaItem: item1
        ))

        // Item 2: long 2-line CJK wrapped memory.
        context.insert(Memory(
            id: "pinch-sample-cjk-2",
            text: "海风吹过灯塔旁边的石阶，我们在黄昏前的渡口等最后一班船",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            updatedBy: MomentsAccount.localID,
            mediaItem: items[2]
        ))

        // Section / trip memory for `journeyB`.
        context.insert(CollectionMemory(
            id: "pinch-sample-trip-mem",
            scope: .trip,
            scopeKey: "journeyB",
            text: "海边慢走的一周，记得傍晚风很大。"
        ))

        // Attach seeded faces to `journeyB` so section faces render in its header too.
        let existingFaces = try context.fetch(FetchDescriptor<FaceObservation>())
        if let alexFace = existingFaces.first(where: { $0.personID == "demo-person-alex" }) {
            context.insert(FaceObservation(
                id: "pinch-sample-face-alex",
                mediaID: item0.id,
                rect: (0.35, 0.3, 0.3, 0.3),
                embedding: Data(),
                cropData: alexFace.cropData,
                quality: 1,
                personID: "demo-person-alex",
                confirmed: true
            ))
        }
        if let samFace = existingFaces.first(where: { $0.personID == "demo-person-sam" }) {
            context.insert(FaceObservation(
                id: "pinch-sample-face-sam",
                mediaID: item1.id,
                rect: (0.35, 0.3, 0.3, 0.3),
                embedding: Data(),
                cropData: samFace.cropData,
                quality: 1,
                personID: "demo-person-sam",
                confirmed: true
            ))
        }
        try context.save()
    }
    #endif

    /// Routes a clicked system notification (`PageLink`) into the window:
    /// opens the photo of a partner memory/comment in the viewer, opens a
    /// photo directly, or jumps to a chapter.
    @MainActor
    static func openPageLink(
        _ link: PageLink,
        selection: SelectionModel,
        container: ModelContainer,
        dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled
    ) {
        let context = container.mainContext
        switch link {
        case .chapter(let chapterID):
            guard chapterID != TimelineBuilder.unassignedTripID else { return }
            let id = chapterID
            var tripDesc = FetchDescriptor<Trip>(predicate: #Predicate { $0.id == id }); tripDesc.fetchLimit = 1
            if (try? context.fetch(tripDesc).first) != nil {
                selection.showTrip(id)
                return
            }
            let groupID = id.hasPrefix("chapter.") ? String(id.dropFirst("chapter.".count)) : id
            guard !groupID.isEmpty else { return }
            let chapterKind = UserGroup.Kind.chapter.rawValue
            var groupDesc = FetchDescriptor<UserGroup>(predicate: #Predicate { $0.id == groupID && $0.kindRaw == chapterKind })
            groupDesc.fetchLimit = 1
            if let group = try? context.fetch(groupDesc).first {
                selection.showTrip(group.chapterPageID)
            }
        case .photo(let photoID):
            let id = photoID
            var descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == id && $0.deletedAt == nil })
            descriptor.fetchLimit = 1
            if let item = try? context.fetch(descriptor).first {
                selection.select(item.id)
                selection.openViewer(item.id, in: [item.id])
            }
        case .memory(let memoryID):
            let id = memoryID
            var descriptor = FetchDescriptor<Memory>(predicate: #Predicate { $0.id == id })
            descriptor.fetchLimit = 1
            if let memory = try? context.fetch(descriptor).first {
                let item: MediaItem?
                if let direct = memory.mediaItem, direct.deletedAt == nil {
                    item = direct
                } else if let mid = memory.mediaID {
                    var itemDesc = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == mid && $0.deletedAt == nil })
                    itemDesc.fetchLimit = 1
                    item = try? context.fetch(itemDesc).first
                } else {
                    item = nil
                }
                if let item {
                    selection.select(item.id)
                    selection.openViewer(item.id, in: [item.id], showInfo: true)
                }
            }
        case .daily:
            guard dailyCirclesEnabled else { return }
            selection.viewerRequest = nil
            selection.mapScope = nil
            selection.requestedDestination = .recent
        }
    }

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if UnitTestHostDelegate.isUnitTestHost {
                // Unit tests only need the process; render nothing and keep the window hidden.
                UnitTestHostWindowHider()
            } else {
                appContent
            }
            #else
            appContent
            #endif
        }
        .commands {
            CommandGroup(after: .newItem) {
                Button("Import Folder…") { importController.chooseFolder() }
                    .keyboardShortcut("i", modifiers: [.command, .shift])
                Button("Import from Apple Photos…") { showingPhotosImport = true }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
            }
            CommandMenu("Image") {
                Button("Close Viewer") {
                    viewerCommands.close?()
                }
                .keyboardShortcut(.upArrow, modifiers: .command)
                .disabled(!viewerCommands.canClose)

                Button(viewerCommands.isFavorite ? String(localized: "Unfavorite") : String(localized: "Favorite")) {
                    viewerCommands.toggleFavorite?()
                }
                .keyboardShortcut(".", modifiers: [])
                .disabled(!viewerCommands.canFavorite)
            }
            MainWindowMenuCommands(
                hasStore: modelContainer != nil,
                selection: selection,
                libraryStore: libraryStore,
                viewerCommands: viewerCommands,
                libraryZoomCommands: libraryZoomCommands
            )
            CommandGroup(after: .help) {
                Button(String(localized: "Send Diagnostics…")) {
                    shownDiagnostics = MenuDiagnosticsReport(
                        report: DiagnosticsExport.report(context: modelContainer?.mainContext, sync: sharing.diagnostics)
                    )
                }
            }
            CheckForUpdatesCommand(updates: updates)
        }

        Settings {
            Group {
                if let modelContainer {
                    SettingsView(hasStore: true)
                        .modelContainer(modelContainer)
                } else {
                    SettingsView(hasStore: false)
                }
            }
            .environment(peopleController)
            .environment(photosImportController)
            .environment(sharing)
            .environment(backups)
            .environment(updates)
            .environment(\.translationCoordinator, translationCoordinator)
            .preferredColorScheme(.light)
        }
        .windowResizability(.contentSize)
    }
}

private struct MenuDiagnosticsReport: Identifiable {
    let id = UUID()
    let report: DiagnosticsReport
}

extension Notification.Name {
    static let momentsSelectSidebarPage = Notification.Name("Moments.SelectSidebarPage")
}

/// Focused-scene state for the main library window so menu shortcuts (⌘1–⌘3,
/// ⌘F, ⌘+/⌘−) stay disabled while Settings (⌘1–⌘4), FilmPlayer sheets
/// (⌘1–⌘6), or any other modal/sheet holds focus.
@MainActor
@Observable
final class MainWindowCommands {
    /// True while one of the main windows has the keyboard and nothing over it.
    private(set) var isMainWindowActive = false
    /// All main windows share this object, so each answers only for itself:
    /// a window in the background never switches off the one in front.
    @ObservationIgnored private var activeWindows: Set<ObjectIdentifier> = []

    /// Changes what views and menus read, so never call it while a view
    /// updates or a window lays out (see `MainWindowFocusObserver`).
    func setActive(_ active: Bool, for observer: MainWindowFocusObserver) {
        if active {
            activeWindows.insert(ObjectIdentifier(observer))
        } else {
            activeWindows.remove(ObjectIdentifier(observer))
        }
        let anyActive: Bool = !activeWindows.isEmpty
        if isMainWindowActive != anyActive { isMainWindowActive = anyActive }
    }
}

private struct MainWindowCommandsKey: FocusedValueKey {
    typealias Value = MainWindowCommands
}

extension FocusedValues {
    var mainWindowCommands: MainWindowCommands? {
        get { self[MainWindowCommandsKey.self] }
        set { self[MainWindowCommandsKey.self] = newValue }
    }
}

/// Pure enablement rules for main-window menu bar commands.
enum MainWindowMenuAvailability {
    static func isMainWindowActive(
        mainWindow: NSWindow?,
        keyWindow: NSWindow?,
        modalWindow: NSWindow?,
        isSheetPresented: Bool = false
    ) -> Bool {
        guard let mainWindow else { return false }
        guard keyWindow === mainWindow else { return false }
        guard !isSheetPresented, mainWindow.attachedSheet == nil else { return false }
        guard modalWindow == nil else { return false }
        return true
    }

    static func canSwitchPages(
        hasStore: Bool,
        isMainWindowActive: Bool
    ) -> Bool {
        hasStore && isMainWindowActive
    }

    static func canFind(
        hasStore: Bool,
        isMainWindowActive: Bool,
        isViewerOpen: Bool,
        page: SidebarDestination,
        isMapOpen: Bool,
        openTripID: String?,
        isShowingFirstLaunch: Bool,
        hasLibraryItems: Bool
    ) -> Bool {
        guard hasStore, isMainWindowActive, !isViewerOpen else { return false }
        if isMapOpen { return true }
        switch page {
        case .recent:
            return false
        case .library:
            return !isShowingFirstLaunch
        case .trips:
            return openTripID == nil && hasLibraryItems
        case .footprints:
            return true
        case .recentlyDeleted:
            return false
        }
    }

    static func canZoom(
        hasStore: Bool,
        isMainWindowActive: Bool,
        isViewerOpen: Bool,
        canZoomInDirection: Bool
    ) -> Bool {
        hasStore && isMainWindowActive && !isViewerOpen && canZoomInDirection
    }
}

/// Main-window menu bar commands scoped via `@FocusedValue(\.mainWindowCommands)`
/// and live `NSWindow` key/sheet/modal tracking.
private struct MainWindowMenuCommands: Commands {
    let hasStore: Bool
    let selection: SelectionModel
    let libraryStore: LibraryStore
    let viewerCommands: ViewerCommands
    let libraryZoomCommands: LibraryZoomCommands
    @FocusedValue(\.mainWindowCommands) private var focusedMainWindow: MainWindowCommands?

    private var isMainWindowActive: Bool {
        focusedMainWindow?.isMainWindowActive == true
    }

    private var canSwitchPages: Bool {
        MainWindowMenuAvailability.canSwitchPages(
            hasStore: hasStore,
            isMainWindowActive: isMainWindowActive
        )
    }

    private var canFind: Bool {
        let itemCount = libraryStore.items.count
        let isShowingFirstLaunch = !libraryStore.isInitialLoadInProgress
            && LibraryLaunchState.shouldShowImportFlow(
                hasCompletedFirstLaunch: LibraryLaunchDefaultsState.shared.firstLaunchCompleted,
                itemCount: itemCount
            )
        return MainWindowMenuAvailability.canFind(
            hasStore: hasStore,
            isMainWindowActive: isMainWindowActive,
            isViewerOpen: viewerCommands.isOpen,
            page: selection.page,
            isMapOpen: selection.mapScope != nil,
            // The search field is the shelf's, not an open chapter's.
            openTripID: selection.openTripID ?? FriendChaptersHost.shared.reading?.card.zone.zoneName,
            isShowingFirstLaunch: isShowingFirstLaunch,
            hasLibraryItems: itemCount > 0
        )
    }

    var body: some Commands {
        CommandGroup(after: .textEditing) {
            Divider()
            Button(String(localized: "Find…", table: "MainWindow")) {
                WindowSearchFocus.focusSearchField()
            }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(!canFind)
        }
        CommandGroup(before: .sidebar) {
            Button(String(localized: "page.moments", defaultValue: "Moments")) {
                NotificationCenter.default.post(name: .momentsSelectSidebarPage, object: SidebarDestination.library)
            }
            .keyboardShortcut("1", modifiers: .command)
            .disabled(!canSwitchPages)

            Button(String(localized: "Chapters")) {
                NotificationCenter.default.post(name: .momentsSelectSidebarPage, object: SidebarDestination.trips)
            }
            .keyboardShortcut("2", modifiers: .command)
            .disabled(!canSwitchPages)

            Button(String(localized: "Recently Deleted")) {
                NotificationCenter.default.post(name: .momentsSelectSidebarPage, object: SidebarDestination.recentlyDeleted)
            }
            .keyboardShortcut("3", modifiers: .command)
            .disabled(!canSwitchPages)

            Divider()

            Button(String(localized: "Zoom In", table: "MainWindow")) {
                libraryZoomCommands.zoomIn?()
            }
            .keyboardShortcut("+", modifiers: .command)
            .disabled(!MainWindowMenuAvailability.canZoom(
                hasStore: hasStore,
                isMainWindowActive: isMainWindowActive,
                isViewerOpen: viewerCommands.isOpen,
                canZoomInDirection: libraryZoomCommands.canZoomIn
            ))

            Button(String(localized: "Zoom Out", table: "MainWindow")) {
                libraryZoomCommands.zoomOut?()
            }
            .keyboardShortcut("-", modifiers: .command)
            .disabled(!MainWindowMenuAvailability.canZoom(
                hasStore: hasStore,
                isMainWindowActive: isMainWindowActive,
                isViewerOpen: viewerCommands.isOpen,
                canZoomInDirection: libraryZoomCommands.canZoomOut
            ))

            Divider()

            Button("Zoom") {
                viewerCommands.toggleZoom?()
            }
            .keyboardShortcut("z", modifiers: [])
            .disabled(!viewerCommands.canZoom)

            Button(viewerCommands.isShowingInfo ? String(localized: "Hide Info") : String(localized: "Show Info")) {
                viewerCommands.toggleInfo?()
            }
            .keyboardShortcut("i", modifiers: .command)
            .disabled(!viewerCommands.canToggleInfo)

            Button(viewerCommands.isShowingThumbnails ? String(localized: "Hide Thumbnails") : String(localized: "Show Thumbnails")) {
                viewerCommands.toggleThumbnails?()
            }
            .keyboardShortcut("s", modifiers: .option)
            .disabled(!viewerCommands.canToggleThumbnails)

            Divider()
        }
    }
}

/// Tracks whether the hosting main `NSWindow` is currently key with no sheet or
/// modal window open, without reading state in `ContentView.body`.
private struct MainWindowFocusTracker: NSViewRepresentable {
    let commands: MainWindowCommands

    func makeCoordinator() -> MainWindowFocusObserver {
        MainWindowFocusObserver(commands: commands)
    }

    func makeNSView(context: Context) -> TrackingNSView {
        let view = TrackingNSView()
        view.onWindowChange = { [weak coordinator = context.coordinator] window in
            coordinator?.attach(to: window)
        }
        return view
    }

    func updateNSView(_ nsView: TrackingNSView, context: Context) {
        context.coordinator.attach(to: nsView.window)
    }

    static func dismantleNSView(_ nsView: TrackingNSView, coordinator: MainWindowFocusObserver) {
        nsView.onWindowChange = nil
        coordinator.detach()
    }

    final class TrackingNSView: NSView {
        var onWindowChange: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChange?(window)
        }
    }
}

/// Observes a main `NSWindow`'s key, sheet, and modal state for `MainWindowCommands`.
///
/// SwiftUI attaches and detaches it while it updates views, often inside a
/// window's layout, and AppKit may report a sheet or key change from there too.
/// Changing observed state there asks for another layout pass, which came back
/// here: on Command-N two windows with different answers kept that going until
/// AppKit's limit of passes ended the app. So every signal only asks for a
/// refresh, which runs on the next turn of the run loop and reads the windows
/// as they are by then.
@MainActor
final class MainWindowFocusObserver {
    private let commands: MainWindowCommands
    private weak var observedWindow: NSWindow?
    private var tokens: [NSObjectProtocol] = []
    private var attachedSheetObservation: NSKeyValueObservation?
    private var isSheetBeginning = false
    private var isRefreshScheduled = false

    init(commands: MainWindowCommands) {
        self.commands = commands
    }

    func attach(to window: NSWindow?) {
        if observedWindow === window {
            scheduleRefresh()
            return
        }
        detach()
        observedWindow = window
        guard let window else { return }
        let center = NotificationCenter.default
        tokens = [
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleRefresh() }
            },
            center.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleRefresh() }
            },
            center.addObserver(forName: NSWindow.willBeginSheetNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isSheetBeginning = true
                    self?.scheduleRefresh()
                }
            },
            center.addObserver(forName: NSWindow.didEndSheetNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isSheetBeginning = false
                    self?.scheduleRefresh()
                }
            },
            center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleRefresh() }
            },
            center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleRefresh() }
            },
            center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleRefresh() }
            }
        ]
        attachedSheetObservation = window.observe(\.attachedSheet, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.scheduleRefresh() }
        }
        scheduleRefresh()
    }

    func detach() {
        for token in tokens {
            NotificationCenter.default.removeObserver(token)
        }
        tokens.removeAll()
        attachedSheetObservation?.invalidate()
        attachedSheetObservation = nil
        observedWindow = nil
        isSheetBeginning = false
        scheduleRefresh()
    }

    /// Through the run loop, not the main queue: a modal panel opened from a
    /// main-queue block would hold the queue until it closes.
    private func scheduleRefresh() {
        guard !isRefreshScheduled else { return }
        isRefreshScheduled = true
        // Keeps the observer until then, so a window that goes away is always
        // taken out of `commands`.
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated {
                self.isRefreshScheduled = false
                self.refresh()
            }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    /// Only from the run loop, never while a view updates or a window lays out.
    func refresh(keyWindow: NSWindow? = NSApp.keyWindow, modalWindow: NSWindow? = NSApp.modalWindow) {
        let active = MainWindowMenuAvailability.isMainWindowActive(
            mainWindow: observedWindow,
            keyWindow: keyWindow,
            modalWindow: modalWindow,
            isSheetPresented: isSheetBeginning
        )
        commands.setActive(active, for: self)
    }
}

/// Focuses the key window's toolbar search field for Edit › Find… (⌘F).
@MainActor
enum WindowSearchFocus {
    @discardableResult
    static func focusSearchField(in window: NSWindow? = NSApp.keyWindow) -> Bool {
        guard let window else { return false }
        if let items = window.toolbar?.items {
            for item in items {
                if let searchItem = item as? NSSearchToolbarItem {
                    searchItem.beginSearchInteraction()
                    return true
                }
                if let field = findSearchField(in: item.view) {
                    window.makeFirstResponder(field)
                    return true
                }
            }
        }
        if let root = window.contentView?.superview,
           let field = findSearchField(in: root) {
            window.makeFirstResponder(field)
            return true
        }
        return false
    }

    private static func findSearchField(in view: NSView?) -> NSSearchField? {
        guard let view else { return nil }
        if let field = view as? NSSearchField, !field.isHiddenOrHasHiddenAncestor {
            return field
        }
        for subview in view.subviews {
            if let found = findSearchField(in: subview) {
                return found
            }
        }
        return nil
    }
}

/// Bridges macOS `@Environment(\.openSettings)` into `openTranslationAISettings`
/// so shared `TranslatedTextBlock` can jump straight to Settings › AI & Films.
private struct TranslationSettingsOpenerModifier: ViewModifier {
    @Environment(\.openSettings) private var openSettings

    func body(content: Content) -> some View {
        content.environment(\.openTranslationAISettings) {
            SettingsJump.request(SettingsJump.ai)
            openSettings()
        }
    }
}

extension MomentsApp {
    @MainActor
    static func makeTranslationCoordinator(
        sessionHost: TranslationSessionHostController,
        isolated: Bool,
        hasReconciledStore: Bool = true,
        isUnitTestHost: Bool = {
            #if DEBUG
            UnitTestHostDelegate.isUnitTestHost
            #else
            false
            #endif
        }(),
        isTranslationUITest: Bool = {
            #if DEBUG
            ProcessInfo.processInfo.arguments.contains("-MomentsUITestTranslation")
            #else
            false
            #endif
        }(),
        isMissingPackUITest: Bool = {
            #if DEBUG
            ProcessInfo.processInfo.arguments.contains("-MomentsUITestTranslationMissingPack")
            #else
            false
            #endif
        }(),
        isolatedCacheDirectory: URL? = {
            #if DEBUG
            Self.uiTestStoreDirectory
            #else
            nil
            #endif
        }()
    ) -> TranslationCoordinator? {
        #if DEBUG
        if isUnitTestHost {
            // Unit-test host creates no disk cache and never constructs a real
            // `AppleTranslationEngine`; tests build their own coordinators.
            return nil
        }
        if isolated {
            let cacheFolder: URL = (isolatedCacheDirectory ?? FileManager.default.temporaryDirectory
                .appending(path: "MomentsUITest-Translation-\(UUID().uuidString)", directoryHint: .isDirectory))
                .appending(path: TranslationCache.folderName, directoryHint: .isDirectory)
            let isolatedCache = TranslationCache(directoryURL: cacheFolder)
            if isTranslationUITest {
                let stubEngine = UITestTranslationEngine(missingPack: isMissingPackUITest)
                return TranslationCoordinator(
                    engine: stubEngine,
                    cache: isolatedCache,
                    languagePackPreparer: { _, _ in stubEngine.markInstalled() },
                    cloudEngineProvider: { UITestUnavailableCloudEngine() },
                    transitionGate: nil
                )
            }
            // Non-translation UI tests and visual tour stops 1–14 never touch
            // real Apple translation packs or contaminate screens with pack prompts.
            return TranslationCoordinator(
                engine: UITestNoOpTranslationEngine(),
                cache: isolatedCache,
                cloudEngineProvider: { UITestUnavailableCloudEngine() },
                transitionGate: nil
            )
        }
        #endif
        // Both Debug and Release builds refuse to open `TranslationCache.shared`
        // unless the library store opened cleanly and reconciled cache identity.
        guard !isolated, hasReconciledStore else {
            return nil
        }
        return TranslationCoordinator(
            engine: AppleTranslationEngine(hostBridge: sessionHost),
            cache: .shared
        )
    }

    #if DEBUG
    /// UI tests (`-MomentsUITestTranslation`): seeds synthetic German partner
    /// memories, replies, an earlier revision, a chapter memory, and a received
    /// chapter title so UI tests and visual tour stops exercise every T4-Mac
    /// translation surface deterministically without real Apple packs.
    @MainActor
    private static func seedTranslationSamples(context: ModelContext) throws {
        let items = try context.fetch(FetchDescriptor<MediaItem>())
            .filter { $0.tripID == "journeyB" }
            .sorted { ($0.captureDate ?? .distantPast, $0.id) < ($1.captureDate ?? .distantPast, $1.id) }
        guard let item0 = items.first else { return }

        let partnerMemory = Memory(
            id: "translation-sample-partner-0",
            text: "Am Kamogawa war der Wind etwas kühl, aber mit dem heißen Kakao in der Hand mussten wir einfach loslachen.",
            author: .partner,
            authorAccountID: "partner-synthetic",
            updatedBy: "partner-synthetic",
            mediaItem: item0
        )
        context.insert(partnerMemory)
        let earlier = MemoryRevision(
            id: "translation-sample-rev-0",
            memoryID: partnerMemory.id,
            text: "Am Kamogawa war es kühl, aber der heiße Kakao war wunderbar.",
            editedBy: "partner-synthetic",
            editedAt: Date(timeIntervalSinceNow: -3_600),
            baseRevision: 1,
            reason: "edit",
            memory: partnerMemory
        )
        context.insert(earlier)
        partnerMemory.revisions.append(earlier)

        context.insert(Comment(
            id: "translation-sample-comment-0",
            memoryID: partnerMemory.id,
            text: "Nächsten Herbst kommen wir wieder und essen Udon an der Ecke.",
            authorAccountID: "partner-synthetic"
        ))

        context.insert(Memory(
            id: "translation-sample-own-0",
            text: "Golden hour by the river, smelled like roasted chestnuts.",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            updatedBy: MomentsAccount.localID,
            mediaItem: item0
        ))

        if items.count > 1 {
            context.insert(Memory(
                id: "translation-sample-partner-1",
                text: "Kurz vor Sonnenuntergang riss der Himmel auf und alle Laternen gingen an.",
                author: .partner,
                authorAccountID: "partner-synthetic",
                updatedBy: "partner-synthetic",
                mediaItem: items[1]
            ))
        }

        context.insert(CollectionMemory(
            id: "translation-sample-trip-0",
            scope: .trip,
            scopeKey: "journeyB",
            text: "Fünf ganze Tage kaum aufs Handy geschaut, nur am Fluss spazieren und heiße Nudelsuppe essen.",
            authorAccountID: "partner-synthetic"
        ))

        if let trip = (try? context.fetch(FetchDescriptor<Trip>()))?.first(where: { $0.id == "journeyB" }) {
            trip.overrideName = "Herbst in Kyoto"
            trip.updatedBy = "partner-synthetic"
        }

        try context.save()
    }

    /// UI tests (`-MomentsUITestMacDailyFeed`): seeds synthetic partner German
    /// daily moment + reply, a joined friend circle ("Berlin Crew") with one
    /// friend daily moment, and synthetic preview JPEGs in the isolated test
    /// preview folder so Mac daily feed and promote UI tests run deterministically.
    @MainActor
    private static func seedMacDailyFeedSamples(context: ModelContext) throws {
        guard TestDataIsolationGuard.isTestProcess else { return }
        let now = Date.now
        let partnerMomentID = "demo-daily-partner-1"
        let friendCircleID = "demo-daily-circle-berlin"
        let friendMomentID = "demo-daily-friend-1"

        let existingMoments = Set((try? context.fetch(FetchDescriptor<DailyMoment>()))?.map(\.id) ?? [])
        if !existingMoments.contains(partnerMomentID) {
            let posted = now.addingTimeInterval(-600)
            context.insert(DailyMoment(
                id: partnerMomentID,
                circleID: SyncModelCoding.coupleCircleID,
                authorAccountID: "partner-synthetic",
                authorDisplayName: "Lina",
                captureDate: posted,
                createdAt: posted,
                updatedAt: posted,
                mediaKind: .photo,
                placeName: "München",
                remarkText: "An der Bäckerei an der Ecke roch es nach frischen Zimtschnecken, ich habe dir die Hälfte aufgehoben."
            ))
            context.insert(DailyReply(
                id: "demo-daily-reply-partner-1",
                dailyMomentID: partnerMomentID,
                authorAccountID: "partner-synthetic",
                authorDisplayName: "Lina",
                text: "Sie stehen schon warm im Ofen.",
                createdAt: posted.addingTimeInterval(180),
                updatedAt: posted.addingTimeInterval(180)
            ))
        }

        let existingCircles = Set((try? context.fetch(FetchDescriptor<DailyCircle>()))?.map(\.id) ?? [])
        if !existingCircles.contains(friendCircleID) {
            let membersJSON = CircleMemberMap.encodeMemberNames([
                "friend-synthetic-alex": "Alex",
                "partner-synthetic": "Lina",
                SyncAccountMap.localAlias: "Robin"
            ])
            context.insert(DailyCircle(
                id: friendCircleID,
                zoneName: SyncStateStore.circleZoneName(for: friendCircleID),
                zoneOwnerName: "friend-synthetic-alex",
                isSharedDatabase: true,
                name: "Berlin Crew",
                kind: .group,
                ownerAccountID: "friend-synthetic-alex",
                memberNamesJSON: membersJSON,
                createdAt: now.addingTimeInterval(-86_400),
                updatedAt: now.addingTimeInterval(-1_800)
            ))
        }

        if !existingMoments.contains(friendMomentID) {
            let posted = now.addingTimeInterval(-1_800)
            context.insert(DailyMoment(
                id: friendMomentID,
                circleID: friendCircleID,
                authorAccountID: "friend-synthetic-alex",
                authorDisplayName: "Alex",
                captureDate: posted,
                createdAt: posted,
                updatedAt: posted,
                mediaKind: .photo,
                placeName: "Berlin",
                remarkText: "Sunny afternoon walk along the canal with fresh coffee."
            ))
        }

        // `-MomentsUITestMacDailyFeedShapes`: an own portrait photo without
        // words, and a partner photo with more replies than a card shows.
        let portraitID = "demo-daily-own-portrait", talkativeID = "demo-daily-partner-replies"
        let seedsShapes = ProcessInfo.processInfo.arguments.contains("-MomentsUITestMacDailyFeedShapes")
        if seedsShapes, !existingMoments.contains(portraitID) {
            let posted = now.addingTimeInterval(-60)
            context.insert(DailyMoment(
                id: portraitID, circleID: SyncModelCoding.coupleCircleID, authorAccountID: MomentsAccount.localID,
                captureDate: posted, createdAt: posted, updatedAt: posted, mediaKind: .photo, placeName: "Demo harbor", remarkText: ""
            ))
            context.insert(DailyMoment(
                id: talkativeID, circleID: SyncModelCoding.coupleCircleID, authorAccountID: "partner-synthetic", authorDisplayName: "Lina",
                captureDate: posted, createdAt: posted.addingTimeInterval(-60), updatedAt: posted, mediaKind: .photo,
                placeName: "München", remarkText: "Demo walk along the river."
            ))
            for index in 1...8 {
                let at = posted.addingTimeInterval(Double(index))
                context.insert(DailyReply(
                    id: "demo-daily-reply-many-\(index)", dailyMomentID: talkativeID, authorAccountID: "partner-synthetic", authorDisplayName: "Lina",
                    text: "Demo reply \(index): a synthetic sentence long enough to wrap onto a second line beside the photo.", createdAt: at, updatedAt: at
                ))
            }
        }

        try context.save()

        if let previews = SharedPreviewFiles.standard {
            if seedsShapes {
                for (momentID, width, height) in [(portraitID, 480, 640), (talkativeID, 640, 480)] {
                    let key = SharedPreview.dailyMomentPreviewKey(momentID: momentID)
                    if previews.data(mediaID: key) == nil,
                       let data = Self.makeSyntheticDailyPreviewJPEG(r: 0.70, g: 0.76, b: 0.84, width: width, height: height) {
                        _ = try? previews.write(data, mediaID: key)
                    }
                }
            }
            let palette: [(String, (CGFloat, CGFloat, CGFloat))] = [
                (partnerMomentID, (0.86, 0.72, 0.62)),
                (DemoSeeder.demoOwnDailyMomentID, (0.72, 0.80, 0.76)),
                (friendMomentID, (0.82, 0.78, 0.66))
            ]
            for (momentID, rgb) in palette {
                let key = SharedPreview.dailyMomentPreviewKey(momentID: momentID)
                if previews.data(mediaID: key) == nil,
                   let data = Self.makeSyntheticDailyPreviewJPEG(r: rgb.0, g: rgb.1, b: rgb.2) {
                    _ = try? previews.write(data, mediaID: key)
                }
            }
        }
    }

    private static func makeSyntheticDailyPreviewJPEG(r: CGFloat, g: CGFloat, b: CGFloat, width: Int = 320, height: Int = 240) -> Data? {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ) else { return nil }
        ctx.setFillColor(red: r, green: g, blue: b, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(red: r * 0.72, green: g * 0.72, blue: b * 0.72, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height / 3))
        ctx.setFillColor(red: 0.98, green: 0.95, blue: 0.90, alpha: 0.9)
        ctx.fillEllipse(in: CGRect(x: width / 2 - 42, y: height / 2 - 28, width: 84, height: 84))
        guard let cgImage = ctx.makeImage() else { return nil }
        return SharedPreview.render(cgImage, maxPixelSize: max(480, width, height), stripMetadata: true)?.data
    }
    #endif
}

#if DEBUG
/// Lightweight no-op engine for non-translation UI tests so they never
/// construct a real `AppleTranslationEngine` or surface missing-pack prompts
/// on unrelated screens/screenshots.
private struct UITestNoOpTranslationEngine: TranslationEngine {
    let engineTier: TranslationEngineTier = .appleHighFidelity
    let providerDisplayName: String = "Apple"

    func availability(from source: TranslationLanguage, to target: TranslationLanguage) async -> TranslationAvailability {
        .unsupported
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        throw TranslationEngineError.unsupportedLanguagePair(
            source: request.sourceLanguage,
            target: request.targetLanguage
        )
    }
}

/// Stub cloud engine injected in isolated UI-test / unit-test-host runs so
/// `TranslationCoordinator` never constructs a real `CloudAITranslationEngine`
/// or reads `AIKeychain`.
private struct UITestUnavailableCloudEngine: TranslationEngine {
    let engineTier: TranslationEngineTier = .cloudAI(modelID: "")
    let providerDisplayName: String = "Cloud AI (test)"

    func availability(from source: TranslationLanguage, to target: TranslationLanguage) async -> TranslationAvailability {
        .unsupported
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        throw AIFailure(.notSetUp, detail: "UI test stub")
    }
}

private final class UITestTranslationEngine: TranslationEngine, @unchecked Sendable {
    let engineTier: TranslationEngineTier = .appleHighFidelity
    let providerDisplayName: String = "Apple"
    private let lock = NSLock()
    private var isInstalled: Bool

    init(missingPack: Bool) {
        self.isInstalled = !missingPack
    }

    func markInstalled() {
        lock.lock()
        isInstalled = true
        lock.unlock()
    }

    func availability(from source: TranslationLanguage, to target: TranslationLanguage) async -> TranslationAvailability {
        lock.lock()
        let installed = isInstalled
        lock.unlock()
        return installed ? .installed : .supported
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        try await translateBatch([request])[0]
    }

    func translateBatch(_ requests: [TranslationRequest]) async throws -> [TranslationResult] {
        lock.lock()
        let installed = isInstalled
        lock.unlock()
        guard installed, let first = requests.first else {
            if let req = requests.first {
                throw TranslationEngineError.languagePackNotInstalled(source: req.sourceLanguage, target: req.targetLanguage)
            }
            return []
        }
        _ = first
        return requests.map { req in
            let translated = Self.translateSynthetic(req.text, to: req.targetLanguage)
            return TranslationResult(
                id: req.id,
                translatedText: translated,
                sourceLanguage: req.sourceLanguage,
                targetLanguage: req.targetLanguage,
                engineTier: engineTier,
                providerDisplayName: providerDisplayName
            )
        }
    }

    private static func translateSynthetic(_ text: String, to target: TranslationLanguage) -> String {
        let zhTable: [String: String] = [
            "Am Kamogawa war der Wind etwas kühl, aber mit dem heißen Kakao in der Hand mussten wir einfach loslachen.":
                "鸭川旁边的风有点凉，但手里捧着热可可，走着走着就笑出声了。",
            "Am Kamogawa war es kühl, aber der heiße Kakao war wunderbar.":
                "鸭川的风很凉，但热可可太好喝了。",
            "Nächsten Herbst kommen wir wieder und essen Udon an der Ecke.":
                "下次秋天再来，还去巷口那家热乌冬店。",
            "Kurz vor Sonnenuntergang riss der Himmel auf und alle Laternen gingen an.":
                "日落前云层忽然散开，桥头的灯笼一盏盏全亮了起来。",
            "Fünf ganze Tage kaum aufs Handy geschaut, nur am Fluss spazieren und heiße Nudelsuppe essen.":
                "整整五天几乎没看手机，每天就是沿着河走、找热乎乎的汤面吃。",
            "Herbst in Kyoto":
                "京都秋日",
            "An der Bäckerei an der Ecke roch es nach frischen Zimtschnecken, ich habe dir die Hälfte aufgehoben.":
                "路过街角面包店闻到刚出炉的肉桂卷，给你留了一半等回来吃。",
            "Sie stehen schon warm im Ofen.":
                "已经放进烤箱保温啦。",
            "Sunny afternoon walk along the canal with fresh coffee.":
                "午后沿着运河晒太阳散步，顺路买了杯热咖啡。",
        ]
        let enTable: [String: String] = [
            "Am Kamogawa war der Wind etwas kühl, aber mit dem heißen Kakao in der Hand mussten wir einfach loslachen.":
                "The wind by the Kamogawa was a little cool, but with hot cocoa in our hands we just burst out laughing.",
            "Am Kamogawa war es kühl, aber der heiße Kakao war wunderbar.":
                "It was cool by the Kamogawa, but the hot cocoa was wonderful.",
            "Nächsten Herbst kommen wir wieder und essen Udon an der Ecke.":
                "Next autumn we’ll come back and eat udon at the corner shop.",
            "Kurz vor Sonnenuntergang riss der Himmel auf und alle Laternen gingen an.":
                "Just before sunset the sky cleared and all the lanterns lit up.",
            "Fünf ganze Tage kaum aufs Handy geschaut, nur am Fluss spazieren und heiße Nudelsuppe essen.":
                "Five whole days barely looking at our phones, just walking by the river and eating hot noodle soup.",
            "Herbst in Kyoto":
                "Autumn in Kyoto",
            "An der Bäckerei an der Ecke roch es nach frischen Zimtschnecken, ich habe dir die Hälfte aufgehoben.":
                "Passed the corner bakery smelling fresh cinnamon rolls and saved half for you.",
            "Sie stehen schon warm im Ofen.":
                "Keeping them warm in the oven for you.",
        ]
        if target.isChinese, let hit = zhTable[text] { return hit }
        if target.primaryCode == "en", let hit = enTable[text] { return hit }
        return enTable[text] ?? "[\(target.canonicalCode)] \(text)"
    }
}
#endif
