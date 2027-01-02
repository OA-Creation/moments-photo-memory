// high-risk: sharing: which photos from others are already in Apple Photos, so none is saved twice or imported as one's own
import Foundation

/// A list on disk that grows by a few rows at a time, without writing the
/// whole list again for each of them.
///
/// `listURL` holds the whole list, and a second file beside it the rows that
/// changed since: one line per save, on disk before ``save(take:putBack:whole:)``
/// returns. Once the second file is as large as the list, the list is written
/// anew and the second file emptied. A row always holds the full present value
/// of its entry, so reading a row again that the list already has changes
/// nothing, and the app may stop between any two steps.
public final class GrowingListFile<List: Codable, Row: Codable>: @unchecked Sendable {
    private let listURL: URL
    private let changesURL: URL
    private let prepare: @Sendable (URL) -> Void
    private let smallestRewrite: Int
    private let lock = NSLock()
    private var listSize = 0
    private var changesSize = 0
    /// False when a file is there but could not be read: it is then kept as
    /// it is, since this list in memory lacks what it holds.
    private var mayRewrite = true
    private var rewriteAbove = 0
    private var written = 0

    /// - Parameter prepare: called with the folder and with each new file.
    public init(listURL: URL, smallestRewrite: Int = 65_536, prepare: @escaping @Sendable (URL) -> Void = { _ in }) {
        TestDataIsolationGuard.assertSafeFileURL(listURL, purpose: "GrowingListFile")
        self.listURL = listURL
        self.changesURL = Self.changesURL(for: listURL)
        self.smallestRewrite = smallestRewrite
        self.prepare = prepare
    }

    public static func changesURL(for listURL: URL) -> URL {
        listURL.deletingPathExtension().appendingPathExtension("changes.jsonl")
    }

    /// All bytes handed to the disk so far.
    public var bytesWritten: Int { lock.withLock { written } }

    /// The list as last written whole, and every row changed since, oldest first.
    public func load() -> (list: List?, changes: [Row]) {
        lock.withLock {
            mayRewrite = true
            var list: List?
            do {
                if let data = try Self.readIfThere(listURL) {
                    listSize = data.count
                    list = try JSONDecoder().decode(List.self, from: data)
                }
            } catch {
                mayRewrite = false
            }
            var rows: [Row] = []
            do {
                let data = try Self.readIfThere(changesURL) ?? Data()
                changesSize = data.count
                // A line cut short by a crash doesn't decode; the save it
                // belonged to never returned.
                for line in data.split(separator: UInt8(ascii: "\n")) {
                    rows += (try? JSONDecoder().decode([Row].self, from: Data(line))) ?? []
                }
            } catch {
                mayRewrite = false
            }
            rewriteAbove = max(smallestRewrite, listSize)
            return (list, rows)
        }
    }

    /// Puts the rows `take` hands over on disk before it returns. `take` is
    /// called while no other save runs, so rows reach the disk in the order
    /// they were taken, and a save that finds nothing left knows another one
    /// has already written it. When the disk refuses, `putBack` gets the rows
    /// again for the next save.
    public func save(take: () -> [Row], putBack: ([Row]) -> Void, whole: () -> List) throws {
        try lock.withLock {
            let rows = take()
            guard !rows.isEmpty else { return }
            do {
                try append(rows)
            } catch {
                putBack(rows)
                throw error
            }
            guard mayRewrite, changesSize > rewriteAbove else { return }
            do {
                try rewrite(whole())
                rewriteAbove = max(smallestRewrite, listSize)
            } catch {
                // Every row is on disk already; try again much later.
                rewriteAbove = changesSize * 2
            }
        }
    }

    /// Throws when the disk would not take another few rows now. It writes a
    /// block behind the last row and takes it away again.
    public func proveRoom() throws {
        try lock.withLock {
            let handle = try openChanges()
            defer { try? handle.close() }
            let end = try handle.seekToEnd()
            let block = Data(repeating: UInt8(ascii: "\n"), count: 4_096)
            defer { try? handle.truncate(atOffset: end) }
            try handle.write(contentsOf: block)
            written += block.count
            try handle.synchronize()
        }
    }

    public func removeFiles() {
        lock.withLock {
            try? FileManager.default.removeItem(at: listURL)
            try? FileManager.default.removeItem(at: changesURL)
            listSize = 0
            changesSize = 0
            mayRewrite = true
            rewriteAbove = smallestRewrite
        }
    }

    private func append(_ rows: [Row]) throws {
        // The line break in front ends a line an earlier failure cut short.
        let line = Data("\n".utf8) + (try JSONEncoder().encode(rows)) + Data("\n".utf8)
        let handle = try openChanges()
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: line)
        try handle.synchronize()
        changesSize += line.count
        written += line.count
    }

    private func openChanges() throws -> FileHandle {
        if !FileManager.default.fileExists(atPath: changesURL.path) {
            try makeFolder()
            try Data().write(to: changesURL, options: .withoutOverwriting)
            prepare(changesURL)
        }
        return try FileHandle(forUpdating: changesURL)
    }

    private func rewrite(_ list: List) throws {
        let data = try JSONEncoder().encode(list)
        try makeFolder()
        let fresh = listURL.appendingPathExtension("new")
        defer { try? FileManager.default.removeItem(at: fresh) }
        try data.write(to: fresh)
        written += data.count
        prepare(fresh)
        let handle = try FileHandle(forUpdating: fresh)
        try handle.synchronize()
        try handle.close()
        guard rename(fresh.path, listURL.path) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        listSize = data.count
        let changes = try FileHandle(forUpdating: changesURL)
        defer { try? changes.close() }
        try changes.truncate(atOffset: 0)
        try changes.synchronize()
        changesSize = 0
    }

    private func makeFolder() throws {
        let folder = listURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        prepare(folder)
    }

    private static func readIfThere(_ url: URL) throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
    }
}
