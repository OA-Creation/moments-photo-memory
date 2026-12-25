import Foundation
import MomentsCore
import SwiftData

/// The iPhone's own library on disk: the same store and models as the Mac
/// (`MomentsPersistence`), in the app's own folder. It is a copy iCloud can
/// always fill again, so it stays out of the phone's backups, and it belongs
/// to one iCloud account: when another account signs in, it is moved aside,
/// never deleted, and a new library starts (`LibraryOwnership`).
@MainActor
struct PhoneLibrary {
    /// The folder holding the store, its companions, its sync state and
    /// any library moved aside (`Backups/`).
    let folder: URL

    var storeURL: URL { folder.appending(path: "Moments.store") }
    /// The account the library belongs to, beside the store. Its name
    /// starts with the store's, so moving the store set aside takes it
    /// along (`MomentsPersistence.backUpStoreSet`).
    var ownerURL: URL { folder.appending(path: "Moments.store-owner") }
    /// The same mark again, which stays behind when the store set moves: what
    /// is left beside it (the drawn films, or everything the app had not yet
    /// moved when it was closed) is still that account's, never the next one's.
    var ownerCopyURL: URL { folder.appending(path: "library-owner") }

    /// The library of this app on this phone.
    static func live() -> PhoneLibrary {
        PhoneLibrary(folder: MomentsPersistence.defaultStoreFolder())
    }

    /// Makes the folder and keeps it out of the phone's backups.
    func prepare() throws {
        TestDataIsolationGuard.assertSafeFileURL(folder, purpose: "PhoneLibrary")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url: URL = folder
        try url.setResourceValues(values)
    }

    var isExcludedFromBackup: Bool {
        (try? folder.resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup ?? false
    }

    /// The account mark the library carries, if any.
    var owner: String? { mark(at: ownerURL) ?? mark(at: ownerCopyURL) }

    private func mark(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }

    /// Same store-replacement boundary as the translation cache. Capture once
    /// after opening and marking the store so an old session cannot follow a
    /// replacement library at the same path.
    func inboxGeneration(defaults: UserDefaults) -> String? {
        let identity = TranslationLibraryIdentity.capture(storeFolder: folder, defaults: defaults)
        guard identity.storeFileNumber != nil, identity.storeCreationTimestamp != nil else { return nil }
        return PhoneAccount.mark(of: identity.stableSerialized)
    }

    func mark(owner: String) throws {
        try Data(owner.utf8).write(to: ownerURL, options: .atomic)
        try Data(owner.utf8).write(to: ownerCopyURL, options: .atomic)
    }

    /// The sync state of every account, kept beside the store
    /// (`SharingController.stateRoot`).
    var syncStateURL: URL { SharingController.stateRoot(storeFolder: folder) }

    /// What belongs to this library besides the store set: its sync state
    /// (what it has sent and fetched), the previews of the shared photos,
    /// and the photo replica's launch snapshot. They move aside with it.
    var companionURLs: [URL] {
        [
            syncStateURL,
            folder.appending(path: "SharedPreviews", directoryHint: .isDirectory),
            folder.appending(path: "PersonAvatars", directoryHint: .isDirectory),
            folder.appending(path: VoiceCachePolicy.rootFolderName, directoryHint: .isDirectory),
            folder.appending(path: storeURL.lastPathComponent + ".replica"),
        ]
    }

    /// The films this account's person had drawn. They go aside with the
    /// library when another account signs in, and stay when only the store
    /// was damaged: iCloud does not have them.
    var drawnFilmsURL: URL { DrawnFilmShelf(library: folder).root }

    /// The songs this account's person imported for their slideshows: treated
    /// like the films, for the same reason.
    var songsURL: URL { SlideshowSongStore.folder(inLibrary: folder) }

    /// Carries out the decision before the store opens. Moving aside puts
    /// the store set and its companions in `Backups/<time>/` beside them,
    /// so the new library fetches everything afresh; returns that folder,
    /// or nil when nothing was there to move.
    @discardableResult
    func apply(_ decision: LibraryOwnership.Decision, now: Date = .now) throws -> URL? {
        // A library marked before there was a copy, or closed between the two.
        if let current = mark(at: ownerURL), current != mark(at: ownerCopyURL) {
            try Data(current.utf8).write(to: ownerCopyURL, options: .atomic)
        }
        switch decision {
        case .keep:
            return nil
        case .adopt(let account):
            try mark(owner: account)
            return nil
        case .moveAside(let account):
            let fileManager = FileManager.default
            let previousOwner: String? = owner
            let present: [URL] = ([storeURL, ownerURL, drawnFilmsURL, songsURL] + companionURLs).filter { (url: URL) -> Bool in fileManager.fileExists(atPath: url.path) }
            var moved: URL?
            if !present.isEmpty {
                // Takes the store, its -wal/-shm, its external storage and
                // the owner mark; makes the folder even when only
                // companions are left.
                let backup: URL = try MomentsPersistence.backUpStoreSet(at: storeURL, now: now)
                do {
                    try moveCompanions(into: backup)
                    for own: URL in [drawnFilmsURL, songsURL] where fileManager.fileExists(atPath: own.path) {
                        try fileManager.moveItem(at: own, to: backup.appending(path: own.lastPathComponent))
                    }
                } catch {
                    // The old owner's mark goes back beside what is left, so
                    // the next launch moves that aside too instead of a new
                    // library taking it as its own.
                    if let previousOwner {
                        do {
                            try mark(owner: previousOwner)
                        } catch {
                            MomentsLog.error(.backup, "phone-library-owner-not-restored", error: error)
                        }
                    }
                    throw error
                }
                moved = backup
            }
            try mark(owner: account)
            return moved
        }
    }

    /// Opens the store. One SQLite says is damaged is moved aside, never
    /// deleted, and a new one starts (`openWithRecovery`, which records
    /// where it went); its companions follow it, so the new store fetches
    /// everything again instead of trusting the old one's sync state.
    func open(notices: UserDefaults = .standard) throws -> ModelContainer {
        TestDataIsolationGuard.assertSafeFileURL(folder, purpose: "PhoneLibrary")
        let account: String? = owner
        let opened = try MomentsPersistence.openWithRecovery(url: storeURL, notices: notices)
        if let recovery = opened.recovery {
            MomentsLog.notice(.backup, "phone-store-recovered")
            // The mark went with the store, but the films stay, so the new
            // store is this account's too; without it the next account to
            // answer would take both.
            if let account {
                do {
                    try mark(owner: account)
                } catch {
                    MomentsLog.error(.backup, "phone-library-owner-not-restored", error: error)
                }
            }
            do {
                try moveCompanions(into: recovery.backupFolder)
            } catch {
                MomentsLog.error(.backup, "phone-store-companions-not-moved", error: error)
            }
        }
        return opened.container
    }

    private func moveCompanions(into backup: URL) throws {
        let fileManager = FileManager.default
        for url in companionURLs where fileManager.fileExists(atPath: url.path) {
            try fileManager.moveItem(at: url, to: backup.appending(path: url.lastPathComponent))
        }
    }
}
