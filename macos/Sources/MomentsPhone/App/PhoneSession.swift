import CloudKit
import Foundation
import MomentsCore
import Observation
import SwiftData
import UserNotifications

/// Everything the iPhone's pages read, opened once per launch and wired the
/// same way as on the Mac: the store and its models (`MomentsPersistence`),
/// the decisions kept in it, the memory service, `LibraryStore` with its
/// photo replica, sharing with its sync, and the chapters built from the
/// replica (`ChapterShelf`). Pages get the products (the shelf, the status,
/// the router), never the store.
@MainActor
final class PhoneSession {
    let container: ModelContainer
    let store: LibraryStore
    let shelf: ChapterShelf
    let notes: PhotoNoteService
    let status: PhoneStatus
    /// Sharing and sync; nil for an in-memory library, which never reaches
    /// iCloud.
    let sharing: SharingController?
    #if DEBUG
    /// What the demo seed made, for tests and links; nil for the person's
    /// own library and the unit-test host.
    let demo: DemoSeeder.SharedChapters?
    #endif

    private var library: PhoneLibrary?
    private var network: NetworkWatch?
    private var accountObserver: NSObjectProtocol?
    private var lookUp: @MainActor () async -> PhoneAccount.Check = { await PhoneAccount.lookUp() }
    /// A question to iCloud is out.
    private(set) var isAsking = false
    /// The sync pass a background refresh or launch waits for.
    private var passing: Task<Bool, Never>?
    /// Something asked again while a question was out, whose answer may
    /// predate it (a sign-in in Settings): ask once more after that answer.
    private var asksOnceMore = false

    #if DEBUG
    private init(container: ModelContainer, store: LibraryStore, notes: PhotoNoteService, status: PhoneStatus, sharing: SharingController?, demo: DemoSeeder.SharedChapters?) {
        self.container = container
        self.store = store
        self.notes = notes
        self.status = status
        self.sharing = sharing
        self.demo = demo
        shelf = ChapterShelf(store: store)
    }
    #else
    private init(container: ModelContainer, store: LibraryStore, notes: PhotoNoteService, status: PhoneStatus, sharing: SharingController?) {
        self.container = container
        self.store = store
        self.notes = notes
        self.status = status
        self.sharing = sharing
        shelf = ChapterShelf(store: store)
    }
    #endif

    /// Opens what this launch asks for.
    static func open(_ launch: PhoneLaunch) async throws -> PhoneSession {
        switch launch.library {
        case .own:
            return try await openOwn(library: .live())
        case .inMemory:
            #if DEBUG
            return try openInMemory(scenario: launch.scenario, startsStore: !launch.isUnitTestHost)
            #else
            return try await openOwn(library: .live())
            #endif
        }
    }

    // MARK: The person's own library

    /// How long the first screen waits for iCloud to say who is signed in
    /// before the library opens as it is.
    static let accountWait: Duration = .seconds(1)
    /// How much longer it waits when the last account seen is not the
    /// library's (`LibraryOwnership.waitsLonger`).
    static let switchWait: Duration = .seconds(8)

