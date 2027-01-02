// high-risk: sharing: which save of the library the sync progress was written for
import Foundation

/// One save of the library: its number in the store's history, and when it
/// was made. Both, since a store put back from an earlier day can reach the
/// same number again with other saves.
public struct LibrarySave: Codable, Equatable, Sendable {
    public var number: Int64
    public var time: Double

    public init(number: Int64, time: Double) {
        self.number = number
        self.time = time
    }
}

/// The note beside the sync progress that says which save of the library it
/// belongs to. The server versions say what this library and iCloud both had,
/// so they mean something only beside that library or a later one. The newest
/// save is noted before server versions are written
/// (``SyncLocalStore/willSaveServerVersions()``); a library that does not
/// hold it is an older or another one.
public struct LibraryNote: Codable, Equatable, Sendable {
    /// The newest save, wherever the store keeps it.
    public var newest: LibrarySave
    /// The newest save in the store's main file alone, without its log: a
    /// main file put back beside a log left over from later still seems to
    /// hold `newest`, which is in the log.
    public var inMainFile: LibrarySave?

    public init(newest: LibrarySave, inMainFile: LibrarySave? = nil) {
        self.newest = newest
        self.inMainFile = inMainFile
    }

    static let fileName = "library-save.json"

    private static func file(_ root: URL) -> URL { root.appendingPathComponent(fileName) }

    /// Nil without a note: before the first one, and after
    /// ``SyncStateStore/forgetProgressAfterRestore(root:restoredAt:rebuildingEmptyLibrary:fileManager:indexedCircleIDs:)``.
    public static func read(root: URL) throws -> LibraryNote? {
        guard FileManager.default.fileExists(atPath: file(root).path) else { return nil }
        return try JSONDecoder().decode(LibraryNote.self, from: Data(contentsOf: file(root)))
    }

    /// Does nothing on a device that never synced.
    public func write(root: URL) throws {
        guard FileManager.default.fileExists(atPath: root.path), (try? Self.read(root: root)) != self else { return }
        try JSONEncoder().encode(self).write(to: Self.file(root), options: .atomic)
    }

    public static func remove(root: URL, fileManager: FileManager = .default) throws {
        guard fileManager.fileExists(atPath: file(root).path) else { return }
        try fileManager.removeItem(at: file(root))
    }

    /// Whether the progress under `root` belongs to another library than the
    /// one `holds` asks. A note that can't be read counts as another's: that
    /// costs reading iCloud once more, the other mistake costs memories. What
    /// `holds` can't find out is thrown on.
    public static func isOfAnotherLibrary(root: URL, holds: (LibraryNote) throws -> Bool) throws -> Bool {
        let note: LibraryNote?
        do { note = try read(root: root) } catch { return true }
        guard let note else { return false }
        return try !holds(note)
    }
}
