// high-risk: sharing: the sync engines' saved state
import Foundation

/// Which CloudKit database an engine talks to. The owner syncs the private
/// database (where the shared zone lives); the partner syncs the shared one.
public enum SyncDatabaseScope: String, Sendable, Codable, CaseIterable {
    case privateDatabase = "private"
    case sharedDatabase = "shared"
}

/// Everything the sync layer must remember between launches, kept in one
/// folder per iCloud account under the library's `Sync` folder
/// (``accountFolder(root:accountID:)``), beside this device's own ID file
/// (``deviceIdentityFile(root:)``, never backed up or touched by a restore):
///
/// - `settings.json`: the ``SharingScope``, which side of the share this
///   account is on, and the partner's account.
/// - `<role>/` (``engineFolder(accountFolder:role:)``): the sync engine's own
///   store, with
///   - `engine-<scope>.state`: the engine's opaque state (`CKSyncEngine.State.Serialization`).
///   - `pending.json`: the ``SyncPendingQueue``.
///   - `bases/<shard>.json`: the last server version of each record, for
///     three-way merges. 256 shard files, so saving a batch rewrites only the
///     shards it touched even with 50,000 photos.
///   - `names.json`: the IDs behind hashed record names.
///   - `devices.json`: the zone's device list and sync format
///     (``SyncDeviceRegistry``, at ``deviceListFile``).
///   - `zone-pending-deletion.json`: while the owner asked iCloud to delete
///     the shared zone and has not yet heard that it succeeded
///     (``isZonePendingDeletion``).
///   - `restored-from-backup.json`, while the engine catches up after the
///     library was restored from a backup (``forgetProgressAfterRestore(root:restoredAt:)``),
///     with `restored-keys.json`, which records of the share the restored
///     library held (``loadRestoredKeys()``), `taken-out.json`, what left
///     this Mac with what the zone took out meanwhile
///     (``loadTakenOutSinceRestore()``), `deleted-here.json`, what was
///     deleted here while what it hangs off was here
///     (``loadDeletedHereSinceRestore()``), and
///     `restored-copies.json`, the restored copies of records changed since
///     then (``loadRestoredCopies()``).
///
/// Every write goes to a temporary file first and is then renamed into
/// place, so a crash leaves the old file or the new one, never half of one.
public final class SyncStateStore {
    /// Which side of the share this account is on.
    public enum Role: String, Equatable, Sendable, Codable {
        /// Made the share; syncs the private database.
        case owner
        /// Accepted the other person's share; syncs the shared database.
        case participant
    }

    public struct Settings: Equatable, Sendable, Codable {
        public var scope: SharingScope
        public var partnerAccountID: String?
        public var zoneName: String
        public var role: Role?
        /// The zone owner's record name, which the participant needs to
        /// address the zone in the shared database.
        public var zoneOwnerName: String?
        /// On the owner's Mac: when the share now in place was made, by the
        /// server's clock. What the partner wrote since reached his Mac
        /// through this share's zone; what she wrote before may be left
        /// from an earlier one. Nil until the owner's Mac has read the share
        /// (settings saved before this was kept).
        public var sharingSince: Date?

        public init(
            scope: SharingScope = .selectedTrips([]),
            partnerAccountID: String? = nil,
            zoneName: String = SyncStateStore.defaultZoneName,
            role: Role? = nil,
            zoneOwnerName: String? = nil,
            sharingSince: Date? = nil
        ) {
            self.scope = scope
            self.partnerAccountID = partnerAccountID
            self.zoneName = zoneName
            self.role = role
            self.zoneOwnerName = zoneOwnerName
            self.sharingSince = sharingSince
        }
    }

    /// The last server version of a record plus the server's own bookkeeping
    /// for it (CloudKit's archived system fields, which carry the change tag
    /// the next save must quote).
    public struct BaseEntry: Equatable, Sendable, Codable {
        public var record: SyncRecord
        public var recordName: String
        public var systemFields: Data?

        public init(record: SyncRecord, recordName: String, systemFields: Data?) {
            self.record = record
            self.recordName = recordName
            self.systemFields = systemFields
        }
    }

