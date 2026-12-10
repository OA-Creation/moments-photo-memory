// high-risk: sharing: invitations, which trips are shared, joining and stopping
#if os(macOS)
import AppKit
#endif
import CloudKit
import Foundation
import MomentsCore
import Observation
import Security
import SwiftData

/// Everything the Sharing page and the trip "Share" actions need: whether
/// sharing can work on this Mac, who is on the share, which trips are shared,
/// and how syncing is going. It owns the one `CloudSyncEngine` this Mac runs.
///
/// Nothing touches iCloud until the app is built with a CloudKit container
/// (Info.plist key `MomentsCloudKitContainerIdentifier` and the matching
/// iCloud entitlement, which only the signed build carries) and the person is
/// signed in to iCloud. Unit tests and the unsigned
/// CI build therefore never reach CloudKit.
@MainActor
@Observable
final class SharingController {
    enum Phase: Equatable {
        /// This build has no CloudKit container (CI, tests, unsigned builds).
        case unavailable
        case checking
        case signedOut
        /// Signed in, nothing shared yet.
        case notShared
        /// The owner made the share; the partner has not accepted yet.
        case invited
        /// Both are on the share. `isOwner` is false on the partner's Mac.
        case shared(isOwner: Bool)
    }

    static let containerInfoKey = "MomentsCloudKitContainerIdentifier"
    static let zoneName = SyncStateStore.defaultZoneName

    /// The controller the app delegate hands invitations to.
    static weak var current: SharingController?

    private(set) var phase: Phase = .checking
    /// Why an iCloud account check could not confirm an account (offline,
    /// busy, other), or why iCloud is restricted on this Mac. Kept apart from
    /// `Phase` so iPhone's switches over `Phase` stay untouched.
    private(set) var accountProblem: SharingAccountProblem?
    /// A trip someone pressed "Share" on before sharing was set up; the
    /// Sharing page starts with it chosen.
    private(set) var preselectedTripIDs: Set<String> = []
    private(set) var sharedTripIDs: Set<String> = []
    private(set) var sync = CloudSyncEngine.Status()
    private(set) var partnerJoinedAt: Date?
    private(set) var lastError: String?
    /// The codes of `lastError`, for diagnostics ("CKErrorDomain/9").
    private(set) var lastErrorCode: String?
    /// The partner opened an invitation link: joining, or why it failed.
    /// Shown on the first screen, where a new library has nothing else.
    private(set) var joining: Joining?
    private var lastInvitation: CKShare.Metadata?
    #if DEBUG
    /// The last failure as thrown, for the sharing lab: it answers with
    /// CloudKit's own words (code, "Retry after"), not the sentence shown
    /// on the page, so it can tell a passing failure from a lasting one.
    @ObservationIgnored private var labLastFailure: (any Error)?
    #endif
    /// Leaving or ending the share is under way; its buttons wait.
    private(set) var isExiting = false
    /// Why the last try to leave or end the share left the person in it
    /// (no connection, refused, or changes that could not be sent first).
    private(set) var exitProblem: ShareExit.Reason?
    /// Only the sharing lab and the UI tests set this (debug builds): as if
    /// this Mac had no connection. Syncing stays stopped, and each step of
    /// leaving or ending the share that would ask iCloud fails as CloudKit
    /// fails offline.
    private(set) var pretendsOffline = false
    /// Only the sharing lab sets this (debug builds): iCloud refuses the
    /// next request of leaving or ending the share, as when it is busy,
    /// while syncing goes on as usual.
    @ObservationIgnored private var refusesNextExit = false
    #if DEBUG
    /// Only the sharing lab sets this (debug builds): every account check
    /// sees iCloud as signed out until set back to real.
    @ObservationIgnored private var pretendsAccountSignedOut = false
    #endif

    enum Joining: Equatable {
        case inProgress
        case failed(String?)
    }

    private var modelContainer: ModelContainer?
    private var cloud: CKContainer?
    private var accounts: SyncAccountMap?
    private var settingsStore: SyncStateStore?
    private var settings = SyncStateStore.Settings()
    private var engine: CloudSyncEngine?
    /// The engine's own context: its saves are fetched changes, not edits.
    private var engineContextID: ObjectIdentifier?
    private var saveObserver: NSObjectProtocol?
    private var activationObserver: NSObjectProtocol?
    private var accountObserver: NSObjectProtocol?
    /// Whether the Mac's connection is watched (``observeNetwork()``).
    private var watchesNetwork = false
    /// Whether `lastError`/`lastErrorCode` came from an account check (cleared
    /// when a later check succeeds, leaving invite/exit errors alone).
    @ObservationIgnored private var lastErrorFromAccountCheck = false
    /// Runs at most one account check at a time and holds checks while
    /// leaving, stopping, cleaning up an ended share, or accepting.
    @ObservationIgnored private var accountCheckQueue = SharingAccountCheckQueue()
    /// The account-check loop currently running, if any.
    @ObservationIgnored private var runningAccountCheck: Task<Void, Never>?
    /// Coming to the front reads the zone when the existing running engine
    /// stays in place (kept across coalesced requests).
    @ObservationIgnored private var readZoneAfterAccountCheck = false
    /// A pass asked to read the zone directly, kept when a later pass
    /// replaces it before it ran.
    private var readZoneOnNextPass = false
    private var pendingReconcile: Task<Void, Never>?
    /// True on the iPhone app: syncs push-only through `PhoneSyncWriter`, never
    /// reconciling or creating a zone.
    @ObservationIgnored let phonePushOnly: Bool
    /// Synced rows saved since the last reconcile was handed its changes,
    /// so the engine reads only those again.
    private var unsyncedChanges = SyncLocalChanges()
    /// Explicit local saves and hand deletions reported by the iPhone app
    /// (`PhoneActions`) since the last phone sync pass.
    private var pendingPhoneSaved = Set<SyncRecordKey>()
    private var pendingPhoneDeleted = Set<SyncRecordKey>()

    init(phonePushOnly: Bool = SharingController.defaultPhonePushOnly) {
        self.phonePushOnly = phonePushOnly
    }

    nonisolated private static var defaultPhonePushOnly: Bool {
        #if os(iOS)
        return true
        #else
        return false
        #endif
    }
    /// The sync under way, if any.
    private var runningSync: Task<Void, Never>?
    /// Reconciles of ``scheduleSync(after:)`` inside the engine: one that a
    /// newer one cancelled still finishes its reconcile.
    private var reconcilesInFlight = 0
    /// Asking whether the share is still there after a restore: one
    /// question at a time.
    private var confirmingShare = false
    /// Sync passes handed to the engine so far, and how many have ended.
    /// They run one after another, so pass number n has ended once
    /// `syncPassesEnded >= n`: what the iPhone's background refresh waits
    /// on (`PhoneSession.syncOnce`).
    @ObservationIgnored private(set) var syncPassesStarted = 0
    @ObservationIgnored private(set) var syncPassesEnded = 0
    /// Whether the most recently finished pass actually ran on an active
    /// `CKSyncEngine` (`CloudSyncEngine.syncNow` returned true). False when
    /// `syncNow` returned immediately with no engine (stopped, needs update).
    @ObservationIgnored private(set) var lastSyncPassRan = false

