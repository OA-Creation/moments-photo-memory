// high-risk: sharing: remembers what other people's zones brought, so that it reaches nobody else
import Foundation

/// Which other people are behind each thing in this library: who made it, or
/// what it is about, and for words on a photo whose copy of it they were
/// written on. That is noted once and stays: when the thing is deleted, and
/// when the photo here becomes another person's copy of the same file.
///
/// One list per account, for both engines (``list(accountFolder:)``). It
/// only grows, and a restore leaves it alone. A line is on disk before the
/// library gets the thing; every look at the whole library (``look(_:me:isOthersTrip:)``)
/// adds what a backup brought.
public final class BroughtByOthers: @unchecked Sendable {
    static let fileName = "brought-by-others.jsonl"
    private struct Line: Codable {
        var key: String, accounts: [String]
    }
    private struct Weak { weak var view: SharedZoneView? }

    private let lock = NSLock(), file: URL?
    private var makers: [String: Set<String>] = [:]
    /// What sees the zones that are open on this device.
    private var views: [Weak] = []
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
    /// and tried again each time. Meanwhile no zone with more people than the
    /// partner can run: there is no view of one (``Unreadable``).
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

    /// Why a view can't be made now.
    public struct Unreadable: Error {}

    func add(_ view: SharedZoneView) throws {
        try lock.withLock {
            guard read() else { throw Unreadable() }
            views = views.filter { $0.view != nil } + [Weak(view: view)]
        }
    }

    /// Call it before the library is saved, and don't save that if it throws.
    /// It has nothing to do unless an earlier write failed or the file is
    /// gone. A list that can't be read is no reason: nothing comes in then.
    public func save() throws { try lock.withLock(write) }