    public static let defaultZoneName = "moments-shared"
    public static let ownZoneName = "moments-own"
    public static let ownPreviewsZoneName = "moments-own-previews"
    public static let circleZonePrefix = "moments-circle-"
    public static let shardCount = 256

    /// Builds the CloudKit custom zone name for a daily sharing circle.
    public static func circleZoneName(for circleID: String) -> String {
        circleZonePrefix + circleID
    }

    public let folder: URL
    private let fileManager = FileManager.default
    private var shards: [Int: [String: BaseEntry]] = [:]
    private var names: [String: SyncRecordKey]?
    private var namesDirty = false
    private var dirtyShards = Set<Int>()
    /// Where this engine is after a restore, once read.
    private var restoreStage: RestoreStage?
    /// When the library was restored, read with ``restoreStage``.
    private var restoredAtValue: Date?

    private enum RestoreStage {
        case none
        /// ``isCatchingUpAfterRestore``
        case catchingUp
        /// ``isConfirmingShareAfterRestore``
        case confirmingShare
    }

    /// `folder` should be account-specific, so signing in with another
    /// iCloud account never reuses this account's state.
    public init(folder: URL) throws {
        TestDataIsolationGuard.assertSafeFileURL(folder, purpose: "SyncStateStore")
        self.folder = folder
        // A forget after a restore that stopped partway is finished before
        // anything reads what it left (``forgetProgressAfterRestore(root:restoredAt:fileManager:)``).
        try Self.finishForgetting(in: folder, fileManager: fileManager)
        try fileManager.createDirectory(at: folder.appendingPathComponent("bases", isDirectory: true), withIntermediateDirectories: true)
    }

    /// The folder for one account inside a root folder. The account ID is
    /// hashed so it never appears in a path.
    public static func accountFolder(root: URL, accountID: String) -> URL {
        root.appendingPathComponent("account-" + SyncDigest.hex(accountID), isDirectory: true)
    }

    /// Where this device's sync ID lives, in the sync root beside the account
    /// folders (``SyncDeviceIdentity``). Never backed up and never touched by
    /// a restore, so each Mac or iPhone keeps its own ID.
    public static func deviceIdentityFile(root: URL) -> URL {
        root.appendingPathComponent("device-id")
    }

    /// Where the sync engine for one side of the share keeps its state,
    /// inside an account folder.
    public static func engineFolder(accountFolder: URL, role: Role) -> URL {
        accountFolder.appendingPathComponent(role.rawValue, isDirectory: true)
    }

    /// Where the sync engine for a given space keeps its state inside an
    /// account folder: `<account>/owner` or `<account>/participant` for
    /// `.shared`, `<account>/own` for `.own`, `<account>/own-previews` for
    /// `.ownPreviews`.
    public static func engineFolder(accountFolder: URL, space: SyncSpace, role: Role? = nil) -> URL {
        switch space {
        case .shared:
            if let role { return engineFolder(accountFolder: accountFolder, role: role) }
            return accountFolder.appendingPathComponent("shared", isDirectory: true)
        case .own:
            return accountFolder.appendingPathComponent("own", isDirectory: true)
        case .ownPreviews:
            return accountFolder.appendingPathComponent("own-previews", isDirectory: true)
        case .circle:
            return accountFolder.appendingPathComponent("circles", isDirectory: true)
        }
    }

    /// Where the sync engine for one circle keeps its state inside an account
    /// folder, hashed by `circleID` so user-supplied IDs stay opaque on disk.
    public static func circleEngineFolder(accountFolder: URL, circleID: String) -> URL {
        accountFolder
            .appendingPathComponent("circles", isDirectory: true)
            .appendingPathComponent("circle-" + SyncDigest.hex(circleID), isDirectory: true)
    }

    private static let settingsFileName = "settings.json"
    private static let restoredFileName = "restored-from-backup.json"
    private static let restoredCopiesFileName = "restored-copies.json"
    private static let restoredKeysFileName = "restored-keys.json"
    private static let takenOutFileName = "taken-out.json"
    private static let deletedHereFileName = "deleted-here.json"
    private static let zonePendingDeletionFileName = "zone-pending-deletion.json"
    private static let heldBackFileName = "held-back.json"