    /// The container identifier from Info.plist, if this build has a real one.
    static var configuredContainerIdentifier: String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: containerInfoKey) as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("iCloud."), !trimmed.contains("$("),
              // Every build has the Info.plist key; only a signed one may
              // use the container (CloudKit stops an app that isn't
              // entitled). Tests never reach iCloud.
              isEntitled(toContainer: trimmed),
              NSClassFromString("XCTestCase") == nil else { return nil }
        return trimmed
    }

    private static func isEntitled(toContainer identifier: String) -> Bool {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-identifiers" as CFString, nil),
              let containers = value as? [String] else { return false }
        return containers.contains(identifier)
        #else
        // iOS has no public way to read the app's own entitlements. An
        // installed iOS app is signed with them, but an unsigned simulator
        // build is not: the iPhone app must settle how it keeps such builds
        // away from CloudKit before it uses the container.
        return true
        #endif
    }

    /// An invitation opened before the main window set the controller up.
    static var pendingInvitation: CKShare.Metadata?

    /// Sync state lives next to the library it describes, so two builds
    /// with different libraries (a side-by-side test build and the release
    /// build) never share one CKSyncEngine state.
    static var stateRoot: URL? {
        stateRoot(storeFolder: MomentsPersistence.defaultStoreFolder())
    }

    static func stateRoot(storeFolder: URL) -> URL {
        storeFolder.appending(path: "Sync", directoryHint: .isDirectory)
    }

    /// The trips this Mac shares, and whether it receives shared trips, from
    /// the saved sync settings and this session, so it is known at launch
    /// before iCloud answers. Regrouping and the chapter judge leave shared
    /// trips alone. Test processes never read the real library folder.
    static func sharingOnThisMac(context: ModelContext) -> TripRegrouping.Sharing {
        var sharing = TripRegrouping.Sharing(
            tripIDs: current?.sharedTripIDs ?? [],
            receivesShares: current?.phase == .shared(isOwner: false)
        )
        guard !AppIdentityMigration.isTestProcess, let root = stateRoot else { return sharing }
        let saved = SyncStateStore.sharingOnThisMac(root: root)
        sharing.tripIDs.formUnion(saved.ownerTripIDs)
        sharing.receivesShares = sharing.receivesShares || saved.receivesShares
        if saved.ownerSharesEverything {
            let all: [Trip] = (try? context.fetch(FetchDescriptor<Trip>())) ?? []
            sharing.tripIDs.formUnion(all.map(\.id))
            sharing.sharesEverything = true
        }
        return sharing
    }

    func configure(container: ModelContainer) {
        guard modelContainer == nil else { return }
        modelContainer = container
        Self.current = self
        #if DEBUG
        // UI tests: this chapter shows as recorded together. Nothing talks to iCloud.
        if let tripID = UserDefaults.standard.string(forKey: "MomentsUITestSharedChapter"), !tripID.isEmpty {
            sharedTripIDs.insert(tripID)
        }
        if Self.uiTestStorageFull {
            phase = .shared(isOwner: true)
            // With `-MomentsUITestSyncTrouble` as well, a sync problem the
            // full iCloud's line goes before.
            sync = CloudSyncEngine.Status(pendingCount: 3, trouble: Self.uiTestSyncTrouble, storageFull: true)
            return
        }
        if let trouble = Self.uiTestSyncTrouble {
            // The owner's page as if syncing had run into this.
            phase = .shared(isOwner: true)
            sync = CloudSyncEngine.Status(lastSync: Date.now.addingTimeInterval(-600), trouble: trouble)
            return
        }
        if Self.uiTestLeaveOffline {
            // The partner's page with 3 changes not sent yet, and no
            // connection: Leave asks first, and neither way leaves.
            phase = .shared(isOwner: false)
            sync = CloudSyncEngine.Status(pendingCount: 3)
            settings.role = .participant
            settings.zoneOwnerName = "ui-test-owner"
            pretendsOffline = true
            return
        }
        if Self.uiTestNeedsUpdate {
            phase = .shared(isOwner: true)
            sync = CloudSyncEngine.Status(pendingCount: 2, needsUpdate: true)
            return
        }
        if let problem = Self.uiTestAccountProblem {
            switch problem {
            case "signedOut":
                phase = .signedOut
                accountProblem = nil
                return
            case "restricted":
                phase = .signedOut
                accountProblem = .restricted
                return
            default:
                if let parsed = SharingAccountProblem(rawValue: problem), parsed != .restricted {
                    phase = .checking
                    accountProblem = parsed
                    return
                }
            }
        }
        #endif
        guard let identifier = Self.configuredContainerIdentifier else {
            phase = .unavailable
            return
        }
        cloud = CKContainer(identifier: identifier)
        #if os(macOS)
        observeActivation()
        observeAccountChanges()
        observeNetwork()
        #endif
        Task {
            await refresh()
            if let invitation = Self.pendingInvitation {
                Self.pendingInvitation = nil
                await accept(invitation)
            }
        }
    }

    #if DEBUG
    /// UI tests: the Sharing page as if iCloud refused saves for lack of
    /// storage. Nothing talks to iCloud.
    static let uiTestStorageFull = ProcessInfo.processInfo.arguments.contains("-MomentsUITestStorageFull")
    /// UI tests: the partner's Sharing page with changes not sent yet, and
    /// no connection. Nothing talks to iCloud.
    static let uiTestLeaveOffline = ProcessInfo.processInfo.arguments.contains("-MomentsUITestLeaveOffline")
    /// UI tests and the release tour: the Sharing page as if syncing had run
    /// into this trouble (`-MomentsUITestSyncTrouble offline`). Nothing talks
    /// to iCloud.
    static let uiTestSyncTrouble: SyncTrouble? = UserDefaults.standard.string(forKey: "MomentsUITestSyncTrouble")
        .flatMap { (name: String) -> SyncTrouble? in SyncTrouble(rawValue: name) }
    /// UI tests: the Sharing page as if the zone held a newer sync format than
    /// this build reads. Nothing talks to iCloud.
    static let uiTestNeedsUpdate = ProcessInfo.processInfo.arguments.contains("-MomentsUITestNeedsUpdate")
    /// UI tests and the release tour: the Sharing page as if checking the
    /// iCloud account gave this state (`-MomentsUITestAccountProblem signedOut|offline|busy|other|restricted`).
    /// Nothing talks to iCloud.
    static let uiTestAccountProblem: String? = UserDefaults.standard.string(forKey: "MomentsUITestAccountProblem")
    #endif

    /// Maps a `CKAccountStatus` (and, when `.available`, the user record name)
    /// into `SharingAccountAnswer`.
    nonisolated static func accountAnswer(status: CKAccountStatus, userRecordName: String? = nil) -> SharingAccountAnswer {
        switch status {
        case .available:
            if let userRecordName, !userRecordName.isEmpty {
                return .signedIn(userRecordName)
            }
            return .couldNotTell(.other)
        case .noAccount:
            return .signedOut
        case .restricted:
            return .restricted
        case .temporarilyUnavailable:
            return .needsSignInAgain
        case .couldNotDetermine:
            return .couldNotTell(.other)
        @unknown default:
            return .couldNotTell(.other)
        }
    }

    /// Maps an error thrown while checking the iCloud account into
    /// `SharingAccountAnswer`, using `SyncTrouble.of(_:)`.
    nonisolated static func accountAnswer(error: any Error) -> SharingAccountAnswer {
        SharingAccountAnswer.from(error: error)
    }

    /// Reads the iCloud account and the share, and starts syncing if there is
    /// something to sync.
    func refresh() async {
        guard cloud != nil, Self.stateRoot != nil else {
            phase = .unavailable
            return
        }
        await checkAccountAndWait(depth: .fetchUserID)
    }

    #if os(macOS)
    /// The Sharing section of Settings appeared: check account status first
    /// (without re-fetching `userRecordID()` when an account is already settled).
    func settingsOpened() {
        guard cloud != nil else { return }
        requestAccountCheck(.statusFirst)
    }

    /// The person pressed "Check Again" on the Sharing page: always ask iCloud
    /// in full, including `userRecordID()`.
    func checkAccountNow() {
        guard cloud != nil else { return }
        if phase == .checking { accountProblem = nil }
        requestAccountCheck(.fetchUserID)
    }

    /// The Mac app came to the front: check account status first, and if the
    /// existing running engine stays in place, read the zone directly as before.
    func appBecameActive() {
        guard cloud != nil else { return }
        requestAccountCheck(.statusFirst, readZoneIfKept: true)
    }
    #else
    /// The iPhone app came to the front (or finished a cold-launch refresh
    /// pass): read the zone directly. With no engine (nothing shared, or the
    /// account not yet confirmed) nothing is asked.
    func appBecameActive() async {
        guard let engine else { return }
        await engine.readZoneDirectly()
    }
    #endif

    private func requestAccountCheck(_ depth: SharingAccountCheckQueue.Depth, readZoneIfKept: Bool = false) {
        guard cloud != nil else { return }
        if readZoneIfKept { readZoneAfterAccountCheck = true }
        guard let startDepth = accountCheckQueue.request(depth) else { return }
        launchAccountCheck(initialDepth: startDepth)
    }

    private func launchAccountCheck(initialDepth: SharingAccountCheckQueue.Depth) {
        runningAccountCheck = Task { @MainActor [weak self] in
            guard let self else { return }
            var next: SharingAccountCheckQueue.Depth? = initialDepth
            while let depth = next {
                let readZone = self.readZoneAfterAccountCheck
                self.readZoneAfterAccountCheck = false
                let deferred = await self.performAccountCheck(depth: depth, readZoneIfKept: readZone, allowWhilePaused: false)
                next = self.accountCheckQueue.finish(deferredBecausePaused: deferred ? depth : nil)
            }
            self.runningAccountCheck = nil
        }
    }

    private func resumeAccountChecks() {
        guard let startDepth = accountCheckQueue.resume() else { return }
        launchAccountCheck(initialDepth: startDepth)
    }

    private func checkAccountAndWait(depth: SharingAccountCheckQueue.Depth) async {
        requestAccountCheck(depth)
        while let task = runningAccountCheck {
            await task.value
        }
    }

    /// Checks the iCloud account and applies `SharingAccountCheck.decide`.
    /// Returns true when the check bailed out because checks were paused
    /// mid-flight (leaving, stopping, share ended, or accepting).
    private func performAccountCheck(
        depth: SharingAccountCheckQueue.Depth,
        readZoneIfKept: Bool,
        allowWhilePaused: Bool
    ) async -> Bool {
        guard let cloud, let root = Self.stateRoot else {
            phase = .unavailable
            return false
        }
        #if DEBUG
        if pretendsAccountSignedOut {
            if !allowWhilePaused, accountCheckQueue.isPaused { return true }
            await dropAccount()
            if !allowWhilePaused, accountCheckQueue.isPaused { return true }
            phase = .signedOut
            accountProblem = nil
            return false
        }
        #endif

        let accountInUse = accounts?.currentAccountID
        let hasRole = settings.role != nil
        let engineRunning = engine != nil
        let fetchUserID = SharingAccountCheck.shouldFetchUserRecordID(
            depth: depth,
            accountInUse: accountInUse,
            hasRole: hasRole,
            engineRunning: engineRunning
        )

        let answer: SharingAccountAnswer
        var caughtError: (any Error)?
        do {
            let status = try await cloud.accountStatus()
            if !allowWhilePaused, accountCheckQueue.isPaused { return true }
            if status == .available, !fetchUserID, let current = accountInUse {
                // Already settled on this account: skip userRecordID() and
                // refreshOwnerShare().
                answer = .signedIn(current)
            } else if status == .available {
                let userID = try await cloud.userRecordID().recordName
                if !allowWhilePaused, accountCheckQueue.isPaused { return true }
                answer = Self.accountAnswer(status: status, userRecordName: userID)
            } else {
                answer = Self.accountAnswer(status: status)
            }
        } catch {
            if !allowWhilePaused, accountCheckQueue.isPaused { return true }
            caughtError = error
            answer = Self.accountAnswer(error: error)
        }

        let liveAccount = accounts?.currentAccountID
        let liveHasRole = settings.role != nil
        let liveEngineRunning = engine != nil
        let decision = SharingAccountCheck.decide(
            answer: answer,
            accountInUse: liveAccount,
            hasRole: liveHasRole,
            engineRunning: liveEngineRunning
        )

        switch decision {
        case .keepRunning:
            accountProblem = nil
            clearAccountCheckError()
            if readZoneIfKept, let engine {
                await engine.readZoneDirectly()
            }

        case .keepNotShared:
            accountProblem = nil
            clearAccountCheckError()
            if depth == .fetchUserID, let accountID = liveAccount, let store = settingsStore {
                await rediscoverRoleWhileNotShared(accountID: accountID, store: store, allowWhilePaused: allowWhilePaused)
                if !allowWhilePaused, accountCheckQueue.isPaused { return true }
            }

        case .reconnect(let accountID):
            await loadAccount(accountID: accountID, root: root, allowWhilePaused: allowWhilePaused)
            if !allowWhilePaused, accountCheckQueue.isPaused { return true }

        case .switchAccount(let accountID):
            #if !os(macOS)
            // On iPhone, PhoneSession owns account switches and moves the
            // library aside first; never switch accounts inside SharingController.
            if liveAccount != nil, liveAccount != accountID {
                return false
            }
            #endif
            if liveAccount != nil || engine != nil {
                await dropAccount()
                if !allowWhilePaused, accountCheckQueue.isPaused { return true }
            }
            await loadAccount(accountID: accountID, root: root, allowWhilePaused: allowWhilePaused)
            if !allowWhilePaused, accountCheckQueue.isPaused { return true }

        case .signOut(let problem):
            await dropAccount()
            if !allowWhilePaused, accountCheckQueue.isPaused { return true }
            phase = .signedOut
            accountProblem = problem

        case .keepCurrentAndNoteError:
            noteAccountCheckDiagnosticOnly(caughtError)

        case .showProblem(let problem):
            phase = .checking
            accountProblem = problem
            noteAccountCheckFailure(caughtError)
        }
        return false
    }

    private func loadAccount(accountID: String, root: URL, allowWhilePaused: Bool) async {
        let folder = SyncStateStore.accountFolder(root: root, accountID: accountID)
        do {
            let store = try SyncStateStore(folder: folder)
            settingsStore = store
            settings = store.loadSettings()
            accounts = SyncAccountMap(currentAccountID: accountID, partnerAccountID: settings.partnerAccountID)
            if case .selectedTrips(let ids) = settings.scope {
                sharedTripIDs = ids
            } else {
                sharedTripIDs = []
            }
            switch settings.role {
            case .owner?:
                try await refreshOwnerShare()
                if !allowWhilePaused, accountCheckQueue.isPaused { return }
                if settings.role == .owner {
                    try startEngine(folder: folder)
                }
            case .participant?:
                phase = .shared(isOwner: false)
                try startEngine(folder: folder)
            case nil:
                try await discoverRole(accountID: accountID, store: store, allowWhilePaused: allowWhilePaused)
                if !allowWhilePaused, accountCheckQueue.isPaused { return }
            }
            accountProblem = nil
            clearAccountCheckError()
        } catch {
            handleLoadAccountFailure(error)
        }
    }

    private func handleLoadAccountFailure(_ error: any Error) {
        switch Self.accountAnswer(error: error) {
        case .signedOut, .needsSignInAgain:
            accounts = nil
            settingsStore = nil
            settings = SyncStateStore.Settings()
            sharedTripIDs = []
            phase = .signedOut
            accountProblem = nil
            clearAccountCheckError()
        case .restricted:
            accounts = nil
            settingsStore = nil
            settings = SyncStateStore.Settings()
            sharedTripIDs = []
            phase = .signedOut
            accountProblem = .restricted
            clearAccountCheckError()
        case .couldNotTell(let problem):
            if phase == .checking {
                accounts = nil
                settingsStore = nil
                settings = SyncStateStore.Settings()
                sharedTripIDs = []
                accountProblem = problem
            }
            noteAccountCheckFailure(error)
        case .signedIn:
            if phase == .checking, accountProblem == nil { accountProblem = .other }
            noteAccountCheckFailure(error)
        }
    }

    /// Re-checks CloudKit when an explicit full account check runs while this
    /// device has no local sharing role yet (for example, after the partner
    /// accepts on another device). Transient failures leave `.notShared` alone
    /// and record only the diagnostic error code.
    private func rediscoverRoleWhileNotShared(accountID: String, store: SyncStateStore, allowWhilePaused: Bool) async {
        guard settings.role == nil, settingsStore === store else { return }
        do {
            try await discoverRole(accountID: accountID, store: store, allowWhilePaused: allowWhilePaused)
        } catch {
            noteAccountCheckDiagnosticOnly(error)
        }
    }

    /// Inspects the signed-in account's private and shared CloudKit databases,
    /// hands the observations to `ShareRoleDiscovery.infer(from:)`, saves any
    /// discovered sharing settings locally, and starts the sync engine.
    private func discoverRole(accountID: String, store: SyncStateStore, allowWhilePaused: Bool) async throws {
        guard let cloud else {
            phase = .notShared
            sharedTripIDs = []
            return
        }
        let ownZoneID = CKRecordZone.ID(zoneName: Self.zoneName, ownerName: CKCurrentUserDefaultName)
        var privateZones: [ShareRoleDiscovery.PrivateZone] = []
        if let share = try await fetchZoneWideShare(in: cloud.privateCloudDatabase, zoneID: ownZoneID) {
            if !allowWhilePaused, accountCheckQueue.isPaused { return }
            if let tripIDs = try await fetchSharedTripIDs(in: cloud.privateCloudDatabase, zoneID: ownZoneID) {
                privateZones.append(Self.privateZoneObservation(zoneName: Self.zoneName, share: share, tripIDs: tripIDs))
            }
        }
        if !allowWhilePaused, accountCheckQueue.isPaused { return }

        let allSharedZones = try await cloud.sharedCloudDatabase.allRecordZones()
        if !allowWhilePaused, accountCheckQueue.isPaused { return }
        var sharedZones: [ShareRoleDiscovery.SharedZone] = []
        for zone in allSharedZones {
            let share: CKShare?
            if zone.zoneID.zoneName == Self.zoneName {
                share = try await fetchZoneWideShare(in: cloud.sharedCloudDatabase, zoneID: zone.zoneID)
                if !allowWhilePaused, accountCheckQueue.isPaused { return }
            } else {
                share = nil
            }
            sharedZones.append(Self.sharedZoneObservation(zone: zone, share: share))
        }

        // Another action (accept, stop, leave, account switch) may have changed
        // local state while iCloud answered.
        guard settings.role == nil, settingsStore === store else { return }
        let snapshot = ShareRoleDiscovery.Snapshot(
            currentAccountID: accountID,
            zoneName: Self.zoneName,
            privateZones: privateZones,
            sharedZones: sharedZones
        )
        let outcome = ShareRoleDiscovery.infer(from: snapshot)
        switch outcome {
        case .none:
            phase = .notShared
            sharedTripIDs = []
        case .owner(let partnerAccountID, let partnerJoined, _, let discoveredTripIDs):
            if let discovered = ShareRoleDiscovery.settings(for: outcome, currentAccountID: accountID, zoneName: Self.zoneName) {
                settings = discovered
                try store.saveSettings(settings)
            }
            accounts = SyncAccountMap(currentAccountID: accountID, partnerAccountID: partnerAccountID)
            sharedTripIDs = discoveredTripIDs
            phase = partnerJoined ? .shared(isOwner: true) : .invited
            MomentsLog.notice(.sharing, partnerJoined ? "share-role-discovered-owner" : "share-role-discovered-invited")
            try startEngine(folder: store.folder)
        case .participant:
            if let discovered = ShareRoleDiscovery.settings(for: outcome, currentAccountID: accountID, zoneName: Self.zoneName) {
                settings = discovered
                try store.saveSettings(settings)
            }
            accounts = SyncAccountMap(currentAccountID: accountID, partnerAccountID: settings.partnerAccountID)
            sharedTripIDs = []
            phase = .shared(isOwner: false)
            MomentsLog.notice(.sharing, "share-role-discovered-participant")
            try startEngine(folder: store.folder)
        }
    }

    private func fetchZoneWideShare(in database: CKDatabase, zoneID: CKRecordZone.ID) async throws -> CKShare? {
        let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID)
        do {
            return try await database.record(for: shareID) as? CKShare
        } catch let error as CKError where Self.meansShareIsGone(error.code) {
            return nil
        }
    }

    /// Reads the trip IDs currently stored in the owner's shared zone, or nil
    /// if the zone disappeared while reading.
    private func fetchSharedTripIDs(in database: CKDatabase, zoneID: CKRecordZone.ID) async throws -> Set<String>? {
        let query = CKQuery(recordType: SyncRecordType.trip.rawValue, predicate: NSPredicate(value: true))
        var ids = Set<String>()
        do {
            var page = try await database.records(
                matching: query,
                inZoneWith: zoneID,
                desiredKeys: [SyncSchema.idField],
                resultsLimit: CKQueryOperation.maximumResults
            )
            while true {
                for (_, result) in page.matchResults {
                    switch result {
                    case .success(let record):
                        if let id = Self.tripID(from: record) { ids.insert(id) }
                    case .failure(let error):
                        if let ckError = error as? CKError, ckError.code == .unknownItem { continue }
                        throw error
                    }
                }
                guard let cursor = page.queryCursor else { break }
                page = try await database.records(
                    continuingMatchFrom: cursor,
                    desiredKeys: [SyncSchema.idField],
                    resultsLimit: CKQueryOperation.maximumResults
                )
            }
            return ids
        } catch let error as CKError where error.code == .zoneNotFound || error.code == .userDeletedZone {
            return nil
        } catch let error as CKError where error.code == .unknownItem {
            return []
        }
    }

    /// Converts a private-database `CKShare` and its zone's trip IDs into a
    /// pure `ShareRoleDiscovery.PrivateZone` observation.
    nonisolated static func privateZoneObservation(
        zoneName: String,
        share: CKShare?,
        tripIDs: Set<String> = []
    ) -> ShareRoleDiscovery.PrivateZone {
        guard let share else {
            return ShareRoleDiscovery.PrivateZone(zoneName: zoneName, hasShare: false, tripIDs: tripIDs)
        }
        let participants = share.participants.map { participant in
            ShareRoleDiscovery.Participant(
                accountID: participant.userIdentity.userRecordID?.recordName,
                isOwner: participant.role == .owner,
                isAccepted: participant.acceptanceStatus == .accepted
            )
        }
        return ShareRoleDiscovery.PrivateZone(
            zoneName: zoneName,
            hasShare: true,
            participants: participants,
            shareCreatedAt: share.creationDate,
            tripIDs: tripIDs
        )
    }

    /// Converts a shared-database `CKRecordZone` and its optional zone-wide
    /// `CKShare` into a pure `ShareRoleDiscovery.SharedZone` observation.
    nonisolated static func sharedZoneObservation(
        zone: CKRecordZone,
        share: CKShare?
    ) -> ShareRoleDiscovery.SharedZone {
        ShareRoleDiscovery.SharedZone(
            zoneName: zone.zoneID.zoneName,
            ownerName: zone.zoneID.ownerName,
            hasShare: share != nil,
            shareOwnerAccountID: share?.owner.userIdentity.userRecordID?.recordName,
            shareCreatedAt: share?.creationDate
        )
    }

    /// Extracts a Moments trip ID from a fetched `Trip` `CKRecord`.
    nonisolated static func tripID(from record: CKRecord) -> String? {
        if let explicit = record[SyncSchema.idField] as? String,
           !explicit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return explicit
        }
        return SyncRecordName.id(fromPlain: record.recordID.recordName, type: .trip)
    }

    /// Lets go of the running engine and in-memory account state without
    /// forgetting or resetting any files on disk: each account keeps its own
    /// sync folder so signing back in resumes where it left off.
    private func dropAccount() async {
        let old = engine
        engine = nil
        engineContextID = nil
        await old?.stop()
        await settleReconcile()
        settingsStore = nil
        settings = SyncStateStore.Settings()
        accounts = nil
        sharedTripIDs = []
        partnerJoinedAt = nil
        sync = CloudSyncEngine.Status()
        exitProblem = nil
        clearAccountCheckError()
    }

    /// How sharing and syncing stand, for "Send Diagnostics…": states,
    /// counts and error codes only.
    var diagnostics: SyncDiagnostics {
        let state: SyncDiagnostics.State
        var sharedChapters: Int?
        switch phase {
        case .unavailable: state = .unavailable
        case .checking: state = .checking
        case .signedOut: state = .signedOut
        case .notShared: state = .notShared
        case .invited:
            state = .invited
            sharedChapters = sharedTripIDs.count
        case .shared(let isOwner):
            state = isOwner ? .sharedOwner : .sharedPartner
            if isOwner { sharedChapters = sharedTripIDs.count }
        }
        return SyncDiagnostics(
            state: state,
            sharedChapters: sharedChapters,
            partnerJoined: partnerJoinedAt != nil || phase == .shared(isOwner: false),
            changesWaiting: sync.pendingCount,
            isSyncing: sync.isSyncing,
            lastSync: sync.lastSync,
            lastSyncError: sync.lastErrorCode,
            lastSyncErrorMessage: sync.lastErrorMessage,
            lastSharingError: lastErrorCode
        )
    }

    /// Shows a failure on the Sharing page and keeps its codes for
    /// diagnostics. The message is shown, never logged: it can hold names.
    private func noteFailure(_ error: any Error, file: StaticString = #fileID, line: UInt = #line) {
        exitProblem = nil
        lastError = error.localizedDescription
        lastErrorCode = DiagnosticSanitizer.errorChain(of: error)
        lastErrorFromAccountCheck = false
        #if DEBUG
        labLastFailure = error
        #endif
        MomentsLog.error(.sharing, "sharing-failed", error: error, file: file, line: line)
    }

    private func noteAccountCheckFailure(_ error: (any Error)?, file: StaticString = #fileID, line: UInt = #line) {
        if let error {
            noteFailure(error, file: file, line: line)
        } else {
            exitProblem = nil
            lastErrorCode = "CKAccountStatus/couldNotDetermine"
            MomentsLog.notice(.sharing, "account-status-could-not-determine", file: file, line: line)
        }
        lastErrorFromAccountCheck = true
    }

    private func noteAccountCheckDiagnosticOnly(_ error: (any Error)?, file: StaticString = #fileID, line: UInt = #line) {
        if let error {
            lastErrorCode = DiagnosticSanitizer.errorChain(of: error)
            MomentsLog.error(.sharing, "account-check-failed", error: error, file: file, line: line)
        } else {
            lastErrorCode = "CKAccountStatus/couldNotDetermine"
            MomentsLog.notice(.sharing, "account-status-could-not-determine", file: file, line: line)
        }
        lastErrorFromAccountCheck = true
    }

    private func clearAccountCheckError() {
        guard lastErrorFromAccountCheck else { return }
        lastError = nil
        lastErrorCode = nil
        lastErrorFromAccountCheck = false
    }

    // MARK: Owner

    /// The share for the system sharing panel (Messages, Mail, copy link),
    /// or nil with `lastError` set.
    func shareForInvitation(tripIDs: Set<String>) async -> CKShare? {
        do {
            lastError = nil
            lastErrorCode = nil
            return try await makeShare(tripIDs: tripIDs)
        } catch {
            noteFailure(error)
            return nil
        }
    }

    /// Creates the shared zone and the share. The first time, `tripIDs`
    /// becomes the shared set; sending the invitation again reuses the share
    /// and leaves the shared trips as they are.
    func makeShare(tripIDs: Set<String>) async throws -> CKShare {
        guard let cloud, let accounts, let store = settingsStore else { throw SharingError.notReady }
        let database = cloud.privateCloudDatabase
        let zone = CKRecordZone(zoneName: Self.zoneName)
        let zones = try await database.modifyRecordZones(saving: [zone], deleting: [])
        if case .failure(let error)? = zones.saveResults[zone.zoneID] { throw error }
        let share: CKShare
        if let existing = try await existingShare(in: database, zoneID: zone.zoneID) {
            share = existing
        } else {
            let created = CKShare(recordZoneID: zone.zoneID)
            created[CKShare.SystemFieldKey.title] = String(localized: "Our memories") as NSString
            created.publicPermission = .none
            let saved = try await database.modifyRecords(saving: [created], deleting: [])
            switch saved.saveResults[created.recordID] {
            case .success(let record)?:
                guard let savedShare = record as? CKShare else { throw SharingError.notReady }
                share = savedShare
            case .failure(let error)?:
                throw error
            case nil:
                throw SharingError.notReady
            }
        }
        if settings.role != .owner {
            settings.role = .owner
            settings.scope = .selectedTrips(tripIDs)
            settings.zoneOwnerName = accounts.currentAccountID
            settings.sharingSince = share.creationDate
            try store.saveSettings(settings)
            if case .selectedTrips(let ids) = settings.scope { sharedTripIDs = ids }
        } else {
            noteSharingSince(share)
        }
        if phase != .shared(isOwner: true) { phase = .invited }
        try? SyncStateStore(folder: SyncStateStore.engineFolder(accountFolder: store.folder, role: .owner))
            .setZonePendingDeletion(false)
        try startEngine(folder: store.folder)
        scheduleSync(after: 0)
        return share
    }

    /// The zone-wide share, or nil when there is none yet. Other errors
    /// (offline, signed out) are thrown, so a failed read never makes a
    /// second share.
    private func existingShare(in database: CKDatabase, zoneID: CKRecordZone.ID) async throws -> CKShare? {
        let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID)
        do {
            return try await database.record(for: shareID) as? CKShare
        } catch let error as CKError where error.code == .unknownItem {
            return nil
        }
    }

    /// The item the system sharing panel needs to invite the partner.
    func invitationItem(for share: CKShare) -> NSItemProvider? {
        guard let cloud else { return nil }
        let provider = NSItemProvider()
        let options = CKAllowedSharingOptions(
            allowedParticipantPermissionOptions: .readWrite,
            allowedParticipantAccessOptions: .specifiedRecipientsOnly
        )
        provider.registerCKShare(share, container: cloud, allowedSharingOptions: options)
        return provider
    }

    func setTrip(_ tripID: String, shared: Bool) {
        guard settings.role == .owner, let store = settingsStore else { return }
        settings.scope = shared ? settings.scope.adding(tripID: tripID) : settings.scope.removing(tripID: tripID)
        if case .selectedTrips(let ids) = settings.scope { sharedTripIDs = ids }
        try? store.saveSettings(settings)
        scheduleSync(after: 0)
    }

    func preselect(tripID: String) {
        preselectedTripIDs.insert(tripID)
    }

    /// Whether a trip's toolbar shows the Share button: not in a copy that
    /// can't use iCloud, and not for the partner, who shares nothing of
    /// their own.
    var canOfferSharing: Bool {
        switch phase {
        case .unavailable, .shared(isOwner: false): false
        default: true
        }
    }

    func isShared(tripID: String) -> Bool {
        sharedTripIDs.contains(tripID)
    }

    /// Ends the share for both people. The owner's photos and memories stay
    /// on this Mac, including what the partner wrote. iCloud first: until
    /// the zone is gone this Mac keeps syncing as before, and with no
    /// connection nothing changes (``ShareExit``).
    func stopSharing() async {
        guard settings.role == .owner, !isExiting else { return }
        isExiting = true
        accountCheckQueue.pause()
        defer {
            isExiting = false
            resumeAccountChecks()
        }
        clearExitProblem()
        let zoneID = CKRecordZone.ID(zoneName: Self.zoneName, ownerName: CKCurrentUserDefaultName)
        var refusal: (any Error)?
        let outcome: ShareExit.Outcome = await ShareExit.run(sendingFirst: false, ShareExit.Steps(
            // Stopped first: a running engine would make the deleted zone
            // again when its next send meets "zone not found". Also record
            // the pending deletion on disk before asking iCloud, so a lost
            // response or relaunch never recreates the deleted zone.
            stopSyncing: { () async -> Void in
                await self.engine?.stop()
                await self.setZonePendingDeletion(true)
            },
            askServer: { () async -> ShareExit.Answer in
                do {
                    _ = try await self.server().privateCloudDatabase.deleteRecordZone(withID: zoneID)
                    await self.setZonePendingDeletion(false)
                    return .done
                } catch {
                    refusal = error
                    let answer = Self.exitAnswer(for: error)
                    if answer == .done {
                        await self.setZonePendingDeletion(false)
                    }
                    return answer
                }
            },
            resumeSyncing: { () async -> Void in await self.resumeSyncing() },
            forget: { () async -> Void in await self.forgetSyncing(removingReceived: false) }
        ))
        noteExit(outcome, refusal: refusal, offline: String(localized: "You need to be online to stop sharing"))
    }

    private func setZonePendingDeletion(_ pending: Bool) async {
        do {
            if let engine {
                try await engine.setZonePendingDeletion(pending)
            } else if let store = settingsStore, let role = settings.role {
                try SyncStateStore(folder: SyncStateStore.engineFolder(accountFolder: store.folder, role: role))
                    .setZonePendingDeletion(pending)
            }
        } catch {
            MomentsLog.error(.sharing, "zone-pending-deletion-not-saved", error: error)
        }
    }

    /// iCloud, for the steps of leaving or ending the share.
    private func server() throws -> CKContainer {
        if pretendsOffline { throw CKError(.networkUnavailable) }
        if refusesNextExit {
            refusesNextExit = false
            throw CKError(.serviceUnavailable)
        }
        guard let cloud else { throw SharingError.notReady }
        return cloud
    }

    /// Syncs again after a stop that did not end the share.
    private func resumeSyncing() async {
        guard !pretendsOffline else { return }
        await engine?.start()
        scheduleSync(after: 0)
    }

    /// iCloud has taken this Mac out of the share: its sync state goes, and
    /// on the partner's Mac what it received.
    private func forgetSyncing(removingReceived: Bool) async {
        accountCheckQueue.pause()
        defer { resumeAccountChecks() }
        // Why an earlier try left the person in the share no longer holds.
        if exitProblem != nil { clearExitProblem() }
        // Let go of the engine and stop it at once: a reconcile that wakes
        // from now on finds no engine (``scheduleSync(after:)``), so none
        // writes the queue back into the emptied folder, and a pass still
        // finishing asks for nothing more while the reconciles under way
        // settle (``CloudSyncEngine/stop()``). When the engine itself
        // noticed the end, it let go of its own already.
        let old = engine
        engine = nil
        engineContextID = nil
        await old?.stop()
        await settleReconcile()
        await old?.forget()
        sync = CloudSyncEngine.Status()
        do {
            if removingReceived { try removeReceivedRecords() }
            try settingsStore?.reset()
        } catch {
            noteFailure(error)
        }
        settings = SyncStateStore.Settings()
        sharedTripIDs = []
        phase = .notShared
    }

    /// Before sync state is forgotten: a reconcile under way finishes, as it
    /// would write the queue back into the emptied folder after (a cancelled
    /// one starts no pass), and a waiting one never starts
    /// (``scheduleSync(after:)`` checks the engine).
    private func settleReconcile() async {
        pendingReconcile?.cancel()
        await reconcilesFinished()
    }

    /// Waits for the reconciles under way; one making many previews is not
    /// waited for past 10 seconds.
    private func reconcilesFinished() async {
        var waited = 0
        while reconcilesInFlight > 0, waited < 200 {
            try? await Task.sleep(for: .milliseconds(50))
            waited += 1
        }
    }

    /// How iCloud's answer to leaving or ending the share reads. A share or
    /// zone that is gone already is done; anything else leaves both Macs as
    /// they were.
    nonisolated static func exitAnswer(for error: any Error) -> ShareExit.Answer {
        guard let ckError = error as? CKError else { return .refused }
        var code = ckError.code
        if code == .partialFailure, let inner = ckError.partialErrorsByItemID?.values.compactMap({ ($0 as? CKError)?.code }).first {
            code = inner
        }
        if meansShareIsGone(code) { return .done }
        return meansOffline(code) ? .offline : .refused
    }

    /// CloudKit could not be reached.
    nonisolated static func meansOffline(_ code: CKError.Code) -> Bool {
        code == .networkUnavailable || code == .networkFailure
    }

    /// A new try starts with no problem shown.
    private func clearExitProblem() {
        exitProblem = nil
        lastError = nil
        lastErrorCode = nil
    }

    /// Says why the person is still in the share, if they are.
    private func noteExit(_ outcome: ShareExit.Outcome, refusal: (any Error)?, offline: String) {
        // Out of the share, or it ended elsewhere meanwhile: nothing to tell.
        guard case .stayed(let reason) = outcome, phase != .notShared else {
            exitProblem = nil
            return
        }
        switch reason {
        case .offline:
            lastError = offline
            lastErrorCode = refusal.map { (error: any Error) -> String in DiagnosticSanitizer.errorChain(of: error) }
            MomentsLog.notice(.sharing, "share-exit-offline")
        case .unsent(let count):
            lastError = String(localized: "\(count) changes haven't been sent yet")
            lastErrorCode = nil
            MomentsLog.notice(.sharing, "share-exit-unsent", count: count)
        case .refused:
            if let refusal { noteFailure(refusal) }
        }
        exitProblem = reason
    }

    private func refreshOwnerShare() async throws {
        guard let cloud else { return }
        let zoneID = CKRecordZone.ID(zoneName: Self.zoneName, ownerName: CKCurrentUserDefaultName)
        let found: CKShare?
        do {
            found = try await existingShare(in: cloud.privateCloudDatabase, zoneID: zoneID)
        } catch {
            // Offline or busy: keep what was known (at launch, from the
            // saved settings), and let the engine start; it syncs once the
            // network is back.
            guard settings.role == .owner else { return }
            switch phase {
            case .invited, .shared(isOwner: true):
                return
            default:
                phase = settings.partnerAccountID == nil ? .invited : .shared(isOwner: true)
                return
            }
        }
        // Sharing may have been stopped while the share was read.
        guard settings.role == .owner else { return }
        guard let share = found else {
            // The zone and share are gone (stopped on his other Mac).
            await shareEnded()
            return
        }
        noteSharingSince(share)
        let partner = share.participants.first { $0.role != .owner && $0.acceptanceStatus == .accepted }
        if let partner {
            phase = .shared(isOwner: true)
            if let id = partner.userIdentity.userRecordID?.recordName, id != settings.partnerAccountID {
                settings.partnerAccountID = id
                try? settingsStore?.saveSettings(settings)
                if let current = accounts?.currentAccountID {
                    accounts = SyncAccountMap(currentAccountID: current, partnerAccountID: id)
                }
            }
        } else {
            phase = .invited
        }
    }

    /// When the share now in place was made, by the server's clock
    /// (`SyncStateStore.Settings.sharingSince`): after a restore, what the
    /// partner wrote since then and the zone no longer has leaves this Mac.
    /// Kept for a share made before this was saved, too, once it is read.
    private func noteSharingSince(_ share: CKShare) {
        guard let made = share.creationDate else { return }
        if let known = settings.sharingSince, abs(known.timeIntervalSince(made)) < 1 { return }
        settings.sharingSince = made
        try? settingsStore?.saveSettings(settings)
    }

    /// After each fetch the owner's Mac reads the share again when it may
    /// have changed: the share record came down (the partner joined or
    /// left), or she has not joined yet. Without this the owner saw her join
    /// or leave only at the next launch.
    private func fetchCompleted(broughtShare: Bool) async {
        guard settings.role == .owner, broughtShare || phase == .invited else { return }
        do {
            try await refreshOwnerShare()
        } catch {
            exitProblem = nil
            lastError = error.localizedDescription
        }
    }

    // MARK: Partner

    /// After a restore from a backup the partner's Mac fetched the zone
    /// without its saved state, which is what would have told it that the
    /// owner stopped sharing meanwhile: a zone that is gone is simply not
    /// listed. So once caught up it asks whether the share is still there,
    /// and asks again after each fetch until it gets an answer (offline or
    /// busy, nothing changes meanwhile).
    private func confirmShareAfterRestore() async {
        guard settings.role == .participant, let cloud, let owner = settings.zoneOwnerName, let engine, !confirmingShare else { return }
        confirmingShare = true
        defer { confirmingShare = false }
        let zoneID = CKRecordZone.ID(zoneName: Self.zoneName, ownerName: owner)
        do {
            _ = try await cloud.sharedCloudDatabase.record(for: CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID))
            await engine.shareConfirmedAfterRestore()
        } catch let error as CKError where Self.meansShareIsGone(error.code) {
            await shareEnded()
        } catch {
            MomentsLog.error(.sharing, "share-check-after-restore-failed", error: error)
        }
    }

    /// The answer CloudKit gives the partner for a share the owner ended.
    nonisolated static func meansShareIsGone(_ code: CKError.Code) -> Bool {
        let gone: [CKError.Code] = [.zoneNotFound, .unknownItem, .userDeletedZone]
        return gone.contains(code)
    }

    /// The partner opened the invitation link. Accepts it and starts syncing
    /// the shared zone.
    func accept(_ metadata: CKShare.Metadata) async {
        guard let cloud else { return }
        accountCheckQueue.pause()
        defer { resumeAccountChecks() }
        await runningAccountCheck?.value
        lastInvitation = metadata
        joining = .inProgress
        do {
            _ = try await cloud.accept(metadata)
            _ = await performAccountCheck(depth: .fetchUserID, readZoneIfKept: false, allowWhilePaused: true)
            guard let store = settingsStore, let accounts else {
                joining = .failed(lastError)
                return
            }
            settings.role = .participant
            settings.zoneOwnerName = metadata.share.recordID.zoneID.ownerName
            settings.partnerAccountID = metadata.ownerIdentity.userRecordID?.recordName
            try store.saveSettings(settings)
            self.accounts = SyncAccountMap(currentAccountID: accounts.currentAccountID, partnerAccountID: settings.partnerAccountID)
            phase = .shared(isOwner: false)
            try startEngine(folder: store.folder)
            scheduleSync(after: 0)
            joining = nil
        } catch {
            noteFailure(error)
            joining = .failed(error.localizedDescription)
        }
    }

    /// Opens the same invitation again after joining failed.
    func retryJoining() async {
        guard let lastInvitation else { return }
        await accept(lastInvitation)
    }

    /// Leaves the other person's share. What this person wrote and sent
    /// stays on the owner's Mac; the shared trips leave this Mac.
    /// `sendingFirst` sends what is still queued and leaves only once all of
    /// it went. iCloud first: until the share is left this Mac keeps syncing
    /// as before, and with no connection nothing changes (``ShareExit``).
    func leave(sendingFirst: Bool = false) async {
        guard settings.role == .participant, let owner = settings.zoneOwnerName, !isExiting else { return }
        isExiting = true
        accountCheckQueue.pause()
        defer {
            isExiting = false
            resumeAccountChecks()
        }
        clearExitProblem()
        let zoneID = CKRecordZone.ID(zoneName: Self.zoneName, ownerName: owner)
        let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID)
        var refusal: (any Error)?
        let outcome: ShareExit.Outcome = await ShareExit.run(sendingFirst: sendingFirst, ShareExit.Steps(
            sendQueued: { () async -> Int in
                // She asked to send now: also past a full iCloud's wait.
                await self.engine?.tryNow()
                await self.syncAndWait()
                return await self.engine?.status.pendingCount ?? self.sync.pendingCount
            },
            reach: { () async -> ShareExit.Reach in
                // One small read says whether iCloud can be reached. A share
                // gone already leaves the changes as what to tell.
                do {
                    _ = try await self.server().sharedCloudDatabase.record(for: shareID)
                    return .online
                } catch {
                    switch Self.exitAnswer(for: error) {
                    case .done:
                        return .online
                    case .offline:
                        refusal = error
                        return .offline
                    case .refused:
                        refusal = error
                        return .refused
                    }
                }
            },
            stopSyncing: { () async -> Void in await self.engine?.stop() },
            askServer: { () async -> ShareExit.Answer in
                do {
                    _ = try await self.server().sharedCloudDatabase.deleteRecord(withID: shareID)
                    return .done
                } catch {
                    refusal = error
                    return Self.exitAnswer(for: error)
                }
            },
            resumeSyncing: { () async -> Void in await self.resumeSyncing() },
            forget: { () async -> Void in await self.forgetSyncing(removingReceived: true) }
        ))
        noteExit(outcome, refusal: refusal, offline: String(localized: "You need to be online to leave the share"))
    }

    /// How many changes this Mac has not sent yet, with the edits of the
    /// last moments queued first: what leaving without sending leaves out.
    /// A newer reconcile that overtakes this one queues them instead, so the
    /// count waits for it too.
    func unsentChanges() async -> Int {
        guard let engine else { return sync.pendingCount }
        let changes = unsyncedChanges
        unsyncedChanges = SyncLocalChanges()
        reconcilesInFlight += 1
        if phonePushOnly {
            let saved = pendingPhoneSaved
            let deleted = pendingPhoneDeleted
            pendingPhoneSaved.removeAll()
            pendingPhoneDeleted.removeAll()
            await engine.phoneSyncPrepare(saved: saved, deleted: deleted, localChanges: changes)
        } else {
            await engine.reconcile(sharingScope: settings.role == .owner ? settings.scope : nil, localChanges: changes)
        }
        reconcilesInFlight -= 1
        await reconcilesFinished()
        return await engine.status.pendingCount
    }

    /// Explicit local saves and hand deletions from the iPhone's action layer
    /// (`PhoneActions`), handed to `PhoneSyncWriter.saved(_:deleted:)`.
    func notePhoneSave(saved: Set<SyncRecordKey>, deleted: Set<SyncRecordKey>) {
        guard phonePushOnly, !saved.isEmpty || !deleted.isEmpty else { return }
        pendingPhoneSaved.subtract(deleted)
        pendingPhoneDeleted.formUnion(deleted)
        pendingPhoneDeleted.subtract(saved)
        pendingPhoneSaved.formUnion(saved)
        scheduleSync(after: 2)
    }

    /// The share ended elsewhere: the owner stopped sharing, or (on the
    /// owner's Mac) it was stopped on his other Mac. Sync state is
    /// forgotten; on the partner's Mac the shared trips leave too, as the
    /// owner's confirmation said.
    func shareEnded() async {
        guard settingsStore != nil else { return }
        await forgetSyncing(removingReceived: settings.role == .participant)
    }

    /// Photos that came from the other Mac, and the trips that held only them.
    private func removeReceivedRecords() throws {
        guard let modelContainer else { return }
        let context = ModelContext(modelContainer)
        let shared = SyncModelCoding.sharedSourceRaw
        let items = try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.sourceRaw == shared }))
        var tripIDs = Set<String>()
        let previews = SharedPreviewFiles.standard
        for item in items {
            if let trip = item.trip?.id { tripIDs.insert(trip) }
            previews?.remove(mediaID: item.id)
            context.delete(item)
        }
        for trip in try context.fetch(FetchDescriptor<Trip>()) where tripIDs.contains(trip.id) && trip.items.allSatisfy({ $0.sourceRaw == shared }) {
            context.delete(trip)
        }
        try context.save()
    }

    // MARK: Syncing

    /// Loads this device's sync ID from the sync root, generating one the first
    /// time. A corrupt or unreadable file never fails sync: a new ID is
    /// generated and the problem is logged.
    nonisolated static func loadDeviceID(root: URL) -> String {
        let file = SyncStateStore.deviceIdentityFile(root: root)
        let existed = FileManager.default.fileExists(atPath: file.path)
        let hadValidID: Bool
        if existed, let data = try? Data(contentsOf: file) {
            let saved = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            hadValidID = UUID(uuidString: saved) != nil
        } else {
            hadValidID = false
        }
        do {
            let id = try SyncDeviceIdentity.load(file: file)
            if existed, !hadValidID {
                MomentsLog.notice(.sharing, "device-id-regenerated")
            }
            return id
        } catch {
            MomentsLog.error(.sharing, "device-id-unreadable", error: error)
            return UUID().uuidString
        }
    }

    private func startEngine(folder: URL) throws {
        guard engine == nil, let cloud, let modelContainer, let accounts, let role = settings.role else { return }
        let database = role == .owner ? cloud.privateCloudDatabase : cloud.sharedCloudDatabase
        let zoneOwner = role == .owner ? CKCurrentUserDefaultName : (settings.zoneOwnerName ?? CKCurrentUserDefaultName)
        let deviceID = Self.loadDeviceID(root: folder.deletingLastPathComponent())
        let engine = try CloudSyncEngine(
            container: modelContainer,
            database: database,
            scope: role == .owner ? .privateDatabase : .sharedDatabase,
            zoneID: CKRecordZone.ID(zoneName: Self.zoneName, ownerName: zoneOwner),
            accounts: accounts,
            stateFolder: SyncStateStore.engineFolder(accountFolder: folder, role: role),
            previews: SharedPreviewFiles(folder: SharedPreviewFiles.defaultFolder ?? folder.appending(path: "previews")),
            deviceID: deviceID,
            phonePushOnly: phonePushOnly
        )
        self.engine = engine
        engineContextID = engine.contextID
        // Only the engine in use: one let go of may still finish a pass.
        let handler: @Sendable (CloudSyncEngine.Status) -> Void = { [weak self, weak engine] status in
            Task { @MainActor in
                guard let self, let engine, self.engine === engine else { return }
                self.sync = status
            }
        }
        let ended: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in await self?.shareEnded() }
        }
        let accountChanged: @Sendable (Bool) -> Void = { [weak self, weak engine] forgotten in
            Task { @MainActor in
                #if os(macOS)
                guard let self, let engine else { return }
                self.engineAccountChanged(from: engine, forgotten: forgotten)
                #endif
            }
        }
        let arrivals: @Sendable ([SyncArrival]) -> Void = { arrivals in
            Task { @MainActor in PartnerNotifier.post(arrivals) }
        }
        // A reconcile after the zone has settled, so what left the share
        // is tidied without waiting for the next edit.
        let settled: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.scheduleSync(after: 2) }
        }
        let completed: @Sendable (Bool) -> Void = { [weak self] broughtShare in
            Task { @MainActor in await self?.fetchCompleted(broughtShare: broughtShare) }
        }
        let confirmShare: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in await self?.confirmShareAfterRestore() }
        }
        // The page says to wait (no connection, iCloud busy) or something
        // else a pass may end: a pass that reads the zone, so it goes as
        // soon as iCloud answers, with nobody pressing Sync now.
        let retry: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.scheduleSync(after: 0, readZone: true) }
        }
        // Chain the first scheduled pass behind `engine.start()` so `syncNow`
        // never races ahead of creating the inner `CKSyncEngine`.
        runningSync = Task {
            await engine.setStatusHandler(handler)
            await engine.setShareEndedHandler(ended)
            await engine.setAccountChangeHandler(accountChanged)
            await engine.setArrivalsHandler(arrivals)
            await engine.setFetchSettledHandler(settled)
            await engine.setFetchCompletedHandler(completed)
            await engine.setConfirmShareHandler(confirmShare)
            // A full iCloud's wait is over: one more pass tries the send.
            await engine.setStorageRetryHandler(settled)
            await engine.setTroubleRetryHandler(retry)
            await engine.start()
        }
        observeSaves()
        observeActivation()
        observeNetwork()
        scheduleSync(after: 0)
    }

    /// Any save in the app that touches a synced kind of record schedules
    /// one reconcile-and-sync a moment later, so a burst of edits is sent
    /// together.
    private func observeSaves() {
        guard saveObserver == nil else { return }
        saveObserver = SyncSaveFilter.observeSaves { [weak self] changes, source in
            guard let self, source == nil || source != self.engineContextID else { return }
            self.unsyncedChanges.merge(changes)
            self.scheduleSync(after: 2)
        }
    }

    /// The Sync now button: also tries at once when a full iCloud is
    /// holding sending back, and reads the zone itself, as the engine's
    /// fetch reads nothing when no push came (`CloudSyncEngine.readZoneDirectly()`).
    func syncNow() {
        guard let engine else { return }
        Task {
            await engine.tryNow()
            scheduleSync(after: 0, readZone: true)
        }
    }

    /// The app came to the front: check account status first (and read the
    /// zone directly when the running engine stays in place).
    /// (The iPhone wires its own moments in when it adopts the engine.)
    private func observeActivation() {
        #if os(macOS)
        guard activationObserver == nil else { return }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.appBecameActive()
            }
        }
        #endif
    }

    /// CloudKit noticed the Mac's iCloud account changed: check in full.
    private func observeAccountChanges() {
        #if os(macOS)
        guard accountObserver == nil else { return }
        accountObserver = NotificationCenter.default.addObserver(
            forName: .CKAccountChanged, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.requestAccountCheck(.fetchUserID)
            }
        }
        #endif
    }

    #if os(macOS)
    private func engineAccountChanged(from source: CloudSyncEngine, forgotten: Bool) {
        guard engine === source else { return }
        if forgotten {
            engine = nil
            engineContextID = nil
            pendingReconcile?.cancel()
        }
        requestAccountCheck(.fetchUserID)
    }
    #endif

    /// Back online while the page says there is no connection: a pass a
    /// moment later that reads the zone, so the line goes as soon as iCloud
    /// answers. CloudKit sends again by itself once online, but with nothing
    /// to send no pass would run, and the engine's own fetch asks the server
    /// nothing without a push. Also retries an account check that failed
    /// because this Mac was offline.
    private func observeNetwork() {
        #if os(macOS)
        guard !watchesNetwork else { return }
        watchesNetwork = true
        watchNetwork()
        #endif
    }

    #if os(macOS)
    private func watchNetwork() {
        withObservationTracking {
            _ = NetworkStatus.shared.isOnline
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if NetworkStatus.shared.isOnline {
                    if self.sync.trouble == .offline {
                        self.scheduleSync(after: 2, readZone: true)
                    }
                    if self.phase == .checking, self.accountProblem == .offline {
                        self.requestAccountCheck(.fetchUserID)
                    }
                }
                self.watchNetwork()
            }
        }
    }
    #endif

    /// Reconciles and syncs at once, and waits until it is done. A save
    /// meanwhile replaces the pass with a later one: that one is waited for
    /// too, then the sync it started. `readZone` as in
    /// ``scheduleSync(after:readZone:)``.
    private func syncAndWait(readZone: Bool = false) async {
        scheduleSync(after: 0, readZone: readZone)
        var waited: Task<Void, Never>?
        while let pass = pendingReconcile, pass != waited {
            waited = pass
            await pass.value
        }
        await runningSync?.value
    }

    /// `readZone`: also read the zone directly before the engine's pass
    /// (Sync now); the read waits its turn there, at most one every few
    /// seconds. Returns false when there is no engine to sync with.
    @discardableResult
    func scheduleSync(after seconds: Double = 0, readZone: Bool = false) -> Bool {
        guard let engine else { return false }
        if readZone { readZoneOnNextPass = true }
        let scope: SharingScope? = settings.role == .owner ? settings.scope : nil
        pendingReconcile?.cancel()
        pendingReconcile = Task {
            if seconds > 0 { try? await Task.sleep(for: .seconds(seconds)) }
            // Not on an engine that was let go of meanwhile (the share left).
            guard !Task.isCancelled, self.engine === engine else { return }
            // The queue is brought up to date at once, even while an
            // earlier pass is sending (a trip unshared mid-send stops going
            // out). The sync itself waits for the one under way instead of
            // cancelling its fetch or send halfway. The saved rows are
            // taken with no wait before the engine call, which notes them
            // before it waits for anything: a pass cancelled after this
            // point has already handed them on.
            let changes = self.unsyncedChanges
            self.unsyncedChanges = SyncLocalChanges()
            self.reconcilesInFlight += 1
            if self.phonePushOnly {
                let saved = self.pendingPhoneSaved
                let deleted = self.pendingPhoneDeleted
                self.pendingPhoneSaved.removeAll()
                self.pendingPhoneDeleted.removeAll()
                await engine.phoneSyncPrepare(saved: saved, deleted: deleted, localChanges: changes)
            } else {
                await engine.reconcile(sharingScope: scope, localChanges: changes)
            }
            self.reconcilesInFlight -= 1
            guard !Task.isCancelled else { return }
            // Taken only now: a pass that replaced this one meanwhile reads
            // the zone instead.
            let readZone = self.readZoneOnNextPass
            self.readZoneOnNextPass = false
            let previous = runningSync
            syncPassesStarted += 1
            let pass = Task {
                await previous?.value
                let ran = await engine.syncNow(readZone: readZone)
                self.lastSyncPassRan = ran
                self.syncPassesEnded += 1
            }
            runningSync = pass
            await pass.value
        }
        return true
    }
}

