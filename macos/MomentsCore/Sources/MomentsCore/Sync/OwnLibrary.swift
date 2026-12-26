// high-risk: sharing: whose photos a folder import makes, and whether this device has read them all
import Foundation

/// What a folder import must know about this person's own library, kept in the
/// sync folder so that it is known without a connection.
public enum OwnLibrary {
    private static func personFile(root: URL) -> URL { root.appendingPathComponent("own-photos-of") }
    public static let readFileName = "own-library-read"

    /// The person whose photos this device imports: the name of their account's
    /// state folder, which never says who they are. Nil while no account is
    /// known. Like the device's ID it is never backed up or restored.
    public static func person(root: URL) -> String? {
        guard let data = try? Data(contentsOf: personFile(root: root)) else { return nil }
        let name = String(decoding: data, as: UTF8.self)
        return name.hasPrefix("account-") ? name : nil
    }

    public static func setPerson(accountID: String, root: URL) throws {
        let name = SyncStateStore.accountFolder(root: root, accountID: accountID).lastPathComponent
        guard person(root: root) != name else { return }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(name.utf8).write(to: personFile(root: root), options: .atomic)
    }

    /// The person signed out of iCloud. Offline is no reason to forget them.
    public static func forgetPerson(root: URL) throws {
        let file = personFile(root: root)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        try FileManager.default.removeItem(at: file)
    }

    /// The own zone was read to its end and nothing in it was missed. Kept in
    /// that engine's state folder, and forgotten with its progress when the
    /// library is restored or starts empty.
    public static func noteRead(in engineFolder: URL) throws {
        let file = engineFolder.appendingPathComponent(readFileName)
        guard !FileManager.default.fileExists(atPath: file.path) else { return }
        try Data().write(to: file, options: .atomic)
    }

    /// Whether this device has read the whole library of ``person(root:)``.
    public static func wasRead(root: URL) -> Bool {
        guard let person = person(root: root) else { return false }
        let folder = SyncStateStore.engineFolder(accountFolder: root.appendingPathComponent(person, isDirectory: true), space: .own)
        return FileManager.default.fileExists(atPath: folder.appendingPathComponent(readFileName).path)
    }
}

/// A folder import on a new or emptied Mac waits until the person's own
/// library has come from iCloud: before, it cannot know which of the files are
/// there already. It goes on when nothing new has come for a while, so that it
/// never waits for good, offline for instance.
///
/// One wait serves the folders that wait in one line: the next does not wait
/// again for what did not come. Only the time an import really asked counts,
/// not the time between two of them.
public struct OwnLibraryWait: Sendable {
    public static let patience: TimeInterval = 120
    /// The most that counts between two questions, asked about every second.
    static let longestPause: TimeInterval = 5

    private var batches: Int?
    private var askedAt: TimeInterval = 0
    private var quiet: TimeInterval = 0

    public init() {}

    /// `batches`: how many batches of changes iCloud has brought; any other
    /// number than before is news. `now`: a clock that never jumps, in seconds.
    public mutating func isOver(wasRead: Bool, batches count: Int, now: TimeInterval) -> Bool {
        if wasRead { return true }
        if count == batches {
            quiet += min(max(0, now - askedAt), Self.longestPause)
        } else {
            batches = count
            quiet = 0
        }
        askedAt = now
        return quiet >= Self.patience
    }
}
