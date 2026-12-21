// high-risk: sharing: runs CloudKit's sync engine for each database across one or more zones
import CloudKit
import Foundation
import MomentsCore
import os
import SwiftData

/// A share record can arrive on the engine actor before the main actor hears
/// about it. Revoke permission there, including any verification still in flight.
final class InboxShareGate: Sendable {
    private struct State: Sendable {
        var revision = 0
        var verified: Verified?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    struct Verified: Sendable, Equatable {
        let generation: String
        let created: Date?
        let revision: Int
    }
    var verified: Verified? { state.withLock { $0.verified } }
    var generation: String? { verified?.generation }

    @discardableResult
    func invalidate() -> Int {
        state.withLock {
            $0.verified = nil
            $0.revision += 1
            return $0.revision
        }
    }

    func confirm(_ generation: String, revision: Int, created: Date? = nil) -> Bool {
        state.withLock {
            guard $0.revision == revision else { return false }
            $0.verified = Verified(generation: generation, created: created, revision: revision)
            return true
        }
    }
}

enum CloudSyncEngineError: Error, Equatable, Sendable {
    case emptyZones
    case duplicateZoneOrSpace
    case missingRecordNameKey(SyncSpace)
    case previewZoneNotAllowedInSyncEngine
    case invalidCircleZoneName(String)
}

private struct DirectReadApplyRetry: Error {}

#if DEBUG
/// Headless fake `CKSyncEngine` + `CKDatabase` boundary for end-to-end
/// `CloudSyncEngine` unit tests without live CloudKit.
protocol TestFakeCloudSyncBackend: AnyObject, Sendable {
    var pendingZoneSaves: [CKRecordZone.ID] { get }
    var pendingRecordSaves: [CKRecord.ID] { get }
    var pendingRecordDeletes: [CKRecord.ID] { get }
    func addPendingZoneSave(_ zoneID: CKRecordZone.ID)
    func removePendingZoneSaves(for zoneID: CKRecordZone.ID)
    func addPendingRecordChanges(saves: [CKRecord.ID], deletes: [CKRecord.ID])
    func removePendingRecordChanges(for zoneID: CKRecordZone.ID)
    func removePendingRecordChanges(_ ids: [CKRecord.ID])
    func directReadPage(
        zoneID: CKRecordZone.ID,
        desiredKeys: [CKRecord.FieldKey]?
    ) async throws -> (modifications: [CKRecord], presentIDs: [CKRecord.ID])
    func fetchRecords(ids: [CKRecord.ID]) async throws -> [CKRecord.ID: Result<CKRecord, Error>]
    func saveZones(_ zoneIDs: [CKRecordZone.ID]) async -> (saved: [CKRecordZone.ID], failed: [(CKRecordZone.ID, CKError)])
    func modifyRecords(saving: [CKRecord], deleting: [CKRecord.ID]) async -> (
        saved: [CKRecord],
        failedSaves: [(CKRecord, CKError)],
        deleted: [CKRecord.ID],
        failedDeletes: [(CKRecord.ID, CKError)]
    )
}
#endif

/// Runs a single `CKSyncEngine` for one `CKDatabase`, scheduling one or more
/// metadata zones (`moments-shared`, `moments-own`, and/or `moments-circle-*`)
/// keyed by `CKRecordZone.ID` and typed with `ZoneSlotKind`.
///
/// CloudKit allows at most one `CKSyncEngine` per `CKDatabase`. For the owner,
/// `moments-shared` and `moments-own` share `privateCloudDatabase` and run
/// inside one `CloudSyncEngine` with separate `ZoneSlot`s; for the partner,
/// `moments-shared` runs on `sharedCloudDatabase` and `moments-own` runs on
/// `privateCloudDatabase`. `moments-own-previews` is always passed in
/// `excludedZoneIDs` and excluded in `nextFetchChangesOptions` so
/// `CKSyncEngine` never bulk-downloads own-zone previews.
///
/// All work happens on this actor with its own `ModelContext`, so fetched
/// records are written off the main thread and each zone's coordinator is
/// never touched from two places at once.
actor CloudSyncEngine: CKSyncEngineDelegate {
    struct Status: Equatable, Sendable {
        var pendingCount = 0
        var lastSync: Date?
        /// What the Sharing page says went wrong, in the app's own words;
        /// nil while syncing works (``SyncTroubleState``).
        var trouble: SyncTrouble?
        /// The codes of the error behind `trouble` or `storageFull`, for
        /// diagnostics.
        var lastErrorCode: String?
        /// What CloudKit said of that error, for diagnostics, with paths,
        /// addresses and identifiers taken out
        /// (`DiagnosticSanitizer.errorMessages(of:)`); never shown on the
        /// page. maple chose to send these words (2026-12-08).
        var lastErrorMessage: String?
        var isSyncing = false
        /// iCloud refuses saves for lack of space; the changes wait on
        /// this Mac meanwhile.
        var storageFull = false
        /// The library was restored from a backup, and this Mac is going
        /// over the whole zone again with what the backup brought back
        /// (`SyncStateStore.forgetProgressAfterRestore`). Until it is done,
        /// nothing the zone has not shown this Mac is sent and nothing is
        /// taken out of the zone.
        var catchingUp = false
        /// The zone holds records in a newer sync format than this build
        /// reads (`SyncDeviceRegistry.needsUpdate`): nothing syncs until the
        /// app is updated, and what the person writes waits on this device.
        var needsUpdate = false
        /// This person's memories currently queued to upload, for unsent marks.
        var pendingMemoryIDs: Set<String> = []
        /// True when this zone had no saved `CKSyncEngine` state on disk at start
        /// and has not completed its first fetch yet (read-only derived from
        /// `SyncStateStore.engineState(for:)`).
        var isInitialFetch = false
    }

    /// Own-zone preview work discovered during a Mac reconcile pass, handed
    /// off to ``OwnPreviewTransport``.
    struct ReconcileOutput: Sendable {
        var didReconcileOwn = false
        /// True only when the own zone is caught up and has finished its
        /// initial fetch, so stray-preview deletion never wipes CloudKit
        /// previews from a freshly reset or mid-fetch Mac.
        var allowStrayPreviewCleanup = false
        var desiredOwnMediaIDs: Set<String> = []
        var ownPreviewSources: [SharedPreviewProducer.Source] = []
    }

    enum OwnZoneRemoteDeletionReason: Equatable, Sendable {
        /// User deleted Moments' iCloud data from System Settings (`.purged` /
        /// `CKError.userDeletedZone`) or CloudKit reset encrypted data.
        case userPurged
        /// `moments-own` was deleted remotely (`.deleted` or `CKError.zoneNotFound`
        /// when this device previously held synced server records in `moments-own`).
        case zoneDeleted
    }

    private final class PartnerTripsBox {
        var othersTrips: Set<String> = []
    }

    private final class SharedCatchUpGate: @unchecked Sendable {
        var suppressOwnerSharedTrips = false
    }

    private final class ZoneSlot {
        let instanceID = UUID()
        let kind: ZoneSlotKind
        var space: SyncSpace { kind.space }
        let zoneID: CKRecordZone.ID
        let stateFolder: URL
        let capsuleOpenedIDsRecordName: String?
        let state: SyncStateStore
        // Undelivered identities only. An apply or save failure may already
        // have made the row known, and the next version may be sealed.
        var pendingArrivalNames: [SyncRecordKey: String] = [:]
        let coordinator: SyncCoordinator
        let phonePushOnly: Bool
        let isPartner: Bool
        let othersTripsProvider: (@Sendable () -> Set<String>)?
        let sharedZoneReadyProvider: (@Sendable () -> Bool)?
        let partnerTripsBox: PartnerTripsBox
        let sharedCatchUpGate: SharedCatchUpGate
        let phoneWriter: PhoneSyncWriter?
        let recordNameKey: Data?
        var didPhoneLaunchCatchUp = false
        #if DEBUG
        var formats: SyncDeviceRegistry?
        #else
        let formats: SyncDeviceRegistry?
        #endif
        var registrationInFlight: SyncDeviceRegistration?
        var registrationNotBefore: Date?
        /// What each record name was sent as, to match results to the queue.
        var inFlight: [String: SyncPendingChange] = [:]
        /// Outgoing batch limit for this zone; halved on `.limitExceeded` and
        /// restored gradually after successful sends.
        var sendBatchLimit = CloudSyncEngine.defaultSendBatchLimit
        /// False while this zone is downloaded for the first time, so joining
        /// a share does not announce everything already in it.
        var announcesArrivals = false
        /// True while leaving/dissolving a circle so in-flight fetches never announce.
        var arrivalsSuppressed = false
        let inboxGate: InboxShareGate?
        var fetchBroughtShare = false {
            didSet { if fetchBroughtShare { inboxGate?.invalidate() } }
        }
        var fetchedSinceStart = false
        // A successful engine read supersedes a direct probe of this zone
        // even when it was empty and no record batch counter changed.
        var successfulReads: UInt64 = 0
        func noteSuccessfulEngineRead() {
            engineReadTheZone = true
            successfulReads &+= 1
            troubles.iCloudAnswered(.fetch)
        }
        var recoveringCircle: Bool { space == .circle && state.isRebuildingEmptyLibrary }
        var fetchBroughtDeletions = false
        var zoneFetchFailed = false
        var engineReadTheZone = false
        var zoneSavedByEngine = false
        /// Set when a `phonePushOnly` non-partner `.own` slot observes `.zoneNotFound`
        /// with empty bases and explicit pending saves and queues `.saveZone(moments-own)`
        /// on demand (Q5 A), so `.sentDatabaseChanges` can unlock `SyncDeviceRegistry`
        /// once the newly created empty zone exists.
        var ownZoneMissingRemotely = false
        /// Set once `shareEnded()` has already fired for this `.partnerShared` slot
        /// so repeated zone-gone errors never emit duplicate `onShareEnded` callbacks.
        var didEndShare = false
        let directReadToken: ZoneChangeTokenFile
        var directReadGate = ZoneDirectReadGate()
        var troubles = SyncTroubleState()
        var status = Status()
        /// Cached trip IDs holding partner photos for push-only partner `.own`
        /// slots when `SyncScaleFlag` is enabled.
        var cachedPartnerOthersTrips: Set<String>?
        var cachedPartnerOthersTripsEpoch: UInt64 = 0

        init(
            registration: ZoneRegistration,
            kind: ZoneSlotKind,
            scope: SyncDatabaseScope,
            accounts: SyncAccountMap,
            store: SwiftDataSyncStore,
            deviceID: String?,
            appVersion: String,
            dailyCirclesEnabled: @escaping @Sendable () -> Bool,
            coupleRitualsEnabled: @escaping @Sendable () -> Bool,
            voiceMemoriesEnabled: @escaping @Sendable () -> Bool,
            scaleEnabled: @escaping @Sendable () -> Bool
        ) throws {
            let state = try SyncStateStore(folder: registration.stateFolder, scaleEnabled: scaleEnabled())
            let recordNameBuilder: ((SyncRecordType, String) -> String)?
            let capsuleOpenedIDsRecordName: String?
            if kind == .own {
                guard let key = registration.recordNameKey, !key.isEmpty else {
                    throw CloudSyncEngineError.missingRecordNameKey(.own)
                }
                recordNameBuilder = { type, wireID in
                    OwnZoneRecordName.make(type: type, wireID: wireID, key: key)
                }
                capsuleOpenedIDsRecordName = OwnZoneRecordName.make(
                    type: .peopleGroup,
                    wireID: CrossDeviceSyncKeys.capsuleOpenedIDsRecordID,
                    key: key
                )
            } else {
                recordNameBuilder = nil
                capsuleOpenedIDsRecordName = nil
            }
            let coordinator = SyncCoordinator(
                accounts: accounts,
                state: state,
                database: scope,
                space: kind.space,
                local: store,
                recordNameBuilder: recordNameBuilder,
                scaleEnabled: scaleEnabled()
            )
            let resolvedDailyBelongs: ((SyncRecord) -> Bool)?
            if let custom = registration.dailyBelongs {
                resolvedDailyBelongs = custom
            } else if let expectedCircleID = kind.dailyCircleID {
                resolvedDailyBelongs = { [weak store] record in
                    guard dailyCirclesEnabled(), let store else { return false }
                    return CloudSyncEngine.localDailyRecordMatchesCircle(
                        record,
                        expectedCircleID: expectedCircleID,
                        kind: kind,
                        in: store.context
                    )
                }
            } else {
                resolvedDailyBelongs = nil
            }
            coordinator.dailyBelongsToZone = resolvedDailyBelongs
            coordinator.coupleRitualsEnabled = coupleRitualsEnabled
            coordinator.voiceMemoriesEnabled = voiceMemoriesEnabled
            let formats: SyncDeviceRegistry? = deviceID.map { id in
                SyncDeviceRegistry(file: state.deviceListFile, deviceID: id, appVersion: appVersion)
            }
            coordinator.formats = formats

            let partnerTripsBox = PartnerTripsBox()
            let sharedCatchUpGate = SharedCatchUpGate()
            let phoneWriter: PhoneSyncWriter?
            if registration.phonePushOnly {
                let effectiveIsOwner = registration.isOwner && scope == .privateDatabase && !registration.isPartner
                let rawOwnerSharedTrips = registration.ownerSharedTripIDsProvider ?? { [] }
                let libraryPolicy = PhoneWriteRule.LibraryWritePolicy.stage3(
                    isOwner: { effectiveIsOwner },
                    ownerSharedTripIDs: { sharedCatchUpGate.suppressOwnerSharedTrips ? [] : rawOwnerSharedTrips() }
                )
                switch kind {
                case .partnerShared:
                    phoneWriter = PhoneSyncWriter(
                        coordinator: coordinator,
                        zone: .shared,
                        sharedDailyBelongs: resolvedDailyBelongs,
                        coupleRitualsEnabled: coupleRitualsEnabled,
                        voiceMemoriesEnabled: voiceMemoriesEnabled,
                        libraryWritePolicy: libraryPolicy
                    )
                case .own:
                    let belongs: (SyncRecord) -> Bool
                    if let custom = registration.ownZoneBelongs {
                        belongs = custom
                    } else {
                        belongs = { [weak store] record in
                            let ownScope = OwnZoneScope(
                                accounts: accounts,
                                othersTrips: partnerTripsBox.othersTrips,
                                coupleRitualsEnabled: coupleRitualsEnabled(),
                                voiceMemoriesEnabled: voiceMemoriesEnabled()
                            )
                            return ownScope.verdict(for: record, lookup: { store?.record(for: $0) }) == .belongs
                        }
                    }
                    phoneWriter = PhoneSyncWriter(
                        coordinator: coordinator,
                        zone: .own(belongs: belongs),
                        coupleRitualsEnabled: coupleRitualsEnabled,
                        voiceMemoriesEnabled: voiceMemoriesEnabled,
                        libraryWritePolicy: libraryPolicy
                    )
                case .ownPreviews:
                    throw CloudSyncEngineError.previewZoneNotAllowedInSyncEngine
                case .circle(let circleID):
                    let belongs: (SyncRecord) -> Bool = resolvedDailyBelongs ?? { _ in false }
                    phoneWriter = PhoneSyncWriter(
                        coordinator: coordinator,
                        zone: .circle(id: circleID, belongs: belongs)
                    )
                }
            } else {
                if kind == .ownPreviews {
                    throw CloudSyncEngineError.previewZoneNotAllowedInSyncEngine
                }
                phoneWriter = nil
            }

            // A base can survive a missed share teardown. Require the verified
            // recipient receipt even for saves restored from an older build.
            inboxGate = registration.inboxGate
            if kind == .partnerShared {
                let phonePushOnly = registration.phonePushOnly
                let gate = registration.inboxGate
                coordinator.holdLocalSave = { [weak store] key in
                    let id: String
                    switch key.type {
                    case .dailyMoment:
                        id = key.id
                    case .dailyReply, .dailyReaction:
                        guard !phonePushOnly else { return false }
                        guard let parent = store?.record(for: key)?.string("dailyMomentID") else { return true }
                        id = parent
                    default:
                        return false
                    }
                    guard id.hasPrefix("share-") else { return false }
                    if !phonePushOnly, !state.hasBase(for: SyncRecordKey(.dailyMoment, id)) { return true }
                    return store?.previews?.permitsInboxDaily(id, generation: gate?.generation) != true
                }
            }

            self.kind = kind
            self.zoneID = registration.zoneID
            self.stateFolder = registration.stateFolder
            self.capsuleOpenedIDsRecordName = capsuleOpenedIDsRecordName
            self.state = state
            self.coordinator = coordinator
            self.phonePushOnly = registration.phonePushOnly
            self.isPartner = registration.isPartner
            self.othersTripsProvider = registration.othersTripsProvider
            self.sharedZoneReadyProvider = registration.sharedZoneReadyProvider
            self.partnerTripsBox = partnerTripsBox
            self.sharedCatchUpGate = sharedCatchUpGate
            self.phoneWriter = phoneWriter
            self.recordNameKey = registration.recordNameKey
            self.formats = formats
            self.directReadToken = ZoneChangeTokenFile(stateFolder: registration.stateFolder, scope: scope.rawValue)
            self.status.isInitialFetch = state.engineState(for: scope) == nil
        }
    }

    let database: CKDatabase?
    let scope: SyncDatabaseScope
    let excludedZoneIDs: Set<CKRecordZone.ID>
    /// Primary zone ID (`.partnerShared` when registered, otherwise the first zone).
    let zoneID: CKRecordZone.ID
    private let context: ModelContext
    private let store: SwiftDataSyncStore
    private let accounts: SyncAccountMap
    private let previews: SharedPreviewFiles
    private let voiceAudioRoot: URL?
    private let photosSource: (any PhotosAssetSource & Sendable)?
    private let deviceID: String?
    private let appVersion: String
    private let extraAssetFile: (@Sendable (SyncRecord, SyncAssetRef) -> URL?)?
    private let storeExtraAsset: (@Sendable (URL, SyncRecordType, String) -> SyncAssetRef?)?
    private let dailyCirclesEnabledProvider: @Sendable () -> Bool
    private let coupleRitualsEnabledProvider: @Sendable () -> Bool
    private let voiceMemoriesEnabledProvider: @Sendable () -> Bool
    private let scaleEnabledProvider: @Sendable () -> Bool
    private var slots: [ZoneSlot]
    private var slotsByZoneID: [CKRecordZone.ID: ZoneSlot]
    private var zoneIDByKind: [ZoneSlotKind: CKRecordZone.ID]
    private var engine: CKSyncEngine?
    /// This engine stopped and forgot its sync state: whatever was still
    /// under way when that happened writes nothing back into the emptied folder.
    private var forgotten = false
    private var onStatus: (@Sendable (Status) -> Void)?
    private var onSpaceStatus: (@Sendable (SyncSpace, Status) -> Void)?
    private var onZoneStatus: (@Sendable (CKRecordZone.ID, ZoneSlotKind, Status) -> Void)?
    private var onShareEnded: (@Sendable () -> Void)?
    private var onCircleZoneEnded: (@Sendable (_ circleID: String, _ zoneID: CKRecordZone.ID) -> Void)?
    private var onAccountChange: (@Sendable (_ engineForgotten: Bool) -> Void)?
    private var onArrivals: (@Sendable ([SyncArrival]) -> Void)?
    /// Latest serialized `CKSyncEngine.State` seen in `.stateUpdate`, flushed to
    /// newly joined `.circle` slots once their initial fetch finishes in `.didFetchChanges`.
    private var lastEngineStateData: Data?
    /// Coalesces arrivals across multi-zone / multi-page fetch passes so catch-up
    /// emits one combined batch instead of firing per zone/page. Kept split so
    /// `stop()`/`start()` can reset `engineFetchBatchOpen` independently of
    /// `defer`-balanced direct-read loops.
    private var engineFetchBatchOpen = false
    private var directReadBatchDepth = 0
    private struct PendingArrival {
        let zoneID: CKRecordZone.ID
        let key: SyncRecordKey
        let arrival: SyncArrival
    }
    private var queuedFetchArrivals: [PendingArrival] = []

    private var isBatchingArrivals: Bool {
        engineFetchBatchOpen || directReadBatchDepth > 0
    }
    private var onFetchSettled: (@Sendable () -> Void)?
    private var onFetchCompleted: (@Sendable (_ broughtShare: Bool) -> Void)?
    private var onConfirmShare: (@Sendable () -> Void)?
    private var onTroubleRetry: (@Sendable () -> Void)?
    private var onStorageRetry: (@Sendable () -> Void)?
    private var onOwnZoneRecreated: (@Sendable () -> Void)?
    private var onOwnerSharedTripsFetched: (@Sendable ([(id: String, updatedAt: Date)]) -> Void)?
    private var onOwnerSharingScopeChanged: (@Sendable () -> Void)?
    private var onPartnerTripsUnshared: (@Sendable (Set<String>) -> Void)?
    private var onPartnerTripsChanged: (@Sendable () -> Void)?
    private var partnerTripsEpochProvider: (@Sendable () -> UInt64)?
    private var lastObservedPartnerTripsEpoch: UInt64 = 0
    private var owesPartnerTripsInvalidation = false
    private let externalOtherZoneHolds = OSAllocatedUnfairLock<(@Sendable (SyncSpace, SyncRecordKey) -> Bool)?>(initialState: nil)
    private let externalOtherZoneHoldsByZoneID = OSAllocatedUnfairLock<(@Sendable (CKRecordZone.ID, SyncRecordKey) -> Bool)?>(initialState: nil)
    private var onZoneMembershipChanged: (@Sendable (SyncSpace, Set<SyncRecordKey>) -> Void)?
    private var onZoneMembershipChangedByZone: (@Sendable (CKRecordZone.ID, ZoneSlotKind, Set<SyncRecordKey>) -> Void)?
    private var fetchedBatches = 0
    private var ownZoneRemotelyDeletedCount = 0
    private var handlingOwnZoneRemoteDeletion = false
    private var ownZoneDeletedInCurrentFetch = false
    private var reconciles = 0
    private var libraryOwesASave = false
    private var assetWriteFailedInBatch = false
    /// Set by `storeAsset` when an inbound `VoiceMemory` `CKAsset` fails
    /// SHA-256 / container / immutability verification so `applyFetched` and
    /// `saveConflicted` reject the entire record (0 row, 0 base, 0 arrival).
    private var voiceAudioRejectedInRecord = false
    /// Media IDs verified on this engine as not needing preview generation
    /// (partner-sourced items or local items with a valid non-degraded preview
    /// on disk). Evicted incrementally on local MediaItem edits or preview writes.
    private var verifiedPreviewReadyMediaIDs: Set<String> = []
    private var previewPresenceToken: Int?
    private var previewOverflowMidReconcile = false
    private var sharedPreviewStreamTask: Task<Void, Never>?
    private var sharedPreviewStreamGeneration: UInt64 = 0
    private var sharedPreviewEnqueueSequence: UInt64 = 0
    private var lastSentSharedPreviewSequence: UInt64 = 0
    private var sharedPreviewStreamRemaining: Set<String> = []
    private var pendingSharedPreviewSources: [String: SharedPreviewProducer.Source] = [:]
    private var pendingSharedPreviewOrder: [String] = []
    private var latestSharedMediaIDs: Set<String> = []
    #if DEBUG
    private var testSharedPreviewBatchObserver: (@Sendable ([String]) async -> Void)?
    #endif
    /// Preview media IDs written during the current `applyFetched` batch so
    /// thumbnail invalidation and store preview refreshes coalesce to one call per batch.
    private var batchWrittenPreviewMediaIDs: Set<String> = []
    /// Partner photo/motion media IDs that arrived during the current
    /// `applyFetched` batch, forwarded to `PartnerPhotosAutoSaver` only AFTER
    /// `saveLocal()` commits SwiftData rows.
    private var batchPartnerMediaIDs: Set<String> = []
    private var storageHold = SyncStorageHold()
    private var storageRetry: Task<Void, Never>?
    private var storageCode: String?
    private var storageMessage: String?
    private var troubleRetry: Task<Void, Never>?
    private var troubleRetryNumber = 0
    private var directReading = false
    private var ownerExitRetry: Task<Void, Never>?
    private var ownerExitRetryGeneration: UInt64 = 0
    private var ownerExitRetryFailures = 0
    private var ownerExitRetryAfter: Date?
    private var ownerExitRetryKeys: Set<String> = []
    private var directReadSharedGate = ZoneDirectReadGate(minimumGap: 0, maxHold: ZoneDirectReadGate.maxWaitSeconds)
    private var directReadBatchPolicy = ZoneDirectRead.BatchThrottlePolicy()
    private var batchedDirectReadWasTokenTake: [CKRecordZone.ID: Bool] = [:]
    private var batchedDirectReadSlotIDs: [CKRecordZone.ID: (id: UUID, reads: UInt64)] = [:]
    private var engineGeneration: UInt64 = 0
    #if DEBUG
    private var testDirectReadHandler: ((CKRecordZone.ID, Int) async -> Error?)?
    private var testDirectReadSleep: ((TimeInterval) async -> Void)?
    private var testDirectReadNow: (() -> Date)?
    private var testTokenTakeHandler: ((CKRecordZone.ID) async -> Error?)?
    private var testSimulatedTokenTakeEngineActive = false
    private var testFakeSyncBackend: (any TestFakeCloudSyncBackend)?
    private var testFakeEngineActive = false
    private var partnerOthersTripsFetchCount = 0
    #endif
    private var onDemandOwnZoneCreatedInPass = false
    private var inSyncNowPass = false
    private var startedFromSavedState = false
    private var engineFetching = false
    private var sentBatches = 0
    /// The engine's own context, so the app can tell its saves (fetched
    /// changes) from the person's edits.
    nonisolated let contextID: ObjectIdentifier

    init(
        container: ModelContainer,
        database: CKDatabase,
        scope: SyncDatabaseScope,
        zones: [ZoneRegistration],
        excludedZoneIDs: Set<CKRecordZone.ID> = [],
        accounts: SyncAccountMap,
        previews: SharedPreviewFiles,
        avatars: PersonAvatarFiles? = nil,
        voiceAudioRoot: URL? = nil,
        photosSource: (any PhotosAssetSource & Sendable)? = PhotoKitAssetSource.shared,
        deviceID: String? = nil,
        appVersion: String = CloudSyncEngine.appVersion,
        extraAssetFile: (@Sendable (SyncRecord, SyncAssetRef) -> URL?)? = nil,
        storeExtraAsset: (@Sendable (URL, SyncRecordType, String) -> SyncAssetRef?)? = nil,
        dailyCirclesEnabled: (@Sendable () -> Bool)? = nil,
        coupleRitualsEnabled: (@Sendable () -> Bool)? = nil,
        voiceMemoriesEnabled: (@Sendable () -> Bool)? = nil,
        scaleEnabled: (@Sendable () -> Bool)? = nil,
        partnerTripsEpochProvider: (@Sendable () -> UInt64)? = nil,
        onPartnerTripsChanged: (@Sendable () -> Void)? = nil
    ) throws {
        try self.init(
            container: container,
            optionalDatabase: database,
            scope: scope,
            zones: zones,
            excludedZoneIDs: excludedZoneIDs,
            accounts: accounts,
            previews: previews,
            avatars: avatars,
            voiceAudioRoot: voiceAudioRoot,
            photosSource: photosSource,
            deviceID: deviceID,
            appVersion: appVersion,
            extraAssetFile: extraAssetFile,
            storeExtraAsset: storeExtraAsset,
            dailyCirclesEnabled: dailyCirclesEnabled ?? { DailyCirclesFlag.isEnabled },
            coupleRitualsEnabled: coupleRitualsEnabled ?? { CoupleRitualsFlag.isEnabled },
            voiceMemoriesEnabled: voiceMemoriesEnabled ?? { VoiceMemoriesFlag.isEnabled },
            scaleEnabled: scaleEnabled ?? { SyncScaleFlag.isEnabled },
            partnerTripsEpochProvider: partnerTripsEpochProvider,
            onPartnerTripsChanged: onPartnerTripsChanged,
            enforceFlagOnInitZones: true
        )
    }

    #if DEBUG
    /// Headless test initializer that never touches `CKContainer` or CloudKit
    /// entitlements.
    static func makeForTesting(
        container: ModelContainer,
        scope: SyncDatabaseScope,
        zones: [ZoneRegistration],
        excludedZoneIDs: Set<CKRecordZone.ID> = [],
        accounts: SyncAccountMap,
        previews: SharedPreviewFiles,
        avatars: PersonAvatarFiles? = nil,
        voiceAudioRoot: URL? = nil,
        photosSource: (any PhotosAssetSource & Sendable)? = nil,
        deviceID: String? = nil,
        extraAssetFile: (@Sendable (SyncRecord, SyncAssetRef) -> URL?)? = nil,
        storeExtraAsset: (@Sendable (URL, SyncRecordType, String) -> SyncAssetRef?)? = nil,
        dailyCirclesEnabled: (@Sendable () -> Bool)? = nil,
        coupleRitualsEnabled: (@Sendable () -> Bool)? = nil,
        voiceMemoriesEnabled: (@Sendable () -> Bool)? = nil,
        scaleEnabled: (@Sendable () -> Bool)? = nil,
        partnerTripsEpochProvider: (@Sendable () -> UInt64)? = nil,
        onPartnerTripsChanged: (@Sendable () -> Void)? = nil
    ) throws -> CloudSyncEngine {
        try CloudSyncEngine(
            container: container,
            optionalDatabase: nil,
            scope: scope,
            zones: zones,
            excludedZoneIDs: excludedZoneIDs,
            accounts: accounts,
            previews: previews,
            avatars: avatars,
            voiceAudioRoot: voiceAudioRoot,
            photosSource: photosSource,
            deviceID: deviceID,
            appVersion: CloudSyncEngine.appVersion,
            extraAssetFile: extraAssetFile,
            storeExtraAsset: storeExtraAsset,
            dailyCirclesEnabled: dailyCirclesEnabled ?? { DailyCirclesFlag.isEnabled },
            coupleRitualsEnabled: coupleRitualsEnabled ?? { CoupleRitualsFlag.isEnabled },
            voiceMemoriesEnabled: voiceMemoriesEnabled ?? { VoiceMemoriesFlag.isEnabled },
            scaleEnabled: scaleEnabled ?? { SyncScaleFlag.isEnabled },
            partnerTripsEpochProvider: partnerTripsEpochProvider,
            onPartnerTripsChanged: onPartnerTripsChanged,
            enforceFlagOnInitZones: dailyCirclesEnabled != nil
        )
    }
    #endif

    private init(
        container: ModelContainer,
        optionalDatabase: CKDatabase?,
        scope: SyncDatabaseScope,
        zones: [ZoneRegistration],
        excludedZoneIDs: Set<CKRecordZone.ID>,
        accounts: SyncAccountMap,
        previews: SharedPreviewFiles,
        avatars: PersonAvatarFiles?,
        voiceAudioRoot: URL?,
        photosSource: (any PhotosAssetSource & Sendable)?,
        deviceID: String?,
        appVersion: String,
        extraAssetFile: (@Sendable (SyncRecord, SyncAssetRef) -> URL?)?,
        storeExtraAsset: (@Sendable (URL, SyncRecordType, String) -> SyncAssetRef?)?,
        dailyCirclesEnabled: @escaping @Sendable () -> Bool,
        coupleRitualsEnabled: @escaping @Sendable () -> Bool,
        voiceMemoriesEnabled: @escaping @Sendable () -> Bool,
        scaleEnabled: @escaping @Sendable () -> Bool,
        partnerTripsEpochProvider: (@Sendable () -> UInt64)?,
        onPartnerTripsChanged: (@Sendable () -> Void)?,
        enforceFlagOnInitZones: Bool
    ) throws {
        let database = optionalDatabase
        let activeZones: [ZoneRegistration]
        if enforceFlagOnInitZones && !dailyCirclesEnabled() {
            activeZones = zones.filter { $0.space != .circle && $0.explicitKind?.space != .circle }
        } else {
            activeZones = zones
        }
        guard !activeZones.isEmpty else { throw CloudSyncEngineError.emptyZones }
        var seenZones = Set<CKRecordZone.ID>()
        var seenKinds = Set<ZoneSlotKind>()
        var resolvedRegistrations: [(registration: ZoneRegistration, kind: ZoneSlotKind)] = []
        resolvedRegistrations.reserveCapacity(activeZones.count)
        for zone in activeZones {
            let kind = try zone.resolveKind()
            guard seenZones.insert(zone.zoneID).inserted, seenKinds.insert(kind).inserted else {
                throw CloudSyncEngineError.duplicateZoneOrSpace
            }
            resolvedRegistrations.append((zone, kind))
        }

        let context = ModelContext(container)
        context.autosaveEnabled = false
        let orphanFolder = resolvedRegistrations.first(where: { $0.kind == .partnerShared })?.registration.stateFolder
            ?? resolvedRegistrations[0].registration.stateFolder
        let ownAvatars = seenKinds.contains(.own) ? avatars : nil
        let store = SwiftDataSyncStore(
            context: context,
            accounts: accounts,
            orphans: SyncOrphanLinks(file: orphanFolder.appending(path: "orphans.json")),
            previews: previews,
            avatars: ownAvatars,
            dailyCirclesEnabled: dailyCirclesEnabled,
            coupleRitualsEnabled: coupleRitualsEnabled,
            scaleEnabled: scaleEnabled
        )

        var builtSlots: [ZoneSlot] = []
        builtSlots.reserveCapacity(resolvedRegistrations.count)
        let bindingKey = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.personRecipientBindingsRecordID)
        for item in resolvedRegistrations {
            let slot = try ZoneSlot(
                registration: item.registration,
                kind: item.kind,
                scope: scope,
                accounts: accounts,
                store: store,
                deviceID: deviceID,
                appVersion: appVersion,
                dailyCirclesEnabled: dailyCirclesEnabled,
                coupleRitualsEnabled: coupleRitualsEnabled,
                voiceMemoriesEnabled: voiceMemoriesEnabled,
                scaleEnabled: scaleEnabled
            )
            if slot.kind == .own {
                slot.coordinator.ignoresKey = { key in
                    key == bindingKey && !dailyCirclesEnabled()
                }
            }
            if slot.kind == .own || slot.kind == .partnerShared {
                if slot.coordinator.discardIgnoredPending() {
                    try? slot.coordinator.flush()
                }
            }
            builtSlots.append(slot)
        }

        let resolvedExtraAssetFile: (@Sendable (SyncRecord, SyncAssetRef) -> URL?)? = extraAssetFile ?? ownAvatars.map { avatarFiles in
            { @Sendable record, asset in avatarFiles.assetFileURL(for: record, asset: asset) }
        }
        let resolvedStoreExtraAsset: (@Sendable (URL, SyncRecordType, String) -> SyncAssetRef?)? = storeExtraAsset ?? ownAvatars.map { avatarFiles in
            { @Sendable url, type, recordID in avatarFiles.storeAsset(at: url, type: type, recordID: recordID) }
        }

        self.database = database
        self.scope = scope
        self.excludedZoneIDs = excludedZoneIDs
        self.zoneID = (builtSlots.first(where: { $0.kind == .partnerShared }) ?? builtSlots[0]).zoneID
        self.context = context
        self.contextID = ObjectIdentifier(context)
        self.store = store
        self.accounts = accounts
        self.previews = previews
        self.voiceAudioRoot = voiceAudioRoot
        self.photosSource = photosSource
        self.deviceID = deviceID
        self.appVersion = appVersion
        self.extraAssetFile = resolvedExtraAssetFile
        self.storeExtraAsset = resolvedStoreExtraAsset
        self.dailyCirclesEnabledProvider = dailyCirclesEnabled
        self.coupleRitualsEnabledProvider = coupleRitualsEnabled
        self.voiceMemoriesEnabledProvider = voiceMemoriesEnabled
        self.scaleEnabledProvider = scaleEnabled
        self.partnerTripsEpochProvider = partnerTripsEpochProvider
        self.onPartnerTripsChanged = onPartnerTripsChanged
        self.slots = builtSlots
        self.slotsByZoneID = Dictionary(uniqueKeysWithValues: builtSlots.map { ($0.zoneID, $0) })
        self.zoneIDByKind = Dictionary(uniqueKeysWithValues: builtSlots.map { ($0.kind, $0.zoneID) })

        Self.wireOtherZonesHold(
            for: builtSlots,
            externalZoneHolds: externalOtherZoneHoldsByZoneID,
            externalSpaceHolds: externalOtherZoneHolds
        )
    }