    /// Opens the library on this phone. Before it opens, a library iCloud
    /// says belongs to another account is moved aside and a new one starts;
    /// without an answer in time it opens as it is. Sharing connects only
    /// once iCloud confirms the library is the signed-in account's
    /// (`LibraryOwnership`). `lookUp` stands in for iCloud in tests.
    static func openOwn(
        library: PhoneLibrary,
        defaults: UserDefaults = .standard,
        lookUp: (@MainActor () async -> PhoneAccount.Check)? = nil
    ) async throws -> PhoneSession {
        try library.prepare()
        let ask: @MainActor () async -> PhoneAccount.Check = lookUp ?? { await PhoneAccount.lookUp(defaults: defaults) }
        let lookup: Task<PhoneAccount.Check, Never> = Task { @MainActor in await ask() }
        var answer: PhoneAccount.Check = await PhoneAccount.first(of: lookup, within: accountWait)
        if answer == .unknown, LibraryOwnership.waitsLonger(owner: library.owner, lastSeen: PhoneAccount.lastSeen(in: defaults)) {
            answer = await PhoneAccount.first(of: lookup, within: switchWait)
        }
        var account: String?
        if case .signedIn(let mark) = answer { account = mark }
        let decision: LibraryOwnership.Decision = LibraryOwnership.decide(owner: library.owner, account: account)
        if try library.apply(decision) != nil {
            MomentsLog.notice(.backup, "phone-library-moved-aside")
        }
        let container: ModelContainer = try library.open(notices: defaults)
        // The phone's library starts empty: no decisions to bring over from
        // settings, and no words saved before memories existed.
        LibraryDecisions.shared.configure(container: container, importingFrom: nil)
        let notes = PhotoNoteService()
        notes.loadPlaceFixes(context: container.mainContext)
        let store = LibraryStore()
        store.start(context: container.mainContext)
        let sharing = SharingController()
        let network = NetworkWatch()
        network.start()
        let status = PhoneStatus(sharing: sharing, network: network)
        status.accountHint = PhoneSession.hint(answer)
        #if DEBUG
        let session = PhoneSession(container: container, store: store, notes: notes, status: status, sharing: sharing, demo: nil)
        #else
        let session = PhoneSession(container: container, store: store, notes: notes, status: status, sharing: sharing)
        #endif
        session.library = library
        session.network = network
        session.lookUp = ask
        session.connectSharing(after: lookup)
        return session
    }

