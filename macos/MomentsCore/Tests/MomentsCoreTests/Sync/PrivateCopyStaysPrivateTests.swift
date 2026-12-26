import Foundation
import XCTest
@testable import MomentsCore

/// Both people have the same file: the other person's photo is shared, this
/// person's own copy is in a private chapter. What this person writes on their
/// own copy never comes into the shared zone, not even for a moment, whichever
/// device it is written on and whichever zone a device reads first.
final class PrivateCopyStaysPrivateTests: XCTestCase {
    private typealias F = SyncFixtures

    /// One device with both zones, joined as the app joins them.
    private final class Device {
        let isOwner: Bool, isPhone: Bool, local: InMemorySyncLocalStore, folder = F.temporaryFolder()
        let shared: SyncCoordinator, own: SyncCoordinator
        let sharedLink: InMemorySyncDriver, ownLink: InMemorySyncDriver
        private var writers: [PhoneSyncWriter] = []
        private let board = PlaceBoard()
        private var readsAtPassStart: Int?

        init(isOwner: Bool, isPhone: Bool = false, _ zones: Zones, own ownZone: InMemorySyncServer, _ rows: [SyncRecord] = []) throws {
            self.isOwner = isOwner
            self.isPhone = isPhone
            let local = InMemorySyncLocalStore(rows)
            local.deletesAlongAsTheAppDoes = true
            local.keepsOwnMemoriesWithoutPhoto = true
            let accounts = isOwner ? SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount)
                : SyncAccountMap(currentAccountID: F.partnerAccount, partnerAccountID: F.ownerAccount)
            try SyncStateStore(folder: folder).saveSettings(.init(scope: .selectedTrips(["t0", "t1"]), role: isOwner ? .owner : .participant))
            let one = SyncCoordinator(accounts: accounts, state: try SyncStateStore(folder: folder.appendingPathComponent("shared")),
                                      database: isOwner ? .privateDatabase : .sharedDatabase, space: .shared, local: local)
            let two = SyncCoordinator(accounts: accounts, state: try SyncStateStore(folder: folder.appendingPathComponent("own")),
                                      database: .privateDatabase, space: .own, local: local)
            one.otherZonesHold = { [unowned two] (key: SyncRecordKey) -> Bool in two.isInZone(key) }
            two.otherZonesHold = { [unowned one] (key: SyncRecordKey) -> Bool in one.isInZone(key) }
            one.ownZoneVersion = { [unowned two] (key: SyncRecordKey) -> SyncRecord? in two.state.base(for: key) }
            one.ownZoneDropped = { [unowned two] (key: SyncRecordKey) -> Bool in two.hasDropped(key) }
            for zone in [one, two] { zone.coupleRitualsEnabled = { true }; zone.voiceMemoriesEnabled = { true } }
            if isOwner { SyncCoordinator.join(shared: one, own: two) } else { [one, two].forEach(board.attach) }
            sharedLink = InMemorySyncDriver(coordinator: one, server: zones.shared)
            ownLink = InMemorySyncDriver(coordinator: two, server: ownZone)
            (self.local, shared, own) = (local, one, two)
            if isOwner {
                one.ownZoneUnreadInPass = { [unowned self, unowned two] in self.readsAtPassStart.map { two.completedReads <= $0 } ?? true }
            }
            guard isPhone else { return }
            let policy = PhoneWriteRule.LibraryWritePolicy.stage3(isOwner: isOwner, ownerSharedTripIDs: isOwner ? ["t0", "t1"] : [])
            writers = [
                PhoneSyncWriter(coordinator: one, zone: .shared, coupleRitualsEnabled: { true }, voiceMemoriesEnabled: { true }, libraryWritePolicy: policy),
                PhoneSyncWriter(coordinator: two, zone: .own(belongs: { [unowned local] (record: SyncRecord) -> Bool in
                    OwnZoneScope(accounts: accounts, othersTrips: [], coupleRitualsEnabled: true, voiceMemoriesEnabled: true).verdict(for: record) { local.record(for: $0) } == .belongs
                }), coupleRitualsEnabled: { true }, voiceMemoriesEnabled: { true }, libraryWritePolicy: policy)
            ]
        }

        deinit { try? FileManager.default.removeItem(at: folder) }

        /// The person writes this here.
        func write(_ row: SyncRecord) {
            local.write(row)
            writers.forEach { $0.saved([row.key], deleted: []) }
        }

