// high-risk: sharing: says with which iCloud account the library on a Mac may sync
import Foundation

/// Whose library a Mac has. The Mac keeps it when another Apple Account signs
/// in, and nothing may go into that account's iCloud by itself. Kept in the
/// sync folder as the name of the account's state folder, which never says who
/// it is. Never backed up or restored.
public enum LibraryAccount {
    public enum Answer: Equatable, Sendable {
        /// It is this account's library.
        case maySync
        /// It is this account's, which was not written down yet (``set(accountID:root:)``).
        case adopt
        /// Nothing is in it: it is this account's from now on (``takeOver(accountID:root:)``).
        case takeOver
        case anothersLibrary
    }

    private static func file(root: URL) -> URL { root.appendingPathComponent("library-account") }

    private static func name(_ accountID: String, root: URL) -> String {
        SyncStateStore.accountFolder(root: root, accountID: accountID).lastPathComponent
    }

    /// Nil: never written down. Throws when that can't be told.
    private static func kept(root: URL) throws -> String? {
        guard FileManager.default.fileExists(atPath: file(root: root).path) else { return nil }
        let name = String(decoding: try Data(contentsOf: file(root: root)), as: UTF8.self)
        return name.hasPrefix("account-") ? name : nil
    }

    private static func keep(_ name: String, root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(name.utf8).write(to: file(root: root), options: .atomic)
    }

    /// For a library from before this was kept: what ``OwnLibrary`` says,
    /// written down before a sign-out makes it forget.
    public static func keepLast(root: URL) throws {
        if try kept(root: root) == nil, let person = OwnLibrary.person(root: root) { try keep(person, root: root) }
    }

    public static func set(accountID: String, root: URL) throws {
        try keep(name(accountID, root: root), root: root)
    }

    /// The person goes on with this library in another account. That account
    /// may have shared it earlier: the folder says so to
    /// ``SyncStateStore/formerPartner(among:fileManager:)`` when its settings are gone.
    public static func move(to accountID: String, root: URL) throws {
        let folder: URL = SyncStateStore.accountFolder(root: root, accountID: accountID)
        if !SyncStateStore.isInNoShare(accountFolder: folder) {
            _ = try SyncStateStore(folder: SyncStateStore.engineFolder(accountFolder: folder, role: .participant))
        }
        try takeOver(accountID: accountID, root: root)
    }

    /// From here on the library is this account's. What the account last synced
    /// on this Mac was another library: read as this one's progress, it would
    /// take things out of this library or out of iCloud. So it goes first, and
    /// a stop in the middle leaves the library where it was.
    public static func takeOver(accountID: String, root: URL) throws {
        try SyncStateStore.forgetProgress(accountFolder: SyncStateStore.accountFolder(root: root, accountID: accountID))
        try set(accountID: accountID, root: root)
    }

    /// Whether the library may sync with the account signed in now. Ask before
    /// that account's own folder is made. An empty library has nothing to keep
    /// back.
    public static func ask(accountID: String, root: URL, libraryIsEmpty: () throws -> Bool) throws -> Answer {
        try keepLast(root: root)
        if let kept = try kept(root: root) {
            if kept == name(accountID, root: root) { return .maySync }
        } else if syncedLast(accountID: accountID, root: root) {
            return .adopt
        }
        return try libraryIsEmpty() ? .takeOver : .anothersLibrary
    }

    /// For a library from before this was kept, signed out before the update:
    /// whether no account synced it yet, or this one was the last.
    private static func syncedLast(accountID: String, root: URL) -> Bool {
        let own: String = name(accountID, root: root)
        guard FileManager.default.fileExists(atPath: root.path) else { return true }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return false }
        let others: [String] = names.filter { $0.hasPrefix("account-") && $0 != own }
        if others.isEmpty { return true }
        guard names.contains(own), let mine = lastWritten(own, root: root) else { return false }
        return others.allSatisfy { (other: String) -> Bool in
            guard let theirs = lastWritten(other, root: root) else { return false }
            return theirs < mine
        }
    }

    /// When something in an account's state folder was last written.
    private static func lastWritten(_ name: String, root: URL) -> Date? {
        let folder: URL = root.appendingPathComponent(name, isDirectory: true)
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return nil }
        var last: Date?
        for case let file as URL in files {
            guard let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { continue }
            if last.map({ $0 < date }) ?? true { last = date }
        }
        return last
    }

    /// Whether the person may be offered to go on with this library in the
    /// account signed in now. Not while an account it was used with is in a
    /// share: whoever is in it must notice nothing. Not when `zones`, the names
    /// of what the account has in iCloud, show a library: the two would mix for
    /// good.
    public static func mayMove(to accountID: String, root: URL, zones: [String]) -> Bool {
        guard zones.allSatisfy({ $0 == "_defaultZone" }),
              let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return false }
        let own: String = name(accountID, root: root)
        return names.filter { $0.hasPrefix("account-") && $0 != own }.allSatisfy { (name: String) -> Bool in
            SyncStateStore.isInNoShare(accountFolder: root.appendingPathComponent(name, isDirectory: true))
        }
    }
}