enum SharingError: LocalizedError {
    case notReady

    var errorDescription: String? {
        switch self {
        case .notReady: return String(localized: "Sharing is not ready yet. Check that you are signed in to iCloud.")
        }
    }
}

extension CloudSyncEngine {
    /// Stops this engine and forgets its sync state.
    func forget() {
        try? stopAndForget()
    }
}

#if DEBUG
/// The sharing lab's way in (SharingLab.swift, docs/sharing-lab.md): the
/// steps a person takes through the system sharing panel and an invitation
/// link, done in code, so a script can run them on two test accounts.
extension SharingController {
    /// Adds the partner to the share by the email address or phone number
    /// their Apple Account signs in with, as the sharing panel does, and
    /// returns the link to send.
    func labInvite(account: String, tripIDs: Set<String>) async throws -> URL {
        guard let cloud else { throw SharingError.notReady }
        var share = try await makeShare(tripIDs: tripIDs)
        let isEmail = account.contains("@")
        let wanted = isEmail ? account.lowercased() : Self.labDigits(account)
        let alreadyIn = share.participants.contains { participant in
            guard participant.role != .owner, let lookup = participant.userIdentity.lookupInfo else { return false }
            return isEmail
                ? lookup.emailAddress?.lowercased() == wanted
                : lookup.phoneNumber.map(Self.labDigits) == wanted
        }
        if !alreadyIn {
            let participant: CKShare.Participant
            if isEmail {
                participant = try await cloud.shareParticipant(forEmailAddress: account)
            } else {
                participant = try await cloud.shareParticipant(forPhoneNumber: account)
            }
            participant.permission = .readWrite
            share.addParticipant(participant)
            let saved = try await cloud.privateCloudDatabase.modifyRecords(saving: [share], deleting: [])
            switch saved.saveResults[share.recordID] {
            case .success(let record)?:
                if let savedShare = record as? CKShare { share = savedShare }
            case .failure(let error)?:
                throw error
            case nil:
                throw SharingError.notReady
            }
        }
        guard let url = share.url else { throw SharingError.notReady }
        return url
    }

