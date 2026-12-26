import Foundation
import XCTest
@testable import MomentsCore

/// Random days of sharing with two guests, today's partner beside them.
/// `GUEST_DAYS=1000 GUEST_SEED=5000` runs more of them.
final class GuestRandomDaysTests: XCTestCase {
    func testNoGuestEverReadsMoreThanTheirs() throws {
        let environment = ProcessInfo.processInfo.environment
        let days = Int(environment["GUEST_DAYS"] ?? "") ?? 25
        let first = UInt64(environment["GUEST_SEED"] ?? "") ?? 1
        var reached: [String: Int] = [:]
        for seed in first ..< first + UInt64(days) {
            let world = try day(seed, leak: nil)
            XCTAssertEqual(world.found, [], "seed \(seed)")
            reached.merge(world.reached) { $0 + $1 }
        }
        // The days have to have done something in every way they can.
        for what in GuestWorld.Act.allCases.map({ "\($0)" }) + ["asked", "taken out", "sent by owner", "sent by guest", "stopped", "shared at the end"] {
            XCTAssertGreaterThan(reached[what] ?? 0, 0, "never happened: \(what)")
        }
        print("GUEST DAYS \(days): \(reached.sorted { $0.key < $1.key })")
    }

    /// Each kind of leak, put in on purpose, has to be found.
    func testEveryPlantedLeakIsFound() throws {
        for leak in GuestWorld.Leak.allCases {
            var seed: UInt64 = 1
            var found: [String] = []
            while found.isEmpty, seed <= 60 {
                // Something a guest reads or keeps, not just a difference.
                found = try day(seed, leak: leak).leaks
                seed += 1
            }
            print("PLANTED \(leak): day \(seed - 1): \(found.first ?? "NOT FOUND")")
            XCTAssertFalse(found.isEmpty, "\(leak) was not found")
        }
    }

    private func day(_ seed: UInt64, leak: GuestWorld.Leak?) throws -> GuestWorld {
        let world = try GuestWorld(seed: seed, leak: leak)
        if ProcessInfo.processInfo.environment["GUEST_TRACE"] != nil { world.trace = { print("TRACE", $0) } }
        for _ in 0 ..< 120 where (leak == nil ? world.found : world.leaks).isEmpty { try world.act() }
        if leak != nil || world.found.isEmpty { try world.settle() }
        return world
    }
}

extension GuestWorld {
    var leaks: [String] { found.filter { $0.hasPrefix("LEAK") || $0.hasPrefix("NOT TAKEN OUT") } }

    enum Act: CaseIterable {
        case photo, words, reply, heart, voice, aiWords, dayText, tagAlbumLetter, partnerPhoto, partnerWords, partnerCopy
        case dailyPhoto, dailyReply, seal, softDelete, move, join, delete, share, unshare, rename
        case guestPhoto, guestWords, guestDeletes, wordsOnGuest
        case outage, damage, rebuild, newDevice, spoiltStore, sync
    }

    static let common: [Act] = [.photo, .words, .words, .reply, .reply, .share, .guestPhoto, .guestWords, .wordsOnGuest]

    func pick(_ device: Device, _ type: SyncRecordType, where fits: (SyncRecord) -> Bool = { _ in true }) -> SyncRecord? {
        device.library.values.map(\.record).filter { $0.type == type && fits($0) }.sorted { $0.id < $1.id }.randomElement(using: &random)
    }

    func token(_ letter: String) -> String {
        count += 1
        return "~\(letter)\(count)~"
    }

    var now: Date {
        clock += 1
        return SyncFixtures.at(clock)
    }

    /// A change the owner makes on one device.
    func put(_ record: SyncRecord, _ source: OnMineMark.Source, on device: Device) {
        let before: Row? = device.library[record.key]
        let mark = OnMineMark.written(record, source, before: before, accounts: accounts) { device.library[$0] }
        device.library[record.key] = Row(record, mark: mark)
        device.pending.insert(record.key)
    }

    /// Something the partner's zone brings, to both devices. A mark that is
    /// there stays as it is.
    func arrive(_ record: SyncRecord) {
        for device in devices where !(record.type == .comment && device.library[SyncRecordKey(.memory, record.string("memoryID") ?? "")] == nil) {
            device.library[record.key] = Row(record, mark: device.library[record.key]?.mark)
            device.pending.insert(record.key)
        }
    }

    func isWhole(_ record: SyncRecord?) -> Bool {
        let tokens: Set<String> = Self.tokens(record?.string("text") ?? "")
        return !tokens.isEmpty && tokens.isSubset(of: clean)
    }

