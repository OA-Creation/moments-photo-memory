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
    /// A trip someone pressed "Share" on before sharing was set up; the
    /// Sharing page consumes it once and replaces any prior pending selection.
    private(set) var preselectedTripIDs: Set<String> = []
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
    /// The share as this device made it, while no link to it went out from here.
    private struct UnlinkedShare: Equatable { let changeTag: String? }
    @ObservationIgnored private var unlinkedShare: UnlinkedShare?
    /// Why the last invitation to `moments-shared` could not be accepted.
    @ObservationIgnored private(set) var joinProblem: PeopleSharingProblem?
    /// Someone who left is being taken out of the share.
    @ObservationIgnored private var endingPlaces: Task<Bool, Never>?
    /// The owner's share could not be read, or someone who left is still on it.
    @ObservationIgnored private var ownerShareNeedsReading = false
    /// A link into today's share waits for somebody, by the last look at the
    /// share. The settings still name whoever left it before.
    private var firstLinkWaits = false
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
    @ObservationIgnored var testGuestCloud: (any GuestZoneCloud)?
    @ObservationIgnored var testGuestSharingEnabled: Bool?
    /// Stands for iCloud taking this person into somebody's zone.
    @ObservationIgnored var testAcceptGuestShare: (@MainActor () async throws -> Void)?
    /// Stands for iCloud's answer who is in `moments-shared`.
    @ObservationIgnored var testIsFirstPerson: (@MainActor (String) async throws -> Bool)?
    /// Unit-test hooks to drive `discoverRole` and observe `rebuildEngines` headlessly.
    @ObservationIgnored var testRoleDiscoverySnapshot: (@MainActor (String) async throws -> ShareRoleDiscovery.Snapshot)?
    @ObservationIgnored var testOnRebuildEngines: (@MainActor (URL) async throws -> Void)?
    @ObservationIgnored var testNewGuestZonesNoted = 0
    /// Unit-test hook to drive `refreshOwnerShare()` headlessly without live CloudKit.
    @ObservationIgnored var testFetchOwnerShareOverride: (@MainActor (CKRecordZone.ID) async throws -> CKShare?)?
    /// Unit-test hook to stand in for the share a first invitation makes in iCloud.
    @ObservationIgnored var testSavedShareOverride: (@MainActor () async throws -> CKShare)?
    /// Unit-test hook to stand in for iCloud when the owner's share is saved.
    @ObservationIgnored var testSaveShareOverride: (@MainActor (CKShare) async throws -> CKShare)?
    /// Unit-test hook to stand in for a new place on a share: CloudKit stops a
    /// test process that makes one, as it lacks the entitlement.
    @ObservationIgnored var testAddPlaceOverride: (@MainActor (CKShare) -> CKShare.Participant.ID)?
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
    /// What the two engines tell each other about guest zones, and what it was
    /// made from. Nil while there is nobody but the person in `moments-shared`.
    @ObservationIgnored private var guestBoard: GuestBoard?
    @ObservationIgnored private var guestPlan: GuestPlan?
    /// The next try to read a zone somebody left.
    @ObservationIgnored private var guestReread: Task<Void, Never>?
    @ObservationIgnored private var guestMatch: Task<Void, Never>?
    /// Today's share was just made, and its engines are being.
    @ObservationIgnored private var isMakingShareEngines = false
    /// Asked for during another step, and whether the engines must be made
    /// anew in any case: done once that step is over.
    @ObservationIgnored private var owedGuestMatch: (isOwed: Bool, restarts: Bool) = (false, false)
    /// What `moments-shared` and the own zone hold, by zone: someone else's
    /// zone and one's own `moments-shared` are the same ``SyncSpace``.
    @ObservationIgnored private var zoneHolds = OSAllocatedUnfairLock<[CKRecordZone.ID: Set<SyncRecordKey>]>(initialState: [:])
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
    /// The account last loaded. When its role could not be read (offline), the
    /// pages still show and change whom its own zones are for.
    @ObservationIgnored private var loadedAccount: (id: String, folder: URL)?
    @ObservationIgnored private lazy var guestSharing: GuestSharingManager = GuestSharingManager(
        controller: self,
        account: { [weak self] in self?.guestAccount() },
        isEnabled: { [weak self] in self?.effectiveGuestSharingEnabled ?? false }
    )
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

    /// Whether this build may make a link that only the first person to open it
    /// can use. CloudKit stops an app that makes one without the entitlement,
    /// so it is asked before anything is made in iCloud for a new link.
    static var mayMakeOneTimeLinks: Bool {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-extended-share-access" as CFString, nil)
        else { return false }
        return allowsOneTimeLinks(value)
        #else
        // iOS has no public way to ask; the release checks the signed app.
        return true
        #endif
    }

    static func allowsOneTimeLinks(_ entitlement: Any) -> Bool {
        (entitlement as? [String])?.contains("InProcessOneTimeLinks") == true
    }

    /// A place on a share for whoever opens its link first.
    static func newOneTimePlace() throws -> CKShare.Participant {
        guard mayMakeOneTimeLinks else { throw SharingError.notReady }
        let place = CKShare.Participant.oneTimeURLParticipant()
        place.permission = .readWrite
        return place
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
                testPeopleSharing = FakePeopleSharing(people: [firstPerson].compactMap { $0 })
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
    /// pass): read active zones directly, and activate own-zone sync if a
    /// delayed iCloud Keychain key has since arrived.
    func appBecameActive() async {
        guard !lockedForAccountSwitch else { return }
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

    /// Opaque SHA-256 prefix matching `PhoneAccount.mark(of:)`.
    nonisolated static func accountMark(of recordName: String) -> String {
        SHA256.hash(data: Data(recordName.utf8))
            .prefix(16)
            .map { String(format: "%02x", $0) }
            .joined()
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
            self.resumeGuestMatch()
        }
    }

    private func resumeAccountChecks() {
        guard let startDepth = accountCheckQueue.resume() else { return resumeGuestMatch() }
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
            if depth == .fetchUserID, let accountID = liveAccount, let store = settingsStore {
                await rediscoverRoleWhileNotShared(accountID: accountID, store: store, allowWhilePaused: allowWhilePaused)
                if !allowWhilePaused, accountCheckQueue.isPaused { return true }
            }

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
        let folder = SyncStateStore.accountFolder(root: root, accountID: accountID)
        loadedAccount = (accountID, folder)
        do {
            let store = try SyncStateStore(folder: folder)
            sharesInAnotherAccount = SyncStateStore.sharesInAnotherAccount(root: root, accountID: accountID)
            settingsStore = store
            settings = store.loadSettings()
            accounts = SyncAccountMap(currentAccountID: accountID, partnerAccountID: settings.partnerAccountID)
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
            accountProblem = nil
            clearAccountCheckError()
            Task { await guestSharing.settle() }
        } catch {
            handleLoadAccountFailure(error)
            if phase == .signedOut { loadedAccount = nil }
            guestSharing.reload()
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
            if let tripIDs = try await Self.fetchSharedTripIDs(in: cloud.privateCloudDatabase, zoneID: ownZoneID) {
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
    static func fetchSharedTripIDs(in database: CKDatabase, zoneID: CKRecordZone.ID) async throws -> Set<String>? {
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
                        if let id = tripID(from: record) { ids.insert(id) }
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
        loadedAccount = nil
        invalidateInboxVerification()
        let hadActiveAccount = accounts != nil || !activeEngines.isEmpty
        ownPreviewSyncTask?.cancel()
        ownPreviewSyncTask = nil
        await stopEnginesPreservingDiskState()
        if hadActiveAccount {
            invalidateTranslationsForReset()
        }
        settingsStore = nil
        settings = SyncStateStore.Settings()
        accounts = nil
        ownZoneKey = nil
        ownPreviewTransport = nil
        await OnDemandCloudMediaStore.shared.configure()
        await VoiceAudioStore.shared.configure()
        guestSharing.forgetZones()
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
        // The page shows what changed meanwhile, or the error noted.
        try? await firstPersonLink(tripIDs: tripIDs)
    }

    /// The same, for a page that says itself why there is no link.
    func firstPersonLink(tripIDs: Set<String>) async throws -> URL {
        guard let url = try await makeFirstLink(tripIDs, onlyIfOwn: false) else { throw PeopleSharingProblem.changed }
        return url
    }

    /// A link for somebody new, into `moments-shared` if that is free. Nil,
    /// and nothing changed, when it may be somebody else's: only a share this
    /// device made is taken. When its link failed, it is tried again for the
    /// same chapters while iCloud shows that nobody changed the share since,
    /// so that nobody can hold a link to it.
    func linkForNewFirstPerson(tripIDs: Set<String>) async throws -> URL? {
        let mayTryAgain: Bool = unlinkedShare != nil && settings.role == .owner && phase == .invited && sharedTripIDs == tripIDs
        guard mayInviteFirstPerson || mayTryAgain else { return nil }
        return try await makeFirstLink(tripIDs, onlyIfOwn: true)
    }

    private func makeFirstLink(_ tripIDs: Set<String>, onlyIfOwn: Bool) async throws -> URL? {
        guard !isInviting, !isExiting, joining != .inProgress else { throw PeopleSharingProblem.notReady }
        isInviting = true
        defer {
            isInviting = false
            // A link refused meanwhile must not block the next try.
            if settings.role == nil { dismissJoinFailure() }
        }
        lastError = nil
        lastErrorCode = nil
        let account = accounts?.currentAccountID
        do {
            guard let share = try await makeShare(tripIDs: tripIDs, onlyIfNew: onlyIfOwn) else { return nil }
            // `makeShare` ends with a wait for the engines.
            guard settings.role == .owner, accounts?.currentAccountID == account,
                  !isExiting, joining != .inProgress
            else { throw CancellationError() }
            if onlyIfOwn {
                let plan = InvitationLinkPlan(for: planParticipants(of: share))
                guard unlinkedShare == UnlinkedShare(changeTag: share.recordChangeTag), plan.link == .new,
                      sharedTripIDs == tripIDs else {
                    unlinkedShare = nil
                    return nil
                }
            }
            let url: URL = try await whileSharingStaysAsItIs { try await self.oneTimeLink(for: share) }
            unlinkedShare = nil
            firstLinkWaits = true
            return url
        } catch {
            if !(error is CancellationError) { noteFailure(error) }
            throw PeopleSharingProblem(error)
        }
    }

    /// Waits for iCloud, then stops if this device meanwhile left or ended the
    /// share, began to join another or changed its account: going on would
    /// start sharing again behind the person's back.
    func whileSharingStaysAsItIs<Answer>(_ work: @MainActor () async throws -> Answer) async throws -> Answer {
        let role = settings.role
        let account = accounts?.currentAccountID
        let folder = settingsStore?.folder
        let answer = try await work()
        guard settings.role == role, accounts?.currentAccountID == account, settingsStore?.folder == folder,
              !isExiting, joining != .inProgress
        else { throw CancellationError() }
        return answer
    }

    /// Creates the shared zone and the share. The first time, `tripIDs`
    /// becomes the shared set; sending the invitation again reuses the share
    /// and leaves the shared trips as they are.
    func makeShare(tripIDs: Set<String>) async throws -> CKShare {
        guard let share = try await makeShare(tripIDs: tripIDs, onlyIfNew: false) else { throw SharingError.notReady }
        return share
    }

    /// `onlyIfNew`: a share found in iCloud that this device did not know is
    /// left alone, as another device may have made it for somebody. Nil then.
    private func makeShare(tripIDs: Set<String>, onlyIfNew: Bool) async throws -> CKShare? {
        guard settings.role != .participant else { throw SharingError.notReady }
        guard let accounts, let store = settingsStore else { throw SharingError.notReady }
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
            share = current
        } else {
            let saved = try await whileSharingStaysAsItIs { try await self.savedShare() }
            if onlyIfNew, !saved.isNew { return nil }
            share = saved.share
        }
        if settings.role != .owner {
            unlinkedShare = UnlinkedShare(changeTag: share.recordChangeTag)
            settings.role = .owner
            settings.scope = .selectedTrips(tripIDs)
            settings.zoneOwnerName = accounts.currentAccountID
            settings.sharingSince = share.creationDate
            try store.saveSettings(settings)
            if case .selectedTrips(let ids) = settings.scope { sharedTripIDs = ids }
            recordOwnerSharingScope(tripIDs: tripIDs, shared: true, replaceEpoch: true)
            if phonePushOnly { pendingPhoneShareTrips.formUnion(tripIDs) }
        } else {
            noteSharingSince(share)
        }
        if phase != .shared(isOwner: true) { phase = .invited }
        preselectedTripIDs = []
        try? SyncStateStore(folder: SyncStateStore.engineFolder(accountFolder: store.folder, role: .owner))
            .setZonePendingDeletion(false)
        isMakingShareEngines = true
        defer {
            isMakingShareEngines = false
            resumeGuestMatch()
        }
        if let guestMatch { try await whileSharingStaysAsItIs { await guestMatch.value } }
        try await rebuildEngines(folder: store.folder)
        scheduleSync(after: 0)
        return share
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
    private func savedShare() async throws -> (share: CKShare, isNew: Bool) {
        #if DEBUG
        if let testSavedShareOverride {
            let share = try await testSavedShareOverride()
            return (share, InvitationLinkPlan(for: planParticipants(of: share)).link == .new)
        }
        #endif
        guard let cloud, Self.mayMakeOneTimeLinks else { throw SharingError.notReady }
        let database = cloud.privateCloudDatabase
        let zone = CKRecordZone(zoneName: Self.zoneName)
        let zones = try await database.modifyRecordZones(saving: [zone], deleting: [])
        if case .failure(let error)? = zones.saveResults[zone.zoneID] { throw error }
        if let existing = try await existingShare(in: database, zoneID: zone.zoneID) { return (existing, false) }
        let created = CKShare(recordZoneID: zone.zoneID)
        created[CKShare.SystemFieldKey.title] = String(localized: "Our memories") as NSString
        created.publicPermission = .none
        return (try await saveShare(created, in: cloud), true)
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
            guestID = try addPlace(to: share)
        }
        // A new link exists only once iCloud has saved its participant, and
        // no link goes out while an ended invitation still works.
        let changed = plan.link == .new || !plan.ended.isEmpty
        let current = changed ? try await saveOwnShare(share) : share
        let link = guestID.map { current.oneTimeLink(ofParticipant: $0) } ?? current.url
        guard let link else { throw SharingError.notReady }
        return link
    }

    private func addPlace(to share: CKShare) throws -> CKShare.Participant.ID {
        #if DEBUG
        if let testAddPlaceOverride { return testAddPlaceOverride(share) }
        #endif
        let place = try Self.newOneTimePlace()
        share.addParticipant(place)
        return place.participantID
    }

    private func planParticipants(of share: CKShare) -> [InvitationLinkPlan.Participant] {
        #if DEBUG
        if let testPlanParticipantsOverride { return testPlanParticipantsOverride(share) }
        #endif
        return share.planned(joinedBefore: settings.joinedParticipantIDs ?? [])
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
        _ = setTrip(tripID, shared: shared, needsLedger: phonePushOnly)
    }

    /// The same for the pages with more people: false, and nothing changed,
    /// when the choice could not be saved for this person's other devices.
    func setTripIfKept(_ tripID: String, shared: Bool) -> Bool { setTrip(tripID, shared: shared, needsLedger: true) }

    private func setTrip(_ tripID: String, shared: Bool, needsLedger: Bool) -> Bool {
        guard settings.role == .owner, let store = settingsStore else { return false }
        // Commit the explicit choice before exposing it or updating the
        // settings cache. A restart between writes replays the ledger.
        if needsLedger, !recordOwnerSharingScope(tripIDs: [tripID], shared: shared) { return false }
        settings.scope = shared ? settings.scope.adding(tripID: tripID) : settings.scope.removing(tripID: tripID)
        if case .selectedTrips(let ids) = settings.scope { sharedTripIDs = ids }
        try? store.saveSettings(settings)
        if phonePushOnly {
            if shared { pendingPhoneShareTrips.insert(tripID) }
            else { pendingPhoneShareTrips.remove(tripID) }
        } else if !needsLedger {
            recordOwnerSharingScope(tripIDs: [tripID], shared: shared)
        }
        scheduleSync(after: 0)
        return true
    }

    @discardableResult
    func recordOwnerSharingScope(tripIDs: Set<String>, shared: Bool, now: Date = .now, replaceEpoch: Bool = false, joining other: OwnerSharingScopeLedger? = nil) -> Bool {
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
        if let other {
            // Chapters from before the ledger count as shared since the share was made.
            for tripID in other.entries.keys where ledger.entries[tripID] == nil && sharedTripIDs.contains(tripID) {
                ledger.record(tripID: tripID, shared: true, at: settings.sharingSince ?? .distantPast)
            }
            ledger.join(other)
            if ledger == existing { return true }
        }
        do {
            guard try CrossDeviceSyncKeys.saveOwnerSharingScope(ledger, in: ctx, updatedAt: now),
                  ctx.saveOrReport() else { return false }
        } catch {
            noteFailure(error)
            return false
        }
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
        if (try? CrossDeviceSyncKeys.saveOwnerSharingScope(ledger, in: ctx, updatedAt: latestStamp)) == true { _ = ctx.saveOrReport() }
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
                return live.scope.contains(tripID: chapter) && !controller.filmMayShowAGuest(chapter) ? .shared : .own
            case (.shared(isOwner: false), .participant):
                guard controller.filmMembershipReady else { return .pending }
                return controller.syncedSharedTripIDs.contains(chapter) && !controller.filmMayShowAGuest(chapter) ? .shared : .own
            default:
                return .own
            }
        }
    }

    /// A film shows all of a chapter, also what one more person put in, and
    /// that never goes to today's partner.
    private func filmMayShowAGuest(_ chapter: String) -> Bool {
        modelContainer.map { CrossDeviceSyncKeys.wasEverSharedWithAGuest(chapter, in: $0) } ?? true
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
        isExiting = true
        accountCheckQueue.pause()
        defer {
            isExiting = false
            resumeAccountChecks()
        }
        await guestMatch?.value
        clearExitProblem()
        let zoneID = CKRecordZone.ID(zoneName: Self.zoneName, ownerName: CKCurrentUserDefaultName)
        var refusal: (any Error)?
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
        accountCheckQueue.pause()
        defer { resumeAccountChecks() }
        await guestMatch?.value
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
        if let oldShared {
            // Only `moments-shared` ends: circles and other people's zones stay.
            if effectiveDailyCirclesEnabled || hasGuestFolders {
                try? await oldShared.forgetSpaceAndClearSiblingEngineStates(.shared)
            } else {
                await oldShared.forget()
            }
        }
        let mayRemove: Bool = removingReceived && readGuestZonesAnew()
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
        let clearedPartnerState = clearPartnerStateOnShareExit(removingReceived: mayRemove) { noteFailure($0) }
        if removingReceived, effectiveSyncScaleEnabled {
            partnerTripsEpoch.withLock { $0 &+= 1 }
        }
        invalidateTranslationsForReset()
        settings = SyncStateStore.Settings()
        firstLinkWaits = false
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
        // iCloud's answer for one account says nothing about another.
        func isStillThisOwner() -> Bool {
            settings.role == .owner && accounts?.currentAccountID == account && settingsStore?.folder == folder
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
        if case .sentBefore = InvitationLinkPlan(for: planParticipants(of: share)).link { firstLinkWaits = true } else { firstLinkWaits = false }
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
        #if os(iOS)
        if settings.sharingSince == made { return }
        #else
        if let known = settings.sharingSince, abs(known.timeIntervalSince(made)) < 1 { return }
        #endif
        phoneRemovalIDs.withLock { $0 = .init() }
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
        /// `moments-with-*`, and `moments-shared` while more people can be
        /// shared with: kept until the person says whether to join
        /// (``PeopleSharing/invitation``); nothing else changed.
        case openedGuestInvitation(id: String)
        /// Any unrecognized, malformed, forged, or reserved zone name:
        /// refused before touching CloudKit or existing couple share state.
        case refusedUnknownZone(zoneName: String)
    }

    /// The partner opened an invitation link. Routes strictly by CloudKit zone
    /// name prefix so only `moments-shared` enters the couple-share path, while
    /// `moments-circle-*` and any other prefix can never overwrite an existing
    /// couple share.
    @discardableResult
    func accept(_ metadata: CKShare.Metadata) async -> AcceptRouteOutcome? {
        guard cloud != nil else { return nil }
        return await accept(IncomingInvitation(metadata), metadata: metadata, isConfirmed: false)
    }

    /// `isConfirmed`: the person said to join.
    func accept(_ invitation: IncomingInvitation, metadata: CKShare.Metadata?, isConfirmed: Bool) async -> AcceptRouteOutcome {
        await routeAndAccept(
            invitation,
            metadata: metadata,
            dailyCirclesEnabled: effectiveDailyCirclesEnabled,
            isConfirmed: isConfirmed,
            acceptCloudShare: {
                try await self.acceptGuestShare(metadata)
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
        isConfirmed: Bool = false,
        acceptCloudShare: @MainActor () async throws -> Void,
        refreshAccountAfterAccept: @MainActor () async -> Void,
        rebuildAndSync: @MainActor (URL) async throws -> Void
    ) async -> AcceptRouteOutcome {
        switch CircleZoneDiscovery.routeInvitation(zoneName: invitation.zoneName) {
        case .partnerShared:
            // With more people a first link asks as well. Not one who is in already.
            if effectiveGuestSharingEnabled, !isConfirmed, metadata?.participantStatus != .accepted {
                dismissJoinFailure()
                return keepInvitation(invitation, metadata, id: invitation.zoneName)
            }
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

        case .guest(let id):
            guard effectiveGuestSharingEnabled else { return refuseUnknownZone(invitation.zoneName) }
            return keepInvitation(invitation, metadata, id: id)

        case .unknown(let zoneName):
            return refuseUnknownZone(zoneName)
        }
    }

    /// Until the person says whether to join.
    private func keepInvitation(_ invitation: IncomingInvitation, _ metadata: CKShare.Metadata?, id: String) -> AcceptRouteOutcome {
        if metadata?.participantRole == .owner || invitation.zoneOwnerName == CKCurrentUserDefaultName
            || (invitation.ownerAccountID != nil && invitation.ownerAccountID == accounts?.currentAccountID) {
            MomentsLog.notice(.sharing, "accept-own-invitation")
            return .ownInvitation
        }
        guestSharing.opened(invitation, metadata: metadata, id: id)
        return .openedGuestInvitation(id: id)
    }

    private func refuseUnknownZone(_ zoneName: String) -> AcceptRouteOutcome {
        refuseInvitation(
            message: String(localized: "This invitation link can't be opened by Moments."),
            logEvent: "accept-unknown-zone-refused",
            diagnosticCode: "Sharing/unknownInvitationZone"
        )
        return .refusedUnknownZone(zoneName: zoneName)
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
        await guestMatch?.value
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
            if settingsStore == nil { await refreshAccountAfterAccept() }
            guard let account = accounts?.currentAccountID, let store = settingsStore else {
                let why: any Error = phase == .signedOut ? CKError(.notAuthenticated) : SharingError.notReady
                throw why
            }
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
            try await acceptCloudShare()
            await refreshAccountAfterAccept()
            guard let store = settingsStore, let accounts else {
                joinProblem = .notReady
                joining = .failed(lastError)
                return .failedPartnerShare
            }
            let newZoneOwner = invitation.zoneOwnerName
            let newSharingSince = invitation.sharingSince
            await resetStaleParticipantStateIfNeeded(
                store: store,
                newZoneOwnerName: newZoneOwner,
                newSharingSince: newSharingSince
            )
            settings.role = .participant
            settings.zoneOwnerName = newZoneOwner
            settings.partnerAccountID = invitation.ownerAccountID
            settings.sharingSince = newSharingSince
            try store.saveSettings(settings)
            self.accounts = SyncAccountMap(currentAccountID: accounts.currentAccountID, partnerAccountID: settings.partnerAccountID)
            phase = .shared(isOwner: false)
            try await rebuildAndSync(store.folder)
            joining = nil
            return .acceptedPartnerShare
        } catch {
            noteFailure(error)
            joinProblem = PeopleSharingProblem(error)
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

    // MARK: Sharing with more people (behind GuestSharingFlag)

    /// Everyone shared with, for the pages.
    var peopleSharing: any PeopleSharing {
        #if DEBUG
        if let testPeopleSharing { return testPeopleSharing }
        #endif
        return guestSharing
    }
    #if DEBUG
    /// Made-up people, in a copy that has no iCloud.
    var testPeopleSharing: FakePeopleSharing?
    #endif

    /// The person in `moments-shared`. When they joined is not kept, so
    /// `since` is when that share was made.
    var firstPerson: SharedPerson? {
        guard let role = settings.role else { return nil }
        let isOwner: Bool = role == .owner
        // Known by name and no longer in: they left. Unless a link was sent
        // into the same share since, from another device or an older page:
        // that one waits, and is nobody's yet.
        let isWaiting: Bool = isOwner && phase == .invited
        let hasLeft: Bool = isWaiting && settings.partnerAccountID != nil && !firstLinkWaits
        let state: SharedPerson.State = isExiting ? .closing : hasLeft ? .left : phase == .invited ? .waiting : .joined
        return SharedPerson(
            id: .first, state: state, isMine: isOwner,
            accountID: isOwner ? (isWaiting && !hasLeft ? nil : settings.partnerAccountID) : settings.partnerAccountID ?? settings.zoneOwnerName,
            tripIDs: isOwner ? sharedTripIDs : syncedSharedTripIDs,
            since: settings.sharingSince, sync: SharedPerson.Sync(sync)
        )
    }

    /// Nobody is in `moments-shared`, on either side, and nobody is being invited.
    var mayInviteFirstPerson: Bool { phase == .notShared && settings.role == nil && !isInviting }

    /// The ledgers travel in the own zone, so there is nobody else without it.
    var canShareWithMorePeople: Bool { ownZoneKey != nil && !isExiting && joining != .inProgress }

    private var effectiveGuestSharingEnabled: Bool {
        #if DEBUG
        if let testGuestSharingEnabled { return testGuestSharingEnabled }
        #endif
        return GuestSharingFlag.isEnabled()
    }

    private func guestAccount() -> GuestInvitations.Account? {
        guard !lockedForAccountSwitch, let modelContainer else { return nil }
        let inUse: (id: String, folder: URL)? = accounts.flatMap { (accounts: SyncAccountMap) -> (id: String, folder: URL)? in
            settingsStore.map { (accounts.currentAccountID, $0.folder) }
        }
        guard let current = inUse ?? loadedAccount else { return nil }
        let guestCloud: any GuestZoneCloud
        #if DEBUG
        if let override = testGuestCloud { guestCloud = override }
        else if let cloud { guestCloud = LiveGuestZoneCloud(container: cloud) }
        else { return nil }
        #else
        guard let cloud else { return nil }
        guestCloud = LiveGuestZoneCloud(container: cloud)
        #endif
        var account = GuestInvitations.Account(
            accountID: current.id, folder: current.folder,
            cloud: guestCloud, ledgers: StoredGuestLedgers(container: modelContainer),
            register: { [weak self] (id: String) in await self?.registerGuestZone(id) },
            ledgerChanged: { [weak self] (id: String) in self?.guestLedgerChanged(id) },
            isFirst: { [weak self] (account: String) async throws -> Bool in
                try await self?.isFirstPerson(account) ?? false
            },
            addToFirst: { [weak self] (scope: OwnerSharingScopeLedger) throws in try self?.shareWithFirstPerson(scope) }
        )
        account.stopSyncing = { [weak self] (id: String) in await self?.unregisterGuestZone(id) }
        account.stopSyncingHost = { [weak self] (id: String, host: GuestZoneIndex.Host) in await self?.unregisterHostZone(id, host) }
        account.syncHost = { [weak self] (id: String) in await self?.registerHostZone(id) }
        account.holdSends = { [weak self] (id: String, isHeld: Bool) in
            await self?.privateEngine?.holdGuestZone(zoneID: LiveGuestZoneCloud.zoneID(id), isHeld)
        }
        account.wasReadWhileHeld = { [weak self] (id: String) async -> Bool in
            await self?.privateEngine?.wasReadWhileHeld(zoneID: LiveGuestZoneCloud.zoneID(id)) ?? false
        }
        account.readAgain = { [weak self] (tries: Int) in self?.readGuestZonesAgain(tries: tries) }
        account.first = { [weak self] () -> (accountID: String, since: Date)? in
            guard let first = self?.firstPerson, first.isMine, first.state == .joined,
                  let account = first.accountID, let since = first.since else { return nil }
            return (account, since)
        }
        return account
    }

    func isThisPerson(_ account: String?) -> Bool { account != nil && account == accounts?.currentAccountID }

    /// Asks iCloud: what is known here may be from before they left.
    private func isFirstPerson(_ account: String) async throws -> Bool {
        guard let first = firstPerson, first.isMine, first.state != .closing else { return false }
        let zoneID = CKRecordZone.ID(zoneName: Self.zoneName, ownerName: CKCurrentUserDefaultName)
        #if DEBUG
        if let testIsFirstPerson { return try await testIsFirstPerson(account) }
        #endif
        guard let cloud else { throw PeopleSharingProblem.notReady }
        let share: CKShare? = try await fetchZoneWideShare(in: cloud.privateCloudDatabase, zoneID: zoneID)
        return share?.participants.contains { (participant: CKShare.Participant) -> Bool in
            participant.role != .owner && participant.acceptanceStatus == .accepted
                && participant.userIdentity.userRecordID?.recordName == account
        } ?? false
    }

    private func shareWithFirstPerson(_ scope: OwnerSharingScopeLedger) throws {
        guard let first = firstPerson, first.isMine, first.state != .closing, let store = settingsStore else {
            throw PeopleSharingProblem.changed
        }
        guard recordOwnerSharingScope(tripIDs: [], shared: true, joining: scope), let container = modelContainer,
              let ledger = CrossDeviceSyncKeys.loadOwnerSharingScope(in: ModelContext(container)) else {
            throw PeopleSharingProblem.notReady
        }
        let changed: [String] = scope.entries.keys.sorted().filter { (tripID: String) -> Bool in
            ledger.sharedTripIDs.contains(tripID) != sharedTripIDs.contains(tripID)
        }
        guard !changed.isEmpty else { return }
        for tripID in changed {
            let isShared: Bool = ledger.sharedTripIDs.contains(tripID)
            settings.scope = isShared ? settings.scope.adding(tripID: tripID) : settings.scope.removing(tripID: tripID)
            if phonePushOnly {
                if isShared { pendingPhoneShareTrips.insert(tripID) } else { pendingPhoneShareTrips.remove(tripID) }
            }
        }
        if case .selectedTrips(let ids) = settings.scope { sharedTripIDs = ids }
        try? store.saveSettings(settings)
        scheduleSync(after: 0)
    }

    /// One at a time, and never in the way of a sync that is due sooner.
    private func readGuestZonesAgain(tries: Int) {
        guard guestReread == nil else { return }
        let seconds: Double = tries == 0 ? 0 : min(60 * pow(2, Double(min(tries, 6) - 1)), 1800)
        guestReread = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            self?.guestReread = nil
            self?.scheduleSync(after: 0, readZone: true)
        }
    }

    /// Takes this person into somebody's zone, in iCloud alone.
    func acceptGuestShare(_ metadata: CKShare.Metadata?) async throws {
        #if DEBUG
        if let testAcceptGuestShare { return try await testAcceptGuestShare() }
        #endif
        guard let cloud, let metadata else { throw PeopleSharingProblem.notReady }
        _ = try await cloud.accept(metadata)
    }

    // MARK: Guest zones in the two engines

    /// Whose guest this person is or was, and in which zones they are now.
    /// The board is made from it, before either engine starts.
    private struct GuestPlan: Equatable {
        var hosts: Set<String>
        var zones: Set<CKRecordZone.ID>
    }

    private static func hostZoneID(_ id: String, _ host: GuestZoneIndex.Host) -> CKRecordZone.ID {
        CKRecordZone.ID(zoneName: GuestZone.zoneName(for: id), ownerName: host.zoneOwnerName)
    }

    /// Nil while there is nobody beyond `moments-shared`: nothing changes then.
    /// Once there was somebody it is never nil again, also with the flag off:
    /// what they made may still be in the library.
    private func currentGuestPlan() -> GuestPlan? {
        guard let account = guestAccount(), let modelContainer else { return nil }
        // Whose guest this person is can't be read now: `moments-shared`
        // waits for a zone that never answers, until it can.
        let unknown = CKRecordZone.ID(zoneName: GuestZone.zonePrefix + "unknown", ownerName: "unknown")
        guard let index = try? GuestZoneIndex.load(accountFolder: account.folder) else {
            return GuestPlan(hosts: [], zones: [unknown])
        }
        let hosts: Set<String> = index.everyHost
        guard index.nameless.isEmpty else { return GuestPlan(hosts: hosts, zones: [unknown]) }
        let isNeeded: Bool = !hosts.isEmpty || (ownZoneKey != nil && effectiveGuestSharingEnabled)
            || !CrossDeviceSyncKeys.allGuestLedgers(from: modelContainer).isEmpty
        guard isNeeded else { return nil }
        // One that ended tells its chapters from its folder, and is waited
        // for as well while that can't be read.
        let awaited = index.hosts.filter { (entry: (key: String, value: GuestZoneIndex.Host)) -> Bool in
            entry.value.endedAt == nil || (try? entry.value.chapters(id: entry.key, accountFolder: account.folder)) == nil
        }
        let zones: [CKRecordZone.ID] = awaited.map { Self.hostZoneID($0.key, $0.value) }
        return GuestPlan(hosts: hosts, zones: Set(zones))
    }

    private func prepareGuestBoard(folder: URL) {
        let plan = currentGuestPlan()
        guestPlan = plan
        guestBoard = plan.map { (plan: GuestPlan) -> GuestBoard in makeGuestBoard(plan, folder: folder) }
        zoneHolds = OSAllocatedUnfairLock(initialState: [:])
        guestSharing.enginesChanged()
    }

    private func makeGuestBoard(_ plan: GuestPlan, folder: URL) -> GuestBoard {
        let board = GuestBoard(hosts: plan.hosts, zones: plan.zones)
        // Chapters of a zone that ended, or was left, may still be in the library.
        let kept = CKRecordZone.ID(zoneName: GuestZone.zonePrefix + "kept", ownerName: "kept")
        for (id, host) in (try? GuestZoneIndex.load(accountFolder: folder))?.hosts ?? [:] {
            if let trips = try? host.chapters(id: id, accountFolder: folder) { board.note(trips, from: kept) }
        }
        return board
    }

    /// The state folders of the guest zones on this device, on either side.
    private func guestFolders() throws -> [URL] {
        guard let folder = settingsStore?.folder else { return [] }
        let guests: URL = GuestZoneIndex.fileURL(accountFolder: folder).deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: guests.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: guests, includingPropertiesForKeys: nil)
            .filter { (folder: URL) -> Bool in
                let name: String = folder.lastPathComponent
                return name.hasPrefix("with-") || name.hasPrefix("from-")
            }
            .map { $0.appendingPathComponent("engine", isDirectory: true) }
    }

    /// Also when it can't be told.
    private var hasGuestFolders: Bool { (try? guestFolders())?.isEmpty != true }

    /// Before everything received leaves the library: guest zones that still
    /// knew those records would take it for deletions made here, and delete
    /// them for everybody. Without what they knew, they are read whole again.
    /// False when one could not be cleared: nothing may leave the library then.
    private func readGuestZonesAnew() -> Bool {
        do {
            let folders: [URL] = try guestFolders()
            if !folders.isEmpty, let account = settingsStore?.folder { try GuestZoneIndex.keepChapters(accountFolder: account) }
            for folder in folders { try SyncStateStore(folder: folder).reset() }
            return true
        } catch {
            noteFailure(error)
            return false
        }
    }

    /// The zones this person is a guest in, for the shared database. On the
    /// iPhone with its own writer: as a Mac's, a zone would take what is
    /// missing there for deleted.
    private func hostRegistrations(folder: URL) -> [CloudSyncEngine.ZoneRegistration] {
        guard let index = try? GuestZoneIndex.load(accountFolder: folder) else { return [] }
        return index.hosts.filter { $0.value.endedAt == nil }.sorted { $0.key < $1.key }
            .compactMap { (id: String, host: GuestZoneIndex.Host) -> CloudSyncEngine.ZoneRegistration? in
                usable(CloudSyncEngine.ZoneRegistration(
                    kind: .guest(id: id), zoneID: Self.hostZoneID(id, host),
                    stateFolder: GuestZone.engineFolder(accountFolder: folder, id: id, owned: false),
                    phonePushOnly: phonePushOnly
                ))
            }
    }

    /// One person's folder must not keep the whole engine from starting.
    private func usable(_ registration: CloudSyncEngine.ZoneRegistration) -> CloudSyncEngine.ZoneRegistration? {
        do { _ = try SyncStateStore(folder: registration.stateFolder) } catch {
            MomentsLog.error(.sharing, "guest-folder-not-usable", error: error)
            return nil
        }
        return registration
    }

    var ownZoneWasRead: Bool { guestBoard?.ownZoneAnswer == .readToItsEnd }

    /// It was read, or iCloud said that there is none: either way every
    /// ledger that reached iCloud is here.
    var knowsOwnZone: Bool { guestBoard.map { (board: GuestBoard) -> Bool in board.ownZoneAnswer != .notRead } ?? false }

    var mayHaveMorePeople: Bool { effectiveGuestSharingEnabled || currentGuestPlan() != nil }

    /// Brings the engines in line with the zones there are now: joined, ended
    /// or found here or on another device. One at a time.
    func matchGuestZones(restarting: Bool = false) async {
        let previous = guestMatch
        let match = Task { @MainActor [weak self] in
            await previous?.value
            await self?.matchGuestZonesNow(restarting: restarting)
        }
        guestMatch = match
        await match.value
    }

    /// One step changes the engines at a time. This one never waits for
    /// another, which may be waiting for it: it comes after.
    private func matchGuestZonesNow(restarting: Bool) async {
        guard !accountCheckQueue.isPaused, runningAccountCheck == nil, accountChangeTeardownTask == nil,
              !isMakingShareEngines, !isExiting, joining != .inProgress else {
            owedGuestMatch = (true, restarting || owedGuestMatch.restarts)
            return
        }
        guard ownZoneKey != nil, let folder = settingsStore?.folder else { return }
        if restarting || currentGuestPlan() != guestPlan {
            // Held until the engines are there; the other steps wait for it.
            accountCheckQueue.pause()
            defer { resumeAccountChecks() }
            do { try await rebuildEngines(folder: folder) } catch {
                MomentsLog.error(.sharing, "guest-engines-not-made", error: error)
            }
            return
        }
        guard let engine = privateEngine else { return }
        var hasNew = false
        for registration in guestRegistrations() {
            do {
                if try await engine.registerGuestSlot(registration) { hasNew = true }
            } catch {
                MomentsLog.error(.sharing, "guest-slot-not-registered", error: error)
            }
        }
        guard hasNew else { return }
        await noteNewGuestZone(in: engine)
        scheduleSync(after: 0)
    }

    /// A running engine took up one more zone: voices are fetched from it too.
    private func noteNewGuestZone(in engine: CloudSyncEngine) async {
        guard privateEngine === engine else { return }
        #if DEBUG
        testNewGuestZonesNoted += 1
        #endif
        if let cloud { await syncOnDemandMediaStoreConfiguration(cloud: cloud) }
    }

    private func resumeGuestMatch() {
        guard owedGuestMatch.isOwed, !isMakingShareEngines, !accountCheckQueue.isPaused, runningAccountCheck == nil else { return }
        let restarts: Bool = owedGuestMatch.restarts
        owedGuestMatch = (false, false)
        Task { [weak self] in await self?.matchGuestZones(restarting: restarts) }
    }

    /// Before either engine starts: what each may ask the other, and who hears
    /// of the guest zones.
    private func wireGuestZones(of engine: CloudSyncEngine) async {
        guard let guestBoard else { return }
        await engine.setGuestBoard(guestBoard)
        let holds = zoneHolds
        await engine.setExternalZoneHoldByZoneID { zoneID, key in
            holds.withLock { zones in zones.contains { $0.key != zoneID && $0.value.contains(key) } }
        }
        await engine.setZoneMembershipByZoneHandler { [weak self, weak engine] zoneID, kind, keys in
            switch kind {
            case .own, .partnerShared:
                holds.withLock { $0[zoneID] = keys }
            case .guest(let id):
                let person: SharedPerson.ID = Self.person(id, in: zoneID)
                let trips: Set<String> = Set(keys.lazy.filter { $0.type == .trip }.map(\.id))
                Task { @MainActor in
                    guard let self, let engine, self.isRunning(engine) else { return }
                    self.guestSharing.note(trips: trips, for: person)
                }
            case .ownPreviews, .circle:
                break
            }
        }
        await engine.setZoneStatusHandler { [weak self, weak engine] zoneID, kind, status in
            guard case .guest(let id) = kind else { return }
            let person: SharedPerson.ID = Self.person(id, in: zoneID)
            Task { @MainActor in
                guard let self, let engine, self.isRunning(engine) else { return }
                self.guestSharing.note(status: status, for: person)
            }
        }
        await engine.setGuestZoneHandler { [weak self, weak engine] zoneID, event in
            guard let id = GuestZone.id(fromZoneName: zoneID.zoneName) else { return }
            let person: SharedPerson.ID = Self.person(id, in: zoneID)
            Task { @MainActor in
                guard let self, let engine, self.isRunning(engine) else { return }
                await self.guestSharing.happened(event, to: person)
            }
        }
    }

    private nonisolated static func person(_ id: String, in zoneID: CKRecordZone.ID) -> SharedPerson.ID {
        zoneID.ownerName == CKCurrentUserDefaultName ? .guest(id) : .host(id)
    }

    private func isRunning(_ engine: CloudSyncEngine) -> Bool { privateEngine === engine || sharedEngine === engine }

    private func guestRegistration(_ id: String, folder: URL) -> CloudSyncEngine.ZoneRegistration {
        CloudSyncEngine.ZoneRegistration(
            kind: .guest(id: id), zoneID: LiveGuestZoneCloud.zoneID(id),
            stateFolder: GuestZone.engineFolder(accountFolder: folder, id: id, owned: true),
            phonePushOnly: phonePushOnly, isOwner: true
        )
    }

    /// This person's own guest zones that are there to sync, also while the
    /// flag is off.
    private func guestRegistrations() -> [CloudSyncEngine.ZoneRegistration] {
        guard let account = guestAccount() else { return [] }
        do {
            let ids: [String] = try GuestInvitations.openZones(in: account).keys.filter { (id: String) -> Bool in
                GuestZone.id(fromZoneName: GuestZone.zoneName(for: id)) != nil
            }
            return ids.sorted().compactMap { (id: String) -> CloudSyncEngine.ZoneRegistration? in
                usable(guestRegistration(id, folder: account.folder))
            }
        } catch {
            MomentsLog.error(.sharing, "guest-zones-not-read", error: error)
            return []
        }
    }

    private func registerGuestZone(_ id: String) async {
        // Engines being built anew find the zone by its ledger.
        guard ownZoneKey != nil, let engine = privateEngine, let folder = settingsStore?.folder else { return }
        do {
            if try await engine.registerGuestSlot(guestRegistration(id, folder: folder)) { await noteNewGuestZone(in: engine) }
        } catch {
            MomentsLog.error(.sharing, "guest-slot-not-registered", error: error)
        }
        scheduleSync(after: 0)
    }

    /// This zone alone; its folder keeps the queue and how far it got.
    private func unregisterGuestZone(_ id: String) async {
        // One that is running may still add this zone from its older list.
        await guestMatch?.value
        guard let engine = privateEngine else { return }
        do { try await engine.unregisterGuestSlot(zoneID: LiveGuestZoneCloud.zoneID(id)) } catch {
            MomentsLog.error(.sharing, "guest-slot-not-unregistered", error: error)
        }
    }

    /// The same for a zone this person is a guest in.
    private func unregisterHostZone(_ id: String, _ host: GuestZoneIndex.Host) async {
        await guestMatch?.value
        do { try await sharedEngine?.unregisterGuestSlot(zoneID: Self.hostZoneID(id, host)) } catch {
            MomentsLog.error(.sharing, "guest-slot-not-unregistered", error: error)
        }
    }

    private func registerHostZone(_ id: String) async {
        // Engines being built anew find the zone in the index.
        guard ownZoneKey != nil, let engine = sharedEngine, let folder = settingsStore?.folder else { return }
        for registration in hostRegistrations(folder: folder) where GuestZone.id(fromZoneName: registration.zoneID.zoneName) == id {
            do { try await engine.registerGuestSlot(registration) } catch {
                MomentsLog.error(.sharing, "guest-slot-not-registered", error: error)
            }
        }
        scheduleSync(after: 0, readZone: true)
    }

    // MARK: Leaving, with or without sending first

    /// The iPhone has no writer for these zones yet: what is written there
    /// goes to the own zone, and whether a Mac passed it on is not known.
    func unsentChanges(toHost id: String) async -> Int? {
        guard !phonePushOnly, let zoneID = hostZoneID(of: id) else { return nil }
        // Sends held during the comparison are due again.
        defer { scheduleSync(after: 2) }
        return await countedUnsent(in: zoneID)
    }

    private func countedUnsent(in zoneID: CKRecordZone.ID) async -> Int? {
        if let count = await unsentCount(in: zoneID) { return count }
        // Not read since the start, or in the middle of a read.
        await syncAndWait(readZone: true)
        return await unsentCount(in: zoneID)
    }

    /// Sends what waits for this zone; as ``leave(sendingFirst:)`` does for
    /// today's. Returns what is left, nil when that can't be told.
    func sendToHost(_ id: String) async -> Int? {
        guard !phonePushOnly, let zoneID = hostZoneID(of: id) else { return nil }
        // Queues the edits of the last moments: only what is queued is let go.
        guard await countedUnsent(in: zoneID) != nil else { return nil }
        await sharedEngine?.tryNow()
        await sharedEngine?.finishWords(zoneID: zoneID)
        await syncAndWait()
        return await unsentCount(in: zoneID)
    }

    private func hostZoneID(of id: String) -> CKRecordZone.ID? {
        guard let folder = settingsStore?.folder,
              let host = try? GuestZoneIndex.load(accountFolder: folder).hosts[id], host.endedAt == nil else { return nil }
        return Self.hostZoneID(id, host)
    }

    /// Compares the library with the zone first. The changes noted since the
    /// last pass stay noted, as the other engine needs them too.
    private func unsentCount(in zoneID: CKRecordZone.ID) async -> Int? {
        guard let engine = sharedEngine else { return nil }
        reconcilesInFlight += 1
        await engine.owesComparison(zoneID: zoneID)
        await engine.reconcile(sharingScope: nil, localChanges: unsyncedChanges)
        reconcilesInFlight -= 1
        await reconcilesFinished()
        return await engine.unsentCount(zoneID: zoneID)
    }

    /// Today's way of leaving `moments-shared`, answered as the pages ask.
    func leaveFirstPerson(sendingFirst: Bool) async throws {
        guard settings.role == .participant, settings.zoneOwnerName != nil else { throw PeopleSharingProblem.changed }
        guard !isExiting else { throw PeopleSharingProblem.notReady }
        await leave(sendingFirst: sendingFirst)
        try throwExitProblem()
    }

    /// Whether somebody opened the link into `moments-shared` by now.
    func firstPersonIsIn() async throws -> Bool {
        do {
            let share: CKShare? = try await whileSharingStaysAsItIs { try await self.ownerShare() }
            return share?.participants.contains { (participant: CKShare.Participant) -> Bool in
                participant.role != .owner && participant.acceptanceStatus == .accepted
            } ?? false
        } catch { throw PeopleSharingProblem(error) }
    }

    /// Today's way of ending `moments-shared`, answered as the pages ask.
    func stopSharingWithFirstPerson() async throws {
        guard settings.role == .owner else { throw PeopleSharingProblem.changed }
        guard !isExiting else { throw PeopleSharingProblem.notReady }
        await stopSharing()
        try throwExitProblem()
    }

    /// The problem is told once, here.
    private func throwExitProblem() throws {
        guard let exitProblem else { return }
        clearExitProblem()
        switch exitProblem {
        case .offline: throw PeopleSharingProblem.offline
        case .refused: throw PeopleSharingProblem.refused
        case .unsent(let count): throw PeopleSharingProblem.unsent(count)
        }
    }

    private func guestLedgerChanged(_ id: String) {
        guestSharing.reload()
        if phonePushOnly {
            let record: String = CrossDeviceSyncKeys.syncedDecisionRecordID(forKey: GuestZone.decisionKey(for: id))
            notePhoneSave(saved: [SyncRecordKey(.peopleGroup, record)], deleted: [])
        }
        let engine = privateEngine
        Task { [weak self] in
            // What is shared is worked out from the new ledger first.
            await engine?.refreshGuestSlots()
            self?.scheduleSync(after: 0)
        }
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
        return CircleSharingContext(
            modelContainer: modelContainer, accountFolder: store.folder,
            currentAccountID: accounts.currentAccountID, phonePushOnly: phonePushOnly, cloud: circleCloud,
            registerSlot: { [weak self] registration, isSharedDatabase in
                guard let self else { throw CircleSharingError.notReady }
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
                if let priv = self.privateEngine {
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
            notePhoneSave: { [weak self] saved, deleted in self?.notePhoneSave(saved: saved, deleted: deleted) }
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
        diagnosticCode: String
    ) {
        if exitProblem == nil {
            lastError = message
            lastErrorCode = diagnosticCode
            lastErrorFromAccountCheck = false
            #if DEBUG
            labLastFailure = nil
            #endif
        }
        joining = .failed(message)
        MomentsLog.notice(.sharing, logEvent)
    }

    /// The person closed the notice that joining failed.
    func dismissJoinFailure() {
        if case .failed? = joining { joining = nil }
    }

    /// Opens the same invitation again after joining failed; with more
    /// people that asks again, as it may have been put aside meanwhile.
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
        await guestMatch?.value
        clearExitProblem()
        let zoneID = CKRecordZone.ID(zoneName: Self.zoneName, ownerName: owner)
        let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID)
        var refusal: (any Error)?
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
            stopSyncing: { () async -> Void in await self.sharedEngine?.stop() },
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
        await forgetSyncing(removingReceived: settings.role == .participant)
    }

    /// Tears down and clears any stale participant sync state and previously
    /// received partner records when accepting a new share (for example, after
    /// the owner ended and recreated a share while this device was offline).
    /// Re-opening the same active share invitation is a no-op.
    func resetStaleParticipantStateIfNeeded(
        store: SyncStateStore,
        newZoneOwnerName: String,
        newSharingSince: Date?
    ) async {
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

        if let oldShared = sharedEngine {
            sharedEngine = nil
            engineContextIDs.remove(oldShared.contextID)
            zoneMembership.withLock { $0.removeValue(forKey: .shared) }
            await oldShared.stop()
            await settleReconcile()
            if effectiveDailyCirclesEnabled || hasGuestFolders {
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
        try? SyncStateStore(folder: SyncStateStore.engineFolder(accountFolder: store.folder, role: .participant)).reset()
        var mayRemove = true
        if hasGuestFolders {
            // This person's own guest zones run in the other engine; the
            // caller makes both anew.
            let oldPrivate = privateEngine
            privateEngine = nil
            if let oldPrivate { engineContextIDs.remove(oldPrivate.contextID) }
            await oldPrivate?.stop()
            await settleReconcile()
            mayRemove = readGuestZonesAnew()
        }
        sync = CloudSyncEngine.Status()
        syncedSharedTripIDs = []
        partnerJoinedAt = nil
        let clearedPartnerState = clearPartnerStateOnShareExit(removingReceived: mayRemove) {
            MomentsLog.error(.sharing, "accept-clear-received-failed", error: $0)
        }
        queueClearedPartnerStateSync(clearedPartnerState)
        invalidateTranslationsForReset()
        if effectiveSyncScaleEnabled {
            partnerTripsEpoch.withLock { $0 &+= 1 }
        }
    }

    /// Photos that came from the other person's share, the trips that held
    /// only them, and any orphaned partner/shared notes, comments, group
    /// memberships, and face rows belonging solely to the removed records.
    /// Own-zone synced photos (`isOwnPhoto == true`) are preserved.
    private func removeReceivedRecords() throws {
        #if DEBUG
        if let override = testRemoveReceivedOverride {
            try override()
            return
        }
        #endif
        guard let modelContainer else { return }
        try Self.removeReceivedRecords(in: modelContainer)
    }

    static func removeReceivedRecords(
        in modelContainer: ModelContainer,
        previews: SharedPreviewFiles? = SharedPreviewFiles.standard,
        voiceAudioRoot: URL? = VoiceAudioStore.shared.rootFolder,
        removeThumbnails: Bool = true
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

        var removedMemoryIDs = Set<String>()
        for item in removedItems {
            for memory in item.memories { removedMemoryIDs.insert(memory.id) }
        }
        let allMemories = try context.fetch(FetchDescriptor<Memory>())
        for memory in allMemories {
            if let mediaID = memory.mediaID, removedMediaIDs.contains(mediaID) {
                removedMemoryIDs.insert(memory.id)
                if memory.mediaItem == nil { context.delete(memory) }
            }
        }
        let survivingMemoryIDs = Set(allMemories.map(\.id)).subtracting(removedMemoryIDs)

        let allTrips = try context.fetch(FetchDescriptor<Trip>())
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
                context.delete(comment)
            }
        }

        var removedPhotoNoteIDs = Set<String>()
        for note in try context.fetch(FetchDescriptor<PhotoNote>()) {
            let orphanForRemoved = removedMediaIDs.contains(note.mediaID)
            let orphanPartner = !AuthorNames.isLocal(note.authorAccountID) && !survivingMediaIDs.contains(note.mediaID)
            if orphanForRemoved || orphanPartner {
                removedPhotoNoteIDs.insert(note.id)
                context.delete(note)
            }
        }

        for memory in try context.fetch(FetchDescriptor<CollectionMemory>()) {
            let fromRemovedNote = memory.sourceNoteID.map(removedPhotoNoteIDs.contains) == true
            let isPartner = !AuthorNames.isLocal(memory.authorAccountID)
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
                context.delete(memory)
            }
        }

        for note in try context.fetch(FetchDescriptor<PlaceNote>()) {
            let fromRemovedNote = note.sourceNoteID.map(removedPhotoNoteIDs.contains) == true
            let orphanPartner = !AuthorNames.isLocal(note.authorAccountID) && !survivingPlaceKeys.contains(note.placeKey)
            if fromRemovedNote || orphanPartner {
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

        // V14 voice memories (18th table): remove partner-authored rows and
        // orphans on removed photos, delete their cached .m4a files, and keep
        // 100% of this person's own surviving voice rows and Own/ audio files.
        var removedVoiceIDs: [String] = []
        for voice in try context.fetch(FetchDescriptor<VoiceMemory>()) {
            if !AuthorNames.isLocal(voice.authorAccountID) || removedMediaIDs.contains(voice.mediaID) {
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

        try context.save()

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
        let oldPrivate = privateEngine
        let oldShared = sharedEngine
        privateEngine = nil
        sharedEngine = nil
        engineContextIDs.removeAll()
        zoneMembership.withLock { $0.removeAll() }
        ownZoneDrops.withLock { $0.removeAll() }
        await oldShared?.stop()
        await oldPrivate?.stop()
        await settleReconcile()
    }

    /// Rebuilds the per-database `CloudSyncEngine` instances cleanly, always
    /// stopping any prior engine first so each `CKDatabase` never hosts more
    /// than one `CKSyncEngine`.
    private func rebuildEngines(folder: URL) async throws {
        guard !lockedForAccountSwitch else { return }
        #if DEBUG
        if let testOnRebuildEngines {
            try await testOnRebuildEngines(folder)
            return
        }
        #endif
        guard let cloud, let modelContainer, let accounts else { return }
        if ownZoneKey == nil {
            do {
                let resolution = try await OwnZoneKeychain.resolveKey(
                    accountID: accounts.currentAccountID,
                    remoteZoneHasKeyedRecords: { [cloud, ownZoneID] in
                        await Self.hasExistingOwnZoneKeyedRecords(in: cloud.privateCloudDatabase, zoneID: ownZoneID)
                    }
                )
                switch resolution {
                case .key(let key):
                    ownZoneKey = key
                case .awaitingKeychainSync:
                    MomentsLog.notice(.sharing, "own-zone-keychain-awaiting-sync")
                    ownZoneKey = nil
                }
            } catch {
                MomentsLog.error(.sharing, "own-zone-keychain-failed", error: error)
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
            ownPreviewTransport = transport
            #if os(macOS)
            ThumbnailCache.shared.retryMissingSyncedPreviews()
            #endif
        } else {
            ownPreviewTransport = nil
            ownSync = CloudSyncEngine.Status()
        }

        await stopEnginesPreservingDiskState()
        guard !lockedForAccountSwitch else {
            ownZoneKey = nil
            ownPreviewTransport = nil
            return
        }

        // Another step may have made engines while these were stopping; then
        // the next time. The iPhone has no writer for others' zones yet.
        if privateEngine == nil, sharedEngine == nil {
            guestSharing.clearEnded(in: modelContainer, previews: previews, withHosts: !phonePushOnly)
        }

        // Before the engines: `moments-shared` must know who else there is.
        prepareGuestBoard(folder: folder)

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
                    inboxGate: inboxGate
                )
            )
        }

        if effectiveDailyCirclesEnabled {
            let circles = persistedCircleRegistrations(folder: folder)
            privateZones.append(contentsOf: circles.privateZones)
            sharedZones.append(contentsOf: circles.sharedZones)
        }
        // They wait for the own zone, so without it they could do nothing.
        let hostZones: [CloudSyncEngine.ZoneRegistration] = ownZoneKey == nil ? [] : hostRegistrations(folder: folder)
        sharedZones.append(contentsOf: hostZones)
        if ownZoneKey != nil { privateZones.append(contentsOf: guestRegistrations()) }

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
        let runsBothZones = ownZoneKey != nil && newPrivate != nil && newShared != nil
        let asksOwnZone: Bool = !hostZones.isEmpty || (isPartnerRole && OwnZonePlaceFlag.isEnabled())
        placeBoard = runsBothZones && asksOwnZone ? PlaceBoard() : nil
        invalidateInboxVerification()
        requestInboxVerification()
        self.engineContextIDs = Set([newPrivate?.contextID, newShared?.contextID].compactMap { $0 })
        if settings.role == .participant { filmMembershipReady = false }
        await syncOnDemandMediaStoreConfiguration(cloud: cloud)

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
            // A new transport comes only with new engines.
            if let transport = ownPreviewTransport {
                await eng.setOwnPreviewFetch { (mediaID: String) async -> Data? in await transport.fetchPreviewData(mediaID: mediaID) }
            }
            await wireGuestZones(of: eng)
            await eng.setZoneMembershipHandler { space, keys in membership.withLock { $0[space] = keys } }
        }
    }

    private func wireAndStartEngine(_ eng: CloudSyncEngine, isSharedDB: Bool, startLive: Bool, on board: PlaceBoard?) async {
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
            Task { @MainActor in await self?.shareEnded() }
        }
        let circleZoneEnded: @Sendable (String, CKRecordZone.ID) -> Void = { [weak self] circleID, zoneID in
            Task { @MainActor in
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
            Task { @MainActor in self?.scheduleSync(after: 2) }
        }
        let completed: @Sendable (Bool) -> Void = { [weak self] broughtShare in
            Task { @MainActor in await self?.fetchCompleted(broughtShare: broughtShare) }
        }
        let confirmShare: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in await self?.confirmShareAfterRestore() }
        }
        let retry: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.scheduleSync(after: 0, readZone: true) }
        }
        let ownZoneRecreated: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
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
                await eng.setPhoneRemovalIDs { removals.withLock { $0 } }
            }
            await eng.setOwnerSharedTripsFetchedHandler { [weak self] trips in
                Task { @MainActor [weak self] in _ = self?.adoptRemoteOwnerSharedTrips(trips) }
            }
            let clock = ownerScopeClock
            await eng.setOwnerSharingScopeChangedHandler { [weak self] in
                clock.withLock { $0.version &+= 1; $0.undelivered += 1 }
                Task { @MainActor [weak self] in
                    let changed = self?.reloadOwnerSharingScopeFromStore() == true
                    clock.withLock { $0.undelivered -= 1 }
                    guard let self else { return }
                    if changed || (!self.phonePushOnly && self.settings.role == .owner) {
                        self.scheduleSync(after: 0)
                    }
                }
            }
        }
        await eng.setPartnerTripsEpochProvider(makePartnerTripsEpochProvider())
        if isSharedDB {
            await eng.setPartnerTripsChangedHandler(makePartnerTripsChangedHandler())
            await eng.setPartnerTripsUnsharedHandler { [weak self] unsharedTripIDs in
                Task { @MainActor [weak self] in self?.clearPrivateChapterNamesOnUnshare(unsharedTripIDs) }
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
        await VoiceAudioStore.shared.configure(
            ownBackend: ownZoneKey != nil ? CloudKitVoiceAudioBackend(database: cloud.privateCloudDatabase) : nil,
            ownZoneID: ownZoneKey != nil ? ownZoneID : nil,
            ownNameKey: ownZoneKey,
            sharedBackend: sharedDatabase.map { CloudKitVoiceAudioBackend(database: $0) },
            sharedZoneID: sharedZoneID,
            guestZones: guestVoiceZones(
                own: CloudKitVoiceAudioBackend(database: cloud.privateCloudDatabase),
                shared: CloudKitVoiceAudioBackend(database: cloud.sharedCloudDatabase)),
            isEnabled: makeVoiceMemoriesEnabledProvider()
        )
        NotificationCenter.default.post(name: .momentsSharedZoneBackendUpdated, object: nil)
    }

    /// The same zones the engines run. One that closed since is asked in vain.
    private func guestVoiceZones(
        own: any VoiceAudioCloudBackend, shared: any VoiceAudioCloudBackend
    ) -> [VoiceAudioStore.GuestVoiceZone] {
        guard ownZoneKey != nil, let folder = settingsStore?.folder else { return [] }
        let mine: [VoiceAudioStore.GuestVoiceZone] = guestRegistrations().map { (zone: CloudSyncEngine.ZoneRegistration) in
            VoiceAudioStore.GuestVoiceZone(backend: own, zoneID: zone.zoneID)
        }
        let theirs: [VoiceAudioStore.GuestVoiceZone] = hostRegistrations(folder: folder).map { (zone: CloudSyncEngine.ZoneRegistration) in
            VoiceAudioStore.GuestVoiceZone(backend: shared, zoneID: zone.zoneID)
        }
        return mine + theirs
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
                self?.invalidateInboxVerification()
                self?.requestAccountCheck(.fetchUserID)
            }
        }
    }

    private func engineAccountChanged(from source: CloudSyncEngine, forgotten: Bool) {
        guard privateEngine === source || sharedEngine === source else { return }
        invalidateInboxVerification()
        guard forgotten else {
            requestAccountCheck(.fetchUserID)
            return
        }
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
            // Engines made for guest zones just now belong to that account too.
            if let match = self?.guestMatch {
                await match.value
                await self?.stopEnginesPreservingDiskState()
                self?.ownZoneKey = nil
            }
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
                    if self.phase == .checking, self.accountProblem == .offline {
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
    /// ``scheduleSync(after:readZone:)``. Guests' pictures are not waited for:
    /// making them can take long, and a pass of their own sends them.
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
        guard !lockedForAccountSwitch else { return false }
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
            let pass = Task {
                await previous?.value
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
                // Who joined, what another device did, and tries that failed.
                Task { [weak self] in await self?.guestSharing.settle() }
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
                   output.didReconcileOwn,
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

extension CKShare {
    /// The people on the share, as the rules for its links read them.
    func planned(joinedBefore joined: [String]) -> [InvitationLinkPlan.Participant] {
        participants.map { (participant: CKShare.Participant) -> InvitationLinkPlan.Participant in
            // A device that never saw them join has only iCloud's word: a
            // place nobody took names no account (sharing lab, 2026-12-25).
            let identity: CKUserIdentity = participant.userIdentity
            let namesAnAccount: Bool = identity.lookupInfo != nil || identity.hasiCloudAccount
            return InvitationLinkPlan.Participant(
                id: participant.participantID,
                isOwner: participant.role == .owner,
                hasAccepted: participant.acceptanceStatus == .accepted,
                isWaiting: participant.acceptanceStatus == .pending,
                hasOneTimeLink: oneTimeLink(ofParticipant: participant.participantID) != nil,
                wasTaken: namesAnAccount || joined.contains(participant.participantID)
            )
        }
    }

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
        await guestMatch?.value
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
        guestSharing.forgetZones()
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
            where SyncWireNames.isCircleZoneName(zone.zoneID.zoneName) {
            do {
                _ = try await cloud.privateCloudDatabase.deleteRecordZone(withID: zone.zoneID)
            } catch let error as CKError where error.code == .zoneNotFound || error.code == .unknownItem {
                // Already gone.
            }
        }
        for zone in try await cloud.sharedCloudDatabase.allRecordZones()
            where zone.zoneID.zoneName == Self.zoneName || SyncWireNames.isCircleZoneName(zone.zoneID.zoneName) {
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
    func testPrepareGuestBoard(folder: URL) -> GuestBoard? {
        prepareGuestBoard(folder: folder)
        return guestBoard
    }
    func testSettleGuests() async { await guestSharing.settle() }
    func testGuestRegistrations(folder: URL) -> (own: [CKRecordZone.ID], hosts: [CKRecordZone.ID]) {
        (guestRegistrations().map(\.zoneID), hostRegistrations(folder: folder).map(\.zoneID))
    }
    func testGuestRegistrationsForThePhone(folder: URL) -> [Bool] {
        (guestRegistrations() + hostRegistrations(folder: folder)).map(\.phonePushOnly)
    }
    func testGuestVoiceZones(own: any VoiceAudioCloudBackend, shared: any VoiceAudioCloudBackend) -> [VoiceAudioStore.GuestVoiceZone] {
        guestVoiceZones(own: own, shared: shared)
    }
    func testClearEnded(previews: SharedPreviewFiles, withHosts: Bool) {
        guard let modelContainer else { return }
        guestSharing.clearEnded(in: modelContainer, previews: previews, withHosts: withHosts)
    }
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