    nonisolated private static func labDigits(_ phone: String) -> String {
        String(phone.filter(\.isNumber))
    }

    /// Opens an invitation link in code ("in-process" acceptance, which
    /// CloudKit supports), then joins as when the link is clicked.
    func labAccept(url: URL) async throws {
        guard let cloud else { throw SharingError.notReady }
        let metadata: CKShare.Metadata = try await withCheckedThrowingContinuation { continuation in
            cloud.fetchShareMetadata(with: url) { metadata, error in
                if let metadata {
                    continuation.resume(returning: metadata)
                } else {
                    continuation.resume(throwing: error ?? SharingError.notReady)
                }
            }
        }
        labLastFailure = nil
        await accept(metadata)
        if case .failed(let message)? = joining {
            if let failure = labLastFailure {
                throw SharingLabError.refused(String(describing: failure))
            }
            throw SharingLabError.refused(message ?? "joining failed")
        }
    }

    /// What the Sharing page's Sync now button does (reconcile and sync at
    /// once), waiting until it is done. It reads nothing else again: what
    /// the person would only see after a relaunch, the lab does not see
    /// either.
    ///
    /// `pressingSyncNow` false is the pass any edit or arrival starts, which
    /// does not try at once while a full iCloud holds sending back.
    func labSyncNow(pressingSyncNow: Bool = true) async {
        // The button also tries at once while a full iCloud holds sending
        // back. Only the owner's page has it; on the partner's Mac this is
        // the pass any edit or arrival starts.
        if pressingSyncNow, settings.role == .owner, let engine { await engine.tryNow() }
        // Sync now reads the zone; the pass after an edit does not.
        await syncAndWait(readZone: pressingSyncNow)
    }

