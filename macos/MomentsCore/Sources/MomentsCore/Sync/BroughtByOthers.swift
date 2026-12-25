// high-risk: sharing: remembers what other people's zones brought, so that it reaches nobody else
import Foundation

/// What other people made in this library, by ID, and the names they gave
/// places. A note stays when the thing is deleted: what this person wrote
/// about it must not go to somebody else then either.
///
/// One list per account, for both engines (``list(accountFolder:)``). It
/// only grows, and a restore leaves it alone. A line is on disk before the
/// library gets the thing; every look at the whole library
/// (``note(_:me:lookup:)``) adds what a backup brought.
public final class BroughtByOthers: @unchecked Sendable {
    static let fileName = "brought-by-others.jsonl"
    private struct Line: Codable { var key: String, accounts: [String] }

    private let lock = NSLock(), file: URL?
    private var makers: [String: Set<String>] = [:]
    /// Lines not on disk yet, and where the last whole one there ends.
    private var unsaved = Data(), end: UInt64?

    private static let registry = NSLock()
    nonisolated(unsafe) private static var lists: [String: BroughtByOthers] = [:]

    public static func list(accountFolder: URL) -> BroughtByOthers {
        let file = accountFolder.appendingPathComponent(fileName)
        return registry.withLock {
            let list = lists[file.path] ?? BroughtByOthers(file: file)
            lists[file.path] = list
            return list
        }
    }

    /// Without a file it remembers until it is gone.
    public init(file: URL? = nil) { self.file = file }

    /// False for a list that is there and can't be read. It is left as it is
    /// and tried again each time; `moments-shared` stays shut meanwhile
    /// (``KnownGuests/waitsFor``).
    public var isReadable: Bool { lock.withLock { read() } }

    private func read() -> Bool {
        guard end == nil, let file else { return true }
        do {
            var data = Data()
            do { data = try Data(contentsOf: file) } catch CocoaError.fileReadNoSuchFile {}
            // The app ended while it wrote the last line: the library did not get that thing.
            let whole = data[..<(data.lastIndex(of: 10).map { $0 + 1 } ?? 0)]
            for line in try whole.split(separator: 10).map({ try JSONDecoder().decode(Line.self, from: $0) }) {
                makers[line.key, default: []].formUnion(line.accounts)
            }
            end = UInt64(whole.count)
            return true
        } catch { return false }
    }

    /// Call it before the library is saved, and don't save that if it throws.
    /// It has nothing to do unless an earlier write failed.
    public func save() throws { try lock.withLock(write) }

    private func write() throws {
        guard let file, !unsaved.isEmpty else { return }
        guard read(), let end else { throw CocoaError(.fileReadCorruptFile) }
        if !FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
        }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.truncate(atOffset: end)
        try handle.write(contentsOf: unsaved)
        self.end = end + UInt64(unsaved.count)
        unsaved = Data()
    }

    private func add(_ found: [(key: String, accounts: Set<String>)]) {
        lock.withLock {
            _ = read()
            for (key, accounts) in found where !accounts.isSubset(of: makers[key] ?? []) {
                makers[key, default: []].formUnion(accounts)
                guard file != nil, let line = try? JSONEncoder().encode(Line(key: key, accounts: accounts.sorted())) else { continue }
                unsaved += line + [10]
            }
            try? write()
        }
    }

    // MARK: Asking

    /// Whether one of these people made it, or what it rests on. While the
    /// list can't be read, anybody may have.
    func has(_ key: SyncRecordKey, by isTheirs: (String) -> Bool) -> Bool { has(key.description, by: isTheirs) }
    func has(placeNamed name: String, by isTheirs: (String) -> Bool) -> Bool { has(Self.key(ofPlaceNamed: name), by: isTheirs) }

    private func has(_ key: String, by isTheirs: (String) -> Bool) -> Bool {
        lock.withLock { !read() || makers[key]?.contains(where: isTheirs) == true }
    }

    private static func key(ofPlaceNamed name: String) -> String { "place name/" + name }

    // MARK: Noting

    /// Notes what others made of these records, and what rests on it, this
    /// person's words too. For the whole library: at launch after a restore,
    /// before anything can be deleted, and by the views at every snapshot.
    public func note(_ records: [SyncRecord], me: String, lookup: (SyncRecordKey) -> SyncRecord?) {
        func makers(of record: SyncRecord, _ depth: Int = 0) -> Set<String> {
            var found = Set([record.maker].compactMap { $0 }).subtracting([me, SyncAccountMap.localAlias])
            var rests = GuestZoneView.restsOn(record)
            if record.type != .mediaItem { rests += record.tripIDs.map { SyncRecordKey(.trip, $0) } }
            for key in rests where key != record.key && depth < 64 {
                let there = lookup(key)
                if let there { found.formUnion(makers(of: there, depth + 1)) }
                // Gone, or here without a name.
                if there.map({ Self.nameless.contains($0.type) && $0.maker == nil }) ?? true {
                    found.formUnion(lock.withLock { self.makers[key.description] ?? [] })
                }
            }
            return found
        }
        add(records.filter { Self.carriers.contains($0.type) }.flatMap { record -> [(String, Set<String>)] in
            let found = makers(of: record)
            guard !found.isEmpty else { return [] }
            let name = record.type == .place ? record.string("name").map(SharingScopeResolver.placeNoteKey) : nil
            return [(record.key.description, found)] + (name.map { [(Self.key(ofPlaceNamed: $0), found)] } ?? [])
        })
    }

    /// Notes records of one other person, and what went along with them.
    func note(_ keys: Set<SyncRecordKey>, by account: String?) {
        guard let account else { return }
        add(keys.filter { Self.carriers.contains($0.type) }.sorted().map { ($0.description, [account]) })
    }

    /// What something else can rest on.
    private static let carriers: Set<SyncRecordType> = [
        .trip, .mediaItem, .memory, .comment, .photoNote, .placeNote, .collectionMemory, .place, .tag, .userGroup
    ]
    /// The library does not always say who made one of these.
    private static let nameless: Set<SyncRecordType> = [.trip, .place, .tag]
}

extension SyncRecord {
    /// The account that made the record, where it says so. A chapter is its
    /// owner's, whoever typed in it last; a preview rests on its photo.
    var maker: String? { Self.makerField(of: type).flatMap { string($0) } }

    static func makerField(of type: SyncRecordType) -> String? {
        switch type.spec.ownership {
        case .authored(let field), .perAccount(let field): return field
        case .appendOnly: return type.spec.editorField
        case .shared:
            switch type {
            case .mediaItem, .userGroup: return "ownerAccountID"
            case .place, .tag, .mediaTag, .userGroupItem: return type.spec.editorField
            default: return nil
            }
        }
    }

    /// The chapters a record is, is in, or is about.
    var tripIDs: [String] {
        if type == .trip { return [id] }
        if type == .collectionMemory { return string("scopeRaw") == "trip" ? [string("scopeKey")].compactMap { $0 } : [] }
        return type.spec.references.filter { $0.target == .trip }.compactMap { string($0.name) }
    }
}
