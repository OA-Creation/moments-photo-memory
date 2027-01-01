// high-risk: sharing: invitations, which trips are shared, joining and stopping
#if os(macOS)
import AppKit
#endif
import CloudKit
import CryptoKit
import Foundation
import MomentsCore
import Observation
import os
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

    private(set) var phase: Phase = .checking {
        didSet {
            guard phase != oldValue else { return }
            updateShareHistoryGate()
            invalidateInboxVerification()
            onInboxVerification?(nil)
            if case .shared = phase {
                NotificationCenter.default.post(name: .momentsSharedZoneBackendUpdated, object: nil)
            }
        }
    }
    /// Why an iCloud account check could not confirm an account (offline,
    /// busy, other), or why iCloud is restricted on this Mac. Kept apart from
    /// `Phase` so iPhone's switches over `Phase` stay untouched.
    private(set) var accountProblem: SharingAccountProblem?
    /// Mac: the library belongs to another Apple Account than the one signed
    /// in now, so syncing rests.
    private(set) var libraryOfAnother: LibraryOfAnotherAccount?
    /// Counts up whenever this device lets go of the account it works for. What
    /// was asked of iCloud before is then no answer for what was loaded since.
    @ObservationIgnored private var accountEra = 0
    @ObservationIgnored private var accountRetry: Task<Void, Never>?
    @ObservationIgnored private var accountRetryDelay: Double = 30
    /// A trip someone pressed "Share" on before sharing was set up; the
    /// Sharing page consumes it once and replaces any prior pending selection.
    private(set) var preselectedTripIDs: Set<String> = []
    /// Between the end of a share its partner left and the new one.
    @ObservationIgnored private var chaptersToShareAgain: Set<String>?
    /// The shared zone in iCloud is a newer one than this device's state is about.
    @ObservationIgnored private var sharedZoneIsAnother = false
    private(set) var preselectionRevision: Int = 0
    private(set) var sharedTripIDs: Set<String> = [] {
        didSet {
            let ids = sharedTripIDs
            ownerSharedTripIDsLock.withLock { $0 = ids }
            if oldValue != ids { filmMembershipChanged() }
        }
    }
    /// Trips currently present in `moments-shared`, observed from the active
    /// shared-zone engine (covers both the owner's and the partner's devices).
    private(set) var syncedSharedTripIDs: Set<String> = [] {
        didSet { if oldValue != syncedSharedTripIDs { filmMembershipChanged() } }
    }
    @ObservationIgnored private var filmMembershipReady = false

    private func filmMembershipChanged() {
        #if os(macOS)
        NotificationCenter.default.post(name: .momentsFilmMembershipChanged, object: self)
        #endif
    }

    @ObservationIgnored private var acceptedFilmInvitations: [String: String] = [:]

    private var filmScope: OnDemandCloudMediaStore.FilmScope {
        filmScope(for: accounts?.currentAccountID)
    }

    private func filmScope(for account: String?) -> OnDemandCloudMediaStore.FilmScope {
        func mark(partner: String?) -> String {
            // Keep the existing on-disk fingerprint for both states.
            let fields = [account, settings.role?.rawValue, settings.zoneOwnerName,
                          partner, settings.sharingSince.map { String($0.timeIntervalSince1970) }]
            return Self.accountMark(of: fields.map { $0 ?? "" }.joined(separator: "\u{0}"))
        }
        let id = mark(partner: settings.partnerAccountID)
        guard settings.role == .owner, let account, settings.zoneOwnerName == account,
              settings.zoneName == Self.zoneName, settings.sharingSince != nil,
              let partner = settings.partnerAccountID, !partner.isEmpty else { return .init(id: id) }
        let invitation = mark(partner: nil)
        if let first = acceptedFilmInvitations[invitation], first != id { return .init(id: id) }
        return .init(id: id, acceptedInvitation: invitation)
    }

    /// The owner shares chosen chapters, so `sharedTripIDs` says all there is
    /// to say, also when it is empty; false while the whole library is shared.
    var ownerSharesChosenChapters: Bool {
        guard settings.role == .owner, case .selectedTrips = settings.scope else { return false }
        return true
    }

    /// All chapter IDs currently shared with the partner (never includes
    /// private own-zone chapters).
    var effectiveSharedTripIDs: Set<String> {
        switch phase {
        case .invited, .shared(isOwner: true):
            return sharedTripIDs.union(syncedSharedTripIDs)
        case .shared(isOwner: false):
            return syncedSharedTripIDs
        case .unavailable, .checking, .signedOut, .notShared:
            return []
        }
    }
    private(set) var sync = CloudSyncEngine.Status()
    private(set) var ownSync = CloudSyncEngine.Status()
    /// Per engine, which shared zones it has read since launch.
    private var zoneReads: [ObjectIdentifier: SharedZoneReads] = [:]
    private var wholeReadDates = WholeReadDates<ObjectIdentifier, CKRecordZone.ID>()
    /// When it turned out that there is no zone to start an engine for.
    private var nothingToSyncSince: Date?
    #if DEBUG
    private var testHasReadSharedZones: Bool?
    private var testSharedZonesReadAt: Date?
    #endif
    private(set) var ownPreviewTransport: OwnPreviewTransport?
    /// True when this account is signed in and own-zone sync is active (even
    /// while `phase == .notShared`).
    var isOwnZoneActive: Bool {
        accounts != nil && privateEngine != nil && ownPreviewTransport != nil
    }
    /// Optional non-preview asset hooks injected by higher layers (for example
    /// person avatars in stage 3), keeping engine wiring decoupled from them.
    @ObservationIgnored var extraAssetFile: (@Sendable (SyncRecord, SyncAssetRef) -> URL?)?
    @ObservationIgnored var storeExtraAsset: (@Sendable (URL, SyncRecordType, String) -> SyncAssetRef?)?
    private(set) var partnerJoinedAt: Date?
    private(set) var lastError: String?
    /// The codes of `lastError`, for diagnostics ("CKErrorDomain/9").
    private(set) var lastErrorCode: String?
    /// The partner opened an invitation link: joining, or why it failed.
    /// Shown on the first screen, where a new library has nothing else.
    private(set) var joining: Joining? {
        didSet {
            if joining == .inProgress {
                invalidateInboxVerification()
            } else {
                requestInboxVerification()
            }
        }
    }
    private var lastInvitation: CKShare.Metadata?
    #if DEBUG
    /// The last failure as thrown, for the sharing lab: it answers with
    /// CloudKit's own words (code, "Retry after"), not the sentence shown
    /// on the page, so it can tell a passing failure from a lasting one.
    @ObservationIgnored private var labLastFailure: (any Error)?
    #endif
    /// An invitation link is being made; the buttons that end the share wait.
    private(set) var isInviting = false
    /// Someone who left is being taken out of the share.
    @ObservationIgnored private var endingPlaces: Task<Bool, Never>?
    /// The owner's share could not be read, or someone who left is still on it.
    @ObservationIgnored private var ownerShareNeedsReading = false
    @ObservationIgnored private var ownerShareReads = 0
    /// Leaving or ending the share is under way; its buttons wait.
    private(set) var isExiting = false {
        didSet {
            if isExiting {
                invalidateInboxVerification()
            } else {
                requestInboxVerification()
            }
        }
    }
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
    /// Unit-test hook to simulate a storage failure in `removeReceivedRecords()`.
    @ObservationIgnored var testRemoveReceivedOverride: (() throws -> Void)?
    /// Unit-test hook to inject a fake CloudKit transport for daily circles.
    @ObservationIgnored var testCircleCloud: (any CircleSharingCloud)?
    /// Unit-test hooks to drive `discoverRole` and observe `rebuildEngines` headlessly.
    @ObservationIgnored var testRoleDiscoverySnapshot: (@MainActor (String) async throws -> ShareRoleDiscovery.Snapshot)?
    /// Unit-test hook for the small groups iCloud lists.
    @ObservationIgnored var testCircleZoneSnapshot: (@MainActor (String) async throws -> ShareRoleDiscovery.Snapshot)?
    @ObservationIgnored var testOnRebuildEngines: (@MainActor (URL) async throws -> Void)?
    /// Unit-test hook to drive `refreshOwnerShare()` headlessly without live CloudKit.
    @ObservationIgnored var testFetchOwnerShareOverride: (@MainActor (CKRecordZone.ID) async throws -> CKShare?)?
    /// Unit-test hooks for a share made anew: what the zone's listing says, and its end in iCloud.
    @ObservationIgnored var testHoldsTheWholeSharedZone: Bool?
    @ObservationIgnored var testEndZoneOverride: (@MainActor () async throws -> Void)?
    /// Unit-test hook to stand in for the share a first invitation makes in iCloud.
    @ObservationIgnored var testSavedShareOverride: (@MainActor () async throws -> CKShare)?
    /// Unit-test hook to stand in for iCloud when the owner's share is saved.
    @ObservationIgnored var testSaveShareOverride: (@MainActor (CKShare) async throws -> CKShare)?
    /// Unit-test hook for what iCloud says of a share's participants, which
    /// CloudKit lets nobody set.
    @ObservationIgnored var testPlanParticipantsOverride: (@MainActor (CKShare) -> [InvitationLinkPlan.Participant])?
    /// Thread-safe override for ``DailyCirclesFlag/isEnabled`` without touching `UserDefaults.standard`.
    @ObservationIgnored private let debugDailyCirclesOverride = OSAllocatedUnfairLock<Bool?>(initialState: nil)
    var testDailyCirclesEnabled: Bool? {
        get { debugDailyCirclesOverride.withLock { $0 } }
        set { debugDailyCirclesOverride.withLock { $0 = newValue } }
    }
    /// Thread-safe override for ``CoupleRitualsFlag/isEnabled`` without touching `UserDefaults.standard`.
    @ObservationIgnored private let debugCoupleRitualsOverride = OSAllocatedUnfairLock<Bool?>(initialState: nil)
    var testCoupleRitualsEnabled: Bool? {
        get { debugCoupleRitualsOverride.withLock { $0 } }
        set { debugCoupleRitualsOverride.withLock { $0 = newValue } }
    }
    /// Thread-safe override for ``VoiceMemoriesFlag/isEnabled`` without touching `UserDefaults.standard`.
    @ObservationIgnored private let debugVoiceMemoriesOverride = OSAllocatedUnfairLock<Bool?>(initialState: nil)
    var testVoiceMemoriesEnabled: Bool? {
        get { debugVoiceMemoriesOverride.withLock { $0 } }
        set { debugVoiceMemoriesOverride.withLock { $0 = newValue } }
    }
    /// Thread-safe override for ``SyncScaleFlag/isEnabled`` without touching `UserDefaults.standard`.
    @ObservationIgnored private let debugSyncScaleOverride = OSAllocatedUnfairLock<Bool?>(initialState: nil)
    var testSyncScaleEnabled: Bool? {
        get { debugSyncScaleOverride.withLock { $0 } }
        set { debugSyncScaleOverride.withLock { $0 = newValue } }
    }
    #endif

    enum Joining: Equatable {
        case inProgress
        case failed(String?)
    }

    private var modelContainer: ModelContainer?
    /// Keeps what was shared with an earlier partner from the next one.
    @ObservationIgnored let shareHistoryGate = ShareHistoryGate()
    /// What this device wrote down itself (`share-history.json`).
    @ObservationIgnored private var ownShareHistory = ShareHistory()
    private var cloud: CKContainer?
    private var accounts: SyncAccountMap? {
        didSet {
            if accounts != oldValue {
                invalidateInboxVerification()
            }
        }
    }
    private var settingsStore: SyncStateStore?
    private var settings = SyncStateStore.Settings() {
        didSet {
            updateShareHistoryGate()
            if settings.scope != oldValue.scope || settings.role != oldValue.role {
                ownerScopeClock.withLock { $0.version &+= 1 }
            }
            if settings.role != oldValue.role || settings.partnerAccountID != oldValue.partnerAccountID
                || settings.zoneOwnerName != oldValue.zoneOwnerName || settings.zoneName != oldValue.zoneName
                || settings.sharingSince != oldValue.sharingSince {
                invalidateInboxVerification()
            }
            // Settings can load before the account map on a cold start.
            guard settings.role == .owner, settings.partnerAccountID != nil else { return }
            let scope = filmScope(for: settings.zoneOwnerName)
            if let invitation = scope.acceptedInvitation { acceptedFilmInvitations[invitation] = scope.id }
        }
    }
    /// Single engine for `privateCloudDatabase` (hosts `moments-own`, plus
    /// `moments-shared` when this account is the share owner).
    private var privateEngine: CloudSyncEngine?
    /// Single engine for `sharedCloudDatabase` (hosts `moments-shared` when
    /// this account is the partner).
    private var sharedEngine: CloudSyncEngine?
    /// The engines' own contexts: their saves are fetched changes, not edits.
    private var engineContextIDs: Set<ObjectIdentifier> = [] {
        didSet {
            // A new engine can get the address of one that is gone.
            zoneReads = zoneReads.filter { engineContextIDs.contains($0.key) }
            wholeReadDates.keep(engineContextIDs)
            let ids = engineContextIDs
            ownerScopeClock.withLock { $0.engineContexts = ids }
        }
    }

    // didSave runs on the saving context. Close the gate there, before
    // hopping to the main actor to coalesce edits. An intervening pass
    // cannot claim a version whose changes have not been delivered yet.
    private struct ScopeClock {
        var engineContexts = Set<ObjectIdentifier>()
        var selected: ScopeInputs?
        var version: UInt64 = 0
        var undelivered = 0
        /// Lists of shared trips an engine stored that ``phoneRemovalIDs``
        /// does not follow yet.
        var unreadLists = 0
    }
    @ObservationIgnored private let ownerScopeClock = OSAllocatedUnfairLock(initialState: ScopeClock())

    private func ownerScopeCheck() -> (@Sendable () -> Bool)? {
        guard settings.role == .owner, !phonePushOnly else { return nil }
        let clock = ownerScopeClock
        let version = clock.withLock { $0.undelivered == 0 ? $0.version : nil }
        return { clock.withLock { $0.version == version } }
    }
    // didSave lists rows, not fields. Compare the same links and ownership
    // used by the resolver and encoder, including unselected photos, without
    // retaining words or hashes. This makes hash backfills scope-neutral.
    private final class ScopeInputs: Sendable {
        enum Anchor: Equatable, Sendable {
            case memory(media: String?, author: String?, sealed: Bool)
            case photo(trip: String?, place: String?, day: String?, owner: String?, deleted: Date?)
            case revision(memory: String?, editor: String?)
        }
        let anchors: [SyncRecordKey: Anchor]
        let keys: Set<SyncRecordKey>

        init(_ records: [SyncRecord], keys: Set<SyncRecordKey>) {
            self.keys = keys
            var anchors = [SyncRecordKey: Anchor]()
            for row in records {
                switch row.type {
                case .memory:
                    anchors[row.key] = .memory(media: row.string("mediaID"), author: row.string("authorAccountID"),
                                               sealed: row.bool("sealedUntilBothWritten") == true)
                case .memoryRevision:
                    anchors[row.key] = .revision(memory: row.string("memoryID"), editor: row.string("editedBy"))
                case .mediaItem:
                    anchors[row.key] = .photo(trip: row.string("tripID"), place: row.string("placeID"),
                                              day: row.string("localDayKey"), owner: row.string("ownerAccountID"),
                                              deleted: row.date("deletedAt"))
                default: break
                }
            }
            self.anchors = anchors
        }
    }

    private func ownerSelectionObserver() -> (@Sendable ([SyncRecord], Set<SyncRecordKey>) -> Void)? {
        guard settings.role == .owner, !phonePushOnly else { return nil }
        let clock = ownerScopeClock
        let version = clock.withLock { $0.version }
        return { records, keys in
            let inputs = ScopeInputs(records, keys: keys)
            clock.withLock { if $0.version == version { $0.selected = inputs } }
        }
    }

    private nonisolated static func affectsSelection(
        _ changes: SyncLocalChanges, context: ModelContext, selected: ScopeInputs?
    ) -> Bool {
        guard changes.isKnown else { return true }
        let independent = [String(describing: FaceObservation.self), String(describing: Person.self)]
        if changes.deleted.contains(where: { !independent.contains($0.entityName) }) { return true }
        for id in changes.saved where !independent.contains(id.entityName) {
            switch id.entityName {
            case String(describing: Memory.self):
                guard let row: Memory = context.registeredModel(for: id),
                      selected?.anchors[SyncRecordKey(.memory, row.id)] == .memory(
                        media: row.mediaItem?.id ?? row.mediaID, author: row.authorAccountID,
                        sealed: row.isSealedUntilBothWritten) else { return true }
            case String(describing: MediaItem.self):
                guard let row: MediaItem = context.registeredModel(for: id),
                      selected?.anchors[SyncRecordKey(.mediaItem, row.id)] == .photo(
                        trip: row.trip?.id ?? row.tripID, place: row.place?.id, day: row.localDayKey,
                        owner: row.ownerAccountID, deleted: row.deletedAt) else { return true }
            case String(describing: MemoryRevision.self):
                guard let row: MemoryRevision = context.registeredModel(for: id),
                      selected?.anchors[SyncRecordKey(.memoryRevision, row.id)] == .revision(
                        memory: row.memory?.id ?? row.memoryID, editor: row.editedBy) else { return true }
            case String(describing: LocalDecision.self):
                // Scope, cover and private chapter decisions affect sharing.
                guard let row: LocalDecision = context.registeredModel(for: id),
                      row.key == CrossDeviceSyncKeys.recentReadActivityIDs
                        || row.key.hasPrefix(CrossDeviceSyncKeys.recentDraftPrefix)
                        || row.key.hasPrefix(CrossDeviceSyncKeys.photosCloudIDShardPrefix) else { return true }
            default: return true
            }
        }
        return false
    }

    /// Per-account 32-byte HMAC key for `moments-own` and `moments-own-previews`.
    @ObservationIgnored private var ownZoneKey: Data?
    /// Latest background preview upload/cleanup task on ``OwnPreviewTransport``.
    @ObservationIgnored private var ownPreviewSyncTask: Task<Void, Never>?
    /// Thread-safe mirror of zone keys held by each engine so cross-database
    /// partner engines (`sharedCloudDatabase` + `privateCloudDatabase`) still
    /// honor cross-zone holds.
    @ObservationIgnored private let zoneMembership = OSAllocatedUnfairLock<[SyncSpace: Set<SyncRecordKey>]>(initialState: [:])
    /// Joins the invited person's two engines: their own zone says where their
    /// photos are. Made anew with the engines; nil when one engine has both zones.
    @ObservationIgnored private var placeBoard: PlaceBoard?
    /// What the own zone dropped, for the shared zone's engine to tell a real
    /// deletion from this Mac's own.
    @ObservationIgnored private let ownZoneDrops = OSAllocatedUnfairLock<Set<SyncRecordKey>>(initialState: [])
    @ObservationIgnored private let partnerSharedZoneReadyLock = OSAllocatedUnfairLock<Bool>(initialState: false)
    @ObservationIgnored private let ownerSharedTripIDsLock = OSAllocatedUnfairLock<Set<String>>(initialState: [])
    /// Cross-engine generation bumped synchronously whenever `sharedEngine` or
    /// received-record cleanup mutates partner media/trips so `privateEngine`'s
    /// `cachedPartnerOthersTrips` invalidates without an async hop race.
    @ObservationIgnored private let partnerTripsEpoch = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private var saveObserver: NSObjectProtocol?
    private var writingObserver: NSObjectProtocol?
    private var unfinishedWordsSync: Task<Void, Never>?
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
    private var reconcileDeadline: ContinuousClock.Instant?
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
    private var pendingPhoneShareTrips = Set<String>()
    // Published only after the owner ledger commits. Each engine captures
    // the lock for its account and share, never one from a later session.
    @ObservationIgnored private var phoneRemovalIDs = OSAllocatedUnfairLock(initialState: PhoneSyncWriter.RemovalScope())
    private var pendingPhoneOwnPreviewMediaIDs = Set<String>()
    /// First account bound to this controller's open library on iPhone. Set
    /// once per launch and NEVER cleared by `dropAccount()`, so a two-step
    /// Apple ID switch (`A -> signOut -> B`) cannot bypass isolation.
    @ObservationIgnored private var boundAccountID: String?
    /// Optional owner mark (`accountMark(of:)`) passed from `PhoneLibrary.owner`
    /// so even the first `loadAccount` cannot bind a foreign account.
    @ObservationIgnored private var expectedAccountMark: String?
    /// Permanently latches true on iPhone when a foreign Apple Account is
    /// observed on an open library, freezing sync until the next launch moves
    /// the old library aside safely.
    private(set) var lockedForAccountSwitch = false
    /// Wired by `PhoneSession` to record the new account's mark and transition
    /// `status.connection = .otherAccount` immediately on foreign account switch.
    @ObservationIgnored var onForeignAccountDetected: (@MainActor (String) -> Void)?
    /// Called when partner-received data or account sync state is cleared
    /// (leaving/ending a share, replacing a stale share, or switching iCloud
    /// accounts). Defaults to `TranslationSyncBridge.invalidateSharedForShareOrAccountReset()`.
    @ObservationIgnored var onTranslationReset: (@MainActor () -> Void)?
    /// Serializes sibling-engine teardown on `.accountChange(.signOut)` ahead
    /// of `requestAccountCheck(.fetchUserID)` so teardown never races with a
    /// freshly rebuilt engine on the same sync directory.
    @ObservationIgnored private var accountChangeTeardownTask: Task<Void, Never>?
    @ObservationIgnored private var memoryPressureTask: Task<Void, Never>?
    @ObservationIgnored private lazy var circleManager: CircleSharingManager = CircleSharingManager(
        contextProvider: { [weak self] in self?.makeCircleSharingContext() },
        isDailyCirclesEnabled: { [weak self] in self?.effectiveDailyCirclesEnabled ?? DailyCirclesFlag.isEnabled }
    )

    private var effectiveDailyCirclesEnabled: Bool {
        #if DEBUG
        if let override = debugDailyCirclesOverride.withLock({ $0 }) { return override }
        #endif
        return DailyCirclesFlag.isEnabled
    }

    private func makeDailyCirclesEnabledProvider() -> @Sendable () -> Bool {
        #if DEBUG
        let overrideLock = debugDailyCirclesOverride
        return { overrideLock.withLock { $0 } ?? DailyCirclesFlag.isEnabled }
        #else
        return { DailyCirclesFlag.isEnabled }
        #endif
    }

    private func makeCoupleRitualsEnabledProvider() -> @Sendable () -> Bool {
        #if DEBUG
        let overrideLock = debugCoupleRitualsOverride
        return { overrideLock.withLock { $0 } ?? CoupleRitualsFlag.isEnabled }
        #else
        return { CoupleRitualsFlag.isEnabled }
        #endif
    }

    private var effectiveVoiceMemoriesEnabled: Bool {
        #if DEBUG
        if let override = debugVoiceMemoriesOverride.withLock({ $0 }) { return override }
        #endif
        return VoiceMemoriesFlag.isEnabled
    }

    private func makeVoiceMemoriesEnabledProvider() -> @Sendable () -> Bool {
        #if DEBUG
        let overrideLock = debugVoiceMemoriesOverride
        return { overrideLock.withLock { $0 } ?? VoiceMemoriesFlag.isEnabled }
        #else
        return { VoiceMemoriesFlag.isEnabled }
        #endif
    }

    private var effectiveSyncScaleEnabled: Bool {
        #if DEBUG
        if let override = debugSyncScaleOverride.withLock({ $0 }) { return override }
        #endif
        return SyncScaleFlag.isEnabled
    }

    private func makeSyncScaleEnabledProvider() -> @Sendable () -> Bool {
        #if DEBUG
        let overrideLock = debugSyncScaleOverride
        return { overrideLock.withLock { $0 } ?? SyncScaleFlag.isEnabled }
        #else
        return { SyncScaleFlag.isEnabled }
        #endif
    }

    private func makePartnerTripsEpochProvider() -> @Sendable () -> UInt64 {
        let tripsEpoch = self.partnerTripsEpoch
        return { tripsEpoch.withLock { $0 } }
    }

    private func makePartnerTripsChangedHandler() -> @Sendable () -> Void {
        let tripsEpoch = self.partnerTripsEpoch
        return { tripsEpoch.withLock { $0 &+= 1 } }
    }

    /// Evicts clean sync state shards on active engines under memory pressure
    /// when `SyncScaleFlag` is enabled.
    func handleMemoryPressure() {
        guard effectiveSyncScaleEnabled else { return }
        let engines = [privateEngine, sharedEngine].compactMap { $0 }
        guard !engines.isEmpty else { return }
        let previous = memoryPressureTask
        memoryPressureTask = Task {
            await previous?.value
            for engine in engines {
                await engine.evictColdSyncShards()
            }
        }
    }

    init(phonePushOnly: Bool = SharingController.defaultPhonePushOnly) {
        self.phonePushOnly = phonePushOnly
    }

    nonisolated private static var defaultPhonePushOnly: Bool {
        #if os(iOS)
        return true
        #else
        #if DEBUG
        return SharingLab.isPhonePushOnly
        #else
        return false
        #endif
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

    #if os(macOS)
    /// See `NoteApplier.nameChapters`; called when this person's own zone was
    /// read to the end for the first time since launch.
    func nameChaptersOfOldWords() {
        guard let context = modelContainer?.mainContext else { return }
        try? NoteApplier.nameChapters(context: context)
        if context.hasChanges { context.saveOrReport() }
    }
    #endif

    func configure(container: ModelContainer, expectedAccountMark: String? = nil) {
        if let expectedAccountMark, self.expectedAccountMark == nil {
            self.expectedAccountMark = expectedAccountMark
        }
        guard modelContainer == nil else { return }
        modelContainer = container
        Self.current = self
        Task {
            await PartnerPhotosAutoSaver.shared.configure(container: container)
        }
        #if DEBUG
        // UI tests: this chapter shows as recorded together. Nothing talks to iCloud.
        if let tripID = UserDefaults.standard.string(forKey: "MomentsUITestSharedChapter"), !tripID.isEmpty {
            sharedTripIDs.insert(tripID)
        }
        if let tripID = UserDefaults.standard.string(forKey: "MomentsUITestPartnerSharedChapter"), !tripID.isEmpty {
            phase = .shared(isOwner: false)
            settings.role = .participant
            settings.zoneOwnerName = "ui-test-owner"
            syncedSharedTripIDs.insert(tripID)
            if ProcessInfo.processInfo.arguments.contains("-MomentsUITestPhotoAudience") {
                // Everything is read, and the zone holds this chapter's photos.
                let photos = (try? ModelContext(container).fetch(FetchDescriptor<MediaItem>())) ?? []
                testSetSharedZone(photoIDs: Set(photos.filter { $0.tripID == tripID }.map(\.id)), hasRead: true)
            }
            return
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
            sync = CloudSyncEngine.Status(removalsSince: Self.uiTestRemovalsSince, lastSync: Date.now.addingTimeInterval(-600), trouble: trouble)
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
            case "anothersLibrary":
                phase = .signedOut
                libraryOfAnother = .init(signedIn: "")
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
        observeActivation()
        observeAccountChanges()
        observeNetwork()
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
    /// With it: something taken out of the share has waited this many seconds
    /// to leave (`-MomentsUITestRemovalWaiting 600`).
    static let uiTestRemovalsSince: Date? = UserDefaults.standard.string(forKey: "MomentsUITestRemovalWaiting")
        .flatMap { (text: String) -> Date? in TimeInterval(text).map { Date.now.addingTimeInterval(-$0) } }
    /// UI tests: the Sharing page as if the zone held a newer sync format than
    /// this build reads. Nothing talks to iCloud.
    static let uiTestNeedsUpdate = ProcessInfo.processInfo.arguments.contains("-MomentsUITestNeedsUpdate")
    /// UI tests and the release tour: the Sharing page as if checking the
    /// iCloud account gave this state (`-MomentsUITestAccountProblem signedOut|offline|busy|other|restricted|anothersLibrary`).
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
    /// pass): read active zones directly, and activate own-zone sync if a
    /// delayed iCloud Keychain key has since arrived.
    func appBecameActive() async {
        guard !lockedForAccountSwitch else { return }
        // No account check runs here, and nothing syncs until this is done.
        do { try await removeReceivedLeftBehind() } catch { noteFailure(error) }
        if ownZoneKey == nil,
           let accountID = accounts?.currentAccountID,
           (boundAccountID == nil || boundAccountID == accountID),
           !isForeignAccount(accountID),
           let store = settingsStore,
           (try? OwnZoneKeychain.loadExistingKey(accountID: accountID)) != nil {
            try? await rebuildEngines(folder: store.folder)
        }
        guard !lockedForAccountSwitch else { return }
        for active in activeEngines {
            await active.readZoneDirectly()
        }
    }
    #endif

    /// What one line of folder imports asks about this person's own library.
    var folderImportOwner: FolderImportOwner {
        #if DEBUG
        // UI tests: the library is still coming from iCloud, for good.
        if ProcessInfo.processInfo.arguments.contains("-MomentsUITestLibraryComing") {
            return FolderImportOwner(mayStart: { false }, person: { nil })
        }
        #endif
        let line = FolderImportLineWait()
        return FolderImportOwner(
            mayStart: { [weak self] in
                guard let self, self.cloud != nil, let root = Self.stateRoot else { return true }
                let batches: Int = await self.privateEngine?.fetchedBatchCount ?? 0
                return line.wait.isOver(wasRead: self.ownLibraryIsHere(root: root), batches: batches, now: ProcessInfo.processInfo.systemUptime)
            },
            person: { [weak self] in
                guard self?.cloud != nil else { return nil }
                return Self.stateRoot.flatMap { OwnLibrary.person(root: $0) }
            }
        )
    }

    /// Whether all of this person's own library is here, or none will come.
    func ownLibraryIsHere(root: URL) -> Bool {
        switch phase {
        case .unavailable, .signedOut:
            return true
        case .checking where accountProblem == nil:
            // The account in use may have changed: the answer comes in a moment.
            return false
        default:
            return OwnLibrary.wasRead(root: root)
        }
    }

    /// Keeps whose photos this device imports for when iCloud can't be asked;
    /// nil once the person signed out.
    private func noteOwnPerson(_ accountID: String?, root: URL) {
        do {
            if let accountID {
                try OwnLibrary.setPerson(accountID: accountID, root: root)
            } else {
                try OwnLibrary.forgetPerson(root: root)
            }
        } catch {
            MomentsLog.error(.sharing, "own-person-not-kept", error: error)
        }
    }

    // MARK: With whom things were shared (`ShareHistory`)

    private func updateShareHistoryGate() {
        // The settings still name a partner who left by themselves.
        let partner: String? = settings.role == nil || phase == .invited ? nil
            : settings.partnerAccountID.map { Self.accountMark(of: $0) }.flatMap { ownShareHistory.hasEnded($0) ? nil : $0 }
        shareHistoryGate.update(partner: partner, entries: ownShareHistory.entries)
    }

    /// Writes `entries` down beside the settings and in the library, which
    /// this person's other devices get, with whatever the library lacks. What
    /// could not be written is tried again at the next launch.
    private func keepInShareHistory(_ entries: Set<ShareHistory.Entry>) {
        guard let store = settingsStore else { return }
        ownShareHistory = ShareHistory(ownShareHistory.entries.union(entries))
        updateShareHistoryGate()
        do {
            if !entries.isEmpty || store.loadShareHistory() == nil { try store.saveShareHistory(ownShareHistory.entries) }
            guard let modelContainer else { return }
            let added: Set<SyncRecordKey> = try ShareHistoryMarks.add(ownShareHistory.entries, to: modelContainer)
            if phonePushOnly { pendingPhoneSaved.formUnion(added) }
        } catch {
            MomentsLog.error(.sharing, "share-history-not-kept", error: error)
        }
    }

    /// With what this person's other devices wrote down.
    private func wholeShareHistory() throws -> ShareHistory {
        guard let modelContainer else { return ownShareHistory }
        return ShareHistory(ownShareHistory.entries.union(try ShareHistoryMarks.entries(in: ModelContext(modelContainer))))
    }

    /// The partner in the settings is in the share, as iCloud says.
    private func notePartnerJoined() {
        guard settings.role != nil, let partner = settings.partnerAccountID.map({ Self.accountMark(of: $0) }) else { return }
        let whole: ShareHistory = (try? wholeShareHistory()) ?? ownShareHistory
        keepInShareHistory(whole.joining(partner, now: .now, own: ownShareHistory))
        noteHost(partner, isHost: settings.role == .participant)
    }

    /// Writes down whether `partner` is somebody in whose share this person is
    /// a guest (``DailyOfAnEndedShare``).
    private func noteHost(_ partner: String, isHost: Bool) {
        guard let store = settingsStore, let modelContainer else { return }
        do {
            let known: Set<String>? = store.loadShareHosts()
            var hosts: Set<String> = try known ?? DailyOfAnEndedShare.formerHosts(in: modelContainer, accountFolder: store.folder)
            if isHost { hosts.insert(partner) } else { hosts.remove(partner) }
            if hosts != known { try store.saveShareHosts(hosts) }
        } catch {
            MomentsLog.error(.sharing, "share-host-not-kept", error: error)
        }
    }

    /// Once no share is left: the people in whose share this person was a guest.
    /// Only if it is kept that somebody was in a share before, as what they
    /// posted may be the last thing that says so.
    private func hostsOfEndedShares() -> Set<String> {
        guard let store = settingsStore, let modelContainer else { return [] }
        do {
            let hosts: Set<String> = try store.loadShareHosts()
                ?? DailyOfAnEndedShare.formerHosts(in: modelContainer, accountFolder: store.folder)
            func unrecorded() throws -> Set<String> {
                let entries: Set<ShareHistory.Entry> = try ShareHistoryMarks.entries(in: ModelContext(modelContainer))
                // Also a share that goes on: another device may have joined the same person again.
                let kept: Set<String> = Set((store.loadShareHistory() ?? []).union(entries).map(\.partner))
                return kept.contains(ShareHistory.unknownPartner) ? [] : hosts.subtracting(kept)
            }
            if try !unrecorded().isEmpty {
                keepInShareHistory(try wholeShareHistory().ending(ShareHistory.unknownPartner, now: .now, own: ownShareHistory))
            }
            if store.loadShareHosts() == nil { try store.saveShareHosts(hosts) }
            return hosts.subtracting(try unrecorded())
        } catch {
            MomentsLog.error(.sharing, "share-hosts-not-read", error: error)
            return []
        }
    }

    /// The share in the settings is over, or its partner left it.
    private func noteShareEnded() {
        guard settings.role != nil else { return }
        // Somebody joined, and it was never known who: nobody gets it again.
        let named: String? = settings.partnerAccountID ?? (settings.role == .participant ? settings.zoneOwnerName : nil)
        let partner: String? = named.map { Self.accountMark(of: $0) }
            ?? (settings.joinedParticipantIDs?.isEmpty == false ? ShareHistory.unknownPartner : nil)
        guard let partner else { return }
        let whole: ShareHistory = (try? wholeShareHistory()) ?? ownShareHistory
        keepInShareHistory(whole.ending(partner, now: .now, own: ownShareHistory))
        if settings.role == .participant, partner != ShareHistory.unknownPartner { noteHost(partner, isHost: true) }
    }

    /// At launch: what an interrupted end or join left out, and once for a
    /// library from before this was kept, the partner of a share that is over.
    private func loadShareHistory(of store: SyncStateStore) {
        let saved: Set<ShareHistory.Entry>? = store.loadShareHistory()
        ownShareHistory = ShareHistory(saved ?? [])
        updateShareHistoryGate()
        do {
            let whole: ShareHistory = try wholeShareHistory()
            var entries = Set<ShareHistory.Entry>()
            if settings.role == nil, let open = ownShareHistory.openPartner {
                entries = whole.ending(open, now: .now, own: ownShareHistory)
            } else if settings.role == .participant, let partner = settings.partnerAccountID.map({ Self.accountMark(of: $0) }),
                      ownShareHistory.hasEnded(partner) {
                entries = whole.joining(partner, now: .now, own: ownShareHistory)
            } else if saved == nil, whole.entries.isEmpty,
                      settings.role == nil || (settings.partnerAccountID == nil && settings.joinedParticipantIDs?.isEmpty != false),
                      let account = accounts?.currentAccountID, let modelContainer {
                var others: Set<String> = try ShareHistoryMarks.otherPeople(in: modelContainer, account: account)
                // The settings name only somebody who joined.
                if let partner = settings.partnerAccountID { others.insert(partner) }
                if let former = store.formerPartner(among: others) {
                    let partner: String = former == ShareHistory.unknownPartner ? former : Self.accountMark(of: former)
                    entries = whole.ending(partner, now: .now, own: ownShareHistory)
                }
            }
            keepInShareHistory(entries)
        } catch {
            MomentsLog.error(.sharing, "share-history-not-read", error: error)
        }
    }

    /// Someone joined, or it is known only now who did: what was shared with
    /// this same person before may go again.
    func lookForWhatMayGoAgain() {
        let engine = activeShareEngine
        unsyncedChanges = .unknown
        Task { @MainActor in
            await engine?.lookForSharedThingsAgain()
            self.scheduleSync(after: 0)
        }
    }

    /// Opaque SHA-256 prefix matching `PhoneAccount.mark(of:)`.
    nonisolated static func accountMark(of recordName: String) -> String {
        SHA256.hash(data: Data(recordName.utf8))
            .prefix(16)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// For ``FriendWordsOffer``: every zone of the library, read now. Nil
    /// while sharing is not running for the account that is signed in, or when
    /// that changed on the way.
    func readForFriendWords(_ keys: Set<SyncRecordKey>) async -> FriendWordsRead? {
        guard FriendChapterFlag.isEnabled, let account = accounts?.currentAccountID, !isForeignAccount(account) else { return nil }
        let engines = activeEngines
        var zones: [FriendWordsRead.Zone] = []
        for engine in engines { zones += await engine.readForFriendWords(keys) }
        guard accounts?.currentAccountID == account, !isForeignAccount(account),
              engines.map(ObjectIdentifier.init) == activeEngines.map(ObjectIdentifier.init) else { return nil }
        return FriendWordsRead(zones: zones, isSharing: settings.role != nil)
    }

    /// Whose friend chapters the pages show. Nil while nobody whose library
    /// this is, is signed in.
    var friendAccount: (container: CKContainer, id: String)? {
        guard FriendChapterFlag.isEnabled, let cloud, let id = accounts?.currentAccountID, !isForeignAccount(id) else { return nil }
        return (cloud, id)
    }

    private var enforcesSingleAccount: Bool {
        #if !os(macOS)
        return true
        #else
        return phonePushOnly
        #endif
    }

    private func isForeignAccount(_ accountID: String) -> Bool {
        guard enforcesSingleAccount else { return false }
        if let boundAccountID, boundAccountID != accountID {
            return true
        }
        if let expectedAccountMark, Self.accountMark(of: accountID) != expectedAccountMark {
            return true
        }
        if let live = accounts?.currentAccountID, live != accountID {
            return true
        }
        return false
    }

    /// Permanently freezes this controller for the remainder of the launch
    /// once a foreign iCloud account is detected on an open iPhone library.
    /// Drains any in-flight sync, drops all in-memory account state without
    /// clearing `boundAccountID`, clears pending phone queues, and notifies
    /// `onForeignAccountDetected`.
    func lockForForeignAccountSwitch(foreignAccountID: String? = nil) async {
        lockedForAccountSwitch = true
        invalidateInboxVerification()
        ownPreviewSyncTask?.cancel()
        ownPreviewSyncTask = nil
        pendingReconcile?.cancel()
        pendingReconcile = nil
        let inFlightSync = runningSync
        inFlightSync?.cancel()
        await inFlightSync?.value
        runningSync = nil
        await dropAccount()
        invalidateTranslationsForReset()
        pendingPhoneSaved.removeAll()
        pendingPhoneDeleted.removeAll()
        unsyncedChanges = SyncLocalChanges()
        if let foreignAccountID {
            onForeignAccountDetected?(foreignAccountID)
        }
    }

    private func invalidateTranslationsForReset() {
        if let onTranslationReset {
            onTranslationReset()
        } else {
            TranslationSyncBridge.invalidateSharedForShareOrAccountReset()
        }
    }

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
        while let teardown = accountChangeTeardownTask {
            await teardown.value
            if accountChangeTeardownTask == nil { break }
        }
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
        let engineRunning = activeShareEngine != nil
        // While joining a share nothing else waits for an account let go of.
        if allowWhilePaused, !enforcesSingleAccount {
            while let teardown = accountChangeTeardownTask { await teardown.value }
        }
        let era: Int = accountEra
        // The Mac keeps its library when the account changes, so it never
        // takes for granted that the account is still the same.
        let fetchUserID = !enforcesSingleAccount || SharingAccountCheck.shouldFetchUserRecordID(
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
        guard era == accountEra else { return true }

        return await applyAccountCheckAnswer(
            answer,
            caughtError: caughtError,
            depth: depth,
            readZoneIfKept: readZoneIfKept,
            allowWhilePaused: allowWhilePaused,
            root: root
        )
    }

    private func applyAccountCheckAnswer(
        _ answer: SharingAccountAnswer,
        caughtError: (any Error)?,
        depth: SharingAccountCheckQueue.Depth,
        readZoneIfKept: Bool,
        allowWhilePaused: Bool,
        root: URL
    ) async -> Bool {
        if lockedForAccountSwitch {
            if case .signedIn(let accountID) = answer, isForeignAccount(accountID) {
                onForeignAccountDetected?(accountID)
            }
            return false
        }

        if answer == .signedOut {
            do {
                if !enforcesSingleAccount { try LibraryAccount.keepLast(root: root) }
                noteOwnPerson(nil, root: root)
            } catch {
                MomentsLog.error(.sharing, "library-account-not-kept", error: error)
            }
        }
        if let another = libraryOfAnother, answer != .signedIn(another.signedIn) { libraryOfAnother = nil }
        let liveAccount = accounts?.currentAccountID
        let liveHasRole = settings.role != nil
        let liveEngineRunning = activeShareEngine != nil
        let decision = SharingAccountCheck.decide(
            answer: answer,
            accountInUse: liveAccount,
            hasRole: liveHasRole,
            engineRunning: liveEngineRunning
        )

        switch decision {
        case .keepRunning:
            if case .signedIn(let accountID) = answer, isForeignAccount(accountID) {
                await lockForForeignAccountSwitch(foreignAccountID: accountID)
                return false
            }
            accountProblem = nil
            clearAccountCheckError()
            if ownZoneKey == nil, let accountID = liveAccount, let store = settingsStore,
               (try? OwnZoneKeychain.loadExistingKey(accountID: accountID)) != nil {
                try? await rebuildEngines(folder: store.folder)
                if !allowWhilePaused, accountCheckQueue.isPaused { return true }
            }
            requestInboxVerification()
            if readZoneIfKept {
                for active in activeEngines {
                    await active.readZoneDirectly()
                }
            }
            if depth == .fetchUserID { await takeUpCirclesFoundInCloud() }

        case .keepNotShared:
            if case .signedIn(let accountID) = answer, isForeignAccount(accountID) {
                await lockForForeignAccountSwitch(foreignAccountID: accountID)
                return false
            }
            accountProblem = nil
            clearAccountCheckError()
            let needsOwnKeyRebuild = ownZoneKey == nil
                && liveAccount.flatMap { try? OwnZoneKeychain.loadExistingKey(accountID: $0) } != nil
            var rebuilt = false
            if ((privateEngine == nil && sharedEngine == nil) || needsOwnKeyRebuild), let store = settingsStore {
                try? await rebuildEngines(folder: store.folder)
                rebuilt = true
                if !allowWhilePaused, accountCheckQueue.isPaused { return true }
            }
            if !rebuilt, readZoneIfKept {
                for active in activeEngines {
                    await active.readZoneDirectly()
                }
            }
            if depth == .fetchUserID || settings.receivedStays == true, let accountID = liveAccount, let store = settingsStore {
                await rediscoverRoleWhileNotShared(accountID: accountID, store: store, allowWhilePaused: allowWhilePaused)
                if !allowWhilePaused, accountCheckQueue.isPaused { return true }
            }
            if depth == .fetchUserID { await takeUpCirclesFoundInCloud() }

        case .reconnect(let accountID):
            if isForeignAccount(accountID) {
                await lockForForeignAccountSwitch(foreignAccountID: accountID)
                return false
            }
            await loadAccount(accountID: accountID, root: root, allowWhilePaused: allowWhilePaused)
            if !allowWhilePaused, accountCheckQueue.isPaused { return true }

        case .switchAccount(let accountID):
            if isForeignAccount(accountID) {
                await lockForForeignAccountSwitch(foreignAccountID: accountID)
                return false
            }
            if liveAccount != nil || !activeEngines.isEmpty {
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
            retryAccountCheckLater()
        }
        return false
    }

    private func loadAccount(accountID: String, root: URL, allowWhilePaused: Bool) async {
        guard !lockedForAccountSwitch else { return }
        if isForeignAccount(accountID) {
            await lockForForeignAccountSwitch(foreignAccountID: accountID)
            return
        }
        if enforcesSingleAccount, boundAccountID == nil {
            boundAccountID = accountID
        }
        let era: Int = accountEra
        guard await libraryMaySync(with: accountID, root: root), era == accountEra else { return }
        let folder = SyncStateStore.accountFolder(root: root, accountID: accountID)
        do {
            let store = try SyncStateStore(folder: folder)
            sharesInAnotherAccount = SyncStateStore.sharesInAnotherAccount(root: root, accountID: accountID)
            settingsStore = store
            settings = store.loadSettings()
            accounts = SyncAccountMap(currentAccountID: accountID, partnerAccountID: settings.partnerAccountID)
            noteOwnPerson(accountID, root: root)
            loadShareHistory(of: store)
            if case .selectedTrips(let ids) = settings.scope {
                sharedTripIDs = ids
            } else {
                sharedTripIDs = []
            }
            if settings.role == .owner {
                _ = reloadOwnerSharingScopeFromStore()
            }
            switch settings.role {
            case .owner?:
                try await refreshOwnerShare()
                if !allowWhilePaused, accountCheckQueue.isPaused { return }
                guard era == accountEra else { return }
                if settings.role == .owner {
                    try await rebuildEngines(folder: folder)
                }
            case .participant?:
                phase = .shared(isOwner: false)
                try await rebuildEngines(folder: folder)
            case nil:
                try await discoverRole(accountID: accountID, store: store, allowWhilePaused: allowWhilePaused)
                if !allowWhilePaused, accountCheckQueue.isPaused { return }
            }
            guard era == accountEra else { return }
            accountProblem = nil
            clearAccountCheckError()
            accountRetryDelay = 30
        } catch {
            guard era == accountEra else { return }
            handleLoadAccountFailure(error)
            if accounts == nil { retryAccountCheckLater() }
            return
        }
        await takeUpCirclesFoundInCloud()
    }

    /// The Mac keeps its library when another Apple Account signs in. That
    /// account gets nothing of it by itself. (The iPhone has a library for
    /// each account, see ``isForeignAccount(_:)``.)
    private func libraryMaySync(with accountID: String, root: URL) async -> Bool {
        guard !enforcesSingleAccount else { return true }
        do {
            switch try LibraryAccount.ask(
                accountID: accountID, root: root, libraryIsEmpty: { try LibraryOfAnotherAccount.isEmpty(modelContainer) }
            ) {
            case .maySync:
                break
            case .adopt:
                try LibraryAccount.set(accountID: accountID, root: root)
            case .takeOver:
                try LibraryAccount.takeOver(accountID: accountID, root: root)
            case .anothersLibrary:
                if accounts != nil || !activeEngines.isEmpty { await dropAccount() }
                if libraryOfAnother?.signedIn != accountID { libraryOfAnother = .init(signedIn: accountID) }
                phase = .signedOut
                accountProblem = nil
                clearAccountCheckError()
                return false
            }
            libraryOfAnother = nil
            return true
        } catch {
            // Whose library it is can't be told now: nothing goes anywhere.
            MomentsLog.error(.sharing, "library-account-not-read", error: error)
            if accounts != nil || !activeEngines.isEmpty { await dropAccount() }
            libraryOfAnother = nil
            phase = .checking
            accountProblem = .other
            retryAccountCheckLater()
            return false
        }
    }

    /// Small groups are listed on this device only. At launch, and when a full
    /// account check is asked for, the ones iCloud has and this device does
    /// not are taken up. A failure changes nothing; the next check asks again.
    private func takeUpCirclesFoundInCloud() async {
        guard effectiveDailyCirclesEnabled, !lockedForAccountSwitch, settings.receivedStays != true,
              let store = settingsStore, let accountID = accounts?.currentAccountID else { return }
        do {
            guard let snapshot = try await circleZoneSnapshot(accountID: accountID) else { return }
            guard settingsStore === store, accounts?.currentAccountID == accountID, settings.receivedStays != true else { return }
            await circleManager.takeUpCircles(CircleZoneDiscovery.discover(from: snapshot, includeUnsharedOwned: true))
        } catch {
            MomentsLog.error(.sharing, "circles-not-listed", error: error)
        }
    }

    /// Nil without iCloud. Only the names and owners of the zones are read.
    private func circleZoneSnapshot(accountID: String) async throws -> ShareRoleDiscovery.Snapshot? {
        #if DEBUG
        if let testCircleZoneSnapshot { return try await testCircleZoneSnapshot(accountID) }
        #endif
        guard let cloud else { return nil }
        let owned = try await cloud.privateCloudDatabase.allRecordZones()
        let joined = try await cloud.sharedCloudDatabase.allRecordZones()
        return ShareRoleDiscovery.Snapshot(
            currentAccountID: accountID,
            privateZones: owned.map { ShareRoleDiscovery.PrivateZone(zoneName: $0.zoneID.zoneName, hasShare: $0.share != nil) },
            sharedZones: joined.map { ShareRoleDiscovery.SharedZone(zoneName: $0.zoneID.zoneName, ownerName: $0.zoneID.ownerName) }
        )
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
    /// and record only the diagnostic error code. When CloudKit still shows no
    /// partner share (`.none`), running own-zone / circle engines stay intact.
    private func rediscoverRoleWhileNotShared(accountID: String, store: SyncStateStore, allowWhilePaused: Bool) async {
        guard settings.role == nil, settingsStore === store else { return }
        do {
            try await discoverRole(accountID: accountID, store: store, allowWhilePaused: allowWhilePaused, rebuildWhenNone: false)
        } catch {
            noteAccountCheckDiagnosticOnly(error)
        }
    }

    /// Inspects the signed-in account's private and shared CloudKit databases,
    /// hands the observations to `ShareRoleDiscovery.infer(from:)`, saves any
    /// discovered sharing settings locally, and starts the sync engine.
    private func discoverRole(
        accountID: String,
        store: SyncStateStore,
        allowWhilePaused: Bool,
        rebuildWhenNone: Bool = true
    ) async throws {
        do {
            try await removeReceivedLeftBehind()
        } catch {
            guard rebuildWhenNone else { throw error }
            // No share is taken up meanwhile.
            noteFailure(error)
            phase = .notShared
            sharedTripIDs = []
            try await rebuildEngines(folder: store.folder)
            return
        }
        let snapshot: ShareRoleDiscovery.Snapshot
        #if DEBUG
        if let testSnapshot = testRoleDiscoverySnapshot {
            snapshot = try await testSnapshot(accountID)
            if !allowWhilePaused, accountCheckQueue.isPaused { return }
        } else {
            guard let loaded = try await fetchRoleDiscoverySnapshot(accountID: accountID, allowWhilePaused: allowWhilePaused) else { return }
            snapshot = loaded
        }
        #else
        guard let loaded = try await fetchRoleDiscoverySnapshot(accountID: accountID, allowWhilePaused: allowWhilePaused) else { return }
        snapshot = loaded
        #endif

        // Another action (accept, stop, leave, account switch) may have changed
        // local state while iCloud answered.
        guard settings.role == nil, settingsStore === store else { return }
        let outcome = ShareRoleDiscovery.infer(from: snapshot)
        switch outcome {
        case .none:
            phase = .notShared
            sharedTripIDs = []
            // A zone that is listed without its share may still be one.
            if !snapshot.sharedZones.contains(where: { $0.zoneName == Self.zoneName }) { removeDailyLeftBehind() }
            if rebuildWhenNone {
                try await rebuildEngines(folder: store.folder)
            }
        case .owner(let partnerAccountID, let partnerJoined, _, let discoveredTripIDs):
            if let discovered = ShareRoleDiscovery.settings(for: outcome, currentAccountID: accountID, zoneName: Self.zoneName) {
                settings = discovered
                try store.saveSettings(settings)
            }
            accounts = SyncAccountMap(currentAccountID: accountID, partnerAccountID: partnerAccountID)
            sharedTripIDs = discoveredTripIDs
            _ = reloadOwnerSharingScopeFromStore()
            phase = partnerJoined ? .shared(isOwner: true) : .invited
            if partnerJoined { notePartnerJoined() }
            MomentsLog.notice(.sharing, partnerJoined ? "share-role-discovered-owner" : "share-role-discovered-invited")
            try await rebuildEngines(folder: store.folder)
        case .participant(let owner, _):
            if let discovered = ShareRoleDiscovery.settings(for: outcome, currentAccountID: accountID, zoneName: Self.zoneName) {
                settings = discovered
                #if os(iOS)
                settings.sharingSince = snapshot.sharedZones.first {
                    $0.hasShare && $0.zoneName == Self.zoneName && $0.ownerName == owner
                }?.shareCreatedAt
                #endif
                try store.saveSettings(settings)
            }
            accounts = SyncAccountMap(currentAccountID: accountID, partnerAccountID: settings.partnerAccountID)
            sharedTripIDs = []
            phase = .shared(isOwner: false)
            notePartnerJoined()
            MomentsLog.notice(.sharing, "share-role-discovered-participant")
            try await rebuildEngines(folder: store.folder)
        }
    }

    private func fetchRoleDiscoverySnapshot(accountID: String, allowWhilePaused: Bool) async throws -> ShareRoleDiscovery.Snapshot? {
        guard let cloud else {
            phase = .notShared
            sharedTripIDs = []
            return nil
        }
        let ownZoneID = CKRecordZone.ID(zoneName: Self.zoneName, ownerName: CKCurrentUserDefaultName)
        var privateZones: [ShareRoleDiscovery.PrivateZone] = []
        if let share = try await fetchZoneWideShare(in: cloud.privateCloudDatabase, zoneID: ownZoneID) {
            if !allowWhilePaused, accountCheckQueue.isPaused { return nil }
            if let tripIDs = try await fetchSharedTripIDs(in: cloud.privateCloudDatabase, zoneID: ownZoneID) {
                privateZones.append(Self.privateZoneObservation(zoneName: Self.zoneName, share: share, tripIDs: tripIDs))
            }
        }
        if !allowWhilePaused, accountCheckQueue.isPaused { return nil }

        let allSharedZones = try await cloud.sharedCloudDatabase.allRecordZones()
        if !allowWhilePaused, accountCheckQueue.isPaused { return nil }
        var sharedZones: [ShareRoleDiscovery.SharedZone] = []
        for zone in allSharedZones {
            let share: CKShare?
            if zone.zoneID.zoneName == Self.zoneName {
                share = try await fetchZoneWideShare(in: cloud.sharedCloudDatabase, zoneID: zone.zoneID)
                if !allowWhilePaused, accountCheckQueue.isPaused { return nil }
            } else {
                share = nil
            }
            sharedZones.append(Self.sharedZoneObservation(zone: zone, share: share))
        }
        return ShareRoleDiscovery.Snapshot(
            currentAccountID: accountID,
            zoneName: Self.zoneName,
            privateZones: privateZones,
            sharedZones: sharedZones
        )
    }

    private func resolveZoneWideShare(in zoneID: CKRecordZone.ID, _ fetch: () async throws -> CKShare?) async throws -> CKShare? {
        do {
            return try await fetch()
        } catch where Self.meansShareIsGone(error, in: zoneID) {
            return nil
        }
    }

    private func fetchZoneWideShare(in database: CKDatabase, zoneID: CKRecordZone.ID) async throws -> CKShare? {
        let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID)
        return try await resolveZoneWideShare(in: zoneID) {
            try await database.record(for: shareID) as? CKShare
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

    /// Lets go of the running engines and in-memory account state without
    /// forgetting or resetting any files on disk: each account keeps its own
    /// sync folder so signing back in resumes where it left off.
    private func dropAccount() async {
        accountEra += 1
        invalidateInboxVerification()
        let hadActiveAccount = accounts != nil || !activeEngines.isEmpty
        let transport = ownPreviewTransport
        ownPreviewSyncTask?.cancel()
        ownPreviewSyncTask = nil
        await stopEnginesPreservingDiskState()
        if hadActiveAccount {
            invalidateTranslationsForReset()
        }
        forgetAccountInMemory()
        await transport?.stop()
        await OnDemandCloudMediaStore.shared.configure()
        await VoiceAudioStore.shared.configure()
    }

    private func forgetAccountInMemory() {
        settingsStore = nil
        settings = SyncStateStore.Settings()
        accounts = nil
        ownZoneKey = nil
        ownPreviewTransport = nil
        sharedTripIDs = []
        syncedSharedTripIDs = []
        preselectedTripIDs = []
        pendingPhoneShareTrips.removeAll()
        phoneRemovalIDs = OSAllocatedUnfairLock(initialState: PhoneSyncWriter.RemovalScope())
        pendingPhoneOwnPreviewMediaIDs.removeAll()
        partnerJoinedAt = nil
        sync = CloudSyncEngine.Status()
        ownSync = CloudSyncEngine.Status()
        exitProblem = nil
        clearAccountCheckError()
    }

    /// Mac: iCloud said that the account changed, or may have. Until it says
    /// who is signed in, this Mac works for nobody, as after signing out: at
    /// once, so that nothing is asked of another account's iCloud. The library
    /// and everything on disk stay. The check that follows loads the account
    /// from disk again, also when it is the same one. `source` is the engine
    /// that lost its account; it has stopped by itself.
    private func letGoOfAccount(after source: CloudSyncEngine? = nil) {
        guard !enforcesSingleAccount else { return }
        // Counted in a check on a real Mac: more than a few an hour would
        // start syncing over again and again.
        if source == nil {
            MomentsLog.notice(.sharing, "account-let-go-system-notice")
        } else {
            MomentsLog.notice(.sharing, "account-let-go-engine-signed-out")
        }
        accountEra += 1
        let era: Int = accountEra
        invalidateInboxVerification()
        ownPreviewSyncTask?.cancel()
        ownPreviewSyncTask = nil
        runningSync?.cancel()
        pendingReconcile?.cancel()
        // What a pass under way had taken is compared anew.
        unsyncedChanges = .unknown
        let engines: [CloudSyncEngine] = takeEngines().filter { $0 !== source }
        let transport = ownPreviewTransport
        forgetAccountInMemory()
        phase = .checking
        accountProblem = nil
        accountRetry?.cancel()
        accountRetry = nil
        accountRetryDelay = 30
        accountCheckQueue.pause()
        let earlier = accountChangeTeardownTask
        accountChangeTeardownTask = Task { @MainActor [weak self] in
            await earlier?.value
            await transport?.stop()
            for engine in engines {
                if source == nil { await engine.stop() } else { try? await engine.stopForAccountChange() }
            }
            guard let self else { return }
            await self.settleReconcile()
            await OnDemandCloudMediaStore.shared.configure()
            await VoiceAudioStore.shared.configure()
            // A check under way gives up at its next step, as checks are paused.
            await self.runningAccountCheck?.value
            if era == self.accountEra { self.accountChangeTeardownTask = nil }
            self.resumeAccountChecks()
            self.requestAccountCheck(.fetchUserID)
        }
    }

    /// Mac: iCloud could not say who is signed in, so nothing syncs: it is
    /// asked again after a while, ever more rarely. (Offline: as soon as the
    /// network is back, see ``watchNetwork()``.)
    private func retryAccountCheckLater() {
        guard !enforcesSingleAccount, accountRetry == nil else { return }
        let delay: Double = accountRetryDelay
        accountRetryDelay = min(delay * 2, 900)
        accountRetry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            self.accountRetry = nil
            guard self.accounts == nil, self.phase == .checking else { return }
            self.requestAccountCheck(.fetchUserID)
        }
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
            lastSharingError: lastErrorCode,
            ownSync: SyncDiagnostics.OwnZone(
                isActive: isOwnZoneActive,
                changesWaiting: ownSync.pendingCount,
                isSyncing: ownSync.isSyncing,
                storageFull: ownSync.storageFull,
                lastSync: ownSync.lastSync,
                lastSyncError: ownSync.lastErrorCode,
                lastSyncErrorMessage: ownSync.lastErrorMessage
            )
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

    /// The link to send the partner, by any app, or nil with `lastError` set.
    /// The first person to open it joins and it lets nobody else in
    /// (`InvitationLinkPlan`); the system panel's own link only works for an
    /// address typed into the panel, which a chat app never asks for.
    func invitationLink(tripIDs: Set<String>) async -> URL? {
        guard !isInviting, !isExiting, joining != .inProgress else { return nil }
        isInviting = true
        defer {
            isInviting = false
            // A link refused meanwhile must not block the next try.
            if settings.role == nil { dismissJoinFailure() }
        }
        lastError = nil
        lastErrorCode = nil
        let account = accounts?.currentAccountID
        let era = accountEra
        do {
            let share = try await makeShare(tripIDs: tripIDs)
            // `makeShare` ends with a wait for the engines.
            guard era == accountEra, settings.role == .owner, accounts?.currentAccountID == account,
                  !isExiting, joining != .inProgress
            else { throw CancellationError() }
            return try await whileSharingStaysAsItIs { try await self.oneTimeLink(for: share) }
        } catch is CancellationError {
            // The page shows what changed meanwhile.
            return nil
        } catch {
            noteFailure(error)
            return nil
        }
    }

    /// Waits for iCloud, then stops if this device meanwhile left or ended the
    /// share, began to join another or changed its account: going on would
    /// start sharing again behind the person's back.
    func whileSharingStaysAsItIs<Answer>(_ work: @MainActor () async throws -> Answer) async throws -> Answer {
        let role = settings.role
        let account = accounts?.currentAccountID
        let folder = settingsStore?.folder
        let era = accountEra
        let answer = try await work()
        guard era == accountEra, settings.role == role, accounts?.currentAccountID == account, settingsStore?.folder == folder,
              !isExiting, joining != .inProgress
        else { throw CancellationError() }
        return answer
    }

    /// Creates the shared zone and the share. The first time, `tripIDs`
    /// becomes the shared set; sending the invitation again reuses the share
    /// and leaves the shared trips as they are.
    func makeShare(tripIDs: Set<String>) async throws -> CKShare {
        guard settings.role != .participant else { throw SharingError.notReady }
        guard let accounts, let store = settingsStore else { throw SharingError.notReady }
        let era: Int = accountEra
        let share: CKShare
        if settings.role == .owner {
            // Two saves of the share at once would refuse each other.
            _ = try await whileSharingStaysAsItIs { await self.endingPlaces?.value }
            // "Again" is for a share that is still there. One that was ended
            // on another device ends here too and is not made anew.
            guard let current = try await whileSharingStaysAsItIs({ try await self.ownerShare() }) else {
                await shareEnded()
                throw CancellationError()
            }
            if everybodyLeft(current) {
                share = try await endedShareMadeAnew()
            } else {
                share = current
            }
        } else {
            try await removeReceivedLeftBehind()
            guard era == accountEra else { throw CancellationError() }
            share = try await whileSharingStaysAsItIs { try await self.savedShare() }
        }
        if settings.role != .owner {
            settings.role = .owner
            let tripIDs: Set<String> = chaptersToShareAgain ?? tripIDs
            settings.scope = .selectedTrips(tripIDs)
            chaptersToShareAgain = nil
            settings.zoneOwnerName = accounts.currentAccountID
            settings.sharingSince = share.creationDate
            try store.saveSettings(settings)
            if case .selectedTrips(let ids) = settings.scope { sharedTripIDs = ids }
            recordOwnerSharingScope(tripIDs: tripIDs, shared: true, replaceEpoch: true)
            if phonePushOnly { pendingPhoneShareTrips.formUnion(tripIDs) }
        } else {
            noteSharingSince(share)
            await forgetTheZoneOfAnotherShare()
            guard era == accountEra else { throw CancellationError() }
        }
        if phase != .shared(isOwner: true) { phase = .invited }
        preselectedTripIDs = []
        try? SyncStateStore(folder: SyncStateStore.engineFolder(accountFolder: store.folder, role: .owner))
            .setZonePendingDeletion(false)
        try await rebuildEngines(folder: store.folder)
        scheduleSync(after: 0)
        return share
    }

    /// Whoever was in this share has left it, and no invitation is open.
    private func everybodyLeft(_ share: CKShare) -> Bool {
        let history: ShareHistory = (try? wholeShareHistory()) ?? ownShareHistory
        return InvitationLinkPlan.everybodyLeft(
            planParticipants(of: share), joinedBefore: settings.joinedParticipantIDs ?? [],
            somebodyWasIn: share.creationDate.map { history.hadSomebody(since: $0) } ?? false
        )
    }

    /// The next person gets a zone of their own, with the same chapters, and
    /// not the one that holds what the last one wrote. That one ends only once
    /// this library has all of it. If anything stops on the way, the old share
    /// goes on or none is left, and the page offers the same chapters again.
    private func endedShareMadeAnew() async throws -> CKShare {
        let chapters: Set<String> = sharedTripIDs
        let hasItAll: Bool = try await whileSharingStaysAsItIs {
            await self.settleReconcile()
            await self.runningSync?.value
            return await self.holdsTheWholeSharedZone()
        }
        // Asked again: somebody may have joined, or another device invited.
        guard hasItAll, let current = try await whileSharingStaysAsItIs({ try await self.ownerShare() }),
              everybodyLeft(current) else { throw SharingError.notReady }
        let guests: [CKShare.Participant] = current.participants.filter { $0.role != .owner }
        if !guests.isEmpty {
            // First, so that nobody comes in by an old link on the way. iCloud
            // refuses it if the share has changed since.
            guests.forEach { current.removeParticipant($0) }
            _ = try await whileSharingStaysAsItIs { try await self.saveOwnShare(current) }
        }
        let era: Int = accountEra
        let (outcome, refusal) = await endOwnShare()
        guard era == accountEra else { throw CancellationError() }
        guard outcome == .done else { throw refusal ?? SharingError.notReady }
        MomentsLog.notice(.sharing, "share-made-anew-after-partner-left")
        preselectedTripIDs = chapters
        chaptersToShareAgain = chapters
        do {
            return try await whileSharingStaysAsItIs { try await self.savedShare() }
        } catch {
            chaptersToShareAgain = nil
            throw error
        }
    }

    private func holdsTheWholeSharedZone() async -> Bool {
        #if DEBUG
        if let testHoldsTheWholeSharedZone { return testHoldsTheWholeSharedZone }
        #endif
        return await privateEngine?.holdsTheWholeSharedZone() ?? false
    }

    /// Another of this person's devices ended the share and made a new one:
    /// what this one knows of the old zone, which has the same name, would keep
    /// it from sending its part again.
    private func forgetTheZoneOfAnotherShare() async {
        guard sharedZoneIsAnother, settings.role == .owner, let store = settingsStore else { return }
        sharedZoneIsAnother = false
        let era: Int = accountEra
        let folder: URL = SyncStateStore.engineFolder(accountFolder: store.folder, role: .owner)
        // A restored library still compares itself with the zone.
        if let state = try? SyncStateStore(folder: folder), state.isCatchingUpAfterRestore { return }
        MomentsLog.notice(.sharing, "shared-zone-is-another")
        guard let engine = privateEngine else {
            try? SyncStateStore(folder: folder).reset()
            try? SyncStateStore(folder: SyncStateStore.engineFolder(accountFolder: store.folder, space: .own))
                .clearEngineState(for: .privateDatabase)
            return
        }
        await engine.stop()
        await settleReconcile()
        guard era == accountEra, privateEngine === engine else { return }
        try? await engine.forgetSpaceAndClearSiblingEngineStates(.shared)
        try? await rebuildEngines(folder: store.folder)
        scheduleSync(after: 0)
    }

    /// The share this account owns, or nil when its zone or share is gone.
    private func ownerShare() async throws -> CKShare? {
        let zoneID = CKRecordZone.ID(zoneName: Self.zoneName, ownerName: CKCurrentUserDefaultName)
        #if DEBUG
        if let testFetchOwnerShareOverride {
            return try await resolveZoneWideShare(in: zoneID) { try await testFetchOwnerShareOverride(zoneID) }
        }
        #endif
        guard let cloud else { throw SharingError.notReady }
        return try await fetchZoneWideShare(in: cloud.privateCloudDatabase, zoneID: zoneID)
    }

    /// The zone-wide share in iCloud, made if there is none yet.
    private func savedShare() async throws -> CKShare {
        #if DEBUG
        if let testSavedShareOverride { return try await testSavedShareOverride() }
        #endif
        guard let cloud else { throw SharingError.notReady }
        let era: Int = accountEra
        let database = cloud.privateCloudDatabase
        let zone = CKRecordZone(zoneName: Self.zoneName)
        let zones = try await database.modifyRecordZones(saving: [zone], deleting: [])
        if case .failure(let error)? = zones.saveResults[zone.zoneID] { throw error }
        if let existing = try await existingShare(in: database, zoneID: zone.zoneID) { return existing }
        guard era == accountEra else { throw CancellationError() }
        let created = CKShare(recordZoneID: zone.zoneID)
        created[CKShare.SystemFieldKey.title] = String(localized: "Our memories") as NSString
        created.publicPermission = .none
        return try await saveShare(created, in: cloud)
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

    private func oneTimeLink(for share: CKShare) async throws -> URL {
        let plan = InvitationLinkPlan(for: planParticipants(of: share))
        for participant in share.participants where plan.ended.contains(participant.participantID) {
            share.removeParticipant(participant)
        }
        var guestID: CKShare.Participant.ID?
        switch plan.link {
        case .share:
            break
        case .sentBefore(let participantID):
            guestID = participantID
        case .new:
            let guest = CKShare.Participant.oneTimeURLParticipant()
            guest.permission = .readWrite
            share.addParticipant(guest)
            guestID = guest.participantID
        }
        // A new link exists only once iCloud has saved its participant, and
        // no link goes out while an ended invitation still works.
        let changed = plan.link == .new || !plan.ended.isEmpty
        let current = changed ? try await saveOwnShare(share) : share
        let link = guestID.map { current.oneTimeLink(ofParticipant: $0) } ?? current.url
        guard let link else { throw SharingError.notReady }
        return link
    }

    private func planParticipants(of share: CKShare) -> [InvitationLinkPlan.Participant] {
        #if DEBUG
        if let testPlanParticipantsOverride { return testPlanParticipantsOverride(share) }
        #endif
        let joined: [String] = settings.joinedParticipantIDs ?? []
        return share.participants.map { (participant: CKShare.Participant) -> InvitationLinkPlan.Participant in
            // A device that never saw them join has only iCloud's word: a
            // place nobody took names no account (sharing lab, 2026-12-25).
            let identity: CKUserIdentity = participant.userIdentity
            let namesAnAccount: Bool = identity.lookupInfo != nil || identity.hasiCloudAccount
            return InvitationLinkPlan.Participant(
                id: participant.participantID,
                isOwner: participant.role == .owner,
                hasAccepted: participant.acceptanceStatus == .accepted,
                isWaiting: participant.acceptanceStatus == .pending,
                hasOneTimeLink: share.oneTimeLink(ofParticipant: participant.participantID) != nil,
                wasTaken: namesAnAccount || joined.contains(participant.participantID)
            )
        }
    }

    /// Remembers who joined and takes out who left, or the link they used
    /// would let them back in without the owner. One who only waits stays:
    /// they may be joining right now. False when someone who left is still in:
    /// the next fetch tries again.
    private func endPlacesOfThoseWhoLeft(_ share: CKShare) async -> Bool {
        let joined = InvitationLinkPlan.Joined(before: settings.joinedParticipantIDs ?? [], participants: planParticipants(of: share))
        if joined.ids != settings.joinedParticipantIDs ?? [] {
            settings.joinedParticipantIDs = joined.ids
            try? settingsStore?.saveSettings(settings)
        }
        // An invitation being made ends the same places itself.
        if joined.left.isEmpty { return true }
        guard !isInviting, !isExiting, endingPlaces == nil else { return false }
        for participant in share.participants where joined.left.contains(participant.participantID) {
            share.removeParticipant(participant)
        }
        let work = Task { @MainActor () -> Bool in
            do {
                _ = try await self.saveOwnShare(share)
                MomentsLog.notice(.sharing, "share-left-place-ended", count: joined.left.count)
                return true
            } catch {
                MomentsLog.error(.sharing, "share-left-place-kept", error: error)
                return false
            }
        }
        endingPlaces = work
        let ended = await work.value
        endingPlaces = nil
        return ended
    }

    private func saveOwnShare(_ share: CKShare) async throws -> CKShare {
        #if DEBUG
        if let testSaveShareOverride { return try await testSaveShareOverride(share) }
        #endif
        guard let cloud else { throw SharingError.notReady }
        return try await saveShare(share, in: cloud)
    }

    private func saveShare(_ share: CKShare, in cloud: CKContainer) async throws -> CKShare {
        let saved = try await cloud.privateCloudDatabase.modifyRecords(saving: [share], deleting: [])
        switch saved.saveResults[share.recordID] {
        case .success(let record)?:
            return record as? CKShare ?? share
        case .failure(let error)?:
            throw error
        case nil:
            throw SharingError.notReady
        }
    }

    func activeShare() async -> CKShare? {
        guard settings.role == .owner, let cloud else { return nil }
        let zoneID = CKRecordZone.ID(zoneName: Self.zoneName, ownerName: CKCurrentUserDefaultName)
        do {
            lastError = nil; lastErrorCode = nil
            return try await fetchZoneWideShare(in: cloud.privateCloudDatabase, zoneID: zoneID)
        } catch {
            noteFailure(error); return nil
        }
    }

    func setTrip(_ tripID: String, shared: Bool) {
        guard settings.role == .owner, let store = settingsStore else { return }
        // Commit the explicit choice before exposing it or updating the
        // settings cache. A restart between writes replays the ledger, and a
        // choice it does not have would be taken back the next time it is read.
        guard recordOwnerSharingScope(tripIDs: [tripID], shared: shared) else { return }
        settings.scope = shared ? settings.scope.adding(tripID: tripID) : settings.scope.removing(tripID: tripID)
        if case .selectedTrips(let ids) = settings.scope { sharedTripIDs = ids }
        try? store.saveSettings(settings)
        if phonePushOnly {
            if shared { pendingPhoneShareTrips.insert(tripID) }
            else { pendingPhoneShareTrips.remove(tripID) }
        }
        scheduleSync(after: 0)
    }

    @discardableResult
    func recordOwnerSharingScope(tripIDs: Set<String>, shared: Bool, now: Date = .now, replaceEpoch: Bool = false) -> Bool {
        guard settings.role == .owner, let container = modelContainer else { return false }
        let ctx = ModelContext(container)
        let existing = CrossDeviceSyncKeys.loadOwnerSharingScope(in: ctx)
        let baseEpoch = OwnerSharingScopeLedger.shareEpoch(from: settings.sharingSince)
        let effectiveEpoch = replaceEpoch
            ? (existing.map { max(baseEpoch > 0 ? baseEpoch : Int64(floor(now.timeIntervalSince1970)), $0.shareEpoch + 1) } ?? (baseEpoch > 0 ? baseEpoch : Int64(floor(now.timeIntervalSince1970))))
            : max(baseEpoch, existing?.shareEpoch ?? 0)
        var ledger: OwnerSharingScopeLedger
        if !replaceEpoch, let existing, existing.shareEpoch == effectiveEpoch {
            ledger = existing
        } else if !replaceEpoch {
            ledger = OwnerSharingScopeLedger.from(scope: settings.scope, sharingSince: settings.sharingSince, updatedAt: settings.sharingSince ?? Date(timeIntervalSince1970: 0))
            ledger.shareEpoch = effectiveEpoch
        } else {
            ledger = OwnerSharingScopeLedger(shareEpoch: effectiveEpoch)
        }
        ledger.record(tripIDs: tripIDs, shared: shared, at: now)
        do {
            guard try CrossDeviceSyncKeys.saveOwnerSharingScope(ledger, in: ctx, updatedAt: now),
                  ctx.saveOrReport() else { return false }
        } catch {
            noteFailure(error)
            return false
        }
        OwnerSharingScopeLedger.noteWrite()
        if phonePushOnly {
            publishPhoneRemovals(ledger)
            let key = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.ownerSharingScopeRecordID)
            pendingPhoneDeleted.remove(key); pendingPhoneSaved.insert(key)
        }
        return true
    }

    @discardableResult
    private func publishPhoneRemovals(_ ledger: OwnerSharingScopeLedger) -> Bool {
        guard phonePushOnly, settings.role == .owner,
              settings.zoneOwnerName == accounts?.currentAccountID,
              case .selectedTrips = settings.scope,
              ledger.shareEpoch >= OwnerSharingScopeLedger.shareEpoch(from: settings.sharingSince) else { return false }
        // A replacement made in the same second advances the ledger epoch
        // beyond the server's rounded creation date. Publish both atomically.
        let scope = PhoneSyncWriter.RemovalScope(epoch: ledger.shareEpoch,
            ids: Set(ledger.entries.compactMap { $0.value.shared ? nil : $0.key }))
        return phoneRemovalIDs.withLock { current in
            guard current != scope else { return false }
            let changed = current.ids != scope.ids || !scope.ids.isEmpty
            current = scope
            return changed
        }
    }

    @discardableResult
    func reloadOwnerSharingScopeFromStore() -> Bool {
        guard settings.role == .owner, let container = modelContainer, let store = settingsStore else { return false }
        let ctx = ModelContext(container)
        guard var ledger = CrossDeviceSyncKeys.loadOwnerSharingScope(in: ctx) else { return false }
        let localEpoch = OwnerSharingScopeLedger.shareEpoch(from: settings.sharingSince)
        if localEpoch > 0, ledger.shareEpoch > 0, ledger.shareEpoch < localEpoch { return false }
        if case .selectedTrips(let currentIDs) = settings.scope, localEpoch > 0, ledger.shareEpoch == localEpoch {
            let missingIDs = currentIDs.filter { ledger.entries[$0] == nil }
            if !missingIDs.isEmpty {
                let seedStamp = settings.sharingSince ?? Date(timeIntervalSince1970: 0)
                let missingSeed = OwnerSharingScopeLedger.from(scope: .selectedTrips(missingIDs), sharingSince: settings.sharingSince, updatedAt: seedStamp)
                ledger = OwnerSharingScopeLedger.merge(missingSeed, ledger)
                if (try? CrossDeviceSyncKeys.saveOwnerSharingScope(ledger, in: ctx, updatedAt: .now)) == true {
                    _ = ctx.saveOrReport()
                    OwnerSharingScopeLedger.noteWrite()
                    if phonePushOnly {
                        let key = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.ownerSharingScopeRecordID)
                        pendingPhoneDeleted.remove(key); pendingPhoneSaved.insert(key)
                    }
                }
            }
        }
        let removalsChanged = publishPhoneRemovals(ledger)
        let updatedScope = ledger.applied(to: settings.scope)
        guard updatedScope != settings.scope else {
            if case .selectedTrips(let ids) = updatedScope, sharedTripIDs != ids { sharedTripIDs = ids }
            return removalsChanged
        }
        settings.scope = updatedScope
        if case .selectedTrips(let ids) = updatedScope { sharedTripIDs = ids }
        try? store.saveSettings(settings)
        return true
    }

    /// Out-of-order fallback for the owner's Mac when `moments-shared` delivers a
    /// `Trip` before `moments-own` has synced `ownerSharingScope`.
    @discardableResult
    func adoptRemoteOwnerSharedTrips(_ trips: [(id: String, updatedAt: Date)]) -> Bool {
        guard !phonePushOnly, settings.role == .owner, !trips.isEmpty,
              case .selectedTrips(let currentIDs) = settings.scope,
              let container = modelContainer, let store = settingsStore else { return false }
        let newTrips = trips.filter { !currentIDs.contains($0.id) }
        guard !newTrips.isEmpty else { return false }
        let ctx = ModelContext(container)
        let seedStamp = settings.sharingSince ?? Date(timeIntervalSince1970: 0)
        let localEpoch = OwnerSharingScopeLedger.shareEpoch(from: settings.sharingSince)
        var ledger = CrossDeviceSyncKeys.loadOwnerSharingScope(in: ctx)
            ?? OwnerSharingScopeLedger.from(scope: settings.scope, sharingSince: settings.sharingSince, updatedAt: seedStamp)
        if localEpoch > 0, ledger.shareEpoch < localEpoch {
            ledger = OwnerSharingScopeLedger.from(scope: settings.scope, sharingSince: settings.sharingSince, updatedAt: seedStamp)
        }
        var adoptedAny = false, latestStamp = seedStamp
        for trip in newTrips where ledger.adoptRemoteSharedTrip(trip.id, updatedAt: trip.updatedAt) {
            adoptedAny = true
            if latestStamp < trip.updatedAt { latestStamp = trip.updatedAt }
        }
        guard adoptedAny else { return false }
        if (try? CrossDeviceSyncKeys.saveOwnerSharingScope(ledger, in: ctx, updatedAt: latestStamp)) == true { _ = ctx.saveOrReport(); OwnerSharingScopeLedger.noteWrite() }
        let updatedScope = ledger.applied(to: settings.scope)
        if updatedScope != settings.scope {
            settings.scope = updatedScope
            if case .selectedTrips(let ids) = updatedScope { sharedTripIDs = ids }
            try? store.saveSettings(settings)
        }
        return true
    }

    func preselect(tripID: String) {
        preselectedTripIDs = [tripID]
        preselectionRevision &+= 1
    }

    /// Consumes pending single-chapter preselection once so abandoned or
    /// cleared choices never leak back into a later invitation.
    @discardableResult
    func consumePreselectedTripIDs() -> Set<String> {
        let pending = preselectedTripIDs
        preselectedTripIDs = []
        return pending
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

    #if os(macOS)
    /// Bind a render or launch sweep to this account and relationship. A saved
    /// scope or a stale owner-side zone snapshot cannot authorize a new write.
    static func filmAuthorization() -> OnDemandCloudMediaStore.FilmAuthorization? {
        guard let controller = current, let account = controller.accounts?.currentAccountID else {
            return nil
        }
        let original = controller.filmScope.id
        return { @MainActor [weak controller] chapter in
            guard let controller, controller === current,
                  controller.accounts?.currentAccountID == account else { return .unavailable }
            let live = controller.settings
            guard controller.filmScope.includes(original) else { return .own }
            switch (controller.phase, live.role) {
            case (.shared(isOwner: true), .owner), (.invited, .owner):
                return live.scope.contains(tripID: chapter) ? .shared : .own
            case (.shared(isOwner: false), .participant):
                guard controller.filmMembershipReady else { return .pending }
                return controller.syncedSharedTripIDs.contains(chapter) ? .shared : .own
            default:
                return .own
            }
        }
    }
    #endif

    /// The own zone brought the chapters this person shares from another
    /// device, but this device has not read the share itself yet (the iPhone
    /// asks only at launch), so `notShared` proves nothing.
    var hasSharingChosenElsewhere: Bool {
        guard phase == .notShared, let container = modelContainer else { return false }
        return CrossDeviceSyncKeys.loadOwnerSharingScope(in: ModelContext(container))?.sharedTripIDs.isEmpty == false
    }

    /// Whether the shared zone holds these photos, as far as this device
    /// knows: nil until it and every circle have been read since launch (a
    /// circle can hold a copy too), and when it holds only some of them. What
    /// another device just did can still be missing.
    func sharedZoneHolds(photoIDs: Set<String>) -> Bool? {
        guard hasReadSharedZones, !sync.catchingUp, !photoIDs.isEmpty else { return nil }
        let mayBeElsewhere: Bool = sharesInAnotherAccount
        return zoneMembership.withLock { spaces -> Bool? in
            guard let keys = spaces[.shared] else { return nil }
            let held = photoIDs.filter { keys.contains(SyncRecordKey(.mediaItem, $0)) }.count
            if held == photoIDs.count { return true }
            // A share of another account may still hold it, unseen from here.
            return held == 0 && !mayBeElsewhere ? false : nil
        }
    }

    /// Whether the list of shared chapters says all there is to say, also when
    /// it is empty. The owner chose it. An invited person has it from the
    /// shared zone, once that was read since launch and the list has caught up:
    /// the other person can take the last chapter out and stay connected.
    var knowsSharedChapters: Bool {
        guard phase == .shared(isOwner: false) else { return ownerSharesChosenChapters }
        guard hasReadSharedZones, !sync.catchingUp else { return false }
        let inZone: Set<String>? = zoneMembership.withLock { spaces in
            spaces[.shared].map { keys in Set(keys.lazy.filter { $0.type == .trip }.map(\.id)) }
        }
        return inZone == syncedSharedTripIDs
    }

    /// See ``SyncStateStore/sharesInAnotherAccount(root:accountID:fileManager:)``.
    private var sharesInAnotherAccount = false

    /// Whether what this library lacks was in no shared zone after `date`:
    /// the shared zone and every circle were read to the end since then. Only
    /// the first whole read of a launch counts. A later one can break off half
    /// way, and `sync.lastSync` is set by a failed fetch and by a send too, so
    /// an app that was already running says no until its next launch.
    func hasReadSharedZones(since date: Date) -> Bool {
        guard !sync.isInitialFetch, !sync.catchingUp, !sync.needsUpdate, sync.trouble == nil,
              let read = sharedZonesReadAt else { return false }
        return read > date
    }

    /// When all of it was here; nil while something was not read yet. With
    /// nothing shared at all there is nothing to read.
    private var sharedZonesReadAt: Date? {
        #if DEBUG
        if let testSharedZonesReadAt { return testSharedZonesReadAt }
        #endif
        let running: [CloudSyncEngine] = [privateEngine, sharedEngine].compactMap { $0 }
        return running.isEmpty ? nothingToSyncSince : wholeReadDates.readAt(running: running.map(\.contextID))
    }

    /// The shared zone and the circles of each running engine have each been
    /// read to the end once since launch; a send alone does not count.
    private var hasReadSharedZones: Bool {
        #if DEBUG
        if let testHasReadSharedZones { return testHasReadSharedZones }
        #endif
        let running: [CloudSyncEngine] = [privateEngine, sharedEngine].compactMap { $0 }
        return !running.isEmpty && running.allSatisfy { zoneReads[$0.contextID]?.isDone == true }
    }

    private func noteZoneReads(of engine: CloudSyncEngine) async {
        let reads: SharedZoneReads = await engine.sharedZoneReads
        guard privateEngine === engine || sharedEngine === engine else { return }
        guard zoneReads[engine.contextID] != reads else { return }
        wholeReadDates.note(engine.contextID, wanted: reads.wanted, read: reads.read)
        zoneReads[engine.contextID] = reads
    }

    func isShared(tripID: String) -> Bool {
        sharedTripIDs.contains(tripID)
    }

    /// Only the partner viewing a received shared chapter may set a private alias.
    func canSetPrivateChapterName(for tripID: String) -> Bool { settings.role == .participant && syncedSharedTripIDs.contains(tripID) }
    func privateChapterNameLedger() -> PrivateChapterNameLedger {
        guard settings.role == .participant else { return PrivateChapterNameLedger() }
        if let container = modelContainer { return CrossDeviceSyncKeys.loadPrivateChapterNames(in: ModelContext(container)) }
        return CrossDeviceSyncKeys.loadPrivateChapterNames(from: LibraryDecisions.shared)
    }
    private func queuePrivateChapterNamesSync(in context: ModelContext? = nil, delay: Double = 0) {
        if phonePushOnly {
            let key = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.privateChapterNamesRecordID)
            pendingPhoneDeleted.remove(key); pendingPhoneSaved.insert(key)
        } else {
            let decisionKey = CrossDeviceSyncKeys.privateChapterNamesKey
            if let context, let rowID = (try? SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == decisionKey }, in: context))?.persistentModelID {
                unsyncedChanges.merge(SyncLocalChanges(saved: [rowID]))
            } else {
                unsyncedChanges = .unknown
            }
        }
        scheduleSync(after: delay)
    }
    private func clearPrivateChapterNamesOnUnshare(_ tripIDs: Set<String>) {
        guard !tripIDs.isEmpty, let container = modelContainer,
              Self.clearPrivateChapterNames(in: container, for: tripIDs) else { return }
        queuePrivateChapterNamesSync(in: ModelContext(container), delay: 0)
    }
    /// Sets or restores (`nil`) the partner's private chapter name in `LocalDecision` and syncs `.own` only.
    @discardableResult
    func setPrivateChapterName(_ rawAlias: String?, for tripID: String, realName: String? = nil, now: Date = .now) -> Bool {
        guard canSetPrivateChapterName(for: tripID), let container = modelContainer else { return false }
        let ctx = ModelContext(container)
        let effectiveRealName = realName ?? (try? SyncModelCoding.find(Trip.self, #Predicate { $0.id == tripID }, in: ctx))?.effectiveName
        guard let encoded = try? CrossDeviceSyncKeys.setPrivateChapterName(
            rawAlias, for: tripID, realName: effectiveRealName, viewerIsOwner: false, in: ctx, updatedAt: now
        ), ctx.saveOrReport() else { return false }
        LibraryDecisions.shared.applyPersistedValue(encoded, forKey: CrossDeviceSyncKeys.privateChapterNamesKey, container: container, postNotification: true)
        queuePrivateChapterNamesSync(in: ctx, delay: 0)
        return true
    }

    #if DEBUG
    func configureForPrivateChapterNameTests(container: ModelContainer, isOwner: Bool, syncedSharedTripIDs: Set<String>) {
        modelContainer = container
        settings.role = isOwner ? .owner : .participant
        phase = isOwner ? .shared(isOwner: true) : .shared(isOwner: false)
        self.syncedSharedTripIDs = syncedSharedTripIDs
        sharedTripIDs = isOwner ? syncedSharedTripIDs : []
    }
    #endif

    /// Ends the share for both people. The owner's photos and memories stay
    /// on this Mac, including what the partner wrote. iCloud first: until
    /// the zone is gone this Mac keeps syncing as before, and with no
    /// connection nothing changes (``ShareExit``).
    func stopSharing() async {
        guard settings.role == .owner, !isExiting else { return }
        let (outcome, refusal) = await endOwnShare()
        noteExit(outcome, refusal: refusal, offline: String(localized: "You need to be online to stop sharing"))
    }

    private func endOwnShare() async -> (outcome: ShareExit.Outcome, refusal: (any Error)?) {
        isExiting = true
        accountCheckQueue.pause()
        defer {
            isExiting = false
            resumeAccountChecks()
        }
        clearExitProblem()
        let zoneID = CKRecordZone.ID(zoneName: Self.zoneName, ownerName: CKCurrentUserDefaultName)
        var refusal: (any Error)?
        // The account may change meanwhile: iCloud is then another's.
        let era: Int = accountEra
        let outcome: ShareExit.Outcome = await ShareExit.run(sendingFirst: false, ShareExit.Steps(
            // Stopped first: a running engine would make the deleted zone
            // again when its next send meets "zone not found". Also record
            // the pending deletion on disk before asking iCloud, so a lost
            // response or relaunch never recreates the deleted zone.
            stopSyncing: { () async -> Void in
                await self.privateEngine?.stop()
                await self.setZonePendingDeletion(true)
            },
            askServer: { () async -> ShareExit.Answer in
                do {
                    guard era == self.accountEra else { throw SharingError.notReady }
                    try await self.deleteOwnSharedZone(zoneID)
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
            forget: { () async -> Void in
                guard era == self.accountEra else { return }
                await self.forgetSyncing(removingReceived: false)
            }
        ))
        return (outcome, refusal)
    }

    private func deleteOwnSharedZone(_ zoneID: CKRecordZone.ID) async throws {
        #if DEBUG
        if let testEndZoneOverride { return try await testEndZoneOverride() }
        #endif
        _ = try await server().privateCloudDatabase.deleteRecordZone(withID: zoneID)
    }

    private func setZonePendingDeletion(_ pending: Bool) async {
        do {
            if let shareEngine = activeShareEngine {
                try await shareEngine.setZonePendingDeletion(pending, space: .shared)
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
        for active in activeEngines {
            await active.start()
        }
        scheduleSync(after: 0)
    }

    /// iCloud has taken this Mac out of the share: its shared-zone sync state
    /// goes, and on the partner's Mac what it received. Own-zone state is kept
    /// intact and continues syncing while `.notShared`.
    private func forgetSyncing(removingReceived: Bool) async {
        invalidateInboxVerification()
        let era: Int = accountEra
        accountCheckQueue.pause()
        defer { resumeAccountChecks() }
        if exitProblem != nil { clearExitProblem() }
        let previousRole = settings.role
        // The refusal of another share's link ends with the own share.
        if previousRole == .owner { dismissJoinFailure() }
        ownPreviewSyncTask?.cancel()
        ownPreviewSyncTask = nil
        let oldShared = sharedEngine
        let oldPrivate = privateEngine
        sharedEngine = nil
        privateEngine = nil
        engineContextIDs.removeAll()
        zoneMembership.withLock { $0.removeAll() }
        ownZoneDrops.withLock { $0.removeAll() }
        await oldShared?.stop()
        await oldPrivate?.stop()
        await settleReconcile()
        // Another account's turn: what is on disk still says that this one
        // shares, so it finds out again when it is loaded.
        guard era == accountEra else { return }
        if let oldShared {
            if effectiveDailyCirclesEnabled {
                try? await oldShared.forgetSpaceAndClearSiblingEngineStates(.shared)
            } else {
                await oldShared.forget()
            }
        }
        if previousRole == .owner, let oldPrivate {
            if effectiveDailyCirclesEnabled {
                try? await oldPrivate.forgetSpaceAndClearSiblingEngineStates(.shared)
            } else {
                try? await oldPrivate.forget(space: .shared)
            }
        } else if let store = settingsStore, let previousRole {
            try? SyncStateStore(folder: SyncStateStore.engineFolder(accountFolder: store.folder, role: previousRole)).reset()
        }
        sync = CloudSyncEngine.Status()
        var receivedStays: Bool = !removingReceived && settings.receivedStays == true
        // Who it was, before the things that say so go.
        noteShareEnded()
        let clearedPartnerState = clearPartnerStateOnShareExit(removingReceived: removingReceived) {
            receivedStays = true
            noteFailure($0)
        }
        if removingReceived, effectiveSyncScaleEnabled {
            partnerTripsEpoch.withLock { $0 &+= 1 }
        }
        invalidateTranslationsForReset()
        settings = SyncStateStore.Settings(receivedStays: receivedStays ? true : nil)
        do {
            try settingsStore?.saveSettings(settings)
        } catch {
            noteFailure(error)
        }
        if let currentID = accounts?.currentAccountID {
            accounts = SyncAccountMap(currentAccountID: currentID, partnerAccountID: nil)
        }
        sharedTripIDs = []
        syncedSharedTripIDs = []
        preselectedTripIDs = []
        pendingPhoneShareTrips.removeAll()
        phoneRemovalIDs = OSAllocatedUnfairLock(initialState: PhoneSyncWriter.RemovalScope())
        if previousRole == .owner, let container = modelContainer {
            let ctx = ModelContext(container)
            if (try? CrossDeviceSyncKeys.clearOwnerSharingScope(in: ctx)) == true {
                _ = ctx.saveOrReport()
                OwnerSharingScopeLedger.noteWrite()
                if phonePushOnly, !removingReceived {
                    let key = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.ownerSharingScopeRecordID)
                    pendingPhoneSaved.remove(key); pendingPhoneDeleted.insert(key)
                }
            }
        }
        partnerJoinedAt = nil
        phase = .notShared
        if let store = settingsStore, accounts != nil {
            try? await rebuildEngines(folder: store.folder)
        } else {
            await OnDemandCloudMediaStore.shared.configure()
            await VoiceAudioStore.shared.configure()
        }
        queueClearedPartnerStateSync(clearedPartnerState)
    }

    private func clearPartnerStateOnShareExit(
        removingReceived: Bool,
        onRemoveError: (any Error) -> Void
    ) -> (bindings: PersonRecipientBindings?, privateNamesCleared: Bool) {
        var clearedBindings: PersonRecipientBindings?
        var clearedNames = false
        if removingReceived {
            let hadBindings = modelContainer.map { PersonBindingStore.bindings(in: ModelContext($0)).values.values.contains { $0.target == .partner } } ?? false
            let hadNames = modelContainer.map { !CrossDeviceSyncKeys.loadPrivateChapterNames(in: ModelContext($0)).isEmpty } ?? false
            do {
                try removeReceivedRecords()
                if let modelContainer {
                    if hadBindings { clearedBindings = PersonBindingStore.bindings(in: ModelContext(modelContainer)) }
                    if hadNames, CrossDeviceSyncKeys.loadPrivateChapterNames(in: ModelContext(modelContainer)).isEmpty { clearedNames = true }
                }
            } catch { onRemoveError(error) }
        }
        if clearedBindings == nil, let modelContainer {
            let cleared = Self.clearPartnerBindings(in: modelContainer)
            if cleared.changed {
                clearedBindings = cleared.updated
                PersonBindingStore.notifyBindingsChangedInStore(cleared.updated, container: modelContainer)
            }
        }
        if !clearedNames, let modelContainer { clearedNames = Self.clearPrivateChapterNames(in: modelContainer) }
        return (clearedBindings, clearedNames)
    }

    private func queueClearedPartnerStateSync(_ cleared: (bindings: PersonRecipientBindings?, privateNamesCleared: Bool)) {
        if let updatedBindings = cleared.bindings {
            let syncKey = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.personRecipientBindingsRecordID)
            if phonePushOnly {
                notePhoneSave(saved: updatedBindings.isEmpty ? [] : [syncKey], deleted: updatedBindings.isEmpty ? [syncKey] : [])
            } else { scheduleSync(after: 2) }
        }
        if cleared.privateNamesCleared {
            queuePrivateChapterNamesSync(in: modelContainer.map { ModelContext($0) }, delay: phonePushOnly ? 2 : 0)
        }
    }

    @discardableResult
    static func clearPrivateChapterNames(in modelContainer: ModelContainer, for tripIDs: Set<String>? = nil, now: Date = .now) -> Bool {
        let context = ModelContext(modelContainer)
        context.autosaveEnabled = false
        let encoded: String? = tripIDs.map {
            try? CrossDeviceSyncKeys.clearPrivateChapterNames(for: $0, in: context, updatedAt: now)
        } ?? (try? CrossDeviceSyncKeys.clearAllPrivateChapterNames(in: context, updatedAt: now))
        guard let encoded else { return false }
        guard context.saveOrReport() else {
            context.rollback()
            return false
        }
        LibraryDecisions.shared.applyPersistedValue(
            encoded, forKey: CrossDeviceSyncKeys.privateChapterNamesKey, container: modelContainer, postNotification: true
        )
        return true
    }

    @discardableResult
    static func clearPartnerBindings(in modelContainer: ModelContainer) -> (updated: PersonRecipientBindings, changed: Bool) {
        let context = ModelContext(modelContainer)
        context.autosaveEnabled = false
        let result = PersonBindingStore.removePartnerBindings(in: context)
        guard result.changed else { return result }
        guard context.saveOrReport() else {
            context.rollback()
            return (PersonBindingStore.bindings(in: context), false)
        }
        return result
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
        let zoneID = CKRecordZone.ID(zoneName: Self.zoneName, ownerName: CKCurrentUserDefaultName)
        let account = accounts?.currentAccountID
        let folder = settingsStore?.folder
        let era = accountEra
        // iCloud's answer for one account says nothing about another.
        func isStillThisOwner() -> Bool {
            era == accountEra && settings.role == .owner && accounts?.currentAccountID == account && settingsStore?.folder == folder
        }
        // Until this read is done with, the next fetch reads again.
        ownerShareNeedsReading = true
        ownerShareReads += 1
        let read = ownerShareReads
        let found: CKShare?
        do {
            #if DEBUG
            if let override = testFetchOwnerShareOverride {
                found = try await resolveZoneWideShare(in: zoneID) { try await override(zoneID) }
            } else {
                guard let cloud else { return }
                found = try await fetchZoneWideShare(in: cloud.privateCloudDatabase, zoneID: zoneID)
            }
            #else
            guard let cloud else { return }
            found = try await fetchZoneWideShare(in: cloud.privateCloudDatabase, zoneID: zoneID)
            #endif
        } catch {
            // Offline or busy: keep what was known (at launch, from the
            // saved settings), and let the engine start; it syncs once the
            // network is back.
            guard isStillThisOwner() else { return }
            switch phase {
            case .invited, .shared(isOwner: true):
                return
            default:
                phase = settings.partnerAccountID == nil ? .invited : .shared(isOwner: true)
                return
            }
        }
        // Sharing may have been stopped or the account changed while the share was read.
        guard isStillThisOwner() else { return }
        guard let share = found else {
            // The zone and share are gone (stopped on his other Mac).
            await shareEnded()
            return
        }
        noteSharingSince(share)
        let placesEnded = await endPlacesOfThoseWhoLeft(share)
        guard isStillThisOwner() else { return }
        // A read begun meanwhile, for a newer change, clears this itself.
        if read == ownerShareReads { ownerShareNeedsReading = !placesEnded }
        let partner = share.participants.first { $0.role != .owner && $0.acceptanceStatus == .accepted }
        if let partner {
            let wasInvited: Bool = phase == .invited
            phase = .shared(isOwner: true)
            notePartnerAccepted(partner.userIdentity.userRecordID?.recordName, wasInvited: wasInvited)
        } else {
            noteShareEnded()
            phase = .invited
        }
        await forgetTheZoneOfAnotherShare()
    }

    /// The share has somebody in it. Nil: iCloud doesn't say who, which is no
    /// sign that whoever was in it before is gone.
    private func notePartnerAccepted(_ id: String?, wasInvited: Bool) {
        guard let id else {
            if wasInvited { lookForWhatMayGoAgain() }
            return
        }
        let before: String? = settings.partnerAccountID
        let whole: ShareHistory = (try? wholeShareHistory()) ?? ownShareHistory
        let wasGone: Bool = before.map { whole.hasEnded(Self.accountMark(of: $0)) } ?? true
        if id != before {
            // Someone else took the place of who was in this share before.
            if before != nil { noteShareEnded() }
            settings.partnerAccountID = id
            try? settingsStore?.saveSettings(settings)
            if let current = accounts?.currentAccountID {
                accounts = SyncAccountMap(currentAccountID: current, partnerAccountID: id)
            }
        }
        notePartnerJoined()
        if id != before || wasGone || wasInvited { lookForWhatMayGoAgain() }
    }

    /// When the share now in place was made, by the server's clock
    /// (`SyncStateStore.Settings.sharingSince`): after a restore, what the
    /// partner wrote since then and the zone no longer has leaves this Mac.
    /// Kept for a share made before this was saved, too, once it is read.
    private func noteSharingSince(_ share: CKShare) {
        guard let made = share.creationDate else { return }
        noteSharingSince(made)
    }

    private func noteSharingSince(_ made: Date) {
        #if os(iOS)
        if settings.sharingSince == made { return }
        #else
        if let known = settings.sharingSince, abs(known.timeIntervalSince(made)) < 1 { return }
        #endif
        phoneRemovalIDs.withLock { $0 = .init() }
        if let known = settings.sharingSince, abs(known.timeIntervalSince(made)) >= 1 {
            // Another share than the one this device knew: that one ended
            // while it was away. Who is in this one is read next.
            noteShareEnded()
            settings.partnerAccountID = nil
            settings.joinedParticipantIDs = nil
            sharedZoneIsAnother = true
            ownerShareNeedsReading = true
        }
        settings.sharingSince = made
        if phonePushOnly { _ = reloadOwnerSharingScopeFromStore() }
        try? settingsStore?.saveSettings(settings)
    }

    /// After each fetch the owner's Mac reads the share again when it may
    /// have changed: the share record came down (the partner joined or
    /// left), she has not joined yet, or the last read did not finish. Without this the owner saw her join
    /// or leave only at the next launch.
    private func fetchCompleted(broughtShare: Bool) async {
        if broughtShare { invalidateInboxVerification() }
        defer {
            #if os(macOS)
            // A resumed send can itself finish a fetch. Do not start another
            // verification pass unless the share changed or the lookup failed.
            if inboxGate.generation == nil { requestInboxVerification() }
            #else
            requestInboxVerification()
            #endif
        }
        guard settings.role == .owner, broughtShare || phase == .invited || ownerShareNeedsReading else { return }
        let previous = filmScope
        do {
            try await refreshOwnerShare()
            if settings.role == .owner, previous != filmScope, let cloud {
                await syncOnDemandMediaStoreConfiguration(cloud: cloud)
            }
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
        guard settings.role == .participant, let cloud, let owner = settings.zoneOwnerName, let sharedEngine, !confirmingShare else { return }
        confirmingShare = true
        defer { confirmingShare = false }
        let zoneID = CKRecordZone.ID(zoneName: Self.zoneName, ownerName: owner)
        do {
            _ = try await cloud.sharedCloudDatabase.record(for: CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID))
            await sharedEngine.shareConfirmedAfterRestore()
        } catch where Self.meansShareIsGone(error, in: zoneID) {
            guard self.sharedEngine === sharedEngine, settings.role == .participant,
                  settings.zoneOwnerName == owner else { return }
            await shareEnded()
        } catch {
            MomentsLog.error(.sharing, "share-check-after-restore-failed", error: error)
        }
    }

    /// The answer CloudKit gives for a share or shared zone that was deleted.
    nonisolated static func meansShareIsGone(_ code: CKError.Code) -> Bool {
        let gone: [CKError.Code] = [.zoneNotFound, .unknownItem, .userDeletedZone]
        return gone.contains(code)
    }

    /// A lookup of the zone-wide share may also report a missing share
    /// record. Every nested answer must refer to that same lookup.
    nonisolated static func meansShareIsGone(_ error: any Error, in zoneID: CKRecordZone.ID) -> Bool {
        guard let ckError = error as? CKError else { return false }
        guard ckError.code == .partialFailure else { return meansShareIsGone(ckError.code) }
        guard let errors = ckError.partialErrorsByItemID, !errors.isEmpty else { return false }
        let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID)
        return errors.allSatisfy { key, child in
            (key as? CKRecordZone.ID == zoneID || key as? CKRecord.ID == shareID)
                && meansShareIsGone(child, in: zoneID)
        }
    }

    /// Extracted fields from an incoming CloudKit share invitation so
    /// `accept(_:)` and unit tests exercise the exact same zone-prefix routing
    /// and couple-share isolation logic without needing a live `CKShare.Metadata`.
    struct IncomingInvitation: Sendable {
        let zoneName: String
        let zoneOwnerName: String
        let ownerAccountID: String?
        let sharingSince: Date?
        let shareTitle: String?

        init(
            zoneName: String,
            zoneOwnerName: String,
            ownerAccountID: String? = nil,
            sharingSince: Date? = nil,
            shareTitle: String? = nil
        ) {
            self.zoneName = zoneName
            self.zoneOwnerName = zoneOwnerName
            self.ownerAccountID = ownerAccountID
            self.sharingSince = sharingSince
            self.shareTitle = shareTitle
        }

        init(_ metadata: CKShare.Metadata) {
            self.zoneName = metadata.share.recordID.zoneID.zoneName
            self.zoneOwnerName = metadata.share.recordID.zoneID.ownerName
            self.ownerAccountID = metadata.ownerIdentity.userRecordID?.recordName
            self.sharingSince = metadata.share.creationDate
            self.shareTitle = metadata.share[CKShare.SystemFieldKey.title] as? String
        }
    }

    /// Outcome of routing an incoming share invitation strictly by its CloudKit
    /// zone name prefix (``CircleZoneDiscovery/routeInvitation(zoneName:)``).
    enum AcceptRouteOutcome: Equatable, Sendable {
        /// `moments-shared`: ran the two-person couple share acceptance path.
        case acceptedPartnerShare
        /// `moments-shared`: couple share acceptance failed (see `joining` / `lastError`).
        case failedPartnerShare
        /// `moments-shared`: the owner opened the link they made themselves
        /// (it is an ordinary link now); nothing changes and it still works.
        case ownInvitation
        /// `moments-shared`: this account shares its own chapters, so it can't
        /// join another share before it ends that one; nothing changes and the
        /// link still works.
        case refusedWhileOwner
        /// `moments-circle-*` while ``DailyCirclesFlag/isEnabled`` is off:
        /// refused before touching CloudKit or existing couple share state.
        case refusedCircleFlagOff(circleID: String)
        /// `moments-circle-*` while ``DailyCirclesFlag/isEnabled`` is on:
        /// handed to the circle invitation hook without touching couple share state.
        case routedToCircleHook(circleID: String, zoneName: String)
        /// Any unrecognized, malformed, forged, or reserved zone name:
        /// refused before touching CloudKit or existing couple share state.
        case refusedUnknownZone(zoneName: String)
        /// A link that belongs to a chapter shared with friends, or may belong
        /// to one: `openFriendLink` got it. Nothing here changed.
        case handedToFriends
    }

    /// Opens the page for a friend chapter's link. Nil while there is none;
    /// then such a link is refused like any unknown one.
    @ObservationIgnored var openFriendLink: ((FriendChapterLink) -> Void)?

    /// What `accept` hands on instead of refusing it. To somebody who isn't
    /// in yet iCloud tells no zone name, so this comes before the routing by
    /// name; `moments-shared` and circles never go this way.
    nonisolated static func isForFriends(_ meaning: FriendLinkMeaning) -> Bool { meaning != .somethingElse }

    /// The partner opened an invitation link. Routes strictly by CloudKit zone
    /// name prefix so only `moments-shared` enters the couple-share path, while
    /// `moments-circle-*` and any other prefix can never overwrite an existing
    /// couple share.
    @discardableResult
    func accept(_ metadata: CKShare.Metadata) async -> AcceptRouteOutcome? {
        guard let cloud else { return nil }
        // Only the link goes on: the page reads again what it says.
        if FriendChapterFlag.isEnabled, let openFriendLink,
           let link = metadata.share.url.flatMap({ FriendChapterLink(pasted: $0.absoluteString) }),
           Self.isForFriends(FriendLinkCloudKit.meaning(
               of: metadata, in: cloud.containerIdentifier, account: accounts?.currentAccountID ?? ""
           )) {
            openFriendLink(link)
            return .handedToFriends
        }
        return await routeAndAccept(
            IncomingInvitation(metadata),
            metadata: metadata,
            dailyCirclesEnabled: effectiveDailyCirclesEnabled,
            acceptCloudShare: {
                _ = try await cloud.accept(metadata)
            },
            refreshAccountAfterAccept: {
                _ = await self.performAccountCheck(depth: .fetchUserID, readZoneIfKept: false, allowWhilePaused: true)
            },
            rebuildAndSync: { folder in
                try await self.rebuildEngines(folder: folder)
                self.scheduleSync(after: 0)
            }
        )
    }

    @discardableResult
    func routeAndAccept(
        _ invitation: IncomingInvitation,
        metadata: CKShare.Metadata? = nil,
        dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled,
        acceptCloudShare: @MainActor () async throws -> Void,
        refreshAccountAfterAccept: @MainActor () async -> Void,
        rebuildAndSync: @MainActor (URL) async throws -> Void
    ) async -> AcceptRouteOutcome {
        switch CircleZoneDiscovery.routeInvitation(zoneName: invitation.zoneName) {
        case .partnerShared:
            return await acceptPartnerShare(
                invitation,
                metadata: metadata,
                acceptCloudShare: acceptCloudShare,
                refreshAccountAfterAccept: refreshAccountAfterAccept,
                rebuildAndSync: rebuildAndSync
            )

        case .circle(let circleID, let zoneName):
            guard dailyCirclesEnabled else {
                refuseInvitation(
                    message: String(localized: "Moments can't join circles in this version yet."),
                    logEvent: "accept-circle-refused-flag-off",
                    diagnosticCode: "Sharing/circleUnavailable"
                )
                return .refusedCircleFlagOff(circleID: circleID)
            }
            await handleCircleInvitationHook(
                circleID: circleID,
                zoneName: zoneName,
                invitation: invitation,
                metadata: metadata,
                dailyCirclesEnabled: dailyCirclesEnabled
            )
            return .routedToCircleHook(circleID: circleID, zoneName: zoneName)

        case .friendChapter(let zoneName), .unsupportedFriendChapter(let zoneName), .unknown(let zoneName):
            // Another link may be joining right now: it goes on, and says itself how it ends.
            let isJoining = joining == .inProgress
            // Try Again must not open an earlier link instead of this one.
            if !isJoining { lastInvitation = nil }
            refuseInvitation(
                message: String(localized: "This invitation link can't be opened by Moments."),
                logEvent: "accept-unknown-zone-refused",
                diagnosticCode: "Sharing/unknownInvitationZone",
                endsJoining: !isJoining
            )
            return .refusedUnknownZone(zoneName: zoneName)
        }
    }

    private func acceptPartnerShare(
        _ invitation: IncomingInvitation,
        metadata: CKShare.Metadata?,
        acceptCloudShare: @MainActor () async throws -> Void,
        refreshAccountAfterAccept: @MainActor () async -> Void,
        rebuildAndSync: @MainActor (URL) async throws -> Void
    ) async -> AcceptRouteOutcome {
        // Ending the old share clears the sharing settings when it is done.
        while isExiting, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
        accountCheckQueue.pause()
        defer { resumeAccountChecks() }
        await runningAccountCheck?.value
        if metadata?.participantRole == .owner
            || invitation.zoneOwnerName == CKCurrentUserDefaultName
            || (invitation.ownerAccountID != nil && invitation.ownerAccountID == accounts?.currentAccountID) {
            MomentsLog.notice(.sharing, "accept-own-invitation")
            joining = nil
            return .ownInvitation
        }
        if let metadata {
            lastInvitation = metadata
        }
        // An invitation being made goes on; `joining` would stop it halfway.
        guard !isInviting else { return refuseWhileOwner() }
        joining = .inProgress
        do {
            // As participant this account would lose hold of a share of its
            // own while others still read it. Another device may have made or
            // ended one, so iCloud is asked first.
            for _ in 0..<2 where settingsStore == nil { await refreshAccountAfterAccept() }
            guard let account = accounts?.currentAccountID, let store = settingsStore else {
                if libraryOfAnother != nil {
                    joining = .failed(String(localized: "Apple Account changed", table: "Settings"))
                    return .failedPartnerShare
                }
                let why: any Error = phase == .signedOut ? CKError(.notAuthenticated) : SharingError.notReady
                throw why
            }
            let era: Int = accountEra
            switch settings.role {
            case .owner?:
                try await refreshOwnerShare()
            case .participant?:
                break
            case nil:
                try await discoverRole(accountID: account, store: store, allowWhilePaused: true, rebuildWhenNone: false)
            }
            guard settings.role != .owner else { return refuseWhileOwner() }
            // This device may not have heard yet that the account left that
            // share and made its own, or it has both since an older version.
            if settings.role == .participant, try await ownerShare() != nil { return refuseWhileOwner() }
            guard era == accountEra else { throw SharingError.notReady }
            try await acceptCloudShare()
            await refreshAccountAfterAccept()
            guard let store = settingsStore, let accounts, accounts.currentAccountID == account else {
                joining = .failed(lastError)
                return .failedPartnerShare
            }
            let accepted: Int = accountEra
            let newZoneOwner = invitation.zoneOwnerName
            let newSharingSince = invitation.sharingSince
            try await resetStaleParticipantStateIfNeeded(
                store: store,
                newZoneOwnerName: newZoneOwner,
                newSharingSince: newSharingSince
            )
            guard accepted == accountEra else { throw SharingError.notReady }
            settings.role = .participant
            settings.zoneOwnerName = newZoneOwner
            settings.partnerAccountID = invitation.ownerAccountID
            settings.sharingSince = newSharingSince
            try store.saveSettings(settings)
            self.accounts = SyncAccountMap(currentAccountID: accounts.currentAccountID, partnerAccountID: settings.partnerAccountID)
            phase = .shared(isOwner: false)
            notePartnerJoined()
            try await rebuildAndSync(store.folder)
            joining = nil
            return .acceptedPartnerShare
        } catch {
            noteFailure(error)
            joining = .failed(Self.joinFailureMessage(for: error))
            return .failedPartnerShare
        }
    }

    private func refuseWhileOwner() -> AcceptRouteOutcome {
        refuseInvitation(
            message: String(localized: "You’re already sharing your own chapters, and only one share works at a time. To join your partner’s, first stop sharing or withdraw your invitation in Settings › Sharing, then open this link again.", table: "Settings"),
            logEvent: "accept-refused-while-owner",
            diagnosticCode: "Sharing/alreadyOwner"
        )
        return .refusedWhileOwner
    }

    /// True while a link that was opened may still change who shares with
    /// whom. An owner's own share is never changed by one.
    var mayJoinAnotherShare: Bool {
        joining == .inProgress || (joining != nil && settings.role != .owner)
    }

    /// Entry point for accepting a daily-circle invitation (`moments-circle-*`)
    /// when ``DailyCirclesFlag/isEnabled`` is on. Accepts via ``CircleSharingManager``
    /// without ever touching `moments-shared` settings, `phase`, or `lastInvitation`.
    private func handleCircleInvitationHook(
        circleID: String,
        zoneName: String,
        invitation: IncomingInvitation,
        metadata: CKShare.Metadata?,
        dailyCirclesEnabled: Bool
    ) async {
        _ = (circleID, zoneName)
        guard hasCircleCloudTransport else {
            MomentsLog.notice(.sharing, "accept-circle-hook-noop")
            return
        }
        do {
            _ = try await circleManager.acceptCircleInvitation(
                invitation,
                metadata: metadata,
                dailyCirclesEnabled: dailyCirclesEnabled
            )
        } catch {
            #if DEBUG
            labLastFailure = error
            #endif
            MomentsLog.error(.sharing, "circle-invitation-accept-failed", error: error)
        }
    }

    // MARK: Daily Circles (behind DailyCirclesFlag)

    @discardableResult
    func createCircle(id: String = UUID().uuidString, name: String, kind: DailyCircle.Kind = .group, iconGlyph: String = "", ownerDisplayName: String = "", dailyCirclesEnabled: Bool? = nil) async throws -> CreatedCircleResult {
        try await circleManager.createCircle(id: id, name: name, kind: kind, iconGlyph: iconGlyph, ownerDisplayName: ownerDisplayName, dailyCirclesEnabled: dailyCirclesEnabled)
    }

    func prepareCircleInvitation(forCircleID circleID: String, dailyCirclesEnabled: Bool? = nil) async throws -> CircleInvitation {
        try await circleManager.prepareInvitation(forCircleID: circleID, dailyCirclesEnabled: dailyCirclesEnabled)
    }

    @discardableResult
    func acceptCircleInvitation(_ invitation: IncomingInvitation, metadata: CKShare.Metadata? = nil, dailyCirclesEnabled: Bool? = nil) async throws -> String {
        try await circleManager.acceptCircleInvitation(invitation, metadata: metadata, dailyCirclesEnabled: dailyCirclesEnabled)
    }

    func removeCircleMember(accountID: String, fromCircleID circleID: String, dailyCirclesEnabled: Bool? = nil) async throws {
        try await circleManager.removeMember(accountID: accountID, fromCircleID: circleID, dailyCirclesEnabled: dailyCirclesEnabled)
    }

    func leaveCircle(circleID: String, dailyCirclesEnabled: Bool? = nil) async throws {
        try await circleManager.leaveCircle(circleID: circleID, dailyCirclesEnabled: dailyCirclesEnabled)
    }

    func dissolveCircle(circleID: String, dailyCirclesEnabled: Bool? = nil) async throws {
        try await circleManager.dissolveCircle(circleID: circleID, dailyCirclesEnabled: dailyCirclesEnabled)
    }

    @discardableResult
    func handleRemoteCircleZoneEnded(circleID: String, zoneID: CKRecordZone.ID, isSharedDatabase: Bool? = nil, dailyCirclesEnabled: Bool? = nil) async -> Int {
        await circleManager.handleRemoteCircleDissolved(circleID: circleID, zoneID: zoneID, isSharedDatabase: isSharedDatabase, dailyCirclesEnabled: dailyCirclesEnabled)
    }

    /// Per-account persistence file for unsent daily-send drafts under
    /// `Sync/account-<hash>/daily-send-unsent.json`.
    var dailySendPendingStoreURL: URL? {
        guard !lockedForAccountSwitch, let folder = settingsStore?.folder else { return nil }
        return DailySendQueue.pendingStoreURL(accountFolder: folder)
    }

    // Cached settings drive the UI, never permission to import or send.
    @ObservationIgnored let inboxGate = InboxShareGate()
    @ObservationIgnored private var inboxVerification: Task<Void, Never>?
    @ObservationIgnored var onInboxVerification: (@MainActor (String?) -> Void)?
    #if DEBUG
    @ObservationIgnored var testInboxLookup: (@MainActor () async throws -> (String, String, Date)?)?
    #endif

    var inboxShareGeneration: String? {
        guard !lockedForAccountSwitch, !isExiting, joining != .inProgress, case .shared = phase else { return nil }
        return inboxGate.generation
    }

    func invalidateInboxVerification() {
        inboxVerification?.cancel()
        inboxVerification = nil
        inboxGate.invalidate()
    }

    // Do not wait on CloudKit from the serialized account-check queue.
    func requestInboxVerification() {
        guard !isExiting, inboxVerification == nil else { return }
        #if os(iOS)
        guard onInboxVerification != nil else { return }
        #else
        guard activeShareEngine != nil, effectiveDailyCirclesEnabled else { return }
        #endif
        inboxGate.invalidate()
        Task { @MainActor [weak self] in await self?.verifyInboxShare() }
    }

    func verifyInboxShare(forLeaveFlush: Bool = false) async {
        guard isExiting == forLeaveFlush else { return }
        if let pending = inboxVerification {
            await pending.value
            return
        }
        guard !lockedForAccountSwitch, joining != .inProgress,
              case .shared(let isOwner) = phase, let role = settings.role, isOwner == (role == .owner),
              let account = accounts?.currentAccountID, !isForeignAccount(account),
              let partner = settings.partnerAccountID, !partner.isEmpty, partner != account,
              role == .owner || settings.zoneOwnerName == partner else { return }
        let expectedDate = settings.sharingSince
        let zoneID = CKRecordZone.ID(zoneName: settings.zoneName, ownerName: isOwner ? CKCurrentUserDefaultName : partner)
        let revision = inboxGate.invalidate()
        let task = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            let answer = try? await self.lookupInboxShare(zoneID: zoneID, isOwner: isOwner)
            guard !Task.isCancelled else { return }
            self.inboxVerification = nil
            guard let (current, recipient, created) = answer, current == account, recipient == partner,
                  expectedDate == nil || expectedDate == created else {
                if !forLeaveFlush { self.onInboxVerification?(nil) }
                return
            }
            // A missing participant date is resolved only for the inbox. Never
            // rewrite lifecycle history or skip a future invitation reset.
            let token = Self.accountMark(of: "\(role.rawValue)|\(created.timeIntervalSince1970.bitPattern)|\(partner)")
            #if os(macOS)
            // Mac preview storage can outlive the account. Include both
            // identities and the exact server creation instant in its receipt.
            let destination = Self.accountMark(of: "\(account)|\(zoneID.zoneName)|\(token)")
            guard self.inboxGate.confirm(destination, revision: revision, created: created) else { return }
            if !forLeaveFlush, let engine = self.activeShareEngine,
               await engine.resumeMacInbox(generation: destination),
               self.activeShareEngine === engine, self.inboxGate.generation == destination {
                self.scheduleSync(after: 0)
            }
            #else
            guard self.inboxGate.confirm(token, revision: revision) else { return }
            if forLeaveFlush { return }
            self.onInboxVerification?(token)
            await self.activeShareEngine?.resumeVerifiedInboxSaves(generation: token)
            #endif
        }
        inboxVerification = task
        await task.value
    }

    private func lookupInboxShare(zoneID: CKRecordZone.ID, isOwner: Bool) async throws -> (String, String, Date)? {
        #if DEBUG
        if let testInboxLookup { return try await testInboxLookup() }
        #endif
        guard let cloud else { return nil }
        let database = isOwner ? cloud.privateCloudDatabase : cloud.sharedCloudDatabase
        guard let share = try await fetchZoneWideShare(in: database, zoneID: zoneID),
              let date = share.creationDate,
              let current = share.currentUserParticipant, current.acceptanceStatus == .accepted,
              (current.role == .owner) == isOwner,
              let account = current.userIdentity.userRecordID?.recordName else { return nil }
        let others = share.participants.filter { $0.role != .owner && $0.acceptanceStatus == .accepted }
        guard others.count == 1,
              let recipient = (isOwner ? others[0] : share.owner).userIdentity.userRecordID?.recordName else { return nil }
        return (account, recipient, date)
    }

    /// True when an active sync engine holds a registered slot for `target`
    /// and ``DailyCirclesFlag`` is enabled.
    func hasDailySyncSlot(for target: DailyRecipient, dailyCirclesEnabled: Bool? = nil) async -> Bool {
        let enabled = dailyCirclesEnabled ?? effectiveDailyCirclesEnabled
        guard !lockedForAccountSwitch, enabled else { return false }
        if let priv = privateEngine, await priv.hasRegisteredSlot(for: target, dailyCirclesEnabled: enabled) { return true }
        if let shared = sharedEngine, await shared.hasRegisteredSlot(for: target, dailyCirclesEnabled: enabled) { return true }
        return false
    }

    /// Enqueues a committed `DailyMoment` into the matching sync slot on
    /// `privateEngine` or `sharedEngine`. Callers performing multi-target
    /// fan-out pass `scheduleSync: false` per target and invoke
    /// `scheduleSync(after: 0, readZone: false)` once after all targets succeed.
    @discardableResult
    func enqueueDailyMoment(
        id momentID: String,
        target: DailyRecipient,
        scheduleSync shouldSchedule: Bool = true,
        dailyCirclesEnabled: Bool? = nil,
        stillCurrent: @MainActor () -> Bool = { true }
    ) async throws -> Bool {
        let enabled = dailyCirclesEnabled ?? effectiveDailyCirclesEnabled
        guard !lockedForAccountSwitch, enabled else { return false }
        if let priv = privateEngine, await priv.hasRegisteredSlot(for: target, dailyCirclesEnabled: enabled) {
            guard stillCurrent() else { return false }
            let queued = try await priv.enqueueDailyMoment(id: momentID, target: target, dailyCirclesEnabled: enabled)
            if queued, shouldSchedule { _ = scheduleSync(after: 0, readZone: false) }
            return queued
        }
        if let shared = sharedEngine, await shared.hasRegisteredSlot(for: target, dailyCirclesEnabled: enabled) {
            guard stillCurrent() else { return false }
            let queued = try await shared.enqueueDailyMoment(id: momentID, target: target, dailyCirclesEnabled: enabled)
            if queued, shouldSchedule { _ = scheduleSync(after: 0, readZone: false) }
            return queued
        }
        return false
    }

    /// Rolls back an unsent pending `DailyMoment` from the matching sync slot
    /// when a multi-target fan-out fails mid-way.
    @discardableResult
    func discardPendingDailyMoment(
        id momentID: String,
        target: DailyRecipient,
        dailyCirclesEnabled: Bool? = nil
    ) async -> Bool {
        let enabled = dailyCirclesEnabled ?? effectiveDailyCirclesEnabled
        guard !lockedForAccountSwitch, enabled else { return false }
        if let priv = privateEngine, await priv.hasRegisteredSlot(for: target, dailyCirclesEnabled: enabled) {
            return await priv.discardPendingDailyMoment(id: momentID, target: target, dailyCirclesEnabled: enabled)
        }
        if let shared = sharedEngine, await shared.hasRegisteredSlot(for: target, dailyCirclesEnabled: enabled) {
            return await shared.discardPendingDailyMoment(id: momentID, target: target, dailyCirclesEnabled: enabled)
        }
        return false
    }

    private var hasCircleCloudTransport: Bool {
        #if DEBUG
        if testCircleCloud != nil { return true }
        #endif
        return cloud != nil
    }

    private func makeCircleSharingContext() -> CircleSharingContext? {
        guard !lockedForAccountSwitch, let modelContainer, let store = settingsStore, let accounts else { return nil }
        let circleCloud: any CircleSharingCloud
        #if DEBUG
        if let override = testCircleCloud { circleCloud = override }
        else if let cloud { circleCloud = LiveCircleSharingCloud(container: cloud) }
        else { return nil }
        #else
        guard let cloud else { return nil }
        circleCloud = LiveCircleSharingCloud(container: cloud)
        #endif
        let era: Int = accountEra
        return CircleSharingContext(
            modelContainer: modelContainer, accountFolder: store.folder,
            currentAccountID: accounts.currentAccountID, phonePushOnly: phonePushOnly, cloud: circleCloud,
            registerSlot: { [weak self] registration, isSharedDatabase in
                guard let self, era == self.accountEra else { throw CircleSharingError.notReady }
                return try await self.ensureCircleEngineAndRegister(registration, isSharedDatabase: isSharedDatabase)
            },
            unregisterSlot: { [weak self] zoneID, isSharedDatabase, forgetState in
                guard let self else { return false }
                let target = isSharedDatabase ? self.sharedEngine : self.privateEngine
                guard let target else { return false }
                let removed = try await target.unregisterCircleSlot(zoneID: zoneID, forgetState: forgetState)
                if removed, await target.registeredZoneIDs.isEmpty {
                    await target.stop()
                    self.engineContextIDs.remove(target.contextID)
                    if isSharedDatabase, self.sharedEngine === target { self.sharedEngine = nil }
                    if !isSharedDatabase, self.privateEngine === target { self.privateEngine = nil }
                }
                return removed
            },
            setZonePendingDeletion: { [weak self] pending, zoneID in
                guard let self else { return }
                if era == self.accountEra, let priv = self.privateEngine {
                    try await priv.setZonePendingDeletion(pending, zoneID: zoneID)
                } else if let circleID = CircleZoneDiscovery.circleID(fromZoneName: zoneID.zoneName) {
                    try SyncStateStore(folder: SyncStateStore.circleEngineFolder(accountFolder: store.folder, circleID: circleID)).setZonePendingDeletion(pending)
                }
            },
            setCircleArrivalsSuppressed: { [weak self] suppressed, zoneID, isSharedDatabase in
                guard let self else { return }
                let target = isSharedDatabase ? self.sharedEngine : self.privateEngine
                await target?.setCircleArrivalsSuppressed(suppressed, zoneID: zoneID)
            },
            scheduleSync: { [weak self] readZone in _ = self?.scheduleSync(after: 0, readZone: readZone) },
            notePhoneSave: { [weak self] saved, deleted in self?.notePhoneSave(saved: saved, deleted: deleted) },
            isCurrent: { [weak self] in self?.accountEra == era }
        )
    }

    private func ensureCircleEngineAndRegister(_ registration: CloudSyncEngine.ZoneRegistration, isSharedDatabase: Bool) async throws -> Int {
        if let existing = isSharedDatabase ? sharedEngine : privateEngine {
            _ = try await existing.registerCircleSlot(registration, dailyCirclesEnabled: true)
            return await existing.registeredCircleZoneIDs.count
        }
        guard let modelContainer, let store = settingsStore, let accounts else { throw CircleSharingError.notReady }
        let previews = SharedPreviewFiles.standard ?? SharedPreviewFiles(folder: store.folder.appending(path: "previews"))
        let deviceID = Self.loadDeviceID(root: store.folder.deletingLastPathComponent())
        let scope: SyncDatabaseScope = isSharedDatabase ? .sharedDatabase : .privateDatabase
        let excluded: Set<CKRecordZone.ID> = isSharedDatabase ? [] : [ownPreviewsZoneID]
        let flagProvider = makeDailyCirclesEnabledProvider()
        let ritualsProvider = makeCoupleRitualsEnabledProvider()
        let voiceProvider = makeVoiceMemoriesEnabledProvider()
        let scaleProvider = makeSyncScaleEnabledProvider()
        let epochProvider = makePartnerTripsEpochProvider()
        let tripsChangedHandler: (@Sendable () -> Void)? = isSharedDatabase ? makePartnerTripsChangedHandler() : nil
        let engine: CloudSyncEngine
        if let cloud {
            engine = try CloudSyncEngine(
                container: modelContainer, database: isSharedDatabase ? cloud.sharedCloudDatabase : cloud.privateCloudDatabase,
                scope: scope, zones: [registration], excludedZoneIDs: excluded, accounts: accounts, previews: previews,
                voiceAudioRoot: VoiceAudioStore.shared.rootFolder,
                deviceID: deviceID, extraAssetFile: extraAssetFile, storeExtraAsset: storeExtraAsset,
                dailyCirclesEnabled: flagProvider, coupleRitualsEnabled: ritualsProvider, voiceMemoriesEnabled: voiceProvider, scaleEnabled: scaleProvider,
                partnerTripsEpochProvider: epochProvider, onPartnerTripsChanged: tripsChangedHandler
            )
        } else {
            #if DEBUG
            engine = try CloudSyncEngine.makeForTesting(
                container: modelContainer, scope: scope, zones: [registration], excludedZoneIDs: excluded,
                accounts: accounts, previews: previews, voiceAudioRoot: VoiceAudioStore.shared.rootFolder, deviceID: deviceID, extraAssetFile: extraAssetFile,
                storeExtraAsset: storeExtraAsset, dailyCirclesEnabled: flagProvider, coupleRitualsEnabled: ritualsProvider, voiceMemoriesEnabled: voiceProvider, scaleEnabled: scaleProvider,
                partnerTripsEpochProvider: epochProvider, onPartnerTripsChanged: tripsChangedHandler
            )
            #else
            throw CircleSharingError.notReady
            #endif
        }
        if isSharedDatabase { sharedEngine = engine } else { privateEngine = engine }
        engineContextIDs.insert(engine.contextID)
        if cloud != nil {
            let previous = runningSync
            let task = Task { [weak self] in
                await previous?.value
                guard let self else { return }
                await self.wireAndStartEngine(engine, isSharedDB: isSharedDatabase, startLive: true, on: self.placeBoard)
            }
            runningSync = task
            await task.value
        } else {
            await wireAndStartEngine(engine, isSharedDB: isSharedDatabase, startLive: false, on: placeBoard)
        }
        observeSaves()
        observeActivation()
        observeNetwork()
        return await engine.registeredCircleZoneIDs.count
    }

    private func persistedCircleRegistrations(folder: URL) -> (privateZones: [CloudSyncEngine.ZoneRegistration], sharedZones: [CloudSyncEngine.ZoneRegistration]) {
        guard effectiveDailyCirclesEnabled, let modelContainer,
              let circles = try? ModelContext(modelContainer).fetch(FetchDescriptor<DailyCircle>()) else { return ([], []) }
        let index = CircleAccountIndex.load(accountFolder: folder)
        var priv: [CloudSyncEngine.ZoneRegistration] = []
        var shared: [CloudSyncEngine.ZoneRegistration] = []
        for circle in circles {
            guard let validID = try? CircleSharingManager.validateCircleID(circle.id) else { continue }
            let zoneName = circle.zoneName.isEmpty ? SyncStateStore.circleZoneName(for: validID) : circle.zoneName
            guard CircleZoneDiscovery.circleID(fromZoneName: zoneName) == validID else { continue }
            let ownerName = circle.isSharedDatabase ? circle.zoneOwnerName : CKCurrentUserDefaultName
            guard !ownerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  index.matches(circleID: validID, isSharedDatabase: circle.isSharedDatabase, zoneOwnerName: ownerName) else { continue }
            let reg = CloudSyncEngine.ZoneRegistration(
                kind: .circle(id: validID), zoneID: CKRecordZone.ID(zoneName: zoneName, ownerName: ownerName),
                stateFolder: SyncStateStore.circleEngineFolder(accountFolder: folder, circleID: validID), phonePushOnly: phonePushOnly
            )
            if circle.isSharedDatabase { shared.append(reg) } else { priv.append(reg) }
        }
        // Only recovery can lack the local membership row. Never let an
        // index override a conflicting row or register a different account.
        if let current = accounts?.currentAccountID,
           SyncStateStore.accountFolder(root: folder.deletingLastPathComponent(), accountID: current).lastPathComponent == folder.lastPathComponent {
            let present = Set(circles.map(\.id))
            for (id, entry) in index.entries where !present.contains(id) {
                let owner = entry.zoneOwnerName
                guard (try? CircleSharingManager.validateCircleID(id)) != nil,
                      !owner.isEmpty, owner != current, owner == owner.trimmingCharacters(in: .whitespacesAndNewlines),
                      entry.isSharedDatabase == (owner != CKCurrentUserDefaultName) else { continue }
                let path = SyncStateStore.circleEngineFolder(accountFolder: folder, circleID: id)
                guard FileManager.default.fileExists(atPath: path.path),
                      (try? SyncStateStore(folder: path))?.isRebuildingEmptyLibrary == true else { continue }
                let zoneID = CKRecordZone.ID(zoneName: SyncStateStore.circleZoneName(for: id), ownerName: owner)
                let registration = CloudSyncEngine.ZoneRegistration(
                    kind: .circle(id: id), zoneID: zoneID, stateFolder: path, phonePushOnly: phonePushOnly
                )
                if entry.isSharedDatabase { shared.append(registration) } else { priv.append(registration) }
            }
        }
        return (priv, shared)
    }

    /// Records a gentle user-visible refusal for an unsupported or unrecognized
    /// invitation without touching CloudKit, `lastInvitation`, or any couple
    /// share settings, phase, or active `exitProblem` (and its paired `lastError`).
    private func refuseInvitation(
        message: String,
        logEvent: StaticString,
        diagnosticCode: String,
        endsJoining: Bool = true
    ) {
        if exitProblem == nil {
            lastError = message
            lastErrorCode = diagnosticCode
            lastErrorFromAccountCheck = false
            #if DEBUG
            labLastFailure = nil
            #endif
        }
        if endsJoining { joining = .failed(message) }
        MomentsLog.notice(.sharing, logEvent)
    }

    /// The person closed the notice that joining failed.
    func dismissJoinFailure() {
        if case .failed? = joining { joining = nil }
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
        // The account may change meanwhile: iCloud is then another's.
        let era: Int = accountEra
        let outcome: ShareExit.Outcome = await ShareExit.run(sendingFirst: sendingFirst, ShareExit.Steps(
            sendQueued: { () async -> Int in
                // Imports stay frozen. Only the engine may use this fresh answer,
                // and only until the requested flush ends or the share changes.
                defer { self.invalidateInboxVerification() }
                await self.verifyInboxShare(forLeaveFlush: true)
                // She asked to send now: also past a full iCloud's wait.
                await self.sharedEngine?.tryNow()
                // Also what a writing box left open elsewhere keeps back. Words
                // typed from here on are held again, and count as unsent.
                UnfinishedWords.shared.leaveAll()
                await self.syncAndWait()
                let status = await self.sharedEngine?.status(for: .shared) ?? self.sync
                return status.pendingCount + status.beingWrittenCount
            },
            reach: { () async -> ShareExit.Reach in
                // One small read says whether iCloud can be reached. A share
                // gone already leaves the changes as what to tell.
                do {
                    guard era == self.accountEra else { throw SharingError.notReady }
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
            stopSyncing: { () async -> Void in
                await self.sharedEngine?.stop()
                await self.fetchOwnRecordings()
            },
            askServer: { () async -> ShareExit.Answer in
                do {
                    guard era == self.accountEra else { throw SharingError.notReady }
                    _ = try await self.server().sharedCloudDatabase.deleteRecord(withID: shareID)
                    return .done
                } catch {
                    refusal = error
                    return Self.exitAnswer(for: error)
                }
            },
            resumeSyncing: { () async -> Void in await self.resumeSyncing() },
            forget: { () async -> Void in
                guard era == self.accountEra else { return }
                await self.forgetSyncing(removingReceived: true)
            }
        ))
        noteExit(outcome, refusal: refusal, offline: String(localized: "You need to be online to leave the share"))
    }

    /// Own recordings on the other person's photos are saved as sound files
    /// when those go: what is not on this device comes from iCloud first, while
    /// this person is still in the share.
    private func fetchOwnRecordings() async {
        guard let modelContainer else { return }
        let audio = VoiceAudioStore.shared
        let context = ModelContext(modelContainer)
        let received: String = SyncModelCoding.sharedSourceRaw
        let photos = try? context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.sourceRaw == received }))
        let going = Set((photos ?? []).filter { !SyncModelCoding.isOwnPhoto($0) }.map(\.id))
        let voices: [(id: String, sha: String)] = ((try? context.fetch(FetchDescriptor<VoiceMemory>())) ?? [])
            .filter { AuthorNames.isLocal($0.authorAccountID) && going.contains($0.mediaID) }
            .map { (id: $0.id, sha: $0.audioSHA256) }
        for voice in voices where VoiceAudioStore.existingAudioFileURL(for: voice.id, in: audio.rootFolder) == nil {
            _ = await audio.fetchAudioOnDemand(voiceID: voice.id, expectedSHA256: voice.sha, isOwn: true)
        }
    }

    /// How many changes this Mac has not sent yet, with the edits of the
    /// last moments queued first: what leaving without sending leaves out.
    /// A newer reconcile that overtakes this one queues them instead, so the
    /// count waits for it too.
    func unsentChanges() async -> Int {
        guard let shareEngine = activeShareEngine else { return sync.pendingCount }
        let changes = unsyncedChanges
        unsyncedChanges = SyncLocalChanges()
        reconcilesInFlight += 1
        if phonePushOnly {
            let saved = pendingPhoneSaved, deleted = pendingPhoneDeleted
            pendingPhoneSaved.removeAll(); pendingPhoneDeleted.removeAll()
            let partnerShared = await partnerSharedZoneSnapshot(isPartner: settings.role == .participant, shared: sharedEngine)
            if shareEngine === privateEngine { await drainPhoneSharingQueues(on: shareEngine) }
            await shareEngine.phoneSyncPrepare(
                saved: saved,
                deleted: deleted,
                localChanges: changes,
                partnerOthersTrips: partnerShared.trips,
                sharedZoneReady: partnerShared.ready
            )
        } else {
            if settings.role == .owner { _ = reloadOwnerSharingScopeFromStore() }
            await shareEngine.reconcile(sharingScope: settings.role == .owner ? settings.scope : nil,
                                        ownerScopeIsCurrent: ownerScopeCheck(),
                                        ownerSelection: ownerSelectionObserver(), localChanges: changes)
        }
        reconcilesInFlight -= 1
        await reconcilesFinished()
        let status = await shareEngine.status(for: .shared)
        return status.pendingCount + status.beingWrittenCount
    }

    /// Explicit local saves and hand deletions from the iPhone's action layer
    /// (`PhoneActions`), handed to `PhoneSyncWriter.saved(_:deleted:)`.
    private func drainPhoneSharingQueues(on engine: CloudSyncEngine) async {
        let shareTrips = pendingPhoneShareTrips
        pendingPhoneShareTrips.removeAll()
        if !shareTrips.isEmpty {
            let transportForFetch = ownPreviewTransport
            await engine.phoneShareTrips(
                shareTrips,
                fetchMissingPreview: transportForFetch.map { t in { mediaID in await t.fetchPreview(mediaID: mediaID) } }
            )
        }
    }

    func notePhoneSave(saved: Set<SyncRecordKey>, deleted: Set<SyncRecordKey>) {
        guard phonePushOnly, !lockedForAccountSwitch, !saved.isEmpty || !deleted.isEmpty else { return }
        pendingPhoneSaved.subtract(deleted)
        pendingPhoneDeleted.formUnion(deleted)
        pendingPhoneDeleted.subtract(saved)
        pendingPhoneSaved.formUnion(saved)
        for key in saved {
            if key.type == .mediaItem { pendingPhoneOwnPreviewMediaIDs.insert(key.id) }
            else if key.type == .previewAsset, let id = SwiftDataSyncStore.mediaID(previewID: key.id) { pendingPhoneOwnPreviewMediaIDs.insert(id) }
        }
        scheduleSync(after: 2)
    }

    /// The share ended elsewhere: the owner stopped sharing, or (on the
    /// owner's Mac) it was stopped on his other Mac. Sync state is
    /// forgotten; on the partner's Mac the shared trips leave too, as the
    /// owner's confirmation said.
    func shareEnded() async {
        guard settingsStore != nil else { return }
        if settings.role == .participant {
            let era: Int = accountEra, host: String? = settings.zoneOwnerName, since: Date? = settings.sharingSince
            await fetchOwnRecordings()
            // Left, joined again or another account meanwhile.
            guard era == accountEra, settings.role == .participant, settings.zoneOwnerName == host, settings.sharingSince == since else { return }
        }
        await forgetSyncing(removingReceived: settings.role == .participant)
    }

    /// Tears down and clears any stale participant sync state and previously
    /// received partner records when accepting a new share (for example, after
    /// the owner ended and recreated a share while this device was offline).
    /// Re-opening the same active share invitation is a no-op. Throws when the
    /// old records could not go: joining then waits, so the two never mix.
    func resetStaleParticipantStateIfNeeded(
        store: SyncStateStore,
        newZoneOwnerName: String,
        newSharingSince: Date?
    ) async throws {
        let sameActiveShare: Bool = {
            guard settings.role == .participant,
                  settings.zoneOwnerName == newZoneOwnerName,
                  let existingSince = settings.sharingSince,
                  let incomingSince = newSharingSince else {
                return false
            }
            return abs(existingSince.timeIntervalSince(incomingSince)) < 1
        }()
        guard !sameActiveShare else { return }
        let era: Int = accountEra
        if settings.role == .participant { await fetchOwnRecordings() }
        guard era == accountEra else { throw SharingError.notReady }

        if let oldShared = sharedEngine {
            sharedEngine = nil
            engineContextIDs.remove(oldShared.contextID)
            zoneMembership.withLock { $0.removeValue(forKey: .shared) }
            await oldShared.stop()
            await settleReconcile()
            if effectiveDailyCirclesEnabled {
                try? await oldShared.forgetSpaceAndClearSiblingEngineStates(.shared)
            } else {
                await oldShared.forget()
            }
        }
        if settings.role == .owner, let oldPrivate = privateEngine {
            if effectiveDailyCirclesEnabled {
                try? await oldPrivate.forgetSpaceAndClearSiblingEngineStates(.shared)
            } else {
                try? await oldPrivate.forget(space: .shared)
            }
        }
        guard era == accountEra else { throw SharingError.notReady }
        try? SyncStateStore(folder: SyncStateStore.engineFolder(accountFolder: store.folder, role: .participant)).reset()
        sync = CloudSyncEngine.Status()
        syncedSharedTripIDs = []
        partnerJoinedAt = nil
        var problem: (any Error)?
        noteShareEnded()
        let clearedPartnerState = clearPartnerStateOnShareExit(removingReceived: true) {
            problem = $0
            MomentsLog.error(.sharing, "accept-clear-received-failed", error: $0)
        }
        queueClearedPartnerStateSync(clearedPartnerState)
        invalidateTranslationsForReset()
        if effectiveSyncScaleEnabled {
            partnerTripsEpoch.withLock { $0 &+= 1 }
        }
        if let problem {
            settings = SyncStateStore.Settings(receivedStays: true)
            phase = .notShared
            try? store.saveSettings(settings)
            await stopEnginesPreservingDiskState()
            throw problem
        }
        settings.receivedStays = nil
    }

    /// The last share ended, but what it brought is still here, for one
    /// because the person's words on it could not be saved in a file. Tried
    /// again when the app comes to the front, at an account check, and before
    /// this device shares anew. Syncing starts again once they are gone.
    private func removeReceivedLeftBehind() async throws {
        guard settings.role == nil, settings.receivedStays == true else { return }
        await fetchOwnRecordings()
        await settleReconcile()
        guard settings.role == nil, settings.receivedStays == true else { return }
        try removeReceivedRecords()
        settings.receivedStays = nil
        if effectiveSyncScaleEnabled { partnerTripsEpoch.withLock { $0 &+= 1 } }
        guard let store = settingsStore else { return }
        try store.saveSettings(settings)
        try await rebuildEngines(folder: store.folder)
    }

    /// What a host's share left in Daily: it ended before the app took that
    /// away, or a restored library brought it back.
    private func removeDailyLeftBehind() {
        guard let modelContainer, let store = settingsStore, settings.role == nil else { return }
        do {
            // What this device knows of a zone goes with its share. Still here,
            // the share was never let go of (the settings were lost): iCloud
            // may only be late to list it, and would not bring the posts again.
            let guest: URL = SyncStateStore.engineFolder(accountFolder: store.folder, role: .participant)
            if FileManager.default.fileExists(atPath: guest.path), try !SyncStateStore(folder: guest).allBaseKeys().isEmpty { return }
            LibraryDecisions.shared.writeNow()
            try DailyOfAnEndedShare.removeLeftBehind(by: hostsOfEndedShares(), in: modelContainer)
        } catch {
            MomentsLog.error(.sharing, "daily-left-behind-stays", error: error)
        }
    }

    /// Photos that came from the other person's share, the trips that held
    /// only them, and any orphaned partner/shared notes, comments, group
    /// memberships, and face rows belonging solely to the removed records.
    /// Own-zone synced photos (`isOwnPhoto == true`) are preserved. This
    /// person's own words that go are saved in a file first; if that fails,
    /// nothing is removed (``WordsKeptOnLeaving``).
    private func removeReceivedRecords() throws {
        #if DEBUG
        if let override = testRemoveReceivedOverride {
            try override()
            return
        }
        #endif
        guard let modelContainer else { return }
        // Words typed or deleted a moment ago may not be in the store yet.
        let mainContext: ModelContext = modelContainer.mainContext
        if mainContext.hasChanges { try mainContext.save() }
        LibraryDecisions.shared.writeNow()
        try Self.removeReceivedRecords(in: modelContainer, dailyOf: hostsOfEndedShares())
    }

    static func removeReceivedRecords(
        in modelContainer: ModelContainer,
        dailyOf hosts: Set<String> = [],
        previews: SharedPreviewFiles? = SharedPreviewFiles.standard,
        voiceAudioRoot: URL? = VoiceAudioStore.shared.rootFolder,
        removeThumbnails: Bool = true,
        keptWordsFolder: URL? = nil
    ) throws {
        let context = ModelContext(modelContainer)
        let shared = SyncModelCoding.sharedSourceRaw
        let allItems = try context.fetch(FetchDescriptor<MediaItem>())
        var removedItems: [MediaItem] = []
        var survivingItems: [MediaItem] = []
        for item in allItems {
            if item.sourceRaw == shared && !SyncModelCoding.isOwnPhoto(item) {
                removedItems.append(item)
            } else {
                survivingItems.append(item)
            }
        }

        let removedMediaIDs = Set(removedItems.map(\.id))
        let survivingMediaIDs = Set(survivingItems.map(\.id))
        let removedTripCandidateIDs = Set(removedItems.compactMap { $0.trip?.id ?? $0.tripID })
        let survivingItemTripIDs = Set(survivingItems.compactMap { $0.trip?.id ?? $0.tripID })
        let survivingDayKeys = Set(survivingItems.compactMap { $0.localDayKey ?? TripEdits.dayKey($0) })
        var survivingPlaceKeys = Set<String>()
        for item in survivingItems {
            let names: [String?] = [
                item.effectivePlaceName,
                item.placeOverrideName,
                item.place?.name,
                item.place?.parent?.name,
                item.place?.parent?.parent?.name
            ]
            for name in names {
                if let name {
                    let key = PlaceNote.key(for: name)
                    if !key.isEmpty { survivingPlaceKeys.insert(key) }
                }
            }
        }

        let allTrips = try context.fetch(FetchDescriptor<Trip>())
        var keptWords = WordsKeptOnLeaving(
            photos: removedItems, trips: allTrips, names: CrossDeviceSyncKeys.loadPrivateChapterNames(in: context)
        )

        var removedMemoryIDs = Set<String>()
        for item in removedItems {
            for memory in item.memories {
                removedMemoryIDs.insert(memory.id)
                keptWords.add(memory)
            }
        }
        // Own words whose photo, memory or chapter left earlier go into the file
        // as well, here and below, and stay in the library.
        var unseenMemoryIDs = Set<String>()
        let allMemories = try context.fetch(FetchDescriptor<Memory>())
        for memory in allMemories {
            if let mediaID = memory.mediaID, removedMediaIDs.contains(mediaID) {
                removedMemoryIDs.insert(memory.id)
                keptWords.add(memory)
                if memory.mediaItem == nil { context.delete(memory) }
            } else if memory.mediaItem == nil, memory.isOwn, let mediaID = memory.mediaID, !survivingMediaIDs.contains(mediaID) {
                // Its photo is not here, so no page shows it: written down too.
                // It stays, as its photo may still come (one's own, from iCloud).
                keptWords.add(memory)
                unseenMemoryIDs.insert(memory.id)
            }
        }
        let survivingMemoryIDs = Set(allMemories.map(\.id)).subtracting(removedMemoryIDs)

        var removedTripIDs = Set<String>()
        for trip in allTrips where removedTripCandidateIDs.contains(trip.id) && !survivingItemTripIDs.contains(trip.id) {
            removedTripIDs.insert(trip.id)
            context.delete(trip)
        }
        let survivingTripIDs = Set(allTrips.map(\.id)).subtracting(removedTripIDs)

        for item in removedItems {
            context.delete(item)
        }

        if !removedMediaIDs.isEmpty {
            for join in try context.fetch(FetchDescriptor<MediaTag>())
            where join.mediaID.map(removedMediaIDs.contains) == true {
                context.delete(join)
            }
            for favorite in try context.fetch(FetchDescriptor<Favorite>())
            where favorite.mediaID.map(removedMediaIDs.contains) == true {
                context.delete(favorite)
            }
            for override in try context.fetch(FetchDescriptor<PlaceOverride>())
            where override.mediaID.map(removedMediaIDs.contains) == true {
                context.delete(override)
            }
        }

        for comment in try context.fetch(FetchDescriptor<Comment>()) {
            let orphanForRemoved = removedMemoryIDs.contains(comment.memoryID)
            let orphanPartner = !AuthorNames.isLocal(comment.authorAccountID) && !survivingMemoryIDs.contains(comment.memoryID)
            if orphanForRemoved || orphanPartner {
                keptWords.add(comment)
                context.delete(comment)
            } else if unseenMemoryIDs.contains(comment.memoryID) || !survivingMemoryIDs.contains(comment.memoryID) {
                keptWords.add(comment)
            }
        }

        var removedPhotoNoteIDs = Set<String>()
        for note in try context.fetch(FetchDescriptor<PhotoNote>()) {
            let orphanForRemoved = removedMediaIDs.contains(note.mediaID)
            let orphanPartner = !AuthorNames.isLocal(note.authorAccountID) && !survivingMediaIDs.contains(note.mediaID)
            if orphanForRemoved || orphanPartner {
                removedPhotoNoteIDs.insert(note.id)
                keptWords.add(note)
                context.delete(note)
            } else if !survivingMediaIDs.contains(note.mediaID) {
                keptWords.add(note)
            }
        }

        // A chapter line may also be about a chapter made by hand.
        let chapterIDs = survivingTripIDs.union(try context.fetch(FetchDescriptor<UserGroup>()).map(\.id))
        for memory in try context.fetch(FetchDescriptor<CollectionMemory>()) {
            let isPartner = !AuthorNames.isLocal(memory.authorAccountID)
            // This person's own line stays once they rewrote it.
            let fromRemovedNote = memory.aiNoteID.map(removedPhotoNoteIDs.contains) == true
                || (isPartner && SourceNotes.ids(memory.sourceNoteID).contains(where: removedPhotoNoteIDs.contains))
            let shouldRemove: Bool
            if fromRemovedNote {
                shouldRemove = true
            } else {
                switch memory.scope {
                case .trip:
                    shouldRemove = removedTripIDs.contains(memory.scopeKey)
                        || (isPartner && !survivingTripIDs.contains(memory.scopeKey))
                case .day:
                    shouldRemove = isPartner && !survivingDayKeys.contains(memory.scopeKey)
                case .photo:
                    shouldRemove = removedMediaIDs.contains(memory.scopeKey)
                        || (isPartner && !survivingMediaIDs.contains(memory.scopeKey))
                }
            }
            if shouldRemove {
                keptWords.add(memory)
                context.delete(memory)
            } else if memory.scope == .trip, !chapterIDs.contains(memory.scopeKey) {
                // Not `.photo`: those are drafts that the Recent page still shows.
                keptWords.add(memory)
            }
        }

        for note in try context.fetch(FetchDescriptor<PlaceNote>()) {
            let isPartner = !AuthorNames.isLocal(note.authorAccountID)
            let fromRemovedNote = note.aiNoteID.map(removedPhotoNoteIDs.contains) == true
                || (isPartner && SourceNotes.ids(note.sourceNoteID).contains(where: removedPhotoNoteIDs.contains))
            let orphanPartner = isPartner && !survivingPlaceKeys.contains(note.placeKey)
            if fromRemovedNote || orphanPartner {
                keptWords.add(note)
                context.delete(note)
            }
        }

        for groupItem in try context.fetch(FetchDescriptor<UserGroupItem>()) {
            let orphanForRemoved = removedMediaIDs.contains(groupItem.mediaID)
            let orphanPartner = !AuthorNames.isLocal(groupItem.addedBy) && !survivingMediaIDs.contains(groupItem.mediaID)
            if orphanForRemoved || orphanPartner {
                context.delete(groupItem)
            }
        }

        // V13 couple rituals (4 tables: MemoryStamp, TimeCapsule, MilestoneDate, WishlistPlace):
        // remove partner-authored/proposed rows and orphans on removed photos/memories,
        // keep 100% of this person's own surviving rows, and clear dangling trip links.
        for stamp in try context.fetch(FetchDescriptor<MemoryStamp>()) {
            if removedMemoryIDs.contains(stamp.memoryID) || !AuthorNames.isLocal(stamp.accountID) {
                context.delete(stamp)
            }
        }

        let clearedAt = Date.now
        for capsule in try context.fetch(FetchDescriptor<TimeCapsule>()) {
            if !AuthorNames.isLocal(capsule.authorAccountID)
                || capsule.mediaID.map(removedMediaIDs.contains) == true {
                keptWords.add(capsule)
                context.delete(capsule)
            } else if let tripID = capsule.tripID, removedTripIDs.contains(tripID) {
                capsule.tripID = nil
                capsule.updatedAt = clearedAt
            }
        }

        for milestone in try context.fetch(FetchDescriptor<MilestoneDate>()) {
            if !AuthorNames.isLocal(milestone.createdByAccountID) {
                context.delete(milestone)
            } else if let tripID = milestone.linkedTripID, removedTripIDs.contains(tripID) {
                milestone.linkedTripID = nil
                milestone.updatedAt = clearedAt
                milestone.updatedBy = MomentsAccount.localID
            }
        }

        for place in try context.fetch(FetchDescriptor<WishlistPlace>()) {
            if !AuthorNames.isLocal(place.proposedByAccountID) {
                context.delete(place)
            } else if let tripID = place.visitedTripID, removedTripIDs.contains(tripID) {
                place.visitedTripID = nil
                place.updatedAt = clearedAt
                place.updatedBy = MomentsAccount.localID
            }
        }

        let removedPosts: Set<String> = try DailyOfAnEndedShare.remove(of: hosts, in: context, keeping: &keptWords)

        // V14 voice memories (18th table): remove partner-authored rows and, once
        // their sound is saved beside the text file, orphans on removed photos, delete their cached .m4a files, and keep
        // 100% of this person's own surviving voice rows and Own/ audio files.
        var removedVoiceIDs: [String] = []
        for voice in try context.fetch(FetchDescriptor<VoiceMemory>()) {
            let sound: URL? = voiceAudioRoot.flatMap { VoiceAudioStore.existingAudioFileURL(for: voice.id, in: $0)?.url }
            if !AuthorNames.isLocal(voice.authorAccountID) {
                removedVoiceIDs.append(voice.id)
                context.delete(voice)
            } else if !survivingMediaIDs.contains(voice.mediaID) {
                keptWords.add(voice, sound: sound)
                // One whose sound is not here can't be saved, so it stays.
                guard removedMediaIDs.contains(voice.mediaID), sound != nil else { continue }
                removedVoiceIDs.append(voice.id)
                context.delete(voice)
            }
        }

        if !removedMediaIDs.isEmpty {
            for face in try context.fetch(FetchDescriptor<FaceObservation>())
            where removedMediaIDs.contains(face.mediaID) {
                context.delete(face)
            }
            for scan in try context.fetch(FetchDescriptor<FaceScanRecord>())
            where removedMediaIDs.contains(scan.id) {
                context.delete(scan)
            }
        }

        if !removedMediaIDs.isEmpty {
            try? PartnerAssetBindingStore.removeBindings(forMediaIDs: removedMediaIDs, in: context)
        }
        let (updatedBindings, partnerBindingsChanged) = PersonBindingStore.removePartnerBindings(in: context)
        let clearedPrivateChapterNames = try? CrossDeviceSyncKeys.clearAllPrivateChapterNames(in: context, updatedAt: clearedAt)

        // Nothing has gone yet, and without this file nothing goes.
        let keptFile: URL? = try keptWords.save(in: keptWordsFolder ?? WordsKeptOnLeaving.folder(for: modelContainer))
        do {
            try context.save()
        } catch {
            // The words are all still in the library; the next try writes them anew.
            if let keptFile { try? FileManager.default.removeItem(at: keptFile) }
            throw error
        }

        if partnerBindingsChanged {
            PersonBindingStore.notifyBindingsChangedInStore(updatedBindings, container: modelContainer)
        }
        if let clearedPrivateChapterNames {
            LibraryDecisions.shared.applyPersistedValue(
                clearedPrivateChapterNames,
                forKey: CrossDeviceSyncKeys.privateChapterNamesKey,
                container: modelContainer,
                postNotification: true
            )
        }

        if !removedMediaIDs.isEmpty {
            PartnerAssetBindingStore.shared.evictInMemory(mediaIDs: removedMediaIDs)
        }

        for mediaID in removedMediaIDs {
            previews?.remove(mediaID: mediaID)
        }
        CircleSharingManager.removePreviews(ofPurged: removedPosts, in: modelContainer, from: previews)
        if let voiceAudioRoot, !removedVoiceIDs.isEmpty {
            // Only deleted rows (partner rows + orphans on removed partner photos) are
            // in `removedVoiceIDs`; surviving own voice rows and their Own/ files stay intact.
            VoiceAudioStore.removeAudioFiles(voiceIDs: removedVoiceIDs, bucket: nil, in: voiceAudioRoot)
        }
        if removeThumbnails, !removedMediaIDs.isEmpty {
            ThumbnailCache.shared.removeFiles(for: removedMediaIDs)
        }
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

    /// The engine currently hosting `moments-shared`, if any.
    private var activeShareEngine: CloudSyncEngine? {
        switch settings.role {
        case .owner?: return privateEngine
        case .participant?: return sharedEngine
        case nil: return nil
        }
    }

    /// All live engines (shared first so the partner's shared zone reconciles
    /// ahead of the own zone).
    private var activeEngines: [CloudSyncEngine] {
        [sharedEngine, privateEngine].compactMap { $0 }
    }

    /// iCloud confirmed this record where the people it is for read it.
    func hasDelivered(_ key: SyncRecordKey) async -> Bool {
        for active in activeEngines where await active.hasDelivered(key) { return true }
        return false
    }

    /// Comments saved on the iPhone that no sync pass has taken yet.
    var savedCommentIDs: Set<String> {
        Set(pendingPhoneSaved.filter { $0.type == .comment }.map(\.id))
    }

    private var ownZoneID: CKRecordZone.ID {
        CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
    }

    private var ownPreviewsZoneID: CKRecordZone.ID {
        CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)
    }

    /// Pure description of which zones each database's single `CKSyncEngine`
    /// hosts for a given sharing role (tested directly in `OwnZoneEngineTests`).
    struct EngineTopologyPlan: Equatable, Sendable {
        var privateSpaces: [SyncSpace]
        var sharedSpaces: [SyncSpace]
        var privateExcludedZoneNames: Set<String>
    }

    nonisolated static func engineTopologyPlan(
        role: SyncStateStore.Role?,
        hasOwnZoneKey: Bool
    ) -> EngineTopologyPlan {
        var privateSpaces: [SyncSpace] = []
        var sharedSpaces: [SyncSpace] = []
        switch role {
        case .owner?:
            privateSpaces.append(.shared)
            if hasOwnZoneKey { privateSpaces.append(.own) }
        case .participant?:
            sharedSpaces.append(.shared)
            if hasOwnZoneKey { privateSpaces.append(.own) }
        case nil:
            if hasOwnZoneKey { privateSpaces.append(.own) }
        }
        let excluded: Set<String> = privateSpaces.isEmpty ? [] : [SyncStateStore.ownPreviewsZoneName]
        return EngineTopologyPlan(
            privateSpaces: privateSpaces,
            sharedSpaces: sharedSpaces,
            privateExcludedZoneNames: excluded
        )
    }

    private func stopEnginesPreservingDiskState() async {
        for engine in takeEngines() { await engine.stop() }
        await settleReconcile()
    }

    /// The engines, shared first, which the controller holds no longer.
    private func takeEngines() -> [CloudSyncEngine] {
        let engines: [CloudSyncEngine] = activeEngines
        privateEngine = nil
        sharedEngine = nil
        engineContextIDs.removeAll()
        zoneMembership.withLock { $0.removeAll() }
        ownZoneDrops.withLock { $0.removeAll() }
        return engines
    }

    /// Rebuilds the per-database `CloudSyncEngine` instances cleanly, always
    /// stopping any prior engine first so each `CKDatabase` never hosts more
    /// than one `CKSyncEngine`.
    private func rebuildEngines(folder: URL) async throws {
        guard !lockedForAccountSwitch else { return }
        // With no role left, the other person's chapters still here would
        // count as this person's and enter the own zone: nothing syncs until
        // they are gone (`removeReceivedLeftBehind`).
        guard settings.receivedStays != true else { return await stopEnginesPreservingDiskState() }
        #if DEBUG
        if let testOnRebuildEngines {
            try await testOnRebuildEngines(folder)
            return
        }
        #endif
        guard let cloud, let modelContainer, let accounts else { return }
        let era: Int = accountEra
        if ownZoneKey == nil {
            do {
                let resolution = try await OwnZoneKeychain.resolveKey(
                    accountID: accounts.currentAccountID,
                    remoteZoneHasKeyedRecords: { [cloud, ownZoneID] in
                        await Self.hasExistingOwnZoneKeyedRecords(in: cloud.privateCloudDatabase, zoneID: ownZoneID)
                    }
                )
                guard era == accountEra else { return }
                switch resolution {
                case .key(let key):
                    ownZoneKey = key
                case .awaitingKeychainSync:
                    MomentsLog.notice(.sharing, "own-zone-keychain-awaiting-sync")
                    ownZoneKey = nil
                }
            } catch {
                MomentsLog.error(.sharing, "own-zone-keychain-failed", error: error)
                guard era == accountEra else { return }
                ownZoneKey = nil
            }
        }
        let previews = SharedPreviewFiles.standard ?? SharedPreviewFiles(folder: folder.appending(path: "previews"))
        let avatars = PersonAvatarFiles.standard ?? PersonAvatarFiles(folder: folder.appending(path: "avatars"))
        let ownExtraAssetFile: (@Sendable (SyncRecord, SyncAssetRef) -> URL?) = extraAssetFile ?? { record, asset in
            avatars.assetFileURL(for: record, asset: asset)
        }
        let ownStoreExtraAsset: (@Sendable (URL, SyncRecordType, String) -> SyncAssetRef?) = storeExtraAsset ?? { url, type, recordID in
            avatars.storeAsset(at: url, type: type, recordID: recordID)
        }
        if let key = ownZoneKey {
            let transport = OwnPreviewTransport(
                database: cloud.privateCloudDatabase,
                zoneID: ownPreviewsZoneID,
                nameKey: key,
                previews: previews,
                scaleEnabled: makeSyncScaleEnabledProvider()
            )
            await transport.setQuotaExceededHandler { [weak self] error in
                Task { @MainActor [weak self] in
                    guard let priv = self?.privateEngine else { return }
                    await priv.noteExternalStorageFull(error, space: .own)
                }
            }
            guard era == accountEra else { return }
            ownPreviewTransport = transport
            #if os(macOS)
            ThumbnailCache.shared.retryMissingSyncedPreviews()
            #endif
        } else {
            ownPreviewTransport = nil
            ownSync = CloudSyncEngine.Status()
        }

        await stopEnginesPreservingDiskState()
        guard era == accountEra else { return }
        guard !lockedForAccountSwitch else {
            ownZoneKey = nil
            ownPreviewTransport = nil
            return
        }

        let plan = Self.engineTopologyPlan(role: settings.role, hasOwnZoneKey: ownZoneKey != nil)
        let deviceID = Self.loadDeviceID(root: folder.deletingLastPathComponent())
        let isPartnerRole = settings.role == .participant
        partnerSharedZoneReadyLock.withLock { $0 = !(phonePushOnly && isPartnerRole) }
        let membership = self.zoneMembership
        let sharedReadyLock = self.partnerSharedZoneReadyLock
        let partnerSharedTripsProvider: (@Sendable () -> Set<String>)?
        let partnerSharedReadyProvider: (@Sendable () -> Bool)?
        if phonePushOnly && isPartnerRole {
            partnerSharedTripsProvider = { @Sendable in
                membership.withLock { map in
                    let keys: Set<SyncRecordKey> = map[.shared] ?? []
                    return Set(keys.lazy.filter { $0.type == .trip }.map(\.id))
                }
            }
            partnerSharedReadyProvider = { @Sendable in sharedReadyLock.withLock { $0 } }
        } else {
            partnerSharedTripsProvider = nil
            partnerSharedReadyProvider = nil
        }

        var privateZones: [CloudSyncEngine.ZoneRegistration] = []
        let isOwnerRole = settings.role == .owner
        let ownerSharedLock = self.ownerSharedTripIDsLock
        let ownerSharedProvider: @Sendable () -> Set<String> = { ownerSharedLock.withLock { $0 } }
        for space in plan.privateSpaces {
            switch space {
            case .shared:
                privateZones.append(
                    CloudSyncEngine.ZoneRegistration(
                        space: .shared,
                        zoneID: CKRecordZone.ID(zoneName: Self.zoneName, ownerName: CKCurrentUserDefaultName),
                        stateFolder: SyncStateStore.engineFolder(accountFolder: folder, role: .owner),
                        phonePushOnly: phonePushOnly,
                        isOwner: isOwnerRole,
                        inboxGate: inboxGate,
                        shareHistory: shareHistoryGate,
                        ownerSharedTripIDsProvider: ownerSharedProvider
                    )
                )
            case .own:
                if let key = ownZoneKey {
                    privateZones.append(
                        CloudSyncEngine.ZoneRegistration(
                            space: .own,
                            zoneID: ownZoneID,
                            stateFolder: SyncStateStore.engineFolder(accountFolder: folder, space: .own),
                            phonePushOnly: phonePushOnly,
                            isPartner: isPartnerRole,
                            isOwner: isOwnerRole,
                            shareHistory: shareHistoryGate,
                            othersTripsProvider: partnerSharedTripsProvider,
                            sharedZoneReadyProvider: partnerSharedReadyProvider,
                            ownerSharedTripIDsProvider: ownerSharedProvider,
                            recordNameKey: key
                        )
                    )
                }
            case .ownPreviews, .circle:
                break
            }
        }

        shareHistoryGate.enginesStart(hasOwnZone: privateZones.contains { $0.space == .own })

        var sharedZones: [CloudSyncEngine.ZoneRegistration] = []
        if plan.sharedSpaces.contains(.shared) {
            let zoneOwner = settings.zoneOwnerName ?? CKCurrentUserDefaultName
            sharedZones.append(
                CloudSyncEngine.ZoneRegistration(
                    space: .shared,
                    zoneID: CKRecordZone.ID(zoneName: Self.zoneName, ownerName: zoneOwner),
                    stateFolder: SyncStateStore.engineFolder(accountFolder: folder, role: .participant),
                    phonePushOnly: phonePushOnly,
                    isPartner: true,
                    inboxGate: inboxGate,
                    shareHistory: shareHistoryGate
                )
            )
        }

        if effectiveDailyCirclesEnabled {
            let circles = persistedCircleRegistrations(folder: folder)
            privateZones.append(contentsOf: circles.privateZones)
            sharedZones.append(contentsOf: circles.sharedZones)
        }

        let dailyCirclesProvider = makeDailyCirclesEnabledProvider()
        let coupleRitualsProvider = makeCoupleRitualsEnabledProvider()
        let voiceMemoriesProvider = makeVoiceMemoriesEnabledProvider()
        let scaleProvider = makeSyncScaleEnabledProvider()
        let voiceAudioRoot = VoiceAudioStore.shared.rootFolder
        let epochProvider = makePartnerTripsEpochProvider()
        let tripsChangedHandler = makePartnerTripsChangedHandler()
        let newPrivate: CloudSyncEngine? = privateZones.isEmpty ? nil : try CloudSyncEngine(
            container: modelContainer,
            database: cloud.privateCloudDatabase,
            scope: .privateDatabase,
            zones: privateZones,
            excludedZoneIDs: [ownPreviewsZoneID],
            accounts: accounts,
            previews: previews,
            avatars: avatars,
            voiceAudioRoot: voiceAudioRoot,
            deviceID: deviceID,
            extraAssetFile: ownExtraAssetFile,
            storeExtraAsset: ownStoreExtraAsset,
            dailyCirclesEnabled: dailyCirclesProvider,
            coupleRitualsEnabled: coupleRitualsProvider,
            voiceMemoriesEnabled: voiceMemoriesProvider,
            scaleEnabled: scaleProvider,
            partnerTripsEpochProvider: epochProvider
        )
        let newShared: CloudSyncEngine? = sharedZones.isEmpty ? nil : try CloudSyncEngine(
            container: modelContainer,
            database: cloud.sharedCloudDatabase,
            scope: .sharedDatabase,
            zones: sharedZones,
            excludedZoneIDs: [],
            accounts: accounts,
            previews: previews,
            voiceAudioRoot: voiceAudioRoot,
            deviceID: deviceID,
            extraAssetFile: extraAssetFile,
            storeExtraAsset: storeExtraAsset,
            dailyCirclesEnabled: dailyCirclesProvider,
            coupleRitualsEnabled: coupleRitualsProvider,
            voiceMemoriesEnabled: voiceMemoriesProvider,
            scaleEnabled: scaleProvider,
            partnerTripsEpochProvider: epochProvider,
            onPartnerTripsChanged: tripsChangedHandler
        )

        self.privateEngine = newPrivate
        self.sharedEngine = newShared
        let runsBothZones = isPartnerRole && ownZoneKey != nil && newPrivate != nil && newShared != nil
        placeBoard = runsBothZones && OwnZonePlaceFlag.isEnabled() ? PlaceBoard() : nil
        invalidateInboxVerification()
        requestInboxVerification()
        self.engineContextIDs = Set([newPrivate?.contextID, newShared?.contextID].compactMap { $0 })
        if settings.role == .participant { filmMembershipReady = false }
        await syncOnDemandMediaStoreConfiguration(cloud: cloud)
        guard era == accountEra else { return }

        let enginesToStart = [newShared, newPrivate].compactMap { $0 }
        nothingToSyncSince = enginesToStart.isEmpty ? Date() : nil
        guard !enginesToStart.isEmpty else { return }

        // Chain the first scheduled pass behind `start()` on every engine so
        // `syncNow` never races ahead of creating the inner `CKSyncEngine`.
        let previous = runningSync
        let board = placeBoard
        runningSync = Task {
            await previous?.value
            await self.registerZones(of: enginesToStart, on: board)
            for eng in enginesToStart {
                await self.wireAndStartEngine(eng, isSharedDB: eng === self.sharedEngine, startLive: true, on: board)
            }
        }
        observeSaves()
        observeActivation()
        observeNetwork()
        scheduleSync(after: 0)
    }

    /// Lets every engine know what the others hold before any of them starts:
    /// on the invited person's devices the shared zone may fetch before the
    /// own zone's engine starts, and it asks what the own zone holds and
    /// dropped. ``wireAndStartEngine(_:isSharedDB:startLive:on:)`` then sets the
    /// full membership handler.
    func registerZones(of engines: [CloudSyncEngine], on board: PlaceBoard?) async {
        let membership = self.zoneMembership
        for eng in engines {
            await eng.setExternalZoneHold { space, key in
                membership.withLock { map in
                    map.contains { otherSpace, keys in otherSpace != space && keys.contains(key) }
                }
            }
            await eng.setOwnZoneDrops(ownZoneDrops)
            if let board { await eng.setPlaceBoard(board) }
            await eng.setZoneMembershipHandler { space, keys in membership.withLock { $0[space] = keys } }
        }
    }

    private func wireAndStartEngine(_ eng: CloudSyncEngine, isSharedDB: Bool, startLive: Bool, on board: PlaceBoard?) async {
        guard self.privateEngine === eng || self.sharedEngine === eng else { return }
        // What an engine says late is not for an account loaded since.
        let era: Int = accountEra
        let membership = self.zoneMembership
        let sharedReadyLock = self.partnerSharedZoneReadyLock
        let membershipUpdate: @Sendable (SyncSpace, Set<SyncRecordKey>) -> Void = { [weak self, weak eng] space, keys in
            membership.withLock { $0[space] = keys }
            if space == .shared {
                if !keys.isEmpty { sharedReadyLock.withLock { $0 = true } }
                let tripIDs = Set(keys.lazy.filter { $0.type == .trip }.map(\.id))
                Task { @MainActor [weak self, weak eng] in
                    guard let self, let eng, self.sharedEngine === eng || self.privateEngine === eng else { return }
                    if self.syncedSharedTripIDs != tripIDs { self.syncedSharedTripIDs = tripIDs }
                    #if os(macOS)
                    // Initial callbacks can contain a partial or empty base. An
                    // absent trip is not a revocation until the first fetch ends.
                    if !self.filmMembershipReady, self.sharedEngine === eng,
                       await eng.isZoneComplete(space: .shared), self.sharedEngine === eng {
                        self.filmMembershipReady = true
                        self.filmMembershipChanged()
                    }
                    #endif
                }
            }
        }
        let ended: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in if self?.accountEra == era { await self?.shareEnded() } }
        }
        let circleZoneEnded: @Sendable (String, CKRecordZone.ID) -> Void = { [weak self] circleID, zoneID in
            Task { @MainActor in
                guard self?.accountEra == era else { return }
                _ = await self?.handleRemoteCircleZoneEnded(circleID: circleID, zoneID: zoneID, isSharedDatabase: isSharedDB)
            }
        }
        let arrivals: @Sendable ([SyncArrival]) -> Void = { [weak self] arrivals in
            Task { @MainActor in
                guard let container = self?.modelContainer else { return }
                PartnerNotifier.post(PartnerNotifier.sealingVoices(arrivals, in: container))
                WidgetSnapshotCoordinator.shared.requestRefresh()
            }
        }
        let settled: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in if self?.accountEra == era { self?.scheduleSync(after: 2) } }
        }
        let completed: @Sendable (Bool) -> Void = { [weak self] broughtShare in
            Task { @MainActor in if self?.accountEra == era { await self?.fetchCompleted(broughtShare: broughtShare) } }
        }
        let confirmShare: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in if self?.accountEra == era { await self?.confirmShareAfterRestore() } }
        }
        let retry: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in if self?.accountEra == era { self?.scheduleSync(after: 0, readZone: true) } }
        }
        let ownZoneRecreated: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in
                guard let self, self.accountEra == era else { return }
                self.ownPreviewSyncTask?.cancel()
                self.ownPreviewSyncTask = nil
                if let transport = self.ownPreviewTransport {
                    await transport.resetKnownServerState()
                }
                self.scheduleSync(after: 0)
            }
        }
        let spaceStatusHandler: @Sendable (SyncSpace, CloudSyncEngine.Status) -> Void = { [weak self, weak eng] space, status in
            Task { @MainActor in
                guard let self, let eng, self.privateEngine === eng || self.sharedEngine === eng else { return }
                switch space {
                case .shared: self.sync = status
                case .own: self.ownSync = status
                case .ownPreviews, .circle: break
                }
                await self.noteZoneReads(of: eng)
            }
        }
        let accountChanged: @Sendable (Bool) -> Void = { [weak self, weak eng] forgotten in
            Task { @MainActor in
                guard let self, let eng else { return }
                self.engineAccountChanged(from: eng, forgotten: forgotten)
            }
        }
        await eng.setSpaceStatusHandler(spaceStatusHandler)
        await registerZones(of: [eng], on: board)
        await eng.setZoneMembershipHandler(membershipUpdate)
        await eng.setShareEndedHandler(ended)
        await eng.setCircleZoneEndedHandler(circleZoneEnded)
        await eng.setAccountChangeHandler(accountChanged)
        await eng.setArrivalsHandler(arrivals)
        await eng.setFetchSettledHandler(settled)
        await eng.setFetchCompletedHandler(completed)
        await eng.setConfirmShareHandler(confirmShare)
        await eng.setStorageRetryHandler(settled)
        await eng.setTroubleRetryHandler(retry)
        await eng.setOwnZoneRecreatedHandler(ownZoneRecreated)
        if !isSharedDB {
            if phonePushOnly, settings.role == .owner {
                let removals = phoneRemovalIDs
                let clock = ownerScopeClock
                await eng.setPhoneRemovalIDs({ removals.withLock { $0 } }, areCurrent: { clock.withLock { $0.unreadLists == 0 } })
            }
            await eng.setOwnerSharedTripsFetchedHandler { [weak self] trips in
                Task { @MainActor [weak self] in if self?.accountEra == era { _ = self?.adoptRemoteOwnerSharedTrips(trips) } }
            }
            let clock = ownerScopeClock
            await eng.setOwnerSharingScopeChangedHandler { [weak self] in
                clock.withLock { $0.version &+= 1; $0.undelivered += 1; $0.unreadLists += 1 }
                Task { @MainActor [weak self] in
                    if self?.accountEra == era { self?.reloadOwnerSharingScopeFromStore() }
                    clock.withLock { $0.undelivered -= 1; $0.unreadLists -= 1 }
                    // Also when nothing changed: a send in between may have
                    // left saves out until now.
                    guard let self, self.accountEra == era, self.settings.role == .owner else { return }
                    self.scheduleSync(after: 0)
                }
            }
        }
        await eng.setPartnerTripsEpochProvider(makePartnerTripsEpochProvider())
        if isSharedDB {
            await eng.setPartnerTripsChangedHandler(makePartnerTripsChangedHandler())
            await eng.setPartnerTripsUnsharedHandler { [weak self] unsharedTripIDs in
                Task { @MainActor [weak self] in if self?.accountEra == era { self?.clearPrivateChapterNamesOnUnshare(unsharedTripIDs) } }
            }
        }
        guard startLive, !self.lockedForAccountSwitch,
              self.privateEngine === eng || self.sharedEngine === eng else { return }
        await eng.start()
        let initialSharedTrips = await eng.sharedZoneTripIDs()
        if !initialSharedTrips.isEmpty {
            guard self.privateEngine === eng || self.sharedEngine === eng else { return }
            self.syncedSharedTripIDs = initialSharedTrips
        }
    }

    /// Wires `OnDemandCloudMediaStore.shared` with the active private/shared
    /// CloudKit databases and zones so on-demand clips, chapter films, and
    /// automatic CloudKit partner film pairing all share one live configuration.
    private func syncOnDemandMediaStoreConfiguration(cloud: CKContainer) async {
        let sharedDatabase: CKDatabase?
        let sharedZoneID: CKRecordZone.ID?
        switch settings.role {
        case .owner?:
            sharedDatabase = cloud.privateCloudDatabase
            sharedZoneID = CKRecordZone.ID(zoneName: Self.zoneName, ownerName: CKCurrentUserDefaultName)
        case .participant?:
            sharedDatabase = cloud.sharedCloudDatabase
            sharedZoneID = CKRecordZone.ID(zoneName: Self.zoneName, ownerName: settings.zoneOwnerName ?? CKCurrentUserDefaultName)
        case nil:
            sharedDatabase = nil
            sharedZoneID = nil
        }
        let scope = filmScope
        let era: Int = accountEra
        await OnDemandCloudMediaStore.shared.configure(
            ownBackend: ownZoneKey != nil ? CloudKitOnDemandMediaBackend(database: cloud.privateCloudDatabase) : nil,
            ownZoneID: ownZoneKey != nil ? ownPreviewsZoneID : nil,
            ownNameKey: ownZoneKey,
            sharedBackend: sharedDatabase.map { CloudKitOnDemandMediaBackend(database: $0) },
            sharedZoneID: sharedZoneID,
            filmScope: scope,
            filmScopeIsCurrent: { @MainActor [weak self] in
                guard let self else { return false }
                return Self.current === self && self.filmScope == scope
            }
        )
        guard era == accountEra else { return }
        await VoiceAudioStore.shared.configure(
            ownBackend: ownZoneKey != nil ? CloudKitVoiceAudioBackend(database: cloud.privateCloudDatabase) : nil,
            ownZoneID: ownZoneKey != nil ? ownZoneID : nil,
            ownNameKey: ownZoneKey,
            sharedBackend: sharedDatabase.map { CloudKitVoiceAudioBackend(database: $0) },
            sharedZoneID: sharedZoneID,
            isEnabled: makeVoiceMemoriesEnabledProvider()
        )
        NotificationCenter.default.post(name: .momentsSharedZoneBackendUpdated, object: nil)
    }

    /// Any save in the app that touches a synced kind of record schedules
    /// one reconcile-and-sync a moment later, so a burst of edits is sent
    /// together.
    private func observeSaves() {
        guard saveObserver == nil, let modelContainer else { return }
        writingObserver = NotificationCenter.default.addObserver(forName: UnfinishedWords.released, object: nil, queue: nil) { [weak self] _ in
            Task { @MainActor [weak self] in self?.scheduleSync(after: 2) }
        }
        let clock = ownerScopeClock
        saveObserver = NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: nil, queue: nil) { [weak self, weak modelContainer] note in
            // Notifications are process-wide. Only the bound library has
            // our schema and can invalidate this engine's selection.
            guard self != nil, let modelContainer, let context = note.object as? ModelContext,
                  context.container === modelContainer else { return }
            let spaces: Set<SyncSpace> = [.shared, .own, .circle]
            guard SyncSaveFilter.touchesSyncedRecords(note.userInfo, spaces: spaces) else { return }
            let source = note.object.map { ObjectIdentifier($0 as AnyObject) }
            if let source, clock.withLock({ $0.engineContexts.contains(source) }) { return }
            let changes = SyncSaveFilter.changes(in: note.userInfo, spaces: spaces)
            let selected = clock.withLock { $0.selected }
            let invalidate = Self.affectsSelection(changes, context: context, selected: selected)
            // If another pass published while we classified the save, its
            // selection may now contain the edited memory.
            let closed = clock.withLock { state in
                guard invalidate || state.selected !== selected else { return false }
                state.version &+= 1
                state.undelivered += 1
                return true
            }
            Task(priority: .userInitiated) { @MainActor [weak self] in
                self?.unsyncedChanges.merge(changes)
                if closed { clock.withLock { $0.undelivered -= 1 } }
                self?.scheduleSync(after: 2)
            }
        }
    }

    /// Words kept back by a box nobody types in or leaves go once it counts as
    /// finished. Planned anew after every pass, and each autosave brings one.
    private func planUnfinishedWordsSync() {
        unfinishedWordsSync?.cancel()
        unfinishedWordsSync = nil
        guard let due = UnfinishedWords.shared.nextIdleRelease() else { return }
        unfinishedWordsSync = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, due.timeIntervalSinceNow) + 1))
            guard !Task.isCancelled else { return }
            self?.scheduleSync()
        }
    }

    private func partnerSharedZoneSnapshot(isPartner: Bool, shared: CloudSyncEngine?) async -> (trips: Set<String>, ready: Bool) {
        guard isPartner, let shared else { return ([], true) }
        let keys = await shared.currentZoneKeys(space: .shared)
        zoneMembership.withLock { $0[.shared] = keys }
        let complete = await shared.isZoneComplete(space: .shared)
        let rebuilding = await shared.isRebuildingPartnerLibrary
        let ready = !rebuilding && (complete || !keys.isEmpty)
        if ready { partnerSharedZoneReadyLock.withLock { $0 = true } }
        return (Set(keys.lazy.filter { $0.type == .trip }.map(\.id)), ready)
    }

    private func ownNonDeletedPreviewMediaIDs(from mediaIDs: Set<String>) -> Set<String> {
        guard !mediaIDs.isEmpty, let container = modelContainer else { return [] }
        let ctx = ModelContext(container)
        var allowed = Set<String>()
        for id in mediaIDs {
            var descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == id })
            descriptor.fetchLimit = 1
            if let item = try? ctx.fetch(descriptor).first,
               SyncModelCoding.isOwnPhoto(item),
               item.deletedAt == nil {
                allowed.insert(id)
            }
        }
        return allowed
    }

    /// Checks whether `moments-own` already exists on iCloud with keyed
    /// (`ok-*`) records from another device. Returns `false` when the zone is
    /// absent or empty, `true` when keyed records already exist, and `nil` if
    /// CloudKit could not be reached.
    private nonisolated static func hasExistingOwnZoneKeyedRecords(
        in database: CKDatabase,
        zoneID: CKRecordZone.ID
    ) async -> Bool? {
        do {
            var token: CKServerChangeToken?
            while true {
                let page = try await ZoneDirectRead.page(in: database, zoneID: zoneID, since: token, desiredKeys: [])
                if page.presentIDs.contains(where: { OwnZoneRecordName.isKeyed($0.recordName) }) {
                    return true
                }
                token = page.token
                if !page.moreComing { return false }
            }
        } catch {
            if ZoneDirectRead.failure(of: error) == .zoneGone {
                return false
            }
            MomentsLog.notice(.sharing, "own-zone-key-probe-deferred")
            return nil
        }
    }

    /// The Sync now button: also tries at once when a full iCloud is
    /// holding sending back, and reads active zones directly.
    func syncNow() {
        guard !lockedForAccountSwitch else { return }
        let engines = activeEngines
        guard !engines.isEmpty else { return }
        let transport = ownPreviewTransport
        Task {
            for active in engines {
                await active.tryNow()
            }
            if let transport {
                await transport.tryNow()
            }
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

    /// CloudKit noticed the device's iCloud account changed: check in full.
    private func observeAccountChanges() {
        guard accountObserver == nil else { return }
        accountObserver = NotificationCenter.default.addObserver(
            forName: .CKAccountChanged, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.letGoOfAccount()
                self?.invalidateInboxVerification()
                self?.requestAccountCheck(.fetchUserID)
            }
        }
    }

    private func engineAccountChanged(from source: CloudSyncEngine, forgotten: Bool) {
        guard privateEngine === source || sharedEngine === source else { return }
        invalidateInboxVerification()
        guard forgotten else {
            // An engine that starts anew says so about the account just read.
            requestAccountCheck(.fetchUserID)
            return
        }
        guard enforcesSingleAccount else { return letGoOfAccount(after: source) }
        let otherPrivate = privateEngine === source ? nil : privateEngine
        let otherShared = sharedEngine === source ? nil : sharedEngine
        privateEngine = nil
        sharedEngine = nil
        engineContextIDs.removeAll()
        ownPreviewTransport = nil
        ownZoneKey = nil
        ownPreviewSyncTask?.cancel()
        ownPreviewSyncTask = nil
        zoneMembership.withLock { $0.removeAll() }
        ownZoneDrops.withLock { $0.removeAll() }
        pendingReconcile?.cancel()
        // Serialize sibling-engine sign-out teardown ahead of the account
        // check so it can never race with a newly rebuilt engine on the same
        // account directory, while preserving each account's pending queue.
        accountCheckQueue.pause()
        let previousTeardown = accountChangeTeardownTask
        let teardown = Task { @MainActor [weak self] in
            await previousTeardown?.value
            try? await otherShared?.stopForAccountChange()
            try? await otherPrivate?.stopForAccountChange()
            guard let self else { return }
            await self.settleReconcile()
            self.resumeAccountChecks()
            self.requestAccountCheck(.fetchUserID)
            self.accountChangeTeardownTask = nil
        }
        accountChangeTeardownTask = teardown
    }

    /// Back online while the page says there is no connection or while sync
    /// engines are active: a pass a moment later that reads the zone, so
    /// changes made while offline arrive as soon as iCloud answers. CloudKit
    /// sends again by itself once online, but with nothing to send no pass
    /// would run, and the engine's own fetch asks the server nothing without a
    /// push. Also retries an account check that failed while offline.
    private func observeNetwork() {
        guard !watchesNetwork else { return }
        watchesNetwork = true
        watchNetwork()
    }

    private func watchNetwork() {
        withObservationTracking {
            _ = NetworkStatus.shared.isOnline
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if NetworkStatus.shared.isOnline {
                    self.requestInboxVerification()
                    #if os(macOS)
                    ThumbnailCache.shared.retryMissingSyncedPreviews()
                    #endif
                    if self.sync.trouble == .offline || self.ownSync.trouble == .offline || !self.activeEngines.isEmpty {
                        self.scheduleSync(after: 2, readZone: true)
                    }
                    if self.phase == .checking, let problem = self.accountProblem, problem == .offline || !self.enforcesSingleAccount {
                        self.requestAccountCheck(.fetchUserID)
                    }
                }
                self.watchNetwork()
            }
        }
    }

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
        if effectiveSyncScaleEnabled {
            if let shared = sharedEngine, await shared.waitForSharedPreviewStream() {
                _ = await shared.syncNow(readZone: false)
            }
            if let priv = privateEngine, await priv.waitForSharedPreviewStream() {
                _ = await priv.syncNow(readZone: false)
            }
        }
    }

    /// `readZone`: also read active zones directly before the engine passes
    /// (Sync now). Returns false when there is no active engine to sync with.
    @discardableResult
    func scheduleSync(after seconds: Double = 0, readZone: Bool = false) -> Bool {
        guard !lockedForAccountSwitch, settings.receivedStays != true else { return false }
        let capturedPrivate = privateEngine
        let capturedShared = sharedEngine
        guard capturedPrivate != nil || capturedShared != nil else { return false }
        if readZone { readZoneOnNextPass = true }
        let isPartner = settings.role == .participant
        // An owner's first save sets the deadline. Later saves join that
        // pass without postponing it. Immediate work can still advance it.
        let coalesce = settings.role == .owner && !phonePushOnly
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        if coalesce, seconds > 0, let due = reconcileDeadline, due <= deadline,
           pendingReconcile?.isCancelled == false { return true }
        reconcileDeadline = coalesce ? deadline : nil
        pendingReconcile?.cancel()
        pendingReconcile = Task {
            if seconds > 0 { try? await Task.sleep(until: deadline, clock: .continuous) }
            if !Task.isCancelled { self.reconcileDeadline = nil }
            guard !Task.isCancelled,
                  !self.lockedForAccountSwitch,
                  self.privateEngine === capturedPrivate,
                  self.sharedEngine === capturedShared else { return }
            let changes = self.unsyncedChanges
            self.unsyncedChanges = SyncLocalChanges()
            self.reconcilesInFlight += 1
            var ownPreviewOutput: CloudSyncEngine.ReconcileOutput?
            var phoneOwnPreviewMediaIDs = Set<String>()
            if self.phonePushOnly {
                let saved = self.pendingPhoneSaved, deleted = self.pendingPhoneDeleted
                self.pendingPhoneSaved.removeAll(); self.pendingPhoneDeleted.removeAll()
                if self.modelContainer != nil {
                    phoneOwnPreviewMediaIDs = self.ownNonDeletedPreviewMediaIDs(from: self.pendingPhoneOwnPreviewMediaIDs)
                    self.pendingPhoneOwnPreviewMediaIDs.removeAll()
                }
                if let shared = capturedShared {
                    await shared.phoneSyncPrepare(saved: saved, deleted: deleted, localChanges: changes)
                }
                if let priv = capturedPrivate {
                    let partnerShared = await self.partnerSharedZoneSnapshot(isPartner: isPartner, shared: capturedShared)
                    await self.drainPhoneSharingQueues(on: priv)
                    await priv.phoneSyncPrepare(
                        saved: saved,
                        deleted: deleted,
                        localChanges: changes,
                        partnerOthersTrips: partnerShared.trips,
                        sharedZoneReady: partnerShared.ready
                    )
                }
            } else {
                if self.settings.role == .owner { _ = self.reloadOwnerSharingScopeFromStore() }
                let scopeCheck = self.ownerScopeCheck()
                let selection = self.ownerSelectionObserver()
                let liveScope: SharingScope? = self.settings.role == .owner ? self.settings.scope : nil
                if let shared = capturedShared {
                    await shared.reconcile(sharingScope: nil, localChanges: changes)
                }
                if let priv = capturedPrivate {
                    let partnerShared = await self.partnerSharedZoneSnapshot(isPartner: isPartner, shared: capturedShared)
                    ownPreviewOutput = await priv.reconcile(
                        sharingScope: liveScope,
                        ownerScopeIsCurrent: scopeCheck, ownerSelection: selection,
                        localChanges: changes,
                        isPartner: isPartner,
                        partnerOthersTrips: partnerShared.trips,
                        sharedZoneReady: partnerShared.ready
                    )
                }
            }
            self.reconcilesInFlight -= 1
            guard !Task.isCancelled else {
                if !phoneOwnPreviewMediaIDs.isEmpty, !self.lockedForAccountSwitch, self.privateEngine === capturedPrivate {
                    self.pendingPhoneOwnPreviewMediaIDs.formUnion(phoneOwnPreviewMediaIDs)
                }
                return
            }
            let readZone = self.readZoneOnNextPass
            self.readZoneOnNextPass = false
            let previous = runningSync
            syncPassesStarted += 1
            let board = self.placeBoard
            let era: Int = self.accountEra
            let pass = Task {
                await previous?.value
                guard era == self.accountEra else { return }
                var ranAny = false
                // With a board, the own zone is read before the shared zone sends.
                board?.beginPass()
                if board == nil, let shared = capturedShared {
                    if await shared.syncNow(readZone: readZone) { ranAny = true }
                }
                let privateFetchedBefore = await capturedPrivate?.fetchedBatchCount ?? 0
                let ownDeletionsBefore = await capturedPrivate?.ownZoneDeletionCount ?? 0
                if let priv = capturedPrivate {
                    if await priv.syncNow(readZone: readZone) { ranAny = true }
                }
                if let board {
                    if let shared = capturedShared, await shared.syncNow(readZone: readZone) { ranAny = true }
                    board.endPass()
                    // What could not go asks for another pass.
                    await capturedShared?.scheduleOwnZoneRead()
                }
                let privateFetchedAfter = await capturedPrivate?.fetchedBatchCount ?? 0
                let ownDeletionsAfter = await capturedPrivate?.ownZoneDeletionCount ?? 0
                self.lastSyncPassRan = ranAny
                self.syncPassesEnded += 1
                self.planUnfinishedWordsSync()
                if ranAny { WidgetSnapshotCoordinator.shared.requestRefresh() }
                #if os(macOS)
                ThumbnailCache.shared.retryMissingSyncedPreviews()
                if privateFetchedAfter > privateFetchedBefore {
                    NotificationCenter.default.post(name: .momentsOwnZoneDidFetch, object: nil)
                }
                #endif
                if self.phonePushOnly, !phoneOwnPreviewMediaIDs.isEmpty {
                    let ids = self.ownNonDeletedPreviewMediaIDs(from: phoneOwnPreviewMediaIDs)
                    if !ids.isEmpty {
                        if ownDeletionsBefore == ownDeletionsAfter, let transport = self.ownPreviewTransport {
                            let prev = self.ownPreviewSyncTask
                            self.ownPreviewSyncTask = Task { [weak self] in
                                await prev?.value
                                let uploaded = await transport.uploadOwnPhonePreviews(mediaIDs: ids)
                                let remaining = ids.subtracting(uploaded)
                                if !remaining.isEmpty {
                                    await MainActor.run {
                                        guard let self, self.ownPreviewTransport === transport, !self.lockedForAccountSwitch else { return }
                                        self.pendingPhoneOwnPreviewMediaIDs.formUnion(remaining)
                                    }
                                }
                            }
                        } else if !self.lockedForAccountSwitch {
                            self.pendingPhoneOwnPreviewMediaIDs.formUnion(ids)
                        }
                    }
                } else if !self.phonePushOnly,
                   ownDeletionsBefore == ownDeletionsAfter,
                   let output = ownPreviewOutput,
                   output.didReconcileOwn, era == self.accountEra,
                   let transport = self.ownPreviewTransport {
                    // Never prune server previews using a pre-fetch snapshot
                    // if the sync pass just fetched new own-zone records or
                    // the own zone has not finished fetching yet.
                    let pruneStrays = output.allowStrayPreviewCleanup && privateFetchedBefore == privateFetchedAfter
                    if !output.desiredOwnMediaIDs.isEmpty || pruneStrays {
                        self.ownPreviewSyncTask = Task {
                            await transport.syncPreviews(
                                desiredMediaIDs: output.desiredOwnMediaIDs,
                                sources: output.ownPreviewSources,
                                pruneStrays: pruneStrays
                            )
                        }
                    }
                }
            }
            runningSync = pass
            await pass.value
        }
        return true
    }
}