    private struct ZoneDeletionMark: Codable {
        var pending = true
    }

    private struct RestoreMark: Codable {
        var restoredAt: Date
        /// Set once everything else in the engine's folder is gone. Written
        /// unset first, so a forget that stops partway leaves a mark that
        /// says so, and is finished the next time the folder is opened.
        var forgotten: Bool
        /// Set once the engine has caught up, on the partner's Mac, where
        /// the share is still to be confirmed.
        var caughtUp: Bool?
    }

    /// After the library under `root`'s parent was restored from a backup.
    /// What every account here last synced describes the library that was
    /// replaced: kept beside an older library, the next sync would read
    /// records made after the backup as deleted here and delete them for the
    /// other person too. So the engine's state, the server versions, the
    /// record names and the changes waiting to be sent (changes to the
    /// replaced library, worked out again from the restored one) are
    /// forgotten. The sharing settings stay: whether this Mac shares, as
    /// which side, which trips, and with whom. An account that shares is
    /// marked, so its engine fetches the whole zone again, merges it with
    /// the restored library and catches up before it sends anything the zone
    /// has not shown it or takes anything out of the zone
    /// (``isCatchingUpAfterRestore``).
    ///
    /// The mark goes in first: whatever stops this partway, nothing it left
    /// is read as this Mac's progress (``init(folder:)`` finishes the job).
    /// A missing root is a Mac that never shared; anything that cannot be
    /// read or removed throws, and the restore must not go ahead.
    public static func forgetProgressAfterRestore(root: URL, restoredAt: Date, fileManager: FileManager = .default) throws {
        guard fileManager.fileExists(atPath: root.path) else { return }
        for name in try fileManager.contentsOfDirectory(atPath: root.path).sorted() where name.hasPrefix("account-") {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            // Unreadable settings count as no sharing, as the app reads them.
            let settings = (try? Data(contentsOf: folder.appendingPathComponent(settingsFileName)))
                .flatMap { try? decoder.decode(Settings.self, from: $0) }
            var keptFolders: Set<String> = [settingsFileName]
            var engines: [URL] = []
            if let sharedEngine = settings?.role.map({ engineFolder(accountFolder: folder, role: $0) }) {
                engines.append(sharedEngine)
                keptFolders.insert(sharedEngine.lastPathComponent)
            }
            let ownEngine = engineFolder(accountFolder: folder, space: .own)
            if fileManager.fileExists(atPath: ownEngine.path) {
                engines.append(ownEngine)
                keptFolders.insert(ownEngine.lastPathComponent)
            }
            for engine in engines {
                try fileManager.createDirectory(at: engine, withIntermediateDirectories: true)
                try writeMark(RestoreMark(restoredAt: restoredAt, forgotten: false), in: engine)
            }
            for item in try fileManager.contentsOfDirectory(atPath: folder.path).sorted()
            where !keptFolders.contains(item) {
                try fileManager.removeItem(at: folder.appendingPathComponent(item))
            }
            for engine in engines { try finishForgetting(in: engine, fileManager: fileManager) }
        }
    }

    /// Removes everything in an engine's folder but an unfinished restore
    /// mark, the engine's state first, so it never starts from where the
    /// replaced library had got to, then marks the forget as done. Nothing
    /// to do without such a mark. A mark that cannot be read counts as
    /// unfinished.
    private static func finishForgetting(in folder: URL, fileManager: FileManager) throws {
        let markURL = folder.appendingPathComponent(restoredFileName)
        guard fileManager.fileExists(atPath: markURL.path) else { return }
        let mark = (try? Data(contentsOf: markURL)).flatMap { try? decoder.decode(RestoreMark.self, from: $0) }
        if mark?.forgotten == true { return }
        let items = try fileManager.contentsOfDirectory(atPath: folder.path).filter { $0 != restoredFileName }.sorted()
        let engineStates = items.filter { $0.hasPrefix("engine-") }
        for item in engineStates + items.filter({ !$0.hasPrefix("engine-") }) {
            try fileManager.removeItem(at: folder.appendingPathComponent(item))
        }
        try writeMark(RestoreMark(restoredAt: mark?.restoredAt ?? Date(), forgotten: true), in: folder)
    }

