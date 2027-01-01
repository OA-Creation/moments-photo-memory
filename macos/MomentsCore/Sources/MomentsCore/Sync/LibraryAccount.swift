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
        /// It is this account's from now on: write that down.
        case adopt
        case anothersLibrary
    }

    private static func file(root: URL) -> URL { root.appendingPathComponent("library-account") }

    private static func name(_ accountID: String, root: URL) -> String {
        SyncStateStore.accountFolder(root: root, accountID: accountID).lastPathComponent
    }

    /// Nil: never written down. Throws when that can't be told.
    private static func kept(root: URL) throws -> String? {
        guard FileManager.default.fileExists(atPath: file(root: root).path) else { return nil }
        return String(decoding: try Data(contentsOf: file(root: root)), as: UTF8.self)
    }

    public static func set(accountID: String, root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(name(accountID, root: root).utf8).write(to: file(root: root), options: .atomic)
    }

    /// Whether the library may sync with the account signed in now. Ask before
    /// that account's own folder is made. An empty library has nothing to keep
    /// back.
    public static func ask(accountID: String, root: URL, libraryIsEmpty: () throws -> Bool) throws -> Answer {
        if let kept = try kept(root: root) {
            if kept == name(accountID, root: root) { return .maySync }
        } else if syncedBefore(accountID: accountID, root: root) {
            return .adopt
        }
        return try libraryIsEmpty() ? .adopt : .anothersLibrary
    }

    /// For a library from before this was kept: whether it was this account's
    /// last, or no account's yet.
    private static func syncedBefore(accountID: String, root: URL) -> Bool {
        let own: String = name(accountID, root: root)
        if let person = OwnLibrary.person(root: root) { return person == own }
        guard FileManager.default.fileExists(atPath: root.path) else { return true }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return false }
        let accounts: [String] = names.filter { $0.hasPrefix("account-") }
        return accounts.isEmpty || accounts.contains(own)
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