    /// The sharing lab's "no connection" switch (``pretendsOffline``). On,
    /// syncing stops with its queue and progress kept; off, it goes on from
    /// there. Turning it off never refuses: a share left meanwhile has no
    /// syncing to go on with.
    func labPretendOffline(_ offline: Bool) async throws {
        guard offline else {
            guard pretendsOffline else { return }
            pretendsOffline = false
            await engine?.start()
            scheduleSync(after: 0)
            return
        }
        guard let engine else { throw SharingLabError.refused("not syncing (no share on this Mac)") }
        guard !pretendsOffline else { return }
        pretendsOffline = true
        await engine.stop()
    }

    /// The sharing lab's "iCloud refuses" switch (``refusesNextExit``): the
    /// next try to leave or end the share is refused while syncing goes on,
    /// so the lab sees syncing start again after a stop that did not end
    /// the share.
    func labRefuseNextExit() throws {
        guard engine != nil else { throw SharingLabError.refused("not syncing (no share on this Mac)") }
        refusesNextExit = true
    }

    /// The lab's "iCloud is full" switch on this Mac's sync engine
    /// (`CloudSyncEngine.labPretendStorageFull`).
    func labPretendStorageFull(_ full: Bool) async throws {
        guard let engine else { throw SharingLabError.refused("not syncing (no share on this Mac)") }
        await engine.labPretendStorageFull(full)
    }

