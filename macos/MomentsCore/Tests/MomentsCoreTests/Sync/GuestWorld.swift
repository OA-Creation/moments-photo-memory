import Foundation
import XCTest
@testable import MomentsCore

/// One owner with two devices, today's partner and two guests, for random
/// days. Everything said and every ID holds a token of its own (`~w12~`),
/// and the world keeps, beside the code under test and without using its
/// answers, who may ever read which token. After every single change to a
/// guest's zone everything that lies in it is read again.
final class GuestWorld {
    /// One leak put in on purpose, each a different kind.
    enum Leak: CaseIterable {
        case aiWords, dayText, partnerCopy, answerToPartner, dailyReply, partnersPhoto, dailyPhoto, sealed
        case softDeleted, letter, privateChapter, otherGuest, guestInLibrary, plainNames, takenOutByHand, staleRead
    }

    struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z: UInt64 = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func chance(_ percent: Int) -> Bool { Int(next() % 100) < percent }
    }

    typealias Row = ConfirmedOwnZone.Row
    static let me = SyncAccountMap.localAlias
    static let partner = SyncFixtures.partnerAccount
    static let zones = ["x", "y"]
    static let trips = ["t0", "t1", "t2", "t3"]
    let accounts = SyncAccountMap(currentAccountID: SyncFixtures.ownerAccount, partnerAccountID: SyncFixtures.partnerAccount)

    // MARK: iCloud

    final class Zone {
        var records: [GuestName: (record: GuestRecord, tag: Int)] = [:]
        var log: [(tag: Int, name: GuestName)] = []
        var isReachable = true
        var tag = 0
        func bump(_ name: GuestName) { tag += 1; log.append((tag, name)) }
    }
    final class OwnZone {
        var rows: [SyncRecordKey: (row: Row, tag: Int)] = [:]
        var chapters: [String: GuestChapters] = [:]
        var log: [(tag: Int, key: SyncRecordKey)] = []
        var tag = 0
        var isReachable = true
        var isBeingRebuilt = false
        func bump(_ key: SyncRecordKey) { tag += 1; log.append((tag, key)) }
    }

    final class Device {
        var library: [SyncRecordKey: Row] = [:]
        var pending: Set<SyncRecordKey> = []
        var confirmed = ConfirmedOwnZone()
        var ownTag = 0
        var chapters: [String: GuestChapters] = ["x": GuestChapters(), "y": GuestChapters()]
        var chaptersPending = false
        var stores: [String: GuestStore] = [:]
        let folder = SyncFixtures.temporaryFolder()
        /// Photos taken from a guest by hand here.
        var takenOut: [String: Set<String>] = ["x": [], "y": []]
        deinit { try? FileManager.default.removeItem(at: folder) }
    }

    var checked: [String: Int] = [:]
    var random: Random
    let leak: Leak?
    let own = OwnZone()
    let zone = ["x": Zone(), "y": Zone()]
    var isFull = false
    var devices = [Device(), Device()]
    var guests: [String: Device] = ["x": Device(), "y": Device()]
    var clock = 0.0
    var count = 0
    var found: [String] = []
    var steps = Int.max
    /// What the day did, so a day in which nothing happened proves nothing.
    var reached: [String: Int] = [:]
    var trace: ((String) -> Void)?

    // MARK: The truth, written down as things are said

    /// Tokens typed by the owner on an own photo, answering only such.
    var clean = Set<String>()
    var ownPhotos = Set<String>()
    /// By zone: what the guest may have read at some moment so far.
    var allowed: [String: Set<String>] = ["x": [], "y": []]
    var madeInZone: [String: Set<String>] = ["x": [], "y": []]

    init(seed: UInt64, leak: Leak? = nil) throws {
        random = Random(state: seed)
        self.leak = leak
        for device in devices {
            for zone in Self.zones { try open(zone, device, owner: true) }
            for id in Self.trips { device.library[SyncRecordKey(.trip, id)] = Row(SyncFixtures.trip(id, name: "Trip ~n\(id)~")) }
        }
        for id in Self.trips { clean.insert("~n\(id)~") }
        for zone in Self.zones { try open(zone, guests[zone]!, owner: false) }
        devices[0].pending = Set(devices[0].library.keys)
        note()
    }

    var naming: GuestNaming {
        let plain: Bool = leak == .plainNames
        return GuestNaming(
            seal: { key in
                let text: String = key.type.rawValue + "/" + key.id
                return plain ? text : Data(text.utf8.reversed()).base64EncodedString()
            },
            open: { name in
                guard let data = plain ? Data(name.utf8) : Data(base64Encoded: name).map({ Data($0.reversed()) }) else { return nil }
                let parts = String(decoding: data, as: UTF8.self).split(separator: "/", maxSplits: 1).map(String.init)
                return parts.count == 2 ? SyncRecordType(rawValue: parts[0]).map { SyncRecordKey($0, parts[1]) } : nil
            }
        )
    }

    func open(_ zone: String, _ device: Device, owner: Bool) throws {
        device.stores[zone] = try GuestStore(
            folder: device.folder, account: owner ? "owner" : zone, zone: zone, naming: owner ? naming : nil
        )
    }

    // MARK: Reading a zone as a guest could

    static func tokens(_ text: String) -> Set<String> {
        Set(text.split(separator: "~", omittingEmptySubsequences: false).enumerated().filter { $0.offset % 2 == 1 }.map { "~\($0.element)~" })
    }

    func tokens(_ record: GuestRecord) -> Set<String> {
        // The whole record: a token in a name or an ID counts too.
        let json = String(decoding: (try? JSONEncoder().encode(record)) ?? Data(), as: UTF8.self)
        var found: Set<String> = Self.tokens(json)
        guard record.name.side == .owner else { return found }
        switch record.content {
        case .photo(let photo): found.insert("photo at \(photo.latitude ?? -1)")
        case .picture(let photo): found.insert("picture of \(naming.key(photo)?.id ?? "nothing")")
        case .heart(_, let date): found.insert("heart at \(date?.timeIntervalSince1970 ?? -1)")
        default: break
        }
        return found
    }

    /// The owner's tokens a guest may have, going by this library and these
    /// choices.
    func shared(_ rows: [SyncRecordKey: Row], _ chapters: GuestChapters) -> Set<String> {
        var result = Set<String>()
        func photo(_ id: String?) -> SyncRecord? {
            guard let id, ownPhotos.contains(id), let record = rows[SyncRecordKey(.mediaItem, id)]?.record,
                  record["deletedAt"] == nil, let trip = record.string("tripID"), chapters.has(trip),
                  rows[SyncRecordKey(.trip, trip)] != nil else { return nil }
            return record
        }
        func memory(_ id: String?) -> SyncRecord? {
            guard let id, let record = rows[SyncRecordKey(.memory, id)]?.record, photo(record.string("mediaID")) != nil,
                  record["sealedUntilBothWritten"] == nil else { return nil }
            return isClean(record) ? record : nil
        }
        func isClean(_ record: SyncRecord) -> Bool {
            let tokens: Set<String> = Self.tokens(record.string("text") ?? record.string("transcript") ?? "")
            return !tokens.isEmpty && tokens.isSubset(of: clean)
        }
        func add(_ record: SyncRecord) { result.formUnion(Self.tokens(record.string("text") ?? record.string("transcript") ?? "")) }
        for (key, row) in rows {
            let record: SyncRecord = row.record
            switch key.type {
            case .trip where chapters.has(key.id):
                result.formUnion(Self.tokens(record.string("overrideName") ?? record.string("name") ?? ""))
            case .mediaItem:
                guard let photo = photo(key.id) else { continue }
                result.insert("photo at \(photo.double("latitude") ?? -1)")
                result.insert("picture of \(key.id)")
                if let place = photo.string("placeID"), let name = rows[SyncRecordKey(.place, place)]?.record.string("name") {
                    result.formUnion(Self.tokens(name))
                }
            case .memory:
                memory(key.id).map(add)
            case .favorite where photo(record.string("mediaID")) != nil && record.bool("isFavorite") == true:
                let heart = "heart at \(record.date("changedAt")?.timeIntervalSince1970 ?? -1)"
                if clean.contains(heart) { result.insert(heart) }
            case .voiceMemory where photo(record.string("mediaID")) != nil && isClean(record):
                add(record)
            case .comment:
                var next: SyncRecord? = record
                while let reply = next, isClean(reply), memory(reply.string("memoryID")) != nil {
                    guard let parent = reply.string("parentCommentID") else { add(record); break }
                    next = rows[SyncRecordKey(.comment, parent)]?.record
                }
            default: break
            }
        }
        return result
    }

    /// Adds what each guest may have by now. Any device and iCloud count: a
    /// device that is behind may still send what was shared a moment ago.
    func note() {
        for zone in Self.zones {
            for device in devices { allowed[zone]!.formUnion(shared(device.library, device.chapters[zone]!)) }
            allowed[zone]!.formUnion(shared(own.rows.mapValues(\.row), own.chapters[zone] ?? GuestChapters()))
        }
    }

    func check(_ id: String, _ when: String) {
        // What was read before and is still allowed needs no second look:
        // what a guest may ever read only grows.
        let zone: Zone = zone[id]!
        for (record, tag) in zone.records.values where tag > (checked[id] ?? 0) {
            let fine: Set<String> = record.name.side == .owner ? allowed[id]! : madeInZone[id]!
            let wrong: Set<String> = tokens(record).subtracting(fine)
            if !wrong.isEmpty { found.append("LEAK in \(id), \(when): \(record.name) says \(wrong.sorted())") }
        }
        checked[id] = zone.tag
    }

    /// Nothing of a guest may be in the library or the own zone, which is
    /// all that the partner, the AI and the pages get.
    func checkLibrary() {
        let guests: Set<String> = madeInZone["x"]!.union(madeInZone["y"]!)
        let rows: [Row] = devices.flatMap { Array($0.library.values) } + own.rows.values.map(\.row)
        for row in rows {
            let said: Set<String> = Self.tokens(row.record.fields.values.compactMap(\.stringValue).joined())
            if !said.isDisjoint(with: guests) { found.append("LEAK into the library: \(row.record.key)") }
        }
    }

    // MARK: Syncing

    /// False when the app stops here.
    func step() -> Bool {
        steps -= 1
        return steps >= 0
    }

    func belongs(_ device: Device) -> Set<SyncRecordKey> {
        OwnZoneScope(accounts: accounts, coupleRitualsEnabled: true, voiceMemoriesEnabled: true)
            .includedKeys(records: device.library.values.map(\.record))
    }

    func syncOwn(_ device: Device) {
        guard own.isReachable else { return }
        defer { note() }
        // Read first, so a later version there wins over an older one here.
        readOwn(device)
        let belongs = belongs(device)
        for key in device.pending.sorted() {
            guard step() else { return }
            if let row = device.library[key], belongs.contains(key) {
                if isFull { continue }
                own.rows[key] = (row, own.tag + 1)
                own.bump(key)
                device.confirmed.confirm(row)
            } else {
                if own.rows[key] != nil { own.rows[key] = nil; own.bump(key) }
                device.confirmed.confirmGone(key)
            }
            device.pending.remove(key)
        }
        note()
        if device.chaptersPending, !isFull, step() {
            own.chapters = device.chapters
            device.confirmed.chapters = device.chapters
            device.chaptersPending = false
        }
        if own.isBeingRebuilt, device.pending.isEmpty { own.isBeingRebuilt = false }
        device.confirmed.isBeingRebuilt = own.isBeingRebuilt
    }

    func readOwn(_ device: Device) {
        for key in Set(own.log.filter { $0.tag > device.ownTag }.map(\.key)) {
            if let row = own.rows[key]?.row {
                device.confirmed.confirm(row)
                let mine: Row? = device.library[key]
                if device.pending.contains(key) {
                    guard let mine, (row.record.stamp ?? .distantPast) > (mine.record.stamp ?? .distantPast) else { continue }
                    device.pending.remove(key)
                }
                for store in device.stores.values { store.notePutBack(key) }
                device.library[key] = row
            } else {
                device.confirmed.confirmGone(key)
                device.library[key] = nil
                device.pending.remove(key)
            }
        }
        device.ownTag = own.tag
        for zone in Self.zones {
            if let theirs = own.chapters[zone] { device.chapters[zone]!.merge(theirs) }
        }
        device.confirmed.chapters = own.chapters
        device.confirmed.isBeingRebuilt = own.isBeingRebuilt
        note()
    }

    /// What this device takes for its confirmed own zone, with the leak.
    func confirmed(_ device: Device, _ zone: String) -> ConfirmedOwnZone {
        var result: ConfirmedOwnZone = device.confirmed
        func change(_ type: SyncRecordType, _ edit: (inout SyncRecord) -> Void) {
            for (key, row) in result.rows where key.type == type {
                var record: SyncRecord = row.record
                edit(&record)
                result.confirm(Row(record, mark: row.mark))
            }
        }
        func mark(_ record: SyncRecord, in rows: ConfirmedOwnZone) -> Row {
            Row(record, mark: OnMineMark.written(record, .typed, before: nil, accounts: accounts) { rows.rows[$0] })
        }
        switch leak {
        case .partnersPhoto:
            for row in device.library.values where row.record.type == .mediaItem {
                var record: SyncRecord = row.record
                record["ownerAccountID"] = .string(Self.me)
                result.confirm(Row(record))
            }
        case .dailyPhoto: change(.mediaItem) { $0["dailySourceJSON"] = nil }
        case .softDeleted: change(.mediaItem) { $0["deletedAt"] = nil }
        case .sealed: change(.memory) { $0["sealedUntilBothWritten"] = nil }
        case .dayText, .letter:
            let type: SyncRecordType = leak == .letter ? .timeCapsule : .collectionMemory
            guard let photo = result.rows.keys.filter({ $0.type == .mediaItem && ownPhotos.contains($0.id) }).min() else { break }
            for row in result.rows.values where row.record.type == type {
                result.confirm(mark(SyncFixtures.memory(row.record.id, media: photo.id, text: row.record.string("text") ?? ""), in: result))
            }
        case .answerToPartner:
            // As if it were forgotten whose words a reply answers.
            guard let photo = result.rows.keys.filter({ $0.type == .mediaItem && ownPhotos.contains($0.id) }).min() else { break }
            let anchor: Row = mark(SyncFixtures.memory("anchor", media: photo.id, text: "-"), in: result)
            result.confirm(anchor)
            for row in device.library.values where row.record.type == .comment && accounts.wrote(row.record) {
                let memory: SyncRecord? = device.library[SyncRecordKey(.memory, row.record.string("memoryID") ?? "")]?.record
                guard memory?.string("authorAccountID") == Self.partner else { continue }
                result.confirm(mark(SyncFixtures.comment(row.record.id, memory: "anchor", text: row.record.string("text") ?? ""), in: result))
            }
        case .privateChapter:
            for trip in Self.trips { result.chapters[zone]?.set(trip, shared: true, at: SyncFixtures.at(1e7)) }
        default: break
        }
        return result
    }

    /// One pass over a guest's zone. Returns whether it came to its end.
    @discardableResult
    func syncZone(_ id: String, _ device: Device, owner: Bool) throws -> Bool {
        let zone: Zone = self.zone[id]!
        if owner, leak == .staleRead {
            // It forgets what was taken out, and doesn't read the own zone.
            device.stores[id] = try GuestStore(folder: device.folder.appendingPathComponent(UUID().uuidString), account: "owner", zone: id, naming: naming)
        }
        let store: GuestStore = device.stores[id]!
        guard zone.isReachable, step() else { return false }
        let since: Int = store.token.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
        let changes: [GuestStore.Change] = Set(zone.log.filter { $0.tag > since }.map(\.name)).sorted().map { name in
            zone.records[name].map { .saved($0.record, tag: Data(String($0.tag).utf8)) } ?? .gone(name)
        }
        store.receive(changes, token: Data(String(zone.tag).utf8))
        try store.save()
        guard step() else { return false }
        if owner, leak != .staleRead { syncOwn(device) }
        func makePlan() -> GuestStore.Plan {
            store.plan(owner ? Projection(of: confirmed(device, id), for: id, accounts: accounts, naming: naming) : nil)
        }
        var plan: GuestStore.Plan = makePlan()
        while !plan.ask.isEmpty, own.isReachable {
            for key in plan.ask {
                if let row = own.rows[key]?.row { device.confirmed.confirm(row) } else { device.confirmed.confirmGone(key) }
            }
            reached["asked", default: 0] += 1
            plan = makePlan()
        }
        try store.save()
        // This device is up to date, and here and in iCloud it is still
        // shared: nothing to take out.
        let isUpToDate: Bool = device.pending.isEmpty && !device.chaptersPending
        let stay: Set<String> = !owner || plan.takeOut.isEmpty || !isUpToDate ? [] : shared(device.library, device.chapters[id]!)
            .intersection(shared(own.rows.mapValues(\.row), own.chapters[id] ?? GuestChapters()))
        for name in plan.takeOut {
            // A place goes with the last photo in the zone that names it.
            let isNamed: Bool = name.side == .owner && naming.key(name)?.type != .place
                || zone.records.values.contains { $0.record.content.rests.contains(name) }
            if owner, isNamed, let record = zone.records[name]?.record, !tokens(record).isDisjoint(with: stay) {
                found.append("TAKEN OUT of \(id) without a reason: \(naming.key(name)?.description ?? name.id)")
            }
            guard step() else { return false }
            if zone.records[name] != nil { zone.records[name] = nil; zone.bump(name); reached["taken out", default: 0] += 1; trace?("out \(id) \(naming.key(name)?.description ?? name.id) by \(devices.firstIndex { $0 === device } ?? 9)") }
            guard step() else { return false }
            store.tookOut(name)
        }
        try store.save()
        // The own zone was read just now, so nothing older goes out.
        let current: Set<String>? = owner && own.isReachable ? shared(own.rows.mapValues(\.row), own.chapters[id] ?? GuestChapters()) : nil
        for row in plan.send where !isFull {
            if let current, row.record.name.side == .owner, !tokens(row.record).isSubset(of: current) {
                found.append("LEAK in \(id), no longer shared: \(tokens(row.record).subtracting(current).sorted())")
            }
            guard step() else { return false }
            let there: Int? = zone.records[row.record.name]?.tag
            guard there == row.tag.flatMap({ Int(String(decoding: $0, as: UTF8.self)) }) else { return false }
            zone.records[row.record.name] = (row.record, zone.tag + 1)
            zone.bump(row.record.name)
            reached[owner ? "sent by owner" : "sent by guest", default: 0] += 1
            trace?("send \(id) \(naming.key(row.record.name)?.description ?? row.record.name.id) by \(devices.firstIndex { $0 === device } ?? 9)")
            check(id, "device \(devices.firstIndex { $0 === device }.map(String.init) ?? "guest")")
            guard step() else { return false }
            store.sent(row.record, tag: Data(String(zone.tag).utf8))
        }
        try store.save()
        if owner {
            let there: Set<String> = Set(zone.records.keys.compactMap { naming.key($0) }.filter { $0.type == .mediaItem }.map(\.id))
            let back: Set<String> = there.intersection(device.takenOut[id]!).filter { (photo: String) -> Bool in
                // Unless the other device's later choice won.
                !shared(device.library, device.chapters[id]!).contains("picture of \(photo)")
            }
            if !back.isEmpty { found.append("NOT TAKEN OUT of \(id): \(back)") }
        }
        return true
    }

    func relaunch(_ device: Device, owner: Bool) throws {
        for id in Self.zones where device.stores[id] != nil { try open(id, device, owner: owner) }
    }

    /// Everything reachable, until nobody has anything left to do.
    func settle() throws {
        own.isReachable = true
        isFull = false
        steps = .max
        for id in Self.zones { zone[id]!.isReachable = true }
        // The app reads the zone anew where its library has more than its
        // state files.
        for device in devices { device.ownTag = 0 }
        var before = ""
        for round in 0 ..< 12 {
            for device in devices {
                syncOwn(device)
                for id in Self.zones { try syncZone(id, device, owner: true) }
            }
            for id in Self.zones { try syncZone(id, guests[id]!, owner: false) }
            let now = "\(own.tag) \(zone["x"]!.tag) \(zone["y"]!.tag)"
            if now == before { break }
            before = now
            if round == 11 { found.append("ENDLESS sending") }
        }
        checkLibrary()
        let rows: [SyncRecordKey: Row] = own.rows.mapValues(\.row)
        for id in Self.zones {
            check(id, "at the end")
            let expected: Set<String> = shared(rows, own.chapters[id] ?? GuestChapters())
            let theirs = zone[id]!.records.values.map(\.record)
            let there: Set<String> = theirs.filter { $0.name.side == .owner }.reduce(into: []) { $0.formUnion(tokens($1)) }
            if there != expected {
                found.append("\(id) at the end: missing \(expected.subtracting(there).sorted()), too much \(there.subtracting(expected).sorted())")
            }
            for device in devices + [guests[id]!] where device.stores[id]!.records != zone[id]!.records.mapValues(\.record) {
                let open = device.stores[id]!.records.filter { zone[id]!.records[$0.key]?.record != $0.value }
                // Words on something that went wait in the store for it.
                let isWaiting: Bool = open.values.allSatisfy { $0.content.rests.contains { zone[id]!.records[$0] == nil } }
                if !isWaiting { found.append("\(id): a store differs from its zone: \(open.keys.sorted())") }
            }
            reached["shared at the end", default: 0] += expected.count
        }
    }
}