    /// Connects sharing once the launch's question to iCloud is answered,
    /// and asks again when the account or the network changes while it
    /// could not connect (and when the app comes back to the front,
    /// `askAgain`).
    private func connectSharing(after lookup: Task<PhoneAccount.Check, Never>) {
        isAsking = true
        Task { @MainActor [weak self] in
            let check: PhoneAccount.Check = await lookup.value
            self?.answered(check)
        }
        accountObserver = NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: .main) { [weak self] (_: Notification) in
            Task { @MainActor in self?.askAgain() }
        }
        network?.onReturn = { [weak self] in self?.askAgain() }
    }

    /// Asks iCloud again while sharing is not connected: the account
    /// changing, the network returning, or the app coming back to the
    /// front, where a sign-in made in Settings meanwhile may not have
    /// reached it as `CKAccountChanged`.
    func askAgain() {
        guard sharing != nil, status.connection != .connected else { return }
        guard !isAsking else {
            asksOnceMore = true
            return
        }
        isAsking = true
        let ask: @MainActor () async -> PhoneAccount.Check = self.lookUp
        Task { @MainActor [weak self] in
            let check: PhoneAccount.Check = await ask()
            self?.answered(check)
        }
    }

    private func answered(_ check: PhoneAccount.Check) {
        isAsking = false
        settle(check)
        if asksOnceMore {
            asksOnceMore = false
            askAgain()
        }
    }

    /// Sharing connects once and stays: when the account changes later, the
    /// sync engine stops on its own, and a launch that hears iCloud in time
    /// moves the library aside. Signed out, it waits for a sign-in (the account changing asks
    /// again), so the welcome gives way to the library without a relaunch.
    func settle(_ check: PhoneAccount.Check) {
        guard let sharing, let library, status.connection != .connected else { return }
        // An answer that says nothing keeps what the last one said.
        if check != .unknown { status.accountHint = Self.hint(check) }
        switch check {
        case .noICloudInThisBuild:
            // Nothing can sync: sharing only says so.
            status.connection = .connected
            sharing.configure(container: container)
        case .signedIn(let mark):
            if library.owner == nil {
                do {
                    try library.mark(owner: mark)
                } catch {
                    MomentsLog.error(.backup, "phone-library-owner-not-marked", error: error)
                    return
                }
            }
            if LibraryOwnership.maySync(owner: library.owner, account: mark) {
                status.connection = .connected
                sharing.configure(container: container)
            } else if status.connection != .otherAccount {
                status.connection = .otherAccount
                MomentsLog.notice(.sharing, "phone-library-of-another-account")
            }
        case .signedOut:
            // Another account's library stays aside from sync either way
            // until a launch moves it; signed out, the welcome shows.
            if status.connection == .otherAccount { status.connection = .unknown }
        case .unknown:
            break
        }
    }

    // MARK: In the background, and notifications

    /// Fetches and sends once and waits for that pass, up to `limit`: what a
    /// background refresh or a launch for iCloud's push has time for. A
    /// launch made for it may still be asking iCloud or reading its share,
    /// so it waits for that first. Callers at the same time share one pass.
    /// False at once when nothing is shared here, the phone is offline or
    /// sharing failed to read; false when the pass did not end in time or
    /// the task was cancelled (the system's time ran out).
    @discardableResult
    func syncOnce(within limit: Duration) async -> Bool {
        if let passing { return await passing.value }
        let pass: Task<Bool, Never> = Task { @MainActor [weak self] in
            guard let self else { return false }
            return await self.runOnePass(within: limit)
        }
        passing = pass
        let ended: Bool = await withTaskCancellationHandler {
            await pass.value
        } onCancel: {
            pass.cancel()
        }
        passing = nil
        return ended
    }

    private func runOnePass(within limit: Duration) async -> Bool {
        guard let sharing, network?.isOnline != false else { return false }
        let clock = ContinuousClock()
        let deadline: ContinuousClock.Instant = clock.now + limit
        let failedBefore: String? = sharing.lastErrorCode
        while clock.now < deadline, isAsking || (status.connection == .connected && sharing.phase == .checking && sharing.lastErrorCode == failedBefore) {
            do {
                try await Task.sleep(for: .milliseconds(200))
            } catch {
                return false
            }
        }
        guard status.connection == .connected else { return false }
        switch sharing.phase {
        case .shared, .invited: break
        case .unavailable, .checking, .signedOut, .notShared: return false
        }
        return await Self.waitForPass(within: deadline - clock.now, start: { sharing.syncNow() }, status: { sharing.sync })
    }

    /// Starts a pass and waits until the status says it ended: it ran, or
    /// it stopped on an error. One already running when it starts ends
    /// first, and the one asked for runs after it. A pass short enough to
    /// fall between two looks still counts: its time or error changed.
    /// False when `limit` passed or the task was cancelled.
    static func waitForPass(
        within limit: Duration,
        poll: Duration = .milliseconds(200),
        start: () -> Void,
        status: () -> CloudSyncEngine.Status
    ) async -> Bool {
        var seen: CloudSyncEngine.Status = status()
        let endsNeeded: Int = seen.isSyncing ? 2 : 1
        var ends: Int = 0
        start()
        let clock = ContinuousClock()
        let deadline: ContinuousClock.Instant = clock.now + limit
        while clock.now < deadline {
            do {
                try await Task.sleep(for: poll)
            } catch {
                return false
            }
            let now: CloudSyncEngine.Status = status()
            let changed: Bool = now.lastSync != seen.lastSync || now.lastErrorCode != seen.lastErrorCode
            if seen.isSyncing && !now.isSyncing {
                ends += 1
            } else if changed {
                // A whole pass between two looks (and maybe the next begun).
                ends += 1
            }
            seen = now
            if ends >= endsNeeded { return true }
        }
        return false
    }

    /// Asks once to send notifications, when the first shared chapter is
    /// here (`PhoneStatusRule.asksForNotifications`); the system shows its
    /// question only while the answer is undecided. Only the person's own
    /// library asks: the demo states and tests never put the question up.
    func askForNotificationsIfUndecided() async {
        guard sharing != nil else { return }
        let center: UNUserNotificationCenter = .current()
        guard await center.notificationSettings().authorizationStatus == .notDetermined else { return }
        do {
            let granted: Bool = try await center.requestAuthorization(options: [.alert, .sound])
            MomentsLog.notice(.sharing, granted ? "phone-notifications-allowed" : "phone-notifications-declined")
        } catch {
            MomentsLog.error(.sharing, "phone-notifications-not-asked", error: error)
        }
    }

    /// How the account shows while sharing has not read it: a phone iCloud
    /// could not answer for shows its library.
    static func hint(_ check: PhoneAccount.Check) -> SyncStatusFacts.Account {
        switch check {
        case .noICloudInThisBuild: .unavailableInThisBuild
        case .signedOut: .signedOut
        case .signedIn, .unknown: .signedIn
        }
    }

    // MARK: Demo states and tests

    #if DEBUG
    /// An in-memory library: empty for the unit-test host, else seeded for
    /// `scenario` from the synthetic demo data. Nothing here reaches iCloud
    /// or the phone's own library.
    static func openInMemory(scenario: DemoScenario?, startsStore: Bool = true) throws -> PhoneSession {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        LibraryDecisions.shared.configure(container: container, importingFrom: nil)
        var demo: DemoSeeder.SharedChapters?
        if let scenario, scenario.hasChapters {
            demo = try DemoSeeder.seedSharedChapters(context: container.mainContext, unsent: scenario.unsentMemories)
        }
        // Demo memories never go to a model.
        let notes = PhotoNoteService(makeOrganizers: { [] })
        let store = LibraryStore()
        if startsStore { store.start(context: container.mainContext) }
        let facts: SyncStatusFacts = scenario?.facts ?? SyncStatusFacts(account: .unavailableInThisBuild)
        let status = PhoneStatus(fixed: facts, unsentMemoryIDs: Set(demo?.unsentMemoryIDs ?? []))
        return PhoneSession(container: container, store: store, notes: notes, status: status, sharing: nil, demo: demo)
    }
    #endif
}

