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
    /// Beside the list: something came or was written while it could not be read.
    static let missedName = "brought-by-others.missed"
    private struct Line: Codable {
        var key: String, accounts: [String] = []
        var mark: WordMark?
        /// Lines of their own: from when on marks are kept, that the own zone
        /// was read whole since, and that there is or was a guest.
        static let begun = "begun", ownZoneRead = "own zone read", guests = "guests"
    }
    /// A file from before the marks, or with a line of a later version, reads as well.
    private struct Read: Decodable {
        var key: String, accounts: [String]?, mark: WordMark?
    }
    private struct Weak { weak var view: SharedZoneView? }

    private let lock = NSLock(), file: URL?
    private var makers: [String: Set<String>] = [:]
    /// Of this person's own words, by the name of their key (``WordMark``).
    private var marks: [SyncRecordKey: WordMark] = [:]
    private var hasBegun = false, wasOwnZoneRead = false, hasMissed = false, hadGuests = false
    /// Today's partner, as the view of their zone says.
    private var partner: String?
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

    /// Without a file it remembers until it is gone, and nothing was there
    /// before it.
    public init(file: URL? = nil) {
        self.file = file
        (hasBegun, wasOwnZoneRead) = (file == nil, file == nil)
    }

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
            let lines = try whole.split(separator: 10).map { try JSONDecoder().decode(Read.self, from: $0) }
            for line in lines {
                if let accounts = line.accounts, !accounts.isEmpty { makers[line.key, default: []].formUnion(accounts) }
                if let mark = line.mark, let key = Self.key(line.key) { marks[key] = mark }
            }
            hasMissed = FileManager.default.fileExists(atPath: missedFile.path)
            hasBegun = !hasMissed && lines.contains { $0.key == Line.begun }
            wasOwnZoneRead = !hasMissed && lines.contains { $0.key == Line.ownZoneRead }
            if lines.contains(where: { $0.key == Line.guests }) { hadGuests = true }
            end = UInt64(whole.count)
            return true
        } catch { return false }
    }

    private var missedFile: URL { file!.deletingLastPathComponent().appendingPathComponent(Self.missedName) }

    /// The list can't be read, so what comes now can't be noted. Once it can
    /// be read again, what it does not know is in doubt.
    private func miss() {
        guard !hasMissed, file != nil else { return }
        hasMissed = FileManager.default.createFile(atPath: missedFile.path, contents: Data())
        couldNotSayMissed = !hasMissed
    }
    private var couldNotSayMissed = false
    struct NotNoted: Error {}

    private static func key(_ name: String) -> SyncRecordKey? {
        guard let slash = name.firstIndex(of: "/"), let type = SyncRecordType(rawValue: String(name[..<slash])) else { return nil }
        return SyncRecordKey(type, String(name[name.index(after: slash)...]))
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
        if couldNotSayMissed { hasMissed = false; miss() }
        if couldNotSayMissed { throw NotNoted() }
        guard read(), var end else { return }
        // Somebody took the file away, or put an older one there.
        if end > 0, ((try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? UInt64) ?? 0) < end {
            unsaved = Data(makers.sorted { $0.key < $1.key }.flatMap { line(Line(key: $0.key, accounts: $0.value.sorted())) })
            for (key, mark) in marks.sorted(by: { $0.key < $1.key }) { unsaved += line(Line(key: key.description, mark: mark)) }
            for (name, isSo) in [(Line.begun, hasBegun), (Line.ownZoneRead, wasOwnZoneRead), (Line.guests, hadGuests)] where isSo { unsaved += line(Line(key: name)) }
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

    /// Stand for somebody nobody needs to name: who made a tag, and whose
    /// guest this person is.
    static let unknown = "?", aHost = "?host"
    /// Stands for whomever words without a mark may rest on.
    static let doubt = "?doubt"
    /// Stands for words written where nothing is known of guests: whom they
    /// rest on can only be today's partner.
    static let old = "?old"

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
    /// For one person's zone (`reader`), words it has already are in no doubt:
    /// answers to them, and what became of them, may go where they are.
    func people(behind record: SyncRecord, me: String, isOthersTrip: (String) -> Bool = { _ in false }, for reader: (person: String, zone: (SyncRecordKey) -> SyncRecord?)? = nil, lookup: (SyncRecordKey) -> SyncRecord?) -> Set<String> {
        lock.withLock { find(record, me, isOthersTrip, read(), for: reader, lookup) }
    }

    /// `isWriting`: the record is being written here and has no mark yet.
    private func find(_ first: SyncRecord, _ me: String, _ isOthersTrip: (String) -> Bool, _ isRead: Bool, isWriting: Bool = false, for reader: (person: String, zone: (SyncRecordKey) -> SyncRecord?)? = nil, _ lookup: (SyncRecordKey) -> SyncRecord?) -> Set<String> {
        var found = Set<String>(), next = [first], seen = Set([first.key])
        while let record = next.popLast() {
            // Whoever named a place, it is no secret among the people one shares with.
            if record.type == .place { continue }
            // This person's own words: what the device they were written on said.
            if isMarked(record, me), !(isWriting && record.key == first.key) {
                // What it was written on may be in less doubt by now, or for this person.
                if !isWriting, let mark = marks[record.key], !mark.over.isEmpty, reader?.zone(record.key) == nil {
                    found.formUnion(mark.on)
                    if !mark.isSure { found.insert(Self.doubt) }
                    for key in mark.over where seen.insert(key).inserted { if let there = lookup(key) { next.append(there) } else { found.formUnion(known(gone: key) ?? [Self.doubt]) } }
                    continue
                }
                let people = marked(record)
                // Whoever has words in doubt already may have what became of them.
                if people.contains(Self.doubt), !WordMark.grows(record.type), marks[record.key] != nil, let there = reader?.zone(record.key), isMarked(there, me) {
                    found.formUnion(people.subtracting([Self.doubt]))
                } else if isWriting, people.contains(Self.doubt), !WordMark.grows(record.type) {
                    openWords.insert(record.key)
                    found.formUnion(people.subtracting([Self.doubt]))
                } else { found.formUnion(people) }
                continue
            }
            // Put on anew, whose zone brought it before says nothing.
            let noted = isWriting && record.key == first.key && WordMark.isPutOn(record.type) ? nil : makers[record.key.description], maker = record.maker, rests = GuestZoneView.restsOn(record)
            if let maker, maker != me, maker != SyncAccountMap.localAlias { found.insert(maker) }
            switch record.type {
            // A photo is whose copy it is now.
            case .mediaItem: continue
            case .trip: found.formUnion((noted ?? []).union(isOthersTrip(record.id) ? [Self.aHost] : []))
            // Whoever names one last has it.
            case .tag: if maker == nil { found.formUnion(noted ?? [Self.unknown]) }
            case .mediaTag, .userGroupItem: found.formUnion(noted ?? (maker == nil && !isWriting ? [Self.unknown] : []))
            default: found.formUnion(noted ?? [])
            }
            // An earlier version names what it is a version of by its ID alone.
            let isOfSome = record.type == .memoryRevision && rests.contains { lookup($0) != nil }
            for key in rests where seen.insert(key).inserted {
                if let there = lookup(key) { next.append(there); continue }
                if isOfSome { continue }
                found.formUnion(known(gone: key) ?? (isWriting || !isRead ? [Self.doubt] : []))
            }
        }
        return found
    }

    /// This person's own words in doubt that the last look for something being
    /// written came to.
    private var openWords = Set<SyncRecordKey>()

    private func known(gone key: SyncRecordKey) -> Set<String>? {
        marks[key].map { $0.on.union($0.isKnown ? [] : [Self.doubt]) } ?? makers[key.description]
    }

    // MARK: This person's own words

    private func isMarked(_ record: SyncRecord, _ me: String) -> Bool {
        guard WordMark.isMarked(record.type) else { return false }
        guard let maker = record.maker else { return ![.mediaTag, .userGroupItem].contains(record.type) }
        return maker == me || maker == SyncAccountMap.localAlias
    }

    private func marked(_ record: SyncRecord) -> Set<String> { marks[record.key].map { $0.on.union($0.isKnown ? [] : [Self.doubt]) } ?? [Self.doubt] }

    /// For tests.
    func mark(of key: SyncRecordKey) -> WordMark? { lock.withLock { marks[key] } }

    private func set(_ mark: WordMark, _ key: SyncRecordKey) {
        guard marks[key] != mark else { return }
        marks[key] = mark
        unsaved += line(Line(key: key.description, mark: mark))
    }

    /// This person wrote or changed something here. Call it as the app saves,
    /// before anything else can change what it rests on. What a crash kept
    /// from being noted, the next look notes, before the next fetch.
    public func wrote(_ record: SyncRecord, me: String, isOthersTrip: (String) -> Bool = { _ in false }, lookup: (SyncRecordKey) -> SyncRecord?) {
        lock.withLock {
            guard isMarked(record, me) else { return }
            guard read() else { return miss() }
            note(written: record, me, isOthersTrip, lookup)
            try? write()
        }
    }

    /// Whether something was written that is not noted yet.
    private func isNews(_ record: SyncRecord) -> Bool {
        guard let mark = marks[record.key] else { return true }
        return WordMark.grows(record.type) ? mark.source != record.string("sourceNoteID") : WordMark.stamp(record) != mark.put
    }

    private func note(written record: SyncRecord, _ me: String, _ isOthersTrip: (String) -> Bool, _ lookup: (SyncRecordKey) -> SyncRecord?) {
        let grows = WordMark.grows(record.type), known = marks[record.key], isNews = isNews(record)
        if !isNews, !grows { return }
        var mark = known ?? WordMark(), on = Set<String>()
        openWords = []
        if !grows {
            // Put on anew, it is on what is there now.
            mark = WordMark(over: [], source: WordMark.source(record), put: WordMark.stamp(record), inOwnZone: known?.inOwnZone)
            on = find(record, me, isOthersTrip, true, isWriting: true, lookup)
        } else {
            mark.source = record.string("sourceNoteID")
            if known == nil || isNews && mark.source != nil { on = find(record, me, isOthersTrip, true, isWriting: true, lookup) }
            // It may be an earlier version that was brought back.
            for (key, version) in marks where key.type == .memoryRevision && version.source == record.id { on.formUnion(version.on.union(version.isKnown ? [] : [Self.doubt])) }
        }
        mark.over = openWords
        if grows, !openWords.isEmpty || on.contains(Self.doubt) { (mark.isSure, mark.over) = (false, []) }
        if !hasBegun || on.contains(Self.doubt) { mark.isSure = false }
        mark.on.formUnion(on.subtracting([Self.doubt]))
        set(mark, record.key)
    }

    /// What was in doubt only for what it rests on, once that is sure.
    private func settle(_ byKey: [SyncRecordKey: SyncRecord], _ me: String) {
        var isDone = false
        while !isDone {
            isDone = true
            for (key, mark) in marks where !mark.over.isEmpty {
                let people = mark.over.map { byKey[$0].map { marked($0) } ?? known(gone: $0) ?? [Self.doubt] }
                guard people.allSatisfy({ !$0.contains(Self.doubt) }) else { continue }
                var mark = mark
                (mark.over, isDone) = ([], false)
                for people in people { mark.on.formUnion(people) }
                set(mark, key)
            }
        }
    }

    /// Something of this person's came from a zone, before the library has it.
    /// `here`: what the library has.
    func arrived(_ record: SyncRecord, mark wire: String?, from origin: WordMark.Origin, here: SyncRecord?) {
        lock.withLock {
            guard WordMark.isMarked(record.type) else { return }
            guard read() else { return miss() }
            var mark = marks[record.key] ?? WordMark()
            mark.take(record, wire, from: origin, here: here, isNew: marks[record.key] == nil)
            set(mark, record.key)
            try? write()
        }
    }

    /// There is a guest, or this person is one: from now on what this list
    /// never saw may rest on them. Say it at each launch, also while the list
    /// can't be read. A view of a guest's zone says it as well.
    public func guestsBegan() {
        lock.withLock {
            guard !hadGuests else { return }
            hadGuests = true
            guard read() else { return }
            unsaved += line(Line(key: Line.guests))
            try? write()
        }
    }

    func isShared(withPartner account: String?) { lock.withLock { partner = account } }

    /// Whether a record may go only where every device knows of guests
    /// (``SyncFormat/guests``): one that does not hands all it gets to today's partner.
    func needsNewFormat(_ record: SyncRecord, me: String) -> Bool {
        lock.withLock {
            let isReadable = read()
            guard hadGuests else { return false }
            let plain: Set<String> = [me, SyncAccountMap.localAlias, Self.old, Self.unknown, partner ?? Self.old]
            func isGuests(_ key: SyncRecordKey) -> Bool { makers[key.description].map { !$0.isSubset(of: plain) } ?? !isReadable }
            // Somebody's tag, or one put on by them, on this person's photo, and what points at a photo or chapter of theirs.
            if [.tag, .mediaTag, .userGroupItem].contains(record.type), !isMarked(record, me) { return record.maker.map { !plain.contains($0) } ?? isGuests(record.key) }
            if record.type == .trip {
                let days = record.string("splitOverrideDayKeys")
                if GuestZoneView.cover(days, mayName: { !isGuests(SyncRecordKey(.mediaItem, $0)) }) != days { return true }
                return record.string("mergeOverrideID").map { isGuests(SyncRecordKey(.trip, $0)) } == true
            }
            for field in record.type.spec.references where field.target == .trip && record.type != .mediaItem {
                if let trip = record.string(field.name), isGuests(SyncRecordKey(.trip, trip)) { return true }
            }
            guard isMarked(record, me) else { return false }
            guard isReadable, let mark = marks[record.key] else { return true }
            return !mark.isKnown || !mark.on.isSubset(of: plain)
        }
    }

    /// This person's words about chapters of people whose guest they are, by
    /// ID. They go into no zone but the own one, which has not that chapter.
    public var wordsAboutHosts: Set<String> {
        lock.withLock { read() ? Set(marks.lazy.filter { $0.key.type == .collectionMemory && $0.value.on.contains(Self.aHost) }.map(\.key.id)) : [] }
    }

    /// The marks begin: what is in the library now was written before. All
    /// that comes later is noted as it comes or is written. Call it at the
    /// first launch with marks; a look does it otherwise, and then all is in
    /// doubt. `everHadGuests`: whether this person shares, or ever shared,
    /// with anybody but today's partner.
    public func begin(_ records: [SyncRecord], me: String, everHadGuests: Bool) {
        lock.withLock {
            guard read() else { return miss() }
            guard !hasBegun else { return }
            if everHadGuests, !hadGuests {
                hadGuests = true
                unsaved += line(Line(key: Line.guests))
            }
            noteUnknown(records, me)
            hasBegun = true
            unsaved += line(Line(key: Line.begun))
            do { try write() } catch { return }
            guard hasMissed, file != nil else { return }
            try? FileManager.default.removeItem(at: missedFile)
            hasMissed = FileManager.default.fileExists(atPath: missedFile.path)
        }
    }

    /// The library was put back to a backup, or replaced: what this list never
    /// saw was not written here. Call it before the next look.
    public func libraryWasReplaced(_ records: [SyncRecord], me: String) {
        lock.withLock {
            guard read() else { return miss() }
            noteUnknown(records, me)
            try? write()
        }
    }

    private func noteUnknown(_ records: [SyncRecord], _ me: String) {
        for record in records where isMarked(record, me) {
            if marks[record.key] == nil || WordMark.isPutOn(record.type) && isNews(record) {
                set(WordMark(on: hadGuests ? [] : [Self.old], isSure: !hadGuests, source: WordMark.source(record), put: WordMark.stamp(record)), record.key)
            } else if WordMark.grows(record.type) { marks[record.key]!.source = record.string("sourceNoteID") }
        }
    }

    /// Until the own zone was read whole once, a mark may be there that is
    /// not known here.
    var isOwnZoneRead: Bool { lock.withLock { !read() || wasOwnZoneRead } }

    /// The whole own zone was read, or there is none.
    public func ownZoneWasRead() {
        lock.withLock {
            guard read(), !wasOwnZoneRead, !hasMissed else { return }
            wasOwnZoneRead = true
            unsaved += line(Line(key: Line.ownZoneRead))
            try? write()
        }
    }

    /// Whether the own zone should be sent the record for its mark alone.
    func isOwed(_ record: SyncRecord) -> Bool { WordMark.isMarked(record.type) && lock.withLock {
        // Words from before the marks say as much without one.
        guard read(), let mark = marks[record.key], mark.on != [Self.old], let wire = mark.wire(for: record) else { return false }
        return wire != mark.inOwnZone
    } }
    func wire(for record: SyncRecord) -> String? { lock.withLock { read() ? marks[record.key]?.wire(for: record) : nil } }
    /// The own zone took a save, and has this mark now.
    func wasSent(_ key: SyncRecordKey, mark wire: String?) {
        lock.withLock {
            guard read(), var mark = marks[key] else { return }
            mark.inOwnZone = wire
            set(mark, key)
            try? write()
        }
    }

    // MARK: Noting

    /// One look at the whole library, for every view in a pass. It notes who
    /// is behind what. Also at launch, before the first fetch and before
    /// anything can be deleted.
    public func look(_ records: [SyncRecord], me: String, isOthersTrip: (String) -> Bool = { _ in false }) -> LibraryLook {
        let byKey = Dictionary(records.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        begin(records, me: me, everHadGuests: true)
        let people = lock.withLock {
            let isRead = read()
            // Written here, and the app ended before it was noted.
            if isRead, hasBegun {
                let written = records.filter { isMarked($0, me) && isNews($0) }
                for record in written.sorted(by: { ($0.type.uploadRank, $0.key) < ($1.type.uploadRank, $1.key) }) { note(written: record, me, isOthersTrip) { byKey[$0] } }
            }
            if isRead { settle(byKey, me) }
            return records.reduce(into: [SyncRecordKey: Set<String>]()) { people, record in
                let found = find(record, me, isOthersTrip, isRead) { byKey[$0] }
                if !found.isEmpty { people[record.key] = found }
            }
        }
        add(people.flatMap { key, people -> [(String, Set<String>)] in
            let people = people.subtracting([Self.unknown, Self.aHost, Self.doubt, Self.old])
            guard !people.isEmpty, byKey[key].map({ isMarked($0, me) }) != true, !Self.unlisted.contains(key.type) else { return [] }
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

    /// Whether the same person's other zone has a record.
    func isInOtherZone(of person: String?, _ key: SyncRecordKey, than view: SharedZoneView) -> Bool {
        person != nil && others(than: view).contains { $0.otherAccountID == person && $0.zone(key) != nil }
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