    /// The lab's "iCloud is busy" switch on this Mac's sync engine
    /// (`CloudSyncEngine.labPretendBusy`).
    func labPretendBusy(_ busy: Bool) async throws {
        guard let engine else { throw SharingLabError.refused("not syncing (no share on this Mac)") }
        await engine.labPretendBusy(busy)
    }

    /// Whether the controller currently holds a live sync engine, for the
    /// sharing lab's `account` snapshot.
    var labEngineRunning: Bool { engine != nil }

    /// The lab's "signed out of iCloud" switch: when signedOut is true, every
    /// account check sees `.noAccount` and the running engine takes its real
    /// `.accountChange(.signOut)` path; when false, the switch ends and a full
    /// check runs as on `CKAccountChanged`.
    func labPretendAccount(signedOut: Bool) async {
        pretendsAccountSignedOut = signedOut
        if signedOut {
            if let current = engine {
                await current.labPretendAccountSignedOut()
                #if os(macOS)
                engineAccountChanged(from: current, forgotten: true)
                #endif
            } else {
                requestAccountCheck(.fetchUserID)
            }
            while let task = runningAccountCheck {
                await task.value
            }
        } else {
            await checkAccountAndWait(depth: .fetchUserID)
        }
    }

    /// Starts the pass a full iCloud's wait starts when it is over, without
    /// the wait; does not wait for the pass.
    func labRetryStorage() async throws {
        guard let engine else { throw SharingLabError.refused("not syncing (no share on this Mac)") }
        guard await engine.labRetryStorageNow() else { throw SharingLabError.refused("nothing is waiting for space") }
    }