/// The app's state: opening, open, or the store could not open.
@MainActor
@Observable
final class PhoneApp {
    enum State {
        case opening
        case open(PhoneSession)
        case failed
    }

    private(set) var state: State = .opening
    let router = PhoneRouter()
    @ObservationIgnored let launch: PhoneLaunch
    /// The one opening of this launch, which later callers wait for.
    @ObservationIgnored private var opening: Task<Void, Never>?

    init(launch: PhoneLaunch) {
        self.launch = launch
        if let link = launch.link { router.hold(link) }
    }

    var session: PhoneSession? {
        if case .open(let session) = state { return session }
        return nil
    }

    /// Opens the session once. The unit-test host opens one too, empty and
    /// in memory, so nothing in it waits on a library.
    /// Started by the app delegate as the launch begins; the first page
    /// and a background refresh wait for the same opening.
    func start() async {
        if let opening {
            await opening.value
            return
        }
        let launch: PhoneLaunch = launch
        let task: Task<Void, Never> = Task { @MainActor [weak self] in
            do {
                let session: PhoneSession = try await PhoneSession.open(launch)
                self?.state = .open(session)
            } catch {
                MomentsLog.error(.app, "phone-store-unavailable", error: error)
                self?.state = .failed
            }
        }
        opening = task
        await task.value
    }

    /// A launch that could not open (in the background before the phone
    /// was first unlocked, say) opens again when the app comes to the
    /// front, instead of showing that the store is unavailable.
    func reopenIfFailed() async {
        guard case .failed = state else { return }
        opening = nil
        state = .opening
        await start()
    }

    /// A background refresh the system grants now and then: books the
    /// next, opens the session if this launch has not yet, then fetches and
    /// sends once (`PhoneBackground`).
    func refreshInBackground() async {
        PhoneBackground.bookRefresh()
        await start()
        await session?.syncOnce(within: PhoneBackground.refreshBudget)
    }

    /// Opens a link from a notification: now if the chapters hold it, else
    /// once they do.
    func open(_ link: PageLink) {
        guard let session else {
            router.hold(link)
            return
        }
        router.open(link, in: session.shelf)
    }
}