    private final class WeakCoordinator {
        weak var value: SyncCoordinator?
        init(_ value: SyncCoordinator) { self.value = value }
    }

    private static func wireOtherZonesHold(
        for slots: [ZoneSlot],
        externalZoneHolds: OSAllocatedUnfairLock<(@Sendable (CKRecordZone.ID, SyncRecordKey) -> Bool)?>,
        externalSpaceHolds: OSAllocatedUnfairLock<(@Sendable (SyncSpace, SyncRecordKey) -> Bool)?>
    ) {
        for slot in slots {
            let siblings = slots.filter { $0.zoneID != slot.zoneID }.map { WeakCoordinator($0.coordinator) }
            let zoneID = slot.zoneID
            let space = slot.space
            slot.coordinator.otherZonesHold = { key in
                if siblings.contains(where: { $0.value?.isInZone(key) == true }) {
                    return true
                }
                if let zoneChecker = externalZoneHolds.withLock({ $0 }), zoneChecker(zoneID, key) {
                    return true
                }
                let spaceChecker = externalSpaceHolds.withLock { $0 }
                return spaceChecker?(space, key) ?? false
            }
        }
    }

    private func refreshSiblingHolds() {
        Self.wireOtherZonesHold(
            for: slots,
            externalZoneHolds: externalOtherZoneHoldsByZoneID,
            externalSpaceHolds: externalOtherZoneHolds
        )
    }

    /// Convenience single-zone initializer preserved for tests and callers
    /// constructing one zone at a time.
    init(
        container: ModelContainer,
        database: CKDatabase,
        scope: SyncDatabaseScope,
        zoneID: CKRecordZone.ID,
        accounts: SyncAccountMap,
        stateFolder: URL,
        previews: SharedPreviewFiles,
        deviceID: String? = nil,
        appVersion: String = CloudSyncEngine.appVersion,
        phonePushOnly: Bool = false
    ) throws {
        try self.init(
            container: container,
            database: database,
            scope: scope,
            zones: [
                ZoneRegistration(
                    space: .shared,
                    zoneID: zoneID,
                    stateFolder: stateFolder,
                    phonePushOnly: phonePushOnly
                )
            ],
            excludedZoneIDs: [],
            accounts: accounts,
            previews: previews,
            deviceID: deviceID,
            appVersion: appVersion
        )
    }

    private var isDailyCirclesEnabled: Bool {
        dailyCirclesEnabledProvider()
    }

    private var isCoupleRitualsEnabled: Bool {
        coupleRitualsEnabledProvider()
    }

    private var isVoiceMemoriesEnabled: Bool {
        voiceMemoriesEnabledProvider()
    }

    private var isScaleEnabled: Bool {
        scaleEnabledProvider()
    }

    private var primarySlot: ZoneSlot? {
        slot(kind: .partnerShared) ?? slots.first
    }

    private var sharedSlot: ZoneSlot? {
        slot(kind: .partnerShared)
    }

    private var ownSlot: ZoneSlot? {
        slot(kind: .own)
    }

    private func slot(kind: ZoneSlotKind) -> ZoneSlot? {
        zoneIDByKind[kind].flatMap { slotsByZoneID[$0] }
    }

    private func slot(space: SyncSpace) -> ZoneSlot? {
        switch space {
        case .shared:
            return slot(kind: .partnerShared)
        case .own:
            return slot(kind: .own)
        case .ownPreviews:
            return slot(kind: .ownPreviews)
        case .circle:
            return slots.first {
                if case .circle = $0.kind { return true }
                return false
            }
        }
    }

    var registeredZoneIDs: Set<CKRecordZone.ID> {
        Set(slotsByZoneID.keys)
    }

    /// All currently registered `.circle(id:)` zone IDs in registration order.
    var registeredCircleZoneIDs: [CKRecordZone.ID] {
        slots.compactMap { slot in
            if case .circle = slot.kind { return slot.zoneID }
            return nil
        }
    }

    var registeredZoneKinds: [CKRecordZone.ID: ZoneSlotKind] {
        slotsByZoneID.mapValues(\.kind)
    }

    var registeredSpaces: Set<SyncSpace> {
        Set(slots.map(\.space))
    }

    func slotKind(for zoneID: CKRecordZone.ID) -> ZoneSlotKind? {
        slotsByZoneID[zoneID]?.kind
    }

    func zoneID(for kind: ZoneSlotKind) -> CKRecordZone.ID? {
        zoneIDByKind[kind]
    }