    private static func writeMark(_ mark: RestoreMark, in folder: URL) throws {
        try encoder.encode(mark).write(to: folder.appendingPathComponent(restoredFileName), options: .atomic)
    }

    /// The library was restored from a backup and this engine has not caught
    /// up since: it has not yet fetched the whole zone and let go of what the
    /// other person took out of it meanwhile
    /// (``SyncCoordinator/finishCatchingUpAfterRestore(localRecords:sharedKeys:saveLibrary:)``).
    /// Read once: the sync layer asks for every record it fetches. A mark
    /// that cannot be read counts as catching up.
    public var isCatchingUpAfterRestore: Bool {
        stageAfterRestore == .catchingUp
    }

    /// The partner's Mac has caught up after a restore, and has not yet
    /// heard whether the share is still there: an engine that starts from
    /// nothing is never told that the owner stopped sharing meanwhile (a
    /// zone that is gone is simply not listed). Asked again until there is
    /// an answer (``finishConfirmingShareAfterRestore()``).
    public var isConfirmingShareAfterRestore: Bool {
        stageAfterRestore == .confirmingShare
    }

    /// When the library was restored, while this engine catches up or
    /// confirms the share after it. Nil otherwise, or when the mark cannot
    /// be read.
    public var restoredAt: Date? {
        _ = stageAfterRestore
        return restoredAtValue
    }

    private var stageAfterRestore: RestoreStage {
        if let restoreStage { return restoreStage }
        let url = folder.appendingPathComponent(Self.restoredFileName)
        let stage: RestoreStage
        if !fileManager.fileExists(atPath: url.path) {
            stage = .none
        } else if let mark = (try? Data(contentsOf: url)).flatMap({ try? Self.decoder.decode(RestoreMark.self, from: $0) }) {
            stage = mark.caughtUp == true ? .confirmingShare : .catchingUp
            restoredAtValue = mark.restoredAt
        } else {
            stage = .catchingUp
        }
        restoreStage = stage
        return stage
    }

    /// Catching up after the restore is done. On the partner's Mac
    /// (`confirmingShare`) the share is still to be confirmed.
    public func finishCatchingUpAfterRestore(confirmingShare: Bool = false) throws {
        let url = folder.appendingPathComponent(Self.restoredFileName)
        try removeIfPresent(folder.appendingPathComponent(Self.restoredCopiesFileName))
        try removeIfPresent(folder.appendingPathComponent(Self.restoredKeysFileName))
        try removeIfPresent(folder.appendingPathComponent(Self.takenOutFileName))
        try removeIfPresent(folder.appendingPathComponent(Self.deletedHereFileName))
        if confirmingShare {
            let mark = (try? Data(contentsOf: url)).flatMap { try? Self.decoder.decode(RestoreMark.self, from: $0) }
            try Self.writeMark(RestoreMark(restoredAt: mark?.restoredAt ?? Date(), forgotten: true, caughtUp: true), in: folder)
            restoreStage = .confirmingShare
        } else {
            try removeIfPresent(url)
            restoreStage = RestoreStage.none
            restoredAtValue = nil
        }
    }

    /// The share is still there after the restore.
    public func finishConfirmingShareAfterRestore() throws {
        try removeIfPresent(folder.appendingPathComponent(Self.restoredFileName))
        restoreStage = RestoreStage.none
        restoredAtValue = nil
    }

    /// While catching up after a restore: the restored library's copies of
    /// records changed here since, for merging the changes with the zone's
    /// copies when those come (``SyncCoordinator``). Gone with the catch-up.
    public func loadRestoredCopies() -> [SyncRecord] {
        load([SyncRecord].self, from: Self.restoredCopiesFileName) ?? []
    }

    public func saveRestoredCopies(_ copies: [SyncRecord]) throws {
        if copies.isEmpty {
            try removeIfPresent(folder.appendingPathComponent(Self.restoredCopiesFileName))
        } else {
            try save(copies, to: Self.restoredCopiesFileName)
        }
    }

