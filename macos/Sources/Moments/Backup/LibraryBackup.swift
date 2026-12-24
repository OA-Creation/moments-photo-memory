// high-risk: backups: which files a library is, and how they are copied and restored
#if canImport(Darwin)
import Darwin
#endif
import CoreData
import CryptoKit
import Foundation
import MomentsCore
import os
import SQLite3

/// Where one library lives on disk and the files that travel with it.
///
/// A backup is a folder in `Backups/` next to the store:
///
///     Moments.store          a self-contained SQLite copy (no -wal/-shm)
///     .Moments_SUPPORT/      SwiftData's external storage, when there is one
///     VoiceMemories/Own/     own voice memory recordings (APFS-cloned; never Cache/)
///     trip-corrections.jsonl the hand-correction log, when there is one
///     Moments Films/         tiny film JSON scripts & records only (never *.mp4/*.mov)
///     Drawn Films/           the films the person's AI drew, as code (`DrawnFilmShelf`)
///     decisions.plist        choices still kept in user defaults
///     backup.json            written last: what kind, when, which schema
///
/// Original photos are never copied: they stay in their folders or in Photos.
struct LibraryLocation: Sendable {
    var storeURL: URL
    var correctionLogURL: URL
    /// Optional `Moments Films/` directory whose lightweight JSON scripts and
    /// records travel with the 14 rolling backups (excluding video binaries).
    var filmsFolderURL: URL?

    init(storeURL: URL, correctionLogURL: URL, filmsFolderURL: URL? = nil) {
        self.storeURL = storeURL
        self.correctionLogURL = correctionLogURL
        self.filmsFolderURL = filmsFolderURL
    }

    var folder: URL { storeURL.deletingLastPathComponent() }
    var backupsFolder: URL { folder.appending(path: "Backups", directoryHint: .isDirectory) }
    /// Which schema last opened this library, so an upgrade is backed up first.
    var stateURL: URL { folder.appending(path: "library-state.json") }
    /// A restore asked for in Settings, carried out at the next launch before
    /// the store opens.
    var pendingRestoreURL: URL { folder.appending(path: "restore-pending.json") }
    /// Sharing's settings, sync state and this device's sync ID
    /// (`SyncStateStore`). Never backed up; a restore keeps the settings and
    /// this device's ID and forgets how far syncing had got.
    var syncStateFolder: URL { folder.appending(path: "Sync", directoryHint: .isDirectory) }
    /// Films the person's AI drew, code only; they travel with every backup.
    var drawnFilmsFolder: URL { DrawnFilmShelf(library: folder).root }
    /// Parent directory holding `Own/` and `Cache/` voice audio buckets.
    var voiceMemoriesFolder: URL {
        folder.appending(path: VoiceCachePolicy.rootFolderName, directoryHint: .isDirectory)
    }
    /// Own voice memory recordings (`VoiceMemories/Own/`). Backed up via APFS
    /// cloning on Mac and restored atomically with the library; `VoiceMemories/Cache/`
    /// (partner audio and evictable cache) is strictly excluded.
    var ownVoiceMemoriesFolder: URL { LibraryBackup.ownVoiceMemoriesFolder(in: folder) }
    var storeName: String { storeURL.lastPathComponent }
    var supportName: String { "." + storeURL.deletingPathExtension().lastPathComponent + "_SUPPORT" }

    static func defaultFilmsFolderURL() -> URL? {
        #if DEBUG
        if TestDataIsolationGuard.isTestProcess { return nil }
        #endif
        return URL.applicationSupportDirectory.appending(path: "Moments Films", directoryHint: .isDirectory)
    }

    static func live() throws -> LibraryLocation {
        let storeURL = try MomentsPersistence.defaultStoreURL()
        let correctionLogURL = TripCorrectionLog.defaultFileURL()
        TestDataIsolationGuard.assertSafeFileURL(correctionLogURL, purpose: "LibraryBackup")
        return LibraryLocation(
            storeURL: storeURL,
            correctionLogURL: correctionLogURL,
            filmsFolderURL: defaultFilmsFolderURL()
        )
    }
}

/// Library choices that lived in user defaults before schema V9. A backup
/// carries a copy of them. Restoring a backup from before V9 puts the copy
/// back, so the restored store copies its covers, hand-placed photos and
/// People answers in when it opens; from V9 on these are in the store, and
/// only the keys still in user defaults (the editor name) come back.
enum LibraryDecisionKeys {
    static var all: [String] {
        [
            TripAssignmentLocks.defaultsKey,
            TripCoverChoice.defaultsKey,
            EventSuggestions.suggestedDaysKey,
            TripRegrouping.versionKey,
            PeopleDecisionKeys.groups,
            PeopleDecisionKeys.groupMembers,
            PeopleDecisionKeys.groupsSeeded,
            PeopleDecisionKeys.keepSeparate,
            PeopleDecisionKeys.keyFaces,
            PeopleDecisionKeys.questions,
            PeopleDecisionKeys.declinedPairs,
            PeopleDecisionKeys.sameCards,
            PeopleDecisionKeys.groupingVersion,
            PeopleDecisionKeys.relations,
            PeopleDecisionKeys.relationsInferred,
            TripCorrectionLog.editorKey
        ]
    }

    /// Preferences that stay in UserDefaults (never moved into SwiftData's
    /// `LocalDecision` table) yet still travel with library backups and
    /// restores so a new Mac keeps editor and author labels.
    static var defaultsOnlyKeys: [String] {
        [
            TripCorrectionLog.editorKey,
            AuthorNames.myNameKey,
            AuthorNames.partnerNameKey
        ]
    }

    /// Every UserDefaults key written into a backup's `decisions.plist`.
    static var backupKeys: [String] {
        all + [AuthorNames.myNameKey, AuthorNames.partnerNameKey]
    }

    static func snapshot(_ defaults: UserDefaults) -> [String: Any] {
        var values: [String: Any] = [:]
        for key in backupKeys {
            if let value = defaults.object(forKey: key) { values[key] = value }
        }
        return values
    }

