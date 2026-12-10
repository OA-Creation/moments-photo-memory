// high-risk: sharing: runs CloudKit's sync engine for each database
import CloudKit
import Foundation
import MomentsCore
import SwiftData

/// Runs `CKSyncEngine` for one database: the owner's private database (where
/// the shared zone lives) or the partner's shared database.
///
/// All work happens on this actor with its own `ModelContext`, so fetched
/// records are written off the main thread and the coordinator is never
/// touched from two places at once. Nothing here runs unless sharing is set
/// up (a container is configured and the person is signed in to iCloud).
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
        /// over the whole shared zone again with what the backup brought
        /// back (`SyncStateStore.forgetProgressAfterRestore`). Until it is
        /// done, nothing the zone has not shown this Mac is sent and nothing
        /// is taken out of the zone.
        var catchingUp = false
        /// The zone holds records in a newer sync format than this build
        /// reads (`SyncDeviceRegistry.needsUpdate`): nothing syncs until the
        /// app is updated, and what the person writes waits on this device.
        var needsUpdate = false
        /// This person's memories currently queued to upload, for unsent marks.
        var pendingMemoryIDs: Set<String> = []
    }

    let database: CKDatabase
    let scope: SyncDatabaseScope
    let zoneID: CKRecordZone.ID
    private let context: ModelContext
    private let state: SyncStateStore
    private let store: SwiftDataSyncStore
    private let coordinator: SyncCoordinator
    /// Push-only phone mode (iOS): never reconciles, never creates or deletes
    /// a zone, routes local saves/deletes through ``PhoneSyncWriter`` and runs
    /// ``PhoneSyncWriter/catchUp(localRecords:)`` after fetches and at launch.
    private let phonePushOnly: Bool
    private let phoneWriter: PhoneSyncWriter?
    private var didPhoneLaunchCatchUp = false
    /// The zone's device list and sync format, when this engine was given a
    /// device ID (`SyncDeviceRegistry`): what the coordinator sends and
    /// takes goes by it, and this device lists itself in the zone.
    #if DEBUG
    private var formats: SyncDeviceRegistry?
    #else
    private let formats: SyncDeviceRegistry?
    #endif
    /// This device's entry, while a send carries it.
    private var registrationInFlight: SyncDeviceRegistration?
    /// After the zone refused this device's entry for a reason that will
    /// not clear by itself, it is not tried again before then.
    private var registrationNotBefore: Date?
    private let previews: SharedPreviewFiles
    private var engine: CKSyncEngine?
    /// This engine stopped and forgot its sync state: whatever was still
    /// under way when that happened (a reconcile waiting for previews)
    /// writes nothing back into the emptied folder.
    private var forgotten = false
    /// What each record name was sent as, to match results to the queue.
    private var inFlight: [String: SyncPendingChange] = [:]
    private var onStatus: (@Sendable (Status) -> Void)?
    private var onShareEnded: (@Sendable () -> Void)?
    private var onAccountChange: (@Sendable (_ engineForgotten: Bool) -> Void)?
    private var onArrivals: (@Sendable ([SyncArrival]) -> Void)?
    /// False while this database is downloaded for the first time, so
    /// joining a share does not announce everything already in it.
    private var announcesArrivals = false
    /// Called once a fetch has brought the whole zone and something may be
    /// left to tidy: after the first fetch since start, and after a fetch
    /// that brought deletions (the partner's Mac then takes her own things
    /// out of the zone).
    private var onFetchSettled: (@Sendable () -> Void)?
    /// Called after every fetch that brought the whole zone, with whether it
    /// brought this zone's share record (on the owner's Mac: the partner
    /// joined or left).
    private var onFetchCompleted: (@Sendable (_ broughtShare: Bool) -> Void)?
    /// On the partner's Mac after a restore from a backup, until the share
    /// is confirmed (``SyncStateStore/isConfirmingShareAfterRestore``): once
    /// caught up, then after every fetch that brought the whole zone.
    private var onConfirmShare: (@Sendable () -> Void)?
    private var fetchBroughtShare = false
    private var fetchedSinceStart = false
    private var fetchBroughtDeletions = false
    /// The zone could not be fetched in full during the current fetch.
    private var zoneFetchFailed = false
    /// Counts fetched batches, so a reconcile that waited can tell its
    /// snapshot is out of date.
    private var fetchedBatches = 0
    /// The engine's current fetch read this zone from the server without an
    /// error (`didFetchRecordZoneChanges` for it): a fetch may not ask the
    /// server at all, or not about this zone (a share just accepted, before
    /// its zone shows).
    private var engineReadTheZone = false
    /// Counts reconciles: one that waited for previews while a newer one
    /// started (a trip unshared meanwhile) leaves the queue to the newer.
    private var reconciles = 0
    /// The library holds changes from sync that could not be saved yet.
    /// Until a save succeeds, nothing of the sync state that must not be
    /// ahead of the library is saved (server versions, the queue, what came
    /// back of what the zone took out, how far the engine got), so after a
    /// crash the engine fetches those changes again instead of reading
    /// them as deleted here.
    private var libraryOwesASave = false
    /// Holds sending back while iCloud storage is full, and the wake-up
    /// that tries again.
    private var storageHold = SyncStorageHold()
    private var storageRetry: Task<Void, Never>?
    /// Which sync problem the page shows, from what fetches, sends and saves
    /// report, when it goes away, and the codes of the error behind it for
    /// diagnostics (``SyncTroubleState``).
    private var troubles = SyncTroubleState()
    /// The codes of the error behind a full iCloud and what CloudKit said
    /// of it, for diagnostics (``Status/lastErrorCode``), while the page
    /// says so.
    private var storageCode: String?
    private var storageMessage: String?
    /// While the page shows a problem a pass can end, the app tries one by
    /// itself now and then (``planTroubleRetry()``): CloudKit tries again
    /// only what it still has to send, and without a push the engine's
    /// fetch asks the server nothing.
    private var troubleRetry: Task<Void, Never>?
    /// Which planned try is the current one: a try that woke as it was
    /// cancelled or replaced does nothing.
    private var troubleRetryNumber = 0
    private var onTroubleRetry: (@Sendable () -> Void)?
    /// Asks the app for a sync pass when a full iCloud's wait is over, so
    /// the try runs in line with the app's other passes.
    private var onStorageRetry: (@Sendable () -> Void)?
    /// The direct read's change token (``readZoneDirectly()``), and how
    /// often it may run.
    private let directReadToken: ZoneChangeTokenFile
    private var directReadGate = ZoneDirectReadGate()
    private var directReading = false
    /// The engine started from saved state: this Mac fetched the zone in
    /// an earlier run, so the direct read may start without waiting for
    /// the engine's next complete fetch.
    private var startedFromSavedState = false
    /// Between the engine's `willFetchChanges` and `didFetchChanges`.
    private var engineFetching = false
    /// Counts sent batches: a direct read that a send overtook may bring a
    /// copy older than the one just saved.
    private var sentBatches = 0
    /// The engine's own context, so the app can tell its saves (fetched
    /// changes) from the person's edits.
    nonisolated let contextID: ObjectIdentifier
    private(set) var status = Status()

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
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let state = try SyncStateStore(folder: stateFolder)
        let store = SwiftDataSyncStore(
            context: context,
            accounts: accounts,
            orphans: SyncOrphanLinks(file: stateFolder.appending(path: "orphans.json")),
            previews: previews
        )
        self.database = database
        self.scope = scope
        self.zoneID = zoneID
        self.context = context
        self.contextID = ObjectIdentifier(context)
        self.state = state
        self.store = store
        let coordinator = SyncCoordinator(accounts: accounts, state: state, database: scope, local: store)
        let formats: SyncDeviceRegistry? = deviceID.map { (id: String) -> SyncDeviceRegistry in
            SyncDeviceRegistry(file: state.deviceListFile, deviceID: id, appVersion: appVersion)
        }
        coordinator.formats = formats
        self.phonePushOnly = phonePushOnly
        self.phoneWriter = phonePushOnly ? PhoneSyncWriter(coordinator: coordinator, zone: .shared) : nil
        self.coordinator = coordinator
        self.formats = formats
        self.previews = previews
        self.directReadToken = ZoneChangeTokenFile(stateFolder: stateFolder, scope: scope.rawValue)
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

    /// Called when the shared zone is gone: the owner stopped sharing, or
    /// it was stopped on another of the owner's Macs.
    func setShareEndedHandler(_ handler: @escaping @Sendable () -> Void) {
        onShareEnded = handler
    }

    /// Called after the engine handles an iCloud account change
    /// (`.signIn`, `.signOut`, `.switchAccounts`). `engineForgotten` is true
    /// when the engine already stopped and forgot its sync state.
    func setAccountChangeHandler(_ handler: @escaping @Sendable (_ engineForgotten: Bool) -> Void) {
        onAccountChange = handler
    }

    /// Called after each fetch with what the other person newly wrote for
    /// this person (issue #28): new memories, comments and replies.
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

    /// The partner's Mac found the share still there after a restore.
    func shareConfirmedAfterRestore() {
        do {
            try state.finishConfirmingShareAfterRestore()
        } catch {
            MomentsLog.error(.sharing, "share-confirm-not-saved", error: error)
        }
    }

    /// Whether a fetched change is this zone's share record. Its
    /// participants change when the partner joins or leaves.
    static func isShare(recordType: CKRecord.RecordType, zoneID: CKRecordZone.ID, of ours: CKRecordZone.ID) -> Bool {
        recordType == CKRecord.SystemType.share && zoneID == ours
    }

    func setStorageRetryHandler(_ handler: @escaping @Sendable () -> Void) {
        onStorageRetry = handler
    }

    /// Called when the app should try a pass that reads the zone, while the
    /// page shows a problem a pass can end (``planTroubleRetry()``).
    func setTroubleRetryHandler(_ handler: @escaping @Sendable () -> Void) {
        onTroubleRetry = handler
    }

    /// Records whether the owner asked iCloud to delete this zone and is
    /// waiting for the answer, so a lost response never recreates it.
    func setZonePendingDeletion(_ pending: Bool) throws {
        try state.setZonePendingDeletion(pending)
    }

    /// Whether `start()` should queue a save of the shared zone. Only on the
    /// owner's Mac private database, only when there is no saved engine state
    /// yet, never on a push-only iPhone, and never while a deletion of the zone
    /// is pending.
    static func shouldQueueZoneSave(
        scope: SyncDatabaseScope,
        hasSavedEngineState: Bool,
        zonePendingDeletion: Bool,
        phonePushOnly: Bool = false
    ) -> Bool {
        !phonePushOnly && scope == .privateDatabase && !hasSavedEngineState && !zonePendingDeletion
    }

    /// Creates the engine from its saved state. The owner also makes sure the
    /// shared zone exists when starting fresh (no saved state and no pending
    /// zone deletion). When the zone holds a newer sync format than this build
    /// reads, stays stopped across launches until an updated build opens it.
    func start() {
        // An engine that forgot its state is never started again: the app
        // makes a new one.
        guard engine == nil, !forgotten else { return }
        if formats?.needsUpdate == true {
            status.catchingUp = state.isCatchingUpAfterRestore
            publish()
            return
        }
        // A new engine has fetched nothing yet. One let go of mid-fetch
        // (stop(), stopAndForget()) never reports the end of that fetch,
        // its events being ignored, and direct reads wait for that end.
        engineFetching = false
        // Nor does it end the passes it failed in: what they said no longer
        // holds, and the new engine's passes say it again if it still does.
        troubles.reset()
        let saved = state.engineState(for: scope)
            .flatMap { try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0) }
        // After a restore the engine starts without its state, so it
        // fetches the whole zone; until that is done the page says so. Words
        // that arrive meanwhile are not news, even when the app quit
        // partway and the engine goes on from a saved state.
        status.catchingUp = state.isCatchingUpAfterRestore
        announcesArrivals = saved != nil && !status.catchingUp
        startedFromSavedState = saved != nil
        let configuration = CKSyncEngine.Configuration(database: database, stateSerialization: saved, delegate: self)
        let engine = CKSyncEngine(configuration)
        self.engine = engine
        // Until the first fetch is done, the zone here may be partial.
        coordinator.zoneIsComplete = false
        fetchedSinceStart = false
        if Self.shouldQueueZoneSave(
            scope: scope,
            hasSavedEngineState: saved != nil,
            zonePendingDeletion: state.isZonePendingDeletion,
            phonePushOnly: phonePushOnly
        ) {
            engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))])
        }
        mirrorPendingIntoEngine()
    }

    /// Re-reads the shared set and the local library, makes previews for
    /// shared photos that have none yet, queues the differences and asks the
    /// engine to send. Called a moment after local saves settle.
    ///
    /// `localChanges` names the rows the saves since the last call changed,
    /// so only those are read again; the rest of the library comes from the
    /// copy the store keeps (`SyncLibrarySnapshot`).
    func reconcile(sharingScope: SharingScope?, localChanges: SyncLocalChanges = SyncLocalChanges()) async {
        guard !phonePushOnly else { return }
        // Noted before anything waits, so a reconcile that a newer one
        // overtakes still passes its changes on.
        store.noteLocalChanges(localChanges)
        guard !forgotten else { return }
        reconciles += 1
        let this = reconciles
        do {
            var records = try allRecords()
            var keys = sharedKeys(sharingScope: sharingScope, records: records)
            let batches = fetchedBatches
            let made = await producePreviews(for: keys)
            // Sync stopped and forgot while the previews were made: the
            // queue this would write is for a zone this Mac no longer syncs.
            guard this == reconciles, !forgotten else { return }
            // Take the snapshot again after new previews, or when a fetch
            // landed while the previews were made.
            var retake = made > 0 || batches != fetchedBatches
            if retake { records = try allRecords() }
            // A move of the other person's photo this Mac may not make is
            // undone on the snapshot the scope uses, so the scope never sees
            // it. Checked after the previews, as reconcile always did: a
            // trip merged away meanwhile is gone by then, and its photos
            // follow it.
            if coordinator.putBackMoves(in: records) {
                try saveLibrary()
                records = try allRecords()
                retake = true
            }
            if retake { keys = sharedKeys(sharingScope: sharingScope, records: records) }
            // After a restore, once the whole zone is here: the other
            // person's photos that left the share since the backup leave
            // this Mac too, and the catch-up ends.
            if state.isCatchingUpAfterRestore {
                if try coordinator.finishCatchingUpAfterRestore(localRecords: records, sharedKeys: keys, saveLibrary: { try self.saveLibrary() }) {
                    records = try allRecords()
                    keys = sharedKeys(sharingScope: sharingScope, records: records)
                }
                if !state.isCatchingUpAfterRestore {
                    status.catchingUp = false
                    publish()
                    if state.isConfirmingShareAfterRestore { onConfirmShare?() }
                }
            }
            coordinator.updateSharedKeys(keys)
            coordinator.reconcile(localRecords: records)
            // Reconcile puts back what this Mac may not change: the other
            // person's photo moved or deleted here, the owner's trip deleted
            // on the partner's Mac.
            try saveLibrary()
            try coordinator.flush()
            troubles.savedHere(applied: false)
        } catch {
            noteLocalFailure(error)
        }
        mirrorPendingIntoEngine()
    }

    /// The iPhone's push-only pass before sending: never reconciles and never
    /// works out a sharing scope. Hands explicit local saves and hand
    /// deletions (plus any non-sync SwiftData save rows, such as from
    /// `PhotoNoteService`) to ``PhoneSyncWriter/saved(_:deleted:)``, and runs
    /// ``PhoneSyncWriter/catchUp(localRecords:)`` once at launch or when a
    /// save could not name its rows.
    func phoneSyncPrepare(
        saved: Set<SyncRecordKey>,
        deleted: Set<SyncRecordKey>,
        localChanges: SyncLocalChanges = SyncLocalChanges()
    ) async {
        guard !forgotten, let phoneWriter else { return }
        do {
            var allSaved = saved
            var allDeleted = deleted
            var needsCatchUp = !didPhoneLaunchCatchUp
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
            if !allSaved.isEmpty || !allDeleted.isEmpty {
                phoneWriter.saved(allSaved, deleted: allDeleted)
            }
            if needsCatchUp {
                let records = try store.allRecordsWithoutPreviews()
                phoneWriter.catchUp(localRecords: records)
                didPhoneLaunchCatchUp = true
            }
            try saveLibrary()
            try coordinator.flush()
            troubles.savedHere(applied: false)
        } catch {
            noteLocalFailure(error)
        }
        mirrorPendingIntoEngine()
    }

    /// Runs ``PhoneSyncWriter/catchUp(localRecords:)`` after a fetch settles.
    private func phoneCatchUp(with phoneWriter: PhoneSyncWriter) {
        guard !forgotten else { return }
        do {
            let records = try store.allRecordsWithoutPreviews()
            phoneWriter.catchUp(localRecords: records)
            didPhoneLaunchCatchUp = true
            try saveLibrary()
            try coordinator.flush()
            troubles.savedHere(applied: false)
        } catch {
            noteLocalFailure(error)
        }
        mirrorPendingIntoEngine()
    }

    /// The library plus every preview in the zone whose file is here: a
    /// preview can arrive before its photo, and must not look deleted.
    private func allRecords() throws -> [SyncRecord] {
        var records = try store.allRecords()
        let listed = Set(records.lazy.filter { $0.type == .previewAsset }.map(\.key))
        for key in state.allBaseKeys() where key.type == .previewAsset && !listed.contains(key) {
            if let preview = store.previewRecord(id: key.id) { records.append(preview) }
        }
        return records
    }

    private func sharedKeys(sharingScope: SharingScope?, records: [SyncRecord]) -> Set<SyncRecordKey> {
        if let sharingScope {
            return SharingScopeResolver.includedKeys(scope: sharingScope, records: records)
        }
        // The partner shares back what arrived in the zone, plus what hangs
        // off it.
        let trips = Set(records.filter { $0.type == .trip && coordinator.isInZone($0.key) }.map(\.id))
        return SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: records)
    }

    /// Previews for shared photos whose original is on this Mac (a photo
    /// that arrived from the other person already has its preview).
    private func producePreviews(for keys: Set<SyncRecordKey>) async -> Int {
        // Only photos without a preview file are read from the library: once
        // the shared photos have previews, a reconcile reads none.
        let missing = Set(keys.lazy.filter { $0.type == .mediaItem }.map(\.id))
            .filter { !FileManager.default.fileExists(atPath: previews.url(mediaID: $0).path) }
        guard !missing.isEmpty else { return 0 }
        let shared = SyncModelCoding.sharedSourceRaw
        let sources: [SharedPreviewProducer.Source] = ChunkedFetch.items(withIDs: missing, context: context)
            .filter { $0.sourceRaw != shared }
            .map { SharedPreviewProducer.Source(mediaID: $0.id, photosLocalIdentifier: $0.photosLocalIdentifier, bookmark: $0.originalBookmarkData) }
        guard !sources.isEmpty else { return 0 }
        let made = await SharedPreviewProducer.produce(sources, into: previews)
        store.refreshPreviews(mediaIDs: Set(sources.map(\.mediaID)))
        return made
    }

    /// Sends without waiting out a full iCloud's hold: the person asked to
    /// sync now. The next ``syncNow()`` tries.
    func tryNow() {
        guard storageHold.isFull else { return }
        storageHold.tryNow()
        mirrorPendingIntoEngine()
    }

    /// One pass of the engine. `readZone`: the person asked for it (Sync
    /// now, or the app came to the front), so the zone is also read
    /// directly first; the engine's fetch asks the server nothing when no
    /// push came (``readZoneDirectly()``). The zone is read directly too
    /// while nothing may be sent for want of a read (`SyncDeviceRegistry`:
    /// none since launch, or the device list or the zone from its start to
    /// read again).
    ///
    /// Returns false when no pass ran: no engine yet or any more, or the
    /// zone holds a sync format this build cannot read.
    @discardableResult
    func syncNow(readZone: Bool = false) async -> Bool {
        guard !forgotten else { return false }
        // A newer format: nothing syncs until the app is updated.
        if formats?.needsUpdate == true {
            stopIfUpdateNeeded()
            publish()
            return false
        }
        guard let engine else { return false }
        status.isSyncing = true
        publish()
        if readZone || formatsWaitForARead {
            await readZoneDirectly()
            // The read found the zone gone and ended the share, or syncing
            // stopped meanwhile (stop()).
            guard self.engine === engine else {
                status.isSyncing = false
                publish()
                return false
            }
        }
        do {
            try await Self.runPass(on: engine)
            if self.engine === engine {
                status.lastSync = .now
            }
        } catch {
            if self.engine === engine {
                // What the page says comes from the pass's events and this
                // failure; a pass that went through clears it only when iCloud
                // answered in it (``SyncTroubleState``).
                let failure = error as? PassFailure
                let cause: any Error = failure?.error ?? error
                noteFailure(cause, during: failure?.pass ?? .fetch)
                if (cause as? CKError)?.code == .quotaExceeded { storageIsFull() }
            }
        }
        status.isSyncing = false
        publish()
        return self.engine === engine
    }

    /// Nothing may be sent until the zone is read: not since launch, or the
    /// device list or the whole zone is to be read again.
    private var formatsWaitForARead: Bool {
        guard let formats, !formats.needsUpdate else { return false }
        return !formats.hasFetchedSinceLaunch || formats.needsDeviceList || formats.needsRefetch
    }

    /// A pass that failed, and in which of its steps.
    struct PassFailure: Error {
        let pass: SyncTroubleState.Pass
        let error: any Error
    }

    /// One sync pass: fetch, then send. Every awaited call into the engine
    /// goes through `outsideDelegateCallbacks` (tests/test_sync_engine_calls.py
    /// checks that). A failure says which step it came from (``PassFailure``).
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

    /// Runs calls into `CKSyncEngine` in a detached task. Since macOS 27 the
    /// engine traps ("cannot guarantee serial delegate callbacks if you
    /// recurse … Try a detached Task instead") when a task that descends
    /// from one of its delegate callbacks awaits it: both sharing-lab apps
    /// crashed that way in `syncNow`. The app's passes start in plain
    /// `Task`s made by handlers those callbacks call (a fetch that settled,
    /// a full iCloud's retry). Apple doesn't say how the engine tells that
    /// lineage; a plain `Task` copies the callback's task-locals and a
    /// detached one copies none, so detaching drops whatever it looks at.
    ///
    /// This also hides the trap from real recursion, which would now hang
    /// instead: never await `syncNow()` or the engine inside
    /// `handleEvent` or `nextRecordZoneChangeBatch` (the engine waits for
    /// the callback to return before it delivers the events that call
    /// waits for). Start a pass from a handler, as today.
    ///
    /// Cancelling the caller cancels the detached task too, as it cancelled
    /// the calls before, and the caller always waits for it to end.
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

    /// Stops syncing and keeps this database's sync state: the queue, the
    /// server versions and how far the engine got stay as they are on disk,
    /// so a later ``start()`` goes on from there, as after a relaunch.
    ///
    /// The engine it lets go of sends nothing more: it is asked for no
    /// records (``nextRecordZoneChangeBatch(_:syncEngine:)``), its events are
    /// ignored (``handleEvent(_:syncEngine:)``), and the zone save that
    /// ``start()`` queued is taken out of that engine's own memory, so the
    /// owner's zone deleted from now on is not made again by a pass still
    /// finishing. A direct read under way applies nothing and keeps its
    /// token (``readZoneDirectly()`` checks the engine). This device's entry
    /// in the zone's device list, if a send of that engine carried it, is
    /// no longer waited for: that send's end is never heard, and the next
    /// engine sends the entry again when it is due. Awaits nothing, so a
    /// delegate callback may call it.
    func stop() {
        if let engine {
            let zoneSaves = engine.state.pendingDatabaseChanges.filter { (change: CKSyncEngine.PendingDatabaseChange) -> Bool in
                if case .saveZone(let zone) = change { return zone.zoneID == zoneID }
                return false
            }
            if !zoneSaves.isEmpty { engine.state.remove(pendingDatabaseChanges: zoneSaves) }
        }
        engine = nil
        inFlight.removeAll()
        registrationInFlight = nil
        // No engine to try a pass with; the next one plans its own.
        cancelTroubleRetry()
    }

    /// Stops syncing and forgets this database's sync state. Local photos
    /// and memories stay.
    func stopAndForget() throws {
        letGoOfEngine()
        clearStorageHold()
        status.catchingUp = false
        troubles.reset()
        publish()
        try state.reset()
    }

    /// Drops the engine for good. A pass it began may still be running,
    /// and it would go on to send what its state lists, the zone included:
    /// after the zone was deleted, that would make it again. So its state
    /// is emptied first, in memory only (the saved state is forgotten by the
    /// caller); its events are ignored from here on (``handleEvent(_:syncEngine:)``).
    private func letGoOfEngine() {
        if let engine {
            engine.state.remove(pendingDatabaseChanges: engine.state.pendingDatabaseChanges)
            engine.state.remove(pendingRecordZoneChanges: engine.state.pendingRecordZoneChanges)
        }
        engine = nil
        inFlight.removeAll()
        registrationInFlight = nil
        forgotten = true
    }

    // MARK: CKSyncEngineDelegate

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        // An engine that `stopAndForget()` dropped can still deliver events
        // while a pass it began finishes; they must not touch the reset state.
        guard syncEngine === engine else { return }
        switch event {
        case .stateUpdate(let update):
            // Never ahead of the library: a save it still owes is tried
            // first, and while it fails the old state stays on disk.
            if libraryOwesASave { saveLocal() }
            guard !libraryOwesASave else { return }
            do {
                try coordinator.flush()
                let data = try JSONEncoder().encode(update.stateSerialization)
                try state.saveEngineState(data, for: scope)
                troubles.savedHere(applied: false)
                publishIfTroubleChanged()
            } catch {
                noteLocalFailure(error)
            }

        case .accountChange(let change):
            switch change.changeType {
            case .signIn:
                troubles.signedIn()
                publishIfTroubleChanged()
                onAccountChange?(false)
            case .signOut, .switchAccounts:
                // Never mix two iCloud accounts' data: stop and forget sync
                // state; the local library is left alone. The page says
                // syncing stopped until this Mac signs in again.
                try? stopAndForget()
                troubles.signedOut()
                publish()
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
            sentBatches += 1
            // iCloud took something: it is reachable and knows this account.
            if !sent.savedRecords.isEmpty || !sent.deletedRecordIDs.isEmpty { troubles.iCloudAnswered(.send) }
            // A save went through and none was refused for space: there is
            // room in iCloud again. (Small records may fit while a preview
            // does not; that keeps the hold and its growing wait.)
            if !sent.savedRecords.isEmpty, !sent.failedRecordSaves.contains(where: { $0.error.code == .quotaExceeded }) {
                clearStorageHold()
            }
            for ckRecord in sent.savedRecords {
                if ckRecord.recordType == SyncSchema.deviceRecordType {
                    registrationSaved(ckRecord)
                    continue
                }
                let name = ckRecord.recordID.recordName
                guard let change = inFlight.removeValue(forKey: name),
                      let record = CloudKitRecordCoding.syncRecord(from: ckRecord, storeAsset: { _ in nil }) else { continue }
                var server = record
                if server.type == .previewAsset, let local = store.record(for: change.key) {
                    // The saved record's asset points at a temporary upload
                    // copy; describe the file this Mac keeps instead.
                    server.fields["preview"] = local.fields["preview"]
                }
                coordinator.didSave(change, serverRecord: server, recordName: name, systemFields: CloudKitRecordCoding.encodeSystemFields(ckRecord))
            }
            for failure in sent.failedRecordSaves {
                if failure.record.recordType == SyncSchema.deviceRecordType {
                    registrationFailed(failure.error, engine: syncEngine)
                    continue
                }
                let name = failure.record.recordID.recordName
                guard let change = inFlight.removeValue(forKey: name) else { continue }
                switch failure.error.code {
                case .serverRecordChanged:
                    if let serverRecord = failure.error.serverRecord, !isReadable(serverRecord) {
                        // The server's copy is in a newer format: the change
                        // stays queued for the updated build.
                        continue
                    }
                    if let serverRecord = failure.error.serverRecord,
                       let record = CloudKitRecordCoding.syncRecord(from: serverRecord, storeAsset: { url in
                           storePreview(at: url, of: serverRecord)
                       }) {
                        coordinator.saveConflicted(change, serverRecord: record, recordName: name, systemFields: CloudKitRecordCoding.encodeSystemFields(serverRecord))
                    } else {
                        coordinator.sendRefused(change)
                    }
                case .unknownItem:
                    coordinator.saveFailedBecauseRecordIsGone(change)
                case .zoneNotFound:
                    if !phonePushOnly, scope == .privateDatabase, !state.isZonePendingDeletion {
                        syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))])
                    } else {
                        shareEnded()
                    }
                default:
                    handleFailure(failure.error, change: change)
                }
            }
            for recordID in sent.deletedRecordIDs {
                if let change = inFlight.removeValue(forKey: recordID.recordName) {
                    coordinator.didDelete(change)
                }
            }
            for (recordID, error) in sent.failedRecordDeletes {
                guard let change = inFlight.removeValue(forKey: recordID.recordName) else { continue }
                if error.code == .unknownItem {
                    // Already gone: that is what was wanted.
                    coordinator.didDelete(change)
                } else {
                    handleFailure(error, change: change)
                }
            }
            saveLocal()
            // The server's copy of a conflicted save goes into the library
            // here; it may not have gone in.
            if let error = store.takeApplyError() { noteLocalFailure(error, applying: true) }
            stopIfUpdateNeeded()
            mirrorPendingIntoEngine()

        case .fetchedDatabaseChanges(let changes):
            if changes.deletions.contains(where: { $0.zoneID == zoneID }) {
                // The owner stopped sharing (or, on the owner's Mac, it was
                // stopped on his other Mac).
                shareEnded()
            }

        case .willFetchChanges:
            engineFetching = true
            coordinator.zoneIsComplete = false
            zoneFetchFailed = false
            engineReadTheZone = false
            troubles.began(.fetch)

        case .didFetchRecordZoneChanges(let event):
            guard event.zoneID == zoneID else { break }
            if let error = event.error {
                zoneFetchFailed = true
                noteFailure(error, during: .fetch)
            } else {
                engineReadTheZone = true
                troubles.iCloudAnswered(.fetch)
            }

        case .didFetchChanges:
            engineFetching = false
            // A fetch that failed partway leaves the zone partial here.
            coordinator.zoneIsComplete = !zoneFetchFailed
            if !zoneFetchFailed {
                engineFetchedTheZone()
                fetchFinished()
                // After a restore, the reconcile this fetch asked for
                // (`onFetchSettled`) ends the catch-up.
                if state.isConfirmingShareAfterRestore { onConfirmShare?() }
            }
            // The direct read starts from where this fetch got to.
            if !zoneFetchFailed, directReadToken.load() == nil { startTakingDirectReadToken() }
            // The first download is done; from now on new words are news.
            // Not after one that stopped partway: what the next fetch brings
            // may have been in the zone all along.
            if !zoneFetchFailed { announcesArrivals = true }
            troubles.ended(.fetch)
            status.lastSync = .now
            publish()

        case .willSendChanges:
            troubles.began(.send)

        case .didSendChanges:
            // The send is over, whatever became of this device's entry.
            registrationInFlight = nil
            troubles.ended(.send)
            status.lastSync = .now
            publish()

        default:
            break
        }
    }

    func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard syncEngine === engine else { return nil }
        // iCloud is full: nothing goes until the next try.
        guard !storageHold.holds(now: .now) else { return nil }
        let now = Date.now
        var toSave: [CKRecord] = []
        var toDelete: [CKRecord.ID] = []
        // This device's entry in the zone's device list goes first.
        if let registration = registrationToSend(now: now, engine: syncEngine) { toSave.append(registration) }
        let outgoing = coordinator.outgoingBatch(limit: 300, now: now)
        guard !outgoing.isEmpty || !toSave.isEmpty else { return nil }
        #if DEBUG
        var labRefused: [(pending: CKSyncEngine.PendingRecordZoneChange, change: SyncPendingChange, error: CKError)] = []
        #endif
        for item in outgoing {
            switch item {
            case .save(let record, let name, let systemFields, let change):
                #if DEBUG
                if labStorageFull || labBusy {
                    // A full iCloud first, when both switches are on.
                    let refusal = CKError(labStorageFull ? .quotaExceeded : .serviceUnavailable)
                    labRefused.append((pending: .saveRecord(CKRecord.ID(recordName: name, zoneID: zoneID)), change: change, error: refusal))
                    continue
                }
                #endif
                let ckRecord = CloudKitRecordCoding.ckRecord(
                    from: record,
                    recordName: name,
                    zoneID: zoneID,
                    systemFields: systemFields,
                    assetFile: { [previews] asset in
                        let mediaID = record.fields["mediaID"]?.stringValue ?? ""
                        let url = previews.url(mediaID: mediaID)
                        return FileManager.default.fileExists(atPath: url.path) ? url : nil
                    }
                )
                inFlight[name] = change
                toSave.append(ckRecord)
            case .delete(_, let name, let change):
                #if DEBUG
                // A busy iCloud takes no deletes either; a full one does.
                if labBusy {
                    labRefused.append((pending: .deleteRecord(CKRecord.ID(recordName: name, zoneID: zoneID)), change: change, error: CKError(.serviceUnavailable)))
                    continue
                }
                #endif
                inFlight[name] = change
                toDelete.append(CKRecord.ID(recordName: name, zoneID: zoneID))
            }
        }
        #if DEBUG
        // The sharing lab's full iCloud: each save is refused as CloudKit
        // refuses it for lack of space, and deletes go, as a full zone
        // takes them. Its busy iCloud refuses each save and delete the way
        // CloudKit does when it is busy. The engine forgets what was
        // refused, the stricter of what it may do with a real refusal, so
        // the app has to hand it back itself, and does not ask again at
        // once. From here on it is the app's own handling.
        if !labRefused.isEmpty {
            MomentsLog.notice(.sharing, labStorageFull ? "lab-pretends-storage-full" : "lab-pretends-busy", count: labRefused.count)
            var forgotten: [CKSyncEngine.PendingRecordZoneChange] = []
            for refused in labRefused { forgotten.append(refused.pending) }
            syncEngine.state.remove(pendingRecordZoneChanges: forgotten)
        }
        for refused in labRefused {
            handleFailure(refused.error, change: refused.change)
        }
        if toSave.isEmpty, toDelete.isEmpty { return nil }
        #endif
        return CKSyncEngine.RecordZoneChangeBatch(recordsToSave: toSave, recordIDsToDelete: toDelete, atomicByZone: false)
    }

    /// Every fetched change goes through here, whether the engine fetched
    /// it or ``readZoneDirectly()`` read it.
    private func applyFetched(modifications: [CKRecord], deletions: [(id: CKRecord.ID, type: CKRecord.RecordType)]) {
        var arrivals: [SyncArrival] = []
        for ckRecord in modifications {
            if Self.isShare(recordType: ckRecord.recordType, zoneID: ckRecord.recordID.zoneID, of: zoneID) {
                fetchBroughtShare = true
            }
            guard ckRecord.recordID.zoneID == zoneID else { continue }
            if let device = CloudKitRecordCoding.device(from: ckRecord) {
                formats?.fetchedDevice(recordName: device.recordName, fields: device.fields, systemFields: device.systemFields, modifiedAt: device.modifiedAt)
                continue
            }
            // A format this build cannot read is refused before anything of
            // it is decoded: its preview file is not stored either.
            guard isReadable(ckRecord) else { continue }
            guard let record = CloudKitRecordCoding.syncRecord(from: ckRecord, storeAsset: { url in
                storePreview(at: url, of: ckRecord)
            }) else { continue }
            if announcesArrivals, let arrival = coordinator.arrival(of: record) { arrivals.append(arrival) }
            coordinator.fetched(
                record,
                recordName: ckRecord.recordID.recordName,
                systemFields: CloudKitRecordCoding.encodeSystemFields(ckRecord)
            )
        }
        for deletion in deletions where deletion.id.zoneID == zoneID {
            if Self.isShare(recordType: deletion.type, zoneID: deletion.id.zoneID, of: zoneID) {
                fetchBroughtShare = true
            }
            guard let type = SyncRecordType(rawValue: deletion.type) else { continue }
            coordinator.fetchedDeletion(type: type, recordName: deletion.id.recordName)
            fetchBroughtDeletions = true
        }
        fetchedBatches += 1
        let saved = saveLocal()
        // After the save, so the batch's own save does not clear what of it
        // could not be put into the library.
        if let error = store.takeApplyError() {
            noteLocalFailure(error, applying: true)
        } else if saved {
            troubles.savedHere(applied: true)
        }
        stopIfUpdateNeeded()
        mirrorPendingIntoEngine()
        if !arrivals.isEmpty { onArrivals?(arrivals) }
    }

    /// A fetch brought the zone up to date (the engine's, or a direct
    /// read): tidy what may be left over, and tell the app whether the share
    /// record came.
    private func fetchFinished() {
        if let phoneWriter {
            phoneCatchUp(with: phoneWriter)
        }
        if !fetchedSinceStart || fetchBroughtDeletions || coordinator.waitedForWholeZone {
            fetchedSinceStart = true
            fetchBroughtDeletions = false
            coordinator.waitedForWholeZone = false
            onFetchSettled?()
        }
        onFetchCompleted?(fetchBroughtShare)
        fetchBroughtShare = false
    }

    // MARK: Direct read

    /// Reads what changed in the zone since the last direct read, straight
    /// from CloudKit, and applies it as the engine's fetches are applied
    /// (``ZoneDirectRead``). `CKSyncEngine` fetches only after a push, at
    /// its start and when the app comes to the front; its `fetchChanges()`
    /// alone asks the server nothing.
    ///
    /// Only once the engine has fetched the whole zone since it started,
    /// never while it fetches, and at most every few seconds. The engine
    /// brings the same changes again later; the sync layer takes those as
    /// echoes. Nothing is applied when the engine fetched while the read
    /// waited for the server: the engine's copy may be newer, and the token
    /// is not moved, so the next read brings it again.
    ///
    /// When the zone's device list or every record is to be read again
    /// (`SyncDeviceRegistry.needsDeviceList`, `needsRefetch`), the whole
    /// zone is listed instead, as for a first token
    /// (``takeDirectReadToken()``). Never while the zone holds a format
    /// this build cannot read.
    func readZoneDirectly() async {
        guard engine != nil, !engineFetching, !directReading, formats?.needsUpdate != true else { return }
        let wholeZone: Bool = formats.map { (registry: SyncDeviceRegistry) -> Bool in registry.needsDeviceList || registry.needsRefetch } ?? false
        // The sharing lab saw the engine fetch nothing at a start either:
        // a token kept from an earlier run is read from without waiting.
        guard let start = directReadToken.load(), !wholeZone else {
            // No token yet: take one now, unless the engine has not started
            // downloading the zone (its saved state is written partway
            // through the first download; the list below brings whatever
            // that one left out).
            guard fetchedSinceStart || startedFromSavedState, directReadGate.take(now: .now) else { return }
            directReading = true
            await takeDirectReadToken()
            return
        }
        guard directReadGate.take(now: .now) else { return }
        directReading = true
        defer { directReading = false }
        // A fetch of its own for what the page says: one that reads to the
        // end says iCloud answered (``SyncTroubleState``). Its failures are
        // not shown; the engine's pass reports what is wrong.
        troubles.began(.fetch)
        let engineAtStart = engine
        var token = start
        var applied = false
        var pages = 0
        let wasComplete = coordinator.zoneIsComplete
        do {
            while true {
                let batches = (fetchedBatches, sentBatches)
                let page = try await ZoneDirectRead.page(in: database, zoneID: zoneID, since: token)
                guard engine === engineAtStart, engine != nil, !engineFetching, batches == (fetchedBatches, sentBatches) else {
                    MomentsLog.notice(.sharing, "direct-read-overtaken")
                    break
                }
                troubles.iCloudAnswered(.fetch)
                let deletions = page.deletions.filter { !isOwnDeleteUnderWay($0) }
                if !page.modifications.isEmpty || !deletions.isEmpty {
                    if !applied { coordinator.zoneIsComplete = false }
                    applied = true
                    pages += 1
                    applyFetched(modifications: page.modifications, deletions: deletions)
                    guard engine === engineAtStart, engine != nil else { return }
                }
                try directReadToken.save(page.token)
                token = page.token
                if !page.moreComing {
                    // Everything up to now is here: also after an earlier
                    // read stopped partway.
                    coordinator.zoneIsComplete = true
                    zoneReadToTheEnd(fromStart: false)
                    troubles.ended(.fetch)
                    if applied || coordinator.waitedForWholeZone {
                        // Also a tidy a reconcile put off until the zone
                        // was complete.
                        if applied { MomentsLog.notice(.sharing, "direct-read-applied", count: pages) }
                        fetchFinished()
                        status.lastSync = .now
                        publish()
                    }
                    publishIfTroubleChanged()
                    return
                }
            }
        } catch {
            // Only for the engine the read started with: a share stopped
            // and made again meanwhile is not this read's.
            if engine === engineAtStart { directReadFailed(error) }
        }
        // Stopped partway: what came is applied, the rest comes next time,
        // and the zone counts as complete again once a read or fetch ends.
        if !applied { coordinator.zoneIsComplete = wasComplete }
    }

    private func directReadFailed(_ error: Error) {
        switch ZoneDirectRead.failure(of: error) {
        case .zoneGone:
            // On the partner's Mac (or any push-only phone) the owner stopped
            // sharing: never recreate the zone. On the owner's Mac the engine
            // makes the zone again when it next sends.
            MomentsLog.notice(.sharing, "direct-read-zone-gone")
            if (scope == .sharedDatabase || phonePushOnly), engine != nil { shareEnded() }
        case .tokenExpired:
            directReadToken.noteExpired()
            MomentsLog.notice(.sharing, "direct-read-token-expired")
        case .wait(let seconds):
            directReadGate.wait(seconds, now: .now)
            MomentsLog.notice(.sharing, "direct-read-wait", count: Int(seconds.rounded(.up)))
        case .other:
            // Not shown as a sync error: the engine's pass right after
            // reports what is wrong with the connection.
            MomentsLog.error(.sharing, "direct-read-failed", error: error, count: coordinator.pending.count)
        }
    }

    /// Takes the direct read's first token: a moment after the engine has
    /// fetched the whole zone, or at the first Sync now when this Mac had
    /// fetched it in an earlier run. The zone is listed with system fields
    /// only, so no preview is downloaded twice; a record whose change tag
    /// differs from the copy here (saved since this Mac last fetched) is
    /// then read in full, and a record this Mac holds a server copy of that
    /// is no longer listed was deleted (``deletionsMissing(from:)``).
    private func startTakingDirectReadToken() {
        guard !directReading else { return }
        directReading = true
        // Detached: started from a delegate callback (see
        // ``outsideDelegateCallbacks(_:)``), though it never calls the engine.
        Task.detached { [weak self] in await self?.takeDirectReadToken() }
    }

    private func takeDirectReadToken() async {
        defer { directReading = false }
        // A fetch of its own for what the page says, as the direct read.
        troubles.began(.fetch)
        let engineAtStart = engine
        let batches = (fetchedBatches, sentBatches)
        var token: CKServerChangeToken?
        var listed: [CKRecord] = []
        var present = Set<String>()
        // With a device list, each record's sync format comes with the list.
        let keys: [CKRecord.FieldKey] = formats == nil ? [] : [SyncSchema.formatField]
        do {
            while true {
                let page = try await ZoneDirectRead.page(in: database, zoneID: zoneID, since: token, desiredKeys: keys)
                listed += page.modifications
                present.formUnion(page.presentIDs.map(\.recordName))
                token = page.token
                if !page.moreComing { break }
            }
            guard engine === engineAtStart, engine != nil, !engineFetching, batches == (fetchedBatches, sentBatches) else { return }
            troubles.iCloudAnswered(.fetch)
            let changed = listed.filter { !isKnownAsIs($0) }.map(\.recordID)
            // After an expired token the zone may be a new one: what it
            // lacks is left to the engine, which reports a deleted zone as
            // such (and the share as ended) rather than record by record.
            let deletions = directReadToken.expired ? [] : deletionsMissing(present: present)
            var fetched: [CKRecord] = []
            // Records listed that could not be read in full; with those it
            // could not list, the device list decides which matter
            // (`SyncDeviceRegistry.missedByListing`).
            var failed: [CKRecord.ID] = []
            for start in stride(from: 0, to: changed.count, by: 200) {
                let ids = Array(changed[start..<min(start + 200, changed.count)])
                let results = try await database.records(for: ids)
                for (id, result) in results {
                    switch result {
                    case .success(let record):
                        fetched.append(record)
                    case .failure(let error):
                        // Gone since the list was made: the engine brings
                        // that deletion.
                        if (error as? CKError)?.code != .unknownItem { failed.append(id) }
                    }
                }
            }
            let missing: Int = formats.map { (registry: SyncDeviceRegistry) -> Int in
                let names: [SyncDeviceRegistry.ListedRecord] = listed.map { (record: CKRecord) -> SyncDeviceRegistry.ListedRecord in
                    SyncDeviceRegistry.ListedRecord(
                        recordName: record.recordID.recordName,
                        recordType: record.recordType,
                        format: CloudKitRecordCoding.format(of: record)
                    )
                }
                return registry.missedByListing(present: present, listed: names, failed: Set(failed.map(\.recordName)))
            } ?? 0
            guard engine === engineAtStart, engine != nil, !engineFetching, batches == (fetchedBatches, sentBatches) else { return }
            if !fetched.isEmpty || !deletions.isEmpty {
                MomentsLog.notice(.sharing, "direct-read-caught-up", count: fetched.count + deletions.count)
                applyFetched(modifications: fetched, deletions: deletions)
                guard engine === engineAtStart, engine != nil else { return }
                fetchFinished()
            }
            if missing == 0 {
                // Every record in the zone was listed, and what this Mac
                // lacked or held an older copy of was read in full: device
                // entries and records refused for their format among them.
                zoneReadToTheEnd(fromStart: true)
            } else {
                // The device list may lack an entry, or a refused record is
                // still not here: the zone is listed again on the next pass.
                // The token is taken all the same; that read ignores it.
                MomentsLog.notice(.sharing, "direct-read-records-missing", count: missing)
            }
            troubles.ended(.fetch)
            publishIfTroubleChanged()
        } catch {
            MomentsLog.notice(.sharing, "direct-read-token-not-taken")
            return
        }
        guard let token else { return }
        do {
            try directReadToken.save(token)
        } catch {
            MomentsLog.error(.sharing, "direct-read-token-not-saved", error: error, count: 0)
        }
    }

    /// Records this Mac holds a server copy of that a complete list of the
    /// zone (`present`: record names) no longer has: deleted since this Mac
    /// last fetched. Not a record this Mac is deleting itself (its own
    /// delete, which takes it out of the zone and leaves it here). None
    /// when the list is empty or that would be most of them (more than half
    /// of over 20): such a list (a zone made again empty, say) is more
    /// likely wrong than true, and the engine's next fetch brings real
    /// deletions anyway.
    private func deletionsMissing(present: Set<String>) -> [(id: CKRecord.ID, type: CKRecord.RecordType)] {
        guard !present.isEmpty else { return [] }
        var missing: [(id: CKRecord.ID, type: CKRecord.RecordType)] = []
        let keys = state.allBaseKeys()
        for key in keys {
            guard let entry = state.baseEntry(for: key), !present.contains(entry.recordName) else { continue }
            let deletion = (id: CKRecord.ID(recordName: entry.recordName, zoneID: zoneID), type: key.type.rawValue)
            if isOwnDeleteUnderWay(deletion) { continue }
            missing.append(deletion)
        }
        if keys.count > 20, missing.count * 2 > keys.count {
            MomentsLog.notice(.sharing, "direct-read-deletions-held-back", count: missing.count)
            return []
        }
        return missing
    }

    /// A deletion the direct read found that is this Mac's own delete,
    /// still queued or on its way: the engine's send event settles it. Taken
    /// as the other person's, it would delete the record here too (the
    /// owner's trip taken out of sharing would leave his library).
    private func isOwnDeleteUnderWay(_ deletion: (id: CKRecord.ID, type: CKRecord.RecordType)) -> Bool {
        let name = deletion.id.recordName
        if inFlight[name] != nil { return true }
        guard let type = SyncRecordType(rawValue: deletion.type),
              let key = coordinator.localKey(type: type, recordName: name) else { return false }
        return coordinator.pending.pending(key)?.operation == .delete
    }

    /// Whether this Mac already holds `record` (listed with system fields
    /// only) at the server's current version. The share record and types
    /// this version does not know never are, so the share is read again and
    /// the rest is dropped as every fetch drops it.
    private func isKnownAsIs(_ record: CKRecord) -> Bool {
        if Self.isShare(recordType: record.recordType, zoneID: record.recordID.zoneID, of: zoneID) { return false }
        // Device entries are few: read in full every time (when this Mac
        // keeps the device list; otherwise they are dropped as unknown).
        if record.recordType == SyncSchema.deviceRecordType { return formats == nil }
        guard let type = SyncRecordType(rawValue: record.recordType) else { return true }
        guard let key = coordinator.localKey(type: type, recordName: record.recordID.recordName),
              let fields = state.baseEntry(for: key)?.systemFields,
              let tag = CloudKitRecordCoding.decodeSystemFields(fields)?.recordChangeTag else { return false }
        return tag == record.recordChangeTag
    }

    // MARK: Sync format and device list

    /// The engine's fetch ended without errors. It counts as a read of the
    /// zone only when it read this zone from the server (a fetch may ask
    /// nothing; the direct read then does). The first such read with no
    /// saved state read the zone from its start.
    private func engineFetchedTheZone() {
        guard engineReadTheZone else { return }
        zoneReadToTheEnd(fromStart: !startedFromSavedState && !fetchedSinceStart)
    }

    /// Whether this build reads the format a fetched record was written in.
    /// One it cannot read is refused here, and the device needs updating.
    private func isReadable(_ ckRecord: CKRecord) -> Bool {
        guard let formats else { return true }
        return formats.admits(format: CloudKitRecordCoding.format(of: ckRecord))
    }

    /// A read of the zone reached its end (the engine's fetch, a direct
    /// read, or a listing of the whole zone): tell the device list, keep
    /// what it learned, and hand the engine what may go now.
    private func zoneReadToTheEnd(fromStart: Bool) {
        guard let formats else { return }
        if fromStart { formats.fetchFromStartCompleted() } else { formats.fetchCompleted() }
        saveLocal()
        mirrorPendingIntoEngine()
    }

    /// This device's entry to save with the next batch, when it is due. An
    /// entry the engine still lists but that is not due any more (saved
    /// meanwhile, or nothing may go out) is taken off its list.
    private func registrationToSend(now: Date, engine: CKSyncEngine) -> CKRecord? {
        guard let formats, registrationInFlight == nil, registrationMayGo(now: now) else { return nil }
        #if DEBUG
        // The sharing lab's full or busy iCloud saves nothing, this entry
        // included: a save going through would read as room again, or as
        // iCloud free again.
        if labStorageFull || labBusy { return nil }
        #endif
        guard let due = formats.registrationToSend(now: now) else {
            let ownID = CKRecord.ID(recordName: formats.ownRecordName, zoneID: zoneID)
            let listed = engine.state.pendingRecordZoneChanges.contains { (change: CKSyncEngine.PendingRecordZoneChange) -> Bool in
                if case .saveRecord(let id) = change { return id == ownID }
                return false
            }
            if listed { engine.state.remove(pendingRecordZoneChanges: [.saveRecord(ownID)]) }
            return nil
        }
        registrationInFlight = due.entry
        return CloudKitRecordCoding.ckRecord(device: due.entry, zoneID: zoneID, systemFields: due.systemFields)
    }

    private func registrationSaved(_ ckRecord: CKRecord) {
        guard let entry = registrationInFlight, ckRecord.recordID.recordName == entry.recordName else { return }
        registrationInFlight = nil
        formats?.didSendRegistration(entry, systemFields: CloudKitRecordCoding.encodeSystemFields(ckRecord))
    }

    /// This device's entry was not saved. Another copy of it on the server
    /// (an older save whose answer was lost) is replaced by the next try;
    /// one that is gone is made afresh. A full iCloud holds it back with
    /// the rest; the engine retries what CloudKit may clear by itself.
    private func registrationFailed(_ error: CKError, engine: CKSyncEngine) {
        registrationInFlight = nil
        switch error.code {
        case .serverRecordChanged:
            formats?.registrationConflicted(serverSystemFields: error.serverRecord.map(CloudKitRecordCoding.encodeSystemFields))
        case .unknownItem:
            formats?.registrationIsGone()
        case .quotaExceeded:
            noteFailure(error, during: .send)
            storageIsFull()
        case .networkFailure, .networkUnavailable, .serviceUnavailable, .requestRateLimited,
             .zoneBusy, .notAuthenticated, .accountTemporarilyUnavailable, .operationCancelled:
            // The engine tries again by itself.
            break
        case .zoneNotFound:
            // As for a record: the owner's Mac makes the zone again unless a
            // zone deletion is pending; on the partner's Mac, on any phone, or
            // after a pending delete the share has ended.
            if !phonePushOnly, scope == .privateDatabase, !state.isZonePendingDeletion {
                engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))])
            } else {
                shareEnded()
            }
        default:
            // Not tried again for an hour, so a refusal that does not clear
            // by itself (a schema the server lacks, say) is not sent over
            // and over; records still go.
            registrationNotBefore = Date.now.addingTimeInterval(60 * 60)
            MomentsLog.error(.sharing, "device-entry-not-saved", error: error, count: coordinator.pending.count)
        }
    }

    private func registrationMayGo(now: Date) -> Bool {
        guard let notBefore = registrationNotBefore else { return true }
        return now.timeIntervalSince(notBefore) > 0
    }

    // MARK: Helpers

    /// Tells the engine there is something to send. The coordinator's queue
    /// is the source of truth; the engine only needs to know to call back.
    private func mirrorPendingIntoEngine() {
        // Nothing is left to send (a trip unshared meanwhile, or only
        // deletes, which went through): nothing waits for space.
        if coordinator.pending.isEmpty { clearStorageHold() }
        status.pendingCount = coordinator.pending.count
        publish()
        guard let engine, !storageHold.holds(now: .now) else { return }
        let known = Set(engine.state.pendingRecordZoneChanges.map { change -> String in
            switch change {
            case .saveRecord(let id), .deleteRecord(let id): return id.recordName
            @unknown default: return ""
            }
        })
        var additions: [CKSyncEngine.PendingRecordZoneChange] = []
        // This device's entry, when it is due, even with nothing else to send.
        if registrationMayGo(now: .now), let due = formats?.registrationToSend(now: .now), !known.contains(due.entry.recordName) {
            additions.append(.saveRecord(CKRecord.ID(recordName: due.entry.recordName, zoneID: zoneID)))
        }
        guard !coordinator.pending.isEmpty else {
            if !additions.isEmpty { engine.state.add(pendingRecordZoneChanges: additions) }
            return
        }
        let outgoing = coordinator.outgoingBatch(limit: 500, markInFlight: false)
        // Listing the queue can put back a change this Mac may not make
        // (the other person's photo moved here); keep that on disk.
        if context.hasChanges { saveLocal() }
        for item in outgoing {
            switch item {
            case .save(_, let name, _, _) where !known.contains(name):
                additions.append(.saveRecord(CKRecord.ID(recordName: name, zoneID: zoneID)))
            case .delete(_, let name, _) where !known.contains(name):
                additions.append(.deleteRecord(CKRecord.ID(recordName: name, zoneID: zoneID)))
            default:
                break
            }
        }
        if !additions.isEmpty { engine.state.add(pendingRecordZoneChanges: additions) }
    }

    /// Errors CloudKit may clear by itself are left to `CKSyncEngine`,
    /// which retries them; the page says to wait, or to sign in
    /// (``SyncTrouble/of(_:)`` reads the same codes so). A full iCloud keeps
    /// the change queued and holds sending until the next try (`CKSyncEngine`
    /// does not retry it). Anything else is dropped from the queue (the next
    /// edit queues the record again), so a refused change is not resent
    /// forever.
    private func handleFailure(_ error: CKError, change: SyncPendingChange) {
        switch error.code {
        case .networkFailure, .networkUnavailable, .serviceUnavailable, .requestRateLimited,
             .zoneBusy, .notAuthenticated, .accountTemporarilyUnavailable, .operationCancelled:
            break
        case .quotaExceeded:
            noteFailure(error, during: .send)
            storageIsFull()
            return
        default:
            coordinator.sendRefused(change)
        }
        noteFailure(error, during: .send)
    }

    /// CloudKit refused a save for lack of iCloud storage (on the partner's
    /// Mac, the owner's: the shared zone uses the owner's storage). Call
    /// after ``noteFailure(_:during:)``. The first refusal of a try schedules
    /// the next.
    private func storageIsFull() {
        let due = storageHold.retryAt
        storageHold.refused(now: .now)
        status.storageFull = true
        publish()
        guard let next = storageHold.retryAt, next != due else { return }
        storageRetry?.cancel()
        storageRetry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, next.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            await self?.retryAfterStorageHold(due: next)
        }
    }

    private func retryAfterStorageHold(due: Date) {
        // A newer refusal set another time and its own wake-up.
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
        status.storageFull = false
        storageCode = nil
        storageMessage = nil
        publish()
    }

    /// Stops syncing without removing any files or queued local edits once
    /// the zone holds a format this build cannot read.
    private func stopIfUpdateNeeded() {
        guard formats?.needsUpdate == true else { return }
        if engine != nil { stop() }
    }

    #if DEBUG
    /// The sharing lab's "iCloud is full" switch (docs/sharing-lab.md):
    /// while it is on, nothing is saved to CloudKit; every save of a send is
    /// refused here with `quotaExceeded`, the error CloudKit gives when the
    /// storage is full. The hold, its waits, the message and the tries are
    /// the app's own. No real iCloud account is ever filled to test this.
    private var labStorageFull = false

    func labPretendStorageFull(_ full: Bool) {
        labStorageFull = full
    }

    /// The sharing lab's "iCloud is busy" switch (docs/sharing-lab.md):
    /// while it is on, nothing is saved to or deleted from CloudKit; every
    /// change of a send is refused here with `serviceUnavailable`, an error
    /// CloudKit gives when it is busy. The change stays queued and the page
    /// says iCloud is busy; what sends it and clears that afterwards is the
    /// app's own.
    private var labBusy = false

    func labPretendBusy(_ busy: Bool) {
        labBusy = busy
    }

    /// The sharing lab's "signed out of iCloud" switch (docs/sharing-lab.md):
    /// takes the exact same path `handleEvent` takes on
    /// `.accountChange(.signOut)`, stopping and forgetting sync state and
    /// calling the account-change handler.
    func labPretendAccountSignedOut() {
        guard !forgotten else { return }
        try? stopAndForget()
        troubles.signedOut()
        publish()
        onAccountChange?(true)
    }

    /// What happens when a full iCloud's wait is over, without the wait.
    /// False when nothing is waiting for space.
    func labRetryStorageNow() -> Bool {
        guard let due = storageHold.retryAt else { return false }
        retryAfterStorageHold(due: due)
        return true
    }

    /// The sharing lab's "newer format" switch: switches this engine's device
    /// registry to read and require writing `format` (default 2), so this Mac
    /// writes a format-2 device entry and records to the development zone and
    /// another Mac on format 1 stops and shows the update notice.
    func labPretendNewerFormat(format: Int = 2) -> Bool {
        guard let current = formats else { return false }
        try? current.flush()
        let replacement = SyncDeviceRegistry(
            file: state.deviceListFile,
            deviceID: current.deviceID,
            platform: current.platform,
            appVersion: current.appVersion,
            reads: format,
            oldestWritable: format
        )
        if current.hasFetchedSinceLaunch { replacement.fetchCompleted() }
        formats = replacement
        coordinator.formats = replacement
        MomentsLog.notice(.sharing, "lab-pretends-newer-format", count: format)
        if replacement.needsUpdate {
            stopIfUpdateNeeded()
            publish()
        } else if status.needsUpdate, engine == nil, !forgotten {
            start()
        } else {
            mirrorPendingIntoEngine()
        }
        return true
    }

    /// Writes a string field outside `SyncSchema` straight onto a synced trip's
    /// CloudKit record in the development environment, to verify that CloudKit
    /// keeps fields an older build never writes when it saves the record again.
    func labStampUnknownField(tripID: String, field: String, value: String) async throws -> String? {
        let key = SyncRecordKey(.trip, tripID)
        guard let recordName = state.baseEntry(for: key)?.recordName else {
            throw SharingLabError.notFound("synced trip \(tripID)")
        }
        let recordID = CKRecord.ID(recordName: recordName, zoneID: zoneID)
        let record = try await database.record(for: recordID)
        record[field] = value as NSString
        let saved = try await database.save(record)
        return saved.recordChangeTag
    }

    /// Reads an unknown string field straight from a synced trip's CloudKit
    /// record, along with its `overrideName` and server change tag.
    func labReadUnknownField(tripID: String, field: String) async throws -> (value: String?, overrideName: String?, changeTag: String?) {
        let key = SyncRecordKey(.trip, tripID)
        guard let recordName = state.baseEntry(for: key)?.recordName else {
            throw SharingLabError.notFound("synced trip \(tripID)")
        }
        let recordID = CKRecord.ID(recordName: recordName, zoneID: zoneID)
        let record = try await database.record(for: recordID)
        return (record[field] as? String, record["overrideName"] as? String, record.recordChangeTag)
    }
    #endif

    private func shareEnded() {
        // Once: several failures of one send can each say the zone is gone.
        guard !forgotten else { return }
        letGoOfEngine()
        clearStorageHold()
        status.catchingUp = false
        troubles.reset()
        publish()
        try? state.reset()
        onShareEnded?()
    }

    /// Copies a fetched preview next to the others and describes it. The
    /// photo it belongs to is in the record's `mediaID` field.
    private func storePreview(at url: URL, of record: CKRecord) -> SyncAssetRef? {
        guard let data = try? Data(contentsOf: url),
              let mediaID = record["mediaID"] as? String else { return nil }
        _ = try? previews.write(data, mediaID: mediaID)
        // An echo of a preview applies nothing, so the kept description of
        // this file is brought up to date here.
        store.refreshPreviews(mediaIDs: [mediaID])
        return SyncAssetRef(sha256: SharedPreview.sha256(data), byteCount: data.count, pixelWidth: 0, pixelHeight: 0)
    }

    /// Saves the library and the sync state that goes with it. False when
    /// that failed (the page says so) or nothing was saved after a forget.
    @discardableResult
    private func saveLocal() -> Bool {
        // After a forget, the library is still saved by whatever saves it
        // next; the emptied sync state stays empty.
        guard !forgotten else { return false }
        do {
            try saveLibrary()
            try coordinator.flush()
            troubles.savedHere(applied: false)
            return true
        } catch {
            noteLocalFailure(error)
            return false
        }
    }

    /// Saves the library. What the zone took out goes on disk before the
    /// library goes without it (see `SyncCoordinator.saveWhatTheZoneTookOut()`),
    /// whichever pass saves it: after a failed save, the next one may come
    /// from a reconcile. Until a save succeeds, the library owes one
    /// (``libraryOwesASave``).
    private func saveLibrary() throws {
        libraryOwesASave = true
        try coordinator.saveWhatTheZoneTookOut()
        try store.save()
        libraryOwesASave = false
    }

    /// A fetch or a send failed: the page says what that means
    /// (``SyncTrouble/of(_:)``), and diagnostics get its codes and what
    /// CloudKit said, with paths, addresses and identifiers taken out.
    private func noteFailure(_ error: any Error, during pass: SyncTroubleState.Pass, file: StaticString = #fileID, line: UInt = #line) {
        MomentsLog.error(.sharing, "sync-failed", error: error, count: coordinator.pending.count, file: file, line: line)
        if let trouble = SyncTrouble.of(error) {
            // Its codes and words go into diagnostics while the page says it.
            troubles.failed(trouble, during: pass, code: DiagnosticSanitizer.errorChain(of: error),
                            message: DiagnosticSanitizer.errorMessages(of: error))
        } else if (error as? CKError)?.code == .quotaExceeded {
            // The page says iCloud is full on its own (``storageIsFull()``).
            storageCode = DiagnosticSanitizer.errorChain(of: error)
            storageMessage = DiagnosticSanitizer.errorMessages(of: error)
        }
        publish()
    }

    /// This device's library or sync files could not be read or saved.
    /// `applying`: something that came in could not be put into the library.
    private func noteLocalFailure(_ error: any Error, applying: Bool = false, file: StaticString = #fileID, line: UInt = #line) {
        MomentsLog.error(.sharing, "sync-failed", error: error, count: coordinator.pending.count, file: file, line: line)
        troubles.notSavedHere(applying: applying, code: DiagnosticSanitizer.errorChain(of: error))
        publish()
    }

    /// Tells the app when what the page says changed, or the error behind
    /// it, and nothing else did.
    private func publishIfTroubleChanged() {
        if status.trouble != troubles.shown || status.lastErrorCode != errorCodeShown || status.lastErrorMessage != errorMessageShown {
            publish()
        }
    }

    /// The codes of what the page says, and only while it says it: a full
    /// iCloud first, as on the page.
    private var errorCodeShown: String? {
        status.storageFull ? storageCode : troubles.shownCode
    }

    /// What CloudKit said of it, the same way.
    private var errorMessageShown: String? {
        status.storageFull ? storageMessage : troubles.shownMessage
    }

    /// Keeps one try of the app's own scheduled while the page shows a
    /// problem a pass can end, and none otherwise: after 30 seconds, then
    /// longer each time, up to every 5 minutes (``SyncTroubleState/nextRetry()``).
    private func planTroubleRetry() {
        guard engine != nil, !forgotten, troubles.wantsRetry else {
            cancelTroubleRetry()
            return
        }
        guard troubleRetry == nil, let wait = troubles.nextRetry() else { return }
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
        // Cancelled or replaced while it woke: the current try stays planned.
        guard number == troubleRetryNumber else { return }
        troubleRetry = nil
        guard engine != nil, !forgotten, troubles.wantsRetry else { return }
        MomentsLog.notice(.sharing, "sync-trouble-retry")
        onTroubleRetry?()
        // The next try is planned at once: this one may end with iCloud
        // answering nothing and nothing failing.
        planTroubleRetry()
    }

    private func publish() {
        status.pendingCount = coordinator.pending.count
        status.pendingMemoryIDs = Set(
            coordinator.pending.keys(for: .save).filter { $0.type == .memory }.map(\.id)
        )
        status.trouble = troubles.shown
        status.lastErrorCode = errorCodeShown
        status.lastErrorMessage = errorMessageShown
        planTroubleRetry()
        let needsUpdate = formats?.needsUpdate ?? false
        if needsUpdate != status.needsUpdate {
            status.needsUpdate = needsUpdate
            if needsUpdate { MomentsLog.notice(.sharing, "sync-format-needs-update", count: formats?.zoneFormat) }
        }
        onStatus?(status)
    }
}