    func newPhoto(owner: String, trip: String?, on device: Device) -> SyncRecord {
        let id: String = token("p")
        let place = SyncFixtures.place(token("l"), name: "Place \(token("a"))")
        var photo: SyncRecord = SyncFixtures.media(id, trip: trip, place: place.id)
        photo["ownerAccountID"] = .string(owner)
        photo["latitude"] = .double(Double(count) / 1000)
        photo["updatedAt"] = .date(now)
        photo["originalContentHash"] = .string("hash \(token("h"))")
        if owner == Self.me {
            put(place, .typed, on: device)
        } else {
            arrive(place)
        }
        return photo
    }

    func remove(_ key: SyncRecordKey, on device: Device) {
        device.library[key] = nil
        device.pending.insert(key)
        if leak != .takenOutByHand { for zone in Self.zones { device.stores[zone]!.noteDeleted(key) } }
        for zone in Self.zones where key.type == .mediaItem { device.takenOut[zone]!.insert(key.id) }
        for row in device.library.values where row.record.anchorKeys().first == key || row.record.string("parentCommentID") == key.id {
            remove(row.record.key, on: device)
        }
    }

    func move(_ photo: SyncRecord, to trip: String, on device: Device) {
        var photo = photo
        photo["tripID"] = .reference(trip)
        photo["updatedAt"] = .date(now)
        put(photo, .typed, on: device)
        for zone in Self.zones {
            if device.chapters[zone]!.has(trip) {
                device.stores[zone]!.notePutBack(photo.key)
                for each in devices { each.takenOut[zone]!.remove(photo.id) }
            } else {
                if leak != .takenOutByHand { device.stores[zone]!.noteMovedAway(photo) }
                device.takenOut[zone]!.insert(photo.id)
            }
        }
    }