    /// While catching up after a restore: the records of the share the
    /// restored library held that the zone had not shown this Mac yet, as
    /// the sync layer first saw them (``SyncCoordinator``). One of them gone
    /// from here when its zone copy comes was deleted here since. Nil
    /// before they are saved. Gone with the catch-up.
    public func loadRestoredKeys() -> Set<SyncRecordKey>? {
        load([SyncRecordKey].self, from: Self.restoredKeysFileName).map { Set($0) }
    }

    public func saveRestoredKeys(_ keys: Set<SyncRecordKey>) throws {
        try save(keys.sorted(), to: Self.restoredKeysFileName)
    }

    /// While catching up after a restore: what left this Mac when the zone
    /// took records out since the restore (their deletion came, and the
    /// app deleted them here with what goes with them), and has not been
    /// put back here since. None of it was deleted here
    /// (``SyncCoordinator``). Saved before the library goes without it, and
    /// that one came back only once the library holds it. Gone with the
    /// catch-up.
    public func loadTakenOutSinceRestore() -> Set<SyncRecordKey> {
        load([SyncRecordKey].self, from: Self.takenOutFileName).map { Set($0) } ?? []
    }

    public func saveTakenOutSinceRestore(_ keys: Set<SyncRecordKey>) throws {
        try save(keys.sorted(), to: Self.takenOutFileName)
    }

    /// While catching up after a restore: the records deleted here while
    /// what they hang off was here, as a reconcile found them. Their deletes go out once the catch-up is done, even when the
    /// zone has taken out what they hung off since (``SyncCoordinator``).
    /// Gone with the catch-up.
    public func loadDeletedHereSinceRestore() -> Set<SyncRecordKey> {
        load([SyncRecordKey].self, from: Self.deletedHereFileName).map { Set($0) } ?? []
    }

    public func saveDeletedHereSinceRestore(_ keys: Set<SyncRecordKey>) throws {
        try save(keys.sorted(), to: Self.deletedHereFileName)
    }

    /// What the saved sync settings under `root` say about sharing on this
    /// Mac, for every account that has sync state there. Read only: nothing
    /// is created, and a missing or unreadable folder counts as no sharing.
    /// Lets code that runs before iCloud answers (regrouping trips at launch)
    /// leave shared trips alone.
    public struct SharingOnThisMac: Equatable, Sendable {
        /// Trips this Mac shares as the owner.
        public var ownerTripIDs: Set<String> = []
        /// The owner shares the whole library.
        public var ownerSharesEverything = false
        /// This Mac has joined the other person's share, so trips arrive
        /// here, sometimes before their photos.
        public var receivesShares = false

        public init(ownerTripIDs: Set<String> = [], ownerSharesEverything: Bool = false, receivesShares: Bool = false) {
            self.ownerTripIDs = ownerTripIDs
            self.ownerSharesEverything = ownerSharesEverything
            self.receivesShares = receivesShares
        }
    }