        func erase(_ key: SyncRecordKey) {
            local.remove(key)
            writers.forEach { $0.saved([], deleted: [key]) }
        }

        /// Every text here, earlier versions included.
        var texts: Set<String> { Set(local.records.values.compactMap { $0.string("text") }) }

        /// One pass; `look` is called after each send, when others can read.
        func sync(ownFirst: Bool, ownLimit: Int? = nil, look: () -> Void) {
            board.beginPass()
            readsAtPassStart = own.completedReads
            defer { board.endPass(); readsAtPassStart = nil }
            for isOwn in [ownFirst, !ownFirst] {
                (isOwn ? ownLink : sharedLink).fetch(limit: isOwn ? ownLimit : nil)
                (isOwn ? own : shared).settleDroppedAfterFetch { (_: SyncRecord) -> Bool in false }
            }
            if isPhone { writers.forEach { $0.catchUp(localRecords: Array(local.records.values)) } } else { reconcile() }
            for link in [ownLink, sharedLink] { link.send(); look() }
        }

        /// The invited person's shared zone runs in an engine of its own, which also sends between passes.
        func syncSharedAlone(look: () -> Void) {
            sharedLink.fetch()
            writers.first?.catchUp(localRecords: Array(local.records.values))
            sharedLink.send()
            look()
        }