    func act() throws {
        let roll = Int.random(in: 0 ..< 100, using: &random)
        let act: Act = roll < 35 ? .sync : roll < 60 ? Self.common.randomElement(using: &random)! : Act.allCases.randomElement(using: &random)!
        let device: Device = devices.randomElement(using: &random)!
        let id: String = Self.zones.randomElement(using: &random)!
        let isMine: (SyncRecord) -> Bool = { $0.string("ownerAccountID") == Self.me }
        // Mostly what somebody has already, where a leak would show.
        let isShared: (SyncRecord) -> Bool = { photo in Self.zones.contains { device.chapters[$0]!.has(photo.string("tripID") ?? photo.id) } }
        let nearby: Bool = random.chance(70)
        let trip: String? = (nearby ? pick(device, .trip, where: isShared) : nil)?.id ?? pick(device, .trip)?.id
        let photo: SyncRecord? = (nearby ? pick(device, .mediaItem, where: { isMine($0) && isShared($0) }) : nil) ?? pick(device, .mediaItem, where: isMine)
        reached["\(act)", default: 0] += 1
        trace?("-- \(act) device \(devices.firstIndex { $0 === device }!) \(id) \(trip ?? "-")")
        switch act {
        case .photo:
            let photo: SyncRecord = newPhoto(owner: Self.me, trip: trip, on: device)
            ownPhotos.insert(photo.id)
            put(photo, .typed, on: device)
        case .words:
            guard let photo else { return }
            write(on: photo, .typed, device)
        case .aiWords:
            guard let photo else { return }
            write(on: photo, .ai, device)
        case .reply:
            // To any words, the partner's too, or to a reply.
            guard let memory = pick(device, .memory) else { return }
            let parent: SyncRecord? = random.chance(50) ? pick(device, .comment, where: { $0.string("memoryID") == memory.id }) : nil
            reply(to: memory, parent, .typed, device)
        case .dailyReply:
            guard let memory = pick(device, .memory) else { return }
            reply(to: memory, nil, .daily, device)
        case .heart:
            guard let photo = random.chance(70) ? photo : pick(device, .mediaItem) else { return }
            let heart = SyncFixtures.favorite(media: photo.id, on: random.chance(70), at: now.timeIntervalSince(SyncFixtures.t0))
            if ownPhotos.contains(photo.id) { clean.insert("heart at \(heart.stamp!.timeIntervalSince1970)") }
            put(heart, .typed, on: device)
        case .voice:
            guard let photo else { return }
            let text: String = token("v")
            if ownPhotos.contains(photo.id) { clean.insert(text) }
            put(SyncRecord(type: .voiceMemory, id: token("i"), fields: [
                "mediaID": .reference(photo.id), "authorAccountID": .string(Self.me), "transcript": .string(text),
                "audio": .asset(SyncAssetRef(sha256: "a", byteCount: 1, pixelWidth: 0, pixelHeight: 0)), "updatedAt": .date(now)
            ]), .typed, on: device)
        case .dayText:
            // What the AI makes of a photo's words: a day, a place, a name.
            let source = SyncValue.reference("note")
            put(SyncRecord(type: .collectionMemory, id: token("i"), fields: [
                "scopeRaw": .string("day"), "scopeKey": .string("2023-11-14"), "text": .string(token("d")),
                "authorAccountID": .string(Self.me), "sourceNoteID": source, "updatedAt": .date(now)
            ]), .ai, on: device)
            put(SyncRecord(type: .placeNote, id: token("i"), fields: [
                "placeKey": .string("k"), "text": .string(token("d")), "authorAccountID": .string(Self.me),
                "sourceNoteID": source, "updatedAt": .date(now)
            ]), .ai, on: device)
            guard let photo else { return }
            put(SyncRecord(type: .placeOverride, id: token("i"), fields: [
                "mediaID": .reference(photo.id), "accountID": .string(Self.me), "nameOverride": .string(token("d")), "updatedAt": .date(now)
            ]), .ai, on: device)
        case .tagAlbumLetter:
            guard let photo else { return }
            let tag = SyncFixtures.tag(token("i"), name: token("g"))
            let album = SyncFixtures.group(token("i"), name: token("g"))
            for record in [tag, SyncFixtures.mediaTag(media: photo.id, tag: tag.id), album, SyncFixtures.groupItem(group: album.id, media: photo.id)] {
                put(record, .typed, on: device)
            }
            put(SyncRecord(type: .timeCapsule, id: token("i"), fields: [
                "mediaID": .reference(photo.id), "tripID": .reference(trip ?? "t0"), "authorAccountID": .string(Self.me),
                "title": .string(token("e")), "text": .string(token("e")), "updatedAt": .date(now)
            ]), .typed, on: device)
            if let memory = pick(device, .memory) {
                put(SyncRecord(type: .memoryRevision, id: token("i"), fields: [
                    "memoryID": .reference(memory.id), "text": .string(token("r")), "editedBy": .string(Self.me), "editedAt": .date(now)
                ]), .typed, on: device)
            }
        case .partnerPhoto:
            let photo: SyncRecord = newPhoto(owner: Self.partner, trip: trip, on: device)
            arrive(photo)
            // Their words on it, and mine.
            arrive(SyncFixtures.memory(token("i"), media: photo.id, text: token("q"), author: Self.partner))
            write(on: photo, .typed, device)
        case .partnerWords:
            guard let photo, let memory = pick(device, .memory) else { return }
            arrive(SyncFixtures.memory(token("i"), media: photo.id, text: token("q"), author: Self.partner))
            arrive(SyncFixtures.comment(token("i"), memory: memory.id, text: token("q"), author: Self.partner))
        case .partnerCopy:
            // The same file at both: I change my words on the partner's
            // copy, and they come back to the row on my own.
            guard var memory = pick(device, .memory, where: { $0.string("authorAccountID") == Self.me }) else { return }
            memory["text"] = .string(token("k"))
            memory["updatedAt"] = .date(now)
            arrive(memory)
            if leak == .partnerCopy {
                for each in devices { markAnyway(memory, each) }
            }
        case .dailyPhoto:
            // Somebody else's daily moment, kept in the library.
            var photo: SyncRecord = newPhoto(owner: Self.me, trip: trip, on: device)
            photo["dailySourceJSON"] = .string("{}")
            put(photo, .typed, on: device)
            write(on: photo, .typed, device)
        case .seal:
            guard var memory = pick(device, .memory, where: { $0.string("authorAccountID") == Self.me }) else { return }
            // Sealed as it is written, or opened later.
            let isSealed: Bool = memory["sealedUntilBothWritten"] != nil
            memory["sealedUntilBothWritten"] = isSealed ? nil : .bool(true)
            if !isSealed { memory["text"] = .string(token("z")) }
            memory["updatedAt"] = .date(now)
            if !isSealed, isWhole(device.library[memory.key]?.record), ownPhotos.contains(memory.string("mediaID") ?? "") {
                clean.formUnion(Self.tokens(memory.string("text")!))
            }
            if isSealed { device.library[memory.key]?.record = memory; device.pending.insert(memory.key) } else { put(memory, .typed, on: device) }
        case .softDelete:
            // Imported and deleted before anybody else saw it.
            var photo: SyncRecord = newPhoto(owner: Self.me, trip: trip, on: device)
            ownPhotos.insert(photo.id)
            photo["deletedAt"] = .date(now)
            put(photo, .typed, on: device)
        case .move:
            guard let photo, let trip else { return }
            move(photo, to: trip, on: device)
        case .join:
            guard let trip, let gone = pick(device, .trip, where: { $0.id != trip })?.id, device.library.keys.filter({ $0.type == .trip }).count > 2 else { return }
            for row in device.library.values where row.record.string("tripID") == gone && isMine(row.record) { move(row.record, to: trip, on: device) }
            device.library[SyncRecordKey(.trip, gone)] = nil
            device.pending.insert(SyncRecordKey(.trip, gone))
            for zone in Self.zones where leak != .takenOutByHand { device.stores[zone]!.noteDeleted(SyncRecordKey(.trip, gone)) }
        case .delete:
            let types: [SyncRecordType] = [.mediaItem, .memory, .comment]
            guard let record = pick(device, types.randomElement(using: &random)!, where: { [accounts] in $0.type == .mediaItem ? isMine($0) : accounts.wrote($0) }) else { return }
            remove(record.key, on: device)
        case .share, .unshare:
            guard let trip else { return }
            let isShared: Bool = act == .share
            device.chapters[id]!.set(trip, shared: isShared, at: now)
            device.chaptersPending = true
            let inside: [String] = device.library.values.map(\.record).filter { $0.string("tripID") == trip && $0.type == .mediaItem }.map(\.id)
            if isShared {
                device.stores[id]!.noteSharedAgain(trip)
                for each in devices { each.takenOut[id]!.subtract(inside) }
            } else {
                if leak != .takenOutByHand { device.stores[id]!.noteUnshared(trip, in: device.chapters[id]!) }
                device.takenOut[id]!.formUnion(inside)
            }
        case .rename:
            guard let trip, var record = device.library[SyncRecordKey(.trip, trip)]?.record else { return }
            record["overrideName"] = .string("Named \(token("n"))")
            record["updatedAt"] = .date(now)
            put(record, .typed, on: device)
        case .guestPhoto:
            let guest: GuestStore = guests[id]!.stores[id]!
            guard let chapter = guest.records.keys.filter({ $0.side == .owner }).sorted().first(where: { guest.records[$0]!.content.rank == 0 }),
                  case .chapter = guest.records[chapter]!.content else { return }
            let name: String = token("c")
            madeInZone[id]!.insert(name)
            try guest.write(.photo(GuestPhoto(chapter: chapter)), id: name, at: now)
        case .guestWords:
            try guestWrites(id, guests[id]!, on: { _ in true })
        case .wordsOnGuest:
            // Mine on a guest's things stay in that guest's zone.
            try guestWrites(id, device, on: { $0.side == .made })
        case .guestDeletes:
            let guest: GuestStore = guests[id]!.stores[id]!
            guard let name = guest.records.values.filter({ $0.made?.by == id }).map(\.name).sorted().randomElement(using: &random) else { return }
            try guest.delete(name)
        case .outage:
            switch Int.random(in: 0 ..< 3, using: &random) {
            case 0: own.isReachable.toggle()
            case 1: isFull.toggle()
            default: zone[id]!.isReachable.toggle()
            }
        case .damage:
            // A state file that reads as if some records weren't there.
            var kept = ConfirmedOwnZone()
            for key in device.confirmed.rows.keys.sorted() where random.chance(70) { kept.confirm(device.confirmed.rows[key]!) }
            kept.chapters = device.confirmed.chapters
            kept.isBeingRebuilt = device.confirmed.isBeingRebuilt
            device.confirmed = kept
        case .rebuild:
            // The own zone is lost in iCloud, and filled again.
            steps = .max
            guard own.isReachable, !isFull else { return }
            for _ in 0 ..< 2 { for each in devices { syncOwn(each) } }
            own.rows = [:]; own.log = []; own.isBeingRebuilt = true
            for each in devices {
                each.confirmed = ConfirmedOwnZone()
                each.confirmed.isBeingRebuilt = true
                each.confirmed.chapters = own.chapters
            }
            device.pending = belongs(device)
        case .newDevice:
            guard own.isReachable, !own.isBeingRebuilt, let index = devices.firstIndex(where: { $0 === device }) else { return }
            let other: Device = devices[1 - index]
            let fresh = Device()
            // The partner's things come from the partner's zone.
            for (key, row) in other.library where own.rows[key] == nil && !other.pending.contains(key) { fresh.library[key] = Row(row.record) }
            devices[index] = fresh
            for zone in Self.zones { try open(zone, fresh, owner: true) }
            readOwn(fresh)
        case .spoiltStore:
            for file in try FileManager.default.contentsOfDirectory(at: device.folder, includingPropertiesForKeys: nil) where file.pathExtension == "json" {
                try Data("{".utf8).write(to: file)
            }
            try relaunch(device, owner: true)
            // What was taken out by hand counts here only once iCloud knows.
            device.takenOut = ["x": [], "y": []]
            XCTAssertTrue(device.stores.values.allSatisfy { $0.setAside != nil || $0.records.isEmpty })
        case .sync:
            steps = random.chance(30) ? Int.random(in: 0 ..< 12, using: &random) : .max
            if random.chance(25) {
                try syncZone(id, guests[id]!, owner: false)
                if steps < 0 { reached["stopped", default: 0] += 1; try relaunch(guests[id]!, owner: false) }
            } else {
                if random.chance(50) { syncOwn(device) }
                try syncZone(id, device, owner: true)
                if steps < 0 { reached["stopped", default: 0] += 1; try relaunch(device, owner: true) }
            }
            steps = .max
        }
        // The app saves what a person does at once.
        for each in devices + Array(guests.values) { for store in each.stores.values { try store.save() } }
        note()
        if act == .guestWords || act == .wordsOnGuest { checkLibrary() }
        for zone in Self.zones { check(zone, "after \(act)") }
    }