private extension CKShare {
    /// The link only this participant can use, or nil when they have none.
    /// `oneTimeURL(for:)` needs macOS 26; this is the method below it, which
    /// macOS 15 and iOS 18 have, under the name Swift gives a refined one.
    func oneTimeLink(ofParticipant participantID: CKShare.Participant.ID) -> URL? {
        __oneTimeURL(forParticipantID: participantID)
    }
}

extension Notification.Name {
    /// Posted on macOS after `moments-own` fetches a new batch of records so
    /// Apple Photos cloud-ID rebinding can run when Photos access is granted.
    static let momentsOwnZoneDidFetch = Notification.Name("moments.ownZoneDidFetch")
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
    /// The zones of chapters shared with friends. Here, not in the lab's own
    /// files, because the iPhone app builds this file without those.
    nonisolated static let labChapterZonePrefix = "moments-chapter-"
    var labCloud: CKContainer? { cloud }
    var labDailyCirclesEnabled: Bool { effectiveDailyCirclesEnabled }
    var labVoiceMemoriesEnabled: Bool { effectiveVoiceMemoriesEnabled }

    /// Adds the partner to the share by the email address or phone number
    /// their Apple Account signs in with, as the sharing panel does, and
    /// returns the link to send.
    func labInvite(account: String, tripIDs: Set<String>) async throws -> URL {
        guard let cloud else { throw SharingError.notReady }
        let share = try await makeShare(tripIDs: tripIDs)
        return try await labAddParticipant(account: account, to: share, in: cloud)
    }