    /// Makes `defaults` hold exactly the snapshot: keys missing from it are
    /// removed, so the restored library doesn't keep answers made after it.
    static func apply(_ values: [String: Any], to defaults: UserDefaults, keys: [String] = LibraryDecisionKeys.backupKeys) {
        for key in keys {
            if let value = values[key] {
                defaults.set(value, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
    }
}

enum LibraryBackupError: LocalizedError, Equatable {
    case noStore
    case copyFailed(String)
    case notABackup
    case tooNew
    case diskFull

    var errorDescription: String? {
        switch self {
        case .noStore: return String(localized: "There is no library to back up yet.")
        case .copyFailed: return String(localized: "The library couldn't be copied.")
        case .notABackup: return String(localized: "This folder isn't a Moments backup.")
        case .tooNew: return String(localized: "This backup comes from a newer version of Moments. Update Moments first.")
        case .diskFull: return String(localized: "There isn't enough disk space.")
        }
    }
}

/// What the first launch after a restore tells the person.
struct BackupRestoreNotice: Codable, Equatable {
    static let defaultsKey = "moments.backup.restoreNotice"

    var restoredBackupDate: Date?
    var failure: String?

    static func record(_ notice: BackupRestoreNotice, in defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(notice) else { return }
        defaults.set(data, forKey: defaultsKey)
    }

    static func read(_ defaults: UserDefaults) -> BackupRestoreNotice? {
        guard let data = defaults.data(forKey: defaultsKey) else { return nil }
        return try? JSONDecoder().decode(BackupRestoreNotice.self, from: data)
    }
}

/// Makes, lists, prunes and restores library backups. Every function takes
/// its location, defaults and clock, so tests run on temporary folders only.
enum LibraryBackup {
    static let decisionsFileName = "decisions.plist"
    static let correctionLogFileName = "trip-corrections.jsonl"
    /// Folder inside a backup archive storing only lightweight `.json` scripts
    /// and chapter/character records from `Moments Films/` (never `.mp4`/`.mov`).
    static let filmMetadataFolderName = "Moments Films"
    /// Entry name inside `.restore-staging-*` and `.restore-old-*` holding
    /// `VoiceMemories/Own/` during an atomic restore swap (never touching `Cache/`).
    static let restoreOwnVoiceEntryName = "VoiceMemories-Own"
    /// Resolves `<root>/VoiceMemories/Own/` using `VoiceCachePolicy`'s shared layout.
    static func ownVoiceMemoriesFolder(in root: URL) -> URL {
        root.appending(path: VoiceCachePolicy.rootFolderName, directoryHint: .isDirectory)
            .appending(path: VoiceCachePolicy.ownFolderName, directoryHint: .isDirectory)
    }
    /// The schema from which covers, hand-placed photos and People answers
    /// are kept in the store rather than in user defaults.
    static let decisionsInStoreSchema = "9.0.0"

    /// The schema the running app opens stores with, e.g. "14.0.0".
    static var currentSchemaVersion: String {
        let version = MomentsMigrationPlan.schemas.last?.versionIdentifier ?? SchemaV8.versionIdentifier
        return "\(version.major).\(version.minor).\(version.patch)"
    }

    static var appVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "unknown"
    }

    // MARK: Making a backup

    /// Copies the library into a new folder in `Backups/` and prunes old
    /// automatic backups. The copy is made in a hidden folder and renamed
    /// only when it is complete, so a half-made backup is never listed.
    /// Safe while the app has the store open: SQLite's backup API reads one
    /// consistent snapshot, the write-ahead log included.
    @discardableResult
    static func makeBackup(
        _ kind: BackupKind,
        location: LibraryLocation,
        defaults: UserDefaults,
        now: Date = .now,
        schemaVersion: String = LibraryBackup.currentSchemaVersion,
        protecting protected: Set<String> = []
    ) throws -> URL {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: location.storeURL.path) else { throw LibraryBackupError.noStore }
        try fileManager.createDirectory(at: location.backupsFolder, withIntermediateDirectories: true)
        // Never fill the disk the live store writes to: a copy needs room
        // for itself and a margin left over.
        if let free = freeSpace(at: location.backupsFolder), free < librarySize(location) + spaceMargin {
            throw LibraryBackupError.diskFull
        }
        let incoming = location.backupsFolder.appending(path: ".incoming-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: incoming, withIntermediateDirectories: true)
        do {
            let modified = sourceModifiedAt(location)
            let support = location.folder.appending(path: location.supportName, directoryHint: .isDirectory)
            let copiedSupport = incoming.appending(path: location.supportName, directoryHint: .isDirectory)
            // External blobs are copied before and after the database: a blob
            // deleted while the snapshot is taken is in the first pass, one
            // added meanwhile in the second, so the snapshot finds its blobs
            // (short of one created and deleted again between the passes).
            if fileManager.fileExists(atPath: support.path) {
                try fileManager.copyItem(at: support, to: copiedSupport)
            }
            let backupOwnVoice = ownVoiceMemoriesFolder(in: incoming)
            if VoiceCachePolicy.shouldIncludeInLibraryBackup(bucket: .own) {
                try validateContainedPath(location.ownVoiceMemoriesFolder, within: location.folder)
                if pathStat(at: location.ownVoiceMemoriesFolder) != nil {
                    guard isDirectoryNotSymlink(at: location.ownVoiceMemoriesFolder) else {
                        throw LibraryBackupError.copyFailed("own voice path is not a directory")
                    }
                    try cloneOwnVoiceMemories(
                        from: location.ownVoiceMemoriesFolder,
                        sourceRoot: location.folder,
                        to: backupOwnVoice,
                        destinationRoot: incoming,
                        overwriteExisting: true,
                        ignoreVanishedSource: true
                    )
                }
            }
            let copiedStore = incoming.appending(path: location.storeName)
            try copyDatabase(from: location.storeURL, to: copiedStore)
            if fileManager.fileExists(atPath: support.path) {
                try copyMissingItems(from: support, to: copiedSupport)
            }
            if VoiceCachePolicy.shouldIncludeInLibraryBackup(bucket: .own) {
                try validateContainedPath(location.ownVoiceMemoriesFolder, within: location.folder)
                if isDirectoryNotSymlink(at: location.ownVoiceMemoriesFolder) {
                    try cloneOwnVoiceMemories(
                        from: location.ownVoiceMemoriesFolder,
                        sourceRoot: location.folder,
                        to: backupOwnVoice,
                        destinationRoot: incoming,
                        overwriteExisting: false,
                        ignoreVanishedSource: true
                    )
                }
            }
            if fileManager.fileExists(atPath: location.correctionLogURL.path) {
                try fileManager.copyItem(at: location.correctionLogURL, to: incoming.appending(path: correctionLogFileName))
            }
            if let filmsFolder = location.filmsFolderURL,
               fileManager.fileExists(atPath: filmsFolder.path) {
                try copyLightweightFilmMetadata(
                    from: filmsFolder,
                    to: incoming.appending(path: filmMetadataFolderName, directoryHint: .isDirectory)
                )
            }
            // A film that cannot be read must not cost the library its backup.
            do {
                try DrawnFilmShelf.copyFilms(from: location.drawnFilmsFolder, to: DrawnFilmShelf(library: incoming).root)
            } catch let error where !isDiskFull(error) {
                MomentsLog.error(.backup, "backup-drawn-films-failed", error: error)
            }
            let decisions = try PropertyListSerialization.data(fromPropertyList: LibraryDecisionKeys.snapshot(defaults), format: .binary, options: 0)
            try decisions.write(to: incoming.appending(path: decisionsFileName), options: .atomic)
            let counts = countRows(in: copiedStore)
            // Switching the private snapshot from WAL to DELETE can leave
            // SQLite's transient index behind even after both handles close.
            // Clean only our unpublished copy, never a selected backup.
            let shm = URL(fileURLWithPath: copiedStore.path + "-shm")
            if pathStat(at: shm) != nil { try fileManager.removeItem(at: shm) }
            // SQLite's backup API folds committed WAL pages into copiedStore.
            // Never publish an unexpected journal beside that snapshot.
            for suffix in ["-wal", "-journal"] {
                let sidecar = URL(fileURLWithPath: copiedStore.path + suffix)
                if let info = pathStat(at: sidecar) {
                    guard info.st_size == 0 else { throw LibraryBackupError.copyFailed("unexpected journal") }
                    try fileManager.removeItem(at: sidecar)
                }
            }
            var manifest = BackupManifest(
                kind: kind,
                createdAt: now,
                appVersion: appVersion,
                schemaVersion: schemaVersion,
                photoCount: counts.photos,
                memoryCount: counts.memories,
                sourceModifiedAt: modified
            )
            manifest.storeFiles = [location.storeName: try fingerprint(copiedStore)]
            try manifest.encoded().write(to: incoming.appending(path: BackupManifest.fileName), options: .atomic)

            var destination = location.backupsFolder.appending(path: BackupPolicy.folderName(for: kind, at: now), directoryHint: .isDirectory)
            var suffix = 2
            while fileManager.fileExists(atPath: destination.path) {
                destination = location.backupsFolder.appending(path: BackupPolicy.folderName(for: kind, at: now) + " \(suffix)", directoryHint: .isDirectory)
                suffix += 1
            }
            try fileManager.moveItem(at: incoming, to: destination)
            prune(location: location, protecting: protected, preferKeeping: destination.lastPathComponent)
            return destination
        } catch {
            // Only our own unfinished copy is removed; nothing of the library.
            try? fileManager.removeItem(at: incoming)
            if isDiskFull(error) { throw LibraryBackupError.diskFull }
            throw error
        }
    }

    /// The daily backup, made only when none was made today and the library
    /// changed since the newest one. Returns the new folder, if any.
    @discardableResult
    static func backUpDailyIfDue(location: LibraryLocation, defaults: UserDefaults, now: Date = .now, calendar: Calendar = .current) throws -> URL? {
        guard FileManager.default.fileExists(atPath: location.storeURL.path) else { return nil }
        let newest = BackupPolicy.newest(list(location: location))?.manifest
        guard BackupPolicy.isDailyDue(newest: newest, currentSourceModifiedAt: sourceModifiedAt(location), now: now, calendar: calendar) else { return nil }
        return try makeBackup(.daily, location: location, defaults: defaults, now: now)
    }

    /// Before a build with a newer schema opens the library, keep a copy of
    /// it as it was. Also runs once on the first launch of a build that makes
    /// backups, so every library has one from the start. A failure is logged
    /// and the launch goes on: the store itself is never touched here.
    @discardableResult
    static func backUpBeforeUpgradeIfNeeded(location: LibraryLocation, defaults: UserDefaults, now: Date = .now, schemaVersion: String = LibraryBackup.currentSchemaVersion) -> URL? {
        let storeExists = FileManager.default.fileExists(atPath: location.storeURL.path)
        guard BackupPolicy.needsUpgradeBackup(lastOpenedSchema: lastOpenedSchema(location), currentSchema: schemaVersion, storeExists: storeExists) else { return nil }
        do {
            return try makeBackup(.beforeUpgrade, location: location, defaults: defaults, now: now, schemaVersion: lastOpenedSchema(location) ?? schemaVersion)
        } catch {
            MomentsLog.error(.backup, "upgrade-backup-failed", error: error)
            return nil
        }
    }

    // MARK: Library state

    private struct LibraryState: Codable {
        var lastOpenedSchema: String
    }

    static func lastOpenedSchema(_ location: LibraryLocation) -> String? {
        guard let data = try? Data(contentsOf: location.stateURL) else { return nil }
        return (try? JSONDecoder().decode(LibraryState.self, from: data))?.lastOpenedSchema
    }

    /// Called once the store opened with the current schema.
    static func recordOpened(location: LibraryLocation, schemaVersion: String = LibraryBackup.currentSchemaVersion) {
        guard lastOpenedSchema(location) != schemaVersion,
              let data = try? JSONEncoder().encode(LibraryState(lastOpenedSchema: schemaVersion)) else { return }
        try? data.write(to: location.stateURL, options: .atomic)
    }

    // MARK: Listing and pruning

    /// Every finished backup in `Backups/`. Folders without `backup.json`
    /// (unfinished copies, or the older "couldn't open" copies) are left out.
    static func list(location: LibraryLocation) -> [BackupEntry] {
        let fileManager = FileManager.default
        guard let names = try? fileManager.contentsOfDirectory(atPath: location.backupsFolder.path) else { return [] }
        return names.compactMap { name -> BackupEntry? in
            guard !name.hasPrefix("."),
                  let manifest = readManifest(in: location.backupsFolder.appending(path: name, directoryHint: .isDirectory)) else { return nil }
            return BackupEntry(folderName: name, manifest: manifest)
        }
    }

    static func readManifest(in folder: URL) -> BackupManifest? {
        guard let data = try? Data(contentsOf: folder.appending(path: BackupManifest.fileName)) else { return nil }
        return try? BackupManifest.decode(data)
    }

    static func prune(location: LibraryLocation, protecting protected: Set<String> = [], preferKeeping: String? = nil) {
        for name in BackupPolicy.foldersToPrune(list(location: location), protected: protected, preferKeeping: preferKeeping) {
            do {
                try FileManager.default.removeItem(at: location.backupsFolder.appending(path: name, directoryHint: .isDirectory))
            } catch {
                MomentsLog.error(.backup, "prune-failed", error: error)
            }
        }
    }

    // MARK: Restoring

    private struct PendingRestore: Codable {
        var backupPath: String
    }

    /// Checks a backup folder and remembers it, so the next launch restores
    /// it before the store opens. The running app's store is left alone.
    static func scheduleRestore(from backupFolder: URL, location: LibraryLocation, schemaVersion: String = LibraryBackup.currentSchemaVersion) throws {
        try validate(backupFolder, schemaVersion: schemaVersion)
        let data = try JSONEncoder().encode(PendingRestore(backupPath: backupFolder.path))
        try FileManager.default.createDirectory(at: location.folder, withIntermediateDirectories: true)
        try data.write(to: location.pendingRestoreURL, options: .atomic)
    }

    static func hasPendingRestore(location: LibraryLocation) -> Bool {
        FileManager.default.fileExists(atPath: location.pendingRestoreURL.path)
    }

    @discardableResult
    static func validate(_ backupFolder: URL, schemaVersion: String = LibraryBackup.currentSchemaVersion) throws -> BackupManifest {
        guard let manifest = readManifest(in: backupFolder),
              FileManager.default.fileExists(atPath: backupFolder.appending(path: "Moments.store").path) else {
            throw LibraryBackupError.notABackup
        }
        switch BackupPolicy.restoreCheck(manifest, currentSchema: schemaVersion) {
        case .ok: return manifest
        case .tooNew: throw LibraryBackupError.tooNew
        case .unreadable: throw LibraryBackupError.notABackup
        }
    }

    /// Runs at launch, before the store opens. Saves the current library as
    /// a "before restore" backup, then swaps the backup's files in. If any
    /// step fails the current library stays exactly as it was, and the next
    /// launch says why. Returns the notice it recorded.
    @discardableResult
    static func performPendingRestore(location: LibraryLocation, defaults: UserDefaults, now: Date = .now, schemaVersion: String = LibraryBackup.currentSchemaVersion) -> BackupRestoreNotice? {
        let fileManager = FileManager.default
        guard let data = try? Data(contentsOf: location.pendingRestoreURL) else { return nil }
        // Removed first, so a restore that crashes is not retried at every launch.
        try? fileManager.removeItem(at: location.pendingRestoreURL)
        guard let pending = try? JSONDecoder().decode(PendingRestore.self, from: data) else {
            let notice = BackupRestoreNotice(restoredBackupDate: nil, failure: LibraryBackupError.notABackup.localizedDescription)
            BackupRestoreNotice.record(notice, in: defaults)
            return notice
        }
        let backupFolder = URL(fileURLWithPath: pending.backupPath, isDirectory: true)
        // The backup being restored may be one of ours: it must survive the
        // pruning that saving the current library triggers.
        let ownFolder = backupFolder.standardizedFileURL.deletingLastPathComponent().path == location.backupsFolder.standardizedFileURL.path
        let protected: Set<String> = ownFolder ? [backupFolder.lastPathComponent] : []
        let notice: BackupRestoreNotice
        do {
            let manifest = try validate(backupFolder, schemaVersion: schemaVersion)
            let staging = location.folder.appending(path: ".restore-staging-\(UUID().uuidString)")
            defer { try? fileManager.removeItem(at: staging) }
            try stageBackup(backupFolder, manifest: manifest, in: staging, location: location)
            if fileManager.fileExists(atPath: location.storeURL.path) {
                try makeBackup(.beforeRestore, location: location, defaults: defaults, now: now, schemaVersion: lastOpenedSchema(location) ?? schemaVersion, protecting: protected)
            }
            // How far sharing had synced describes the library being
            // replaced. Kept with an older store, the next sync would read
            // records made after the backup as deleted here and delete them
            // for the other person too. So it is forgotten, and sharing
            // fetches everything again and merges; nothing is deleted. The
            // sharing settings stay, so sharing goes on by itself (before,
            // a restore turned it off without a word). Done before anything
            // else changes, so a crash or a failure can't leave the old state
            // next to the restored store; if it fails, nothing is restored.
            // If the restore fails later, the library in place simply syncs
            // from the start again.
            try SyncStateStore.forgetProgressAfterRestore(root: location.syncStateFolder, restoredAt: now)
            // Before V9 these choices lived only in user defaults, and a
            // restored V8 store copies them in when it opens; from V9 on they
            // are in the restored store, and only what is still in user
            // defaults comes back. Applied before the swap, so a crash in
            // between never leaves a restored older store to copy in today's
            // choices; a failed swap puts the previous values back.
            let keys: [String] = BackupPolicy.isSchema(manifest.schemaVersion, olderThan: LibraryBackup.decisionsInStoreSchema)
                ? LibraryDecisionKeys.backupKeys
                : LibraryDecisionKeys.backupKeys.filter { !LibraryDecisions.movedKeys.contains($0) }
            var previous: [String: Any]?
            if let decisions = try? Data(contentsOf: backupFolder.appending(path: decisionsFileName)),
               let values = try? PropertyListSerialization.propertyList(from: decisions, format: nil) as? [String: Any] {
                previous = LibraryDecisionKeys.snapshot(defaults)
                LibraryDecisionKeys.apply(values, to: defaults, keys: keys)
            }
            // The photos in the backup's Recently Deleted get their 30 days
            // from now. Noted before the swap too, so a crash in between
            // never opens the restored library without it.
            let restoredBefore: Date? = RecentlyDeleted.libraryRestoredAt(defaults)
            defaults.set(now, forKey: RecentlyDeleted.libraryRestoredAtKey)
            do {
                try swapIn(staging: staging, location: location)
            } catch {
                if let previous { LibraryDecisionKeys.apply(previous, to: defaults, keys: keys) }
                defaults.set(restoredBefore, forKey: RecentlyDeleted.libraryRestoredAtKey)
                throw error
            }
            // A new Mac has no correction log yet; an existing one keeps its
            // newer entries.
            let backupLog = backupFolder.appending(path: correctionLogFileName)
            if !fileManager.fileExists(atPath: location.correctionLogURL.path), fileManager.fileExists(atPath: backupLog.path) {
                try? fileManager.createDirectory(at: location.correctionLogURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? fileManager.copyItem(at: backupLog, to: location.correctionLogURL)
            }
            // Restore missing film scripts and records without overwriting
            // newer local files or touching local `.mp4` renders.
            let backupFilms = backupFolder.appending(path: filmMetadataFolderName, directoryHint: .isDirectory)
            if let filmsFolder = location.filmsFolderURL,
               fileManager.fileExists(atPath: backupFilms.path) {
                try? restoreMissingLightweightFilmMetadata(from: backupFilms, to: filmsFolder)
            }
            // The same for drawn films, each one whole.
            do {
                try DrawnFilmShelf.copyFilms(from: DrawnFilmShelf(library: backupFolder).root, to: location.drawnFilmsFolder)
            } catch {
                MomentsLog.error(.backup, "restore-drawn-films-failed", error: error)
            }
            // The backup itself is the copy from before any migration, so the
            // restored store needs no extra "before update" backup.
            if let data = try? JSONEncoder().encode(LibraryState(lastOpenedSchema: schemaVersion)) {
                try? data.write(to: location.stateURL, options: .atomic)
            }
            notice = BackupRestoreNotice(restoredBackupDate: manifest.createdAt, failure: nil)
        } catch {
            MomentsLog.error(.backup, "restore-failed", error: error)
            notice = BackupRestoreNotice(restoredBackupDate: readManifest(in: backupFolder)?.createdAt, failure: error.localizedDescription)
        }
        BackupRestoreNotice.record(notice, in: defaults)
        return notice
    }

    /// Validate a separate copy: opening SwiftData can migrate the database,
    /// checkpoint its WAL and keep files open beyond the container's lifetime.
    /// The bytes installed below come from the unchanged staging directory.
    private static func validateStore(in staging: URL, manifest: BackupManifest, location: LibraryLocation) throws {
        let fm = FileManager.default
        let probe = location.folder.appending(path: ".restore-staging-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: probe) }
        try fm.copyItem(at: staging, to: probe)
        let url = probe.appending(path: location.storeName)
        try checkIntegrity(at: url)
        let counts = countRows(in: url)
        guard manifest.photoCount == nil || manifest.photoCount == counts.photos,
              manifest.memoryCount == nil || manifest.memoryCount == counts.memories else {
            throw LibraryBackupError.notABackup
        }
        let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(
            ofType: NSSQLiteStoreType, at: url, options: nil
        )
        // V2 is the first migratable library. In particular, don't let the
        // legacy demo path turn a V1 store into an empty successful restore.
        guard let hashes = metadata[NSStoreModelVersionHashesKey] as? [String: Data],
              ["MediaItem", "Memory", "Favorite", "Trip"].allSatisfy({ hashes[$0] != nil }) else {
            throw LibraryBackupError.notABackup
        }
        let container = try MomentsPersistence.makeContainer(url: url)
        try withExtendedLifetime(container) {
            try checkExternalData(at: url, support: probe.appending(path: location.supportName))
        }
    }

    /// Opening a container doesn't fault in external fields. Read the two
    /// external attributes from the migrated snapshot without materializing
    /// faces. Core Data stores a file reference as 0x02, UUID, NUL. Inline
    /// values need no support directory. Never use an unchecked path from SQL.
    private static func checkExternalData(at url: URL, support: URL) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw LibraryBackupError.notABackup
        }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = "SELECT ZEMBEDDING, ZCROPDATA FROM ZFACEOBSERVATION"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw LibraryBackupError.notABackup
        }
        let directory = support.appending(path: "_EXTERNAL_DATA")
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return }
            guard step == SQLITE_ROW else { throw LibraryBackupError.notABackup }
            for column: Int32 in 0...1 {
                guard let bytes = sqlite3_column_blob(statement, column) else { continue }
                let value = UnsafeRawBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, column)))
                guard value.first == 2 else { continue }
                guard value.count == 38, value.last == 0 else {
                    throw LibraryBackupError.notABackup
                }
                let name = String(decoding: value.dropFirst().dropLast(), as: UTF8.self)
                guard UUID(uuidString: name) != nil,
                      isRegularFileNotSymlink(at: directory.appending(path: name)) else {
                    throw LibraryBackupError.notABackup
                }
            }
        }
    }

    private static func checkIntegrity(at url: URL) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            throw LibraryBackupError.notABackup
        }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "PRAGMA integrity_check", -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW, let result = sqlite3_column_text(statement, 0),
              String(cString: result) == "ok", sqlite3_step(statement) == SQLITE_DONE,
              sqlite3_exec(db, "SELECT 1 FROM ZMEDIAITEM, ZFAVORITE, ZMEMORY, ZTRIP LIMIT 0", nil, nil, nil) == SQLITE_OK else {
            throw LibraryBackupError.notABackup
        }
    }

    private static func fingerprint(_ url: URL) throws -> BackupManifest.StoreFile {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        var size: Int64 = 0
        while let chunk = try file.read(upToCount: 1_048_576), !chunk.isEmpty {
            hash.update(data: chunk)
            size += Int64(chunk.count)
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        return BackupManifest.StoreFile(size: size, sha256: digest)
    }

    private static func stageBackup(_ backupFolder: URL, manifest: BackupManifest, in staging: URL, location: LibraryLocation) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: false)
        // Select files only from the manifest, never from directory contents.
        // A legacy backup has no evidence binding any sidecar to its store.
        let store = "Moments.store"
        // A matching digest cannot make an unfinished transaction safe.
        // Never let SQLite recover a rollback journal from a backup.
        let journal = backupFolder.appending(path: store + "-journal")
        if let info = pathStat(at: journal) {
            guard isRegularFileNotSymlink(at: journal), info.st_size == 0 else {
                throw LibraryBackupError.notABackup
            }
        }
        let suffixes = ["", "-wal", "-journal", "-shm"]
        let inventory = manifest.storeFiles
        if let inventory {
            guard inventory[store] != nil,
                  Set(inventory.keys).isSubset(of: suffixes.map({ store + $0 })) else {
                throw LibraryBackupError.notABackup
            }
        }
        for suffix in suffixes {
            let name = store + suffix
            let expected = inventory?[name]
            guard suffix.isEmpty || expected != nil else { continue }
            let source = backupFolder.appending(path: name)
            if suffix == "-journal" {
                guard let expected, expected.size == 0, isRegularFileNotSymlink(at: source),
                      try fingerprint(source) == expected else { throw LibraryBackupError.notABackup }
                continue
            }
            let staged = staging.appending(path: location.storeName + suffix)
            guard isRegularFileNotSymlink(at: source) else { throw LibraryBackupError.notABackup }
            try fileManager.copyItem(at: source, to: staged)
            if let expected {
                guard isRegularFileNotSymlink(at: staged), try fingerprint(staged) == expected else {
                    throw LibraryBackupError.notABackup
                }
                // SHM is a transient index. SQLite rebuilds it from the verified WAL.
                if suffix == "-shm" { try fileManager.removeItem(at: staged) }
            }
        }
        let backupSupport = backupFolder.appending(path: ".Moments_SUPPORT", directoryHint: .isDirectory)
        if pathStat(at: backupSupport) != nil {
            guard isDirectoryNotSymlink(at: backupSupport) else { throw LibraryBackupError.notABackup }
            let support = staging.appending(path: location.supportName, directoryHint: .isDirectory)
            try fileManager.copyItem(at: backupSupport, to: support)
            try rejectLinks(in: support)
        }
        try validateStore(in: staging, manifest: manifest, location: location)

        // Stage own voice recordings (`VoiceMemories/Own/`) into the same
        // volume's staging folder before touching the live library, validating
        // containment and refusing any symlink on either source or destination.
        let stagedOwnVoice = staging.appending(path: restoreOwnVoiceEntryName, directoryHint: .isDirectory)
        if VoiceCachePolicy.shouldIncludeInLibraryBackup(bucket: .own) {
            let backupOwnVoice = ownVoiceMemoriesFolder(in: backupFolder)
            try validateContainedPath(backupOwnVoice, within: backupFolder)
            if pathStat(at: backupOwnVoice) != nil {
                guard isDirectoryNotSymlink(at: backupOwnVoice) else {
                    throw LibraryBackupError.copyFailed("backup own voice path is not a directory")
                }
                try validateContainedPath(location.ownVoiceMemoriesFolder, within: location.folder)
                if pathStat(at: location.voiceMemoriesFolder) != nil, !isDirectoryNotSymlink(at: location.voiceMemoriesFolder) {
                    throw LibraryBackupError.copyFailed("library VoiceMemories path is not a directory")
                }
                if pathStat(at: location.ownVoiceMemoriesFolder) != nil, !isDirectoryNotSymlink(at: location.ownVoiceMemoriesFolder) {
                    throw LibraryBackupError.copyFailed("library own voice path is not a directory")
                }
                try fileManager.createDirectory(at: stagedOwnVoice, withIntermediateDirectories: true)
                if isDirectoryNotSymlink(at: location.ownVoiceMemoriesFolder) {
                    try copyOwnVoiceTree(
                        from: location.ownVoiceMemoriesFolder,
                        sourceRoot: location.folder,
                        to: stagedOwnVoice,
                        destinationRoot: staging,
                        overwriteExisting: true,
                        ignoreVanishedSource: false,
                        rejectSourceSymlinks: true
                    )
                }
                try copyOwnVoiceTree(
                    from: backupOwnVoice,
                    sourceRoot: backupFolder,
                    to: stagedOwnVoice,
                    destinationRoot: staging,
                    overwriteExisting: true,
                    ignoreVanishedSource: false,
                    rejectSourceSymlinks: true
                )
            }
        }
    }

    private static func rejectLinks(in folder: URL) throws {
        for item in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            if isDirectoryNotSymlink(at: item) {
                try rejectLinks(in: item)
            } else if !isRegularFileNotSymlink(at: item) {
                throw LibraryBackupError.notABackup
            }
        }
    }

    /// The difference between these sets records absences too: e.g. the
    /// incoming support folder must disappear if the old library had none.
    private struct RestoreJournal: Codable {
        let original: Set<String>
        let incoming: Set<String>
        var installing = false
    }

    private static let journalName = "restore.json"

    private static func storeEntry(_ name: String, location: LibraryLocation) -> Bool {
        name == location.storeName || name.hasPrefix(location.storeName + "-") || name == location.supportName
    }

    private static func liveEntry(_ name: String, location: LibraryLocation) throws -> URL {
        if name == restoreOwnVoiceEntryName {
            try validateContainedPath(location.ownVoiceMemoriesFolder, within: location.folder)
            return location.ownVoiceMemoriesFolder
        }
        guard storeEntry(name, location: location), !name.contains("/"), !name.contains("\0") else {
            throw LibraryBackupError.notABackup
        }
        return location.folder.appending(path: name)
    }

    /// Move the database first on the way out and last on the way in.
    /// All renames stay on the library volume. Tests snapshot each boundary.
    static func swapIn(
        staging: URL, location: LibraryLocation,
        move: (URL, URL) throws -> Void = FileManager.default.moveItem(at:to:)
    ) throws {
        let fm = FileManager.default
        let aside = location.folder.appending(path: ".restore-old-\(UUID().uuidString)")
        let incoming = Set(try fm.contentsOfDirectory(atPath: staging.path))
        var original = Set(try fm.contentsOfDirectory(atPath: location.folder.path).filter {
            storeEntry($0, location: location)
        })
        if incoming.contains(restoreOwnVoiceEntryName), isDirectoryNotSymlink(at: location.ownVoiceMemoriesFolder) {
            original.insert(restoreOwnVoiceEntryName)
        }
        var journal = RestoreJournal(original: original, incoming: incoming)
        // Publish the journal together with the aside. If writing it fails
        // or is interrupted, only disposable staging files are left behind.
        let prepared = staging.appending(path: "aside")
        try fm.createDirectory(at: prepared, withIntermediateDirectories: false)
        try JSONEncoder().encode(journal).write(to: prepared.appending(path: journalName), options: .atomic)
        try fm.moveItem(at: prepared, to: aside)
        let store = location.storeName
        do {
            if original.contains(store) {
                try move(location.storeURL, aside.appending(path: store))
            }
            for name in original.sorted() where name != store {
                try move(liveEntry(name, location: location), aside.appending(path: name))
            }
            // Until this phase ends every original must be in the aside.
            // A live WAL during installation can only be the incoming one.
            journal.installing = true
            try JSONEncoder().encode(journal).write(to: aside.appending(path: journalName), options: .atomic)
            for name in incoming.sorted() where name != store {
                let target = try liveEntry(name, location: location)
                if name == restoreOwnVoiceEntryName {
                    try fm.createDirectory(at: location.voiceMemoriesFolder, withIntermediateDirectories: true)
                }
                try move(staging.appending(path: name), target)
            }
            try move(staging.appending(path: store), location.storeURL)
        } catch {
            try recover(aside: aside, location: location)
            throw error
        }
        try? retire(aside)
    }

    /// Never let a partial recursive deletion resemble an interrupted swap.
    private static func retire(_ aside: URL) throws {
        let retired = aside.deletingLastPathComponent().appending(path: ".restore-staging-\(UUID().uuidString)")
        try FileManager.default.moveItem(at: aside, to: retired)
        try? FileManager.default.removeItem(at: retired)
    }

    // MARK: Leftovers

    /// A failure must reach the launch gate before SwiftData can create a
    /// new store or open one with only some of its original companions.
    static func cleanUpLeftovers(location: LibraryLocation) throws {
        let fm = FileManager.default
        if let names = try? fm.contentsOfDirectory(atPath: location.backupsFolder.path) {
            for name in names where name.hasPrefix(".incoming-") {
                try? fm.removeItem(at: location.backupsFolder.appending(path: name))
            }
        }
        let names = try fm.contentsOfDirectory(atPath: location.folder.path)
        for name in names where name.hasPrefix(".restore-staging-") {
            try? fm.removeItem(at: location.folder.appending(path: name))
        }
        for name in names.sorted() where name.hasPrefix(".restore-old-") {
            try recover(aside: location.folder.appending(path: name), location: location)
        }
    }

    private static func recover(aside: URL, location: LibraryLocation) throws {
        let fm = FileManager.default
        guard isDirectoryNotSymlink(at: aside) else { throw LibraryBackupError.notABackup }
        let entries = Set(try fm.contentsOfDirectory(atPath: aside.path))
        let store = location.storeName
        let live = pathStat(at: location.storeURL) != nil
        if live && !isRegularFileNotSymlink(at: location.storeURL) { throw LibraryBackupError.notABackup }
        var journal: RestoreJournal
        if entries.contains(journalName) {
            let url = aside.appending(path: journalName)
            guard isRegularFileNotSymlink(at: url) else { throw LibraryBackupError.notABackup }
            journal = try JSONDecoder().decode(RestoreJournal.self, from: Data(contentsOf: url))
            guard entries.subtracting([journalName]).isSubset(of: journal.original),
                  journal.incoming.contains(store) else { throw LibraryBackupError.notABackup }
        } else {
            // Older releases moved files in directory order. A live database
            // alone does not mean that its WAL or external files stayed put.
            guard live || entries.contains(store) || entries.isEmpty else { throw LibraryBackupError.noStore }
            journal = RestoreJournal(original: entries, incoming: [])
        }
        if live && (entries.contains(store) || (entries.contains(journalName) && !journal.original.contains(store))) {
            try retire(aside)
            return
        }
        if journal.installing {
            guard journal.original.isSubset(of: entries) else {
                throw LibraryBackupError.copyFailed("missing original during restore")
            }
            // Remove *all* incoming companions before returning any originals.
            // A restart repeats this loop or sees only original files live.
            for name in journal.incoming.sorted() where name != store {
                let target = try liveEntry(name, location: location)
                if pathStat(at: target) != nil { try fm.removeItem(at: target) }
            }
            journal.installing = false
            try JSONEncoder().encode(journal).write(to: aside.appending(path: journalName), options: .atomic)
        }
        for name in journal.original.sorted() where name != store {
            let target = try liveEntry(name, location: location)
            if entries.contains(name) {
                guard !isSymbolicLink(at: aside.appending(path: name)) else { throw LibraryBackupError.notABackup }
                if pathStat(at: target) != nil {
                    // Legacy partial rollback with two competing copies:
                    // neither is safe to discard while the old DB is live.
                    guard !live else { throw LibraryBackupError.copyFailed("ambiguous restore companion") }
                    try fm.removeItem(at: target)
                }
                if name == restoreOwnVoiceEntryName {
                    try fm.createDirectory(at: location.voiceMemoriesFolder, withIntermediateDirectories: true)
                }
                try fm.moveItem(at: aside.appending(path: name), to: target)
            } else {
                guard pathStat(at: target) != nil, !isSymbolicLink(at: target) else {
                    throw LibraryBackupError.copyFailed("missing restore companion")
                }
            }
        }
        if entries.contains(store) {
            guard isRegularFileNotSymlink(at: aside.appending(path: store)) else { throw LibraryBackupError.notABackup }
            try fm.moveItem(at: aside.appending(path: store), to: location.storeURL)
        } else if journal.original.contains(store) && !live {
            throw LibraryBackupError.noStore
        }
        try retire(aside)
    }

    // MARK: Files

    /// Room left over after a backup, so the live store can still write.
    static let spaceMargin: Int64 = 200 * 1_024 * 1_024

    static func freeSpace(at url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    /// The bytes a backup will take: the store, its log and external blobs.
    static func librarySize(_ location: LibraryLocation) -> Int64 {
        let fileManager = FileManager.default
        var total: Int64 = 0
        for url in [location.storeURL, URL(fileURLWithPath: location.storeURL.path + "-wal")] {
            total += Int64((try? fileManager.attributesOfItem(atPath: url.path))?[.size] as? Int ?? 0)
        }
        let support = location.folder.appending(path: location.supportName, directoryHint: .isDirectory)
        if let walker = fileManager.enumerator(at: support, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let file as URL in walker {
                total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            }
        }
        if let filmsFolder = location.filmsFolderURL,
           fileManager.fileExists(atPath: filmsFolder.path) {
            total += lightweightFilmMetadataSize(in: filmsFolder)
        }
        total += DrawnFilmShelf.size(of: location.drawnFilmsFolder)
        if VoiceCachePolicy.shouldIncludeInLibraryBackup(bucket: .own),
           (try? validateContainedPath(location.ownVoiceMemoriesFolder, within: location.folder)) != nil,
           isDirectoryNotSymlink(at: location.ownVoiceMemoriesFolder) {
            total += ownVoiceMemoriesSize(in: location.ownVoiceMemoriesFolder, within: location.folder)
        }
        return total
    }

    /// Clones own voice recordings from `VoiceMemories/Own/` into a backup
    /// archive using APFS copy-on-write cloning when supported (falling back
    /// to standard file copy across volumes), enforcing strict root containment
    /// and never following symlinks or touching `VoiceMemories/Cache/`.
    static func cloneOwnVoiceMemories(
        from source: URL,
        sourceRoot: URL,
        to destination: URL,
        destinationRoot: URL,
        overwriteExisting: Bool = true,
        ignoreVanishedSource: Bool = false
    ) throws {
        try copyOwnVoiceTree(
            from: source,
            sourceRoot: sourceRoot,
            to: destination,
            destinationRoot: destinationRoot,
            overwriteExisting: overwriteExisting,
            ignoreVanishedSource: ignoreVanishedSource,
            rejectSourceSymlinks: false
        )
    }

    private static func copyOwnVoiceTree(
        from source: URL,
        sourceRoot: URL,
        to destination: URL,
        destinationRoot: URL,
        overwriteExisting: Bool,
        ignoreVanishedSource: Bool,
        rejectSourceSymlinks: Bool
    ) throws {
        let canonicalSource = try validateContainedPath(source, within: sourceRoot)
        let canonicalDestination = try validateContainedPath(destination, within: destinationRoot)
        let fileManager = FileManager.default
        let names: [String]
        do {
            names = try fileManager.contentsOfDirectory(atPath: canonicalSource.path)
        } catch {
            if ignoreVanishedSource && pathStat(at: canonicalSource) == nil { return }
            throw error
        }
        for name in names where !name.hasPrefix(".") {
            let from = canonicalSource.appending(path: name)
            let to = canonicalDestination.appending(path: name)
            if isSymbolicLink(at: from) {
                if rejectSourceSymlinks {
                    throw LibraryBackupError.copyFailed("symlink refused at \(name)")
                }
                continue
            }
            _ = try validateContainedPath(from, within: sourceRoot)
            _ = try validateContainedPath(to, within: destinationRoot)

            if isDirectoryNotSymlink(at: from) {
                if pathStat(at: to) != nil && !isDirectoryNotSymlink(at: to) {
                    throw LibraryBackupError.copyFailed("destination is not a directory at \(name)")
                }
                try copyOwnVoiceTree(
                    from: from,
                    sourceRoot: sourceRoot,
                    to: to,
                    destinationRoot: destinationRoot,
                    overwriteExisting: overwriteExisting,
                    ignoreVanishedSource: ignoreVanishedSource,
                    rejectSourceSymlinks: rejectSourceSymlinks
                )
            } else if isRegularFileNotSymlink(at: from) {
                let targetStat = pathStat(at: to)
                let targetExists = targetStat != nil
                if !overwriteExisting && targetExists { continue }
                if targetExists && !isRegularFileNotSymlink(at: to) {
                    throw LibraryBackupError.copyFailed("destination is not a regular file at \(name)")
                }
                try validateContainedPath(canonicalDestination, within: destinationRoot)
                try fileManager.createDirectory(at: canonicalDestination, withIntermediateDirectories: true)
                // Re-verify canonical containment after directory creation.
                _ = try validateContainedPath(to, within: destinationRoot)
                let staged = canonicalDestination.appending(path: ".\(name).stage-\(UUID().uuidString)")
                do {
                    try cloneOrCopyFile(from: from, to: staged)
                    if targetExists {
                        _ = try fileManager.replaceItemAt(to, withItemAt: staged)
                    } else {
                        try fileManager.moveItem(at: staged, to: to)
                    }
                } catch {
                    try? fileManager.removeItem(at: staged)
                    if ignoreVanishedSource && pathStat(at: from) == nil { continue }
                    throw error
                }
            }
        }
    }

    /// Validates that `target` stays strictly inside `root` (or equals `root`)
    /// and that no existing component from `root` down to `target` is a symlink
    /// (including dangling symlinks). Returns the canonicalized URL of `target`.
    @discardableResult
    private static func validateContainedPath(_ target: URL, within root: URL) throws -> URL {
        guard !target.pathComponents.contains("..") else {
            throw LibraryBackupError.copyFailed("invalid path component")
        }
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let rootPath = canonicalRoot.path
        let rootPrefix = rootPath == "/" ? "/" : rootPath + "/"

        let standardizedRoot = root.standardizedFileURL.path
        let standardizedTarget = target.standardizedFileURL.path
        let standardizedPrefix = standardizedRoot == "/" ? "/" : standardizedRoot + "/"

        let relativePath: String
        if standardizedTarget == standardizedRoot {
            relativePath = ""
        } else if standardizedTarget.hasPrefix(standardizedPrefix) {
            relativePath = String(standardizedTarget.dropFirst(standardizedPrefix.count))
        } else if standardizedTarget == rootPath {
            relativePath = ""
        } else if standardizedTarget.hasPrefix(rootPrefix) {
            relativePath = String(standardizedTarget.dropFirst(rootPrefix.count))
        } else {
            throw LibraryBackupError.copyFailed("path escapes root")
        }

        var current = canonicalRoot
        for component in relativePath.split(separator: "/").map(String.init) {
            guard component != "." && component != ".." else {
                throw LibraryBackupError.copyFailed("invalid path component")
            }
            current = current.appending(path: component)
            if isSymbolicLink(at: current) {
                throw LibraryBackupError.copyFailed("symlink refused at \(component)")
            }
        }

        let canonicalTarget = current.resolvingSymlinksInPath().standardizedFileURL
        let targetPath = canonicalTarget.path
        guard targetPath == rootPath || targetPath.hasPrefix(rootPrefix) else {
            throw LibraryBackupError.copyFailed("resolved path escapes root")
        }
        return canonicalTarget
    }

    private static func pathStat(at url: URL) -> stat? {
        #if canImport(Darwin)
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return info
        #else
        return nil
        #endif
    }

    private static func isSymbolicLink(at url: URL) -> Bool {
        guard let info = pathStat(at: url) else { return false }
        return (info.st_mode & S_IFMT) == S_IFLNK
    }

    private static func isDirectoryNotSymlink(at url: URL) -> Bool {
        guard let info = pathStat(at: url) else { return false }
        return (info.st_mode & S_IFMT) == S_IFDIR
    }

    private static func isRegularFileNotSymlink(at url: URL) -> Bool {
        guard let info = pathStat(at: url) else { return false }
        return (info.st_mode & S_IFMT) == S_IFREG
    }

    private static func cloneOrCopyFile(from source: URL, to destination: URL) throws {
        #if canImport(Darwin)
        if clonefile(source.path, destination.path, UInt32(CLONE_NOFOLLOW)) == 0 {
            return
        }
        let code = errno
        if code == ENOSPC {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        #endif
        try FileManager.default.copyItem(at: source, to: destination)
    }

    private static func ownVoiceMemoriesSize(in folder: URL, within root: URL) -> Int64 {
        guard let canonicalFolder = try? validateContainedPath(folder, within: root),
              isDirectoryNotSymlink(at: canonicalFolder),
              let names = try? FileManager.default.contentsOfDirectory(atPath: canonicalFolder.path) else {
            return 0
        }
        var total: Int64 = 0
        for name in names where !name.hasPrefix(".") {
            let entry = canonicalFolder.appending(path: name)
            guard let info = pathStat(at: entry) else { continue }
            let kind = info.st_mode & S_IFMT
            if kind == S_IFLNK { continue }
            if kind == S_IFDIR {
                total += ownVoiceMemoriesSize(in: entry, within: root)
            } else if kind == S_IFREG {
                total += Int64(info.st_size)
            }
        }
        return total
    }

    /// Copies only tiny JSON metadata files (`script.json`, `record.json`,
    /// `character.json`, `style.json`, manifests) from `Moments Films/`,
    /// strictly excluding `*.mp4`, `*.mov`, `*.zip`, and images.
    static func copyLightweightFilmMetadata(from source: URL, to destination: URL) throws {
        try copyFilmJSONTree(from: source, to: destination, overwriteExisting: true)
    }

    /// Restores missing lightweight JSON film scripts & records from a backup
    /// into `destination` without overwriting existing files or touching videos.
    static func restoreMissingLightweightFilmMetadata(from source: URL, to destination: URL) throws {
        try copyFilmJSONTree(from: source, to: destination, overwriteExisting: false)
    }

    private static func copyFilmJSONTree(from source: URL, to destination: URL, overwriteExisting: Bool) throws {
        let fileManager = FileManager.default
        let names = try fileManager.contentsOfDirectory(atPath: source.path)
        for name in names where !name.hasPrefix(".") {
            let from = source.appending(path: name)
            let to = destination.appending(path: name)
            let values = try? from.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true { continue }
            if values?.isDirectory == true {
                try copyFilmJSONTree(from: from, to: to, overwriteExisting: overwriteExisting)
            } else if values?.isRegularFile == true, FilmFolder.isLightweightBackupMetadataFile(from) {
                if !overwriteExisting && fileManager.fileExists(atPath: to.path) {
                    continue
                }
                try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
                if overwriteExisting && fileManager.fileExists(atPath: to.path) {
                    try fileManager.removeItem(at: to)
                }
                try fileManager.copyItem(at: from, to: to)
            }
        }
    }

    private static func lightweightFilmMetadataSize(in folder: URL) -> Int64 {
        let fileManager = FileManager.default
        guard let enumerator = fileManager.enumerator(
            at: folder,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  values.isSymbolicLink != true,
                  values.isRegularFile == true,
                  FilmFolder.isLightweightBackupMetadataFile(file) else { continue }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }

    /// Copies whatever exists under `source` but not yet under `destination`.
    static func copyMissingItems(from source: URL, to destination: URL) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
        for name in try fileManager.contentsOfDirectory(atPath: source.path) {
            let from = source.appending(path: name)
            let to = destination.appending(path: name)
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: from.path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue {
                try copyMissingItems(from: from, to: to)
            } else if !fileManager.fileExists(atPath: to.path) {
                do {
                    try fileManager.copyItem(at: from, to: to)
                } catch {
                    // Deleted after it was listed: the first pass has it if
                    // the snapshot refers to it. Any other failure counts.
                    if fileManager.fileExists(atPath: from.path) { throw error }
                }
            }
        }
    }

    // MARK: SQLite

    /// A consistent, self-contained copy of the store through SQLite's backup
    /// API: one step copies every page under a single read snapshot, so
    /// writes from the running app never tear it.
    static func copyDatabase(from source: URL, to destination: URL) throws {
        var sourceDB: OpaquePointer?
        guard sqlite3_open_v2(source.path, &sourceDB, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(sourceDB)
            throw LibraryBackupError.copyFailed("open source")
        }
        defer { sqlite3_close(sourceDB) }
        sqlite3_busy_timeout(sourceDB, 5_000)
        var destinationDB: OpaquePointer?
        guard sqlite3_open_v2(destination.path, &destinationDB, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else {
            sqlite3_close(destinationDB)
            throw LibraryBackupError.copyFailed("open destination")
        }
        defer { sqlite3_close(destinationDB) }
        guard let backup = sqlite3_backup_init(destinationDB, "main", sourceDB, "main") else {
            throw LibraryBackupError.copyFailed(String(cString: sqlite3_errmsg(destinationDB)))
        }
        var result: Int32 = SQLITE_OK
        var attempts = 0
        repeat {
            result = sqlite3_backup_step(backup, -1)
            if result == SQLITE_BUSY || result == SQLITE_LOCKED {
                attempts += 1
                sqlite3_sleep(100)
            }
        } while (result == SQLITE_OK || result == SQLITE_BUSY || result == SQLITE_LOCKED) && attempts < 100
        sqlite3_backup_finish(backup)
        if result == SQLITE_FULL { throw LibraryBackupError.diskFull }
        guard result == SQLITE_DONE else { throw LibraryBackupError.copyFailed("step \(result)") }
        // One file, no -wal beside it: easy to copy to another Mac.
        guard sqlite3_exec(destinationDB, "PRAGMA journal_mode=DELETE", nil, nil, nil) == SQLITE_OK else {
            throw LibraryBackupError.copyFailed("journal_mode")
        }
    }

    /// Photos (not in Recently Deleted) and memories, for the restore list.
    static func countRows(in storeURL: URL) -> (photos: Int?, memories: Int?) {
        var database: OpaquePointer?
        guard sqlite3_open_v2(storeURL.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(database)
            return (nil, nil)
        }
        defer { sqlite3_close(database) }
        func scalar(_ sql: String) -> Int? {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
            return Int(sqlite3_column_int64(statement, 0))
        }
        let photos = scalar("SELECT COUNT(*) FROM ZMEDIAITEM WHERE ZDELETEDAT IS NULL") ?? scalar("SELECT COUNT(*) FROM ZMEDIAITEM")
        return (photos, scalar("SELECT COUNT(*) FROM ZMEMORY"))
    }

    /// The newest modification date of the store and its write-ahead log.
    static func sourceModifiedAt(_ location: LibraryLocation) -> Date? {
        let candidates = [location.storeURL, URL(fileURLWithPath: location.storeURL.path + "-wal")]
        return candidates.compactMap { url -> Date? in
            (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        }.max()
    }

    private static func isDiskFull(_ error: Error) -> Bool {
        if let backupError = error as? LibraryBackupError, backupError == .diskFull { return true }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteOutOfSpaceError { return true }
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOSPC) { return true }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return underlying.domain == NSPOSIXErrorDomain && underlying.code == Int(ENOSPC)
        }
        return false
    }
}
