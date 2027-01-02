// high-risk: sharing: server versions not yet in their shard files
import Foundation

/// The server versions changed since the 256 shard files of `bases/` were last
/// written, in one file beside them that only grows (``SyncStateStore``).
///
/// One line per version: a checksum of the rest, then the record's key and its
/// version, or no version once it is gone. The newest line of a record counts
/// and wins over its shard. A flush adds its lines and puts them on disk before
/// it returns. Once the file is large, or the app starts again, the lines go
/// into the shards, and only when those are on disk does the file go: a stop anywhere in between leaves
/// lines that say again what a shard already holds.
///
/// A stop while lines are added can leave a broken end. It is skipped, as the
/// flush never finished, and cut off before the next line goes in.
struct SyncBaseJournal {
    struct Line: Codable {
        var key: SyncRecordKey
        /// Nil: the version was removed.
        var entry: SyncStateStore.BaseEntry?
    }

    static let fileName = "changes.journal"

    let url: URL
    /// The newest line of each record as on disk, without its checksum.
    private var lines: [Int: [SyncRecordKey: Data]] = [:]
    /// The hashed or keyed record names the lines bring, for `names/`.
    private(set) var recordNames: [SyncRecordKey: String] = [:]
    /// Where the last whole line ends.
    private(set) var length = 0
    private var lengthOnDisk = 0
    /// Whether the folder is known to name the file on disk, too.
    private var isInFolder = false
    /// Something before the last whole line can't be read, so the file is not
    /// added to any more: what can be read goes into the shards.
    private(set) var isDamaged = false

    var shards: Set<Int> { Set(lines.keys) }
    func holds(shard: Int) -> Bool { lines[shard] != nil }

    /// Throws when the file is there but can't be read: it must never pass for
    /// an empty one.
    init(folder: URL) throws {
        url = folder.appendingPathComponent(Self.fileName)
        try read()
    }

    private mutating func read() throws {
        lines = [:]
        recordNames = [:]
        length = 0
        isDamaged = false
        lengthOnDisk = 0
        let data: Data
        do { data = try Data(contentsOf: url) } catch where Self.isMissing(error) { return }
        lengthOnDisk = data.count
        var start: Int = data.startIndex
        var skipped = false
        while let end: Int = data[start...].firstIndex(of: 0x0A) {
            if let body: Data = Self.checked(data[start..<end]) {
                // A whole line that makes no sense was written by another
                // version of the app: that is not a broken end, so it throws.
                let line: Line = try SyncStateStore.decoder.decode(Line.self, from: body)
                note(line, body)
                length = end + 1
                if skipped { isDamaged = true }
            } else {
                skipped = true
            }
            start = end + 1
        }
    }

    /// Whether another store wrote to the file since this one last did, or it
    /// was taken away. What is there now has been read then.
    mutating func readAgainIfChanged() throws -> Bool {
        let size: Int = try Self.size(of: url)
        guard size != lengthOnDisk else { return false }
        try read()
        return true
    }

    /// Adds `changes` and puts them on disk.
    mutating func append(_ changes: [Line]) throws {
        var data = Data()
        var added: [(Line, Data)] = []
        for change in changes {
            let body: Data = try SyncStateStore.encoder.encode(change)
            data.append(Data(Self.checksum(body).utf8))
            data.append(0x20)
            data.append(body)
            data.append(0x0A)
            added.append((change, body))
        }
        if !FileManager.default.fileExists(atPath: url.path) {
            isInFolder = false
            try Data().write(to: url, options: .withoutOverwriting)
        }
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        // Until all of it is on disk, the next try reads the file again.
        lengthOnDisk = -1
        try handle.truncate(atOffset: UInt64(length))
        try handle.seek(toOffset: UInt64(length))
        try handle.write(contentsOf: data)
        try Self.putOnDisk(handle.fileDescriptor)
        if !isInFolder { try Self.putOnDisk(url.deletingLastPathComponent()) }
        isInFolder = true
        length += data.count
        lengthOnDisk = length
        for (line, body) in added { note(line, body) }
    }

    private mutating func note(_ line: Line, _ body: Data) {
        lines[SyncStateStore.shardIndex(line.key), default: [:]][line.key] = body
        recordNames[line.key] = line.entry.map(\.recordName).flatMap { SyncStateStore.isMapped($0) ? $0 : nil }
    }

    /// Brings what was read from a shard file up to date.
    func apply(to contents: inout [String: SyncStateStore.BaseEntry], shard: Int) throws {
        for (key, body) in lines[shard] ?? [:] {
            contents[SyncStateStore.storageKey(key)] = try SyncStateStore.decoder.decode(Line.self, from: body).entry
        }
    }

    /// The shards on disk hold every line now.
    mutating func remove() throws {
        do { try FileManager.default.removeItem(at: url) } catch where Self.isMissing(error) {}
        forget()
        // An old file that came back after a power cut would undo newer shards.
        try Self.putOnDisk(url.deletingLastPathComponent())
    }

    /// The folder is gone, or about to go.
    mutating func forget() {
        lines = [:]
        recordNames = [:]
        length = 0
        lengthOnDisk = 0
        isDamaged = false
    }

    // MARK: Lines and the disk

    private static func checked(_ line: Data) -> Data? {
        guard line.count > 17, line[line.startIndex + 16] == 0x20 else { return nil }
        let body = Data(line.dropFirst(17))
        return line.prefix(16).elementsEqual(checksum(body).utf8) ? body : nil
    }

    private static func checksum(_ data: Data) -> String {
        let raw = String(SyncDigest.value(data), radix: 16)
        return String(repeating: "0", count: 16 - raw.count) + raw
    }

    private static func size(of url: URL) throws -> Int {
        do {
            return try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int ?? 0
        } catch where isMissing(error) { return 0 }
    }

    private static func isMissing(_ error: Error) -> Bool {
        let code: CocoaError.Code? = (error as? CocoaError)?.code
        return code == .fileReadNoSuchFile || code == .fileNoSuchFile
    }

    /// Puts the whole new file on disk before it takes the old one's place.
    static func replace(_ url: URL, with data: Data) throws {
        let new: URL = url.appendingPathExtension("new")
        do {
            try data.write(to: new)
            try putOnDisk(new)
            guard rename(new.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch {
            try? FileManager.default.removeItem(at: new)
            throw error
        }
    }

    /// Puts a file or folder on disk, so that whatever is written afterwards
    /// never gets there without it, also when the power goes.
    static func putOnDisk(_ url: URL) throws {
        let descriptor: Int32 = open(url.path, O_RDONLY)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        try putOnDisk(descriptor)
    }

    private static func putOnDisk(_ descriptor: Int32) throws {
        #if canImport(Darwin)
        // `fsync` leaves it in the drive's own cache, in any order. Not every
        // volume knows this.
        if fcntl(descriptor, F_BARRIERFSYNC) == 0 { return }
        #endif
        guard fsync(descriptor) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}