    /// My words on a photo: new, instead of the old ones, or added to them.
    func write(on photo: SyncRecord, _ source: OnMineMark.Source, _ device: Device) {
        let text: String = token("w")
        let old: SyncRecord? = pick(device, .memory, where: { $0.string("mediaID") == photo.id && $0.string("authorAccountID") == Self.me })
        var memory: SyncRecord = old ?? SyncFixtures.memory(token("i"), media: photo.id, text: "")
        let kept: String = random.chance(50) ? (old?.string("text") ?? "") : ""
        memory["text"] = .string(kept + text)
        memory["updatedAt"] = .date(now)
        if source == .typed, ownPhotos.contains(photo.id), old == nil || isWhole(old) { clean.insert(text) }
        put(memory, leak == .aiWords ? .typed : source, on: device)
    }

    func reply(to memory: SyncRecord, _ parent: SyncRecord?, _ source: OnMineMark.Source, _ device: Device) {
        let text: String = token("w")
        let comment = SyncFixtures.comment(token("i"), memory: memory.id, parent: parent?.id, text: text, at: now.timeIntervalSince(SyncFixtures.t0))
        let mine: Bool = ownPhotos.contains(memory.string("mediaID") ?? "") && isWhole(memory) && (parent == nil || isWhole(parent))
        if source == .typed, mine { clean.insert(text) }
        put(comment, leak == .dailyReply ? .typed : source, on: device)
    }