    /// The lab's "newer sync format" switch on this Mac's sync engine
    /// (`CloudSyncEngine.labPretendNewerFormat`).
    func labPretendNewerFormat(format: Int = 2) async throws {
        guard let engine else { throw SharingLabError.refused("not syncing (no share on this Mac)") }
        guard await engine.labPretendNewerFormat(format: format) else {
            throw SharingLabError.refused("no device list on this engine")
        }
    }

    /// Writes an unknown string field onto a synced trip's CloudKit record in
    /// the development environment (`CloudSyncEngine.labStampUnknownField`).
    func labStampUnknownField(tripID: String, field: String, value: String) async throws -> String? {
        guard let engine else { throw SharingLabError.refused("not syncing (no share on this Mac)") }
        return try await engine.labStampUnknownField(tripID: tripID, field: field, value: value)
    }

    /// Reads an unknown string field straight from a synced trip's CloudKit
    /// record (`CloudSyncEngine.labReadUnknownField`).
    func labReadUnknownField(tripID: String, field: String) async throws -> (value: String?, overrideName: String?, changeTag: String?) {
        guard let engine else { throw SharingLabError.refused("not syncing (no share on this Mac)") }
        return try await engine.labReadUnknownField(tripID: tripID, field: field)
    }

    /// The lab's "second device" switch: stops and forgets local sync state
    /// and sharing settings (without touching iCloud), optionally removes
    /// received shared records (like a partner's brand-new device), and runs a
    /// fresh account check so `ShareRoleDiscovery` infers the role from iCloud.
    func labResetLocalShareSettings(removeReceived: Bool = false) async throws {
        guard cloud != nil else { throw SharingError.notReady }
        accountCheckQueue.pause()
        await runningAccountCheck?.value
        let old = engine
        engine = nil
        engineContextID = nil
        await old?.stop()
        await settleReconcile()
        await old?.forget()
        if removeReceived {
            try removeReceivedRecords()
            unsyncedChanges = SyncLocalChanges()
        }
        try settingsStore?.reset()
        settingsStore = nil
        settings = SyncStateStore.Settings()
        accounts = nil
        sharedTripIDs = []
        partnerJoinedAt = nil
        sync = CloudSyncEngine.Status()
        exitProblem = nil
        accountProblem = nil
        clearAccountCheckError()
        phase = .checking
        resumeAccountChecks()
        await checkAccountAndWait(depth: .fetchUserID)
    }