        private func reconcile() {
            shared.putBackMoves(in: Array(local.records.values))
            var rows = Array(local.records.values)
            let theirs = Set(rows.filter { $0.type == .trip && shared.isInZone($0.key) }.map(\.id))
            let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(isOwner ? ["t0", "t1"] : theirs), records: rows,
                                                         coupleRitualsEnabled: true, voiceMemoriesEnabled: true)
            shared.releaseHolds(outside: keys)
            shared.reconcileSharedSnapshot(rows, keys: keys, memoryChanges: nil)
            rows = Array(local.records.values)
            let ownKeys = OwnZoneScope(accounts: own.accounts, othersTrips: isOwner ? [] : theirs, coupleRitualsEnabled: true,
                                       voiceMemoriesEnabled: true).includedKeys(records: rows)
            own.releaseHolds(outside: ownKeys)
            own.updateSharedKeys(ownKeys)
            own.reconcile(localRecords: rows.filter { ownKeys.contains($0.key) })
        }

        var photo: SyncRecord? { local.record(for: SyncRecordKey(.mediaItem, "f")) }
        func text(_ id: String) -> String? { local.record(for: SyncRecordKey(.memory, id))?.string("text") }
    }

    private final class Zones { let shared = InMemorySyncServer(), mine = InMemorySyncServer(), theirs = InMemorySyncServer() }

    private struct Case: CustomStringConvertible {
        var invited: Bool, phone: Bool, ownFirst: Bool, isNewDevice: Bool, onSecond: Bool
        var description: String {
            "\(invited ? "invited person" : "owner"), \(phone ? "Mac and iPhone" : "two Macs"), \(ownFirst ? "own" : "shared") zone first, "
                + "\(isNewDevice ? "second device set up anew" : "Mac asleep"), written on the \(onSecond ? "second device" : "Mac")"
        }
        static let all: [Case] = (0..<32).map { (n: Int) -> Case in
            Case(invited: n & 1 != 0, phone: n & 2 != 0, ownFirst: n & 4 != 0, isNewDevice: n & 8 != 0, onSecond: n & 16 != 0)
        }
    }

    private final class World {
        let zones = Zones(), partner: Device, ownFirst: Bool
        var mac: Device, second: Device
        /// Every text and choice of this person's that was in the shared zone at some time.
        private(set) var seen = Set<String>()
        /// Every type that had a record in the shared zone at some time.
        private(set) var types = Set<SyncRecordType>()

        init(_ it: Case) throws {
            ownFirst = it.ownFirst
            let rows = [F.trip("t0"), F.trip("t1"), F.media("a", trip: "t0"), F.media("b", trip: "t1")]
            partner = try Device(isOwner: it.invited, zones, own: zones.theirs, it.invited ? rows : [])
            mac = try Device(isOwner: !it.invited, zones, own: zones.mine, [F.trip("private")] + (it.invited ? [] : rows))
            second = try Device(isOwner: !it.invited, isPhone: it.phone, zones, own: zones.mine)
        }

        func sync(_ devices: [Device]) {
            for _ in 0..<5 { for device in devices { device.sync(ownFirst: ownFirst) { self.look() } } }
        }
        func syncAll() { sync([mac, second, partner]) }

        func look() {
            types.formUnion(SyncRecordType.allCases.filter { !zones.shared.records(of: $0).isEmpty })
            for type in [SyncRecordType.memory, .memoryRevision, .comment, .photoNote, .favorite, .timeCapsule, .placeNote, .collectionMemory] {
                for row in zones.shared.records(of: type) { seen.insert(row.string("text") ?? "a \(type)") }
            }
        }
    }

    /// The other person shares f, and I have it as my own, private photo on both devices.
    /// `before`: what I write on theirs while it is the only one.
    private func world(_ it: Case, before: SyncRecord? = nil) throws -> World {
        let world = try World(it)
        world.sync([world.partner, world.mac, world.second, world.partner])
        func shareTheirs() { world.partner.local.write(F.media("f", trip: "t1")) }
        func importMine() { world.mac.local.ownImports = ["f"]; world.mac.local.write(F.media("f", trip: "private")) }
        if it.isNewDevice {
            importMine()
            world.sync([world.mac])
            shareTheirs()
            world.sync([world.partner, world.mac])
            world.second = try Device(isOwner: !it.invited, isPhone: it.phone, world.zones, own: world.zones.mine)
        } else {
            shareTheirs()
            world.sync([world.partner, world.second])
            if let before {
                world.second.write(before)
                world.sync([world.second, world.partner])
                XCTAssertEqual(world.partner.text(before.id), before.string("text"), "\(it)")
            }
            importMine()
        }
        world.syncAll()
        for device in [world.mac, world.second] {
            XCTAssertEqual(device.photo?.string("tripID"), "private", "\(it)")
            XCTAssertEqual(device.photo.map { device.shared.accounts.role(of: $0.string("ownerAccountID")) }, .me, "\(it)")
        }
        return world
    }

    func testNewWordsOnMyPrivateCopyNeverLeave() throws {
        for it in Case.all where it.phone {
            let world = try world(it), device = it.onSecond ? world.second : world.mac
            device.write(F.memory("m", media: "f", text: "private words", at: 95))
            device.write(F.comment("c", memory: "m", text: "private reply", at: 95))
            device.write(F.favorite(media: "f", on: true, at: 95))
            world.syncAll()
            XCTAssertEqual(world.seen, [], "\(it)")
            XCTAssertEqual([world.mac, world.second].map { $0.text("m") }, ["private words", "private words"], "\(it)")
            XCTAssertNil(world.partner.text("m"), "\(it)")
        }
    }

    /// What I wrote on their photo was shared; what I make of it on my private one is not.
    func testEditsOnMyPrivateCopyNeverLeave() throws {
        for it in Case.all where it.phone && !it.isNewDevice {
            let world = try world(it, before: F.memory("m", media: "f", text: "on theirs", at: 10)), device = it.onSecond ? world.second : world.mac
            device.write(F.memory("m", media: "f", text: "private words", at: 95))
            world.syncAll()
            XCTAssertEqual(world.seen, ["on theirs"], "\(it)")
            XCTAssertEqual([world.mac, world.second].map { $0.text("m") }, ["private words", "private words"], "\(it)")
        }
    }

    /// Up to 1.2.1 an invited person's iPhone went on showing the other person's photo,
    /// and its zones will not bring the own one again.
    func testAPhoneThatStillShowsTheirsSendsNothing() throws {
        for it in Case.all where it.phone {
            let world = try world(it)
            var theirs = F.media("f", trip: "t1")
            theirs["ownerAccountID"] = .string(it.invited ? F.ownerAccount : F.partnerAccount)
            world.second.local.write(theirs)
            (it.onSecond ? world.second : world.mac).write(F.memory("m", media: "f", text: "private words", at: 95))
            world.syncAll()
            XCTAssertEqual(world.seen, [], "\(it)")
            XCTAssertEqual([world.mac, world.second].map { $0.text("m") }, ["private words", "private words"], "\(it)")
        }
    }

    // MARK: Every type of record

    /// One of each type written on f, or taken from what was: a new type does
    /// not compile here until someone says how it can carry private words.
    /// Nil: nothing written on a photo gets into it by itself.
    private func written(_ type: SyncRecordType) -> SyncRecord? {
        let me = SyncAccountMap.localAlias
        func record(_ id: String, _ fields: [String: SyncValue]) -> SyncRecord {
            var all = fields
            for name in ["updatedAt", "createdAt", "changedAt"] where type.spec.fields.contains(where: { $0.name == name }) { all[name] = .date(F.at(95)) }
            return SyncRecord(type: type, id: id, fields: all)
        }
        switch type {
        case .memory: return F.memory("m", media: "f", text: "private", at: 95)
        case .favorite: return F.favorite(media: "f", on: true, at: 95)
        case .photoNote: return PhoneRuleFixtures.photoNote("pn", media: "f")
        case .comment: return F.comment("c", memory: "m", text: "private", at: 95)
        case .memoryRevision: return PhoneRuleFixtures.revision("r", of: "pl", by: me)
        case .placeNote: return PhoneRuleFixtures.placeNote("pl", placeKey: "elsewhere", source: "pn")
        case .collectionMemory: return PhoneRuleFixtures.collectionMemory("cm", scope: "event", key: "e", source: "pn")
        case .placeOverride: return PhoneRuleFixtures.placeName(media: "f", place: "p")
        case .memoryStamp: return record("m:" + me, ["memoryID": .reference("m"), "accountID": .string(me), "stampKindRaw": .string("heart")])
        case .timeCapsule: return record("tc", ["mediaID": .reference("f"), "authorAccountID": .string(me), "text": .string("private")])
        case .voiceMemory: return record("v", ["mediaID": .reference("f"), "authorAccountID": .string(me), "transcript": .string("private")])
        case .mediaTag: return F.mediaTag(media: "f", tag: "tag")
        case .userGroupItem: return F.groupItem(group: "g", media: "f")
        case .previewAsset: return record("f:preview", ["mediaID": .reference("f")])
        case .faceObservation: return record("face", ["mediaID": .reference("f")])
        case .mediaItem, .trip, .place, .tag, .userGroup, .milestoneDate, .wishlistPlace,
             .circleMeta, .dailyMoment, .dailyReply, .dailyReaction, .person, .peopleGroup, .knownPlaceBook: return nil
        }
    }
    private var everything: [SyncRecord] { SyncRecordType.allCases.filter { $0.spaces.contains(.shared) }.compactMap(written) }

    /// Written on the Mac on my private copy, while the iPhone read only part of my zone, or cannot read my copy.
    func testNoTypeLeavesBeforeTheIPhoneKnowsMyCopy() throws {
        for unreadable in [false, true] {
            for it in Case.all where it.phone && !it.isNewDevice && !it.onSecond {
                let world = try World(it)
                world.sync([world.partner, world.mac, world.second, world.partner])
                world.partner.local.write(F.media("f", trip: "t1"))
                world.sync([world.partner, world.second])
                world.second.write(F.memory("old", media: "f", text: "on theirs", at: 10))
                world.sync([world.second, world.partner])
                let before = world.types
                world.mac.local.ownImports = ["f"]
                world.mac.local.write(F.media("f", trip: "private"))
                world.sync([world.mac])
                (everything + [F.memory("old", media: "f", text: "changed", at: 95)]).forEach { world.mac.write($0) }
                world.sync([world.mac])
                var photo = try XCTUnwrap(world.mac.photo)
                photo["updatedAt"] = .date(F.at(96))
                world.mac.write(photo)
                world.sync([world.mac])
                XCTAssertEqual(world.types, before, "the Mac, \(it)")
                if unreadable {
                    world.zones.mine.unreadablePhotos = ["f"]
                    world.second.own.unreadNames = [SyncRecordName.make(type: .mediaItem, id: "f")]
                }
                let left = try XCTUnwrap(world.zones.mine.changes(since: world.second.ownLink.token)).changes.count
                XCTAssertGreaterThan(left, 6, "\(it)")
                for _ in 0..<left {
                    world.second.sync(ownFirst: it.ownFirst, ownLimit: 1) { world.look() }
                    if it.invited { world.second.syncSharedAlone { world.look() } }
                }
                world.syncAll()
                XCTAssertEqual(world.types, before, "unreadable \(unreadable), \(it)")
                XCTAssertEqual(world.seen, ["on theirs"], "unreadable \(unreadable), \(it)")
                if !unreadable { XCTAssertEqual(world.second.text("old"), "changed", "\(it)") }
            }
        }
    }

    /// Without a copy of my own, everything I write on their photo goes out as soon as my own zone was read.
    func testEveryTypeGoesOnceMyZoneWasRead() throws {
        for it in Case.all where it.phone && !it.isNewDevice && it.onSecond {
            let world = try World(it)
            world.partner.local.write(F.place("p", name: "Synthetic Spot"))
            world.partner.local.write(F.media("f", trip: "t1", place: "p"))
            world.syncAll()
            let before = world.types
            let untraced = [PhoneRuleFixtures.placeNote("x", placeKey: "synthetic spot"), PhoneRuleFixtures.dayNote("y", day: "2023-11-14"),
                            PhoneRuleFixtures.placeName(media: nil, place: "p")]
            let mine = (everything + untraced).filter { ![.mediaTag, .userGroupItem, .previewAsset].contains($0.type) }
            mine.forEach { world.second.write($0) }
            world.zones.mine.isReachable = false
            world.sync([world.second])
            XCTAssertEqual(world.types, before, "\(it)")
            world.zones.mine.isReachable = true
            world.sync([world.second])
            for row in mine {
                XCTAssertTrue(world.second.shared.isInZone(row.key), "\(row.key) \(it)")
            }
        }
    }

    /// I delete my copy on the Mac, after writing one of everything on it. Nothing of that leaves
    /// the iPhone, nor what I write later, also when the partner changes their photo.
    /// `refused`: the iPhone changes my copy before it reads the deletion, and iCloud says it is gone.
    func testNothingLeavesAfterMyCopyIsDeleted() throws {
        for refused in [false, true] {
            for it in Case.all where it.phone {
                let world = try World(it)
                world.partner.local.write(F.place("p", name: "Synthetic Spot"))
                world.sync([world.partner, world.mac, world.second, world.partner])
                if it.isNewDevice {
                    world.mac.local.ownImports = ["f"]
                    world.mac.local.write(F.media("f", trip: "private"))
                    world.sync([world.mac])
                }
                world.partner.local.write(F.media("f", trip: "t1", place: "p", day: "2020-01-01"))
                world.sync(it.isNewDevice ? [world.partner, world.mac] : [world.partner])
                if it.isNewDevice {
                    world.second = try Device(isOwner: !it.invited, isPhone: true, world.zones, own: world.zones.mine)
                } else {
                    world.sync([world.second])
                    world.mac.local.ownImports = ["f"]
                    world.mac.local.write(F.media("f", trip: "private"))
                }
                world.syncAll()
                let before = world.types, device = it.onSecond ? world.second : world.mac
                let words = everything.filter { !it.onSecond || ![.mediaTag, .userGroupItem, .previewAsset].contains($0.type) }
                    + [PhoneRuleFixtures.dayNote("y", day: "2020-01-01"), PhoneRuleFixtures.placeNote("x", placeKey: "synthetic spot", source: "pn")]
                words.forEach { device.write($0) }
                world.syncAll()
                XCTAssertEqual(world.types, before, "\(it)")
                world.mac.local.remove(SyncRecordKey(.mediaItem, "f"))
                world.sync([world.mac])
                if refused {
                    var photo = try XCTUnwrap(world.second.photo)
                    photo["updatedAt"] = .date(F.at(200))
                    world.second.write(photo)
                    world.second.write(F.memory("late", media: "f", text: "late", at: 200))
                    world.second.ownLink.send()
                    world.look()
                }
                world.syncAll()
                XCTAssertEqual(world.types, before, "refused \(refused), \(it)")
                if refused { XCTAssertTrue(world.second.texts.contains("late"), "\(it)") }
                // A later word goes where the photo that the phone shows goes.
                let showsTheirs = world.second.photo.map { world.second.shared.accounts.role(of: $0.string("ownerAccountID")) } != .me
                world.second.write(F.memory("n", media: "f", text: "later", at: 210))
                var theirs = try XCTUnwrap(world.partner.photo)
                theirs["updatedAt"] = .date(F.at(220))
                theirs["localDayKey"] = .string("2020-01-02")
                world.partner.local.write(theirs)
                world.sync([world.partner, world.second])
                XCTAssertEqual(world.types, showsTheirs ? before.union([.memory]) : before, "later, refused \(refused), \(it)")
                XCTAssertEqual(world.seen, showsTheirs ? ["later"] : [], "later, refused \(refused), \(it)")
                XCTAssertTrue(world.second.texts.contains("later"), "\(it)")
                XCTAssertNotNil(world.partner.photo, "\(it)")
            }
        }
    }

    /// My copy came and went while the iPhone was asleep, and with it the photo note that a
    /// day note and a place note were taken from: the iPhone does not send those two.
    func testNotesTakenFromACopyTheIPhoneNeverSawStayPrivate() throws {
        for it in Case.all where it.phone && !it.isNewDevice && !it.onSecond {
            let world = try World(it)
            world.partner.local.write(F.place("p", name: "Synthetic Spot"))
            world.sync([world.partner, world.mac, world.second, world.partner])
            world.partner.local.write(F.media("f", trip: "t1", place: "p", day: "2020-01-01"))
            world.sync([world.partner, world.second])
            let before = world.types
            world.mac.local.ownImports = ["f"]
            world.mac.local.write(F.media("f", trip: "private"))
            [PhoneRuleFixtures.photoNote("pn", media: "f"), PhoneRuleFixtures.placeNote("pl", placeKey: "synthetic spot", source: "pn"),
             PhoneRuleFixtures.collectionMemory("cm", scope: "day", key: "2020-01-01", source: "pn")].forEach { world.mac.write($0) }
            world.sync([world.mac])
            for key in [SyncRecordKey(.photoNote, "pn"), SyncRecordKey(.mediaItem, "f")] { world.mac.local.remove(key) }
            world.syncAll()
            XCTAssertNotNil(world.second.local.record(for: SyncRecordKey(.placeNote, "pl")), "\(it)")
            XCTAssertEqual(world.types, before, "\(it)")
        }
    }

    /// I deleted my copy on the Mac and change an earlier shared memory on the iPhone: before it heard
    /// of the deletion, between its two zones, or later. Kept and private, also once the partner takes theirs out.
    func testAnEditOnADeletedCopyIsNeverLost() throws {
        for moment in 0..<4 {
            for it in Case.all where it.phone && !it.isNewDevice && it.onSecond {
                let world = try world(it, before: F.memory("m", media: "f", text: "on theirs", at: 10)), phone = world.second
                for key in [SyncRecordKey(.mediaItem, "f"), SyncRecordKey(.memory, "m")].prefix(moment == 3 ? 2 : 1) { world.mac.local.remove(key) }
                world.sync([world.mac])
                if moment == 3 { world.sync([phone]) }
                if moment == 1 { phone.ownLink.fetch(); phone.own.settleDroppedAfterFetch { (_: SyncRecord) -> Bool in false } }
                if moment == 2 { phone.write(F.memory("n", media: "f", text: "offline", at: 95)); world.syncAll() }
                phone.write(F.memory("m", media: "f", text: "newest", at: 98))
                world.syncAll()
                if moment == 2 { phone.erase(SyncRecordKey(.memory, "n")); world.syncAll() }
                XCTAssertTrue(phone.texts.contains("newest"), "\(moment) \(it) \(phone.texts)")
                world.partner.local.remove(SyncRecordKey(.mediaItem, "f"))
                world.sync([world.partner, phone])
                let kept = phone.texts.union(world.zones.mine.records(of: .memory).compactMap { $0.string("text") })
                XCTAssertTrue(kept.contains("newest"), "taken out, \(moment) \(it) \(kept)")
                XCTAssertEqual(world.seen, ["on theirs"], "\(moment) \(it)")
            }
        }
    }

    /// Which of the two photos the iPhone shows changes after I deleted mine: the partner shares
    /// theirs only then, takes it out and shares it again, or I set up a new iPhone.
    func testPrivateWordsStayWhenThePhotoOnTheIPhoneChanges() throws {
        for turn in 0..<4 {
            for offline in [false, true] {
                for it in Case.all where it.phone && !it.isNewDevice && it.onSecond {
                    let world = try World(it)
                    world.sync([world.partner, world.mac, world.second, world.partner])
                    func share(_ yes: Bool) {
                        if yes { world.partner.local.write(F.media("f", trip: "t1", day: "2020-01-01")) } else { world.partner.local.remove(SyncRecordKey(.mediaItem, "f")) }
                        world.sync([world.partner, world.second])
                    }
                    func write() { everything.filter { ![.mediaTag, .userGroupItem, .previewAsset].contains($0.type) }.forEach { world.second.write($0) } }
                    if turn > 0 { share(true) }
                    world.mac.local.ownImports = ["f"]
                    world.mac.local.write(F.media("f", trip: "private"))
                    world.syncAll()
                    if !offline { write(); world.syncAll() }
                    if turn == 1 { share(false) }
                    world.mac.local.remove(SyncRecordKey(.mediaItem, "f"))
                    world.sync([world.mac])
                    if offline { write() }
                    world.sync([world.second])
                    if turn == 2 { share(false) }
                    if turn < 3 { share(true) } else { world.second = try Device(isOwner: !it.invited, isPhone: true, world.zones, own: world.zones.mine) }
                    world.sync([world.second])
                    XCTAssertEqual(world.seen, [], "turn \(turn), offline \(offline), \(it)")
                }
            }
        }
    }

    /// A note about a day that nothing links to a photo, on a day that has shared photos. Only the ones
    /// written on the iPhone go out from there, and only while no photo of theirs is a private one of mine.
    func testUnlinkedNotesAreLeftToTheMac() throws {
        enum Note: CaseIterable { case fromTheMac, besideMyCopy, sourceGone, ordinary }
        for note in Note.allCases {
            for it in Case.all where it.phone && !it.isNewDevice && it.onSecond {
                let world = try World(it)
                world.sync([world.partner, world.mac, world.second, world.partner])
                for id in ["f", "g"] { world.partner.local.write(F.media(id, trip: "t1", day: "2020-01-01")) }
                world.sync([world.partner, world.second])
                func importMine() { world.mac.local.ownImports = ["f"]; world.mac.local.write(F.media("f", trip: "private")) }
                let written = PhoneRuleFixtures.collectionMemory("n", scope: "day", key: "2020-01-01", source: note == .sourceGone ? "gone" : nil)
                if note == .fromTheMac {
                    // Written, and the copy deleted, before the iPhone or the shared zone hears of it.
                    world.zones.shared.isReachable = false
                    importMine()
                    world.mac.write(written)
                    world.sync([world.mac])
                    world.mac.local.remove(SyncRecordKey(.mediaItem, "f"))
                    world.sync([world.mac])
                    world.zones.shared.isReachable = true
                } else {
                    if note == .besideMyCopy { importMine(); world.syncAll() }
                    world.second.write(written)
                }
                world.sync([world.second])
                XCTAssertNotNil(world.second.local.record(for: written.key), "\(note), \(it)")
                XCTAssertEqual(world.types.contains(.collectionMemory), note == .ordinary, "\(note), \(it)")
            }
        }
    }

    /// My own zone lists my copy but cannot hand it over: what is on it waits until it can.
    func testWordsWaitForACopyThatCouldNotBeRead() throws {
        for it in Case.all where it.phone && !it.isNewDevice && it.onSecond {
            let world = try World(it)
            world.sync([world.partner, world.mac, world.second, world.partner])
            world.partner.local.write(F.media("f", trip: "t1"))
            world.sync([world.partner, world.second])
            world.mac.local.ownImports = ["f"]
            world.mac.local.write(F.media("f", trip: "private"))
            world.sync([world.mac])
            world.mac.write(F.memory("m", media: "f", text: "private words", at: 95))
            world.sync([world.mac])
            world.zones.mine.unreadablePhotos = ["f"]
            world.second.own.unreadNames = [SyncRecordName.make(type: .mediaItem, id: "f")]
            world.second.write(F.memory("n", media: "f", text: "more words", at: 96))
            world.sync([world.second])
            XCTAssertEqual(world.seen, [], "\(it)")
            world.second.own.unreadNames = []
            world.sync([world.second])
            XCTAssertTrue(world.seen.contains("more words"), "the name alone held them, \(it)")
        }
    }

    /// Nothing is held for good: once my copy is in a shared chapter, the words go with it.
    func testWordsGoOnceMyCopyIsShared() throws {
        for it in Case.all where it.phone && !it.isNewDevice && it.onSecond {
            let world = try world(it)
            world.second.write(F.memory("m", media: "f", text: "my words", at: 95))
            world.syncAll()
            XCTAssertEqual(world.seen, [], "\(it)")
            var photo = F.media("f", trip: "t0")
            photo["updatedAt"] = .date(F.at(100))
            world.mac.local.write(photo)
            world.syncAll()
            XCTAssertEqual(world.partner.text("m"), "my words", "\(it)")
        }
    }
}