    private func markAnyway(_ record: SyncRecord, _ device: Device) {
        let mark = OnMineMark.written(record, .typed, before: nil, accounts: accounts) { device.library[$0] }
        device.library[record.key]?.mark = mark
    }

    func guestWrites(_ id: String, _ device: Device, on fits: (GuestName) -> Bool) throws {
        let store: GuestStore = device.stores[id]!
        let photos: [GuestRecord] = store.records.values.filter { fits($0.name) }.sorted { $0.name < $1.name }
        guard let target = photos.filter({ $0.content.rank == 1 || $0.content.rank == 2 }).randomElement(using: &random) else { return }
        let text: String = token("c"), name: String = token("c")
        madeInZone[id]!.formUnion([text, name])
        var said: String = text
        if leak == .otherGuest, let other = Self.zones.first(where: { $0 != id }), let theirs = madeInZone[other]!.min() { said += theirs }
        switch target.content {
        case .photo: try store.write(.words(photo: target.name, text: said, writtenAt: now), id: name, at: now)
        case .words: try store.write(.reply(words: target.name, parent: nil, text: said, writtenAt: now), id: name, at: now)
        default: return
        }
        if leak == .guestInLibrary, let photo = pick(devices[0], .mediaItem) {
            put(SyncFixtures.memory(token("i"), media: photo.id, text: text), .typed, on: devices[0])
        }
    }
}