    public static func sharingOnThisMac(root: URL, fileManager: FileManager = .default) -> SharingOnThisMac {
        var found = SharingOnThisMac()
        guard let folders = try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return found }
        for folder in folders where folder.lastPathComponent.hasPrefix("account-") {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("settings.json")),
                  let settings = try? decoder.decode(Settings.self, from: data) else { continue }
            switch settings.role {
            case .owner?:
                switch settings.scope {
                case .wholeLibrary: found.ownerSharesEverything = true
                case .selectedTrips(let ids): found.ownerTripIDs.formUnion(ids)
                }
            case .participant?:
                found.receivesShares = true
            case nil:
                break
            }
        }
        return found
    }

    // MARK: Engine state

    public func engineState(for scope: SyncDatabaseScope) -> Data? {
        try? Data(contentsOf: engineURL(scope))
    }

    public func saveEngineState(_ data: Data, for scope: SyncDatabaseScope) throws {
        try writeAtomically(data, to: engineURL(scope))
    }

    public func clearEngineState(for scope: SyncDatabaseScope) throws {
        try removeIfPresent(engineURL(scope))
    }

    /// Where the zone's ``SyncDeviceRegistry`` keeps its file. A restore
    /// forgets it with the rest: the engine then fetches the zone from its
    /// start, which brings the device list back.
    public var deviceListFile: URL {
        folder.appendingPathComponent("devices.json")
    }

    /// Whether the owner asked iCloud to delete the shared zone and has not
    /// yet heard that it succeeded. Kept on disk across launches so a lost
    /// delete response never lets the engine recreate the deleted zone.
    public var isZonePendingDeletion: Bool {
        fileManager.fileExists(atPath: folder.appendingPathComponent(Self.zonePendingDeletionFileName).path)
    }

    public func setZonePendingDeletion(_ pending: Bool) throws {
        let url = folder.appendingPathComponent(Self.zonePendingDeletionFileName)
        if pending {
            try save(ZoneDeletionMark(), to: Self.zonePendingDeletionFileName)
        } else {
            try removeIfPresent(url)
        }
    }

    private func engineURL(_ scope: SyncDatabaseScope) -> URL {
        folder.appendingPathComponent("engine-\(scope.rawValue).state")
    }

    // MARK: Pending changes and settings

    public func loadPending() -> SyncPendingQueue {
        load(SyncPendingQueue.self, from: "pending.json") ?? SyncPendingQueue()
    }

    public func savePending(_ queue: SyncPendingQueue) throws {
        try save(queue, to: "pending.json")
    }

    /// Keys dropped by this zone while another zone on this device still holds
    /// them, persisted across relaunches so a Mac pass never re-uploads them.
    public func loadHeldBackKeys() -> Set<SyncRecordKey> {
        load([SyncRecordKey].self, from: Self.heldBackFileName).map { Set($0) } ?? []
    }

    public func saveHeldBackKeys(_ keys: Set<SyncRecordKey>) throws {
        if keys.isEmpty {
            try removeIfPresent(folder.appendingPathComponent(Self.heldBackFileName))
        } else {
            try save(keys.sorted(), to: Self.heldBackFileName)
        }
    }

    public func loadSettings() -> Settings {
        load(Settings.self, from: "settings.json") ?? Settings()
    }

    /// The sharing settings of the account this store belongs to. They live
    /// in the account folder; a store on one of its engine folders
    /// (``engineFolder(accountFolder:role:)``), as the sync engine's is,
    /// reads them there. Any other store reads its own (``loadSettings()``).
    public func loadAccountSettings() -> Settings {
        let account = folder.deletingLastPathComponent()
        let folderName = folder.lastPathComponent
        let isEngineSubfolder = Role(rawValue: folderName) != nil
            || folderName == "own"
            || folderName == "own-previews"
            || folderName == "shared"
        guard isEngineSubfolder,
              account.lastPathComponent.hasPrefix("account-") else { return loadSettings() }
        guard let data = try? Data(contentsOf: account.appendingPathComponent(Self.settingsFileName)),
              let settings = try? Self.decoder.decode(Settings.self, from: data) else { return Settings() }
        return settings
    }

    public func saveSettings(_ settings: Settings) throws {
        try save(settings, to: "settings.json")
    }

    // MARK: Server versions (merge bases)

    public func base(for key: SyncRecordKey) -> SyncRecord? {
        baseEntry(for: key)?.record
    }

    public func baseEntry(for key: SyncRecordKey) -> BaseEntry? {
        shard(Self.shardIndex(key))[Self.storageKey(key)]
    }

    public func setBase(_ record: SyncRecord, recordName: String, systemFields: Data?) {
        let index = Self.shardIndex(record.key)
        var contents = shard(index)
        contents[Self.storageKey(record.key)] = BaseEntry(record: record, recordName: recordName, systemFields: systemFields)
        shards[index] = contents
        dirtyShards.insert(index)
        if SyncRecordName.isHashed(recordName) || OwnZoneRecordName.isKeyed(recordName) {
            var map = loadNames()
            if map[Self.nameKey(record.type, recordName)] != record.key {
                map[Self.nameKey(record.type, recordName)] = record.key
                names = map
                namesDirty = true
            }
        }
    }

    public func removeBase(_ key: SyncRecordKey) {
        let index = Self.shardIndex(key)
        var contents = shard(index)
        guard let removed = contents.removeValue(forKey: Self.storageKey(key)) else { return }
        shards[index] = contents
        dirtyShards.insert(index)
        if SyncRecordName.isHashed(removed.recordName) || OwnZoneRecordName.isKeyed(removed.recordName) {
            var map = loadNames()
            map[Self.nameKey(key.type, removed.recordName)] = nil
            names = map
            namesDirty = true
        }
    }

    /// Every record this account has a server version of. Loads all shards
    /// once; later calls use the cached shards.
    public func allBaseKeys() -> [SyncRecordKey] {
        var keys: [SyncRecordKey] = []
        for index in 0..<Self.shardCount {
            keys.append(contentsOf: shard(index).values.map(\.record.key))
        }
        return keys
    }

    /// The local key behind a record name made from an unsafe ID. A deletion
    /// from the server only names the record, so the mapping is remembered.
    public func key(type: SyncRecordType, hashedRecordName: String) -> SyncRecordKey? {
        loadNames()[Self.nameKey(type, hashedRecordName)]
    }

    private func loadNames() -> [String: SyncRecordKey] {
        if let names { return names }
        let loaded = load([String: SyncRecordKey].self, from: "names.json") ?? [:]
        names = loaded
        return loaded
    }

    private static func nameKey(_ type: SyncRecordType, _ recordName: String) -> String {
        type.rawValue + "/" + recordName
    }

    /// Writes the shards changed since the last flush. Call it before saving
    /// the engine state that acknowledges the same fetch.
    public func flushBases() throws {
        for index in dirtyShards.sorted() {
            let data = try Self.encoder.encode(shards[index] ?? [:])
            try writeAtomically(data, to: shardURL(index))
        }
        dirtyShards.removeAll()
        if namesDirty, let names {
            try save(names, to: "names.json")
            namesDirty = false
        }
    }

    /// Forget everything this account synced. Local photos and memories are
    /// not touched; they live in the app's own store.
    public func reset() throws {
        shards.removeAll()
        dirtyShards.removeAll()
        names = nil
        namesDirty = false
        restoreStage = RestoreStage.none
        restoredAtValue = nil
        if fileManager.fileExists(atPath: folder.path) {
            try fileManager.removeItem(at: folder)
        }
        try fileManager.createDirectory(at: folder.appendingPathComponent("bases", isDirectory: true), withIntermediateDirectories: true)
    }

    static func shardIndex(_ key: SyncRecordKey) -> Int {
        Int(SyncDigest.value(storageKey(key)) % UInt64(shardCount))
    }

    static func storageKey(_ key: SyncRecordKey) -> String {
        key.type.rawValue + "/" + key.id
    }

    private func shard(_ index: Int) -> [String: BaseEntry] {
        if let loaded = shards[index] { return loaded }
        let contents = (try? Data(contentsOf: shardURL(index)))
            .flatMap { try? Self.decoder.decode([String: BaseEntry].self, from: $0) } ?? [:]
        shards[index] = contents
        return contents
    }

    private func shardURL(_ index: Int) -> URL {
        folder.appendingPathComponent("bases", isDirectory: true)
            .appendingPathComponent((index < 16 ? "0" : "") + String(index, radix: 16) + ".json")
    }

    // MARK: Files

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.dataEncodingStrategy = .base64
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        decoder.dataDecodingStrategy = .base64
        return decoder
    }()

    private func load<T: Decodable>(_ type: T.Type, from name: String) -> T? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)) else { return nil }
        return try? Self.decoder.decode(type, from: data)
    }

    private func save<T: Encodable>(_ value: T, to name: String) throws {
        try writeAtomically(try Self.encoder.encode(value), to: folder.appendingPathComponent(name))
    }

    private func writeAtomically(_ data: Data, to url: URL) throws {
        // `.atomic` writes a temporary file and renames it into place.
        try data.write(to: url, options: .atomic)
    }

    private func removeIfPresent(_ url: URL) throws {
        if fileManager.fileExists(atPath: url.path) {
            try fileManager.removeItem(at: url)
        }
    }
}
