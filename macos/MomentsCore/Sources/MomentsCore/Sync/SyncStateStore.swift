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
/// - `share-history.json`: the ``ShareHistory`` as this device saw it.
/// - `<role>/` (``engineFolder(accountFolder:role:)``): the sync engine's own
///   store, with
///   - `engine-<scope>.state`: the engine's opaque state (`CKSyncEngine.State.Serialization`).
///   - `pending.json`: the ``SyncPendingQueue``.
///   - `bases/<shard>.json`: the last server version of each record, for
///     three-way merges. 256 shard files, so saving a batch rewrites only the
///     shards it touched even with 50,000 photos.
///   - `bases/changes.journal`: the versions changed since, until there are
///     enough of them to be worth rewriting shards (``SyncBaseJournal``).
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
///   - `own-library-read`, in the own zone's folder: that zone was read to its
///     end (``OwnLibrary``).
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
        /// On the owner's devices: the share's participants who have joined,
        /// so that one who leaves is known from one who has not joined yet.
        /// Nil in settings saved before this was kept.
        public var joinedParticipantIDs: [String]?
        /// The share ended, but what it brought could not be removed from this
        /// device yet, so that is still to be done. Nil otherwise.
        public var receivedStays: Bool?

        public init(
            scope: SharingScope = .selectedTrips([]),
            partnerAccountID: String? = nil,
            zoneName: String = SyncStateStore.defaultZoneName,
            role: Role? = nil,
            zoneOwnerName: String? = nil,
            sharingSince: Date? = nil,
            joinedParticipantIDs: [String]? = nil,
            receivedStays: Bool? = nil
        ) {
            self.scope = scope
            self.partnerAccountID = partnerAccountID
            self.zoneName = zoneName
            self.role = role
            self.zoneOwnerName = zoneOwnerName
            self.sharingSince = sharingSince
            self.joinedParticipantIDs = joinedParticipantIDs
            self.receivedStays = receivedStays
        }
    }

    /// The last server version of a record plus the server's own bookkeeping
    /// for it (CloudKit's archived system fields, which carry the change tag
    /// the next save must quote).
    public struct BaseEntry: Equatable, Sendable, Codable {
        public var record: SyncRecord
        public var recordName: String
        public var systemFields: Data?
        public var recordChangeTag: String?

        public init(record: SyncRecord, recordName: String, systemFields: Data?, recordChangeTag: String? = nil) {
            self.record = record
            self.recordName = recordName
            self.systemFields = systemFields
            self.recordChangeTag = recordChangeTag
        }
    }

    public static let defaultZoneName = "moments-shared"
    public static let ownZoneName = "moments-own"
    public static let ownPreviewsZoneName = "moments-own-previews"
    public static let circleZonePrefix = "moments-circle-"
    public static let shardCount = 256
    #if os(iOS)
    public static let defaultMaxResidentShards = 16
    #else
    public static let defaultMaxResidentShards = 32
    #endif
    /// How large the journal grows before it goes into the shards. It is also
    /// kept in memory. 0: no journal, every flush writes the shards.
    public static let defaultJournalLimit = 4 << 20

    /// Builds the CloudKit custom zone name for a daily sharing circle.
    public static func circleZoneName(for circleID: String) -> String {
        circleZonePrefix + circleID
    }

    public let folder: URL
    public let scaleEnabled: Bool
    public let maxResidentShards: Int
    private let fileManager = FileManager.default
    /// What the file of drops holds (``Dropped``).
    private(set) var droppedOnDisk = Dropped()
    private var baseLRU = ShardLRU<[String: BaseEntry]>()
    private var baseIndex: [SyncRecordKey: BaseMeta]?
    private var nonLocalMediaCount = 0
    private var names: [String: SyncRecordKey]?
    private var namesDirty = false
    private var rollbackMergeComplete = false
    private var nameLRU = ShardLRU<[String: SyncRecordKey]>()
    private var dirtyNameShards = Set<Int>()
    private var deferredNameUpdates: [Int: [String: SyncRecordKey?]] = [:]
    private var legacyNamesFallback: [String: SyncRecordKey]?
    private var legacyNamesChecked = false
    private var dirtyShards = Set<Int>()
    /// The versions changed since the last flush.
    private var dirtyKeys = Set<SyncRecordKey>()
    private var journal: SyncBaseJournal
    private let journalLimit: Int
    /// The length at which the journal goes into the shards.
    private var foldsAt: Int
    /// Name mappings the journal (or nothing yet) holds and `names/` does not.
    private var unfoldedNames: [Int: [String: SyncRecordKey?]] = [:]
    /// Name shards that were unreadable and have to be written again.
    private var damagedNameShards = Set<Int>()
    /// ``lastChangeOfBases()`` when this store last read or wrote there.
    private var basesChangedAt: Date?
    /// What is in memory does not have all that another store wrote yet.
    private var isBehindJournal = false
    /// Shard files that were there but could not be read when looked up.
    private var unreadShards = Set<Int>()
    /// Folders written to while the shards are, still to be put on disk.
    private var writtenFolders: Set<URL>?
    /// Where this engine is after a restore, once read.
    private var restoreStage: RestoreStage?
    /// When the library was restored, read with ``restoreStage``.
    private var restoredAtValue: Date?
    var beforeWriteMigratedNameShard: ((Int) throws -> Void)?
    var beforeReadFile: ((URL) throws -> Void)?
    var beforeWriteFile: ((URL) throws -> Void)?
    var beforeRemoveFile: ((URL) throws -> Void)?
    /// Privacy-safe diagnostic hook (event name + count only, never record contents or paths).
    public var onDiagnosticEvent: ((DiagnosticEvent) -> Void)?
    private(set) var baseShardDiskLoads = 0
    private(set) var bytesWrittenToBases = 0
    private(set) var bytesWrittenToNames = 0
    private(set) var bytesWrittenToPending = 0
    var residentBaseShardCount: Int { baseLRU.entries.count }
    var residentNameShardCount: Int { nameLRU.entries.count }
    var hasLegacyNamesFallback: Bool { legacyNamesFallback != nil }

    private struct BaseMeta {
        var recordName: String
        var recordChangeTag: String?
        var comparableDigest: UInt64
        var isNonLocalMedia: Bool
    }

    private struct ShardLRU<Value> {
        var entries: [Int: Value] = [:]
        private var order: [Int] = []

        mutating func set(_ index: Int, value: Value) {
            entries[index] = value
            touch(index)
        }

        mutating func touch(_ index: Int) {
            if order.last == index { return }
            if let pos = order.firstIndex(of: index) { order.remove(at: pos) }
            order.append(index)
        }

        mutating func evict(limit: Int, pinned: Set<Int>) {
            guard order.count > limit else { return }
            var remaining = order.count
            order.removeAll { index in
                guard remaining > limit, !pinned.contains(index) else { return false }
                entries.removeValue(forKey: index)
                remaining -= 1
                return true
            }
        }

        mutating func removeAll() { entries.removeAll(); order.removeAll() }
    }

    private enum RestoreStage {
        case none
        /// ``isCatchingUpAfterRestore``
        case catchingUp
        case rebuildingEmptyLibrary
        /// ``isConfirmingShareAfterRestore``
        case confirmingShare
    }

    /// `folder` should be account-specific, so signing in with another
    /// iCloud account never reuses this account's state.
    public init(
        folder: URL,
        scaleEnabled: Bool = SyncScaleFlag.isEnabled,
        maxResidentShards: Int = SyncStateStore.defaultMaxResidentShards,
        journalLimit: Int = SyncStateStore.defaultJournalLimit
    ) throws {
        TestDataIsolationGuard.assertSafeFileURL(folder, purpose: "SyncStateStore")
        self.folder = folder
        self.scaleEnabled = scaleEnabled
        self.maxResidentShards = max(1, maxResidentShards)
        self.journalLimit = journalLimit
        foldsAt = journalLimit
        // A forget after a restore that stopped partway is finished before
        // anything reads what it left (``forgetProgressAfterRestore(root:restoredAt:fileManager:)``).
        try Self.finishForgetting(in: folder, fileManager: fileManager)
        let bases: URL = folder.appendingPathComponent("bases", isDirectory: true)
        try fileManager.createDirectory(at: bases, withIntermediateDirectories: true)
        journal = try SyncBaseJournal(folder: bases)
        noteNamesInJournal()
        // Older lines still say what was changed or removed since, so they
        // don't outlive the next start.
        if journal.length > 0 { foldsAt = 0 }
        basesChangedAt = lastChangeOfBases()
    }

    private func noteNamesInJournal() {
        for (key, name) in journal.recordNames {
            let lookupKey: String = Self.nameKey(key.type, name)
            unfoldedNames[Self.nameShardIndex(lookupKey), default: [:]][lookupKey] = key
        }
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
    private static let shareHistoryFileName = "share-history.json"
    private static let shareHostsFileName = "share-hosts.json"
    private static let restoredFileName = "restored-from-backup.json"
    private static let restoredCopiesFileName = "restored-copies.json"
    private static let restoredKeysFileName = "restored-keys.json"
    private static let takenOutFileName = "taken-out.json"
    private static let deletedHereFileName = "deleted-here.json"
    private static let zonePendingDeletionFileName = "zone-pending-deletion.json"
    private static let heldBackFileName = "held-back.json"
    private static let droppedFileName = "dropped.json"
    private static let keptWordsFileName = "kept-words.json"
    private static let sameFileFileName = "same-file-as-theirs.json"
    private static let authorizedZoneRemovalsFileName = "authorized-zone-removals.json"
    private static let firstSavesFileName = "first-saves.json"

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
        /// Corruption recovery starts empty. Even changes to already
        /// fetched records must wait for the rest of the zone.
        var rebuildingEmptyLibrary: Bool?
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
    public static func forgetProgressAfterRestore(
        root: URL, restoredAt: Date, rebuildingEmptyLibrary: Bool = false, fileManager: FileManager = .default,
        indexedCircleIDs: (URL) -> [String] = { _ in [] }
    ) throws {
        guard fileManager.fileExists(atPath: root.path) else { return }
        for name in try fileManager.contentsOfDirectory(atPath: root.path).sorted() where name.hasPrefix("account-") {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            // Unreadable settings count as no sharing, as the app reads them.
            let settings = (try? Data(contentsOf: folder.appendingPathComponent(settingsFileName)))
                .flatMap { try? decoder.decode(Settings.self, from: $0) }
            var keptFolders: Set<String> = [settingsFileName, shareHistoryFileName, shareHostsFileName]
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
            if rebuildingEmptyLibrary {
                // A circle may have an index entry but no engine yet. Conversely,
                // even an unindexed engine must not retain a stale database cursor.
                let circles = engineFolder(accountFolder: folder, space: .circle)
                var names = Set(indexedCircleIDs(folder).map {
                    circleEngineFolder(accountFolder: folder, circleID: $0).lastPathComponent
                })
                if fileManager.fileExists(atPath: circles.path) {
                    names.formUnion(try fileManager.contentsOfDirectory(atPath: circles.path).filter { $0.hasPrefix("circle-") })
                }
                engines += names.sorted().map { circles.appendingPathComponent($0, isDirectory: true) }
            }
            for engine in engines {
                try fileManager.createDirectory(at: engine, withIntermediateDirectories: true)
                try writeMark(RestoreMark(
                    restoredAt: restoredAt, forgotten: false, rebuildingEmptyLibrary: rebuildingEmptyLibrary
                ), in: engine)
            }
            for item in try fileManager.contentsOfDirectory(atPath: folder.path).sorted()
            where !keptFolders.contains(item) {
                let url = folder.appendingPathComponent(item)
                if !rebuildingEmptyLibrary || progressFiles.contains(item) {
                    try fileManager.removeItem(at: url)
                } else if Role(rawValue: item) != nil || item == "shared" || item == "own-previews" {
                    // Inactive engines must not resume an old cursor if the
                    // role changes. Leave membership and unknown files alone.
                    for file in try fileManager.contentsOfDirectory(atPath: url.path)
                    where progressFiles.contains(file) || file == restoredFileName {
                        try fileManager.removeItem(at: url.appendingPathComponent(file))
                    }
                }
            }
            for engine in engines { try finishForgetting(in: engine, fileManager: fileManager) }
        }
    }

    /// For an engine whose zone holds what this device's library does not,
    /// such as a small group found in iCloud on a new device: it reads the
    /// whole zone before it sends anything (``isRebuildingEmptyLibrary``),
    /// and never creates the zone. Progress left in `folder` is forgotten.
    public static func readWholeZoneFirst(
        in folder: URL, now: Date = Date(), fileManager: FileManager = .default
    ) throws {
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        try writeMark(RestoreMark(restoredAt: now, forgotten: false, rebuildingEmptyLibrary: true), in: folder)
        try finishForgetting(in: folder, fileManager: fileManager)
    }

    private static let progressFiles: Set<String> = [
        "bases", "names", "names.json", "pending.json", "devices.json", "orphans.json",
        "engine-private.state", "engine-shared.state", "direct-read-private.token", "direct-read-shared.token",
        "direct-read-private.expired", "direct-read-shared.expired", restoredCopiesFileName, restoredKeysFileName,
        // A pending zone deletion is durable user intent, not a cursor.
        takenOutFileName, deletedHereFileName, heldBackFileName, droppedFileName, authorizedZoneRemovalsFileName,
        firstSavesFileName, sameFileFileName, OwnLibrary.readFileName
    ]

    /// Removes stale progress in an engine's folder but keeps the unfinished restore
    /// mark, the engine's state first, so it never starts from where the
    /// replaced library had got to, then marks the forget as done. Nothing
    /// to do without such a mark. A mark that cannot be read counts as
    /// unfinished.
    private static func finishForgetting(in folder: URL, fileManager: FileManager) throws {
        let markURL = folder.appendingPathComponent(restoredFileName)
        guard fileManager.fileExists(atPath: markURL.path) else { return }
        let mark = (try? Data(contentsOf: markURL)).flatMap { try? decoder.decode(RestoreMark.self, from: $0) }
        if mark?.forgotten == true { return }
        let items = try fileManager.contentsOfDirectory(atPath: folder.path).filter {
            // No cursor: what a restore must not let go of.
            $0 != restoredFileName && $0 != keptWordsFileName && (mark?.rebuildingEmptyLibrary == false || progressFiles.contains($0))
        }.sorted()
        let engineStates = items.filter { $0.hasPrefix("engine-") }
        for item in engineStates + items.filter({ !$0.hasPrefix("engine-") }) {
            try fileManager.removeItem(at: folder.appendingPathComponent(item))
        }
        try writeMark(RestoreMark(
            restoredAt: mark?.restoredAt ?? Date(), forgotten: true,
            rebuildingEmptyLibrary: mark == nil || mark?.rebuildingEmptyLibrary == true
        ), in: folder)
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
        stageAfterRestore == .catchingUp || isRebuildingEmptyLibrary
    }

    public var isRebuildingEmptyLibrary: Bool { stageAfterRestore == .rebuildingEmptyLibrary }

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
            if mark.caughtUp == true {
                stage = .confirmingShare
            } else {
                stage = mark.rebuildingEmptyLibrary == true ? .rebuildingEmptyLibrary : .catchingUp
            }
            restoredAtValue = mark.restoredAt
        } else {
            stage = .rebuildingEmptyLibrary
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

    /// Whether this Mac's library also took part in a share under another
    /// iCloud account, by the saved settings (unreadable ones count). The Mac
    /// keeps its library when the account changes, so a photo can still be in
    /// that share, which the account signed in now cannot read.
    public static func sharesInAnotherAccount(root: URL, accountID: String, fileManager: FileManager = .default) -> Bool {
        guard fileManager.fileExists(atPath: root.path) else { return false }
        guard let folders = try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return true }
        let own: String = accountFolder(root: root, accountID: accountID).lastPathComponent
        return folders.contains { folder in
            guard folder.lastPathComponent.hasPrefix("account-"), folder.lastPathComponent != own else { return false }
            let file: URL = folder.appendingPathComponent(settingsFileName)
            guard fileManager.fileExists(atPath: file.path) else { return false }
            guard let data = try? Data(contentsOf: file),
                  let settings = try? decoder.decode(Settings.self, from: data) else { return true }
            return settings.role != nil
        }
    }

    /// ``ShareHistory/formerPartner(among:hadShare:)`` for this account's
    /// folder. `others`: the accounts other than this one that the library
    /// names. With several accounts on this device nothing says under which of
    /// them something was shared, or which are the same person's: then any
    /// trace of a share means that it isn't known with whom.
    public func formerPartner(among others: Set<String>, fileManager: FileManager = .default) -> String? {
        let root: URL = folder.deletingLastPathComponent()
        let own: String = folder.lastPathComponent
        guard let names = try? fileManager.contentsOfDirectory(atPath: root.path) else { return ShareHistory.unknownPartner }
        let earlier: [URL] = names.filter { $0.hasPrefix("account-") && $0 != own }.map { root.appendingPathComponent($0, isDirectory: true) }
        // Whoever joined somebody's share has this folder. An owner's is also
        // there when nobody came.
        let joinedOne: Bool = ([folder] + earlier).contains {
            fileManager.fileExists(atPath: Self.engineFolder(accountFolder: $0, role: .participant).path)
        }
        if earlier.isEmpty { return ShareHistory.formerPartner(among: others, hadShare: joinedOne) }
        let sharedOne: Bool = earlier.contains { (account: URL) -> Bool in
            let file: URL = account.appendingPathComponent(Self.settingsFileName)
            guard fileManager.fileExists(atPath: file.path) else { return false }
            guard let data = try? Data(contentsOf: file), let settings = try? Self.decoder.decode(Settings.self, from: data) else { return true }
            return settings.role != nil || settings.partnerAccountID != nil || settings.joinedParticipantIDs?.isEmpty == false
        }
        let somebodyElse: Bool = others.contains {
            !fileManager.fileExists(atPath: Self.accountFolder(root: root, accountID: $0).path)
        }
        return joinedOne || sharedOne || somebodyElse ? ShareHistory.unknownPartner : nil
    }

    /// Whether `accountID` was signed in on this device before: this person's
    /// earlier account, as in ``formerPartner(among:fileManager:)``. Asked of
    /// an engine's folder, which lies in its account's.
    public func isOwnEarlierAccount(_ accountID: String, fileManager: FileManager = .default) -> Bool {
        let root: URL = folder.deletingLastPathComponent().deletingLastPathComponent()
        return fileManager.fileExists(atPath: Self.accountFolder(root: root, accountID: accountID).path)
    }

    /// Forgets how far the engines of one account got, as on a device where
    /// that account never synced. The engines' own state goes first, so that
    /// none goes on from there after a stop in the middle. Which share it is
    /// in now is read from iCloud again; what an earlier one brought goes, as
    /// after any share that is over (``Settings/receivedStays``).
    static func forgetProgress(accountFolder: URL) throws {
        let files = FileManager.default
        guard files.fileExists(atPath: accountFolder.path) else { return }
        if !isInNoShare(accountFolder: accountFolder) {
            let store = try SyncStateStore(folder: accountFolder)
            let received: Bool = store.loadSettings().role != .owner
            try store.saveSettings(Settings(receivedStays: received ? true : nil))
        }
        let engines: [URL] = [Role.owner, .participant].map { engineFolder(accountFolder: accountFolder, role: $0) }
            + [SyncSpace.shared, .own, .ownPreviews].map { engineFolder(accountFolder: accountFolder, space: $0) }
        for folder in [accountFolder] + engines where files.fileExists(atPath: folder.path) {
            let items: [String] = try files.contentsOfDirectory(atPath: folder.path)
                .filter { progressFiles.contains($0) || $0 == restoredFileName }.sorted()
            for item in items.filter({ $0.hasPrefix("engine-") }) + items.filter({ !$0.hasPrefix("engine-") }) {
                try files.removeItem(at: folder.appendingPathComponent(item))
            }
        }
    }

    /// Whether the account with this folder is in no share, by its settings;
    /// false when they can't be read.
    static func isInNoShare(accountFolder: URL) -> Bool {
        let file: URL = accountFolder.appendingPathComponent(settingsFileName)
        guard FileManager.default.fileExists(atPath: file.path) else { return true }
        guard let data = try? Data(contentsOf: file), let settings = try? decoder.decode(Settings.self, from: data) else { return false }
        return settings.role == nil && settings.receivedStays != true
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
        let data = try Self.encoder.encode(queue)
        try writeAtomically(data, to: folder.appendingPathComponent("pending.json"))
        bytesWrittenToPending += data.count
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

    /// What fetches took out of this zone and no finished fetch has settled.
    struct Dropped: Codable, Equatable {
        var keys = Set<SyncRecordKey>()
        /// The list, or that of the held-back keys, could not be read once,
        /// and nothing has made up for it yet.
        var unread = false
    }

    func loadDropped() -> Dropped {
        func isDamaged<T: Decodable>(_ name: String, _ type: T.Type) -> Bool {
            fileManager.fileExists(atPath: folder.appendingPathComponent(name).path) && load(type, from: name) == nil
        }
        droppedOnDisk = load(Dropped.self, from: Self.droppedFileName) ?? Dropped()
        var found = droppedOnDisk
        if isDamaged(Self.droppedFileName, Dropped.self) || isDamaged(Self.heldBackFileName, [SyncRecordKey].self) { found.unread = true }
        if found.unread, !droppedOnDisk.unread { try? saveDropped(found) }
        return found
    }

    func saveDropped(_ dropped: Dropped) throws {
        if dropped == Dropped() { try removeIfPresent(folder.appendingPathComponent(Self.droppedFileName)) } else { try save(dropped, to: Self.droppedFileName) }
        droppedOnDisk = dropped
    }

    /// Keys of the partner's words that stay on the owner's devices though the
    /// zone no longer has them. Survives a restore from a backup.
    func loadKeptWords() -> Set<SyncRecordKey> { load([SyncRecordKey].self, from: Self.keptWordsFileName).map(Set.init) ?? [] }
    func saveKeptWords(_ keys: Set<SyncRecordKey>) throws { try saveKeys(keys, to: Self.keptWordsFileName) }

    /// Keys of the partner's photos that this person has here as their own.
    func loadSameFileAsTheirs() -> Set<SyncRecordKey> { load([SyncRecordKey].self, from: Self.sameFileFileName).map(Set.init) ?? [] }
    func saveSameFileAsTheirs(_ keys: Set<SyncRecordKey>) throws { try saveKeys(keys, to: Self.sameFileFileName) }

    private func saveKeys(_ keys: Set<SyncRecordKey>, to file: String) throws {
        if keys.isEmpty { try removeIfPresent(folder.appendingPathComponent(file)) } else { try save(keys.sorted(), to: file) }
    }

    /// Keys explicitly authorized for removal from the owner's `moments-shared` zone.
    public func loadAuthorizedZoneRemovals() -> Set<SyncRecordKey> {
        load([SyncRecordKey].self, from: Self.authorizedZoneRemovalsFileName).map(Set.init) ?? []
    }

    public func saveAuthorizedZoneRemovals(_ keys: Set<SyncRecordKey>) throws {
        if keys.isEmpty { try removeIfPresent(folder.appendingPathComponent(Self.authorizedZoneRemovalsFileName)) }
        else { try save(keys.sorted(), to: Self.authorizedZoneRemovalsFileName) }
    }

    /// First saves handed to the transport whose answer has not come yet:
    /// record keys, sequence numbers and digests. A missing or damaged file
    /// is no evidence.
    func loadFirstSaves() -> [SyncRecordKey: SyncPendingQueue.FirstWrite] {
        load([SyncRecordKey: SyncPendingQueue.FirstWrite].self, from: Self.firstSavesFileName) ?? [:]
    }

    func saveFirstSaves(_ writes: [SyncRecordKey: SyncPendingQueue.FirstWrite]) throws {
        if writes.isEmpty { try removeIfPresent(folder.appendingPathComponent(Self.firstSavesFileName)) }
        else { try save(writes, to: Self.firstSavesFileName) }
    }

    // Account and zone are scoped by the engine folder. Keep only record
    // keys and version digests, never the photos or coordinates giving rise to a removal.
    struct PhoneRemovalLinks: Codable, Equatable {
        var epoch: Int64
        var byTrip: [String: Set<SyncRecordKey>]
        // Optional for queues written before converted moves were tracked.
        // Photo ID -> server version the pending local move was based on.
        var moveSources: [String: UInt64]? = nil
        // A link to a place, tag or group applies only to this version.
        var dependencyVersions: [SyncRecordKey: UInt64]? = nil
    }

    func loadPhoneRemovalLinks() -> PhoneRemovalLinks? {
        load(PhoneRemovalLinks.self, from: "phone-removal-links.json")
    }

    func savePhoneRemovalLinks(_ links: PhoneRemovalLinks) throws {
        let name = "phone-removal-links.json"
        if links.byTrip.isEmpty { try removeIfPresent(folder.appendingPathComponent(name)) }
        else { try save(links, to: name) }
    }

    // Local to the owner's shared slot. Keep identifiers and versions,
    // never a second copy of either person's library records.
    struct PhoneRemovalEvidence: Codable, Equatable {
        struct Upload: Codable, Equatable {
            let sequence: Int
            let digest: UInt64
            var digests: Set<UInt64>? = nil
            // Whether the first dispatched version replaced a base known by
            // this device, and the version it was based on when it did.
            var hadBase: Bool? = nil
            var sourceVersion: UInt64? = nil
            // A different server value arrived after the first dispatch.
            // Retries based on it are not proof of first-upload ownership.
            var learnedServerVersion: UInt64? = nil
        }
        struct PartnerPhoto: Codable, Equatable {
            let recordName: String
            let placeID: String?
        }
        var epoch: Int64 = 0
        var uploads: [SyncRecordKey: Upload] = [:]
        // A cleanup intent is durable even while the server version is
        // unknown. It is cleared only by a retained reference, a proven
        // independent replacement, or a confirmed zone delete.
        var cleanupIntents: [SyncRecordKey: UInt64]? = nil
        var partnerPhotos: [String: PartnerPhoto] = [:]
        var removedPhotos: [String: String] = [:]
    }

    func loadPhoneRemovalEvidence() -> PhoneRemovalEvidence {
        load(PhoneRemovalEvidence.self, from: "phone-removal-evidence.json") ?? .init()
    }

    func savePhoneRemovalEvidence(_ evidence: PhoneRemovalEvidence) throws {
        let name = "phone-removal-evidence.json"
        if evidence.uploads.isEmpty && evidence.partnerPhotos.isEmpty && evidence.removedPhotos.isEmpty && evidence.cleanupIntents?.isEmpty != false {
            try removeIfPresent(folder.appendingPathComponent(name))
        } else {
            try save(evidence, to: name)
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

    /// With whom this account shared and when, as far as this device saw it
    /// itself. Beside the settings, which start anew when a share ends, and
    /// kept when the library is restored. Nil: never written. A damaged file
    /// counts as never written.
    public func loadShareHistory() -> Set<ShareHistory.Entry>? {
        load([ShareHistory.Entry].self, from: Self.shareHistoryFileName).map(Set.init)
    }

    public func saveShareHistory(_ entries: Set<ShareHistory.Entry>) throws {
        try save(entries.sorted { $0.key < $1.key }, to: Self.shareHistoryFileName)
    }

    /// The people whose share this account was a guest in on this device, as
    /// opaque digests like in ``ShareHistory``. Nil: never written down. It
    /// outlives the share, and a restore, which brings their things back.
    public func loadShareHosts() -> Set<String>? {
        load([String].self, from: Self.shareHostsFileName).map(Set.init)
    }

    public func saveShareHosts(_ hosts: Set<String>) throws {
        try save(hosts.sorted(), to: Self.shareHostsFileName)
    }

    // MARK: Server versions (merge bases)

    /// Told of each server version set or removed; without a key, that all are gone.
    var onBaseChanged: ((SyncRecordKey?, SyncRecord?) -> Void)?

    /// Looks at every server version once, without keeping it in memory.
    func forEachBase(_ body: (SyncRecord) -> Void) {
        for index in 0..<Self.shardCount {
            for entry in (baseLRU.entries[index] ?? readBaseShardFromDisk(index)).values { body(entry.record) }
        }
    }

    public func base(for key: SyncRecordKey) -> SyncRecord? {
        baseEntry(for: key)?.record
    }

    public func baseEntry(for key: SyncRecordKey) -> BaseEntry? {
        shard(Self.shardIndex(key))[Self.storageKey(key)]
    }

    public func hasBase(for key: SyncRecordKey) -> Bool {
        if scaleEnabled { return ensureBaseIndex()[key] != nil }
        return baseEntry(for: key) != nil
    }

    public var hasAnyBase: Bool {
        if scaleEnabled { return !ensureBaseIndex().isEmpty }
        for index in 0..<Self.shardCount where !shard(index).isEmpty {
            return true
        }
        return false
    }

    public func baseRecordName(for key: SyncRecordKey) -> String? {
        if scaleEnabled { return ensureBaseIndex()[key]?.recordName }
        return baseEntry(for: key)?.recordName
    }

    public func baseChangeTag(for key: SyncRecordKey) -> String? {
        if scaleEnabled { return ensureBaseIndex()[key]?.recordChangeTag }
        return baseEntry(for: key)?.recordChangeTag
    }

    func baseComparableDigest(for key: SyncRecordKey) -> UInt64? {
        ensureBaseIndex()[key]?.comparableDigest
    }

    var hasNonLocalMedia: Bool {
        _ = ensureBaseIndex()
        return nonLocalMediaCount > 0
    }

    func isNonLocalMedia(for key: SyncRecordKey) -> Bool {
        ensureBaseIndex()[key]?.isNonLocalMedia ?? false
    }

    private static func isNonLocalMediaRecord(_ record: SyncRecord) -> Bool {
        guard record.type == .mediaItem, let owner = record.fields["ownerAccountID"]?.stringValue else { return false }
        return owner != SyncAccountMap.localAlias
    }

    public func setBase(_ record: SyncRecord, recordName: String, systemFields: Data?, recordChangeTag: String? = nil) {
        let index = Self.shardIndex(record.key)
        var contents = shard(index)
        let keyString = Self.storageKey(record.key)
        let previousRecordName = contents[keyString]?.recordName
        let storedTag = scaleEnabled ? recordChangeTag : nil
        contents[keyString] = BaseEntry(record: record, recordName: recordName, systemFields: systemFields, recordChangeTag: storedTag)
        baseLRU.set(index, value: contents)
        dirtyShards.insert(index)
        dirtyKeys.insert(record.key)
        onBaseChanged?(record.key, record)
        if baseIndex != nil {
            let oldNonLocal = baseIndex?[record.key]?.isNonLocalMedia ?? false
            let newNonLocal = Self.isNonLocalMediaRecord(record)
            if oldNonLocal != newNonLocal { nonLocalMediaCount += newNonLocal ? 1 : -1 }
            baseIndex?[record.key] = BaseMeta(
                recordName: recordName,
                recordChangeTag: storedTag,
                comparableDigest: SyncCoordinator.comparableDigest(record),
                isNonLocalMedia: newNonLocal
            )
        }
        if scaleEnabled, let previousRecordName, previousRecordName != recordName {
            updateNameMapping(type: record.type, recordName: previousRecordName, key: nil)
        }
        updateNameMapping(type: record.type, recordName: recordName, key: record.key)
    }

    public func removeBase(_ key: SyncRecordKey) {
        let index = Self.shardIndex(key)
        var contents = shard(index)
        guard let removed = contents.removeValue(forKey: Self.storageKey(key)) else { return }
        baseLRU.set(index, value: contents)
        dirtyShards.insert(index)
        dirtyKeys.insert(key)
        onBaseChanged?(key, nil)
        if baseIndex?.removeValue(forKey: key)?.isNonLocalMedia == true {
            nonLocalMediaCount -= 1
        }
        updateNameMapping(type: key.type, recordName: removed.recordName, key: nil)
    }

    static func isMapped(_ recordName: String) -> Bool {
        SyncRecordName.isHashed(recordName) || OwnZoneRecordName.isKeyed(recordName)
    }

    private func updateNameMapping(type: SyncRecordType, recordName: String, key: SyncRecordKey?) {
        guard Self.isMapped(recordName) else { return }
        let lookupKey = Self.nameKey(type, recordName)
        if scaleEnabled {
            let idx = Self.nameShardIndex(lookupKey)
            if var shard = nameShardIfReadable(idx) {
                if shard[lookupKey] != key || unfoldedNames[idx]?.keys.contains(lookupKey) == true {
                    unfoldedNames[idx, default: [:]][lookupKey] = key
                }
                let hadDeferred = deferredNameUpdates[idx] != nil
                if let pending = deferredNameUpdates.removeValue(forKey: idx) {
                    for (k, v) in pending { shard[k] = v }
                }
                guard hadDeferred || shard[lookupKey] != key else { return }
                shard[lookupKey] = key
                nameLRU.set(idx, value: shard)
                dirtyNameShards.insert(idx)
            } else {
                deferredNameUpdates[idx, default: [:]][lookupKey] = key
                unfoldedNames[idx, default: [:]][lookupKey] = key
            }
        } else {
            var map = loadNames()
            if key == nil || map[lookupKey] != key {
                map[lookupKey] = key
                names = map
                namesDirty = true
            }
        }
    }

    /// Every record this account has a server version of. Loads all shards
    /// once; later calls use the cached shards (or the lightweight in-memory
    /// index when `scaleEnabled` is on).
    public func allBaseKeys() -> [SyncRecordKey] {
        if scaleEnabled { return Array(ensureBaseIndex().keys) }
        var keys: [SyncRecordKey] = []
        for index in 0..<Self.shardCount {
            keys.append(contentsOf: shard(index).values.map(\.record.key))
        }
        return keys
    }

    /// Drops all non-dirty base and name shards from memory (e.g. on memory pressure).
    /// Dirty shards stay pinned until ``flushBases()`` persists them.
    public func evictCleanShards() {
        guard scaleEnabled else { return }
        baseLRU.evict(limit: 0, pinned: dirtyShards)
        nameLRU.evict(limit: 0, pinned: dirtyNameShards)
    }

    /// The local key behind a record name made from an unsafe ID. A deletion
    /// from the server only names the record, so the mapping is remembered.
    public func key(type: SyncRecordType, hashedRecordName: String) -> SyncRecordKey? {
        let lookupKey = Self.nameKey(type, hashedRecordName)
        if !scaleEnabled { return loadNames()[lookupKey] }
        if dirtyShards.isEmpty { try? migrateLegacyNamesIfNeeded() }
        let idx = Self.nameShardIndex(lookupKey)
        if let deferred = deferredNameUpdates[idx]?[lookupKey] ?? unfoldedNames[idx]?[lookupKey] {
            guard let found = deferred else { return nil }
            return baseRecordName(for: found) == hashedRecordName ? found : nil
        }
        if let shard = nameShardIfReadable(idx), let found = shard[lookupKey] {
            return baseRecordName(for: found) == hashedRecordName ? found : nil
        }
        if !legacyNamesChecked, let found = loadLegacyNamesFallback()?[lookupKey] {
            return baseRecordName(for: found) == hashedRecordName ? found : nil
        }
        return nil
    }

    private func loadLegacyNamesFallback() -> [String: SyncRecordKey]? {
        if let cached = legacyNamesFallback { return cached }
        let legacyURL = folder.appendingPathComponent("names.json")
        guard fileManager.fileExists(atPath: legacyURL.path) else { return nil }
        guard let decoded = try? decodeNameMapStrict(at: legacyURL) else { return nil }
        let map: [String: SyncRecordKey]
        if decoded.corrupt {
            map = liveHashedNameMappingsFromBases()
            onDiagnosticEvent?(DiagnosticEvent(.sharing, "sync-names-corrupt-rebuilt", count: map.count))
        } else {
            map = decoded.map
        }
        legacyNamesFallback = map
        return map
    }

    private func isLiveNameMapping(nameKey: String, recordKey: SyncRecordKey) -> Bool {
        guard let currentName = baseRecordName(for: recordKey) else { return false }
        return Self.nameKey(recordKey.type, currentName) == nameKey
    }

    private func decodeNameMapStrict(at url: URL) throws -> (map: [String: SyncRecordKey], corrupt: Bool) {
        let data = try readDataStrict(at: url)
        do {
            return (try Self.decoder.decode([String: SyncRecordKey].self, from: data), false)
        } catch is DecodingError {
            return ([:], true)
        }
    }

    private func liveHashedNameMappingsFromBases() -> [String: SyncRecordKey] {
        var rebuilt: [String: SyncRecordKey] = [:]
        if scaleEnabled || baseIndex != nil {
            for (recordKey, meta) in ensureBaseIndex() {
                if SyncRecordName.isHashed(meta.recordName) || OwnZoneRecordName.isKeyed(meta.recordName) {
                    rebuilt[Self.nameKey(recordKey.type, meta.recordName)] = recordKey
                }
            }
        } else {
            for i in 0..<Self.shardCount {
                for entry in shard(i).values {
                    if SyncRecordName.isHashed(entry.recordName) || OwnZoneRecordName.isKeyed(entry.recordName) {
                        rebuilt[Self.nameKey(entry.record.key.type, entry.recordName)] = entry.record.key
                    }
                }
            }
        }
        return rebuilt
    }

    private func loadNames() -> [String: SyncRecordKey] {
        if let names { return names }
        if fileManager.fileExists(atPath: namesDirectoryURL.path) {
            if let merged = try? mergeShardedNamesForRollback() {
                names = merged
                rollbackMergeComplete = true
                namesDirty = true
                return merged
            }
            return [:]
        }
        let loaded: [String: SyncRecordKey] = load([String: SyncRecordKey].self, from: "names.json") ?? [:]
        let current: [String: SyncRecordKey] = (try? addingUnfoldedNames(to: loaded)) ?? loaded
        names = current
        return current
    }

    /// With scaling off, all names are in one map, and with them from then on
    /// those the journal brought.
    private func addingUnfoldedNames(to map: [String: SyncRecordKey]) throws -> [String: SyncRecordKey] {
        guard !unfoldedNames.isEmpty else { return map }
        try readEveryBase()
        var all: [String: SyncRecordKey] = map
        for changes in unfoldedNames.values {
            for (name, key) in changes { all[name] = key }
        }
        unfoldedNames.removeAll()
        namesDirty = true
        return all.filter { isLiveNameMapping(nameKey: $0.key, recordKey: $0.value) }
    }

    /// Reads all `names/<00..ff>.json` shards (plus any `names.json`) strictly:
    /// OS I/O errors throw and preserve sources; `DecodingError` rebuilds from `bases/`.
    private func mergeShardedNamesForRollback() throws -> [String: SyncRecordKey] {
        try readEveryBase()
        try beforeReadFile?(namesDirectoryURL)
        let files = try fileManager.contentsOfDirectory(atPath: namesDirectoryURL.path)
            .filter { $0.hasSuffix(".json") }
            .sorted()
        var merged: [String: SyncRecordKey] = [:]
        var corruptCount = 0
        for file in files {
            let decoded = try decodeNameMapStrict(at: namesDirectoryURL.appendingPathComponent(file))
            if decoded.corrupt { corruptCount += 1 }
            merged.merge(decoded.map) { _, new in new }
        }
        let legacyURL = folder.appendingPathComponent("names.json")
        if fileManager.fileExists(atPath: legacyURL.path) {
            let decoded = try decodeNameMapStrict(at: legacyURL)
            if decoded.corrupt { corruptCount += 1 }
            merged.merge(decoded.map) { _, new in new }
        }
        if corruptCount > 0 {
            let rebuilt = liveHashedNameMappingsFromBases()
            merged.merge(rebuilt) { _, new in new }
            onDiagnosticEvent?(DiagnosticEvent(.sharing, "sync-names-corrupt-rebuilt", count: rebuilt.count))
        }
        return try addingUnfoldedNames(to: merged).filter { isLiveNameMapping(nameKey: $0.key, recordKey: $0.value) }
    }

    /// Two-phase idempotent migration from single-file `names.json` to `names/<00..ff>.json`.
    /// OS read I/O errors throw and preserve sources; `DecodingError` rebuilds from `bases/`.
    func migrateLegacyNamesIfNeeded() throws {
        guard scaleEnabled, !legacyNamesChecked else { return }
        let legacyURL = folder.appendingPathComponent("names.json")
        guard fileManager.fileExists(atPath: legacyURL.path) else { legacyNamesChecked = true; return }
        try readEveryBase()
        let legacyDecoded = try decodeNameMapStrict(at: legacyURL)
        var corruptCount = legacyDecoded.corrupt ? 1 : 0
        var buckets: [Int: [String: SyncRecordKey]] = [:]
        for (nameKey, recordKey) in legacyDecoded.map {
            buckets[Self.nameShardIndex(nameKey), default: [:]][nameKey] = recordKey
        }
        var targetIndices = Set(buckets.keys)
        let namesDirExists = fileManager.fileExists(atPath: namesDirectoryURL.path)
        if namesDirExists {
            try beforeReadFile?(namesDirectoryURL)
            for file in try fileManager.contentsOfDirectory(atPath: namesDirectoryURL.path) where file.hasSuffix(".json") {
                if let idx = Int(file.dropLast(5), radix: 16), idx >= 0, idx < Self.shardCount {
                    targetIndices.insert(idx)
                }
            }
        }
        var existingByShard: [Int: (map: [String: SyncRecordKey], exists: Bool, corrupt: Bool)] = [:]
        for index in targetIndices.sorted() {
            let url = nameShardURL(index)
            let existsOnDisk = namesDirExists && fileManager.fileExists(atPath: url.path)
            if existsOnDisk {
                let decoded = try decodeNameMapStrict(at: url)
                if decoded.corrupt { corruptCount += 1 }
                existingByShard[index] = (decoded.map, true, decoded.corrupt)
            } else {
                existingByShard[index] = ([:], false, false)
            }
        }
        if corruptCount > 0 {
            let rebuilt = liveHashedNameMappingsFromBases()
            for (nameKey, recordKey) in rebuilt {
                let idx = Self.nameShardIndex(nameKey)
                buckets[idx, default: [:]][nameKey] = recordKey
                if existingByShard[idx] == nil {
                    let url = nameShardURL(idx)
                    let existsOnDisk = namesDirExists && fileManager.fileExists(atPath: url.path)
                    if existsOnDisk {
                        let decoded = try decodeNameMapStrict(at: url)
                        existingByShard[idx] = (decoded.map, true, decoded.corrupt)
                    } else {
                        existingByShard[idx] = ([:], false, false)
                    }
                }
                targetIndices.insert(idx)
            }
            onDiagnosticEvent?(DiagnosticEvent(.sharing, "sync-names-corrupt-rebuilt", count: rebuilt.count))
        }
        if !targetIndices.isEmpty {
            var createdDir = namesDirExists
            for index in targetIndices.sorted() {
                let url = nameShardURL(index)
                let disk = existingByShard[index] ?? ([:], false, false)
                var merged = disk.map
                if let incoming = buckets[index] { merged.merge(incoming) { _, new in new } }
                if dirtyNameShards.contains(index), let resident = nameLRU.entries[index] {
                    merged.merge(resident) { _, new in new }
                }
                if let deferred = deferredNameUpdates[index] {
                    for (k, v) in deferred { merged[k] = v }
                }
                merged = merged.filter { isLiveNameMapping(nameKey: $0.key, recordKey: $0.value) }
                if nameLRU.entries[index] != nil { nameLRU.entries[index] = merged }
                if !disk.corrupt && merged == disk.map && (disk.exists || merged.isEmpty) {
                    dirtyNameShards.remove(index)
                    deferredNameUpdates.removeValue(forKey: index)
                    continue
                }
                if !createdDir {
                    try fileManager.createDirectory(at: namesDirectoryURL, withIntermediateDirectories: true)
                    createdDir = true
                }
                try beforeWriteMigratedNameShard?(index)
                let data = try Self.encoder.encode(merged)
                try writeAtomically(data, to: url)
                bytesWrittenToNames += data.count
                dirtyNameShards.remove(index)
                deferredNameUpdates.removeValue(forKey: index)
            }
        }
        try removeIfPresent(legacyURL)
        legacyNamesChecked = true
        legacyNamesFallback = nil
    }

    private static func nameKey(_ type: SyncRecordType, _ recordName: String) -> String {
        type.rawValue + "/" + recordName
    }

    private static func nameShardIndex(_ nameKey: String) -> Int {
        Int(SyncDigest.value(nameKey) % UInt64(shardCount))
    }

    /// Puts what changed since the last flush on disk. Call it before saving
    /// the engine state that acknowledges the same fetch.
    public func flushBases() throws {
        // Another store on this folder wrote since.
        if basesChangedAt != lastChangeOfBases() { isBehindJournal = true }
        if try journal.readAgainIfChanged() { isBehindJournal = true }
        if isBehindJournal {
            baseLRU.evict(limit: 0, pinned: dirtyShards)
            for index in dirtyShards { baseLRU.set(index, value: try shardToWrite(index)) }
            baseIndex = nil
            noteNamesInJournal()
            isBehindJournal = false
            basesChangedAt = lastChangeOfBases()
        }
        if scaleEnabled, !legacyNamesChecked, !fileManager.fileExists(atPath: folder.appendingPathComponent("names.json").path) {
            legacyNamesChecked = true
        }
        // The names from before they had shards, and damage, are for the files
        // themselves to settle. With scaling off there is no journal.
        guard scaleEnabled, journalLimit > 0, legacyNamesChecked, damagedNameShards.isEmpty, !journal.isDamaged else { return try writeShards() }
        if !dirtyKeys.isEmpty { try appendToJournal() }
        if journal.length > 0, journal.length >= foldsAt {
            // All of it is on disk already: without room for the shards it
            // stays in the journal, and a later flush tries again.
            do { try writeShards() } catch {
                foldsAt = journal.length + journalLimit / 4
                onDiagnosticEvent?(DiagnosticEvent(.sharing, "sync-journal-not-folded", count: journal.length))
            }
        }
        baseLRU.evict(limit: maxResidentShards, pinned: dirtyShards)
        nameLRU.evict(limit: maxResidentShards, pinned: dirtyNameShards)
    }

    private func appendToJournal() throws {
        let changes: [SyncBaseJournal.Line] = dirtyKeys.sorted().map { (key: SyncRecordKey) -> SyncBaseJournal.Line in
            .init(key: key, entry: baseLRU.entries[Self.shardIndex(key)]?[Self.storageKey(key)])
        }
        try beforeWriteFile?(journal.url)
        let lengthBefore: Int = journal.length
        try journal.append(changes)
        basesChangedAt = lastChangeOfBases()
        bytesWrittenToBases += journal.length - lengthBefore
        dirtyKeys.removeAll()
        dirtyShards.removeAll()
        dirtyNameShards.removeAll()
    }

    /// Writes every shard with changes, those in the journal included, which
    /// is over then.
    private func writeShards() throws {
        writtenFolders = []
        defer { writtenFolders = nil }
        if scaleEnabled { try readEveryBase() } else { try readUnreadShards() }
        for index in journal.shards.union(dirtyShards).sorted() {
            let data = try Self.encoder.encode(try shardToWrite(index))
            try writeAtomically(data, to: shardURL(index))
            bytesWrittenToBases += data.count
        }
        for (index, changes) in unfoldedNames where scaleEnabled {
            deferredNameUpdates[index, default: [:]].merge(changes) { _, new in new }
        }
        for index in damagedNameShards { deferredNameUpdates[index, default: [:]].merge([:]) { _, new in new } }
        try writeNames()
        for folder in writtenFolders ?? [] { try SyncBaseJournal.putOnDisk(folder) }
        if fileManager.fileExists(atPath: journal.url.path) {
            try beforeRemoveFile?(journal.url)
            try journal.remove()
        }
        dirtyShards.removeAll()
        dirtyKeys.removeAll()
        unfoldedNames.removeAll()
        damagedNameShards.removeAll()
        foldsAt = journalLimit
        basesChangedAt = lastChangeOfBases()
        if scaleEnabled { baseLRU.evict(limit: maxResidentShards, pinned: dirtyShards) }
    }

    private func readUnreadShards() throws {
        for index in unreadShards {
            baseLRU.set(index, value: try shardToWrite(index))
            baseIndex = nil
            unreadShards.remove(index)
        }
    }

    /// Names are kept by which records have a version. Call this first, so
    /// that none is let go of only because a shard could not be read.
    private func readEveryBase() throws {
        try readUnreadShards()
        if scaleEnabled { _ = ensureBaseIndex() } else { for index in 0..<Self.shardCount { _ = shard(index) } }
        guard unreadShards.isEmpty else { throw CocoaError(.fileReadUnknown) }
    }

    /// Every file put into `bases/` changes it, adding lines does not.
    private func lastChangeOfBases() -> Date? {
        let attributes = try? fileManager.attributesOfItem(atPath: journal.url.deletingLastPathComponent().path)
        return attributes?[.modificationDate] as? Date
    }

    /// A shard as its file, the journal and the changes not flushed yet make
    /// it. Unlike a look-up, never takes a file it can't read for an empty
    /// one: it would be written over.
    private func shardToWrite(_ index: Int) throws -> [String: BaseEntry] {
        var contents: [String: BaseEntry] = [:]
        let url: URL = shardURL(index)
        if fileManager.fileExists(atPath: url.path) {
            let data: Data = try readDataStrict(at: url)
            do { contents = try Self.decoder.decode([String: BaseEntry].self, from: data) } catch {
                // Damaged for good. Waiting would stop syncing, so a copy
                // stays beside it.
                try data.write(to: url.appendingPathExtension("damaged"), options: .atomic)
                onDiagnosticEvent?(DiagnosticEvent(.sharing, "sync-base-shard-damaged", count: 1))
            }
        }
        try journal.apply(to: &contents, shard: index)
        for key in dirtyKeys where Self.shardIndex(key) == index {
            contents[Self.storageKey(key)] = baseLRU.entries[index]?[Self.storageKey(key)]
        }
        return contents
    }

    private func writeNames() throws {
        if scaleEnabled {
            if !legacyNamesChecked { try migrateLegacyNamesIfNeeded() }
            if !deferredNameUpdates.isEmpty {
                try fileManager.createDirectory(at: namesDirectoryURL, withIntermediateDirectories: true)
                for index in deferredNameUpdates.keys.sorted() {
                    let url = nameShardURL(index)
                    var merged: [String: SyncRecordKey]
                    if fileManager.fileExists(atPath: url.path) {
                        let decoded = try decodeNameMapStrict(at: url)
                        if decoded.corrupt {
                            merged = liveHashedNameMappingsFromBases().filter { Self.nameShardIndex($0.key) == index }
                            onDiagnosticEvent?(DiagnosticEvent(.sharing, "sync-names-corrupt-rebuilt", count: merged.count))
                        } else {
                            merged = decoded.map
                        }
                    } else {
                        merged = [:]
                    }
                    // Only what changed is settled here. The others stay, so
                    // that nothing overlooked about their records costs them.
                    for (name, key) in deferredNameUpdates[index] ?? [:] {
                        merged[name] = key.flatMap { isLiveNameMapping(nameKey: name, recordKey: $0) ? $0 : nil }
                    }
                    let data = try Self.encoder.encode(merged)
                    try writeAtomically(data, to: url)
                    bytesWrittenToNames += data.count
                    nameLRU.set(index, value: merged)
                    deferredNameUpdates.removeValue(forKey: index)
                    dirtyNameShards.remove(index)
                }
            }
            if !dirtyNameShards.isEmpty {
                try fileManager.createDirectory(at: namesDirectoryURL, withIntermediateDirectories: true)
                for index in dirtyNameShards.sorted() {
                    let data = try Self.encoder.encode(nameLRU.entries[index] ?? [:])
                    try writeAtomically(data, to: nameShardURL(index))
                    bytesWrittenToNames += data.count
                }
                dirtyNameShards.removeAll()
            }
            nameLRU.evict(limit: maxResidentShards, pinned: dirtyNameShards)
        } else {
            let hasShardedNames = fileManager.fileExists(atPath: namesDirectoryURL.path)
            if !hasShardedNames, !unfoldedNames.isEmpty { names = try addingUnfoldedNames(to: loadNames()) }
            if hasShardedNames && !rollbackMergeComplete {
                var merged = try mergeShardedNamesForRollback()
                if let pendingNames = names {
                    merged.merge(pendingNames) { _, new in new }
                    merged = merged.filter { isLiveNameMapping(nameKey: $0.key, recordKey: $0.value) }
                }
                names = merged
                rollbackMergeComplete = true
                namesDirty = true
            }
            if namesDirty, let names {
                let data = try Self.encoder.encode(names)
                try writeAtomically(data, to: folder.appendingPathComponent("names.json"))
                bytesWrittenToNames += data.count
                if hasShardedNames { try removeIfPresent(namesDirectoryURL) }
                namesDirty = false
            } else if hasShardedNames {
                try removeIfPresent(namesDirectoryURL)
            }
        }
    }

    /// Forget everything this account synced. Local photos and memories are
    /// not touched; they live in the app's own store.
    public func reset() throws {
        forgetWhatIsInMemory()
        restoreStage = RestoreStage.none
        try Self.reset(folder: folder)
    }

    /// ``reset()`` for a folder no store is open on. What is in it need not
    /// be readable to go.
    public static func reset(folder: URL) throws {
        TestDataIsolationGuard.assertSafeFileURL(folder, purpose: "SyncStateStore")
        let files = FileManager.default
        if files.fileExists(atPath: folder.path) { try files.removeItem(at: folder) }
        try files.createDirectory(at: folder.appendingPathComponent("bases", isDirectory: true), withIntermediateDirectories: true)
    }

    /// ``readWholeZoneFirst(in:now:fileManager:)`` for a store in use. If the
    /// mark can't be written, everything stays as it was.
    public func startReadingWholeZone() throws {
        try Self.writeMark(RestoreMark(restoredAt: Date(), forgotten: false, rebuildingEmptyLibrary: true), in: folder)
        forgetWhatIsInMemory()
        restoreStage = nil
        try Self.finishForgetting(in: folder, fileManager: fileManager)
        try fileManager.createDirectory(at: folder.appendingPathComponent("bases", isDirectory: true), withIntermediateDirectories: true)
    }

    private func forgetWhatIsInMemory() {
        droppedOnDisk = Dropped()
        baseLRU.removeAll()
        onBaseChanged?(nil, nil)
        baseIndex = nil
        nonLocalMediaCount = 0
        dirtyShards.removeAll()
        dirtyKeys.removeAll()
        journal.forget()
        isBehindJournal = false
        basesChangedAt = nil
        unreadShards.removeAll()
        unfoldedNames.removeAll()
        damagedNameShards.removeAll()
        foldsAt = journalLimit
        names = nil
        namesDirty = false
        rollbackMergeComplete = false
        nameLRU.removeAll()
        dirtyNameShards.removeAll()
        deferredNameUpdates.removeAll()
        legacyNamesFallback = nil
        legacyNamesChecked = false
        restoredAtValue = nil
    }

    public static func shardIndex(_ key: SyncRecordKey) -> Int {
        Int(SyncDigest.value(storageKey(key)) % UInt64(shardCount))
    }

    static func storageKey(_ key: SyncRecordKey) -> String {
        key.type.rawValue + "/" + key.id
    }

    static func bucketedByShard<T>(_ items: [T], key: (T) -> SyncRecordKey) -> [T] {
        var buckets = [[T]](repeating: [], count: shardCount)
        for item in items { buckets[shardIndex(key(item))].append(item) }
        return buckets.flatMap { $0 }
    }

    private func ensureBaseIndex() -> [SyncRecordKey: BaseMeta] {
        if let baseIndex { return baseIndex }
        var index: [SyncRecordKey: BaseMeta] = [:]
        var nonLocalCount = 0
        let basesDir = folder.appendingPathComponent("bases", isDirectory: true)
        // Without the list, every shard is looked for.
        let existing: Set<String>? = try? { () throws -> Set<String> in
            try beforeReadFile?(basesDir)
            return Set(try fileManager.contentsOfDirectory(atPath: basesDir.path))
        }()
        for i in 0..<Self.shardCount {
            let entries: [String: BaseEntry]
            if let resident = baseLRU.entries[i] { entries = resident }
            else if existing?.contains(Self.shardFileName(i)) != false || journal.holds(shard: i) { entries = readBaseShardFromDisk(i) }
            else { continue }
            for entry in entries.values {
                let nonLocal = Self.isNonLocalMediaRecord(entry.record)
                if nonLocal { nonLocalCount += 1 }
                index[entry.record.key] = BaseMeta(
                    recordName: entry.recordName,
                    recordChangeTag: entry.recordChangeTag,
                    comparableDigest: SyncCoordinator.comparableDigest(entry.record),
                    isNonLocalMedia: nonLocal
                )
            }
        }
        baseIndex = index
        nonLocalMediaCount = nonLocalCount
        return index
    }

    private func shard(_ index: Int) -> [String: BaseEntry] {
        if let loaded = baseLRU.entries[index] {
            if scaleEnabled { baseLRU.touch(index) }
            return loaded
        }
        let contents = readBaseShardFromDisk(index)
        baseLRU.set(index, value: contents)
        if scaleEnabled {
            baseLRU.evict(limit: maxResidentShards, pinned: dirtyShards.union([index]))
        }
        return contents
    }

    private func readBaseShardFromDisk(_ index: Int) -> [String: BaseEntry] {
        var contents: [String: BaseEntry] = [:]
        if let data = try? readDataStrict(at: shardURL(index)) {
            baseShardDiskLoads += 1
            contents = (try? Self.decoder.decode([String: BaseEntry].self, from: data)) ?? [:]
        } else if fileManager.fileExists(atPath: shardURL(index).path) {
            unreadShards.insert(index)
        }
        // Its lines were all decoded once when they were read.
        try? journal.apply(to: &contents, shard: index)
        return contents
    }

    private func nameShardIfReadable(_ index: Int) -> [String: SyncRecordKey]? {
        if let loaded = nameLRU.entries[index] {
            nameLRU.touch(index)
            return loaded
        }
        let url = nameShardURL(index)
        guard fileManager.fileExists(atPath: url.path) else {
            nameLRU.set(index, value: [:])
            nameLRU.evict(limit: maxResidentShards, pinned: dirtyNameShards.union([index]))
            return [:]
        }
        guard let data = try? readDataStrict(at: url) else { return nil }
        let contents: [String: SyncRecordKey]
        do {
            contents = try Self.decoder.decode([String: SyncRecordKey].self, from: data)
        } catch is DecodingError {
            contents = liveHashedNameMappingsFromBases().filter { Self.nameShardIndex($0.key) == index }
            dirtyNameShards.insert(index)
            damagedNameShards.insert(index)
            onDiagnosticEvent?(DiagnosticEvent(.sharing, "sync-names-corrupt-rebuilt", count: contents.count))
        } catch {
            return nil
        }
        nameLRU.set(index, value: contents)
        nameLRU.evict(limit: maxResidentShards, pinned: dirtyNameShards.union([index]))
        return contents
    }

    private var namesDirectoryURL: URL { folder.appendingPathComponent("names", isDirectory: true) }
    private static func shardFileName(_ index: Int) -> String { (index < 16 ? "0" : "") + String(index, radix: 16) + ".json" }
    private func shardURL(_ index: Int) -> URL { folder.appendingPathComponent("bases", isDirectory: true).appendingPathComponent(Self.shardFileName(index)) }
    private func nameShardURL(_ index: Int) -> URL { namesDirectoryURL.appendingPathComponent(Self.shardFileName(index)) }

    // MARK: Files

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.dataEncodingStrategy = .base64
        return encoder
    }()

    static let decoder: JSONDecoder = {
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

    private func readDataStrict(at url: URL) throws -> Data {
        try beforeReadFile?(url)
        return try Data(contentsOf: url)
    }

    private func writeAtomically(_ data: Data, to url: URL) throws {
        try beforeWriteFile?(url)
        guard writtenFolders != nil else {
            // `.atomic` writes a temporary file and renames it into place.
            return try data.write(to: url, options: .atomic)
        }
        try SyncBaseJournal.replace(url, with: data)
        writtenFolders?.insert(url.deletingLastPathComponent())
    }

    private func removeIfPresent(_ url: URL) throws {
        if fileManager.fileExists(atPath: url.path) {
            try beforeRemoveFile?(url)
            try fileManager.removeItem(at: url)
        }
    }
}