    /// The link the Invite button hands out, or CloudKit's own error.
    func labInviteByLink(tripIDs: Set<String>) async throws -> URL {
        labLastFailure = nil
        guard let url = await invitationLink(tripIDs: tripIDs) else {
            throw SharingLabError.refused(labLastFailure.map { String(describing: $0) } ?? "no link")
        }
        return url
    }

    /// The share's own link with nobody added: what a chat app got from the
    /// system panel up to 1.2.0. iCloud must refuse whoever opens it.
    func labPlainLink(tripIDs: Set<String>) async throws -> URL {
        guard let url = try await makeShare(tripIDs: tripIDs).url else { throw SharingError.notReady }
        return url
    }

    /// Adds a member to an owned daily circle's zone-wide `CKShare` in the
    /// sharing lab without touching `moments-shared` or couple-share settings.
    func labInviteCircle(circleID: String, account: String) async throws -> URL {
        guard let cloud else { throw SharingError.notReady }
        let invitation = try await prepareCircleInvitation(forCircleID: circleID)
        guard let share = invitation.share else { throw CircleSharingError.notReady }
        return try await labAddParticipant(account: account, to: share, in: cloud)
    }

    private func labAddParticipant(account: String, to initialShare: CKShare, in cloud: CKContainer) async throws -> URL {
        var share = initialShare
        let userRecordPrefix = "userRecordID:"
        let userRecordID = account.hasPrefix(userRecordPrefix)
            ? String(account.dropFirst(userRecordPrefix.count))
            : nil
        let isEmail = userRecordID == nil && account.contains("@")
        let wanted = isEmail ? account.lowercased() : Self.labDigits(account)
        let alreadyIn = share.participants.contains { participant in
            guard participant.role != .owner else { return false }
            if let userRecordID {
                return participant.userIdentity.userRecordID?.recordName == userRecordID
            }
            guard let lookup = participant.userIdentity.lookupInfo else { return false }
            return isEmail
                ? lookup.emailAddress?.lowercased() == wanted
                : lookup.phoneNumber.map(Self.labDigits) == wanted
        }
        if !alreadyIn {
            let participant: CKShare.Participant
            if let userRecordID {
                participant = try await cloud.shareParticipant(forUserRecordID: CKRecord.ID(recordName: userRecordID))
            } else if isEmail {
                participant = try await cloud.shareParticipant(forEmailAddress: account)
            } else {
                participant = try await cloud.shareParticipant(forPhoneNumber: account)
            }
            participant.permission = .readWrite
            share.addParticipant(participant)
            share = try await saveShare(share, in: cloud)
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
        let route = CircleZoneDiscovery.routeInvitation(zoneName: metadata.share.recordID.zoneID.zoneName)
        await accept(metadata)
        if let failure = labLastFailure {
            throw SharingLabError.refused(String(describing: failure))
        }
        if case .circle = route, effectiveDailyCirclesEnabled { return }
        if case .failed(let message)? = joining {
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
        if pressingSyncNow {
            for active in activeEngines {
                await active.tryNow()
            }
            if let transport = ownPreviewTransport {
                await transport.tryNow()
            }
        }
        await syncAndWait(readZone: pressingSyncNow)
        await ownPreviewSyncTask?.value
    }

    /// What each running engine still has to send, and the codes of its last
    /// failed pass; empty when no engine runs.
    func labUnsent() async -> [(zones: [LabUnsent], lastFailure: String?)] {
        var out: [(zones: [LabUnsent], lastFailure: String?)] = []
        for active in activeEngines {
            out.append((zones: await active.labUnsent(), lastFailure: await active.labLastFailure))
        }
        return out
    }

    func labPretendOffline(_ offline: Bool) async throws {
        guard offline else {
            guard pretendsOffline else { return }
            pretendsOffline = false
            for active in activeEngines {
                await active.start()
            }
            scheduleSync(after: 0)
            return
        }
        guard activeShareEngine != nil else { throw SharingLabError.refused("not syncing (no share on this Mac)") }
        guard !pretendsOffline else { return }
        pretendsOffline = true
        for active in activeEngines {
            await active.stop()
        }
    }

    func labRefuseNextExit() throws {
        guard activeShareEngine != nil else { throw SharingLabError.refused("not syncing (no share on this Mac)") }
        refusesNextExit = true
    }

    func labPretendStorageFull(_ full: Bool) async throws {
        guard let shareEngine = activeShareEngine else { throw SharingLabError.refused("not syncing (no share on this Mac)") }
        await shareEngine.labPretendStorageFull(full)
    }

    func labPretendBusy(_ busy: Bool) async throws {
        guard let shareEngine = activeShareEngine else { throw SharingLabError.refused("not syncing (no share on this Mac)") }
        await shareEngine.labPretendBusy(busy)
    }

    /// Whether the controller currently holds a live share sync engine, for the
    /// sharing lab's `account` snapshot.
    var labEngineRunning: Bool { activeShareEngine != nil }

    func labPretendAccount(signedOut: Bool) async {
        pretendsAccountSignedOut = signedOut
        if signedOut {
            if let current = activeShareEngine ?? privateEngine {
                await current.labPretendAccountSignedOut()
                engineAccountChanged(from: current, forgotten: true)
            } else {
                requestAccountCheck(.fetchUserID)
            }
            while let teardown = accountChangeTeardownTask {
                await teardown.value
                if accountChangeTeardownTask == nil { break }
            }
            while let task = runningAccountCheck {
                await task.value
            }
        } else {
            await checkAccountAndWait(depth: .fetchUserID)
        }
    }

    func labRetryStorage() async throws {
        guard let shareEngine = activeShareEngine else { throw SharingLabError.refused("not syncing (no share on this Mac)") }
        guard await shareEngine.labRetryStorageNow() else { throw SharingLabError.refused("nothing is waiting for space") }
    }

    func labPretendNewerFormat(format: Int = 2) async throws {
        guard let shareEngine = activeShareEngine else { throw SharingLabError.refused("not syncing (no share on this Mac)") }
        guard await shareEngine.labPretendNewerFormat(format: format) else {
            throw SharingLabError.refused("no device list on this engine")
        }
    }

    func labStampUnknownField(tripID: String, field: String, value: String) async throws -> String? {
        guard let shareEngine = activeShareEngine else { throw SharingLabError.refused("not syncing (no share on this Mac)") }
        return try await shareEngine.labStampUnknownField(tripID: tripID, field: field, value: value)
    }

    func labReadUnknownField(tripID: String, field: String) async throws -> (value: String?, overrideName: String?, changeTag: String?) {
        guard let shareEngine = activeShareEngine else { throw SharingLabError.refused("not syncing (no share on this Mac)") }
        return try await shareEngine.labReadUnknownField(tripID: tripID, field: field)
    }

    func labResetLocalShareSettings(removeReceived: Bool = false) async throws {
        guard cloud != nil else { throw SharingError.notReady }
        accountCheckQueue.pause()
        await runningAccountCheck?.value
        ownPreviewSyncTask?.cancel()
        ownPreviewSyncTask = nil
        let oldShared = sharedEngine
        let oldPrivate = privateEngine
        sharedEngine = nil
        privateEngine = nil
        engineContextIDs.removeAll()
        zoneMembership.withLock { $0.removeAll() }
        ownZoneDrops.withLock { $0.removeAll() }
        await oldShared?.stop()
        await oldPrivate?.stop()
        await settleReconcile()
        await oldShared?.forget()
        await oldPrivate?.forget()
        if removeReceived {
            try removeReceivedRecords()
            unsyncedChanges = SyncLocalChanges()
            if effectiveSyncScaleEnabled {
                partnerTripsEpoch.withLock { $0 &+= 1 }
            }
        }
        try settingsStore?.reset()
        settingsStore = nil
        settings = SyncStateStore.Settings()
        accounts = nil
        ownZoneKey = nil
        ownPreviewTransport = nil
        await OnDemandCloudMediaStore.shared.configure()
        await VoiceAudioStore.shared.configure()
        sharedTripIDs = []
        syncedSharedTripIDs = []
        preselectedTripIDs = []
        pendingPhoneShareTrips.removeAll()
        phoneRemovalIDs = OSAllocatedUnfairLock(initialState: PhoneSyncWriter.RemovalScope())
        pendingPhoneOwnPreviewMediaIDs.removeAll()
        partnerJoinedAt = nil
        sync = CloudSyncEngine.Status()
        ownSync = CloudSyncEngine.Status()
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
        for (engine, isShared) in [(privateEngine, false), (sharedEngine, true)] {
            guard let engine else { continue }
            for zoneID in await engine.registeredCircleZoneIDs {
                _ = try? await engine.unregisterCircleSlot(zoneID: zoneID, forgetState: true)
            }
            if await engine.registeredZoneIDs.isEmpty {
                await engine.stop()
                engineContextIDs.remove(engine.contextID)
                if isShared { sharedEngine = nil } else { privateEngine = nil }
            }
        }
        if let modelContainer {
            let ctx = ModelContext(modelContainer)
            let moments = (try? ctx.fetch(FetchDescriptor<DailyMoment>())) ?? []
            for moment in moments {
                SharedPreviewFiles.standard?.remove(mediaID: SharedPreview.dailyMomentPreviewKey(momentID: moment.id))
                ctx.delete(moment)
            }
            for reaction in (try? ctx.fetch(FetchDescriptor<DailyReaction>())) ?? [] { ctx.delete(reaction) }
            for reply in (try? ctx.fetch(FetchDescriptor<DailyReply>())) ?? [] { ctx.delete(reply) }
            for circle in (try? ctx.fetch(FetchDescriptor<DailyCircle>())) ?? [] {
                if let folder = settingsStore?.folder {
                    try? SyncStateStore(folder: SyncStateStore.circleEngineFolder(accountFolder: folder, circleID: circle.id)).reset()
                }
                ctx.delete(circle)
            }
            do { try ctx.save() } catch { MomentsLog.error(.sharing, "lab-wipe-daily-save-failed", error: error) }
        }
        if let folder = settingsStore?.folder {
            for cid in CircleAccountIndex.load(accountFolder: folder).entries.keys {
                try? SyncStateStore(folder: SyncStateStore.circleEngineFolder(accountFolder: folder, circleID: cid)).reset()
            }
            try? FileManager.default.removeItem(at: CircleAccountIndex.fileURL(accountFolder: folder))
            try? FileManager.default.removeItem(at: DailySendQueue.pendingStoreURL(accountFolder: folder))
        }
        guard let cloud else { throw SharingError.notReady }
        for zoneName in [Self.zoneName, SyncStateStore.ownZoneName, SyncStateStore.ownPreviewsZoneName] {
            let zoneID = CKRecordZone.ID(zoneName: zoneName, ownerName: CKCurrentUserDefaultName)
            do {
                _ = try await cloud.privateCloudDatabase.deleteRecordZone(withID: zoneID)
            } catch let error as CKError where error.code == .zoneNotFound || error.code == .unknownItem {
                // Nothing left from before.
            }
        }
        for zone in try await cloud.privateCloudDatabase.allRecordZones()
            where SharingLabZoneWipe.includes(
                zone.zoneID.zoneName, in: .privateDatabase, labChapterPrefix: Self.labChapterZonePrefix
            ) {
            do {
                _ = try await cloud.privateCloudDatabase.deleteRecordZone(withID: zone.zoneID)
            } catch let error as CKError where error.code == .zoneNotFound || error.code == .unknownItem {
                // Already gone.
            }
        }
        for zone in try await cloud.sharedCloudDatabase.allRecordZones()
            where SharingLabZoneWipe.includes(
                zone.zoneID.zoneName, in: .sharedDatabase, labChapterPrefix: Self.labChapterZonePrefix
            ) {
            let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zone.zoneID)
            do {
                _ = try await cloud.sharedCloudDatabase.deleteRecord(withID: shareID)
            } catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound {
                // Already left.
            }
        }
    }

    struct OwnZoneBindingInspection: Equatable, Sendable {
        let presentInOwnZone: Bool
        let isKeyedRecordName: Bool
        let recordType: String?
        let plaintextFields: [String]
        let encryptedFieldCount: Int
        let presentInSharedOrCircle: Bool
    }

    /// Evaluates one `CKRecord` from `moments-own` without exposing private payload
    /// values. Because CloudKit's `CKRecord.allKeys()` includes `encryptedValues`
    /// keys, plaintext fields are strictly keys outside `encryptedValues` or keys
    /// carrying a non-nil unencrypted value.
    nonisolated static func inspectOwnZoneBindingRecord(
        _ record: CKRecord,
        hasUnkeyedCopyInOwnZone: Bool = false,
        presentInSharedOrCircle: Bool = false
    ) -> OwnZoneBindingInspection {
        let encryptedKeys = Set(record.encryptedValues.allKeys())
        let plaintextFields = record.allKeys().filter { key in
            !encryptedKeys.contains(key) || record[key] != nil
        }.sorted()
        return OwnZoneBindingInspection(
            presentInOwnZone: true,
            isKeyedRecordName: OwnZoneRecordName.isKeyed(record.recordID.recordName) && !hasUnkeyedCopyInOwnZone,
            recordType: record.recordType,
            plaintextFields: plaintextFields,
            encryptedFieldCount: encryptedKeys.count,
            presentInSharedOrCircle: presentInSharedOrCircle
        )
    }

    /// Inspects CloudKit wire storage of `PersonRecipientBinding` (`moments.people.recipientBindings`)
    /// without returning any private payload values: verifies it lives only in `moments-own` as an
    /// encrypted `OwnPeopleGroup` with a keyed `ok-*` record name, 0 plaintext fields, 0 unkeyed
    /// copies in `moments-own`, and 0 copies in `moments-shared` or any `moments-circle-*` zone.
    func labInspectOwnZoneBinding() async throws -> OwnZoneBindingInspection {
        guard let cloud, let key = ownZoneKey else { throw SharingError.notReady }
        let recordIDText = CrossDeviceSyncKeys.personRecipientBindingsRecordID
        let ownRecordName = OwnZoneRecordName.make(type: .peopleGroup, wireID: recordIDText, key: key)
        let plainRecordName = SyncRecordName.make(type: .peopleGroup, id: recordIDText)

        func fetchOptional(_ recordName: String, in zoneID: CKRecordZone.ID) async throws -> CKRecord? {
            do { return try await cloud.privateCloudDatabase.record(for: CKRecord.ID(recordName: recordName, zoneID: zoneID)) }
            catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound { return nil }
        }

        let keyedRecord = try await fetchOptional(ownRecordName, in: ownZoneID)
        let unkeyedRecord = try await fetchOptional(plainRecordName, in: ownZoneID)

        var probeZones = Set<CKRecordZone.ID>([CKRecordZone.ID(zoneName: Self.zoneName, ownerName: CKCurrentUserDefaultName)])
        if let priv = privateEngine { probeZones.formUnion(await priv.registeredCircleZoneIDs) }
        for zone in try await cloud.privateCloudDatabase.allRecordZones()
            where SyncWireNames.isCircleZoneName(zone.zoneID.zoneName) {
            probeZones.insert(zone.zoneID)
        }
        var presentInSharedOrCircle = false
        outer: for zoneID in probeZones {
            for candidateName in [plainRecordName, ownRecordName] {
                if try await fetchOptional(candidateName, in: zoneID) != nil {
                    presentInSharedOrCircle = true
                    break outer
                }
            }
        }
        if let keyedRecord {
            return Self.inspectOwnZoneBindingRecord(
                keyedRecord,
                hasUnkeyedCopyInOwnZone: unkeyedRecord != nil,
                presentInSharedOrCircle: presentInSharedOrCircle
            )
        }
        if let unkeyedRecord {
            return Self.inspectOwnZoneBindingRecord(
                unkeyedRecord,
                hasUnkeyedCopyInOwnZone: true,
                presentInSharedOrCircle: presentInSharedOrCircle
            )
        }
        return OwnZoneBindingInspection(
            presentInOwnZone: false, isKeyedRecordName: false, recordType: nil,
            plaintextFields: [], encryptedFieldCount: 0, presentInSharedOrCircle: presentInSharedOrCircle
        )
    }

    func testConfigureLifecycleState(
        container: ModelContainer,
        settingsStore: SyncStateStore,
        settings: SyncStateStore.Settings,
        phase: Phase,
        ownPreviewSyncTask: Task<Void, Never>? = nil
    ) {
        self.modelContainer = container
        self.settingsStore = settingsStore
        self.settings = settings
        self.phase = phase
        self.ownPreviewSyncTask = ownPreviewSyncTask
    }

    func testForgetSyncing(removingReceived: Bool) async {
        await forgetSyncing(removingReceived: removingReceived)
    }

    var testSettingsSnapshot: SyncStateStore.Settings { settings }
    var testHasOwnPreviewSyncTask: Bool { ownPreviewSyncTask != nil }
    var testBoundAccountID: String? { boundAccountID }
    var testFilmScope: OnDemandCloudMediaStore.FilmScope { filmScope }
    var testCurrentAccountID: String? { accounts?.currentAccountID }
    var testHasSettingsStore: Bool { settingsStore != nil }
    var testHasOwnZoneKey: Bool { ownZoneKey != nil }
    var testPendingPhoneSavedCount: Int { pendingPhoneSaved.count }
    var testPendingPhoneDeletedCount: Int { pendingPhoneDeleted.count }
    var testPendingPhoneSavedKeys: Set<SyncRecordKey> { pendingPhoneSaved }
    var testPendingPhoneDeletedKeys: Set<SyncRecordKey> { pendingPhoneDeleted }
    var testHasUnsyncedChanges: Bool { !unsyncedChanges.isEmpty }
    var testHasActiveEngines: Bool { !activeEngines.isEmpty }
    var testPrivateEngine: CloudSyncEngine? { privateEngine }
    var testSharedEngine: CloudSyncEngine? { sharedEngine }

    func testSetSyncedSharedTripIDs(_ ids: Set<String>) {
        filmMembershipReady = true
        syncedSharedTripIDs = ids
    }
    func testSetSharesInAnotherAccount(_ shares: Bool) { sharesInAnotherAccount = shares }
    func testSetSharedZone(photoIDs: Set<String>?, hasRead: Bool, catchingUp: Bool = false, readAt: Date = .distantFuture, trouble: SyncTrouble? = nil) {
        zoneMembership.withLock { $0[.shared] = photoIDs.map { Set($0.map { SyncRecordKey(.mediaItem, $0) }) } }
        testHasReadSharedZones = hasRead
        testSharedZonesReadAt = hasRead ? readAt : .distantPast
        sync.catchingUp = catchingUp
        sync.trouble = trouble
    }
    /// What a pass leaves behind, also one that failed.
    func testEndPass() { sync.lastSync = Date() }
    func testWirePartnerSharedHandlers() async {
        guard let shared = sharedEngine else { return }
        await shared.setZoneMembershipHandler { [weak self] space, keys in
            guard space == .shared else { return }
            let tripIDs = Set(keys.lazy.filter { $0.type == .trip }.map(\.id))
            Task { @MainActor [weak self] in
                guard let self, self.syncedSharedTripIDs != tripIDs else { return }
                self.syncedSharedTripIDs = tripIDs
            }
        }
        await shared.setPartnerTripsUnsharedHandler { [weak self] ids in
            Task { @MainActor [weak self] in self?.clearPrivateChapterNamesOnUnshare(ids) }
        }
    }

    func testPersistedCircleRegistrations(folder: URL) -> (privateZoneIDs: [CKRecordZone.ID], sharedZoneIDs: [CKRecordZone.ID]) {
        let regs = persistedCircleRegistrations(folder: folder)
        return (regs.privateZones.map(\.zoneID), regs.sharedZones.map(\.zoneID))
    }

    func testWireCircleZoneEndedHandlers() async {
        if let priv = privateEngine {
            await priv.setCircleZoneEndedHandler { [weak self] circleID, zoneID in
                Task { @MainActor [weak self] in
                    _ = await self?.handleRemoteCircleZoneEnded(circleID: circleID, zoneID: zoneID, isSharedDatabase: false)
                }
            }
        }
        if let shared = sharedEngine {
            await shared.setCircleZoneEndedHandler { [weak self] circleID, zoneID in
                Task { @MainActor [weak self] in
                    _ = await self?.handleRemoteCircleZoneEnded(circleID: circleID, zoneID: zoneID, isSharedDatabase: true)
                }
            }
        }
    }

    func testConfigureAccountSwitchState(
        container: ModelContainer,
        accountID: String,
        settingsStore: SyncStateStore,
        settings: SyncStateStore.Settings = SyncStateStore.Settings(),
        ownZoneKey: Data? = nil,
        ownPreviewTransport: OwnPreviewTransport? = nil,
        privateEngine: CloudSyncEngine? = nil,
        sharedEngine: CloudSyncEngine? = nil,
        expectedAccountMark: String? = nil,
        runningSync: Task<Void, Never>? = nil
    ) {
        self.modelContainer = container
        self.boundAccountID = accountID
        self.expectedAccountMark = expectedAccountMark
        self.accounts = SyncAccountMap(currentAccountID: accountID, partnerAccountID: settings.partnerAccountID)
        self.settingsStore = settingsStore
        self.settings = settings
        if case .selectedTrips(let ids) = settings.scope { self.sharedTripIDs = ids } else { self.sharedTripIDs = [] }
        self.ownZoneKey = ownZoneKey
        self.ownPreviewTransport = ownPreviewTransport
        self.privateEngine = privateEngine
        self.sharedEngine = sharedEngine
        self.runningSync = runningSync
        self.phase = settings.role == .participant ? .shared(isOwner: false) : (settings.role == .owner ? .shared(isOwner: true) : .notShared)
    }

    func testApplyAccountAnswer(_ answer: SharingAccountAnswer, root: URL, readZoneIfKept: Bool = false) async {
        _ = await applyAccountCheckAnswer(
            answer,
            caughtError: nil,
            depth: .fetchUserID,
            readZoneIfKept: readZoneIfKept,
            allowWhilePaused: true,
            root: root
        )
    }

    /// As when iCloud says that something about the account changed, or an
    /// engine that it lost its account.
    func testLetGoOfAccount(after source: CloudSyncEngine? = nil, waiting: Bool = true) async {
        letGoOfAccount(after: source)
        if waiting { await accountChangeTeardownTask?.value }
    }

    func testDiscoverRole(accountID: String, store: SyncStateStore, rebuildWhenNone: Bool = true) async throws {
        try await discoverRole(accountID: accountID, store: store, allowWhilePaused: true, rebuildWhenNone: rebuildWhenNone)
    }

    func testConfigureExitProblem(
        _ problem: ShareExit.Reason,
        lastError: String?,
        lastErrorCode: String? = nil
    ) {
        self.exitProblem = problem
        self.lastError = lastError
        self.lastErrorCode = lastErrorCode
        self.lastErrorFromAccountCheck = false
    }

    func testTriggerEngineAccountChanged(from source: CloudSyncEngine, forgotten: Bool) async {
        engineAccountChanged(from: source, forgotten: forgotten)
        while let teardown = accountChangeTeardownTask {
            await teardown.value
            if accountChangeTeardownTask == nil { break }
        }
    }

    func testWaitForMemoryPressure() async {
        await memoryPressureTask?.value
    }

    func testWireConfiguredEngines() async {
        if let sharedEngine {
            await wireAndStartEngine(sharedEngine, isSharedDB: true, startLive: false, on: placeBoard)
        }
        if let privateEngine {
            await wireAndStartEngine(privateEngine, isSharedDB: false, startLive: false, on: placeBoard)
        }
    }

    func testSetOwnPreviewTransport(_ transport: OwnPreviewTransport?) {
        ownPreviewTransport = transport
    }

    func testWaitForPendingSync() async {
        await pendingReconcile?.value
        await runningSync?.value
        await ownPreviewSyncTask?.value
    }

    func testObserveSaves() {
        observeSaves()
    }

    func testFetchCompleted(broughtShare: Bool) async { await fetchCompleted(broughtShare: broughtShare) }
    func testNoteSharingSince(_ made: Date) { noteSharingSince(made) }
    func testLoadShareHistory() {
        guard let settingsStore else { return }
        loadShareHistory(of: settingsStore)
    }
    func testNotePartnerJoined() { notePartnerJoined() }
    func testNotePartnerAccepted(_ id: String?) { notePartnerAccepted(id, wasInvited: false) }
    func testRefreshOwnerShare() async throws {
        try await refreshOwnerShare()
    }
}
#endif

extension SharingController {
    /// Translates a CloudKit or network join failure into calm, localized
    /// copy instead of surfacing raw English system errors.
    static func joinFailureMessage(for error: any Error) -> String {
        if let trouble = SyncTrouble.of(error) {
            switch trouble {
            case .offline:
                return String(
                    localized: "Couldn't join because there's no internet connection. Check your connection and try again.",
                    table: "Settings"
                )
            case .signedOut:
                return String(
                    localized: "Sign in to iCloud in Settings, then try opening the invitation link again.",
                    table: "Settings"
                )
            case .busy:
                return String(
                    localized: "iCloud is busy right now. Wait a moment and try again.",
                    table: "Settings"
                )
            case .other, .notSavedHere:
                break
            }
        }
        let nsError = error as NSError
        if nsError.domain == SyncTrouble.cloudKitDomain {
            switch nsError.code {
            case CKError.unknownItem.rawValue,
                 CKError.zoneNotFound.rawValue,
                 CKError.permissionFailure.rawValue,
                 CKError.participantMayNeedVerification.rawValue,
                 CKError.invalidArguments.rawValue:
                return String(
                    localized: "This invitation link is no longer available. Ask for a new link and try again.",
                    table: "Settings"
                )
            default:
                break
            }
        }
        return String(
            localized: "Couldn't join the shared chapters right now. Try again in a moment.",
            table: "Settings"
        )
    }
}