    /// Dynamically registers one `.circle(id:)` slot (owned on
    /// `privateDatabase` or invited on `sharedDatabase`) without altering
    /// `moments-shared`, `moments-own`, or `moments-own-previews`.
    /// Gated by ``DailyCirclesFlag``; returns `false` when disabled or when
    /// the exact `(zoneID, kind)` is already registered.
    @discardableResult
    func registerCircleSlot(
        _ registration: ZoneRegistration,
        dailyCirclesEnabled: Bool? = nil
    ) throws -> Bool {
        guard !forgotten, dailyCirclesEnabled ?? isDailyCirclesEnabled else { return false }
        let kind = try registration.resolveKind()
        guard case .circle = kind else {
            throw CloudSyncEngineError.invalidCircleZoneName(registration.zoneID.zoneName)
        }
        guard !excludedZoneIDs.contains(registration.zoneID) else {
            throw CloudSyncEngineError.previewZoneNotAllowedInSyncEngine
        }
        if let existing = slotsByZoneID[registration.zoneID] {
            if existing.kind == kind { return false }
            throw CloudSyncEngineError.duplicateZoneOrSpace
        }
        guard zoneIDByKind[kind] == nil else { throw CloudSyncEngineError.duplicateZoneOrSpace }

        let slot = try ZoneSlot(
            registration: registration, kind: kind, scope: scope,
            accounts: accounts, store: store, deviceID: deviceID, appVersion: appVersion,
            dailyCirclesEnabled: dailyCirclesEnabledProvider,
            coupleRitualsEnabled: coupleRitualsEnabledProvider,
            voiceMemoriesEnabled: voiceMemoriesEnabledProvider,
            scaleEnabled: scaleEnabledProvider
        )
        slots.append(slot)
        slotsByZoneID[slot.zoneID] = slot
        zoneIDByKind[kind] = slot.zoneID
        refreshSiblingHolds()
        let slotHadState = slot.state.engineState(for: scope) != nil
        slot.status.catchingUp = slot.state.isCatchingUpAfterRestore
        slot.status.isInitialFetch = !slotHadState
        slot.announcesArrivals = false
        slot.coordinator.zoneIsComplete = false
        slot.fetchedSinceStart = false

        if let engine {
            if !slot.recoveringCircle, Self.shouldQueueZoneSave(
                scope: scope,
                hasSavedEngineState: slotHadState,
                zonePendingDeletion: slot.state.isZonePendingDeletion,
                phonePushOnly: slot.phonePushOnly
            ) {
                engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: slot.zoneID))])
            }
            mirrorPendingIntoEngine(for: slot)
        }
        publish(slot: slot)
        notifyZoneMembership(for: slot)
        MomentsLog.notice(.sharing, "circle-slot-registered", count: registeredCircleZoneIDs.count)
        return true
    }

    /// Suppresses or restores arrival notifications for a `.circle` slot while
    /// leaving or dissolving the circle (closing the network-await race window).
    func setCircleArrivalsSuppressed(_ suppressed: Bool, zoneID: CKRecordZone.ID) {
        guard let slot = slotsByZoneID[zoneID], slot.space == .circle else { return }
        slot.arrivalsSuppressed = suppressed
        if suppressed {
            slot.pendingArrivalNames.removeAll()
            queuedFetchArrivals.removeAll { $0.zoneID == zoneID }
        }
    }

    /// Unregisters a `.circle(id:)` slot by `zoneID` without affecting
    /// `moments-shared`, `moments-own`, `moments-own-previews`, or other circles.
    @discardableResult
    func unregisterCircleSlot(zoneID: CKRecordZone.ID, forgetState: Bool = false) throws -> Bool {
        guard let slot = slotsByZoneID[zoneID], case .circle = slot.kind else { return false }
        slot.pendingArrivalNames.removeAll()
        if forgetState {
            try clearSlotRuntimeAndState(slot)
        } else {
            if let engine { removePendingChanges(for: slot.zoneID, from: engine) }
            slot.inFlight.removeAll()
            slot.registrationInFlight = nil
            if isScaleEnabled {
                if libraryOwesASave { _ = saveLocal() }
                if !libraryOwesASave { try? slot.coordinator.flush(force: true) }
            } else {
                try? slot.coordinator.flush()
            }
        }
        queuedFetchArrivals.removeAll { $0.zoneID == zoneID }
        slots.removeAll { $0.zoneID == zoneID }
        slotsByZoneID.removeValue(forKey: zoneID)
        zoneIDByKind.removeValue(forKey: slot.kind)
        refreshSiblingHolds()
        onZoneMembershipChangedByZone?(slot.zoneID, slot.kind, [])
        planTroubleRetry()
        MomentsLog.notice(.sharing, "circle-slot-unregistered", count: registeredCircleZoneIDs.count)
        return true
    }

    @discardableResult
    func unregisterCircleSlot(circleID: String, forgetState: Bool = false) throws -> Bool {
        guard let zoneID = zoneIDByKind[.circle(id: circleID)] else { return false }
        return try unregisterCircleSlot(zoneID: zoneID, forgetState: forgetState)
    }

    /// True when the sync slot for `target` is registered on this engine and
    /// ``DailyCirclesFlag`` is enabled.
    func hasRegisteredSlot(for target: DailyRecipient, dailyCirclesEnabled: Bool? = nil) -> Bool {
        guard !forgotten, (dailyCirclesEnabled ?? isDailyCirclesEnabled), let kind = Self.slotKind(for: target) else { return false }
        return slot(kind: kind) != nil
    }

    /// Enqueues an already-committed `DailyMoment` into the exact zone slot
    /// matching `target` (`.couple` -> `.partnerShared`; `.circle(id:)` ->
    /// `.circle(id:)`). Refuses `.onlyMe`, cross-circle mismatches, missing
    /// slots, and flag-off calls so records can never cross zones.
    @discardableResult
    func enqueueDailyMoment(
        id momentID: String,
        target: DailyRecipient,
        dailyCirclesEnabled: Bool? = nil
    ) throws -> Bool {
        guard !forgotten, (dailyCirclesEnabled ?? isDailyCirclesEnabled), let kind = Self.slotKind(for: target),
              let slot = slot(kind: kind), let expectedCircleID = kind.dailyCircleID else {
            return false
        }
        guard let moment = try SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == momentID }, in: context),
              moment.circleID == expectedCircleID else {
            return false
        }
        store.snapshot.invalidate()
        let key = SyncRecordKey(.dailyMoment, momentID)
        guard slot.coordinator.holdLocalSave?(key) != true else { return false }
        // A previous attempt may have delivered the first items before the
        // batch was interrupted. Never issue another save for those items.
        if momentID.hasPrefix("share-"), slot.state.hasBase(for: key) { return true }
        if let phoneWriter = slot.phoneWriter {
            store.withApplyCircleID(expectedCircleID) {
                phoneWriter.saved([key], deleted: [])
            }
        } else {
            slot.coordinator.localRecordChanged(key)
        }
        guard slot.coordinator.pending.hasPendingSave(key) else { return false }
        try slot.coordinator.flush()
        mirrorPendingIntoEngine(for: slot)
        publish(slot: slot)
        return true
    }

    /// Rolls back an unsent pending `DailyMoment` save (not yet confirmed in
    /// `slot.state.base`) from both `SyncPendingQueue` and `CKSyncEngine.state`
    /// without leaving a delete tombstone. Used when multi-target fan-out fails
    /// mid-way.
    @discardableResult
    func discardPendingDailyMoment(
        id momentID: String,
        target: DailyRecipient,
        dailyCirclesEnabled: Bool? = nil
    ) -> Bool {
        guard !forgotten, (dailyCirclesEnabled ?? isDailyCirclesEnabled), let kind = Self.slotKind(for: target),
              let slot = slot(kind: kind) else {
            return false
        }
        let key = SyncRecordKey(.dailyMoment, momentID)
        guard slot.state.baseEntry(for: key) == nil,
              slot.coordinator.pending.hasPendingSave(key) else {
            return false
        }
        slot.coordinator.localRecordDeleted(key)
        if let engine {
            let recordID = CKRecord.ID(
                recordName: SyncRecordName.make(type: .dailyMoment, id: momentID),
                zoneID: slot.zoneID
            )
            engine.state.remove(pendingRecordZoneChanges: [.saveRecord(recordID)])
        }
        try? slot.coordinator.flush()
        publish(slot: slot)
        return true
    }

    private static func slotKind(for target: DailyRecipient) -> ZoneSlotKind? {
        switch target {
        case .couple: return .partnerShared
        case .circle(let id): return .circle(id: id)
        case .onlyMe: return nil
        }
    }

    nonisolated static func localDailyRecordMatchesCircle(
        _ record: SyncRecord,
        expectedCircleID: String,
        kind: ZoneSlotKind,
        in context: ModelContext
    ) -> Bool {
        switch record.type {
        case .circleMeta:
            if case .circle(let circleID) = kind {
                return record.id == circleID
            }
            return false
        case .dailyMoment:
            let targetID = record.id
            guard let moment = try? SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == targetID }, in: context) else {
                return false
            }
            return moment.circleID == expectedCircleID
        case .dailyReply, .dailyReaction:
            guard let momentID = record.string("dailyMomentID"),
                  let parent = try? SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == momentID }, in: context) else {
                return false
            }
            return parent.circleID == expectedCircleID
        default:
            return false
        }
    }

    var status: Status {
        primarySlot?.status ?? Status()
    }

    func status(for zoneID: CKRecordZone.ID) -> Status {
        slotsByZoneID[zoneID]?.status ?? Status()
    }

    func status(forKind kind: ZoneSlotKind) -> Status {
        slot(kind: kind)?.status ?? Status()
    }

    func status(for space: SyncSpace) -> Status {
        slot(space: space)?.status ?? Status()
    }

    func isZoneComplete(zoneID: CKRecordZone.ID) -> Bool {
        slotsByZoneID[zoneID]?.coordinator.zoneIsComplete ?? false
    }

    func isZoneComplete(kind: ZoneSlotKind) -> Bool {
        slot(kind: kind)?.coordinator.zoneIsComplete ?? false
    }

    func isZoneComplete(space: SyncSpace) -> Bool {
        slot(space: space)?.coordinator.zoneIsComplete ?? false
    }

    var isRebuildingPartnerLibrary: Bool {
        sharedSlot?.state.isRebuildingEmptyLibrary == true
    }

    var fetchedBatchCount: Int {
        fetchedBatches
    }

    var ownZoneDeletionCount: Int {
        ownZoneRemotelyDeletedCount
    }

    func sharedZoneTripIDs() -> Set<String> {
        guard let sharedSlot else { return [] }
        return Set(sharedSlot.state.allBaseKeys().lazy.filter { $0.type == .trip }.map(\.id))
    }

    func currentZoneKeys(zoneID: CKRecordZone.ID) -> Set<SyncRecordKey> {
        guard let slot = slotsByZoneID[zoneID] else { return [] }
        return Set(slot.state.allBaseKeys())
    }

    func currentZoneKeys(kind: ZoneSlotKind) -> Set<SyncRecordKey> {
        guard let slot = slot(kind: kind) else { return [] }
        return Set(slot.state.allBaseKeys())
    }

    func currentZoneKeys(space: SyncSpace) -> Set<SyncRecordKey> {
        guard let slot = slot(space: space) else { return [] }
        return Set(slot.state.allBaseKeys())
    }

    /// This build's version and build number, as its device entry gives
    /// them (for diagnostics).
    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    func setStatusHandler(_ handler: @escaping @Sendable (Status) -> Void) {
        onStatus = handler
    }

    func setSpaceStatusHandler(_ handler: @escaping @Sendable (SyncSpace, Status) -> Void) {
        onSpaceStatus = handler
    }

    func setZoneStatusHandler(_ handler: @escaping @Sendable (CKRecordZone.ID, ZoneSlotKind, Status) -> Void) {
        onZoneStatus = handler
    }

    func setShareEndedHandler(_ handler: @escaping @Sendable () -> Void) {
        onShareEnded = handler
    }

    func setCircleZoneEndedHandler(_ handler: @escaping @Sendable (_ circleID: String, _ zoneID: CKRecordZone.ID) -> Void) {
        onCircleZoneEnded = handler
    }

    func setAccountChangeHandler(_ handler: @escaping @Sendable (_ engineForgotten: Bool) -> Void) {
        onAccountChange = handler
    }

    func setArrivalsHandler(_ handler: @escaping @Sendable ([SyncArrival]) -> Void) {
        onArrivals = handler
    }

    func setFetchSettledHandler(_ handler: @escaping @Sendable () -> Void) {
        onFetchSettled = handler
    }

    func setFetchCompletedHandler(_ handler: @escaping @Sendable (_ broughtShare: Bool) -> Void) {
        onFetchCompleted = handler
    }

    func setConfirmShareHandler(_ handler: @escaping @Sendable () -> Void) {
        onConfirmShare = handler
    }

    static let defaultSendBatchLimit = 300
    static let minSendBatchLimit = 1

    enum SendFailureDisposition: Equatable, Sendable {
        case retry
        case halveBatchAndRetry
        case quotaExceeded
        case refuse
    }

    /// Classifies a `CKError.Code` from a record save/delete failure into
    /// retryable vs permanent refusal so transient transport/batch errors never
    /// silently drop local edits from `SyncPendingQueue`.
    nonisolated static func sendFailureDisposition(for code: CKError.Code) -> SendFailureDisposition {
        switch code {
        case .networkFailure, .networkUnavailable, .serviceUnavailable, .requestRateLimited,
             .zoneBusy, .notAuthenticated, .accountTemporarilyUnavailable, .operationCancelled,
             .serverResponseLost, .batchRequestFailed, .assetFileModified:
            return .retry
        case .limitExceeded:
            return .halveBatchAndRetry
        case .quotaExceeded:
            return .quotaExceeded
        default:
            return .refuse
        }
    }

    func setStorageRetryHandler(_ handler: @escaping @Sendable () -> Void) {
        onStorageRetry = handler
    }

    func setTroubleRetryHandler(_ handler: @escaping @Sendable () -> Void) {
        onTroubleRetry = handler
    }

    func setOwnZoneRecreatedHandler(_ handler: @escaping @Sendable () -> Void) {
        onOwnZoneRecreated = handler
    }

    func setOwnerSharedTripsFetchedHandler(_ handler: (@Sendable ([(id: String, updatedAt: Date)]) -> Void)?) { onOwnerSharedTripsFetched = handler }
    func setOwnerSharingScopeChangedHandler(_ handler: (@Sendable () -> Void)?) { onOwnerSharingScopeChanged = handler }
    func setPartnerTripsUnsharedHandler(_ handler: (@Sendable (Set<String>) -> Void)?) { onPartnerTripsUnshared = handler }

    func setPartnerTripsChangedHandler(_ handler: (@Sendable () -> Void)?) {
        onPartnerTripsChanged = handler
    }

    func setPartnerTripsEpochProvider(_ provider: (@Sendable () -> UInt64)?) {
        partnerTripsEpochProvider = provider
    }

    /// Surfaces a `quotaExceeded` failure from a companion transport (such as
    /// ``OwnPreviewTransport``) into this engine's `SyncStorageHold` and status.
    func noteExternalStorageFull(_ error: any Error, zoneID: CKRecordZone.ID) {
        noteExternalStorageFull(error, slot: slotsByZoneID[zoneID])
    }

    func noteExternalStorageFull(_ error: any Error, space: SyncSpace = .own) {
        noteExternalStorageFull(error, slot: slot(space: space))
    }

    private func noteExternalStorageFull(_ error: any Error, slot targetSlot: ZoneSlot?) {
        noteFailure(error, during: .send, slot: targetSlot)
        storageIsFull()
    }

    func setExternalZoneHold(_ check: (@Sendable (SyncSpace, SyncRecordKey) -> Bool)?) {
        externalOtherZoneHolds.withLock { $0 = check }
    }

    func setExternalZoneHoldByZoneID(_ check: (@Sendable (CKRecordZone.ID, SyncRecordKey) -> Bool)?) {
        externalOtherZoneHoldsByZoneID.withLock { $0 = check }
    }

    func setZoneMembershipHandler(_ handler: (@Sendable (SyncSpace, Set<SyncRecordKey>) -> Void)?) {
        onZoneMembershipChanged = handler
        for slot in slots {
            notifyZoneMembership(for: slot)
        }
    }

    func setZoneMembershipByZoneHandler(_ handler: (@Sendable (CKRecordZone.ID, ZoneSlotKind, Set<SyncRecordKey>) -> Void)?) {
        onZoneMembershipChangedByZone = handler
        for slot in slots {
            notifyZoneMembership(for: slot)
        }
    }

    private func notifyZoneMembership(for slot: ZoneSlot) {
        guard onZoneMembershipChanged != nil || onZoneMembershipChangedByZone != nil else { return }
        let keys = Set(slot.state.allBaseKeys())
        onZoneMembershipChanged?(slot.space, keys)
        onZoneMembershipChangedByZone?(slot.zoneID, slot.kind, keys)
    }

    /// The partner's Mac found the share still there after a restore.
    func shareConfirmedAfterRestore() {
        guard let sharedSlot else { return }
        do {
            try sharedSlot.state.finishConfirmingShareAfterRestore()
        } catch {
            MomentsLog.error(.sharing, "share-confirm-not-saved", error: error)
        }
    }

    /// Whether a fetched change is this zone's share record. Its
    /// participants change when the partner joins or leaves.
    static func isShare(recordType: CKRecord.RecordType, zoneID: CKRecordZone.ID, of ours: CKRecordZone.ID) -> Bool {
        recordType == CKRecord.SystemType.share && zoneID == ours
    }

    /// Computes the `CKSyncEngine.FetchChangesOptions.Scope` for a fetch pass,
    /// always excluding `excludedZoneIDs` (such as `moments-own-previews`).
    static func fetchChangesScope(
        requested: CKSyncEngine.FetchChangesOptions.Scope,
        excludedZoneIDs: Set<CKRecordZone.ID>
    ) -> CKSyncEngine.FetchChangesOptions.Scope {
        guard !excludedZoneIDs.isEmpty else { return requested }
        switch requested {
        case .all:
            return .allExcluding(Array(excludedZoneIDs))
        case .allExcluding(let existing):
            return .allExcluding(Array(Set(existing).union(excludedZoneIDs)))
        case .zoneIDs(let ids):
            return .zoneIDs(ids.filter { !excludedZoneIDs.contains($0) })
        @unknown default:
            return .allExcluding(Array(excludedZoneIDs))
        }
    }

    /// Mac's test for a record the shared zone dropped while the own zone
    /// still holds it: a link on a photo (a tag on it, its row in a chapter)
    /// whose photo (and chapter) the shared zone still holds was deleted by
    /// someone; anything else may only have left the shared zone.
    nonisolated static func linkWasDeleted(_ record: SyncRecord, zoneHolds: (SyncRecordKey) -> Bool) -> Bool {
        func holds(_ type: SyncRecordType, _ field: String) -> Bool {
            guard let id = record.fields[field]?.stringValue else { return false }
            return zoneHolds(SyncRecordKey(type, id))
        }
        switch record.type {
        case .mediaTag:
            return holds(.mediaItem, "mediaID")
        case .userGroupItem:
            return holds(.mediaItem, "mediaID") && holds(.userGroup, "groupID")
        default:
            return false
        }
    }

    /// Records whether the owner asked iCloud to delete `zoneID`'s zone and is
    /// waiting for the answer, so a lost response never recreates it.
    func setZonePendingDeletion(_ pending: Bool, zoneID: CKRecordZone.ID) throws {
        guard let slot = slotsByZoneID[zoneID] else { return }
        try slot.state.setZonePendingDeletion(pending)
        if pending, let engine { removePendingChanges(for: zoneID, from: engine) }
    }

    /// Records whether the owner asked iCloud to delete `space`'s zone and is
    /// waiting for the answer, so a lost response never recreates it.
    func setZonePendingDeletion(_ pending: Bool, space: SyncSpace = .shared) throws {
        guard let slot = slot(space: space) else { return }
        try slot.state.setZonePendingDeletion(pending)
    }

    /// Whether `start()` should queue a save of a zone. Only on the private
    /// database, only when there is no saved engine state yet, never on a
    /// push-only iPhone, and never while a deletion of the zone is pending.
    static func shouldQueueZoneSave(
        scope: SyncDatabaseScope,
        hasSavedEngineState: Bool,
        zonePendingDeletion: Bool,
        phonePushOnly: Bool = false
    ) -> Bool {
        !phonePushOnly && scope == .privateDatabase && !hasSavedEngineState && !zonePendingDeletion
    }

    /// Q5 A: creates `moments-own` on `.zoneNotFound` for explicit non-partner
    /// `phonePushOnly` `pendingSaves` only.
    static func shouldCreateOwnZoneOnZoneNotFound(
        scope: SyncDatabaseScope,
        phonePushOnly: Bool,
        hasSavedBases: Bool,
        zonePendingDeletion: Bool,
        hasPendingSaves: Bool,
        isPartner: Bool = false
    ) -> Bool {
        scope == .privateDatabase
            && !hasSavedBases
            && !zonePendingDeletion
            && (!phonePushOnly || (!isPartner && hasPendingSaves))
    }

    private func canCreatePhoneOwnZoneOnDemand(for slot: ZoneSlot) -> Bool {
        slot.kind == .own
            && slot.phonePushOnly
            && Self.shouldCreateOwnZoneOnZoneNotFound(
                scope: scope,
                phonePushOnly: true,
                hasSavedBases: !slot.state.allBaseKeys().isEmpty,
                zonePendingDeletion: slot.state.isZonePendingDeletion,
                hasPendingSaves: !slot.coordinator.pending.keys(for: .save).isEmpty,
                isPartner: slot.isPartner
            )
    }

    @discardableResult
    private func requestOnDemandPhoneOwnZoneCreation(
        for slot: ZoneSlot,
        on targetEngine: CKSyncEngine? = nil
    ) -> Bool {
        guard canCreatePhoneOwnZoneOnDemand(for: slot) else { return false }
        slot.ownZoneMissingRemotely = true
        queueZoneSaveIfNeeded(for: slot, on: targetEngine)
        return true
    }

    private func queueZoneSaveIfNeeded(for slot: ZoneSlot, on targetEngine: CKSyncEngine? = nil) {
        if let activeEngine = targetEngine ?? engine {
            let queued = activeEngine.state.pendingDatabaseChanges.contains {
                if case .saveZone(let zone) = $0 { return zone.zoneID == slot.zoneID }
                return false
            }
            if !queued {
                activeEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: slot.zoneID))])
            }
            return
        }
        #if DEBUG
        if testFakeEngineActive, let fakeBackend = testFakeSyncBackend {
            if !fakeBackend.pendingZoneSaves.contains(slot.zoneID) {
                fakeBackend.addPendingZoneSave(slot.zoneID)
            }
        }
        #endif
    }

    private func removePendingZoneSaves(for zoneID: CKRecordZone.ID) {
        if let engine {
            let zoneSaves = engine.state.pendingDatabaseChanges.filter { change in
                if case .saveZone(let zone) = change { return zone.zoneID == zoneID }
                return false
            }
            if !zoneSaves.isEmpty { engine.state.remove(pendingDatabaseChanges: zoneSaves) }
        }
        #if DEBUG
        if let fakeBackend = testFakeSyncBackend {
            fakeBackend.removePendingZoneSaves(for: zoneID)
        }
        #endif
    }

    /// Creates the `CKSyncEngine` from the freshest saved state among its
    /// registered zones. Queues `.saveZone` for any private-database zone on
    /// Mac that has no saved state yet and no pending deletion.
    func start() {
        #if DEBUG
        if engine == nil, !forgotten, let fakeBackend = testFakeSyncBackend, !testFakeEngineActive {
            if allSlotsNeedUpdate {
                for slot in slots {
                    slot.status.catchingUp = slot.state.isCatchingUpAfterRestore
                }
                publishAll()
                return
            }
            engineFetching = false
            for slot in slots {
                slot.troubles.reset()
            }
            startedFromSavedState = slots.contains { $0.state.engineState(for: scope) != nil }
            initializeSlotsForStart()
            testFakeEngineActive = true
            engineGeneration &+= 1
            directReadSharedGate.reset()
            for slot in slots {
                if !slot.recoveringCircle, Self.shouldQueueZoneSave(
                    scope: scope,
                    hasSavedEngineState: slot.state.engineState(for: scope) != nil,
                    zonePendingDeletion: slot.state.isZonePendingDeletion,
                    phonePushOnly: slot.phonePushOnly
                ) {
                    fakeBackend.addPendingZoneSave(slot.zoneID)
                }
            }
            mirrorPendingIntoEngine()
            return
        }
        #endif
        guard engine == nil, !forgotten, let database else { return }
        if allSlotsNeedUpdate {
            for slot in slots {
                slot.status.catchingUp = slot.state.isCatchingUpAfterRestore
            }
            publishAll()
            return
        }
        engineFetching = false
        for slot in slots {
            slot.troubles.reset()
        }
        let saved = loadFreshestEngineState()
        startedFromSavedState = saved != nil
        initializeSlotsForStart()
        let configuration = CKSyncEngine.Configuration(database: database, stateSerialization: saved, delegate: self)
        let engine = CKSyncEngine(configuration)
        self.engine = engine
        engineGeneration &+= 1
        directReadSharedGate.reset()

        var zoneSaves: [CKSyncEngine.PendingDatabaseChange] = []
        for slot in slots {
            if !slot.recoveringCircle, Self.shouldQueueZoneSave(
                scope: scope,
                hasSavedEngineState: slot.state.engineState(for: scope) != nil,
                zonePendingDeletion: slot.state.isZonePendingDeletion,
                phonePushOnly: slot.phonePushOnly
            ) {
                zoneSaves.append(.saveZone(CKRecordZone(zoneID: slot.zoneID)))
            }
        }
        if !zoneSaves.isEmpty {
            engine.state.add(pendingDatabaseChanges: zoneSaves)
        }
        mirrorPendingIntoEngine()
    }

    private var allSlotsNeedUpdate: Bool {
        !slots.isEmpty && slots.allSatisfy { $0.formats?.needsUpdate == true }
    }

    private func loadFreshestEngineState() -> CKSyncEngine.State.Serialization? {
        var candidates: [(date: Date, data: Data)] = []
        let fm = FileManager.default
        for slot in slots {
            guard let data = slot.state.engineState(for: scope) else { continue }
            let fileURL = slot.stateFolder.appending(path: "engine-\(scope.rawValue).state")
            let date = (try? fm.attributesOfItem(atPath: fileURL.path)[.modificationDate] as? Date) ?? .distantPast
            candidates.append((date, data))
        }
        candidates.sort { $0.date > $1.date }
        for candidate in candidates {
            if let decoded = try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: candidate.data) {
                return decoded
            }
        }
        return nil
    }

    /// Re-reads the local library and reconciles every non-push-only zone
    /// registered on this engine (`.shared` and/or `.own`). Returns own-zone
    /// media IDs and missing local preview sources for ``OwnPreviewTransport``.
    @discardableResult
    func reconcile(
        sharingScope: SharingScope?,
        ownerScopeIsCurrent: (@Sendable () -> Bool)? = nil,
        ownerSelection: (@Sendable ([SyncRecord], Set<SyncRecordKey>) -> Void)? = nil,
        localChanges: SyncLocalChanges = SyncLocalChanges(),
        isPartner: Bool = false,
        partnerOthersTrips: Set<String> = [],
        sharedZoneReady: Bool = true
    ) async -> ReconcileOutput {
        guard slots.contains(where: { !$0.phonePushOnly }) else { return ReconcileOutput() }
        store.noteLocalChanges(localChanges)
        updateVerifiedPreviewCache(for: localChanges)
        if isScaleEnabled && Self.localChangesTouchPartnerTrips(localChanges) {
            clearLocalPartnerOthersTripsCache()
        }
        guard !forgotten, ownerScopeIsCurrent?() != false else { return ReconcileOutput() }
        reconciles += 1
        let this = reconciles
        var output = ReconcileOutput()
        var phase1SharedPlan: (sharedMediaIDs: Set<String>, missingSources: [SharedPreviewProducer.Source])?
        do {
            previewOverflowMidReconcile = false
            var records = try allRecords()

            if let sharedSlot, !sharedSlot.phonePushOnly {
                let sync = sharedSlot.coordinator
                var keys = try sharedKeys(for: sharedSlot, sharingScope: sharingScope, records: records)
                var retake = false
                if !isScaleEnabled {
                    let batches = fetchedBatches
                    let made = await producePreviews(for: keys)
                    guard this == reconciles, !forgotten, ownerScopeIsCurrent?() != false else { return ReconcileOutput() }
                    retake = made > 0 || batches != fetchedBatches
                    if retake { records = try allRecords() }
                }
                if sync.putBackMoves(in: records) {
                    try saveLibrary()
                    records = try allRecords()
                    retake = true
                }
                func prepare(_ refresh: Bool) throws -> [SyncRecord] {
                    if refresh { keys = try sharedKeys(for: sharedSlot, sharingScope: sharingScope, records: records) }
                    guard isScaleEnabled else { return records }
                    let plan = prepareSharedPhase1Records(records: records, sharedKeys: &keys, slot: sharedSlot)
                    phase1SharedPlan = (plan.sharedMediaIDs, plan.missingSources)
                    return plan.records
                }
                var sharedRecords = try prepare(retake)
                if sharedSlot.state.isCatchingUpAfterRestore {
                    if try sync.finishCatchingUpAfterRestore(
                        localRecords: sharedRecords, sharedKeys: keys, saveLibrary: { try self.saveLibrary() }
                    ) {
                        records = try allRecords()
                        sharedRecords = try prepare(true)
                    }
                    if !sharedSlot.state.isCatchingUpAfterRestore {
                        sharedSlot.status.catchingUp = false
                        publish(slot: sharedSlot)
                        if sharedSlot.state.isConfirmingShareAfterRestore { onConfirmShare?() }
                    }
                }
                // Only a current scope can reopen registration.
                guard ownerScopeIsCurrent?() != false else { return ReconcileOutput() }
                ownerSelection?(sharedRecords, keys)
                sync.ownerScopeIsCurrent = ownerScopeIsCurrent
                sync.releaseHolds(outside: keys)
                if isScaleEnabled {
                    store.reconcileSharedSnapshot(keys, records: sharedRecords, scope: sharingScope,
                                                  coordinator: sync)
                } else {
                    sync.updateSharedKeys(keys, wholeLibrary: sharingScope == .wholeLibrary)
                    sync.reconcile(localRecords: sharedRecords)
                }
            }

            if let ownSlot, !ownSlot.phonePushOnly {
                // On the partner's Mac, wait until the shared zone has finished
                // a fetch before computing own-zone scope so the inviter's
                // trips are never mistaken for the partner's own trips.
                if !isPartner || sharedZoneReady {
                    let effectiveOthersTrips: Set<String>
                    if isPartner {
                        effectiveOthersTrips = partnerOthersTrips.union(
                            OwnZoneScope.receivedTrips(records: records, accounts: accounts)
                        )
                    } else {
                        effectiveOthersTrips = []
                    }
                    let ownScope = OwnZoneScope(
                        accounts: accounts,
                        othersTrips: effectiveOthersTrips,
                        coupleRitualsEnabled: isCoupleRitualsEnabled,
                        voiceMemoriesEnabled: isVoiceMemoriesEnabled
                    )
                    var ownKeys = ownScope.includedKeys(records: records)
                    if ownSlot.state.isCatchingUpAfterRestore {
                        if try ownSlot.coordinator.finishCatchingUpAfterRestore(
                            localRecords: records,
                            sharedKeys: ownKeys,
                            saveLibrary: { try self.saveLibrary() }
                        ) {
                            records = try allRecords()
                            ownKeys = ownScope.includedKeys(records: records)
                        }
                        if !ownSlot.state.isCatchingUpAfterRestore {
                            ownSlot.status.catchingUp = false
                            publish(slot: ownSlot)
                        }
                    }
                    ownSlot.coordinator.releaseHolds(outside: ownKeys)
                    ownSlot.coordinator.updateSharedKeys(ownKeys)
                    // Pass only the own-zone view to reconcile: given the whole
                    // library, `joinSharedSet` would pull the partner's photos
                    // inside a shared trip into the own zone.
                    let ownView = records.filter { ownKeys.contains($0.key) }
                    ownSlot.coordinator.reconcile(localRecords: ownView)

                    let desiredOwnMediaIDs = Set(ownKeys.lazy.filter { $0.type == .mediaItem }.map(\.id))
                    output.didReconcileOwn = true
                    output.allowStrayPreviewCleanup = !ownSlot.state.isCatchingUpAfterRestore && ownSlot.coordinator.zoneIsComplete
                    output.desiredOwnMediaIDs = desiredOwnMediaIDs
                    output.ownPreviewSources = missingPreviewSources(for: desiredOwnMediaIDs)
                }
            }

            if isDailyCirclesEnabled {
                for circleSlot in slots where !circleSlot.phonePushOnly {
                    guard case .circle(let circleID) = circleSlot.kind else { continue }
                    if circleSlot.state.isCatchingUpAfterRestore {
                        // Circle membership is local routing data. Require the
                        // server metadata and a saved library before sending.
                        guard circleSlot.coordinator.zoneIsComplete,
                              circleSlot.state.hasBase(for: SyncRecordKey(.circleMeta, circleID)),
                              circleSlot.coordinator.hasLocalCircle(id: circleID)
                        else { continue }
                        try saveLibrary()
                        try circleSlot.coordinator.flush(force: true)
                        try circleSlot.state.finishCatchingUpAfterRestore()
                        circleSlot.status.catchingUp = false
                        publish(slot: circleSlot)
                    }
                    let circleKeys = try circleKeys(for: circleID, records: records)
                    circleSlot.coordinator.releaseHolds(outside: circleKeys)
                    circleSlot.coordinator.updateSharedKeys(circleKeys)
                    let circleView = records.filter { circleKeys.contains($0.key) }
                    circleSlot.coordinator.reconcile(localRecords: circleView)
                }
            }

            try saveLibrary()
            for slot in slots where !slot.phonePushOnly {
                try slot.coordinator.flush()
                slot.troubles.savedHere(applied: false)
                notifyZoneMembership(for: slot)
            }
        } catch {
            phase1SharedPlan = nil
            noteLocalFailure(error)
        }
        mirrorPendingIntoEngine()
        if isScaleEnabled, let plan = phase1SharedPlan {
            updateSharedPreviewStream(sharedMediaIDs: plan.sharedMediaIDs, missingSources: plan.missingSources)
        }
        return output
    }

    /// The iPhone's push-only pass before sending: never reconciles and never
    /// works out a sharing scope. Hands explicit local saves and hand
    /// deletions to every push-only slot's ``PhoneSyncWriter``.
    func phoneSyncPrepare(
        saved: Set<SyncRecordKey>,
        deleted: Set<SyncRecordKey>,
        localChanges: SyncLocalChanges = SyncLocalChanges(),
        partnerOthersTrips: Set<String> = [],
        sharedZoneReady: Bool = true
    ) async {
        let phoneSlots = slots.filter { slot in
            guard slot.phoneWriter != nil else { return false }
            if slot.kind == .own && slot.isPartner {
                return sharedZoneReady && (slot.sharedZoneReadyProvider?() ?? true)
            }
            return true
        }
        guard !forgotten, !phoneSlots.isEmpty else { return }
        do {
            var allSaved = saved
            var allDeleted = deleted
            var needsCatchUp = phoneSlots.contains { !$0.didPhoneLaunchCatchUp && !isOwnerSharedSlotAwaitingInitialFetch($0) }
            if !localChanges.isEmpty {
                if localChanges.isKnown {
                    let resolved = try store.resolveLocalChanges(localChanges)
                    allSaved.formUnion(resolved.saved)
                    allDeleted.formUnion(resolved.deleted)
                    allSaved.subtract(allDeleted)
                    if resolved.unknownRows { needsCatchUp = true }
                } else {
                    needsCatchUp = true
                }
            }
            if isScaleEnabled {
                let keysTouchPartnerTrips = allSaved.contains { $0.type == .mediaItem || $0.type == .trip }
                    || allDeleted.contains { $0.type == .mediaItem || $0.type == .trip }
                if keysTouchPartnerTrips || (!localChanges.isEmpty && Self.localChangesTouchPartnerTrips(localChanges)) || needsCatchUp {
                    clearLocalPartnerOthersTripsCache()
                }
            }
            if !allSaved.isEmpty || !allDeleted.isEmpty {
                let previewMediaIDs = Set(allSaved.compactMap { $0.type == .mediaItem ? $0.id : ($0.type == .previewAsset ? SwiftDataSyncStore.mediaID(previewID: $0.id) : nil) })
                if !previewMediaIDs.isEmpty { store.refreshPreviews(mediaIDs: previewMediaIDs) }
                for slot in phoneSlots {
                    refreshPartnerOthersTrips(for: slot, extraOthersTrips: partnerOthersTrips)
                    store.withApplyCircleID(dailyCircleID(for: slot)) {
                        slot.phoneWriter?.saved(allSaved, deleted: allDeleted)
                    }
                }
            }
            if needsCatchUp {
                let (records, epochBeforeRead) = try allRecordsWithoutPreviewsForPhoneCatchUp()
                for slot in phoneSlots {
                    refreshPartnerOthersTrips(for: slot, preloadedRecords: records, preloadedEpoch: epochBeforeRead, extraOthersTrips: partnerOthersTrips)
                    let suppressSharedTrips = isOwnerSharedSlotAwaitingInitialFetch(slot)
                    slot.sharedCatchUpGate.suppressOwnerSharedTrips = suppressSharedTrips
                    defer { slot.sharedCatchUpGate.suppressOwnerSharedTrips = false }
                    store.withApplyCircleID(dailyCircleID(for: slot)) {
                        slot.phoneWriter?.catchUp(localRecords: records)
                    }
                    if !suppressSharedTrips {
                        slot.didPhoneLaunchCatchUp = true
                    }
                }
            }
            sharedSlot?.phoneWriter?.refreshRemovals(force: false)
            try saveLibrary()
            for slot in phoneSlots {
                try slot.coordinator.flush()
                slot.troubles.savedHere(applied: false)
            }
        } catch {
            noteLocalFailure(error)
        }
        mirrorPendingIntoEngine()
    }

    /// Owner-only iPhone explicit push of chosen trips and their `SharingScopeResolver`
    /// subgraph into `moments-shared`, backfilling missing previews without ever emitting deletes.
    @discardableResult
    func phoneShareTrips(
        _ tripIDs: Set<String>,
        fetchMissingPreview: (@Sendable (String) async -> URL?)? = nil
    ) async -> Set<SyncRecordKey> {
        guard !forgotten, !tripIDs.isEmpty, scope == .privateDatabase,
              let sharedSlot, sharedSlot.phonePushOnly,
              let writer = sharedSlot.phoneWriter, writer.rule.libraryWritePolicy.isOwner else { return [] }
        do {
            var records = try allRecords()
            if let fetchMissingPreview {
                let missing = records.compactMap { r -> String? in
                    guard r.type == .mediaItem, r.fields["deletedAt"] == nil,
                          accounts.role(of: r.fields["ownerAccountID"]?.stringValue) == .me,
                          let tid = r.fields["tripID"]?.stringValue, tripIDs.contains(tid),
                          !SharedPreviewFiles.isNonEmptyFile(at: previews.url(mediaID: r.id)) else { return nil }
                    return r.id
                }.sorted()
                if !missing.isEmpty {
                    var fetchedIDs = Set<String>()
                    for start in stride(from: 0, to: missing.count, by: 4) {
                        guard !forgotten else { return [] }
                        let slice = missing[start..<min(start + 4, missing.count)]
                        let done: [String] = await withTaskGroup(of: String?.self) { group in
                            for id in slice {
                                group.addTask {
                                    guard let url = await fetchMissingPreview(id), SharedPreviewFiles.isNonEmptyFile(at: url) else { return nil }
                                    return id
                                }
                            }
                            var ids: [String] = []
                            for await id in group { if let id { ids.append(id) } }
                            return ids
                        }
                        fetchedIDs.formUnion(done)
                    }
                    guard !forgotten else { return [] }
                    if !fetchedIDs.isEmpty { store.refreshPreviews(mediaIDs: fetchedIDs); records = try allRecords() }
                }
            }
            let targetTrips = tripIDs.intersection(writer.rule.libraryWritePolicy.ownerSharedTripIDs)
            if !targetTrips.isEmpty, !sharedSlot.coordinator.heldBackKeys.isEmpty {
                let eligible = records.filter {
                    if $0.type == .mediaItem { return $0.fields["deletedAt"] == nil && accounts.role(of: $0.fields["ownerAccountID"]?.stringValue) == .me }
                    if $0.type == .previewAsset { if case .asset(let ref)? = $0.fields["preview"] { return ref.byteCount > 0 }; return false }
                    return true
                }
                let byKey = Dictionary(eligible.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
                let subgraph = SharingScopeResolver.includedKeys(
                    scope: .selectedTrips(targetTrips), records: eligible, sharedDailyMomentIDs: [],
                    coupleRitualsEnabled: isCoupleRitualsEnabled, voiceMemoriesEnabled: isVoiceMemoriesEnabled
                ).filter { $0.type != .milestoneDate && $0.type != .wishlistPlace && !($0.type == .timeCapsule && byKey[$0]?.fields["mediaID"] == nil) }
                sharedSlot.coordinator.releaseHolds(outside: sharedSlot.coordinator.heldBackKeys.subtracting(subgraph))
            }
            var queued = Set<SyncRecordKey>()
            store.withApplyCircleID(dailyCircleID(for: sharedSlot)) { queued = writer.shareTrips(tripIDs, localRecords: records) }
            try saveLibrary(); try sharedSlot.coordinator.flush()
            sharedSlot.troubles.savedHere(applied: false); notifyZoneMembership(for: sharedSlot); mirrorPendingIntoEngine()
            return queued
        } catch {
            noteLocalFailure(error, slot: sharedSlot); mirrorPendingIntoEngine()
            return []
        }
    }

    func setPhoneRemovalIDs(_ provider: @escaping @Sendable () -> PhoneSyncWriter.RemovalScope) {
        guard !forgotten, scope == .privateDatabase, let sharedSlot, let writer = sharedSlot.phoneWriter,
              writer.rule.libraryWritePolicy.isOwner else { return }
        // A private database normally starts complete. The phone must first
        // see the other chapters before deciding which references can go.
        sharedSlot.coordinator.zoneIsComplete = false
        writer.ownerRemovalScope = provider
        writer.refreshRemovals()
    }

    /// Owner-only iPhone explicit removal of chosen trips from `moments-shared` ONLY.
    @discardableResult
    func phoneUnshareTrips(_ tripIDs: Set<String>, remainingSharedTripIDs: Set<String>) async -> Set<SyncRecordKey> {
        guard !forgotten, !tripIDs.isEmpty, scope == .privateDatabase,
              let sharedSlot, sharedSlot.phonePushOnly,
              let writer = sharedSlot.phoneWriter, writer.rule.libraryWritePolicy.isOwner else { return [] }
        do {
            let dailyIDs = (try? sharedDailyMomentIDs()) ?? []
            var removed = Set<SyncRecordKey>()
            store.withApplyCircleID(dailyCircleID(for: sharedSlot)) {
                removed = writer.unshareTrips(tripIDs, remainingSharedTripIDs: remainingSharedTripIDs, sharedDailyMomentIDs: dailyIDs)
            }
            try saveLibrary(); try sharedSlot.coordinator.flush()
            sharedSlot.troubles.savedHere(applied: false); notifyZoneMembership(for: sharedSlot); mirrorPendingIntoEngine()
            return removed
        } catch {
            noteLocalFailure(error, slot: sharedSlot); mirrorPendingIntoEngine()
            return []
        }
    }

    private func isOwnerSharedSlotAwaitingInitialFetch(_ slot: ZoneSlot) -> Bool {
        slot.kind == .partnerShared && slot.status.isInitialFetch && slot.phoneWriter?.rule.libraryWritePolicy.isOwner == true
    }

    private func phoneCatchUp(for slot: ZoneSlot) {
        guard !forgotten, let phoneWriter = slot.phoneWriter else { return }
        if slot.kind == .own, slot.isPartner, !(slot.sharedZoneReadyProvider?() ?? true) { return }
        do {
            let (records, epochBeforeRead) = try allRecordsWithoutPreviewsForPhoneCatchUp()
            refreshPartnerOthersTrips(for: slot, preloadedRecords: records, preloadedEpoch: epochBeforeRead)
            let suppressSharedTrips = isOwnerSharedSlotAwaitingInitialFetch(slot)
            slot.sharedCatchUpGate.suppressOwnerSharedTrips = suppressSharedTrips
            defer { slot.sharedCatchUpGate.suppressOwnerSharedTrips = false }
            store.withApplyCircleID(dailyCircleID(for: slot)) {
                phoneWriter.catchUp(localRecords: records)
            }
            if !suppressSharedTrips {
                slot.didPhoneLaunchCatchUp = true
            }
            phoneWriter.refreshRemovals(force: false)
            try saveLibrary()
            try slot.coordinator.flush()
            slot.troubles.savedHere(applied: false)
        } catch {
            noteLocalFailure(error, slot: slot)
        }
        mirrorPendingIntoEngine()
    }

    private func allRecordsWithoutPreviewsForPhoneCatchUp() throws -> (records: [SyncRecord], epoch: UInt64) {
        let epochBeforeRead: UInt64
        if isScaleEnabled, let provider = partnerTripsEpochProvider {
            let epoch = provider()
            if epoch != lastObservedPartnerTripsEpoch {
                lastObservedPartnerTripsEpoch = epoch
                store.snapshot.invalidate()
            }
            epochBeforeRead = epoch
        } else {
            epochBeforeRead = 0
        }
        let records = try store.allRecordsWithoutPreviews()
        return (records, epochBeforeRead)
    }

    private func refreshPartnerOthersTrips(
        for slot: ZoneSlot,
        preloadedRecords: [SyncRecord]? = nil,
        preloadedEpoch: UInt64? = nil,
        extraOthersTrips: Set<String> = []
    ) {
        guard slot.kind == .own, slot.phonePushOnly else { return }
        var trips = (slot.othersTripsProvider?() ?? []).union(extraOthersTrips)
        if slot.isPartner {
            if let preloadedRecords {
                let received = OwnZoneScope.receivedTrips(records: preloadedRecords, accounts: accounts)
                if isScaleEnabled {
                    let epochBefore = preloadedEpoch ?? (partnerTripsEpochProvider?() ?? 0)
                    let epochAfter = partnerTripsEpochProvider?() ?? epochBefore
                    if epochBefore == epochAfter {
                        slot.cachedPartnerOthersTrips = received
                        slot.cachedPartnerOthersTripsEpoch = epochBefore
                    } else {
                        slot.cachedPartnerOthersTrips = nil
                    }
                }
                trips.formUnion(received)
            } else if isScaleEnabled {
                let epochBefore = partnerTripsEpochProvider?() ?? 0
                if let cached = slot.cachedPartnerOthersTrips, slot.cachedPartnerOthersTripsEpoch == epochBefore {
                    trips.formUnion(cached)
                } else {
                    let fetched = fetchPartnerOthersTripsFromStore()
                    let epochAfter = partnerTripsEpochProvider?() ?? epochBefore
                    if epochBefore == epochAfter {
                        slot.cachedPartnerOthersTrips = fetched
                        slot.cachedPartnerOthersTripsEpoch = epochBefore
                    } else {
                        slot.cachedPartnerOthersTrips = nil
                    }
                    trips.formUnion(fetched)
                }
            } else {
                #if DEBUG
                partnerOthersTripsFetchCount += 1
                #endif
                let items = (try? context.fetch(FetchDescriptor<MediaItem>())) ?? []
                for item in items where accounts.role(of: item.ownerAccountID) == .partner {
                    if let tripID = item.tripID ?? item.trip?.id {
                        trips.insert(tripID)
                    }
                }
            }
        }
        slot.partnerTripsBox.othersTrips = trips
    }

    private func fetchPartnerOthersTripsFromStore() -> Set<String> {
        #if DEBUG
        partnerOthersTripsFetchCount += 1
        #endif
        var descriptor: FetchDescriptor<MediaItem>
        if let partnerID = accounts.partnerAccountID {
            let partnerOpt: String? = partnerID
            descriptor = FetchDescriptor<MediaItem>(
                predicate: #Predicate<MediaItem> { $0.ownerAccountID == partnerOpt }
            )
        } else {
            let localAlias: String? = SyncAccountMap.localAlias
            let currentID: String? = accounts.currentAccountID
            descriptor = FetchDescriptor<MediaItem>(
                predicate: #Predicate<MediaItem> {
                    $0.ownerAccountID != nil && $0.ownerAccountID != localAlias && $0.ownerAccountID != currentID
                }
            )
        }
        descriptor.propertiesToFetch = [\.ownerAccountID, \.tripID]
        let items = (try? context.fetch(descriptor)) ?? []
        var found = Set<String>()
        for item in items where accounts.role(of: item.ownerAccountID) == .partner {
            if let tripID = item.tripID ?? item.trip?.id {
                found.insert(tripID)
            }
        }
        return found
    }

    private static func localChangesTouchPartnerTrips(_ changes: SyncLocalChanges) -> Bool {
        guard changes.isKnown else { return true }
        let mediaName = String(describing: MediaItem.self)
        let tripName = String(describing: Trip.self)
        return changes.saved.contains { $0.entityName == mediaName || $0.entityName == tripName }
            || changes.deleted.contains { $0.entityName == mediaName || $0.entityName == tripName }
    }

    private func clearLocalPartnerOthersTripsCache() {
        for slot in slots {
            slot.cachedPartnerOthersTrips = nil
        }
    }

    func invalidatePartnerOthersTripsCache() {
        clearLocalPartnerOthersTripsCache()
        onPartnerTripsChanged?()
    }

    /// The library plus every preview in the shared zone whose file is here.
    private func allRecords() throws -> [SyncRecord] {
        var records = try store.allRecords()
        if let sharedSlot {
            let listed = Set(records.lazy.filter { $0.type == .previewAsset }.map(\.key))
            for key in sharedSlot.state.allBaseKeys() where key.type == .previewAsset && !listed.contains(key) {
                if let preview = store.previewRecord(id: key.id) { records.append(preview) }
            }
        }
        return records
    }

    private func dailyCircleID(for slot: ZoneSlot) -> String? {
        slot.kind.dailyCircleID
    }

    /// Rejects cross-zone inbound daily records and flag-disabled own-zone
    /// recipient-binding records before they can enter `slot.state.base` or
    /// overwrite/link against local rows.
    private func inboundRecordMatchesSlot(_ record: SyncRecord, slot: ZoneSlot) -> Bool {
        let wireID = record.fields[SyncSchema.idField]?.stringValue ?? record.id
        if !isCoupleRitualsEnabled {
            if record.type.isCoupleRitualType { return false }
            if slot.kind == .own,
               record.type == .peopleGroup,
               CrossDeviceSyncKeys.decisionKey(fromSyncedRecordID: wireID) == CrossDeviceSyncKeys.capsuleOpenedIDsKey {
                return false
            }
        }
        if !isVoiceMemoriesEnabled && record.type.isVoiceMemoryType { return false }
        if slot.kind == .own,
           !isDailyCirclesEnabled,
           record.type == .peopleGroup,
           CrossDeviceSyncKeys.decisionKey(fromSyncedRecordID: wireID) == CrossDeviceSyncKeys.personRecipientBindingsKey {
            return false
        }
        guard let expectedCircleID = dailyCircleID(for: slot) else { return true }
        let localID = accounts.localID(wireID, type: record.type)
        switch record.type {
        case .circleMeta:
            if case .circle(let circleID) = slot.kind {
                return localID == circleID
            }
            return false
        case .dailyMoment:
            if let existing = try? SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == localID }, in: context),
               !existing.circleID.isEmpty, existing.circleID != expectedCircleID {
                return false
            }
            return true
        case .dailyReply:
            if let momentID = record.string("dailyMomentID"),
               let parent = try? SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == momentID }, in: context),
               !parent.circleID.isEmpty, parent.circleID != expectedCircleID {
                return false
            }
            if let existing = try? SyncModelCoding.find(DailyReply.self, #Predicate { $0.id == localID }, in: context) {
                let existingMomentID = existing.dailyMomentID
                if let existingParent = try? SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == existingMomentID }, in: context),
                   !existingParent.circleID.isEmpty, existingParent.circleID != expectedCircleID {
                    return false
                }
            }
            return true
        case .dailyReaction:
            if let momentID = record.string("dailyMomentID"),
               let parent = try? SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == momentID }, in: context),
               !parent.circleID.isEmpty, parent.circleID != expectedCircleID {
                return false
            }
            if let existing = try? SyncModelCoding.find(DailyReaction.self, #Predicate { $0.id == localID }, in: context) {
                let existingMomentID = existing.dailyMomentID
                if let existingParent = try? SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == existingMomentID }, in: context),
                   !existingParent.circleID.isEmpty, existingParent.circleID != expectedCircleID {
                    return false
                }
            }
            return true
        default:
            return true
        }
    }

    #if DEBUG
    private var injectedSharedDailyFetchError: (() -> Error?)?

    func testSetSharedDailyFetchError(_ provider: (() -> Error?)?) {
        injectedSharedDailyFetchError = provider
    }
    #endif

    private func sharedDailyMomentIDs() throws -> Set<String> {
        #if DEBUG
        if let error = injectedSharedDailyFetchError?() { throw error }
        #endif
        let coupleID = SyncModelCoding.coupleCircleID
        var descriptor = FetchDescriptor<DailyMoment>(predicate: #Predicate { $0.circleID == coupleID })
        descriptor.propertiesToFetch = [\.id]
        let moments = try context.fetch(descriptor)
        return Set(moments.map(\.id))
    }

    private func circleKeys(for circleID: String, records: [SyncRecord]) throws -> Set<SyncRecordKey> {
        var descriptor = FetchDescriptor<DailyMoment>(predicate: #Predicate { $0.circleID == circleID })
        descriptor.propertiesToFetch = [\.id]
        let momentIDs = Set(try context.fetch(descriptor).map(\.id))
        var keys = Set<SyncRecordKey>()
        for record in records where record.type.spaces.contains(.circle) {
            switch record.type {
            case .circleMeta where record.id == circleID:
                keys.insert(record.key)
            case .dailyMoment where momentIDs.contains(record.id):
                keys.insert(record.key)
            case .dailyReply, .dailyReaction:
                if let momentID = record.string("dailyMomentID"), momentIDs.contains(momentID) {
                    keys.insert(record.key)
                }
            default:
                break
            }
        }
        return keys
    }

    private func sharedKeys(for slot: ZoneSlot, sharingScope: SharingScope?, records: [SyncRecord]) throws -> Set<SyncRecordKey> {
        // Scope additions queue saves directly. Never seed a retained
        // inbox post. Keep existing bases in scope while held, since a scope
        // removal would instead ask the server to delete them.
        let coupleDailyIDs = try sharedDailyMomentIDs().filter {
            !$0.hasPrefix("share-") || slot.state.hasBase(for: SyncRecordKey(.dailyMoment, $0))
        }
        let coupleRituals = isCoupleRitualsEnabled
        let voiceMemories = isVoiceMemoriesEnabled
        if let sharingScope {
            return SharingScopeResolver.includedKeys(
                scope: sharingScope,
                records: records,
                sharedDailyMomentIDs: coupleDailyIDs,
                coupleRitualsEnabled: coupleRituals,
                voiceMemoriesEnabled: voiceMemories
            )
        }
        let trips = Set(records.filter { $0.type == .trip && slot.coordinator.isInZone($0.key) }.map(\.id))
        return SharingScopeResolver.includedKeys(
            scope: .selectedTrips(trips),
            records: records,
            sharedDailyMomentIDs: coupleDailyIDs,
            coupleRitualsEnabled: coupleRituals,
            voiceMemoriesEnabled: voiceMemories
        )
    }

    private func drainPreviewPresenceForgotLog() {
        if let forgotten = SharedPreviewFiles.presence.forgottenMediaIDs(since: &previewPresenceToken) {
            if !forgotten.isEmpty {
                verifiedPreviewReadyMediaIDs.subtract(forgotten)
                if isScaleEnabled { store.refreshPreviews(mediaIDs: forgotten) }
            }
        } else {
            verifiedPreviewReadyMediaIDs.removeAll(keepingCapacity: true)
            if isScaleEnabled {
                store.invalidatePreviewCache()
                previewOverflowMidReconcile = true
            }
        }
    }

    private func updateVerifiedPreviewCache(for localChanges: SyncLocalChanges) {
        drainPreviewPresenceForgotLog()
        guard !verifiedPreviewReadyMediaIDs.isEmpty else { return }
        if !localChanges.isKnown {
            verifiedPreviewReadyMediaIDs.removeAll(keepingCapacity: true)
            return
        }
        let mediaEntityName = String(describing: MediaItem.self)
        if localChanges.deleted.contains(where: { $0.entityName == mediaEntityName }) {
            verifiedPreviewReadyMediaIDs.removeAll(keepingCapacity: true)
            return
        }
        let savedMediaPIDs = localChanges.saved.filter { $0.entityName == mediaEntityName }
        guard !savedMediaPIDs.isEmpty else { return }
        // Fetch by persistent ID in chunks instead of calling `context.model(for:)`,
        // which would fault-crash if a remote sync deleted the row before reconcile ran.
        let pidList = Array(savedMediaPIDs)
        for start in stride(from: 0, to: pidList.count, by: 200) {
            let chunk = Array(pidList[start..<min(start + 200, pidList.count)])
            let descriptor = FetchDescriptor<MediaItem>(
                predicate: #Predicate<MediaItem> { chunk.contains($0.persistentModelID) }
            )
            guard let found = try? context.fetch(descriptor), found.count == chunk.count else {
                verifiedPreviewReadyMediaIDs.removeAll(keepingCapacity: true)
                return
            }
            for item in found {
                verifiedPreviewReadyMediaIDs.remove(item.id)
            }
        }
    }

    private func missingPreviewSources(
        for mediaIDs: Set<String>,
        prioritized: Bool = false
    ) -> [SharedPreviewProducer.Source] {
        guard !mediaIDs.isEmpty else { return [] }
        // Drain forgotLog again in case a preview was evicted across an `await`
        // suspension (such as `producePreviews` earlier in the same reconcile).
        drainPreviewPresenceForgotLog()
        let unchecked: Set<String>
        if verifiedPreviewReadyMediaIDs.isEmpty {
            unchecked = mediaIDs
        } else {
            unchecked = mediaIDs.filter { !verifiedPreviewReadyMediaIDs.contains($0) }
        }
        guard !unchecked.isEmpty else { return [] }
        let shared = SyncModelCoding.sharedSourceRaw
        var sources: [SharedPreviewProducer.Source] = []
        var sortMeta: [String: (isCover: Bool, captureDate: Date)] = [:]
        let coverIDs: Set<String> = prioritized ? Set(((try? CrossDeviceCoverSync.coverChoices(in: context)) ?? [:]).values) : []
        for item in ChunkedFetch.items(withIDs: unchecked, context: context) {
            if item.sourceRaw == shared {
                verifiedPreviewReadyMediaIDs.insert(item.id)
                continue
            }
            let url = previews.url(mediaID: item.id)
            switch SharedPreviewProducer.previewFileStatus(
                at: url,
                originalWidth: item.width,
                originalHeight: item.height
            ) {
            case .valid:
                verifiedPreviewReadyMediaIDs.insert(item.id)
            case .missing, .degraded:
                sources.append(
                    SharedPreviewProducer.Source(
                        mediaID: item.id,
                        photosLocalIdentifier: item.photosLocalIdentifier,
                        bookmark: item.originalBookmarkData,
                        pixelWidth: item.width,
                        pixelHeight: item.height
                    )
                )
                if prioritized { sortMeta[item.id] = (coverIDs.contains(item.id), item.captureDate ?? .distantPast) }
            }
        }
        if prioritized {
            sources.sort { lhs, rhs in
                let lm = sortMeta[lhs.mediaID] ?? (false, .distantPast)
                let rm = sortMeta[rhs.mediaID] ?? (false, .distantPast)
                if lm.isCover != rm.isCover { return lm.isCover }
                if lm.captureDate < rm.captureDate { return false }
                if rm.captureDate < lm.captureDate { return true }
                return lhs.mediaID < rhs.mediaID
            }
        }
        return sources
    }

    private func prepareSharedPhase1Records(
        records: [SyncRecord],
        sharedKeys: inout Set<SyncRecordKey>,
        slot: ZoneSlot
    ) -> (records: [SyncRecord], sharedMediaIDs: Set<String>, missingSources: [SharedPreviewProducer.Source]) {
        let sharedMediaIDs = Set(sharedKeys.lazy.filter { $0.type == .mediaItem }.map(\.id))
        var missingSources = missingPreviewSources(for: sharedMediaIDs, prioritized: true)
        let missingKeys = Set(missingSources.map { SyncRecordKey(.previewAsset, SharedPreview.recordID(mediaID: $0.mediaID)) })

        var sharedRecords = records
        var presentPreviewKeys = Set<SyncRecordKey>()
        var hasDegraded = false
        for record in sharedRecords where record.type == .previewAsset {
            if missingKeys.contains(record.key) {
                hasDegraded = true
            } else {
                presentPreviewKeys.insert(record.key)
            }
        }
        if hasDegraded {
            sharedRecords.removeAll { $0.type == .previewAsset && missingKeys.contains($0.key) }
            sharedKeys.subtract(missingKeys)
        }
        if previewOverflowMidReconcile {
            previewOverflowMidReconcile = false
            // A forgotLog overflow occurred after `allRecords()` ran: replace any stale
            // preview records in-place with fresh on-disk metadata.
            for index in sharedRecords.indices where sharedRecords[index].type == .previewAsset {
                let key = sharedRecords[index].key
                if let fresh = store.previewRecord(id: key.id) {
                    sharedRecords[index] = fresh
                }
            }
        }

        // Preserve cloud PreviewAsset bases when local files are missing/degraded so
        // Phase 1 never emits remote preview deletes, and pick up any valid previews
        // written concurrently between `allRecords()` and `missingPreviewSources`
        // (even for brand-new first-share photos with `hasBase == false`).
        var needBase: [SyncRecordKey] = []
        var checkDiskMediaIDs: [String] = []
        for mediaID in sharedMediaIDs {
            let key = SyncRecordKey(.previewAsset, SharedPreview.recordID(mediaID: mediaID))
            guard !presentPreviewKeys.contains(key) else { continue }
            if missingKeys.contains(key) {
                if slot.state.hasBase(for: key) {
                    needBase.append(key)
                }
            } else {
                checkDiskMediaIDs.append(mediaID)
            }
        }
        if !checkDiskMediaIDs.isEmpty {
            store.refreshPreviews(mediaIDs: Set(checkDiskMediaIDs))
            var recoveredMissing = Set<String>()
            for mediaID in checkDiskMediaIDs {
                let key = SyncRecordKey(.previewAsset, SharedPreview.recordID(mediaID: mediaID))
                if let fresh = store.previewRecord(id: key.id) {
                    sharedRecords.append(fresh)
                    sharedKeys.insert(key)
                    presentPreviewKeys.insert(key)
                } else {
                    verifiedPreviewReadyMediaIDs.remove(mediaID)
                    recoveredMissing.insert(mediaID)
                    if slot.state.hasBase(for: key) {
                        needBase.append(key)
                    }
                }
            }
            if !recoveredMissing.isEmpty {
                missingSources.append(contentsOf: missingPreviewSources(for: recoveredMissing, prioritized: true))
            }
        }
        for key in needBase.sorted(by: { SyncStateStore.shardIndex($0) < SyncStateStore.shardIndex($1) }) {
            if let base = slot.state.base(for: key) {
                sharedRecords.append(base)
                sharedKeys.insert(key)
            }
        }
        return (sharedRecords, sharedMediaIDs, missingSources)
    }

    private func updateSharedPreviewStream(
        sharedMediaIDs: Set<String>,
        missingSources: [SharedPreviewProducer.Source]
    ) {
        latestSharedMediaIDs = sharedMediaIDs
        guard !forgotten else {
            cancelSharedPreviewStream()
            return
        }
        if sharedPreviewStreamTask != nil {
            if sharedMediaIDs.isEmpty {
                cancelSharedPreviewStream()
                return
            }
            if sharedPreviewStreamRemaining.isDisjoint(with: sharedMediaIDs) {
                // Every remaining in-flight target left the shared scope (e.g. Trip A swapped
                // for Trip B): cancel the stale stream immediately and fall through to start
                // streaming the new shared trip's missing previews.
                cancelSharedPreviewStream()
            } else {
                for source in missingSources where !sharedPreviewStreamRemaining.contains(source.mediaID) {
                    if pendingSharedPreviewSources[source.mediaID] == nil {
                        pendingSharedPreviewOrder.append(source.mediaID)
                    }
                    pendingSharedPreviewSources[source.mediaID] = source
                }
                return
            }
        }
        guard !missingSources.isEmpty else { return }
        sharedPreviewStreamGeneration &+= 1
        let generation = sharedPreviewStreamGeneration
        sharedPreviewStreamRemaining = Set(missingSources.map(\.mediaID))
        let previews = self.previews
        sharedPreviewStreamTask = Task { [weak self] in
            var batchSources = missingSources
            while !Task.isCancelled, !batchSources.isEmpty {
                _ = await SharedPreviewProducer.produceStreaming(
                    batchSources,
                    into: previews,
                    reportExistingValid: true
                ) { [weak self] producedIDs in
                    guard let self else { return false }
                    return await self.enqueueProducedSharedPreviews(producedIDs, generation: generation)
                }
                guard let self, !Task.isCancelled else { break }
                batchSources = await self.nextSharedPreviewBatchOrFinish(generation: generation)
            }
            if Task.isCancelled {
                await self?.clearSharedPreviewStreamIfMatching(generation: generation)
            }
        }
    }

    private func enqueueProducedSharedPreviews(_ mediaIDs: [String], generation: UInt64) async -> Bool {
        guard !forgotten, generation == sharedPreviewStreamGeneration, let sharedSlot, !sharedSlot.phonePushOnly else { return false }
        let relevant = mediaIDs.filter { latestSharedMediaIDs.contains($0) }
        sharedPreviewStreamRemaining.subtract(mediaIDs)
        if !relevant.isEmpty {
            store.refreshPreviews(mediaIDs: Set(relevant))
            var enqueuedAny = false
            for mediaID in relevant {
                let key = SyncRecordKey(.previewAsset, SharedPreview.recordID(mediaID: mediaID))
                if sharedSlot.state.hasBase(for: key),
                   let base = sharedSlot.state.base(for: key),
                   let current = store.previewRecord(id: key.id),
                   base.fields["preview"] == current.fields["preview"] {
                    continue
                }
                sharedSlot.coordinator.localRecordChanged(key)
                enqueuedAny = true
            }
            if enqueuedAny {
                sharedPreviewEnqueueSequence &+= 1
                if libraryOwesASave {
                    _ = saveLocal()
                } else {
                    do {
                        try sharedSlot.coordinator.flush()
                        sharedSlot.troubles.savedHere(applied: false)
                    } catch {
                        noteLocalFailure(error)
                    }
                }
                publish(slot: sharedSlot)
                mirrorPendingIntoEngine(for: sharedSlot)
            }
            #if DEBUG
            if let observer = testSharedPreviewBatchObserver {
                await observer(relevant)
            }
            #endif
        }
        return !forgotten && generation == sharedPreviewStreamGeneration && !latestSharedMediaIDs.isEmpty
    }

    private func nextSharedPreviewBatchOrFinish(generation: UInt64) -> [SharedPreviewProducer.Source] {
        guard !forgotten, generation == sharedPreviewStreamGeneration else { return [] }
        let next = pendingSharedPreviewOrder.compactMap { id -> SharedPreviewProducer.Source? in
            latestSharedMediaIDs.contains(id) ? pendingSharedPreviewSources[id] : nil
        }
        pendingSharedPreviewSources.removeAll(keepingCapacity: false)
        pendingSharedPreviewOrder.removeAll(keepingCapacity: false)
        if next.isEmpty {
            sharedPreviewStreamTask = nil
            sharedPreviewStreamRemaining.removeAll(keepingCapacity: false)
            return []
        }
        sharedPreviewStreamRemaining = Set(next.map(\.mediaID))
        return next
    }

    private func clearSharedPreviewStreamIfMatching(generation: UInt64) {
        guard generation == sharedPreviewStreamGeneration else { return }
        sharedPreviewStreamTask = nil
        sharedPreviewStreamRemaining.removeAll(keepingCapacity: false)
        pendingSharedPreviewSources.removeAll(keepingCapacity: false)
        pendingSharedPreviewOrder.removeAll(keepingCapacity: false)
    }

    private func cancelSharedPreviewStream() {
        sharedPreviewStreamGeneration &+= 1
        sharedPreviewStreamTask?.cancel()
        clearSharedPreviewStreamIfMatching(generation: sharedPreviewStreamGeneration)
    }

    @discardableResult
    func waitForSharedPreviewStream() async -> Bool {
        var waited = false
        while let task = sharedPreviewStreamTask {
            waited = true
            await task.value
        }
        return waited || (sharedPreviewEnqueueSequence != lastSentSharedPreviewSequence)
    }

    /// Previews for shared photos whose original is on this Mac.
    private func producePreviews(for keys: Set<SyncRecordKey>) async -> Int {
        let mediaIDs = Set(keys.lazy.filter { $0.type == .mediaItem }.map(\.id))
        let sources = missingPreviewSources(for: mediaIDs)
        guard !sources.isEmpty else { return 0 }
        let made = await SharedPreviewProducer.produce(sources, into: previews)
        store.refreshPreviews(mediaIDs: Set(sources.map(\.mediaID)))
        return made
    }

    /// Sends without waiting out a full iCloud's hold.
    func tryNow() {
        guard storageHold.isFull else { return }
        storageHold.tryNow()
        mirrorPendingIntoEngine()
    }

    /// One pass of the engine. `readZone` reads every registered zone directly
    /// first. Returns false when no pass ran.
    @discardableResult
    func syncNow(readZone: Bool = false) async -> Bool {
        guard !forgotten else { return false }
        if allSlotsNeedUpdate {
            stopIfUpdateNeeded()
            publishAll()
            return false
        }
        // Give unresolved exits the first open slot. Even an empty
        // incremental read below renews the zone cooldown.
        let generation = engineGeneration
        await verifyOwnerExits()
        guard generation == engineGeneration, !forgotten else { return false }
        #if DEBUG
        if engine == nil, testFakeEngineActive, let fakeBackend = testFakeSyncBackend {
            return await syncNowWithFakeBackend(fakeBackend, readZone: readZone)
        }
        #endif
        guard let engine else { return false }
        for slot in slots {
            slot.status.isSyncing = true
        }
        publishAll()
        if readZone || anySlotFormatsWaitForARead || anySlotNeedsPhoneOwnZoneProbe || slots.contains(where: \.recoveringCircle) {
            await readZoneDirectly()
            guard self.engine === engine else {
                for slot in slots { slot.status.isSyncing = false }
                publishAll()
                return false
            }
        }
        inSyncNowPass = true
        onDemandOwnZoneCreatedInPass = false
        defer {
            inSyncNowPass = false
            onDemandOwnZoneCreatedInPass = false
        }
        let previewSeqBeforePass = sharedPreviewEnqueueSequence
        do {
            try await Self.runPass(on: engine)
            if self.engine === engine, onDemandOwnZoneCreatedInPass {
                onDemandOwnZoneCreatedInPass = false
                await readZoneDirectly()
                if self.engine === engine,
                   !allSlotsNeedUpdate,
                   !engine.state.pendingRecordZoneChanges.isEmpty {
                    try await Self.outsideDelegateCallbacks {
                        do {
                            try await engine.sendChanges()
                        } catch {
                            throw PassFailure(pass: .send, error: error)
                        }
                    }
                }
            }
            if self.engine === engine {
                lastSentSharedPreviewSequence = previewSeqBeforePass
                let now = Date.now
                for slot in slots where slot.formats?.needsUpdate != true {
                    slot.status.lastSync = now
                    if !slot.zoneFetchFailed {
                        slot.status.isInitialFetch = false
                    }
                }
            }
        } catch {
            if self.engine === engine {
                let failure = error as? PassFailure
                let cause: any Error = failure?.error ?? error
                noteFailure(cause, during: failure?.pass ?? .fetch)
                if (cause as? CKError)?.code == .quotaExceeded { storageIsFull() }
            }
        }
        for slot in slots {
            slot.status.isSyncing = false
        }
        publishAll()
        return self.engine === engine
    }

    private func readRecords(_ ids: [CKRecord.ID]) async throws -> [CKRecord.ID: Result<CKRecord, Error>] {
        #if DEBUG
        if database == nil, testFakeEngineActive, let backend = testFakeSyncBackend {
            return try await backend.fetchRecords(ids: ids)
        }
        #endif
        guard let database else { return [:] }
        return try await database.records(for: ids)
    }

    /// Unlike incremental pages, this read also finds a replacement whose
    /// fetch token advanced before the owner changed the selection.
    private func verifyOwnerExits() async {
        guard scope == .privateDatabase, let slot = sharedSlot, !slot.phonePushOnly,
              !slot.coordinator.unresolvedExitReads().isEmpty else { return }
        guard canRunDirectRead, slot.formats?.needsUpdate != true, !slot.state.isZonePendingDeletion,
              slot.directReadGate.isReady(now: directReadNow()),
              !isDailyCirclesEnabled || directReadSharedGate.isReady(now: directReadNow()) else {
            scheduleOwnerExitRetry(for: slot)
            return
        }
        let reads = slot.coordinator.unresolvedExitReads().filter { slot.inFlight[$0.recordName] == nil }
        let startEngine = engine
        let generation = engineGeneration
        for start in stride(from: 0, to: reads.count, by: 100) {
            let batch = reads[start...].prefix(100)
            let ids = batch.map { CKRecord.ID(recordName: $0.recordName, zoneID: slot.zoneID) }
            let batches = (fetchedBatches, sentBatches)
            let results: [CKRecord.ID: Result<CKRecord, Error>]
            do {
                results = try await readRecords(ids)
            } catch {
                recordOwnerExitFailure(error, slot: slot)
                return
            }
            guard canContinueDirectRead(engineAtStart: startEngine, generationAtStart: generation),
                  slotsByZoneID[slot.zoneID] === slot, batches == (fetchedBatches, sentBatches),
                  slot.formats?.needsUpdate != true, !slot.state.isZonePendingDeletion else { return }
            for (read, id) in zip(batch, ids) {
                guard slot.inFlight[read.recordName] == nil, let result = results[id] else { continue }
                switch result {
                case .success(let ckRecord):
                    guard ckRecord.recordID == id, isReadable(ckRecord, in: slot),
                          let record = CloudKitRecordCoding.syncRecord(
                            from: ckRecord, expectedSpace: slot.space, storeAsset: { url, _, _ in
                                guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
                                return SyncAssetRef(sha256: SharedPreview.sha256(data), byteCount: data.count,
                                                    pixelWidth: 0, pixelHeight: 0)
                            }), inboundRecordMatchesSlot(record, slot: slot) else { continue }
                    slot.coordinator.verifiedExit(read, record: record,
                        systemFields: CloudKitRecordCoding.encodeSystemFields(ckRecord),
                        recordChangeTag: isScaleEnabled ? ckRecord.recordChangeTag : nil)
                case .failure(let error):
                    if (error as? CKError)?.code == .unknownItem {
                        slot.coordinator.verifiedExit(read, record: nil, systemFields: nil)
                    } else {
                        recordOwnerExitFailure(error, slot: slot)
                    }
                }
            }
            if saveLocal() { mirrorPendingIntoEngine(for: slot) }
        }
        if slot.coordinator.unresolvedExitReads().isEmpty {
            ownerExitRetryFailures = 0
            ownerExitRetryAfter = nil
            ownerExitRetryKeys = []
            ownerExitRetry?.cancel()
            ownerExitRetry = nil
        } else {
            scheduleOwnerExitRetry(for: slot)
        }
    }

    private func recordOwnerExitFailure(_ error: Error, slot: ZoneSlot) {
        ownerExitRetryFailures += 1
        if let ckError = error as? CKError {
            let retryAfter = (ckError.userInfo[CKErrorRetryAfterKey] as? NSNumber)?.doubleValue
            if ckError.code == .requestRateLimited || ckError.code == .zoneBusy || retryAfter != nil {
                let wait = max(15, retryAfter ?? 30)
                slot.directReadGate.wait(wait, now: directReadNow())
                ownerExitRetryAfter = max(ownerExitRetryAfter ?? .distantPast, directReadNow().addingTimeInterval(wait))
            }
            if ckError.code == .networkUnavailable || ckError.code == .notAuthenticated {
                ownerExitRetry?.cancel()
                ownerExitRetry = nil
                return
            }
        }
        scheduleOwnerExitRetry(for: slot)
    }

    private func scheduleOwnerExitRetry(for slot: ZoneSlot) {
        guard scope == .privateDatabase, !slot.phonePushOnly, !forgotten else { return }
        let keys = Set(slot.coordinator.unresolvedExitReads().map(\.recordName))
        guard !keys.isEmpty else {
            ownerExitRetry?.cancel()
            ownerExitRetry = nil
            ownerExitRetryKeys = []
            ownerExitRetryFailures = 0
            ownerExitRetryAfter = nil
            return
        }
        if keys != ownerExitRetryKeys {
            ownerExitRetry?.cancel()
            ownerExitRetry = nil
            ownerExitRetryKeys = keys
            ownerExitRetryFailures = 0
            ownerExitRetryAfter = nil
        }
        guard ownerExitRetry == nil else { return }
        let now = directReadNow()
        let deadline = max(slot.directReadGate.notBefore, directReadSharedGate.notBefore)
        let backoff = min(900.0, 15.0 * pow(2.0, Double(min(ownerExitRetryFailures, 6))))
        let retryDeadline = max(deadline, ownerExitRetryAfter ?? .distantPast)
        let delay = max(backoff, retryDeadline.timeIntervalSince(now))
        let generation = engineGeneration
        ownerExitRetryGeneration = generation
        ownerExitRetry = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled, let self else { return }
            await self.ownerExitRetryFired(generation: generation)
        }
    }

    private func cancelOwnerExitRetry(resetBackoff: Bool) {
        ownerExitRetry?.cancel()
        ownerExitRetry = nil
        if resetBackoff {
            ownerExitRetryFailures = 0
            ownerExitRetryAfter = nil
            ownerExitRetryKeys = []
        }
    }

    private func ownerExitRetryFired(generation: UInt64) async {
        guard ownerExitRetryGeneration == generation,
              engineGeneration == generation, !forgotten,
              canRunDirectRead,
              let slot = sharedSlot, !slot.phonePushOnly,
              !slot.state.isZonePendingDeletion, slot.formats?.needsUpdate != true,
              !slot.coordinator.unresolvedExitReads().isEmpty else {
            ownerExitRetry = nil
            return
        }
        ownerExitRetry = nil
        await verifyOwnerExits()
    }

    private var anySlotFormatsWaitForARead: Bool {
        slots.contains { slot in
            guard let formats = slot.formats, !formats.needsUpdate else { return false }
            return !formats.hasFetchedSinceLaunch || formats.needsDeviceList || formats.needsRefetch
        }
    }

    private var anySlotNeedsPhoneOwnZoneProbe: Bool {
        slots.contains { slot in
            guard slot.formats?.needsUpdate != true else { return false }
            return canCreatePhoneOwnZoneOnDemand(for: slot) && !slot.zoneSavedByEngine && !slot.fetchedSinceStart
        }
    }

    /// A pass that failed, and in which of its steps.
    struct PassFailure: Error {
        let pass: SyncTroubleState.Pass
        let error: any Error
    }

    /// One sync pass: fetch, then send. Every awaited call into the engine
    /// goes through `outsideDelegateCallbacks` (tests/test_sync_engine_calls.py
    /// checks that).
    static func runPass(on engine: CKSyncEngine) async throws {
        try await outsideDelegateCallbacks {
            do {
                try await engine.fetchChanges()
            } catch {
                throw PassFailure(pass: .fetch, error: error)
            }
            do {
                try await engine.sendChanges()
            } catch {
                throw PassFailure(pass: .send, error: error)
            }
        }
    }

    /// Runs calls into `CKSyncEngine` in a detached task so calls descended
    /// from delegate callbacks never trip macOS 27's serial callback trap.
    static func outsideDelegateCallbacks<T: Sendable>(
        _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let task = Task.detached(priority: Task.currentPriority) { try await work() }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Stops syncing and keeps every zone's sync state on disk.
    func stop() {
        cancelOwnerExitRetry(resetBackoff: true)
        cancelSharedPreviewStream()
        if let engine {
            let ownedZones = Set(slotsByZoneID.keys)
            let zoneSaves = engine.state.pendingDatabaseChanges.filter { change in
                if case .saveZone(let zone) = change { return ownedZones.contains(zone.zoneID) }
                return false
            }
            if !zoneSaves.isEmpty { engine.state.remove(pendingDatabaseChanges: zoneSaves) }
        }
        engine = nil
        engineGeneration &+= 1
        inSyncNowPass = false
        onDemandOwnZoneCreatedInPass = false
        #if DEBUG
        testSimulatedTokenTakeEngineActive = false
        testFakeEngineActive = false
        #endif
        lastEngineStateData = nil
        engineFetchBatchOpen = false
        flushQueuedArrivalsIfReady()
        directReadSharedGate.reset()
        if isScaleEnabled && libraryOwesASave { _ = saveLocal() }
        for slot in slots {
            slot.inFlight.removeAll()
            slot.registrationInFlight = nil
            slot.zoneSavedByEngine = false
            slot.ownZoneMissingRemotely = false
            if isScaleEnabled, !libraryOwesASave { try? slot.coordinator.flush(force: true) }
        }
        cancelTroubleRetry()
    }

    /// Evicts clean cached `SyncStateStore` shards across all slots under
    /// memory pressure while keeping dirty shards pinned until flushed.
    func evictColdSyncShards() {
        guard isScaleEnabled else { return }
        for slot in slots {
            slot.state.evictCleanShards()
        }
    }

    /// Stops syncing when the iCloud account signs out or switches. Clears
    /// only `CKSyncEngine`'s invalidated system state serialization
    /// (`engine-<scope>.state`) while preserving this account's isolated
    /// `pending.json` (including offline delete tombstones) and `bases/` so
    /// signing back into the same account resumes without losing offline work.
    func stopForAccountChange() throws {
        sharedSlot?.inboxGate?.invalidate()
        if isScaleEnabled && libraryOwesASave { _ = saveLocal() }
        letGoOfEngine()
        clearStorageHold()
        cancelTroubleRetry()
        verifiedPreviewReadyMediaIDs.removeAll(keepingCapacity: false)
        previewPresenceToken = nil
        for slot in slots {
            if isScaleEnabled, !libraryOwesASave { try? slot.coordinator.flush(force: true) }
            slot.pendingArrivalNames.removeAll()
            slot.troubles.signedOut()
            try slot.state.clearEngineState(for: scope)
        }
        publishAll()
    }

    /// Stops syncing and forgets every registered zone's sync state on this
    /// database. Local photos and memories stay.
    func stopAndForget() throws {
        letGoOfEngine()
        clearStorageHold()
        verifiedPreviewReadyMediaIDs.removeAll(keepingCapacity: false)
        previewPresenceToken = nil
        for slot in slots {
            slot.cachedPartnerOthersTrips = nil
            slot.status.catchingUp = false
            slot.troubles.reset()
        }
        if isScaleEnabled, slots.contains(where: { $0.kind == .partnerShared }) {
            onPartnerTripsChanged?()
        }
        publishAll()
        for slot in slots {
            slot.pendingArrivalNames.removeAll()
            try slot.state.reset()
        }
    }

    /// Forgets only `zoneID`'s sync state folder without touching sibling zones.
    func forget(zoneID: CKRecordZone.ID) throws {
        guard let slot = slotsByZoneID[zoneID] else { return }
        try forget(slot: slot)
    }

    /// Forgets only `kind`'s sync state folder without touching sibling zones.
    func forget(kind: ZoneSlotKind) throws {
        guard let slot = slot(kind: kind) else { return }
        try forget(slot: slot)
    }

    /// Forgets only `space`'s sync state folder without touching sibling zones
    /// (for example when the owner stops sharing while keeping `moments-own`).
    func forget(space: SyncSpace) throws {
        guard let slot = slot(space: space) else { return }
        try forget(slot: slot)
    }

    /// Forgets `space`'s slot and clears cached `engine-<scope>.state` on
    /// sibling slots while preserving their `bases/` and `pending.json`, so a
    /// rebuilt engine never reloads stale tokens for the forgotten space.
    func forgetSpaceAndClearSiblingEngineStates(_ space: SyncSpace) throws {
        if let target = slot(space: space) { try forget(slot: target) }
        for sibling in slots where sibling.space != space {
            try? sibling.state.clearEngineState(for: scope)
        }
    }

    private func removePendingChanges(for zoneID: CKRecordZone.ID, from engine: CKSyncEngine) {
        let zoneSaves = engine.state.pendingDatabaseChanges.filter { change in
            if case .saveZone(let zone) = change { return zone.zoneID == zoneID }
            return false
        }
        if !zoneSaves.isEmpty { engine.state.remove(pendingDatabaseChanges: zoneSaves) }
        removePendingRecordZoneChanges(for: zoneID, from: engine)
    }

    private func removePendingRecordZoneChanges(for zoneID: CKRecordZone.ID, from engine: CKSyncEngine) {
        let recordChanges = engine.state.pendingRecordZoneChanges.filter { change in
            switch change {
            case .saveRecord(let id), .deleteRecord(let id): return id.zoneID == zoneID
            @unknown default: return false
            }
        }
        if !recordChanges.isEmpty { engine.state.remove(pendingRecordZoneChanges: recordChanges) }
    }

    private func clearSlotRuntimeAndState(_ slot: ZoneSlot) throws {
        if slot === sharedSlot { cancelOwnerExitRetry(resetBackoff: true) }
        if slot.space == .shared {
            cancelSharedPreviewStream()
            latestSharedMediaIDs.removeAll(keepingCapacity: false)
            lastSentSharedPreviewSequence = sharedPreviewEnqueueSequence
        }
        if let engine { removePendingChanges(for: slot.zoneID, from: engine) }
        #if DEBUG
        if let fakeBackend = testFakeSyncBackend {
            fakeBackend.removePendingZoneSaves(for: slot.zoneID)
            fakeBackend.removePendingRecordChanges(for: slot.zoneID)
        }
        #endif
        slot.inFlight.removeAll()
        slot.registrationInFlight = nil
        slot.zoneSavedByEngine = false
        slot.ownZoneMissingRemotely = false
        for operation in [SyncPendingChange.Operation.save, .delete] {
            for key in slot.coordinator.pending.keys(for: operation) {
                if let change = slot.coordinator.pending.pending(key) {
                    slot.coordinator.sendRefused(change)
                }
            }
        }
        slot.cachedPartnerOthersTrips = nil
        if isScaleEnabled, slot.kind == .partnerShared {
            onPartnerTripsChanged?()
        }
        slot.status.catchingUp = false
        slot.announcesArrivals = false
        slot.arrivalsSuppressed = false
        queuedFetchArrivals.removeAll { $0.zoneID == slot.zoneID }
        slot.troubles.reset()
        slot.pendingArrivalNames.removeAll()
        try slot.state.reset()
    }

    private func forget(slot: ZoneSlot) throws {
        if case .circle = slot.kind {
            // Circle slots never hold Mac media previews; keep verified preview cache intact.
        } else {
            verifiedPreviewReadyMediaIDs.removeAll(keepingCapacity: false)
            previewPresenceToken = nil
        }
        try clearSlotRuntimeAndState(slot)
        publish(slot: slot)
    }

    private func letGoOfEngine() {
        cancelOwnerExitRetry(resetBackoff: true)
        cancelSharedPreviewStream()
        latestSharedMediaIDs.removeAll(keepingCapacity: false)
        lastSentSharedPreviewSequence = sharedPreviewEnqueueSequence
        if let engine {
            engine.state.remove(pendingDatabaseChanges: engine.state.pendingDatabaseChanges)
            engine.state.remove(pendingRecordZoneChanges: engine.state.pendingRecordZoneChanges)
        }
        engine = nil
        engineGeneration &+= 1
        inSyncNowPass = false
        onDemandOwnZoneCreatedInPass = false
        #if DEBUG
        testSimulatedTokenTakeEngineActive = false
        testFakeEngineActive = false
        #endif
        lastEngineStateData = nil
        for slot in slots {
            slot.inFlight.removeAll()
            slot.registrationInFlight = nil
            slot.zoneSavedByEngine = false
            slot.ownZoneMissingRemotely = false
        }
        for entry in queuedFetchArrivals { slotsByZoneID[entry.zoneID]?.pendingArrivalNames[entry.key] = nil }
        queuedFetchArrivals.removeAll(keepingCapacity: false)
        engineFetchBatchOpen = false
        directReadBatchDepth = 0
        forgotten = true
    }

    // MARK: CKSyncEngineDelegate

    func nextFetchChangesOptions(
        _ context: CKSyncEngine.FetchChangesContext,
        syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.FetchChangesOptions {
        var options = context.options
        options.scope = Self.fetchChangesScope(requested: options.scope, excludedZoneIDs: excludedZoneIDs)
        return options
    }

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        guard syncEngine === engine else { return }
        switch event {
        case .stateUpdate(let update):
            if libraryOwesASave { saveLocal() }
            guard !libraryOwesASave else { return }
            do {
                for slot in slots {
                    try slot.coordinator.flush()
                }
                let data = try JSONEncoder().encode(update.stateSerialization)
                try persistEngineState(data)
                publishIfTroubleChanged()
            } catch {
                noteLocalFailure(error)
            }

        case .accountChange(let change):
            switch change.changeType {
            case .signIn:
                for slot in slots { slot.troubles.signedIn() }
                publishIfTroubleChanged()
                onAccountChange?(false)
            case .signOut, .switchAccounts:
                try? stopForAccountChange()
                onAccountChange?(true)
            @unknown default:
                break
            }

        case .fetchedRecordZoneChanges(let changes):
            applyFetched(
                modifications: changes.modifications.map(\.record),
                deletions: changes.deletions.map { (id: $0.recordID, type: $0.recordType) }
            )

        case .sentRecordZoneChanges(let sent):
            await applySentRecordZoneChanges(
                savedRecords: sent.savedRecords,
                failedRecordSaves: sent.failedRecordSaves.map { ($0.record, $0.error) },
                deletedRecordIDs: sent.deletedRecordIDs,
                failedRecordDeletes: sent.failedRecordDeletes.map { ($0.key, $0.value) },
                syncEngine: syncEngine
            )

        case .sentDatabaseChanges(let sent):
            noteSavedZones(sent.savedZones.map(\.zoneID))
            noteDeletedZones(sent.deletedZoneIDs)

        case .fetchedDatabaseChanges(let changes):
            for deletion in changes.deletions {
                guard let slot = slotsByZoneID[deletion.zoneID] else { continue }
                slot.zoneSavedByEngine = false
                slot.ownZoneMissingRemotely = false
                switch slot.kind {
                case .partnerShared:
                    shareEnded()
                case .own:
                    let reason: OwnZoneRemoteDeletionReason
                    switch deletion.reason {
                    case .purged, .encryptedDataReset:
                        reason = .userPurged
                    case .deleted:
                        reason = .zoneDeleted
                    @unknown default:
                        reason = .userPurged
                    }
                    ownZoneDeletedInCurrentFetch = true
                    await handleOwnZoneRemotelyDeleted(slot: slot, engine: syncEngine, reason: reason)
                case .ownPreviews:
                    break
                case .circle:
                    circleZoneEnded(slot: slot)
                }
            }

        case .willFetchChanges:
            engineFetching = true
            engineFetchBatchOpen = true
            ownZoneDeletedInCurrentFetch = false
            for slot in slots {
                slot.coordinator.zoneIsComplete = false
                slot.zoneFetchFailed = false
                slot.engineReadTheZone = false
                slot.troubles.began(.fetch)
            }

        case .didFetchRecordZoneChanges(let event):
            guard let slot = slotsByZoneID[event.zoneID] else { break }
            if let error = event.error {
                await handleZoneFetchError(error, in: slot, engine: syncEngine)
            } else {
                slot.noteSuccessfulEngineRead()
            }

        case .didFetchChanges:
            completeDidFetchChanges()

        case .willSendChanges:
            for slot in slots {
                slot.troubles.began(.send)
            }

        case .didSendChanges:
            let now = Date.now
            for slot in slots {
                slot.registrationInFlight = nil
                slot.troubles.ended(.send)
                slot.status.lastSync = now
                if slot.zoneSavedByEngine,
                   !slot.fetchedSinceStart,
                   slot.directReadToken.load() == nil,
                   !(inSyncNowPass && onDemandOwnZoneCreatedInPass && slot.kind == .own && slot.phonePushOnly) {
                    startTakingDirectReadToken(for: slot)
                }
            }
            publishAll()

        default:
            break
        }
    }

    private func completeDidFetchChanges() {
        engineFetching = false
        let now = Date.now
        for slot in slots {
            // Only mark a zone complete when its fetch did not fail AND
            // the engine actually read that zone (or already completed an
            // earlier fetch), so a database-level early exit or single-zone
            // fetch never tricks a fresh Mac into pruning own previews.
            let zoneFetched = !slot.zoneFetchFailed && (slot.engineReadTheZone || slot.fetchedSinceStart)
            slot.coordinator.zoneIsComplete = zoneFetched
            if zoneFetched {
                // Only a zone the engine read in this fetch is known to exist.
                // `fetchedSinceStart` alone says nothing about now: the zone
                // may have been deleted since, and the `.saveZone` a send's
                // `.zoneNotFound` queued must survive until the next send, or
                // every pass fetches, drops it, and fails the send again.
                if slot.engineReadTheZone {
                    slot.ownZoneMissingRemotely = false
                    removePendingZoneSaves(for: slot.zoneID)
                }
                finishInitialFetchIfNeeded(for: slot)
                engineFetchedTheZone(for: slot)
                fetchFinished(for: slot)
                if slot.kind == .partnerShared, slot.state.isConfirmingShareAfterRestore {
                    onConfirmShare?()
                }
            }
            // A fresh database fetch silently omits a revoked share. Probe
            // that exact zone from the beginning. Only a complete listing
            // or definitive zone loss can settle the participant's restore.
            let omittedShare = !slot.zoneFetchFailed && !zoneFetched && needsParticipantProbe(slot)
            let probeOwn = !slot.zoneFetchFailed && !slot.ownZoneMissingRemotely && canCreatePhoneOwnZoneOnDemand(for: slot)
            if omittedShare || ((zoneFetched || probeOwn) && slot.directReadToken.load() == nil) {
                startTakingDirectReadToken(for: slot)
            }
            if zoneFetched, canAnnounceSlot(slot) {
                slot.announcesArrivals = true
            }
            slot.troubles.ended(.fetch)
            slot.status.lastSync = now
            notifyZoneMembership(for: slot)
        }
        publishAll()
        engineFetchBatchOpen = false
        flushQueuedArrivalsIfReady()
    }

    private func applySentRecordZoneChanges(
        savedRecords: [CKRecord],
        failedRecordSaves: [(record: CKRecord, error: CKError)],
        deletedRecordIDs: [CKRecord.ID],
        failedRecordDeletes: [(recordID: CKRecord.ID, error: CKError)],
        syncEngine: CKSyncEngine?
    ) async {
        sentBatches += 1
        var answeredZones = Set<CKRecordZone.ID>()
        for ckRecord in savedRecords {
            answeredZones.insert(ckRecord.recordID.zoneID)
        }
        for recordID in deletedRecordIDs {
            answeredZones.insert(recordID.zoneID)
        }
        for zoneID in answeredZones {
            slotsByZoneID[zoneID]?.troubles.iCloudAnswered(.send)
        }
        if !savedRecords.isEmpty, !failedRecordSaves.contains(where: { $0.error.code == .quotaExceeded }) {
            clearStorageHold()
        }
        Self.logFailedRecords(
            saves: failedRecordSaves.map { ($0.record.recordType, $0.error.code) },
            deletes: failedRecordDeletes.map { failure in
                let type = slotsByZoneID[failure.recordID.zoneID]?.inFlight[failure.recordID.recordName]?.key.type
                return (type?.rawValue ?? "unknown", failure.error.code)
            }
        )
        for ckRecord in savedRecords {
            guard let slot = slotsByZoneID[ckRecord.recordID.zoneID] else { continue }
            if ckRecord.recordType == SyncSchema.deviceRecordType {
                registrationSaved(ckRecord, in: slot)
                continue
            }
            let name = ckRecord.recordID.recordName
            guard let change = slot.inFlight.removeValue(forKey: name),
                  let record = CloudKitRecordCoding.syncRecord(
                    from: ckRecord,
                    expectedSpace: slot.space,
                    storeAsset: { _, _, _ in nil }
                  ) else { continue }
            var server = record
            if let local = store.record(for: change.key) {
                // Preserve local asset descriptions for uploaded files whose
                // CloudKit return value points at a temporary upload copy.
                for field in server.type.spec.fields where field.kind == .asset {
                    if let localAsset = local.fields[field.name] {
                        server.fields[field.name] = localAsset
                    }
                }
            }
            slot.coordinator.didSave(
                change,
                serverRecord: server,
                recordName: name,
                systemFields: CloudKitRecordCoding.encodeSystemFields(ckRecord),
                recordChangeTag: isScaleEnabled ? ckRecord.recordChangeTag : nil
            )
        }
        var limitExceededZones = Set<CKRecordZone.ID>()
        var handledOwnZoneDeletion = false
        var touchedOwnerSharingScope = false
        var touchedPrivateChapterNames = false
        for failure in failedRecordSaves {
            guard let slot = slotsByZoneID[failure.record.recordID.zoneID] else { continue }
            if failure.record.recordType == SyncSchema.deviceRecordType {
                await registrationFailed(
                    failure.error,
                    in: slot,
                    engine: syncEngine,
                    handledOwnZoneDeletion: &handledOwnZoneDeletion
                )
                continue
            }
            let name = failure.record.recordID.recordName
            guard let change = slot.inFlight.removeValue(forKey: name) else { continue }
            switch failure.error.code {
            case .serverRecordChanged:
                if let serverRecord = failure.error.serverRecord, !isReadable(serverRecord, in: slot) {
                    continue
                }
                if let serverRecord = failure.error.serverRecord {
                    if reconcileServerRecordConflict(serverRecord: serverRecord, change: change, recordName: name, in: slot) != nil,
                       slot.kind == .own {
                        if change.key == SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.ownerSharingScopeRecordID) {
                            touchedOwnerSharingScope = true
                        } else if change.key == SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.privateChapterNamesRecordID) {
                            touchedPrivateChapterNames = true
                        }
                    }
                } else {
                    slot.coordinator.sendRefused(change)
                }
            case .unknownItem:
                slot.coordinator.saveFailedBecauseRecordIsGone(change)
                if isScaleEnabled, change.key.type == .mediaItem || change.key.type == .trip {
                    owesPartnerTripsInvalidation = true
                }
            case .zoneNotFound, .userDeletedZone:
                await handleZoneNotFound(
                    in: slot,
                    engine: syncEngine,
                    code: failure.error.code,
                    handledOwnZoneDeletion: &handledOwnZoneDeletion
                )
            default:
                handleFailure(failure.error, change: change, in: slot, halvedZones: &limitExceededZones)
            }
        }
        for recordID in deletedRecordIDs {
            guard let slot = slotsByZoneID[recordID.zoneID] else { continue }
            if let change = slot.inFlight.removeValue(forKey: recordID.recordName) {
                slot.coordinator.didDelete(change)
            }
        }
        for (recordID, error) in failedRecordDeletes {
            guard let slot = slotsByZoneID[recordID.zoneID],
                  let change = slot.inFlight.removeValue(forKey: recordID.recordName) else { continue }
            if error.code == .unknownItem {
                slot.coordinator.didDelete(change)
            } else if error.code == .zoneNotFound || error.code == .userDeletedZone {
                await handleZoneNotFound(
                    in: slot,
                    engine: syncEngine,
                    code: error.code,
                    handledOwnZoneDeletion: &handledOwnZoneDeletion
                )
            } else {
                handleFailure(error, change: change, in: slot, halvedZones: &limitExceededZones)
            }
        }
        for zoneID in answeredZones where !limitExceededZones.contains(zoneID) {
            if let slot = slotsByZoneID[zoneID], slot.sendBatchLimit < Self.defaultSendBatchLimit {
                slot.sendBatchLimit = min(Self.defaultSendBatchLimit, slot.sendBatchLimit * 2)
            }
        }
        let saved = saveLocal()
        if saved, touchedOwnerSharingScope { onOwnerSharingScopeChanged?() }
        if saved, touchedPrivateChapterNames {
            Task { @MainActor in LibraryDecisions.shared.reloadKeyFromStore(CrossDeviceSyncKeys.privateChapterNamesKey) }
        }
        if let error = store.takeApplyError() { noteLocalFailure(error, applying: true) }
        for slot in slots {
            notifyZoneMembership(for: slot)
        }
        stopIfUpdateNeeded()
        mirrorPendingIntoEngine()
    }

    /// Logs each kind of failed record in a send once, by record type and
    /// CloudKit error code only (never a record name or field), so a send
    /// that keeps failing says which records fail and why.
    static func logFailedRecords(
        saves: [(recordType: String, code: CKError.Code)],
        deletes: [(recordType: String, code: CKError.Code)]
    ) {
        for (failures, deleting) in [(saves, false), (deletes, true)] {
            var counts: [String: Int] = [:]
            var kinds: [(recordType: String, code: CKError.Code)] = []
            for failure in failures {
                let key = "\(failure.recordType)/\(failure.code.rawValue)"
                if counts[key] == nil { kinds.append(failure) }
                counts[key, default: 0] += 1
            }
            for kind in kinds {
                let count = counts["\(kind.recordType)/\(kind.code.rawValue)"] ?? 1
                if deleting {
                    MomentsLog.error(.sharing, "send-delete-failed", error: CKError(kind.code), id: kind.recordType, count: count)
                } else {
                    MomentsLog.error(.sharing, "send-save-failed", error: CKError(kind.code), id: kind.recordType, count: count)
                }
            }
        }
    }

    func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext,
        syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard syncEngine === engine else { return nil }
        if let sharedSlot { scheduleOwnerExitRetry(for: sharedSlot) }
        let now = Date.now
        // When iCloud storage is full, hold saves back but still allow deletes
        // through so removing photos or unsharing chapters can free space.
        let deletesOnly = storageHold.holds(now: now)

        for slot in slots {
            guard slot.formats?.needsUpdate != true else { continue }
            guard Self.sendScope(context.options.scope, allows: slot.zoneID) else { continue }
            if let batch = buildBatch(for: slot, now: now, syncEngine: syncEngine, deletesOnly: deletesOnly) {
                return batch
            }
        }
        return nil
    }

    private static func sendScope(_ scope: CKSyncEngine.SendChangesOptions.Scope, allows zoneID: CKRecordZone.ID) -> Bool {
        switch scope {
        case .all:
            return true
        case .allExcluding(let excluded):
            return !excluded.contains(zoneID)
        case .zoneIDs(let ids):
            return ids.contains(zoneID)
        case .recordIDs(let recordIDs):
            return recordIDs.contains { $0.zoneID == zoneID }
        @unknown default:
            return true
        }
    }

    private static let maxRefusedDrainPasses = 16

    private func buildBatch(
        for slot: ZoneSlot,
        now: Date,
        syncEngine: CKSyncEngine,
        deletesOnly: Bool = false
    ) -> CKSyncEngine.RecordZoneChangeBatch? {
        let built = encodeNextBatch(for: slot, now: now, syncEngine: syncEngine, deletesOnly: deletesOnly)
        if built.toSave.isEmpty, built.toDelete.isEmpty { return nil }
        return CKSyncEngine.RecordZoneChangeBatch(recordsToSave: built.toSave, recordIDsToDelete: built.toDelete, atomicByZone: false)
    }

    private func encodeNextBatch(
        for slot: ZoneSlot,
        now: Date,
        syncEngine: CKSyncEngine?,
        deletesOnly: Bool = false
    ) -> (toSave: [CKRecord], toDelete: [CKRecord.ID], refusedPending: [CKSyncEngine.PendingRecordZoneChange]) {
        var toSave: [CKRecord] = []
        var toDelete: [CKRecord.ID] = []
        var refusedPending: [CKSyncEngine.PendingRecordZoneChange] = []
        let allowRegistration: Bool = {
            if syncEngine != nil { return true }
            #if DEBUG
            return testFakeEngineActive && testFakeSyncBackend != nil
            #else
            return false
            #endif
        }()
        if !deletesOnly, allowRegistration, let registration = registrationToSend(for: slot, now: now, engine: syncEngine) {
            toSave.append(registration)
        }
        let registrationCount = toSave.count
        #if DEBUG
        var labRefused: [(pending: CKSyncEngine.PendingRecordZoneChange, change: SyncPendingChange, error: CKError)] = []
        #endif
        var passes = 0
        while toSave.count == registrationCount && toDelete.isEmpty && passes < Self.maxRefusedDrainPasses {
            passes += 1
            let pendingBefore = slot.coordinator.pending.count
            let outgoing = drainOutgoingBatch(
                for: slot,
                now: now,
                deletesOnly: deletesOnly,
                syncEngine: syncEngine,
                hasRegistration: registrationCount > 0
            )
            if outgoing.isEmpty { break }
            var refusedInPass = 0
            for item in outgoing {
                switch item {
                case .save(let record, let name, let systemFields, let change):
                    #if DEBUG
                    if slot.kind == .partnerShared && (labStorageFull || labBusy) {
                        let refusal = CKError(labStorageFull ? .quotaExceeded : .serviceUnavailable)
                        labRefused.append((pending: .saveRecord(CKRecord.ID(recordName: name, zoneID: slot.zoneID)), change: change, error: refusal))
                        continue
                    }
                    #endif
                    guard let ckRecord = CloudKitRecordCoding.ckRecord(
                        from: record,
                        space: slot.space,
                        recordName: name,
                        zoneID: slot.zoneID,
                        systemFields: systemFields,
                        currentAccountID: accounts.currentAccountID,
                        assetFileByField: { fieldName, asset in
                            self.resolveAssetFileURL(for: record, fieldName: fieldName, asset: asset)
                        }
                    ) else {
                        slot.coordinator.sendRefused(change)
                        refusedPending.append(.saveRecord(CKRecord.ID(recordName: name, zoneID: slot.zoneID)))
                        refusedInPass += 1
                        continue
                    }
                    // Key `inFlight` by the actual CKRecord recordName so saves
                    // built from archived `systemFields` always match in
                    // `.sentRecordZoneChanges` even if record-name keys changed.
                    slot.inFlight[ckRecord.recordID.recordName] = change
                    toSave.append(ckRecord)
                case .delete(_, let name, let change):
                    #if DEBUG
                    if slot.kind == .partnerShared && labBusy {
                        labRefused.append((pending: .deleteRecord(CKRecord.ID(recordName: name, zoneID: slot.zoneID)), change: change, error: CKError(.serviceUnavailable)))
                        continue
                    }
                    #endif
                    slot.inFlight[name] = change
                    toDelete.append(CKRecord.ID(recordName: name, zoneID: slot.zoneID))
                }
            }
            if refusedInPass == 0 || slot.coordinator.pending.count >= pendingBefore { break }
        }
        if !refusedPending.isEmpty {
            syncEngine?.state.remove(pendingRecordZoneChanges: refusedPending)
            try? slot.coordinator.flush()
            publish(slot: slot)
        }
        #if DEBUG
        if !labRefused.isEmpty {
            MomentsLog.notice(.sharing, labStorageFull ? "lab-pretends-storage-full" : "lab-pretends-busy", count: labRefused.count)
            let forgotten = labRefused.map(\.pending)
            syncEngine?.state.remove(pendingRecordZoneChanges: forgotten)
            var labHalvedZones = Set<CKRecordZone.ID>()
            for refused in labRefused {
                handleFailure(refused.error, change: refused.change, in: slot, halvedZones: &labHalvedZones)
            }
        }
        #endif
        if slot.coordinator.ownerScopeIsCurrent?() == false {
            for row in toSave.dropFirst(registrationCount) { slot.inFlight[row.recordID.recordName] = nil }
            toSave.removeLast(toSave.count - registrationCount)
        }
        return (toSave, toDelete, refusedPending)
    }

    /// Drains discarded stale/missing/`pushOnly`-disallowed pending entries in
    /// bounded iterations when `SyncScaleFlag` is enabled so valid records
    /// behind them never stall a send pass, and persists/publishes discards
    /// even when `context.hasChanges == false`.
    private func drainOutgoingBatch(
        for slot: ZoneSlot,
        now: Date,
        deletesOnly: Bool,
        syncEngine: CKSyncEngine?,
        hasRegistration: Bool
    ) -> [SyncOutgoing] {
        guard isScaleEnabled else {
            return slot.coordinator.outgoingBatch(limit: slot.sendBatchLimit, now: now, deletesOnly: deletesOnly)
        }
        let pendingBefore = slot.coordinator.pending.count
        var currentPending = pendingBefore
        var outgoing = slot.coordinator.outgoingBatch(limit: slot.sendBatchLimit, now: now, deletesOnly: deletesOnly)
        while outgoing.isEmpty {
            let after = slot.coordinator.pending.count
            if after == 0 || after >= currentPending { break }
            currentPending = after
            outgoing = slot.coordinator.outgoingBatch(limit: slot.sendBatchLimit, now: now, deletesOnly: deletesOnly)
        }
        let discarded = slot.coordinator.pending.count != pendingBefore
        if slot.kind == .partnerShared && context.hasChanges {
            owesPartnerTripsInvalidation = true
        }
        if context.hasChanges || discarded {
            saveLocal()
        }
        if discarded {
            publish(slot: slot)
            if outgoing.isEmpty && !hasRegistration,
               let syncEngine,
               slot.coordinator.pending.isEmpty,
               slot.formats?.registrationToSend(now: now) == nil {
                removePendingRecordZoneChanges(for: slot.zoneID, from: syncEngine)
            }
        }
        return outgoing
    }

    private func handleZoneFetchError(_ error: CKError, in slot: ZoneSlot, engine: CKSyncEngine?) async {
        slot.zoneFetchFailed = true
        if error.code == .zoneNotFound || error.code == .userDeletedZone {
            slot.zoneSavedByEngine = false
        }
        if slot.recoveringCircle, ZoneDirectRead.failure(of: error, in: slot.zoneID) == .zoneGone {
            circleZoneEnded(slot: slot)
        } else if slot.kind == .own,
           (error.code == .userDeletedZone || (error.code == .zoneNotFound && !slot.state.allBaseKeys().isEmpty)) {
            if !ownZoneDeletedInCurrentFetch {
                ownZoneDeletedInCurrentFetch = true
                let reason: OwnZoneRemoteDeletionReason = error.code == .userDeletedZone ? .userPurged : .zoneDeleted
                await handleOwnZoneRemotelyDeleted(slot: slot, engine: engine, reason: reason)
            }
        } else if slot.kind == .own,
                  error.code == .zoneNotFound,
                  slot.phonePushOnly,
                  requestOnDemandPhoneOwnZoneCreation(for: slot, on: engine) {
            // Q5 A: missing moments-own on phonePushOnly with explicit pending saves queues saveZone.
        } else {
            noteFailure(error, during: .fetch, slot: slot)
        }
    }

    private func handleZoneNotFound(
        in slot: ZoneSlot,
        engine: CKSyncEngine?,
        code: CKError.Code,
        handledOwnZoneDeletion: inout Bool
    ) async {
        slot.zoneSavedByEngine = false
        if slot.kind == .own {
            if code == .userDeletedZone || !slot.state.allBaseKeys().isEmpty {
                guard !handledOwnZoneDeletion else { return }
                handledOwnZoneDeletion = true
                let reason: OwnZoneRemoteDeletionReason = code == .userDeletedZone ? .userPurged : .zoneDeleted
                await handleOwnZoneRemotelyDeleted(slot: slot, engine: engine, reason: reason)
            } else if slot.phonePushOnly {
                _ = requestOnDemandPhoneOwnZoneCreation(for: slot, on: engine)
            } else if Self.shouldCreateOwnZoneOnZoneNotFound(
                scope: scope,
                phonePushOnly: false,
                hasSavedBases: false,
                zonePendingDeletion: slot.state.isZonePendingDeletion,
                hasPendingSaves: !slot.coordinator.pending.keys(for: .save).isEmpty,
                isPartner: slot.isPartner
            ) {
                queueZoneSaveIfNeeded(for: slot, on: engine)
            }
            return
        }
        if case .circle = slot.kind {
            if shouldEndCircleForZoneGone(slot: slot, isUserDeletedZone: code == .userDeletedZone) {
                circleZoneEnded(slot: slot)
            } else if !slot.phonePushOnly, scope == .privateDatabase, !slot.state.isZonePendingDeletion {
                engine?.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: slot.zoneID))])
            } else {
                MomentsLog.notice(.sharing, "non-partner-zone-not-found")
            }
            return
        }
        if !slot.phonePushOnly, scope == .privateDatabase, !slot.state.isZonePendingDeletion {
            // Never recreate `moments-shared` from a pending edit once the zone already
            // held synced bases (e.g., owner stopped sharing on another device); let the
            // read paths (`refreshOwnerShare` / `directReadFailed`) end the share instead.
            if slot.kind != .partnerShared || slot.state.allBaseKeys().isEmpty {
                queueZoneSaveIfNeeded(for: slot, on: engine)
            }
        } else if slot.kind == .partnerShared {
            shareEnded()
        } else {
            MomentsLog.notice(.sharing, "non-partner-zone-not-found")
        }
    }

    /// Recovers from a remote deletion/purge of `moments-own` (`zoneNotFound` /
    /// `userDeletedZone` / `.purged`):
    /// 1. Evicts unbacked synced ghost shell rows (synced down with zero local
    ///    backing file, preview, accessible Apple Photos asset, or written
    ///    memories) BEFORE forgetting `SyncStateStore`, while preserving 100%
    ///    of real local photos and written memories.
    /// 2. Clears stale bases and pending records so ghost shells are never
    ///    re-queued into iCloud.
    /// 3. Recreates `moments-own` on Mac ONLY when real local own-zone records
    ///    actually remain, and notifies the controller to reset
    ///    ``OwnPreviewTransport`` and re-run `reconcile`.
    @discardableResult
    private func handleOwnZoneRemotelyDeleted(
        slot: ZoneSlot,
        engine: CKSyncEngine?,
        reason: OwnZoneRemoteDeletionReason = .zoneDeleted
    ) async -> OwnZoneGhostEviction.Result {
        guard slot.kind == .own, !forgotten, !handlingOwnZoneRemoteDeletion else {
            return OwnZoneGhostEviction.Result()
        }
        handlingOwnZoneRemoteDeletion = true
        defer { handlingOwnZoneRemoteDeletion = false }

        let ownZoneBaseKeys = Set(slot.state.allBaseKeys())
        let otherZonesHold: (SyncRecordKey) -> Bool = { key in
            slot.coordinator.otherZonesHold?(key) ?? false
        }

        var eviction = OwnZoneGhostEviction.Result()
        do {
            eviction = try await OwnZoneGhostEviction.evictUnbackedGhosts(
                in: context,
                ownZoneBaseKeys: ownZoneBaseKeys,
                otherZonesHold: otherZonesHold,
                previews: previews,
                avatars: store.avatars,
                photosSource: photosSource,
                dailyCirclesEnabled: isDailyCirclesEnabled,
                coupleRitualsEnabled: isCoupleRitualsEnabled,
                voiceMemoriesEnabled: isVoiceMemoriesEnabled
            )
            guard !forgotten else { return eviction }
            if eviction.evictedAny || context.hasChanges {
                store.snapshot.invalidate()
                try saveLibrary()
                OwnZoneGhostEviction.removeEvictedVoiceAudioFiles(for: eviction, in: voiceAudioRoot)
                if eviction.modifiedDecisions {
                    Task { @MainActor in
                        LibraryDecisions.shared.reloadFromStore()
                    }
                }
            }
        } catch {
            noteLocalFailure(error, slot: slot)
        }

        if eviction.evictedAny {
            MomentsLog.notice(
                .sharing,
                reason == .userPurged ? "own-zone-purged-ghosts-evicted" : "own-zone-deleted-ghosts-evicted",
                count: eviction.evictedMediaCount
            )
        }

        try? forget(slot: slot)
        slot.fetchedSinceStart = false
        slot.engineReadTheZone = false
        slot.coordinator.zoneIsComplete = false
        slot.sendBatchLimit = Self.defaultSendBatchLimit
        ownZoneRemotelyDeletedCount += 1

        let hasSurvivingOwnRecords = hasRemainingOwnZoneRecords(for: slot)
        if !slot.phonePushOnly, scope == .privateDatabase, hasSurvivingOwnRecords, let engine {
            engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: slot.zoneID))])
        }
        if let onOwnZoneRecreated {
            onOwnZoneRecreated()
        } else {
            onFetchSettled?()
        }
        return eviction
    }

    private func hasRemainingOwnZoneRecords(for slot: ZoneSlot) -> Bool {
        guard let records = try? allRecords(), !records.isEmpty else { return false }
        let othersTrips: Set<String>
        if slot.isPartner {
            othersTrips = (slot.othersTripsProvider?() ?? []).union(
                OwnZoneScope.receivedTrips(records: records, accounts: accounts)
            )
        } else {
            othersTrips = []
        }
        let ownScope = OwnZoneScope(
            accounts: accounts,
            othersTrips: othersTrips,
            coupleRitualsEnabled: isCoupleRitualsEnabled,
            voiceMemoriesEnabled: isVoiceMemoriesEnabled
        )
        return !ownScope.includedKeys(records: records).isEmpty
    }

    private static func isUserDeletedZone(_ error: Error) -> Bool {
        guard let ckError = error as? CKError else { return false }
        if ckError.code == .userDeletedZone { return true }
        if ckError.code == .partialFailure,
           let partial = ckError.userInfo[CKPartialErrorsByItemIDKey] as? [AnyHashable: Error] {
            return partial.values.contains { ($0 as? CKError)?.code == .userDeletedZone }
        }
        return false
    }

    /// Every fetched change goes through here, whether the engine fetched
    /// it or ``readZoneDirectly()`` read it.
    @discardableResult
    private func applyFetched(
        modifications: [CKRecord],
        deletions: [(id: CKRecord.ID, type: CKRecord.RecordType)],
        explicitDeletions: Bool = true
    ) -> Bool {
        assetWriteFailedInBatch = false
        batchWrittenPreviewMediaIDs.removeAll(keepingCapacity: true)
        batchPartnerMediaIDs.removeAll(keepingCapacity: true)
        var arrivals: [PendingArrival] = []
        var touchedZoneIDs = Set<CKRecordZone.ID>()
        var touchedPartnerTrips = false
        var fetchedOwnerSharedTrips: [(id: String, updatedAt: Date)] = []
        var touchedOwnerSharingScope = false
        var touchedCircleMeta = false
        var touchedCircleMetaDeletion = false
        var applyError: Error?
        let batchLookupRecords = modifications.compactMap { ckRecord -> SyncRecord? in
            guard let slot = slotsByZoneID[ckRecord.recordID.zoneID],
                  let type = SyncWireNames.decode(recordTypeName: ckRecord.recordType, in: slot.space),
                  type == .mediaItem || type == .trip || type == .memory || type == .mediaTag || type == .favorite || type == .placeOverride else { return nil }
            return CloudKitRecordCoding.syncRecord(from: ckRecord, expectedSpace: slot.space, storeAsset: { _, _, _ in nil })
        }
        store.performRemoteBatch(records: batchLookupRecords) {
            for ckRecord in modifications {
                guard let slot = slotsByZoneID[ckRecord.recordID.zoneID] else { continue }
                if slot.kind == .partnerShared, Self.isShare(recordType: ckRecord.recordType, zoneID: ckRecord.recordID.zoneID, of: slot.zoneID) {
                    slot.fetchBroughtShare = true
                }
                if let device = CloudKitRecordCoding.device(from: ckRecord) {
                    slot.formats?.fetchedDevice(
                        recordName: device.recordName,
                        fields: device.fields,
                        systemFields: device.systemFields,
                        modifiedAt: device.modifiedAt
                    )
                    continue
                }
                guard isReadable(ckRecord, in: slot) else { continue }
                // Partner film pairing invites ride on the deployed `PreviewAsset`
                // record type inside `moments-shared` with zero schema changes;
                // keep them out of `SyncCoordinator` (so reconcile never deletes
                // them as unanchored previews) and forward arrival to the partner.
                if ckRecord.recordType == SyncRecordType.previewAsset.rawValue,
                   CloudKitRecordCoding.stringField("mediaID", in: ckRecord, type: .previewAsset, space: slot.space) == OnDemandCloudMediaStore.partnerFilmInviteLogicalKey {
                    if slot.kind == .partnerShared,
                       scope == .sharedDatabase,
                       let asset = ckRecord["preview"] as? CKAsset,
                       let url = asset.fileURL,
                       let data = try? Data(contentsOf: url),
                       !data.isEmpty {
                        Task { @MainActor in
                            NotificationCenter.default.post(
                                name: .momentsPartnerFilmInviteArrived,
                                object: nil,
                                userInfo: ["data": data]
                            )
                        }
                    }
                    continue
                }
                if !isCoupleRitualsEnabled,
                   let wireType = SyncWireNames.decode(recordTypeName: ckRecord.recordType, in: slot.space),
                   wireType.isCoupleRitualType
                    || (slot.kind == .own && wireType == .peopleGroup && ckRecord.recordID.recordName == slot.capsuleOpenedIDsRecordName) {
                    continue
                }
                if !isVoiceMemoriesEnabled,
                   let wireType = SyncWireNames.decode(recordTypeName: ckRecord.recordType, in: slot.space),
                   wireType.isVoiceMemoryType {
                    continue
                }
                voiceAudioRejectedInRecord = false
                guard let record = CloudKitRecordCoding.syncRecord(
                    from: ckRecord,
                    expectedSpace: slot.space,
                    storeAssetByField: { url, type, recordID, fieldName in
                        self.storeAsset(at: url, type: type, recordID: recordID, fieldName: fieldName, of: ckRecord, kind: slot.kind)
                    }
                ), !voiceAudioRejectedInRecord else { continue }
                guard inboundRecordMatchesSlot(record, slot: slot) else { continue }
                let wireID = record.fields[SyncSchema.idField]?.stringValue ?? record.id
                let localKey = SyncRecordKey(record.type, accounts.localID(wireID, type: record.type))
                let recordName = ckRecord.recordID.recordName
                let pendingName = slot.pendingArrivalNames[localKey]
                let retrying = pendingName == recordName
                if pendingName != nil {
                    // A newer version supersedes even an earlier page awaiting flush.
                    arrivals.removeAll { $0.zoneID == slot.zoneID && $0.key == localKey }
                    queuedFetchArrivals.removeAll { $0.zoneID == slot.zoneID && $0.key == localKey }
                }
                var pendingArrival: SyncArrival?
                if slot.announcesArrivals, !slot.arrivalsSuppressed {
                    let isDailyRecord = record.type == .dailyMoment || record.type == .dailyReply
                    let allowsDaily = isDailyCirclesEnabled
                    var circleID: String? = nil
                    var circleName: String? = nil
                    var circleStillExists = true
                    if case .circle(let id) = slot.kind {
                        circleID = id
                        circleStillExists = slot.coordinator.hasLocalCircle(id: id)
                        circleName = circleStillExists ? slot.coordinator.localCircleName(id: id) : nil
                    }
                    let canAnnounce = (slot.kind == .partnerShared && (!isDailyRecord || allowsDaily) && (!record.type.isVoiceMemoryType || isVoiceMemoriesEnabled))
                        || (allowsDaily && isDailyRecord && slot.space == .circle && circleStillExists)
                    if canAnnounce {
                        pendingArrival = slot.coordinator.arrival(
                            of: record, circleID: circleID, circleName: circleName,
                            retryingKey: retrying ? localKey : nil
                        )
                    }
                }
                if record.type == .circleMeta {
                    touchedCircleMeta = true
                }
                let fetchedTripID: String? = (slot.kind == .partnerShared && scope == .privateDatabase && !slot.phonePushOnly && record.type == .trip)
                    ? (record.fields[SyncSchema.idField]?.stringValue ?? SyncRecordName.id(fromPlain: record.id, type: .trip) ?? record.id)
                    : nil
                let hadBaseBeforeFetch = fetchedTripID.map { slot.state.hasBase(for: SyncRecordKey(.trip, $0)) } ?? false
                if let earlierError = store.takeApplyError() { applyError = earlierError }
                store.withApplyCircleID(dailyCircleID(for: slot)) {
                    slot.coordinator.fetched(
                        record,
                        recordName: ckRecord.recordID.recordName,
                        systemFields: CloudKitRecordCoding.encodeSystemFields(ckRecord),
                        recordChangeTag: isScaleEnabled ? ckRecord.recordChangeTag : nil
                    )
                }
                if pendingArrival != nil {
                    slot.pendingArrivalNames[localKey] = recordName
                } else if pendingName != nil {
                    // The current version or slot is no longer eligible.
                    slot.pendingArrivalNames[localKey] = nil
                }
                if let recordError = store.takeApplyError() {
                    applyError = recordError
                } else if let pendingArrival {
                    arrivals.append(PendingArrival(zoneID: slot.zoneID, key: localKey, arrival: pendingArrival))
                }
                if slot.kind == .partnerShared, !slot.phonePushOnly, record.type == .dailyMoment,
                   let id = slot.coordinator.localKey(type: .dailyMoment, recordName: ckRecord.recordID.recordName)?.id,
                   id.hasPrefix("share-"), let verified = slot.inboxGate?.verified,
                   slot.state.hasBase(for: SyncRecordKey(.dailyMoment, id)) {
                    bindFetchedInboxPost(id, record: ckRecord, verified: verified)
                }
                // Save the local routing fields with the first metadata page.
                // A restart before the last page must still register a joined
                // circle in the shared database, never as one we own.
                if record.type == .circleMeta, slot.state.isRebuildingEmptyLibrary,
                   case .circle(let id) = slot.kind,
                   let circle = try? SyncModelCoding.find(DailyCircle.self, #Predicate { $0.id == id }, in: context) {
                    circle.zoneOwnerName = slot.zoneID.ownerName
                    circle.isSharedDatabase = scope == .sharedDatabase
                }
                if record.type == .mediaItem || record.type == .trip {
                    touchedPartnerTrips = true
                }
                if let tripID = fetchedTripID, !hadBaseBeforeFetch,
                   accounts.role(of: record.fields["updatedBy"]?.stringValue) == .me {
                    fetchedOwnerSharedTrips.append((id: tripID, updatedAt: record.date("updatedAt") ?? .now))
                }
                if slot.kind == .own, record.type == .peopleGroup,
                   (record.fields[SyncSchema.idField]?.stringValue ?? record.id) == CrossDeviceSyncKeys.ownerSharingScopeRecordID {
                    touchedOwnerSharingScope = true
                }
                if record.type == .mediaItem {
                    verifiedPreviewReadyMediaIDs.remove(record.id)
                    if slot.kind == .partnerShared {
                        batchPartnerMediaIDs.insert(record.id)
                    }
                }
                touchedZoneIDs.insert(slot.zoneID)
            }
        }
        if !batchWrittenPreviewMediaIDs.isEmpty {
            let writtenBatch = batchWrittenPreviewMediaIDs
            batchWrittenPreviewMediaIDs.removeAll(keepingCapacity: true)
            store.refreshPreviews(mediaIDs: writtenBatch)
            if previews.isStandardFolder {
                Task { @MainActor in
                    await ThumbnailCache.shared.invalidatePreviews(for: writtenBatch)
                }
            }
        }
        var deletedVoiceIDs: [String] = []
        var unsharedPartnerTripIDs: Set<String> = []
        for deletion in deletions {
            guard let slot = slotsByZoneID[deletion.id.zoneID] else { continue }
            if slot.kind == .partnerShared, Self.isShare(recordType: deletion.type, zoneID: deletion.id.zoneID, of: slot.zoneID) {
                slot.fetchBroughtShare = true
            }
            guard let type = SyncWireNames.decode(recordTypeName: deletion.type, in: slot.space) else { continue }
            // A rejected insert may have lost its hashed-name mapping.
            if !slot.pendingArrivalNames.isEmpty {
                let name = deletion.id.recordName
                if let key = slot.coordinator.localKey(type: type, recordName: name)
                    ?? slot.pendingArrivalNames.first(where: { $0.value == name })?.key {
                    slot.pendingArrivalNames[key] = nil
                    arrivals.removeAll { $0.zoneID == slot.zoneID && $0.key == key }
                    queuedFetchArrivals.removeAll { $0.zoneID == slot.zoneID && $0.key == key }
                }
            }
            if !isCoupleRitualsEnabled {
                if type.isCoupleRitualType { continue }
                if slot.kind == .own,
                   type == .peopleGroup,
                   deletion.id.recordName == slot.capsuleOpenedIDsRecordName
                    || slot.coordinator.localKey(type: type, recordName: deletion.id.recordName)?.id == CrossDeviceSyncKeys.capsuleOpenedIDsRecordID {
                    continue
                }
            }
            if !isVoiceMemoriesEnabled && type.isVoiceMemoryType { continue }
            let deletedVoiceID: String? = (type == .voiceMemory)
                ? slot.coordinator.localKey(type: type, recordName: deletion.id.recordName)?.id
                : nil
            if slot.kind == .own,
               !isDailyCirclesEnabled,
               type == .peopleGroup,
               slot.coordinator.localKey(type: type, recordName: deletion.id.recordName)?.id == CrossDeviceSyncKeys.personRecipientBindingsRecordID {
                continue
            }
            if slot.kind == .own,
               type == .peopleGroup,
               slot.coordinator.localKey(type: type, recordName: deletion.id.recordName)?.id == CrossDeviceSyncKeys.ownerSharingScopeRecordID {
                touchedOwnerSharingScope = true
            }
            let candidateUnsharedTripKey: SyncRecordKey? =
                (explicitDeletions
                 && slot.kind == .partnerShared
                 && slot.isPartner
                 && scope == .sharedDatabase
                 && !slot.state.isCatchingUpAfterRestore
                 && type == .trip)
                ? slot.coordinator.localKey(type: type, recordName: deletion.id.recordName)
                : nil
            let hadTripBaseBefore = candidateUnsharedTripKey.map { slot.state.hasBase(for: $0) } ?? false
            store.withApplyCircleID(dailyCircleID(for: slot)) {
                slot.coordinator.fetchedDeletion(type: type, recordName: deletion.id.recordName)
            }
            if let tripKey = candidateUnsharedTripKey, hadTripBaseBefore, !slot.state.hasBase(for: tripKey) {
                unsharedPartnerTripIDs.insert(tripKey.id)
            }
            if let deletedVoiceID,
               store.record(for: SyncRecordKey(.voiceMemory, deletedVoiceID)) == nil {
                deletedVoiceIDs.append(deletedVoiceID)
            }
            if type == .circleMeta {
                touchedCircleMeta = true
                touchedCircleMetaDeletion = true
            }
            if type == .mediaItem || type == .trip {
                touchedPartnerTrips = true
            }
            slot.fetchBroughtDeletions = true
            touchedZoneIDs.insert(slot.zoneID)
        }
        if let lateApplyError = store.takeApplyError() {
            applyError = applyError ?? lateApplyError
        }
        if isScaleEnabled && touchedPartnerTrips {
            owesPartnerTripsInvalidation = true
        }
        var clearedUnsharedAliases = false
        if !unsharedPartnerTripIDs.isEmpty, onPartnerTripsUnshared == nil {
            clearedUnsharedAliases = (try? CrossDeviceSyncKeys.clearPrivateChapterNames(
                for: unsharedPartnerTripIDs, in: store.context
            )) != nil
        }
        fetchedBatches += 1
        let saved = saveLocal()
        if saved, let voiceAudioRoot, !deletedVoiceIDs.isEmpty {
            VoiceAudioStore.removeAudioFiles(voiceIDs: deletedVoiceIDs, bucket: nil, in: voiceAudioRoot)
        }
        let durableApply: Bool
        if assetWriteFailedInBatch {
            // Keep the engine's change token from advancing past a failed
            // preview disk write (e.g. ENOSPC).
            libraryOwesASave = true
            durableApply = false
        } else if let error = applyError {
            noteLocalFailure(error, applying: true)
            durableApply = false
        } else if saved {
            for slot in slots { slot.troubles.savedHere(applied: true) }
            durableApply = true
        } else {
            durableApply = false
        }
        let touchedOwn = touchedZoneIDs.contains { slotsByZoneID[$0]?.kind == .own }
        if saved, touchedOwn {
            Task { @MainActor in
                LibraryDecisions.shared.reloadFromStore()
            }
            if !PartnerPhotosAutoSaver.isAutomatedTestHost {
                Task {
                    await PartnerPhotosAutoSaver.shared.noteSyncedBindingsUpdated()
                }
            }
        } else if saved, touchedCircleMeta {
            let syncDecisionCache = touchedCircleMetaDeletion
            Task { @MainActor in
                if syncDecisionCache {
                    PersonBindingStore.notifyBindingsChangedInStore()
                } else {
                    NotificationCenter.default.post(name: .libraryDecisionChanged, object: PeopleDecisionKeys.recipientBindings)
                }
            }
        }
        if saved, !fetchedOwnerSharedTrips.isEmpty { onOwnerSharedTripsFetched?(fetchedOwnerSharedTrips) }
        if saved, touchedOwnerSharingScope { onOwnerSharingScopeChanged?() }
        if saved, !unsharedPartnerTripIDs.isEmpty {
            if let handler = onPartnerTripsUnshared {
                handler(unsharedPartnerTripIDs)
            } else if clearedUnsharedAliases {
                Task { @MainActor in LibraryDecisions.shared.reloadKeyFromStore(CrossDeviceSyncKeys.privateChapterNamesKey) }
            }
        }
        let arrivedPartnerMediaIDs = batchPartnerMediaIDs
        batchPartnerMediaIDs.removeAll(keepingCapacity: true)
        if saved, !arrivedPartnerMediaIDs.isEmpty, !PartnerPhotosAutoSaver.isAutomatedTestHost {
            Task {
                await PartnerPhotosAutoSaver.shared.noteMediaAvailable(mediaIDs: arrivedPartnerMediaIDs)
            }
        }
        for zoneID in touchedZoneIDs {
            if let slot = slotsByZoneID[zoneID] {
                notifyZoneMembership(for: slot)
            }
        }
        stopIfUpdateNeeded()
        mirrorPendingIntoEngine()
        // A single record can fail after sibling SwiftData records were
        // committed. Announce only arrivals whose records are present locally,
        // since retrying the retained page will see those records as known.
        if saved {
            let committed = arrivals.filter { entry in
                guard store.record(for: entry.key) != nil else {
                    slotsByZoneID[entry.zoneID]?.pendingArrivalNames[entry.key] = nil
                    return false
                }
                return true
            }
            emitOrQueueArrivals(committed)
        }
        return durableApply
    }

    private func beginDirectReadArrivalBatch() {
        directReadBatchDepth += 1
    }

    private func endDirectReadArrivalBatch() {
        guard directReadBatchDepth > 0 else { return }
        directReadBatchDepth -= 1
        flushQueuedArrivalsIfReady()
    }

    private func flushQueuedArrivalsIfReady() {
        guard !isBatchingArrivals, !queuedFetchArrivals.isEmpty else { return }
        let eligible = queuedFetchArrivals.compactMap { entry -> SyncArrival? in
            guard let slot = slotsByZoneID[entry.zoneID],
                  slot.pendingArrivalNames.removeValue(forKey: entry.key) != nil,
                  slot.announcesArrivals, !slot.arrivalsSuppressed else { return nil }
            if case .circle(let id) = slot.kind {
                guard isDailyCirclesEnabled, slot.coordinator.hasLocalCircle(id: id) else { return nil }
            } else if entry.arrival.isDaily {
                guard isDailyCirclesEnabled else { return nil }
            } else if entry.arrival.kind == .voiceMemory {
                guard isVoiceMemoriesEnabled else { return nil }
            }
            return entry.arrival
        }
        queuedFetchArrivals.removeAll(keepingCapacity: true)
        if !eligible.isEmpty { onArrivals?(eligible) }
    }

    private func emitOrQueueArrivals(_ batch: [PendingArrival]) {
        guard !batch.isEmpty else { return }
        if isBatchingArrivals {
            queuedFetchArrivals.append(contentsOf: batch)
        } else {
            for entry in batch { slotsByZoneID[entry.zoneID]?.pendingArrivalNames[entry.key] = nil }
            onArrivals?(batch.map(\.arrival))
        }
    }

    private func settleDroppedRecords(for slot: ZoneSlot) {
        // Settle records dropped by this zone while another zone held them.
        if slot.kind == .partnerShared && !slot.phonePushOnly {
            slot.coordinator.settleDroppedAfterFetch { record in
                Self.linkWasDeleted(record, zoneHolds: { slot.coordinator.isInZone($0) })
            }
        } else {
            slot.coordinator.settleDroppedAfterFetch { _ in false }
        }
    }

    private func fetchFinished(for slot: ZoneSlot, markFetchedSinceStart: Bool = true) {
        settleDroppedRecords(for: slot)
        if context.hasChanges {
            if isScaleEnabled, slot.kind == .partnerShared {
                owesPartnerTripsInvalidation = true
            }
            saveLocal()
        }
        if slot.phoneWriter != nil {
            phoneCatchUp(for: slot)
        }
        let shouldSettle = (markFetchedSinceStart && (!slot.fetchedSinceStart || slot.coordinator.waitedForWholeZone))
            || slot.fetchBroughtDeletions
        if shouldSettle {
            if markFetchedSinceStart {
                slot.fetchedSinceStart = true
                slot.coordinator.waitedForWholeZone = false
            }
            slot.fetchBroughtDeletions = false
            onFetchSettled?()
        }
        if slot.kind == .partnerShared {
            onFetchCompleted?(slot.fetchBroughtShare)
            slot.fetchBroughtShare = false
        }
    }

    // MARK: Direct read

    /// Whether an engine is currently alive for direct-read error handling
    /// (matches `engine != nil` in production without excluding overlapping
    /// `engineFetching`, so a `.zoneGone` or failure observed during an
    /// in-flight RPC is never dropped).
    private var hasActiveEngineForDirectRead: Bool {
        #if DEBUG
        if testDirectReadHandler != nil || testFakeEngineActive { return !forgotten }
        #endif
        return engine != nil
    }

    private var hasActiveEngineForLiveDirectRead: Bool {
        #if DEBUG
        if testFakeEngineActive, testFakeSyncBackend != nil { return !forgotten }
        #endif
        return engine != nil && database != nil && !forgotten
    }

    private var canRunDirectRead: Bool {
        hasActiveEngineForDirectRead && !engineFetching
    }

    private func isSameDirectReadEngine(
        engineAtStart: CKSyncEngine?,
        generationAtStart: UInt64
    ) -> Bool {
        engine === engineAtStart && engineGeneration == generationAtStart
    }

    private func canContinueDirectRead(
        engineAtStart: CKSyncEngine?,
        generationAtStart: UInt64
    ) -> Bool {
        !Task.isCancelled
            && canRunDirectRead
            && isSameDirectReadEngine(engineAtStart: engineAtStart, generationAtStart: generationAtStart)
    }

    private func directReadNow() -> Date {
        #if DEBUG
        return testDirectReadNow?() ?? .now
        #else
        return .now
        #endif
    }

    private func directReadSleep(_ seconds: TimeInterval) async {
        guard seconds.isFinite, seconds > 0, !Task.isCancelled else { return }
        let bounded = min(seconds, directReadBatchPolicy.effectiveMaxSingleBackoff)
        #if DEBUG
        if let testDirectReadSleep {
            await testDirectReadSleep(bounded)
            return
        }
        #endif
        try? await Task.sleep(for: .seconds(bounded))
    }

    private func clampedDirectReadWaitSeconds(_ seconds: TimeInterval) -> TimeInterval {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return min(seconds, directReadBatchPolicy.effectiveMaxSharedGateBackoff)
    }

    private func needsParticipantProbe(_ slot: ZoneSlot) -> Bool {
        scope == .sharedDatabase && slot.kind == .partnerShared && !slot.didEndShare
            && slot.state.isCatchingUpAfterRestore && !slot.fetchedSinceStart
    }

    private func canTakeDirectReadToken(for slot: ZoneSlot) -> Bool {
        // Accepted friend/group circles in sharedCloudDatabase already exist on CloudKit
        // and never queue `.saveZone`; a slot registered dynamically onto an already-running
        // shared engine must be able to direct-read its initial listing even without pushes.
        // Fresh non-partner phonePushOnly `.own` slots with pending saves also probe directly
        // so an existing Mac-created zone is read first and a missing one triggers Q5 A creation.
        slot.fetchedSinceStart
            || slot.recoveringCircle
            || needsParticipantProbe(slot)
            || startedFromSavedState
            || slot.zoneSavedByEngine
            || (scope == .sharedDatabase && slot.space == .circle)
            || canCreatePhoneOwnZoneOnDemand(for: slot)
    }

    private func noteSavedZones(_ zoneIDs: [CKRecordZone.ID]) {
        for id in zoneIDs {
            guard let slot = slotsByZoneID[id] else { continue }
            slot.zoneSavedByEngine = true
            guard slot.ownZoneMissingRemotely else { continue }
            slot.ownZoneMissingRemotely = false
            guard slot.kind == .own,
                  slot.phonePushOnly,
                  !slot.isPartner,
                  scope == .privateDatabase,
                  !slot.state.isZonePendingDeletion,
                  slot.state.allBaseKeys().isEmpty,
                  slot.formats?.needsUpdate != true else { continue }
            // Do NOT unlock SyncDeviceRegistry blindly: CKModifyRecordZonesOperation
            // succeeds idempotently if Mac created `moments-own` in the meantime.
            // Reset directReadGate so syncNow (or .didSendChanges outside syncNow)
            // reads `moments-own` from `since: nil` first, learns the true zone format
            // and Mac records, and only then unlocks sending if compatible.
            slot.directReadGate.reset()
            if inSyncNowPass {
                onDemandOwnZoneCreatedInPass = true
            }
        }
    }

    private func noteDeletedZones(_ zoneIDs: [CKRecordZone.ID]) {
        for id in zoneIDs {
            slotsByZoneID[id]?.zoneSavedByEngine = false
            slotsByZoneID[id]?.ownZoneMissingRemotely = false
        }
    }

    private func isSlotEligibleForDirectRead(_ slot: ZoneSlot, now: Date) -> Bool {
        guard slot.formats?.needsUpdate != true, slot.directReadGate.isReady(now: now) else { return false }
        #if DEBUG
        if testDirectReadHandler != nil { return true }
        #endif
        let wholeZone: Bool = slot.formats.map { $0.needsDeviceList || $0.needsRefetch } ?? false
        if slot.directReadToken.load() == nil || wholeZone {
            return canTakeDirectReadToken(for: slot)
        }
        return true
    }

    /// Reads what changed in every registered zone since its last direct read,
    /// straight from CloudKit, and applies it through ``applyFetched``.
    ///
    /// When ``DailyCirclesFlag`` is off, executes the exact legacy sequential
    /// loop with zero batching or inter-batch sleep. When ``DailyCirclesFlag``
    /// is on, reads eligible zones in throttled batches via
    /// ``ZoneDirectRead/runBatched`` with `.requestRateLimited` / `.zoneBusy`
    /// retry-after backoff.
    @discardableResult
    func readZoneDirectly() async -> ZoneDirectRead.BatchRunReport {
        guard canRunDirectRead, !directReading else { return ZoneDirectRead.BatchRunReport() }
        if let sharedSlot { scheduleOwnerExitRetry(for: sharedSlot) }
        let engineAtStart = engine
        let generationAtStart = engineGeneration
        if !isDailyCirclesEnabled {
            for slot in slots {
                guard canContinueDirectRead(engineAtStart: engineAtStart, generationAtStart: generationAtStart),
                      slot.formats?.needsUpdate != true,
                      slotsByZoneID[slot.zoneID] === slot else { continue }
                slot.directReadGate.maxHold = nil
                await readSlotDirectly(slot)
            }
            return ZoneDirectRead.BatchRunReport()
        }

        let now = directReadNow()
        let sharedCap = directReadBatchPolicy.effectiveMaxSharedGateBackoff
        directReadSharedGate.maxHold = sharedCap
        directReadSharedGate.healClockRollbackIfNeeded(now: now)
        for slot in slots {
            slot.directReadGate.maxHold = sharedCap
            slot.directReadGate.healClockRollbackIfNeeded(now: now)
        }
        guard directReadSharedGate.isReady(now: now) else {
            MomentsLog.notice(.sharing, "direct-read-shared-gate-held")
            return ZoneDirectRead.BatchRunReport()
        }

        let eligibleZoneIDs = slots.compactMap { slot -> CKRecordZone.ID? in
            guard isSlotEligibleForDirectRead(slot, now: now) else { return nil }
            return slot.zoneID
        }
        guard !eligibleZoneIDs.isEmpty else { return ZoneDirectRead.BatchRunReport() }

        directReading = true
        batchedDirectReadWasTokenTake.removeAll(keepingCapacity: true)
        batchedDirectReadSlotIDs.removeAll(keepingCapacity: true)
        beginDirectReadArrivalBatch()
        defer {
            endDirectReadArrivalBatch()
            directReading = false
            batchedDirectReadWasTokenTake.removeAll(keepingCapacity: false)
            batchedDirectReadSlotIDs.removeAll(keepingCapacity: false)
        }

        let report = await ZoneDirectRead.runBatched(
            zoneIDs: eligibleZoneIDs,
            dailyCirclesEnabled: true,
            policy: directReadBatchPolicy,
            shouldContinue: { [weak self] in
                guard let self else { return false }
                return await self.canContinueDirectRead(engineAtStart: engineAtStart, generationAtStart: generationAtStart)
            },
            sleep: { [weak self] seconds in
                await self?.directReadSleep(seconds)
            },
            readZone: { [weak self] zoneID, attempt in
                guard let self else { return nil }
                return await self.readSlotDirectlyForBatch(
                    zoneID: zoneID,
                    attempt: attempt,
                    engineAtStart: engineAtStart,
                    generationAtStart: generationAtStart
                )
            },
            onFinalFailure: { [weak self] zoneID, error in
                guard let self else { return }
                await self.handleBatchedDirectReadFailure(
                    zoneID: zoneID,
                    error: error,
                    engineAtStart: engineAtStart,
                    generationAtStart: generationAtStart
                )
            }
        )
        if !Task.isCancelled,
           isSameDirectReadEngine(engineAtStart: engineAtStart, generationAtStart: generationAtStart),
           report.stoppedEarlyForRateLimit {
            let safeWait = clampedDirectReadWaitSeconds(report.rateLimitWaitSeconds)
            if safeWait > 0 {
                directReadSharedGate.maxHold = directReadBatchPolicy.effectiveMaxSharedGateBackoff
                directReadSharedGate.wait(safeWait, now: directReadNow())
                MomentsLog.notice(.sharing, "direct-read-batch-rate-limited", count: ZoneDirectRead.safeLogWaitSeconds(safeWait))
            }
        }
        return report
    }

    private func readSlotDirectlyForBatch(
        zoneID: CKRecordZone.ID,
        attempt: Int,
        engineAtStart: CKSyncEngine?,
        generationAtStart: UInt64
    ) async -> Error? {
        guard canContinueDirectRead(engineAtStart: engineAtStart, generationAtStart: generationAtStart),
              let slot = slotsByZoneID[zoneID],
              slot.formats?.needsUpdate != true else { return nil }
        if attempt == 0 {
            guard slot.directReadGate.take(now: directReadNow()) else { return nil }
            batchedDirectReadSlotIDs[zoneID] = (slot.instanceID, slot.successfulReads)
        } else {
            guard batchedDirectReadSlotIDs[zoneID]?.id == slot.instanceID,
                  batchedDirectReadSlotIDs[zoneID]?.reads == slot.successfulReads else { return nil }
        }
        let error: Error?
        #if DEBUG
        if let testDirectReadHandler {
            batchedDirectReadWasTokenTake[zoneID] = false
            error = await testDirectReadHandler(zoneID, attempt)
        } else {
            error = await readSlotLiveForBatch(slot)
        }
        #else
        error = await readSlotLiveForBatch(slot)
        #endif
        guard isSameDirectReadEngine(engineAtStart: engineAtStart, generationAtStart: generationAtStart),
              slotsByZoneID[zoneID] === slot else {
            return nil
        }
        if error == nil, attempt > 0 {
            slot.directReadGate.wait(0, now: directReadNow())
        }
        return error
    }

    private func readSlotLiveForBatch(_ slot: ZoneSlot) async -> Error? {
        let wholeZone: Bool = slot.formats.map { $0.needsDeviceList || $0.needsRefetch } ?? false
        guard let start = slot.directReadToken.load(), !wholeZone else {
            guard canTakeDirectReadToken(for: slot) else { return nil }
            batchedDirectReadWasTokenTake[slot.zoneID] = true
            return await takeDirectReadTokenCore(for: slot)
        }
        batchedDirectReadWasTokenTake[slot.zoneID] = false
        return await readSlotPagesCore(slot, startToken: start)
    }

    private func handleBatchedDirectReadFailure(
        zoneID: CKRecordZone.ID,
        error: Error,
        engineAtStart: CKSyncEngine?,
        generationAtStart: UInt64
    ) async {
        guard hasActiveEngineForDirectRead,
              isSameDirectReadEngine(engineAtStart: engineAtStart, generationAtStart: generationAtStart),
              let expectedSlotID = batchedDirectReadSlotIDs[zoneID],
              let slot = slotsByZoneID[zoneID],
              slot.instanceID == expectedSlotID.id, slot.successfulReads == expectedSlotID.reads else { return }
        if batchedDirectReadWasTokenTake[zoneID] == true {
            await handleDirectReadTokenFailure(error, in: slot)
        } else {
            await directReadFailed(error, in: slot)
        }
    }

    private func readSlotDirectly(_ slot: ZoneSlot) async {
        guard canRunDirectRead, !directReading, slot.formats?.needsUpdate != true else { return }
        let reads = slot.successfulReads
        let engineAtStart = engine
        let generationAtStart = engineGeneration
        #if DEBUG
        if let testDirectReadHandler {
            guard slot.directReadGate.take(now: directReadNow()) else { return }
            directReading = true
            defer { directReading = false }
            if let error = await testDirectReadHandler(slot.zoneID, 0),
               reads == slot.successfulReads,
               isSameDirectReadEngine(engineAtStart: engineAtStart, generationAtStart: generationAtStart),
               slotsByZoneID[slot.zoneID] === slot {
                await directReadFailed(error, in: slot)
            }
            return
        }
        #endif
        guard hasActiveEngineForLiveDirectRead else { return }
        let wholeZone: Bool = slot.formats.map { $0.needsDeviceList || $0.needsRefetch } ?? false
        guard let start = slot.directReadToken.load(), !wholeZone else {
            guard canTakeDirectReadToken(for: slot), slot.directReadGate.take(now: directReadNow()) else { return }
            directReading = true
            await takeDirectReadToken(for: slot)
            return
        }
        guard slot.directReadGate.take(now: directReadNow()) else { return }
        directReading = true
        defer { directReading = false }
        if let error = await readSlotPagesCore(slot, startToken: start),
           reads == slot.successfulReads,
           isSameDirectReadEngine(engineAtStart: engineAtStart, generationAtStart: generationAtStart),
           slotsByZoneID[slot.zoneID] === slot {
            await directReadFailed(error, in: slot)
        }
    }

    private func finishIncrementalRead(for slot: ZoneSlot, applied: Bool, pages: Int) {
        slot.coordinator.zoneIsComplete = true
        zoneReadToTheEnd(for: slot, fromStart: false)
        slot.troubles.ended(.fetch)
        if applied || slot.coordinator.waitedForWholeZone {
            if applied { MomentsLog.notice(.sharing, "direct-read-applied", count: pages) }
            fetchFinished(for: slot)
            slot.status.lastSync = .now
            publish(slot: slot)
        }
        publishIfTroubleChanged()
    }

    private func readSlotPagesCore(_ slot: ZoneSlot, startToken: CKServerChangeToken) async -> Error? {
        guard let database else { return nil }
        slot.troubles.began(.fetch)
        var fetchEnded = false
        beginDirectReadArrivalBatch()
        defer {
            endDirectReadArrivalBatch()
            if !fetchEnded {
                // Close the interrupted `.fetch` pass without falsely clearing
                // prior troubles when an earlier page answered before failure.
                slot.troubles.began(.fetch)
                slot.troubles.ended(.fetch)
                publishIfTroubleChanged()
            }
        }
        let engineAtStart = engine
        let generationAtStart = engineGeneration
        var token = startToken
        var applied = false
        var pages = 0
        let wasComplete = slot.coordinator.zoneIsComplete
        do {
            while true {
                let batches = (fetchedBatches, sentBatches)
                let page = try await ZoneDirectRead.page(in: database, zoneID: slot.zoneID, since: token)
                guard isSameDirectReadEngine(engineAtStart: engineAtStart, generationAtStart: generationAtStart),
                      engine != nil, !engineFetching,
                      slotsByZoneID[slot.zoneID] === slot,
                      batches == (fetchedBatches, sentBatches) else {
                    MomentsLog.notice(.sharing, "direct-read-overtaken")
                    break
                }
                slot.troubles.iCloudAnswered(.fetch)
                let deletions = page.deletions.filter { !isOwnDeleteUnderWay($0, in: slot) }
                let hasChanges = !page.modifications.isEmpty || !deletions.isEmpty
                if hasChanges {
                    if !applied { slot.coordinator.zoneIsComplete = false }
                    applied = true
                    pages += 1
                }
                let durableApply = try applyDirectReadPage(
                    modifications: page.modifications,
                    deletions: deletions,
                    saveToken: { try slot.directReadToken.save(page.token) }
                )
                guard isSameDirectReadEngine(engineAtStart: engineAtStart, generationAtStart: generationAtStart),
                      engine != nil, slotsByZoneID[slot.zoneID] === slot else { return nil }
                guard durableApply else {
                    // Keep this page replayable, including after a restart.
                    return DirectReadApplyRetry()
                }
                token = page.token
                if !page.moreComing {
                    finishIncrementalRead(for: slot, applied: applied, pages: pages)
                    fetchEnded = true
                    return nil
                }
            }
        } catch {
            if !applied { slot.coordinator.zoneIsComplete = wasComplete }
            guard isSameDirectReadEngine(engineAtStart: engineAtStart, generationAtStart: generationAtStart),
                  slotsByZoneID[slot.zoneID] === slot else {
                return nil
            }
            return error
        }
        if !applied { slot.coordinator.zoneIsComplete = wasComplete }
        return nil
    }

    /// Applies one incremental page and advances its token only after the
    /// local records are durable. The token writer is injected so tests can
    /// exercise this production unit without a live CKDatabase.
    private func applyDirectReadPage(
        modifications: [CKRecord],
        deletions: [(id: CKRecord.ID, type: CKRecord.RecordType)],
        saveToken: () throws -> Void
    ) throws -> Bool {
        if modifications.isEmpty && deletions.isEmpty {
            try saveToken()
            return true
        }
        let durableApply = applyFetched(modifications: modifications, deletions: deletions)
        guard durableApply else { return false }
        try saveToken()
        return true
    }

    private func directReadFailed(_ error: Error, in slot: ZoneSlot) async {
        switch ZoneDirectRead.failure(of: error, in: slot.zoneID) {
        case .zoneGone:
            slot.zoneSavedByEngine = false
            MomentsLog.notice(.sharing, "direct-read-zone-gone")
            if slot.kind == .partnerShared,
               (scope == .sharedDatabase
                   || slot.phonePushOnly
                   || shouldEndOwnerPartnerSharedForDirectReadZoneGone(slot: slot, isUserDeletedZone: Self.isUserDeletedZone(error))),
               hasActiveEngineForDirectRead {
                shareEnded()
            } else if case .circle = slot.kind,
                      shouldEndCircleForZoneGone(slot: slot, isUserDeletedZone: Self.isUserDeletedZone(error)),
                      hasActiveEngineForDirectRead {
                circleZoneEnded(slot: slot)
            } else if slot.kind == .own, !slot.phonePushOnly, scope == .privateDatabase,
                      (Self.isUserDeletedZone(error) || !slot.state.allBaseKeys().isEmpty) {
                let reason: OwnZoneRemoteDeletionReason = Self.isUserDeletedZone(error) ? .userPurged : .zoneDeleted
                await handleOwnZoneRemotelyDeleted(slot: slot, engine: engine, reason: reason)
            } else if slot.kind == .own, slot.phonePushOnly, !Self.isUserDeletedZone(error) {
                _ = requestOnDemandPhoneOwnZoneCreation(for: slot)
            }
        case .tokenExpired:
            slot.directReadToken.noteExpired()
            MomentsLog.notice(.sharing, "direct-read-token-expired")
        case .wait(let seconds):
            applyDirectReadWait(seconds, to: slot)
        case .other:
            MomentsLog.error(.sharing, "direct-read-failed", error: error, count: slot.coordinator.pending.count)
        }
    }

    private func applyDirectReadWait(_ seconds: TimeInterval, to slot: ZoneSlot) {
        if isDailyCirclesEnabled {
            let safeSeconds = clampedDirectReadWaitSeconds(seconds)
            slot.directReadGate.maxHold = directReadBatchPolicy.effectiveMaxSharedGateBackoff
            slot.directReadGate.wait(safeSeconds, now: directReadNow())
            MomentsLog.notice(.sharing, "direct-read-wait", count: ZoneDirectRead.safeLogWaitSeconds(safeSeconds))
        } else {
            let finiteWait = (seconds.isFinite && seconds > 0) ? seconds : 0
            slot.directReadGate.maxHold = nil
            slot.directReadGate.wait(finiteWait, now: directReadNow())
            MomentsLog.notice(.sharing, "direct-read-wait", count: ZoneDirectRead.safeLogWaitSeconds(finiteWait))
        }
    }

    private var hasActiveEngineForTokenTake: Bool {
        #if DEBUG
        if testTokenTakeHandler != nil { return testSimulatedTokenTakeEngineActive && !forgotten }
        if testFakeEngineActive { return !forgotten }
        #endif
        return engine != nil && !forgotten
    }

    @discardableResult
    private func startTakingDirectReadToken(for slot: ZoneSlot) -> Bool {
        guard hasActiveEngineForTokenTake,
              !directReading,
              slot.formats?.needsUpdate != true,
              slot.directReadGate.take(now: directReadNow()) else { return false }
        let expectedEngine = engine
        let expectedGeneration = engineGeneration
        let expectedSlotID = slot.instanceID
        let reads = slot.successfulReads
        directReading = true
        let zoneID = slot.zoneID
        Task.detached { [weak self] in
            await self?.takeDirectReadToken(
                forZoneID: zoneID,
                expectedEngine: expectedEngine,
                expectedGeneration: expectedGeneration,
                expectedSlotID: expectedSlotID,
                expectedReads: reads
            )
        }
        return true
    }

    private func takeDirectReadToken(
        forZoneID zoneID: CKRecordZone.ID,
        expectedEngine: CKSyncEngine?,
        expectedGeneration: UInt64,
        expectedSlotID: UUID,
        expectedReads: UInt64? = nil
    ) async {
        guard hasActiveEngineForTokenTake,
              isSameDirectReadEngine(engineAtStart: expectedEngine, generationAtStart: expectedGeneration),
              let slot = slotsByZoneID[zoneID],
              slot.instanceID == expectedSlotID, expectedReads == nil || expectedReads == slot.successfulReads else {
            directReading = false
            return
        }
        await takeDirectReadToken(for: slot)
    }

    private func takeDirectReadToken(for slot: ZoneSlot) async {
        defer { directReading = false }
        guard hasActiveEngineForTokenTake else { return }
        let reads = slot.successfulReads
        let engineAtStart = engine
        let generationAtStart = engineGeneration
        let expectedSlotID = slot.instanceID
        let error: Error?
        #if DEBUG
        if let testTokenTakeHandler {
            error = await testTokenTakeHandler(slot.zoneID)
        } else {
            error = await takeDirectReadTokenCore(for: slot)
        }
        #else
        error = await takeDirectReadTokenCore(for: slot)
        #endif
        guard let error, reads == slot.successfulReads,
              hasActiveEngineForTokenTake,
              isSameDirectReadEngine(engineAtStart: engineAtStart, generationAtStart: generationAtStart),
              slotsByZoneID[slot.zoneID]?.instanceID == expectedSlotID else { return }
        await handleDirectReadTokenFailure(error, in: slot)
    }

    @discardableResult
    private func handleDirectReadTokenFailure(_ error: Error, in slot: ZoneSlot) async -> Bool {
        guard !forgotten else { return false }
        let failure = ZoneDirectRead.failure(of: error, in: slot.zoneID)
        if (needsParticipantProbe(slot) || slot.recoveringCircle), failure != .zoneGone {
            noteFailure(error, during: .fetch, slot: slot)
        }
        var wantsZoneSave = false
        switch failure {
        case .wait(let seconds):
            applyDirectReadWait(seconds, to: slot)
        case .zoneGone:
            slot.zoneSavedByEngine = false
            if slot.kind == .own, scope == .privateDatabase, !slot.state.isZonePendingDeletion {
                if Self.isUserDeletedZone(error) || !slot.state.allBaseKeys().isEmpty {
                    if !slot.phonePushOnly {
                        await handleOwnZoneRemotelyDeleted(slot: slot, engine: engine, reason: Self.isUserDeletedZone(error) ? .userPurged : .zoneDeleted)
                    }
                } else if slot.phonePushOnly {
                    wantsZoneSave = requestOnDemandPhoneOwnZoneCreation(for: slot)
                } else if !slot.coordinator.pending.isEmpty {
                    wantsZoneSave = true
                    queueZoneSaveIfNeeded(for: slot)
                }
            } else if slot.recoveringCircle, hasActiveEngineForTokenTake {
                circleZoneEnded(slot: slot)
            } else if slot.kind == .partnerShared,
                      (scope == .sharedDatabase
                          || slot.phonePushOnly
                          || shouldEndOwnerPartnerSharedForDirectReadZoneGone(slot: slot, isUserDeletedZone: Self.isUserDeletedZone(error))),
                      hasActiveEngineForTokenTake {
                shareEnded()
            }
        default: break
        }
        MomentsLog.notice(.sharing, "direct-read-token-not-taken")
        return wantsZoneSave
    }

    nonisolated static func directReadLibraryMissingCount(
        present: Set<String>,
        listedRecordNames: Set<String>,
        failedRecordNames: Set<String>
    ) -> Int {
        present.subtracting(listedRecordNames).union(failedRecordNames).count
    }

    @discardableResult
    private func completeDirectReadTokenListing(
        for slot: ZoneSlot,
        missing: Int,
        libraryMissing: Int = 0,
        drainedAllPages: Bool = true,
        didApplyChanges: Bool = false
    ) -> Bool {
        let formatsComplete = drainedAllPages && missing == 0
        let zoneListingComplete = formatsComplete && libraryMissing == 0 && !libraryOwesASave && slot.formats?.needsUpdate != true
        var clearedInitialFetch = false
        if zoneListingComplete {
            slot.coordinator.zoneIsComplete = true
            if slot.status.isInitialFetch {
                finishInitialFetchIfNeeded(for: slot)
                clearedInitialFetch = true
            }
            if canAnnounceSlot(slot), !slot.state.isCatchingUpAfterRestore {
                slot.announcesArrivals = true
            }
        }
        if formatsComplete, !libraryOwesASave {
            slot.ownZoneMissingRemotely = false
            removePendingZoneSaves(for: slot.zoneID)
            if slot.formats != nil {
                zoneReadToTheEnd(for: slot, fromStart: true)
            } else {
                mirrorPendingIntoEngine(for: slot)
            }
        } else if missing > 0 {
            MomentsLog.notice(.sharing, "direct-read-records-missing", count: missing)
        }
        if libraryMissing > 0 {
            MomentsLog.notice(.sharing, "direct-read-library-records-missing", count: libraryMissing)
        }
        if clearedInitialFetch {
            publish(slot: slot)
        }
        if slot.formats?.needsUpdate != true {
            if !libraryOwesASave,
               didApplyChanges || (zoneListingComplete && (!slot.fetchedSinceStart || slot.coordinator.waitedForWholeZone)) {
                fetchFinished(for: slot, markFetchedSinceStart: zoneListingComplete)
            } else if didApplyChanges, libraryOwesASave {
                settleDroppedRecords(for: slot)
                if context.hasChanges {
                    if isScaleEnabled, slot.kind == .partnerShared {
                        owesPartnerTripsInvalidation = true
                    }
                } else {
                    try? slot.coordinator.flush()
                }
            }
        }
        return zoneListingComplete
    }

    private func takeDirectReadTokenCore(for slot: ZoneSlot) async -> Error? {
        guard hasActiveEngineForLiveDirectRead else { return nil }
        slot.troubles.began(.fetch)
        var fetchEnded = false
        beginDirectReadArrivalBatch()
        defer {
            endDirectReadArrivalBatch()
            if !fetchEnded {
                slot.troubles.began(.fetch)
                slot.troubles.ended(.fetch)
                publishIfTroubleChanged()
            }
        }
        let engineAtStart = engine
        let generationAtStart = engineGeneration
        let batches = (fetchedBatches, sentBatches)
        var token: CKServerChangeToken?
        #if DEBUG
        var drainedFakePages = false
        #else
        let drainedFakePages = false
        #endif
        var zoneListingComplete = false
        var listed: [CKRecord] = []
        var present = Set<String>()
        let keys: [CKRecord.FieldKey] = slot.formats == nil ? [] : [SyncSchema.formatField]
        do {
            #if DEBUG
            if database == nil, testFakeEngineActive, let fakeBackend = testFakeSyncBackend {
                let page = try await fakeBackend.directReadPage(zoneID: slot.zoneID, desiredKeys: keys)
                listed = page.modifications
                present.formUnion(page.presentIDs.map(\.recordName))
                drainedFakePages = true
            } else if let database {
                while true {
                    let page = try await ZoneDirectRead.page(in: database, zoneID: slot.zoneID, since: token, desiredKeys: keys)
                    listed += page.modifications
                    present.formUnion(page.presentIDs.map(\.recordName))
                    token = page.token
                    if !page.moreComing { break }
                }
            }
            #else
            if let database {
                while true {
                    let page = try await ZoneDirectRead.page(in: database, zoneID: slot.zoneID, since: token, desiredKeys: keys)
                    listed += page.modifications
                    present.formUnion(page.presentIDs.map(\.recordName))
                    token = page.token
                    if !page.moreComing { break }
                }
            }
            #endif
            guard isSameDirectReadEngine(engineAtStart: engineAtStart, generationAtStart: generationAtStart),
                  hasActiveEngineForLiveDirectRead, !engineFetching,
                  slotsByZoneID[slot.zoneID] === slot,
                  batches == (fetchedBatches, sentBatches) else { return nil }
            slot.troubles.iCloudAnswered(.fetch)
            let changed = listed.filter { !isKnownAsIs($0, in: slot) }.map(\.recordID)
            let deletions = slot.directReadToken.expired ? [] : deletionsMissing(present: present, in: slot)
            var fetched: [CKRecord] = []
            var failed: [CKRecord.ID] = []
            var recordFailure: Error?
            for start in stride(from: 0, to: changed.count, by: 200) {
                let ids = Array(changed[start..<min(start + 200, changed.count)])
                let results = try await readRecords(ids)
                for id in ids {
                    guard let result = results[id] else {
                        failed.append(id)
                        continue
                    }
                    switch result {
                    case .success(let record):
                        fetched.append(record)
                    case .failure(let error):
                        if (error as? CKError)?.code != .unknownItem {
                            failed.append(id)
                            if recordFailure == nil { recordFailure = error }
                        }
                    }
                }
            }
            let listedNames = Set(listed.map(\.recordID.recordName))
            let failedNames = Set(failed.map(\.recordName))
            let libraryMissing = Self.directReadLibraryMissingCount(
                present: present,
                listedRecordNames: listedNames,
                failedRecordNames: failedNames
            )
            let missing: Int = slot.formats.map { registry in
                let names: [SyncDeviceRegistry.ListedRecord] = listed.map { record in
                    SyncDeviceRegistry.ListedRecord(
                        recordName: record.recordID.recordName,
                        recordType: record.recordType,
                        format: CloudKitRecordCoding.format(of: record)
                    )
                }
                return registry.missedByListing(present: present, listed: names, failed: failedNames)
            } ?? 0
            guard isSameDirectReadEngine(engineAtStart: engineAtStart, generationAtStart: generationAtStart),
                  hasActiveEngineForLiveDirectRead, !engineFetching,
                  slotsByZoneID[slot.zoneID] === slot,
                  batches == (fetchedBatches, sentBatches) else { return nil }
            let didApplyChanges = !fetched.isEmpty || !deletions.isEmpty
            if didApplyChanges {
                MomentsLog.notice(.sharing, "direct-read-caught-up", count: fetched.count + deletions.count)
                applyFetched(modifications: fetched, deletions: deletions, explicitDeletions: false)
                guard isSameDirectReadEngine(engineAtStart: engineAtStart, generationAtStart: generationAtStart),
                      hasActiveEngineForLiveDirectRead, slotsByZoneID[slot.zoneID] === slot else { return nil }
            }
            zoneListingComplete = completeDirectReadTokenListing(
                for: slot,
                missing: missing,
                libraryMissing: libraryMissing,
                drainedAllPages: token != nil || drainedFakePages,
                didApplyChanges: didApplyChanges
            )
            // The listing itself succeeded, but an incomplete library still
            // needs a retry. A record failure cannot prove zone deletion.
            if libraryMissing > 0, slot.state.isRebuildingEmptyLibrary {
                let trouble = recordFailure.flatMap { SyncTrouble.of($0) } ?? .busy
                slot.troubles.failed(trouble, during: .fetch)
            }
            slot.troubles.ended(.fetch)
            fetchEnded = true
            publishIfTroubleChanged()
        } catch {
            guard hasActiveEngineForLiveDirectRead,
                  isSameDirectReadEngine(engineAtStart: engineAtStart, generationAtStart: generationAtStart),
                  slotsByZoneID[slot.zoneID] === slot else {
                return nil
            }
            return error
        }
        guard zoneListingComplete, let token else { return nil }
        do {
            try slot.directReadToken.save(token)
        } catch {
            MomentsLog.error(.sharing, "direct-read-token-not-saved", error: error, count: 0)
        }
        return nil
    }

    private func deletionsMissing(present: Set<String>, in slot: ZoneSlot) -> [(id: CKRecord.ID, type: CKRecord.RecordType)] {
        guard !present.isEmpty else { return [] }
        var missing: [(id: CKRecord.ID, type: CKRecord.RecordType)] = []
        let keys = slot.state.allBaseKeys()
        for key in keys {
            if !isCoupleRitualsEnabled && SyncCoordinator.isCoupleRitualKey(key) { continue }
            if !isVoiceMemoriesEnabled && key.type.isVoiceMemoryType { continue }
            guard let entry = slot.state.baseEntry(for: key), !present.contains(entry.recordName),
                  let wireType = SyncWireNames.recordTypeName(key.type, in: slot.space) else { continue }
            let deletion = (id: CKRecord.ID(recordName: entry.recordName, zoneID: slot.zoneID), type: wireType)
            if isOwnDeleteUnderWay(deletion, in: slot) { continue }
            missing.append(deletion)
        }
        if keys.count > 20, missing.count * 2 > keys.count {
            MomentsLog.notice(.sharing, "direct-read-deletions-held-back", count: missing.count)
            return []
        }
        return missing
    }

    private func isOwnDeleteUnderWay(_ deletion: (id: CKRecord.ID, type: CKRecord.RecordType), in slot: ZoneSlot) -> Bool {
        let name = deletion.id.recordName
        if slot.inFlight[name] != nil { return true }
        guard let type = SyncWireNames.decode(recordTypeName: deletion.type, in: slot.space),
              let key = slot.coordinator.localKey(type: type, recordName: name) else { return false }
        return slot.coordinator.pending.pending(key)?.operation == .delete
    }

    private func isKnownAsIs(_ record: CKRecord, in slot: ZoneSlot) -> Bool {
        if slot.kind == .partnerShared, Self.isShare(recordType: record.recordType, zoneID: record.recordID.zoneID, of: slot.zoneID) {
            return false
        }
        if record.recordType == SyncSchema.deviceRecordType { return slot.formats == nil }
        guard let type = SyncWireNames.decode(recordTypeName: record.recordType, in: slot.space) else { return true }
        if !isCoupleRitualsEnabled {
            if type.isCoupleRitualType { return true }
            if slot.kind == .own, type == .peopleGroup,
               record.recordID.recordName == slot.capsuleOpenedIDsRecordName {
                return true
            }
        }
        if !isVoiceMemoriesEnabled && type.isVoiceMemoryType { return true }
        guard let key = slot.coordinator.localKey(type: type, recordName: record.recordID.recordName) else { return false }
        if !isCoupleRitualsEnabled && slot.kind == .own && SyncCoordinator.isCoupleRitualKey(key) { return true }
        if isScaleEnabled {
            guard slot.state.hasBase(for: key) else { return false }
            if let cachedTag = slot.state.baseChangeTag(for: key) {
                return cachedTag == record.recordChangeTag
            }
        }
        guard let fields = slot.state.baseEntry(for: key)?.systemFields,
              let tag = CloudKitRecordCoding.decodeSystemFields(fields)?.recordChangeTag else { return false }
        return tag == record.recordChangeTag
    }

    // MARK: Sync format and device list

    private func engineFetchedTheZone(for slot: ZoneSlot) {
        guard slot.engineReadTheZone else { return }
        zoneReadToTheEnd(for: slot, fromStart: !startedFromSavedState && !slot.fetchedSinceStart)
    }

    private func isReadable(_ ckRecord: CKRecord, in slot: ZoneSlot) -> Bool {
        guard let formats = slot.formats else { return true }
        return formats.admits(format: CloudKitRecordCoding.format(of: ckRecord))
    }

    private func zoneReadToTheEnd(for slot: ZoneSlot, fromStart: Bool) {
        guard let formats = slot.formats else { return }
        if fromStart { formats.fetchFromStartCompleted() } else { formats.fetchCompleted() }
        saveLocal()
        mirrorPendingIntoEngine()
    }

    private func registrationToSend(for slot: ZoneSlot, now: Date, engine: CKSyncEngine?) -> CKRecord? {
        guard let formats = slot.formats, slot.registrationInFlight == nil, registrationMayGo(for: slot, now: now) else { return nil }
        #if DEBUG
        if slot.kind == .partnerShared && (labStorageFull || labBusy) { return nil }
        #endif
        guard let due = formats.registrationToSend(now: now) else {
            let ownID = CKRecord.ID(recordName: formats.ownRecordName, zoneID: slot.zoneID)
            if let engine {
                let listed = engine.state.pendingRecordZoneChanges.contains { change in
                    if case .saveRecord(let id) = change { return id == ownID }
                    return false
                }
                if listed { engine.state.remove(pendingRecordZoneChanges: [.saveRecord(ownID)]) }
            }
            #if DEBUG
            if engine == nil, let fakeBackend = testFakeSyncBackend {
                fakeBackend.removePendingRecordChanges([ownID])
            }
            #endif
            return nil
        }
        slot.registrationInFlight = due.entry
        return CloudKitRecordCoding.ckRecord(
            device: due.entry,
            zoneID: slot.zoneID,
            systemFields: due.systemFields,
            currentAccountID: accounts.currentAccountID
        )
    }

    private func registrationSaved(_ ckRecord: CKRecord, in slot: ZoneSlot) {
        guard let entry = slot.registrationInFlight, ckRecord.recordID.recordName == entry.recordName else { return }
        slot.registrationInFlight = nil
        slot.formats?.didSendRegistration(entry, systemFields: CloudKitRecordCoding.encodeSystemFields(ckRecord))
    }

    private func registrationFailed(
        _ error: CKError,
        in slot: ZoneSlot,
        engine: CKSyncEngine?,
        handledOwnZoneDeletion: inout Bool
    ) async {
        slot.registrationInFlight = nil
        switch error.code {
        case .serverRecordChanged:
            slot.formats?.registrationConflicted(serverSystemFields: error.serverRecord.map(CloudKitRecordCoding.encodeSystemFields))
        case .unknownItem:
            slot.formats?.registrationIsGone()
        case .quotaExceeded:
            noteFailure(error, during: .send, slot: slot)
            storageIsFull()
        case .networkFailure, .networkUnavailable, .serviceUnavailable, .requestRateLimited,
             .zoneBusy, .notAuthenticated, .accountTemporarilyUnavailable, .operationCancelled,
             .serverResponseLost, .batchRequestFailed, .limitExceeded:
            break
        case .zoneNotFound, .userDeletedZone:
            await handleZoneNotFound(
                in: slot,
                engine: engine,
                code: error.code,
                handledOwnZoneDeletion: &handledOwnZoneDeletion
            )
        default:
            slot.registrationNotBefore = Date.now.addingTimeInterval(60 * 60)
            MomentsLog.error(.sharing, "device-entry-not-saved", error: error, count: slot.coordinator.pending.count)
        }
    }

    private func registrationMayGo(for slot: ZoneSlot, now: Date) -> Bool {
        guard !slot.recoveringCircle else { return false }
        guard let notBefore = slot.registrationNotBefore else { return true }
        return now.timeIntervalSince(notBefore) > 0
    }

    // MARK: Helpers

    #if DEBUG
    private var testInboxCreationDate: Date?
    func testSetInboxCreationDate(_ date: Date) { testInboxCreationDate = date }
    #endif

    // Never stamp a cached base with today's recipient. A live zone record
    // is required, and a receipt from another generation is never replaced.
    private func bindFetchedInboxPost(_ id: String, record: CKRecord, verified: InboxShareGate.Verified) {
        guard let slot = sharedSlot, slot.inboxGate?.verified == verified,
              record.recordID.zoneID == slot.zoneID, record.recordType == SyncRecordType.dailyMoment.rawValue,
              slot.state.baseRecordName(for: SyncRecordKey(.dailyMoment, id)) == record.recordID.recordName,
              !previews.hasInboxReceipt(id) else { return }
        #if DEBUG
        let serverDate = record.creationDate ?? testInboxCreationDate
        #else
        let serverDate = record.creationDate
        #endif
        guard let created = verified.created, let posted = serverDate, posted.isOnOrAfter(created) else { return }
        try? previews.bindInboxDaily(id, to: verified.generation)
    }

    #if os(macOS)
    // Startup can fetch before the participant lookup finishes. For those
    // posts and pre-upgrade bases, re-read only system fields from this zone.
    func resumeMacInbox(generation: String) async -> Bool {
        guard let slot = sharedSlot, !slot.phonePushOnly, !forgotten,
              let verified = slot.inboxGate?.verified, verified.generation == generation else { return false }
        let keys = slot.state.allBaseKeys().filter { $0.type == .dailyMoment && $0.id.hasPrefix("share-") }
        let missing = keys.filter { !previews.hasInboxReceipt($0.id) }
        for start in stride(from: 0, to: missing.count, by: 100) {
            guard slot.inboxGate?.verified == verified else { return false }
            let ids = missing[start...].prefix(100).compactMap { key in
                slot.state.baseRecordName(for: key).map { CKRecord.ID(recordName: $0, zoneID: slot.zoneID) }
            }
            guard !ids.isEmpty, let answers = try? await inboxSystemFields(ids) else { continue }
            for (recordID, result) in answers {
                guard let record = try? result.get(),
                      let key = slot.coordinator.localKey(type: .dailyMoment, recordName: recordID.recordName),
                      key.id.hasPrefix("share-") else { continue }
                bindFetchedInboxPost(key.id, record: record, verified: verified)
            }
        }
        return slot.inboxGate?.verified == verified && keys.contains { slot.coordinator.holdLocalSave?($0) == false }
    }

    private func inboxSystemFields(_ ids: [CKRecord.ID]) async throws -> [CKRecord.ID: Result<CKRecord, Error>] {
        #if DEBUG
        if let testFakeSyncBackend { return try await testFakeSyncBackend.fetchRecords(ids: ids) }
        #endif
        guard let database else { return [:] }
        return try await database.records(for: ids, desiredKeys: [])
    }
    #endif

    #if os(iOS)
    // A successful import may already have retired its manifest before the
    // engine started. Resume those saves without fetching and verifying again.
    private var sendingVerifiedInbox = false
    func resumeVerifiedInboxSaves(generation: String) async {
        guard !forgotten, !sendingVerifiedInbox, let slot = sharedSlot,
              slot.inboxGate?.generation == generation, slot.formats?.needsUpdate != true,
              !storageHold.holds(now: .now),
              slot.coordinator.pending.keys(for: .save).contains(where: {
                  $0.type == .dailyMoment && $0.id.hasPrefix("share-") && slot.coordinator.holdLocalSave?($0) == false
              }) else { return }
        sendingVerifiedInbox = true
        defer { sendingVerifiedInbox = false }
        mirrorPendingIntoEngine(for: slot)
        #if DEBUG
        if testFakeEngineActive, let backend = testFakeSyncBackend {
            await runFakeSendPass(on: backend, generationAtStart: engineGeneration)
            return
        }
        #endif
        guard let engine else { return }
        do {
            try await Self.outsideDelegateCallbacks { try await engine.sendChanges() }
        } catch {
            guard self.engine === engine else { return }
            noteFailure(error, during: .send)
            if (error as? CKError)?.code == .quotaExceeded { storageIsFull() }
        }
    }
    #endif

    private func mirrorPendingIntoEngine() {
        if slots.allSatisfy({ $0.coordinator.pending.isEmpty }) {
            clearStorageHold()
        }
        publishAll()
        if let engine {
            mirrorPendingIntoEngine(slots: slots, on: engine)
            return
        }
        #if DEBUG
        if testFakeEngineActive, let fakeBackend = testFakeSyncBackend {
            mirrorPendingIntoFakeBackend(slots: slots, on: fakeBackend)
        }
        #endif
    }

    private func mirrorPendingIntoEngine(for slot: ZoneSlot) {
        if let engine {
            mirrorPendingIntoEngine(slots: [slot], on: engine)
            return
        }
        #if DEBUG
        if testFakeEngineActive, let fakeBackend = testFakeSyncBackend {
            mirrorPendingIntoFakeBackend(slots: [slot], on: fakeBackend)
        }
        #endif
    }

    #if DEBUG
    private func mirrorPendingIntoFakeBackend(slots targetSlots: [ZoneSlot], on fakeBackend: any TestFakeCloudSyncBackend) {
        let deletesOnly = storageHold.holds(now: .now)
        let known = Set(fakeBackend.pendingRecordSaves + fakeBackend.pendingRecordDeletes)
        var saves: [CKRecord.ID] = []
        var deletes: [CKRecord.ID] = []
        for slot in targetSlots {
            guard slot.formats?.needsUpdate != true else { continue }
            if !deletesOnly, registrationMayGo(for: slot, now: .now), let due = slot.formats?.registrationToSend(now: .now) {
                let id = CKRecord.ID(recordName: due.entry.recordName, zoneID: slot.zoneID)
                if !known.contains(id) { saves.append(id) }
            }
            guard !slot.coordinator.pending.isEmpty else { continue }
            for item in pendingRecordRegistrations(for: slot, deletesOnly: deletesOnly) {
                switch item {
                case .save(let name):
                    let id = CKRecord.ID(recordName: name, zoneID: slot.zoneID)
                    if !known.contains(id) { saves.append(id) }
                case .delete(let name):
                    let id = CKRecord.ID(recordName: name, zoneID: slot.zoneID)
                    if !known.contains(id) { deletes.append(id) }
                }
            }
        }
        if !saves.isEmpty || !deletes.isEmpty {
            fakeBackend.addPendingRecordChanges(saves: saves, deletes: deletes)
        }
    }
    #endif

    private func mirrorPendingIntoEngine(slots targetSlots: [ZoneSlot], on engine: CKSyncEngine) {
        let deletesOnly = storageHold.holds(now: .now)
        let known = Set(engine.state.pendingRecordZoneChanges.compactMap { change -> CKRecord.ID? in
            switch change {
            case .saveRecord(let id), .deleteRecord(let id): return id
            @unknown default: return nil
            }
        })
        var additions: [CKSyncEngine.PendingRecordZoneChange] = []
        for slot in targetSlots {
            guard slot.formats?.needsUpdate != true else { continue }
            if !deletesOnly, registrationMayGo(for: slot, now: .now), let due = slot.formats?.registrationToSend(now: .now) {
                let id = CKRecord.ID(recordName: due.entry.recordName, zoneID: slot.zoneID)
                if !known.contains(id) {
                    additions.append(.saveRecord(id))
                }
            }
            guard !slot.coordinator.pending.isEmpty else { continue }
            for item in pendingRecordRegistrations(for: slot, deletesOnly: deletesOnly) {
                switch item {
                case .save(let name):
                    let id = CKRecord.ID(recordName: name, zoneID: slot.zoneID)
                    if !known.contains(id) { additions.append(.saveRecord(id)) }
                case .delete(let name):
                    let id = CKRecord.ID(recordName: name, zoneID: slot.zoneID)
                    if !known.contains(id) { additions.append(.deleteRecord(id)) }
                }
            }
        }
        if let sharedSlot, sharedSlot.coordinator.ownerScopeIsCurrent?() == false {
            additions.removeAll { if case .saveRecord(let id) = $0 { return id.zoneID == sharedSlot.zoneID }; return false }
        }
        if !additions.isEmpty { engine.state.add(pendingRecordZoneChanges: additions) }
    }

    private func pendingRecordRegistrations(for slot: ZoneSlot, deletesOnly: Bool) -> [PendingRecordRegistration] {
        if isScaleEnabled {
            return slot.coordinator.pendingRecordNames(limit: 500, deletesOnly: deletesOnly)
        }
        let outgoing = slot.coordinator.outgoingBatch(limit: 500, markInFlight: false, deletesOnly: deletesOnly)
        if context.hasChanges { saveLocal() }
        return outgoing.map { item in
            switch item {
            case .save(_, let name, _, _): return .save(recordName: name)
            case .delete(_, let name, _): return .delete(recordName: name)
            }
        }
    }

    private func handleFailure(
        _ error: CKError,
        change: SyncPendingChange,
        in slot: ZoneSlot,
        halvedZones: inout Set<CKRecordZone.ID>
    ) {
        switch Self.sendFailureDisposition(for: error.code) {
        case .retry:
            break
        case .halveBatchAndRetry:
            if halvedZones.insert(slot.zoneID).inserted {
                slot.sendBatchLimit = max(Self.minSendBatchLimit, slot.sendBatchLimit / 2)
            }
        case .quotaExceeded:
            noteFailure(error, during: .send, slot: slot)
            storageIsFull()
            return
        case .refuse:
            slot.coordinator.sendRefused(change)
        }
        noteFailure(error, during: .send, slot: slot)
    }

    private func storageIsFull() {
        let due = storageHold.retryAt
        storageHold.refused(now: .now)
        for slot in slots {
            slot.status.storageFull = true
        }
        publishAll()
        guard let next = storageHold.retryAt, next != due else { return }
        storageRetry?.cancel()
        storageRetry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, next.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            await self?.retryAfterStorageHold(due: next)
        }
    }

    private func retryAfterStorageHold(due: Date) {
        guard storageHold.isFull, storageHold.retryAt == due, engine != nil else { return }
        storageHold.tryNow()
        mirrorPendingIntoEngine()
        onStorageRetry?()
    }

    private func clearStorageHold() {
        guard storageHold.isFull else { return }
        storageHold.saved()
        storageRetry?.cancel()
        storageRetry = nil
        for slot in slots {
            slot.status.storageFull = false
        }
        storageCode = nil
        storageMessage = nil
        publishAll()
    }

    private func stopIfUpdateNeeded() {
        guard allSlotsNeedUpdate else { return }
        if engine != nil { stop() }
    }

    #if DEBUG
    private var labStorageFull = false

    func labPretendStorageFull(_ full: Bool) {
        labStorageFull = full
    }

    private var labBusy = false

    func labPretendBusy(_ busy: Bool) {
        labBusy = busy
    }

    func labPretendAccountSignedOut() {
        guard !forgotten else { return }
        try? stopForAccountChange()
        onAccountChange?(true)
    }

    func labRetryStorageNow() -> Bool {
        guard let due = storageHold.retryAt else { return false }
        retryAfterStorageHold(due: due)
        return true
    }

    func labPretendNewerFormat(format: Int = 2) -> Bool {
        guard let slot = primarySlot, let current = slot.formats else { return false }
        try? current.flush()
        let replacement = SyncDeviceRegistry(
            file: slot.state.deviceListFile,
            deviceID: current.deviceID,
            platform: current.platform,
            appVersion: current.appVersion,
            reads: format,
            oldestWritable: format
        )
        if current.hasFetchedSinceLaunch { replacement.fetchCompleted() }
        slot.formats = replacement
        slot.coordinator.formats = replacement
        MomentsLog.notice(.sharing, "lab-pretends-newer-format", count: format)
        if replacement.needsUpdate {
            stopIfUpdateNeeded()
            publish(slot: slot)
        } else if slot.status.needsUpdate, engine == nil, !forgotten {
            start()
        } else {
            mirrorPendingIntoEngine()
        }
        return true
    }

    func labStampUnknownField(tripID: String, field: String, value: String) async throws -> String? {
        guard let database, let slot = primarySlot else { throw SharingError.notReady }
        let key = SyncRecordKey(.trip, tripID)
        guard let recordName = slot.state.baseEntry(for: key)?.recordName else {
            throw SharingLabError.notFound("synced trip \(tripID)")
        }
        let recordID = CKRecord.ID(recordName: recordName, zoneID: slot.zoneID)
        let record = try await database.record(for: recordID)
        record[field] = value as NSString
        let saved = try await database.save(record)
        return saved.recordChangeTag
    }

    func labReadUnknownField(tripID: String, field: String) async throws -> (value: String?, overrideName: String?, changeTag: String?) {
        guard let database, let slot = primarySlot else { throw SharingError.notReady }
        let key = SyncRecordKey(.trip, tripID)
        guard let recordName = slot.state.baseEntry(for: key)?.recordName else {
            throw SharingLabError.notFound("synced trip \(tripID)")
        }
        let recordID = CKRecord.ID(recordName: recordName, zoneID: slot.zoneID)
        let record = try await database.record(for: recordID)
        return (record[field] as? String, record["overrideName"] as? String, record.recordChangeTag)
    }

    /// Test-only helper: encodes the next outgoing batch for `zoneID` into
    /// `CKRecord`s without needing a live `CKSyncEngine`.
    func testBuildOutgoingRecords(forZoneID zoneID: CKRecordZone.ID, now: Date = .now) -> (saves: [CKRecord], deletes: [CKRecord.ID]) {
        guard let slot = slotsByZoneID[zoneID] else { return ([], []) }
        return testBuildOutgoingRecords(for: slot, now: now)
    }

    /// Test-only helper: encodes the next outgoing batch for `kind` into
    /// `CKRecord`s without needing a live `CKSyncEngine`.
    func testBuildOutgoingRecords(forKind kind: ZoneSlotKind, now: Date = .now) -> (saves: [CKRecord], deletes: [CKRecord.ID]) {
        guard let slot = slot(kind: kind) else { return ([], []) }
        return testBuildOutgoingRecords(for: slot, now: now)
    }

    /// Test-only helper: runs the production `encodeNextBatch` refused-slice drain
    /// loop with an optional `batchLimit` override so tests can verify that a
    /// fully-refused slice drains into subsequent valid records and returns the
    /// refused `PendingRecordZoneChange` entries to clear from `CKSyncEngine.state`.
    func testEncodeNextBatch(
        for space: SyncSpace,
        batchLimit: Int? = nil,
        now: Date = .now
    ) -> (saves: [CKRecord], deletes: [CKRecord.ID], refusedRecordNames: [String]) {
        guard let slot = slot(space: space) else { return ([], [], []) }
        let savedLimit = slot.sendBatchLimit
        if let batchLimit { slot.sendBatchLimit = batchLimit }
        defer { slot.sendBatchLimit = savedLimit }
        let built = encodeNextBatch(for: slot, now: now, syncEngine: nil)
        let refusedNames = built.refusedPending.compactMap { change -> String? in
            switch change {
            case .saveRecord(let id), .deleteRecord(let id): return id.recordName
            @unknown default: return nil
            }
        }
        return (built.toSave, built.toDelete, refusedNames)
    }

    func testFinishEmptyIncrementalRead() {
        if let sharedSlot { finishIncrementalRead(for: sharedSlot, applied: false, pages: 0) }
    }

    func testAcknowledgePhoneSaves(_ records: [CKRecord]) async {
        await applySentRecordZoneChanges(savedRecords: records, failedRecordSaves: [],
                                         deletedRecordIDs: [], failedRecordDeletes: [], syncEngine: nil)
    }

    /// Test-only helper: encodes the next outgoing batch for `space` into
    /// `CKRecord`s without needing a live `CKSyncEngine`.
    func testBuildOutgoingRecords(for space: SyncSpace, now: Date = .now) -> (saves: [CKRecord], deletes: [CKRecord.ID]) {
        guard let slot = slot(space: space) else { return ([], []) }
        return testBuildOutgoingRecords(for: slot, now: now)
    }

    private func testBuildOutgoingRecords(for slot: ZoneSlot, now: Date) -> (saves: [CKRecord], deletes: [CKRecord.ID]) {
        let outgoing = slot.coordinator.outgoingBatch(limit: 300, now: now, markInFlight: false)
        var saves: [CKRecord] = []
        var deletes: [CKRecord.ID] = []
        for item in outgoing {
            switch item {
            case .save(let record, let name, let systemFields, _):
                if let ckRecord = CloudKitRecordCoding.ckRecord(
                    from: record,
                    space: slot.space,
                    recordName: name,
                    zoneID: slot.zoneID,
                    systemFields: systemFields,
                    currentAccountID: accounts.currentAccountID,
                    assetFileByField: { fieldName, asset in
                        self.resolveAssetFileURL(for: record, fieldName: fieldName, asset: asset)
                    }
                ) {
                    saves.append(ckRecord)
                }
            case .delete(_, let name, _):
                deletes.append(CKRecord.ID(recordName: name, zoneID: slot.zoneID))
            }
        }
        return (saves, deletes)
    }

    /// Test-only helper: runs the engine's real fetched-record pipeline without
    /// a live `CKSyncEngine`.
    @discardableResult
    func testApplyFetched(
        modifications: [CKRecord],
        deletions: [(id: CKRecord.ID, type: CKRecord.RecordType)] = [],
        explicitDeletions: Bool = true,
        finishFetch: Bool = true
    ) -> Bool {
        let durable = applyFetched(modifications: modifications, deletions: deletions, explicitDeletions: explicitDeletions)
        guard finishFetch else { return durable }
        for slot in slots {
            fetchFinished(for: slot)
        }
        return durable
    }

    /// Test-only seam for the production incremental page unit. It uses the
    /// same apply and token gate as `readSlotPagesCore`, with a raw synthetic
    /// token file replacing CloudKit's opaque token.
    func testApplyDirectReadPage(
        zoneID: CKRecordZone.ID,
        modifications: [CKRecord],
        tokenData: Data
    ) -> Bool {
        guard let slot = slotsByZoneID[zoneID] else { return false }
        let tokenFile = slot.directReadToken.url
        do {
            return try applyDirectReadPage(
                modifications: modifications,
                deletions: [],
                saveToken: {
                    try FileManager.default.createDirectory(
                        at: tokenFile.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    try tokenData.write(to: tokenFile, options: .atomic)
                }
            )
        } catch {
            return false
        }
    }

    func testDirectReadTokenData(forZoneID zoneID: CKRecordZone.ID) -> Data? {
        guard let slot = slotsByZoneID[zoneID] else { return nil }
        return try? Data(contentsOf: slot.directReadToken.url)
    }

    /// Test-only helper: marks `zoneID` as having completed a full initial fetch
    /// (enabling partner deletion checks and `SyncDeviceRegistry.maySend`).
    func testMarkZoneComplete(forZoneID zoneID: CKRecordZone.ID) {
        guard let slot = slotsByZoneID[zoneID] else { return }
        slot.coordinator.zoneIsComplete = true
        slot.formats?.fetchFromStartCompleted()
    }

    /// Test-only helper: simulates `.didFetchChanges` completing for `zoneID`,
    /// flipping `isInitialFetch` off, flushing cached engine state to circle slots,
    /// and enabling `announcesArrivals` for eligible slots.
    func testCompleteFetchPass(forZoneID zoneID: CKRecordZone.ID) {
        guard let slot = slotsByZoneID[zoneID] else { return }
        finishInitialFetchIfNeeded(for: slot)
        slot.coordinator.zoneIsComplete = true
        slot.formats?.fetchFromStartCompleted()
        if canAnnounceSlot(slot) {
            slot.announcesArrivals = true
        }
    }

    /// Test-only helper: simulates `.stateUpdate` persistence across slots.
    func testPersistEngineState(_ data: Data) throws {
        try persistEngineState(data)
    }

    /// Test-only helper: runs the exact slot-initialization pass from `start()`
    /// so tests can verify restart state without a live `CKDatabase`.
    func testInitializeSlotsForStart() {
        initializeSlotsForStart()
    }

    /// Test-only helper: triggers `circleZoneEnded(slot:)` without awaiting async unregistration.
    func testSimulateCircleZoneEnded(forZoneID zoneID: CKRecordZone.ID) {
        guard let slot = slotsByZoneID[zoneID] else { return }
        circleZoneEnded(slot: slot)
    }

    /// Test-only helper: reports whether `zoneID` is currently allowed to announce arrivals.
    func testIsAnnouncingArrivals(forZoneID zoneID: CKRecordZone.ID) -> Bool {
        guard let slot = slotsByZoneID[zoneID] else { return false }
        return slot.announcesArrivals && !slot.arrivalsSuppressed
    }

    /// Test-only helper: exercises fetch-pass arrival coalescing across multiple
    /// `testApplyFetched` calls (simulating `.willFetchChanges` .. `.didFetchChanges`).
    func testBeginFetchArrivalBatch() { engineFetchBatchOpen = true }
    func testEndFetchArrivalBatch() {
        engineFetchBatchOpen = false
        flushQueuedArrivalsIfReady()
    }

    /// Test-only helper: marks `space` as having completed a full initial fetch
    /// (enabling partner deletion checks and `SyncDeviceRegistry.maySend`).
    func testMarkZoneComplete(for space: SyncSpace) {
        guard let slot = slot(space: space) else { return }
        testMarkZoneComplete(forZoneID: slot.zoneID)
    }

    /// Test-only helper: reports whether `space` currently has `zoneIsComplete`.
    func testIsZoneComplete(for space: SyncSpace) -> Bool {
        slot(space: space)?.coordinator.zoneIsComplete ?? false
    }

    /// Test-only helper: returns the current adaptive batch limit for `space`.
    func testSendBatchLimit(for space: SyncSpace) -> Int {
        slot(space: space)?.sendBatchLimit ?? Self.defaultSendBatchLimit
    }

    /// Test-only helper: simulates building an outgoing save batch (populating
    /// `slot.inFlight` with `ckRecord.recordID.recordName`) and confirming
    /// CloudKit saved those records, returning the in-flight record names used.
    func testSendAndConfirmNextBatch(forZoneID zoneID: CKRecordZone.ID, now: Date = .now) -> [String] {
        guard let slot = slotsByZoneID[zoneID] else { return [] }
        return testSendAndConfirmNextBatch(for: slot, now: now)
    }

    func testSendAndConfirmNextBatch(for space: SyncSpace, now: Date = .now) -> [String] {
        guard let slot = slot(space: space) else { return [] }
        return testSendAndConfirmNextBatch(for: slot, now: now)
    }

    private func testSendAndConfirmNextBatch(for slot: ZoneSlot, now: Date) -> [String] {
        let outgoing = slot.coordinator.outgoingBatch(limit: slot.sendBatchLimit, now: now)
        var built: [CKRecord] = []
        var registeredNames: [String] = []
        for item in outgoing {
            if case .save(let record, let name, let systemFields, let change) = item,
               let ckRecord = CloudKitRecordCoding.ckRecord(
                   from: record,
                   space: slot.space,
                   recordName: name,
                   zoneID: slot.zoneID,
                   systemFields: systemFields,
                   currentAccountID: accounts.currentAccountID,
                   assetFileByField: { fieldName, asset in
                       self.resolveAssetFileURL(for: record, fieldName: fieldName, asset: asset)
                   }
               ) {
                let actualName = ckRecord.recordID.recordName
                slot.inFlight[actualName] = change
                registeredNames.append(actualName)
                built.append(ckRecord)
            }
        }
        for ckRecord in built {
            let name = ckRecord.recordID.recordName
            guard let change = slot.inFlight.removeValue(forKey: name),
                  var record = CloudKitRecordCoding.syncRecord(
                      from: ckRecord,
                      expectedSpace: slot.space,
                      storeAsset: { _, _, _ in nil }
                  ) else { continue }
            if let local = store.record(for: change.key) {
                for field in record.type.spec.fields where field.kind == .asset {
                    if let localAsset = local.fields[field.name] {
                        record.fields[field.name] = localAsset
                    }
                }
            }
            slot.coordinator.didSave(
                change,
                serverRecord: record,
                recordName: name,
                systemFields: CloudKitRecordCoding.encodeSystemFields(ckRecord),
                recordChangeTag: isScaleEnabled ? ckRecord.recordChangeTag : nil
            )
        }
        saveLocal()
        publish(slot: slot)
        return registeredNames
    }

    /// Test-only helper: exercises the production `.serverRecordChanged` conflict
    /// handler against the next pending save in `space` and returns its merge result
    /// plus whether `base["audio"]` was preserved.
    func testSimulateServerRecordConflict(
        serverRecord: CKRecord,
        for space: SyncSpace,
        now: Date = .now
    ) -> (needsUpload: Bool, baseHasAudio: Bool)? {
        guard let slot = slot(space: space) else { return nil }
        let outgoing = slot.coordinator.outgoingBatch(limit: 1, now: now)
        guard case .save(_, let name, _, let change)? = outgoing.first else { return nil }
        let merged = reconcileServerRecordConflict(serverRecord: serverRecord, change: change, recordName: name, in: slot)
        let saved = saveLocal()
        if saved, merged != nil, slot.kind == .own {
            if change.key == SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.ownerSharingScopeRecordID) {
                onOwnerSharingScopeChanged?()
            } else if change.key == SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.privateChapterNamesRecordID) {
                Task { @MainActor in LibraryDecisions.shared.reloadKeyFromStore(CrossDeviceSyncKeys.privateChapterNamesKey) }
            }
        }
        let baseHasAudio = slot.state.base(for: change.key)?["audio"] != nil
        return merged.map { ($0.needsUpload, baseHasAudio) }
    }

    /// Test-only helper: routes a simulated `CKError` through `handleFailure`
    /// for all currently pending outgoing changes in `space`.
    func testSimulateSendFailure(_ error: CKError, for space: SyncSpace, now: Date = .now) {
        guard let slot = slot(space: space) else { return }
        let outgoing = slot.coordinator.outgoingBatch(limit: slot.sendBatchLimit, now: now, markInFlight: false)
        var halvedZones = Set<CKRecordZone.ID>()
        for item in outgoing {
            switch item {
            case .save(_, _, _, let change), .delete(_, _, let change):
                handleFailure(error, change: change, in: slot, halvedZones: &halvedZones)
            }
        }
        publish(slot: slot)
    }

    /// Test-only helper: triggers remote deletion recovery for `.own`.
    @discardableResult
    func testHandleOwnZoneRemotelyDeleted(
        reason: OwnZoneRemoteDeletionReason = .zoneDeleted
    ) async -> OwnZoneGhostEviction.Result {
        guard let ownSlot else { return OwnZoneGhostEviction.Result() }
        return await handleOwnZoneRemotelyDeleted(slot: ownSlot, engine: engine, reason: reason)
    }

    /// Test-only helper: exercises `directReadFailed` with a simulated zone-gone
    /// error (`zoneNotFound` or `userDeletedZone`).
    func testSimulateDirectReadZoneGone(_ error: CKError, in space: SyncSpace) async {
        guard let slot = slot(space: space) else { return }
        await directReadFailed(error, in: slot)
    }

    /// Test-only helper: exercises `handleZoneNotFound` with a simulated
    /// `.zoneNotFound` or `.userDeletedZone` send failure for `zoneID`.
    func testSimulateZoneNotFound(_ code: CKError.Code, forZoneID zoneID: CKRecordZone.ID) async {
        guard let slot = slotsByZoneID[zoneID] else { return }
        var handledOwnZoneDeletion = false
        await handleZoneNotFound(
            in: slot,
            engine: engine,
            code: code,
            handledOwnZoneDeletion: &handledOwnZoneDeletion
        )
    }

    /// Test-only helper: returns whether any own-zone records remain locally.
    func testHasRemainingOwnZoneRecords() -> Bool {
        guard let ownSlot else { return false }
        return hasRemainingOwnZoneRecords(for: ownSlot)
    }

    /// Test-only helper: exercises `directReadFailed(.tokenExpired)` and
    /// verifies `began(.fetch)` is balanced without falsely clearing troubles.
    func testSimulateDirectReadTokenExpired(in space: SyncSpace, answeredFirstPage: Bool = false) async -> (expired: Bool, trouble: SyncTrouble?) {
        guard let slot = slot(space: space) else { return (false, nil) }
        slot.troubles.began(.fetch)
        if answeredFirstPage { slot.troubles.iCloudAnswered(.fetch) }
        await directReadFailed(CKError(.changeTokenExpired), in: slot)
        slot.troubles.began(.fetch)
        slot.troubles.ended(.fetch)
        publishIfTroubleChanged()
        return (slot.directReadToken.expired, slot.troubles.shown)
    }

    /// Test-only helper: records a fetch trouble to test balance across direct
    /// read failures.
    func testSeedFetchTrouble(_ trouble: SyncTrouble, in space: SyncSpace) {
        guard let slot = slot(space: space) else { return }
        slot.troubles.began(.fetch)
        slot.troubles.failed(trouble, during: .fetch, code: "CKErrorDomain/6")
        slot.troubles.ended(.fetch)
        publish(slot: slot)
    }

    /// Test-only helper: returns the stored archived `systemFields` bytes for
    /// `key` in `zoneID`, so tests can prove circle registration/unregistration
    /// leaves fixed slots' systemFields byte-for-byte untouched.
    func testBaseSystemFields(for key: SyncRecordKey, in zoneID: CKRecordZone.ID) -> Data? {
        slotsByZoneID[zoneID]?.state.baseEntry(for: key)?.systemFields
    }

    /// Test-only helper: returns pending save/delete keys for `zoneID`.
    func testPendingKeys(for zoneID: CKRecordZone.ID) -> (saves: Set<SyncRecordKey>, deletes: Set<SyncRecordKey>) {
        guard let slot = slotsByZoneID[zoneID] else { return ([], []) }
        return (
            Set(slot.coordinator.pending.keys(for: .save)),
            Set(slot.coordinator.pending.keys(for: .delete))
        )
    }

    /// Test-only helper: configures headless direct-read hooks and batch policy
    /// so `readZoneDirectly()` can be verified without live CloudKit.
    func testConfigureDirectRead(
        policy: ZoneDirectRead.BatchThrottlePolicy? = nil,
        now: (() -> Date)? = nil,
        sleep: ((TimeInterval) async -> Void)? = nil,
        handler: ((CKRecordZone.ID, Int) async -> Error?)?
    ) {
        if let policy { directReadBatchPolicy = policy }
        testDirectReadNow = now
        testDirectReadSleep = sleep
        testDirectReadHandler = handler
    }

    func testScheduleOwnerExitRetry() -> Bool {
        guard let sharedSlot else { return false }
        scheduleOwnerExitRetry(for: sharedSlot)
        return ownerExitRetry != nil
    }

    func testRunOwnerExitRetryNow() async {
        ownerExitRetry?.cancel()
        await ownerExitRetryFired(generation: ownerExitRetryGeneration)
    }

    func testOwnerExitRetryState() -> (scheduled: Bool, failures: Int, delay: TimeInterval) {
        let now = directReadNow()
        let gate = max(sharedSlot?.directReadGate.notBefore ?? .distantPast, directReadSharedGate.notBefore)
        let retry = ownerExitRetryAfter ?? .distantPast
        let backoff = min(900, 15 * pow(2, Double(min(ownerExitRetryFailures, 6))))
        return (ownerExitRetry != nil, ownerExitRetryFailures, max(backoff, max(gate, retry).timeIntervalSince(now)))
    }

    /// Test-only helper: sets `engineFetching` to simulate an overlapping
    /// `CKSyncEngine` `.willFetchChanges` / `.didFetchChanges` cycle.
    func testSetEngineFetching(_ fetching: Bool) {
        engineFetching = fetching
    }

    /// Test-only helper: bumps `engineGeneration` to simulate `stop()` + `start()`
    /// while a direct-read pass is suspended.
    func testSimulateEngineRestart() {
        engineGeneration &+= 1
    }

    /// Test-only helper: reads whether `zoneID`'s direct-read token is marked
    /// expired, to prove stale slot failures never contaminate a re-registered slot.
    func testIsDirectReadTokenExpired(forZoneID zoneID: CKRecordZone.ID) -> Bool {
        slotsByZoneID[zoneID]?.directReadToken.expired ?? false
    }

    /// Test-only helper: reads whether `zoneID`'s direct-read gate is ready at `now`.
    func testIsDirectReadGateReady(forZoneID zoneID: CKRecordZone.ID, now: Date) -> Bool {
        slotsByZoneID[zoneID]?.directReadGate.isReady(now: now) ?? false
    }

    /// Test-only helper: runs `pendingRecordRegistrations` (the mirror hotpath)
    /// without a live `CKSyncEngine`.
    func testMirrorPendingRegistrations(for space: SyncSpace, deletesOnly: Bool = false) -> [PendingRecordRegistration] {
        guard let slot = slot(space: space) else { return [] }
        return pendingRecordRegistrations(for: slot, deletesOnly: deletesOnly)
    }

    /// Test-only helper: runs `isKnownAsIs` against `slot` for `space`.
    func testIsKnownAsIs(_ record: CKRecord, in space: SyncSpace) -> Bool {
        guard let slot = slot(space: space) else { return false }
        return isKnownAsIs(record, in: slot)
    }

    /// Test-only helper: counts `isKnownAsIs` hits inside the actor for a batch.
    func testCountKnownAsIs(_ records: [CKRecord], in space: SyncSpace) -> Int {
        guard let slot = slot(space: space) else { return 0 }
        var matched = 0
        for record in records where isKnownAsIs(record, in: slot) { matched += 1 }
        return matched
    }

    /// Test-only helper: exposes `store.recordLookupCount` for zero-fetch assertions.
    func testStoreRecordLookupCount() -> Int {
        store.recordLookupCount
    }

    /// Test-only helper: exposes `partnerOthersTripsFetchCount` for cache assertions.
    func testPartnerOthersTripsFetchCount() -> Int {
        partnerOthersTripsFetchCount
    }

    /// Test-only helper: exposes the current partner others-trips set for `space`.
    func testPartnerOthersTrips(for space: SyncSpace) -> Set<String> {
        slot(space: space)?.partnerTripsBox.othersTrips ?? []
    }

    /// Test-only helper: exposes the underlying `SyncStateStore` for `space`.
    func testStateStore(for space: SyncSpace) -> SyncStateStore? {
        slot(space: space)?.state
    }

    /// Test-only helper: exposes the underlying `SyncCoordinator` for `space`.
    func testCoordinator(for space: SyncSpace) -> SyncCoordinator? {
        slot(space: space)?.coordinator
    }

    /// Test-only helper: simulates the `buildBatch` `drainOutgoingBatch` path
    /// without a live `CKSyncEngine`.
    func testBuildBatchOutgoing(for space: SyncSpace, now: Date = .now, deletesOnly: Bool = false) -> [SyncOutgoing] {
        guard let slot = slot(space: space) else { return [] }
        return drainOutgoingBatch(for: slot, now: now, deletesOnly: deletesOnly, syncEngine: engine, hasRegistration: false)
    }

    /// Test-only helper: injects a SwiftData save error into the engine's store.
    func testSetInjectSaveError(_ handler: (@Sendable () -> Error?)?) {
        store.injectSaveError = handler
    }

    func testSetInjectApplyError(_ handler: (@Sendable () -> Error?)?) {
        store.injectApplyError = handler
    }

    func testSeedFailedArrival(_ key: SyncRecordKey, zoneID: CKRecordZone.ID) {
        slotsByZoneID[zoneID]?.pendingArrivalNames[key] = SyncRecordName.make(type: key.type, id: key.id)
    }

    func testHasFailedArrival(_ key: SyncRecordKey, zoneID: CKRecordZone.ID) -> Bool {
        slotsByZoneID[zoneID]?.pendingArrivalNames[key] != nil
    }

    func testSetInjectApplyErrorAfterWork(_ handler: (@Sendable () -> Error?)?) {
        store.injectApplyErrorAfterWork = handler
    }

    /// Test-only helper: exposes current published `Status` for `space`.
    func testStatus(for space: SyncSpace) -> Status? {
        slot(space: space)?.status
    }

    /// Test-only helper: runs `phoneCatchUp(for:)` for `space`.
    func testPhoneCatchUp(for space: SyncSpace) {
        guard let slot = slot(space: space) else { return }
        phoneCatchUp(for: slot)
    }

    func testHasActiveSharedPreviewStream() -> Bool { sharedPreviewStreamTask != nil }
    func testSharedPreviewStreamGeneration() -> UInt64 { sharedPreviewStreamGeneration }
    func testSetSharedPreviewBatchObserver(_ observer: (@Sendable ([String]) async -> Void)?) {
        testSharedPreviewBatchObserver = observer
    }
    func testMarkSharedPreviewSendPassCompleted(upToSequence seq: UInt64? = nil) {
        lastSentSharedPreviewSequence = seq ?? sharedPreviewEnqueueSequence
    }

    func testNoteSavedZones(_ zoneIDs: [CKRecordZone.ID]) { noteSavedZones(zoneIDs) }
    func testNoteDeletedZones(_ zoneIDs: [CKRecordZone.ID]) { noteDeletedZones(zoneIDs) }
    func testCanTakeDirectReadToken(for space: SyncSpace) -> Bool { slot(space: space).map(canTakeDirectReadToken(for:)) ?? false }
    func testCanTakeDirectReadToken(forZoneID zoneID: CKRecordZone.ID) -> Bool { slotsByZoneID[zoneID].map(canTakeDirectReadToken(for:)) ?? false }
    @discardableResult
    func testCompleteDirectReadTokenListing(
        for space: SyncSpace,
        missing: Int = 0,
        libraryMissing: Int = 0,
        drainedAllPages: Bool = true,
        didApplyChanges: Bool = false
    ) -> Bool {
        guard let s = slot(space: space) else { return false }
        return completeDirectReadTokenListing(
            for: s,
            missing: missing,
            libraryMissing: libraryMissing,
            drainedAllPages: drainedAllPages,
            didApplyChanges: didApplyChanges
        )
    }
    @discardableResult
    func testCompleteDirectReadTokenListing(
        forZoneID zoneID: CKRecordZone.ID,
        missing: Int = 0,
        libraryMissing: Int = 0,
        drainedAllPages: Bool = true,
        didApplyChanges: Bool = false
    ) -> Bool {
        guard let s = slotsByZoneID[zoneID] else { return false }
        return completeDirectReadTokenListing(
            for: s,
            missing: missing,
            libraryMissing: libraryMissing,
            drainedAllPages: drainedAllPages,
            didApplyChanges: didApplyChanges
        )
    }
    @discardableResult
    func testHandleDirectReadTokenFailure(_ error: Error, in space: SyncSpace) async -> Bool { guard let s = slot(space: space) else { return false }; return await handleDirectReadTokenFailure(error, in: s) }
    func testStartTakingDirectReadToken(for space: SyncSpace) -> Bool { guard let s = slot(space: space) else { return false }; return startTakingDirectReadToken(for: s) }
    func testIsDirectReading() -> Bool { directReading }
    func testConfigureTokenTake(active: Bool, handler: ((CKRecordZone.ID) async -> Error?)?) { testSimulatedTokenTakeEngineActive = active; testTokenTakeHandler = handler }
    func testTokenTakeContext(forZoneID zoneID: CKRecordZone.ID) -> (generation: UInt64, slotID: UUID)? { guard let s = slotsByZoneID[zoneID] else { return nil }; return (engineGeneration, s.instanceID) }
    func testRunDetachedTokenTakeEntry(forZoneID zoneID: CKRecordZone.ID, expectedGeneration: UInt64, expectedSlotID: UUID) async { directReading = true; await takeDirectReadToken(forZoneID: zoneID, expectedEngine: engine, expectedGeneration: expectedGeneration, expectedSlotID: expectedSlotID) }
    func testSimulateZoneFetchError(_ error: CKError, forZoneID zoneID: CKRecordZone.ID) async { if let s = slotsByZoneID[zoneID] { await handleZoneFetchError(error, in: s, engine: engine) } }

    func testAttachFakeSyncBackend(_ backend: (any TestFakeCloudSyncBackend)?) {
        testFakeSyncBackend = backend
        if backend == nil { testFakeEngineActive = false }
    }

    func testFormatsMaySend(for space: SyncSpace) -> Bool {
        slot(space: space)?.formats?.maySend ?? true
    }

    func testConfigureFormatCapabilities(for space: SyncSpace, reads: Int, oldestWritable: Int) {
        guard let slot = slot(space: space), let current = slot.formats else { return }
        let replacement = SyncDeviceRegistry(
            file: slot.state.deviceListFile,
            deviceID: current.deviceID,
            platform: current.platform,
            appVersion: current.appVersion,
            reads: reads,
            oldestWritable: oldestWritable
        )
        slot.formats = replacement
        slot.coordinator.formats = replacement
    }

    /// Test-only helper: simulates `.willFetchChanges` -> `.didFetchChanges` with
    /// no `.didFetchRecordZoneChanges` in between, as when `CKSyncEngine` finds
    /// "no zone IDs needing to be fetched" (a zone deleted remotely is never listed).
    func testSimulateEngineFetchReadingNoZone() {
        engineFetching = true
        engineFetchBatchOpen = true
        ownZoneDeletedInCurrentFetch = false
        for s in slots {
            s.coordinator.zoneIsComplete = false
            s.zoneFetchFailed = false
            s.engineReadTheZone = false
            s.troubles.began(.fetch)
        }
        completeDidFetchChanges()
    }

    /// Test-only helper: simulates `.willFetchChanges` -> `.didFetchRecordZoneChanges`
    /// (success) -> `.didFetchChanges` for `zoneID` (exercising MF-B2 cleanup of stale
    /// `ownZoneMissingRemotely` and queued `.saveZone`).
    func testSimulateEngineFetchedZone(forZoneID zoneID: CKRecordZone.ID) {
        guard let slot = slotsByZoneID[zoneID] else { return }
        engineFetching = true
        engineFetchBatchOpen = true
        ownZoneDeletedInCurrentFetch = false
        for s in slots {
            s.coordinator.zoneIsComplete = false
            s.zoneFetchFailed = false
            s.engineReadTheZone = false
            s.troubles.began(.fetch)
        }
        slot.noteSuccessfulEngineRead()
        completeDidFetchChanges()
    }

    private func syncNowWithFakeBackend(_ fakeBackend: any TestFakeCloudSyncBackend, readZone: Bool) async -> Bool {
        let generationAtStart = engineGeneration
        for slot in slots { slot.status.isSyncing = true }
        publishAll()
        if readZone || anySlotFormatsWaitForARead || anySlotNeedsPhoneOwnZoneProbe || slots.contains(where: \.recoveringCircle) {
            await readZoneDirectly()
            guard testFakeEngineActive, engineGeneration == generationAtStart, !forgotten else {
                for slot in slots { slot.status.isSyncing = false }
                publishAll()
                return false
            }
        }
        inSyncNowPass = true
        onDemandOwnZoneCreatedInPass = false
        defer {
            inSyncNowPass = false
            onDemandOwnZoneCreatedInPass = false
        }
        let previewSeqBeforePass = sharedPreviewEnqueueSequence
        await runFakeSendPass(on: fakeBackend, generationAtStart: generationAtStart)
        if testFakeEngineActive,
           engineGeneration == generationAtStart,
           !forgotten,
           onDemandOwnZoneCreatedInPass {
            onDemandOwnZoneCreatedInPass = false
            await readZoneDirectly()
            if testFakeEngineActive,
               engineGeneration == generationAtStart,
               !forgotten,
               !allSlotsNeedUpdate,
               (!fakeBackend.pendingRecordSaves.isEmpty || !fakeBackend.pendingRecordDeletes.isEmpty) {
                await runFakeSendPass(on: fakeBackend, generationAtStart: generationAtStart)
            }
        }
        if testFakeEngineActive, engineGeneration == generationAtStart, !forgotten {
            lastSentSharedPreviewSequence = previewSeqBeforePass
            let now = Date.now
            for slot in slots where slot.formats?.needsUpdate != true {
                slot.status.lastSync = now
                if !slot.zoneFetchFailed {
                    slot.status.isInitialFetch = false
                }
            }
        }
        for slot in slots { slot.status.isSyncing = false }
        publishAll()
        return testFakeEngineActive && engineGeneration == generationAtStart && !forgotten
    }

    private func runFakeSendPass(on fakeBackend: any TestFakeCloudSyncBackend, generationAtStart: UInt64) async {
        for slot in slots { slot.troubles.began(.send) }
        for _ in 0..<4 {
            guard testFakeEngineActive, engineGeneration == generationAtStart, !forgotten else { break }
            var madeProgress = false
            let pendingZones = fakeBackend.pendingZoneSaves
            if !pendingZones.isEmpty {
                for zoneID in pendingZones { fakeBackend.removePendingZoneSaves(for: zoneID) }
                let outcome = await fakeBackend.saveZones(pendingZones)
                guard testFakeEngineActive, engineGeneration == generationAtStart, !forgotten else { break }
                if !outcome.saved.isEmpty {
                    noteSavedZones(outcome.saved)
                    madeProgress = true
                }
            }
            let pendingRecordIDs = Set(fakeBackend.pendingRecordSaves + fakeBackend.pendingRecordDeletes)
            if !pendingRecordIDs.isEmpty {
                let now = Date.now
                let deletesOnly = storageHold.holds(now: now)
                for slot in slots {
                    guard slot.formats?.needsUpdate != true else { continue }
                    guard pendingRecordIDs.contains(where: { $0.zoneID == slot.zoneID }) else { continue }
                    let built = encodeNextBatch(for: slot, now: now, syncEngine: nil, deletesOnly: deletesOnly)
                    if !built.refusedPending.isEmpty {
                        let refusedIDs = built.refusedPending.compactMap { change -> CKRecord.ID? in
                            switch change {
                            case .saveRecord(let id), .deleteRecord(let id): return id
                            @unknown default: return nil
                            }
                        }
                        fakeBackend.removePendingRecordChanges(refusedIDs)
                    }
                    guard !built.toSave.isEmpty || !built.toDelete.isEmpty else { continue }
                    let sentIDs = built.toSave.map(\.recordID) + built.toDelete
                    fakeBackend.removePendingRecordChanges(sentIDs)
                    let result = await fakeBackend.modifyRecords(saving: built.toSave, deleting: built.toDelete)
                    guard testFakeEngineActive, engineGeneration == generationAtStart, !forgotten else { break }
                    await applySentRecordZoneChanges(
                        savedRecords: result.saved,
                        failedRecordSaves: result.failedSaves,
                        deletedRecordIDs: result.deleted,
                        failedRecordDeletes: result.failedDeletes,
                        syncEngine: nil
                    )
                    madeProgress = true
                }
            }
            if !madeProgress { break }
        }
        let now = Date.now
        for slot in slots {
            slot.registrationInFlight = nil
            slot.troubles.ended(.send)
            slot.status.lastSync = now
            if slot.zoneSavedByEngine,
               !slot.fetchedSinceStart,
               slot.directReadToken.load() == nil,
               !(inSyncNowPass && onDemandOwnZoneCreatedInPass && slot.kind == .own && slot.phonePushOnly) {
                startTakingDirectReadToken(for: slot)
            }
        }
        publishAll()
    }
    #endif

    private func shouldEndOwnerPartnerSharedForDirectReadZoneGone(
        slot: ZoneSlot,
        isUserDeletedZone: Bool
    ) -> Bool {
        guard slot.kind == .partnerShared, scope == .privateDatabase, !slot.phonePushOnly else {
            return false
        }
        return isUserDeletedZone
            || !slot.state.allBaseKeys().isEmpty
            || slot.directReadToken.load() != nil
            || slot.directReadToken.expired
            || slot.fetchedSinceStart
            || slot.state.isZonePendingDeletion
    }

    private func shouldEndCircleForZoneGone(slot: ZoneSlot, isUserDeletedZone: Bool) -> Bool {
        if slot.recoveringCircle { return true }
        if isUserDeletedZone || !slot.state.allBaseKeys().isEmpty { return true }
        switch scope {
        case .privateDatabase:
            return slot.state.isZonePendingDeletion
        case .sharedDatabase:
            return slot.fetchedSinceStart || slot.directReadToken.load() != nil || slot.directReadToken.expired
        }
    }

    private func initializeSlotsForStart() {
        engineFetchBatchOpen = false
        for slot in slots {
            let slotHadState = slot.state.engineState(for: scope) != nil
            slot.status.catchingUp = slot.state.isCatchingUpAfterRestore
            slot.status.isInitialFetch = !slotHadState
            slot.announcesArrivals = canAnnounceSlot(slot) && slotHadState && !slot.status.catchingUp
            slot.coordinator.zoneIsComplete = false
            slot.fetchedSinceStart = false
            slot.zoneSavedByEngine = false
            slot.ownZoneMissingRemotely = false
            slot.didEndShare = false
        }
    }

    private func persistEngineState(_ data: Data) throws {
        lastEngineStateData = data
        for slot in slots {
            if slot.space == .circle, slot.status.isInitialFetch { continue }
            try slot.state.saveEngineState(data, for: scope)
            slot.troubles.savedHere(applied: false)
        }
    }

    private func finishInitialFetchIfNeeded(for slot: ZoneSlot) {
        let wasInitialFetch = slot.status.isInitialFetch
        slot.status.isInitialFetch = false
        if wasInitialFetch, slot.space == .circle, let stateData = lastEngineStateData {
            try? slot.state.saveEngineState(stateData, for: scope)
            slot.troubles.savedHere(applied: false)
        }
    }

    private func canAnnounceSlot(_ slot: ZoneSlot) -> Bool {
        slot.kind == .partnerShared || (isDailyCirclesEnabled && slot.space == .circle)
    }

    private func circleZoneEnded(slot: ZoneSlot) {
        guard case .circle(let circleID) = slot.kind, !forgotten else { return }
        if slot.recoveringCircle {
            // Keep the read-only marker until the controller unregisters
            // this slot. A crash before cleanup must never enable creation.
            removePendingZoneSaves(for: slot.zoneID)
        } else {
            try? forget(slot: slot)
        }
        MomentsLog.notice(.sharing, "circle-zone-ended")
        onCircleZoneEnded?(circleID, slot.zoneID)
    }

    private func shareEnded() {
        guard let sharedSlot, !sharedSlot.didEndShare else { return }
        sharedSlot.inboxGate?.invalidate()
        sharedSlot.didEndShare = true
        if slots.count == 1 {
            guard !forgotten else { return }
            letGoOfEngine()
            clearStorageHold()
            sharedSlot.status.catchingUp = false
            sharedSlot.troubles.reset()
            publish(slot: sharedSlot)
            sharedSlot.pendingArrivalNames.removeAll()
            try? sharedSlot.state.reset()
            onShareEnded?()
        } else {
            // Multi-zone private engine: forget only the shared slot; the
            // controller rebuilds the private engine with `.own` alone.
            try? forget(slot: sharedSlot)
            onShareEnded?()
        }
    }

    @discardableResult
    private func reconcileServerRecordConflict(
        serverRecord: CKRecord,
        change: SyncPendingChange,
        recordName: String,
        in slot: ZoneSlot
    ) -> SyncMergeResult? {
        voiceAudioRejectedInRecord = false
        guard var record = CloudKitRecordCoding.syncRecord(
            from: serverRecord,
            expectedSpace: slot.space,
            storeAssetByField: { url, type, recordID, fieldName in
                self.storeAsset(at: url, type: type, recordID: recordID, fieldName: fieldName, of: serverRecord, kind: slot.kind)
            }
        ), !voiceAudioRejectedInRecord else {
            slot.coordinator.sendRefused(change)
            return nil
        }
        guard inboundRecordMatchesSlot(record, slot: slot) else {
            slot.coordinator.sendRefused(change)
            return nil
        }
        // `CKError.serverRecordChanged` often returns `serverRecord` without a
        // downloaded `CKAsset.fileURL`; preserve the immutable `audio` descriptor
        // from base/local when `audioSHA256` and `byteCount` match so conflict
        // merges do not clear `base["audio"]` or trigger spurious re-uploads.
        if record.type == .voiceMemory, record.fields[VoiceAudioStore.audioAssetFieldKey] == nil {
            let existingAsset = slot.state.base(for: change.key)?[VoiceAudioStore.audioAssetFieldKey]
                ?? store.record(for: change.key)?[VoiceAudioStore.audioAssetFieldKey]
            if case .asset(let ref)? = existingAsset,
               record.string("audioSHA256")?.lowercased() == ref.sha256.lowercased(),
               record.int("byteCount") == ref.byteCount {
                record.fields[VoiceAudioStore.audioAssetFieldKey] = .asset(ref)
            }
        }
        var mergeResult: SyncMergeResult?
        store.withApplyCircleID(dailyCircleID(for: slot)) {
            mergeResult = slot.coordinator.saveConflicted(
                change,
                serverRecord: record,
                recordName: recordName,
                systemFields: CloudKitRecordCoding.encodeSystemFields(serverRecord),
                recordChangeTag: isScaleEnabled ? serverRecord.recordChangeTag : nil
            )
        }
        if isScaleEnabled, record.type == .mediaItem || record.type == .trip {
            owesPartnerTripsInvalidation = true
        }
        return mergeResult
    }

    private func resolveAssetFileURL(for record: SyncRecord, fieldName: String, asset: SyncAssetRef) -> URL? {
        if record.type == .previewAsset {
            let mediaID = record.fields["mediaID"]?.stringValue ?? ""
            let url = previews.url(mediaID: mediaID)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
        if record.type == .dailyMoment, isDailyCirclesEnabled {
            guard fieldName == "preview" else { return nil }
            let url = previews.url(mediaID: SharedPreview.dailyMomentPreviewKey(momentID: record.id))
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
        if record.type == .voiceMemory {
            guard isVoiceMemoriesEnabled, fieldName == VoiceAudioStore.audioAssetFieldKey, let voiceAudioRoot else { return nil }
            let localID = accounts.localID(record.id, type: .voiceMemory)
            return VoiceAudioStore.existingAudioFileURL(for: localID, in: voiceAudioRoot)?.url
        }
        return extraAssetFile?(record, asset)
    }

    private func storeAsset(
        at url: URL,
        type: SyncRecordType,
        recordID: String,
        fieldName: String,
        of record: CKRecord,
        kind: ZoneSlotKind
    ) -> SyncAssetRef? {
        if type == .previewAsset {
            let mediaID = SwiftDataSyncStore.mediaID(previewID: recordID)
                ?? CloudKitRecordCoding.stringField("mediaID", in: record, type: .previewAsset, space: kind.space)
            guard let mediaID, let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
            do {
                _ = try previews.write(data, mediaID: mediaID)
            } catch {
                assetWriteFailedInBatch = true
                noteLocalFailure(error, applying: true)
                return nil
            }
            verifiedPreviewReadyMediaIDs.remove(mediaID)
            if !SharedPreview.isOnDemandMediaKey(mediaID) {
                batchWrittenPreviewMediaIDs.insert(mediaID)
            }
            if kind == .partnerShared {
                let targetID: String? = if !SharedPreview.isOnDemandMediaKey(mediaID) {
                    mediaID
                } else if mediaID.hasPrefix(OnDemandCloudMediaKey.motionPrefix) {
                    String(mediaID.dropFirst(OnDemandCloudMediaKey.motionPrefix.count))
                } else {
                    nil
                }
                if let targetID, !targetID.isEmpty {
                    batchPartnerMediaIDs.insert(targetID)
                }
            }
            return SyncAssetRef(sha256: SharedPreview.sha256(data), byteCount: data.count, pixelWidth: 0, pixelHeight: 0)
        }
        if type == .dailyMoment, isDailyCirclesEnabled {
            guard fieldName == "preview", let expectedCircleID = kind.dailyCircleID else { return nil }
            let localID = accounts.localID(recordID, type: .dailyMoment)
            if let existing = try? SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == localID }, in: context),
               !existing.circleID.isEmpty, existing.circleID != expectedCircleID {
                return nil
            }
            guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
            do {
                _ = try previews.write(data, mediaID: SharedPreview.dailyMomentPreviewKey(momentID: localID))
            } catch {
                assetWriteFailedInBatch = true
                noteLocalFailure(error, applying: true)
                return nil
            }
            return SyncAssetRef(sha256: SharedPreview.sha256(data), byteCount: data.count, pixelWidth: 0, pixelHeight: 0)
        }
        if type == .voiceMemory {
            guard isVoiceMemoriesEnabled, fieldName == VoiceAudioStore.audioAssetFieldKey, let voiceAudioRoot else { return nil }
            let localID = accounts.localID(recordID, type: .voiceMemory)
            guard let expectedSHA = CloudKitRecordCoding.stringField("audioSHA256", in: record, type: .voiceMemory, space: kind.space)
                    .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }),
                  VoiceMemoryRules.isValidSHA256Hex(expectedSHA) else {
                voiceAudioRejectedInRecord = true
                MomentsLog.error(.sharing, "voice-audio-inbound-missing-sha256")
                return nil
            }
            if let existing = try? SyncModelCoding.find(VoiceMemory.self, #Predicate { $0.id == localID }, in: context) {
                let existingSHA = existing.audioSHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard existingSHA == expectedSHA else {
                    voiceAudioRejectedInRecord = true
                    MomentsLog.error(.sharing, "voice-audio-inbound-sha-conflict")
                    return nil
                }
                if let localFile = VoiceAudioStore.existingAudioFileURL(for: localID, in: voiceAudioRoot),
                   let data = try? Data(contentsOf: localFile.url, options: [.mappedIfSafe]),
                   VoiceMemoryRules.isValidByteCount(data.count),
                   VoiceAudioStore.isValidM4AContainer(data),
                   VoiceMemoryRules.sha256Hex(of: data) == existingSHA {
                    return SyncAssetRef(sha256: existingSHA, byteCount: data.count, pixelWidth: 0, pixelHeight: 0)
                }
            }
            let authorID = CloudKitRecordCoding.stringField("authorAccountID", in: record, type: .voiceMemory, space: kind.space)
            let isOwnAuthor = accounts.role(of: authorID) == .me
            let bucket: VoiceCachePolicy.StorageBucket = (isOwnAuthor && VoiceAudioStore.currentPlatform == .macOS) ? .own : .cache
            do {
                let stored = try VoiceAudioStore.storeSyncedAudio(
                    from: url,
                    voiceID: localID,
                    bucket: bucket,
                    expectedSHA256: expectedSHA,
                    in: voiceAudioRoot
                )
                return SyncAssetRef(sha256: stored.sha256, byteCount: stored.byteCount, pixelWidth: 0, pixelHeight: 0)
            } catch let error as VoiceAudioStoreError {
                voiceAudioRejectedInRecord = true
                MomentsLog.error(.sharing, "voice-audio-inbound-rejected", error: error)
                return nil
            } catch {
                assetWriteFailedInBatch = true
                noteLocalFailure(error, applying: true)
                return nil
            }
        }
        return storeExtraAsset?(url, type, recordID)
    }

    @discardableResult
    private func saveLocal() -> Bool {
        guard !forgotten else { return false }
        do {
            try saveLibrary()
            for slot in slots {
                try slot.coordinator.flush()
                slot.troubles.savedHere(applied: false)
            }
            return true
        } catch {
            noteLocalFailure(error)
            return false
        }
    }

    private func saveLibrary() throws {
        libraryOwesASave = true
        for slot in slots {
            try slot.coordinator.saveWhatTheZoneTookOut()
        }
        try store.save()
        libraryOwesASave = false
        if isScaleEnabled && owesPartnerTripsInvalidation {
            owesPartnerTripsInvalidation = false
            invalidatePartnerOthersTripsCache()
        }
    }

    private func noteFailure(
        _ error: any Error,
        during pass: SyncTroubleState.Pass,
        slot targetSlot: ZoneSlot? = nil,
        file: StaticString = #fileID,
        line: UInt = #line
    ) {
        let targets = targetSlot.map { [$0] } ?? slots
        let pendingCount = targets.reduce(0) { $0 + $1.coordinator.pending.count }
        MomentsLog.error(.sharing, "sync-failed", error: error, count: pendingCount, file: file, line: line)
        if let trouble = SyncTrouble.of(error) {
            let code = DiagnosticSanitizer.errorChain(of: error)
            let message = DiagnosticSanitizer.errorMessages(of: error)
            for slot in targets {
                slot.troubles.failed(trouble, during: pass, code: code, message: message)
            }
        } else if (error as? CKError)?.code == .quotaExceeded {
            storageCode = DiagnosticSanitizer.errorChain(of: error)
            storageMessage = DiagnosticSanitizer.errorMessages(of: error)
        }
        if let targetSlot {
            publish(slot: targetSlot)
        } else {
            publishAll()
        }
    }

    private func noteLocalFailure(
        _ error: any Error,
        applying: Bool = false,
        slot targetSlot: ZoneSlot? = nil,
        file: StaticString = #fileID,
        line: UInt = #line
    ) {
        let targets = targetSlot.map { [$0] } ?? slots
        let pendingCount = targets.reduce(0) { $0 + $1.coordinator.pending.count }
        MomentsLog.error(.sharing, "sync-failed", error: error, count: pendingCount, file: file, line: line)
        let code = DiagnosticSanitizer.errorChain(of: error)
        for slot in targets {
            slot.troubles.notSavedHere(applying: applying, code: code)
        }
        if let targetSlot {
            publish(slot: targetSlot)
        } else {
            publishAll()
        }
    }

    private func publishIfTroubleChanged() {
        for slot in slots {
            if slot.status.trouble != slot.troubles.shown
                || slot.status.lastErrorCode != errorCodeShown(for: slot)
                || slot.status.lastErrorMessage != errorMessageShown(for: slot) {
                publish(slot: slot)
            }
        }
    }

    private func errorCodeShown(for slot: ZoneSlot) -> String? {
        slot.status.storageFull ? storageCode : slot.troubles.shownCode
    }

    private func errorMessageShown(for slot: ZoneSlot) -> String? {
        slot.status.storageFull ? storageMessage : slot.troubles.shownMessage
    }

    private func planTroubleRetry() {
        let wantsRetry = slots.contains { $0.troubles.wantsRetry }
        guard engine != nil, !forgotten, wantsRetry else {
            cancelTroubleRetry()
            return
        }
        guard troubleRetry == nil else { return }
        let waits = slots.compactMap { $0.troubles.wantsRetry ? $0.troubles.nextRetry() : nil }
        guard let wait = waits.min() else { return }
        troubleRetryNumber += 1
        let number = troubleRetryNumber
        troubleRetry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            await self?.retryTrouble(number: number)
        }
    }

    private func cancelTroubleRetry() {
        guard troubleRetry != nil else { return }
        troubleRetry?.cancel()
        troubleRetry = nil
        troubleRetryNumber += 1
    }

    private func retryTrouble(number: Int) {
        guard number == troubleRetryNumber else { return }
        troubleRetry = nil
        guard engine != nil, !forgotten, slots.contains(where: { $0.troubles.wantsRetry }) else { return }
        MomentsLog.notice(.sharing, "sync-trouble-retry")
        onTroubleRetry?()
        planTroubleRetry()
    }

    private func publishAll() {
        for slot in slots {
            publish(slot: slot)
        }
    }

    private func publish(slot: ZoneSlot) {
        slot.status.pendingCount = slot.coordinator.pending.count
        slot.status.pendingMemoryIDs = Set(
            slot.coordinator.pending.keys(for: .save).filter { $0.type == .memory }.map(\.id)
        )
        slot.status.trouble = slot.troubles.shown
        slot.status.lastErrorCode = errorCodeShown(for: slot)
        slot.status.lastErrorMessage = errorMessageShown(for: slot)
        planTroubleRetry()
        let needsUpdate = slot.formats?.needsUpdate ?? false
        if needsUpdate != slot.status.needsUpdate {
            slot.status.needsUpdate = needsUpdate
            if needsUpdate { MomentsLog.notice(.sharing, "sync-format-needs-update", count: slot.formats?.zoneFormat) }
        }
        onSpaceStatus?(slot.space, slot.status)
        onZoneStatus?(slot.zoneID, slot.kind, slot.status)
        if slot === primarySlot {
            onStatus?(slot.status)
        }
    }
}