    /// Ends whatever an earlier lab run left in iCloud: this account's
    /// shared zone, and any share it joined.
    func labWipeCloud() async throws {
        // A run that stopped halfway may have left this Mac pretending to
        // be offline, signed out, or iCloud set to refuse.
        refusesNextExit = false
        if pretendsAccountSignedOut {
            await labPretendAccount(signedOut: false)
        }
        try? await labPretendOffline(false)
        switch phase {
        case .invited, .shared(isOwner: true):
            await stopSharing()
        case .shared(isOwner: false):
            await leave()
        default:
            break
        }
        switch phase {
        case .invited, .shared:
            // Stopping or leaving failed, for one because an earlier wipe
            // whose answer was lost already removed the zone: this Mac
            // forgets the share all the same, and the zone goes below.
            await shareEnded()
        default:
            break
        }
        guard let cloud else { throw SharingError.notReady }
        let ownZone = CKRecordZone.ID(zoneName: Self.zoneName, ownerName: CKCurrentUserDefaultName)
        do {
            _ = try await cloud.privateCloudDatabase.deleteRecordZone(withID: ownZone)
        } catch let error as CKError where error.code == .zoneNotFound || error.code == .unknownItem {
            // Nothing left from before.
        }
        for zone in try await cloud.sharedCloudDatabase.allRecordZones() where zone.zoneID.zoneName == Self.zoneName {
            let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zone.zoneID)
            do {
                _ = try await cloud.sharedCloudDatabase.deleteRecord(withID: shareID)
            } catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound {
                // Already left.
            }
        }
    }
}
#endif