    private func write() throws {
        guard let file else { return }
        guard read(), var end else { return }
        // Somebody took the file away, or put an older one there.
        if end > 0, ((try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? UInt64) ?? 0) < end {
            unsaved = Data(makers.sorted { $0.key < $1.key }.flatMap { line(Line(key: $0.key, accounts: $0.value.sorted())) })
            end = 0
        }
        guard !unsaved.isEmpty else { return }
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

    private func line(_ line: Line) -> Data {
        guard file != nil, let data = try? JSONEncoder().encode(line) else { return Data() }
        return data + [10]
    }

    private func add(_ found: [(key: String, accounts: Set<String>)]) {
        lock.withLock {
            guard read() else { return }
            for (key, accounts) in found where !accounts.isSubset(of: makers[key] ?? []) {
                makers[key, default: []].formUnion(accounts)
                unsaved += line(Line(key: key, accounts: accounts.sorted()))
            }
            try? write()
        }
    }

    // MARK: Asking

    /// Stand for somebody the library can't name: who made a tag, and whose
    /// guest this person is, or anybody at all while the list can't be read.
    static let unknown = "?", aHost = "?host"
    /// Stands for whose copy of a photo words were on that `moments-shared`
    /// brought without it. It counts unless this person's own copy turns up.
    static let gone = "?gone"
    /// Words that a zone brought before it said whose copy it has, while this
    /// person's own is here. They are on that one if the zone has it too.
    static let unsure = "?unsure"

    /// Whether one of these people was behind something that is gone.
    func has(_ key: SyncRecordKey, by isTheirs: (String) -> Bool) -> Bool {
        lock.withLock { !read() || makers[key.description]?.contains(where: isTheirs) == true }
    }

    /// Whether something that is gone was this one person's.
    func wasOnly(_ key: SyncRecordKey, of account: String?) -> Bool {
        lock.withLock { read() && account != nil && makers[key.description] == Set([account].compactMap { $0 }) }
    }

    /// Everybody but this person who is behind a record: who made it, and who
    /// is behind what it rests on, however far down.
    func people(behind record: SyncRecord, me: String, isOthersTrip: (String) -> Bool = { _ in false }, lookup: (SyncRecordKey) -> SyncRecord?) -> Set<String> {
        lock.withLock { find(record, me, isOthersTrip, read(), lookup) }
    }

    private func find(_ record: SyncRecord, _ me: String, _ isOthersTrip: (String) -> Bool, _ isRead: Bool, _ lookup: (SyncRecordKey) -> SyncRecord?) -> Set<String> {
        var found = Set<String>(), next = [record], seen = Set([record.key])
        while let record = next.popLast() {
            // Whoever named a place, it is no secret among the people one shares with.
            if record.type == .place { continue }
            var noted = makers[record.key.description]
            let maker = record.maker, rests = GuestZoneView.restsOn(record)
            if noted == nil || noted == [Self.gone], let person = whoseCopy(record, lookup) { noted = [person] }
            let marker = noted?.count == 1 ? noted?.first : nil
            if marker == Self.gone || marker == Self.unsure, let photo = rests.lazy.filter({ $0.type == .mediaItem }).compactMap(lookup).first, photo.maker.map({ $0 == me || $0 == SyncAccountMap.localAlias }) ?? true {
                noted = marker == Self.gone ? nil : views.compactMap(\.view).first { $0.zone(record.key) != nil && $0.isOnlyHereMine(photo.key) }?.otherAccountID.map { [$0] }
            }
            if noted?.count != 1 { noted?.subtract([Self.gone, Self.unsure]) }
            if let maker, maker != me, maker != SyncAccountMap.localAlias { found.insert(maker) }
            switch record.type {
            // A photo is whose copy it is now.
            case .mediaItem: continue
            case .trip: found.formUnion(noted ?? (isOthersTrip(record.id) ? [Self.aHost] : []))
            // Whoever names one last has it.
            case .tag: if maker == nil { found.formUnion(noted ?? [Self.unknown]) }
            case .mediaTag, .userGroupItem: found.formUnion(noted ?? (maker == nil ? [Self.unknown] : []))
            default: found.formUnion(noted ?? [])
            }
            for key in rests where seen.insert(key).inserted {
                // Noted with the copy it was made on.
                if key.type == .mediaItem, noted != nil { continue }
                if let there = lookup(key) { next.append(there) } else { found.formUnion(makers[key.description] ?? (isRead ? [] : [Self.aHost])) }
            }
        }
        return found
    }

    /// Words are on the copy of the zone that has them, though the photo here
    /// is somebody else's copy of that file.
    private func whoseCopy(_ record: SyncRecord, _ lookup: (SyncRecordKey) -> SyncRecord?) -> String? {
        guard !views.isEmpty, record.type != .mediaItem, let photo = record.string("mediaID").map({ SyncRecordKey(.mediaItem, $0) }), let row = lookup(photo) else { return nil }
        for view in views.compactMap(\.view) {
            guard let person = view.otherAccountID, row.maker != person, !view.isMe(row.maker), view.zone(record.key) != nil else { continue }
            if view.zone(photo).map({ $0.maker == person }) ?? view.isThird(row.maker) { return person }
        }
        return nil
    }

    // MARK: Noting

    /// One look at the whole library, for every view in a pass. It notes who
    /// is behind what. Also at launch, before the first fetch and before
    /// anything can be deleted.
    public func look(_ records: [SyncRecord], me: String, isOthersTrip: (String) -> Bool = { _ in false }) -> LibraryLook {
        let byKey = Dictionary(records.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        let people = lock.withLock {
            let isRead = read()
            return records.reduce(into: [SyncRecordKey: Set<String>]()) { people, record in
                let found = find(record, me, isOthersTrip, isRead) { byKey[$0] }
                if !found.isEmpty { people[record.key] = found }
            }
        }
        add(people.flatMap { key, people -> [(String, Set<String>)] in
            let people = people.subtracting([Self.unknown, Self.aHost])
            guard !people.isEmpty, !Self.unlisted.contains(key.type) else { return [] }
            return [(key.description, people)]
        })
        return LibraryLook(records: records, byKey: byKey, people: people)
    }

    /// Notes records of one other person, and what went along with them.
    func note(_ keys: Set<SyncRecordKey>, by account: String?) {
        guard let account else { return }
        add(keys.filter { !Self.unlisted.contains($0.type) }.sorted().map { ($0.description, [account]) })
    }

    /// Nothing rests on these, or they are no secret.
    private static let unlisted: Set<SyncRecordType> = [.place, .previewAsset, .dailyMoment, .dailyReply, .dailyReaction, .circleMeta]

    // MARK: Two people's copies of one file

    /// The other views than this one.
    private func others(than view: SharedZoneView) -> [SharedZoneView] {
        lock.withLock { views.compactMap(\.view) }.filter { $0 !== view }
    }

    /// Whether another open zone was not read yet since the app started. What
    /// nobody seems to have may still turn up there.
    func isAnyUnread(but view: SharedZoneView) -> Bool { others(than: view).contains { !$0.wasRead } }

    /// Whether another person's zone has a copy of theirs, also one that is on its way out.
    func isElsewhere(_ photo: SyncRecordKey, than view: SharedZoneView) -> Bool {
        others(than: view).contains { $0.isOther($0.zone(photo)?.maker) }
    }

    /// The library has one row for a file. What other people's copies say is
    /// what their zones have on disk, so this asks the views: of each zone
    /// that is open there has to be one, also while it is not synced.
    func otherCopies(of photo: String, than view: SharedZoneView) -> [SyncRecord] {
        others(than: view).compactMap { $0.theirCopy(of: photo) }.sorted { ($0.maker ?? "") < ($1.maker ?? "") }
    }
}

/// The whole library as it was at one moment, with who is behind what.
public struct LibraryLook {
    public let records: [SyncRecord]
    let byKey: [SyncRecordKey: SyncRecord], people: [SyncRecordKey: Set<String>]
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
            case .milestoneDate: return "createdByAccountID"
            case .wishlistPlace: return "proposedByAccountID"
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
