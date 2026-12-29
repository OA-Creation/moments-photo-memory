import Foundation
import XCTest
@testable import MomentsCore

// A model of the planned iPhone app's sync (iOS plan, sections 5.3 and 5.4):
// two people, each with a Mac and an iPhone, and three zones. The shared
// zone holds the trips he chose to share, as today. Each person also gets
// an own zone that only their own devices use, holding their own library
// as ``OwnZoneScope`` decides it: whatever rests on a photo goes where the
// photo goes, so the other person's photos and everything on them reach a
// device only through the shared zone. Every device keeps one local library
// and syncs it with every zone it can reach, one coordinator per zone.
//
// The Macs work as the app does today (fetch, scope, reconcile, send); for
// the own zone they reconcile only the own-zone view of the library (see
// ``ModelDevice/macSync()``). The phones follow the rule the plan sets for
// them: they only push. A phone
// sends only words and choices of its own person (memories, comments,
// favorites, personal place names), sends them to the shared zone only when
// what they rest on is already there, deletes only what its person deleted
// by hand, and never reconciles or works out a scope. Adding photos and
// trips to the shared zone, or taking them out, stays with the Macs.
//
// All records are synthetic.

/// One device's connection to one zone, over the device's single library.
final class ZoneLink {
    let coordinator: SyncCoordinator
    let driver: InMemorySyncDriver
    let server: InMemorySyncServer
    /// This person's own zone, as opposed to the shared one.
    let isOwnZone: Bool
    /// The library as this zone sees it (``ZoneSharedLocalStore``): a
    /// record this zone drops stays on the device while the device's other
    /// zone holds it, and this zone does not get it back meanwhile.
    let library: ZoneSharedLocalStore
    private let folder: URL

    init(
        local: SyncLocalStore,
        account: String,
        partner: String?,
        server: InMemorySyncServer,
        database: SyncDatabaseScope,
        isOwnZone: Bool,
        restoredAt: Date? = nil,
        transport: ((SyncRecord, String) -> SyncRecord)? = nil,
        receive: ((SyncRecord, String) -> SyncRecord)? = nil
    ) throws {
        let folder: URL = SyncFixtures.temporaryFolder()
        if let restoredAt {
            let mark = "{\"restoredAt\":\(restoredAt.timeIntervalSince1970),\"forgotten\":true}"
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(mark.utf8).write(to: folder.appendingPathComponent("restored-from-backup.json"))
        }
        let state: SyncStateStore = try SyncStateStore(folder: folder)
        let accounts = SyncAccountMap(currentAccountID: account, partnerAccountID: partner)
        let library = ZoneSharedLocalStore(library: local)
        let coordinator = SyncCoordinator(accounts: accounts, state: state, database: database, space: isOwnZone ? .own : .shared, local: library)
        self.folder = folder
        self.server = server
        self.isOwnZone = isOwnZone
        self.library = library
        self.coordinator = coordinator
        self.driver = InMemorySyncDriver(
            coordinator: coordinator,
            server: server,
            transport: transport ?? { (record: SyncRecord, _: String) -> SyncRecord in record },
            receive: receive ?? { (record: SyncRecord, _: String) -> SyncRecord in record }
        )
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }
}

/// A Mac or an iPhone: one library, a link to the shared zone and a link
/// to its person's own zone.
final class ModelDevice {
    enum Kind { case mac, phone }

    let kind: Kind
    let isOwner: Bool
    let local: InMemorySyncLocalStore
    let shared: ZoneLink
    let own: ZoneLink
    private var sharedWriter: PhoneSyncWriter?
    private var ownWriter: PhoneSyncWriter?
    /// On the owner's Mac: the trips he shares.
    var sharedTrips: Set<String> = [] {
        didSet { if hasSharingList { noteSharing() } }
    }
    /// The owner's devices tell each other through the own zone which trips
    /// are shared (``OwnerSharingScopeLedger``), as the app does.
    private let hasSharingList: Bool
    static let sharingListKey = SyncRecordKey(.peopleGroup, SyncMerger.ownerSharingScopeRecordID)
    /// On the owner's iPhone: whether it acts on a list as soon as it is
    /// stored. The app does so on another thread, a moment later.
    var actsOnSharingList = true
    private var actedOn = PhoneSyncWriter.RemovalScope()
    /// While catching up after a restore: the zones read to their end since.
    private var readSinceRestore = Set<Bool>()

    init(
        kind: Kind,
        isOwner: Bool,
        sharedZone: InMemorySyncServer,
        ownZone: InMemorySyncServer,
        records: [SyncRecord] = [],
        restoredAt: Date? = nil,
        hasSharingList: Bool = false,
        transport: ((InMemorySyncServer) -> (SyncRecord, String) -> SyncRecord)? = nil,
        receive: ((SyncRecord, String) -> SyncRecord)? = nil
    ) throws {
        let account: String = isOwner ? SyncFixtures.ownerAccount : SyncFixtures.partnerAccount
        let partner: String = isOwner ? SyncFixtures.partnerAccount : SyncFixtures.ownerAccount
        let local = InMemorySyncLocalStore(records)
        self.kind = kind
        self.isOwner = isOwner
        self.hasSharingList = hasSharingList && isOwner
        self.local = local
        // The shared zone is in his private database and her shared one.
        self.shared = try ZoneLink(
            local: local, account: account, partner: partner, server: sharedZone,
            database: isOwner ? .privateDatabase : .sharedDatabase, isOwnZone: false, restoredAt: restoredAt, transport: transport?(sharedZone), receive: receive
        )
        // Each person's own zone is in their own private database.
        self.own = try ZoneLink(
            local: local, account: account, partner: partner, server: ownZone,
            database: .privateDatabase, isOwnZone: true, restoredAt: restoredAt, transport: transport?(ownZone), receive: receive
        )
        let shared: ZoneLink = self.shared
        let own: ZoneLink = self.own
        shared.library.otherZonesHold = { [unowned own] (key: SyncRecordKey) -> Bool in own.coordinator.isInZone(key) }
        own.library.otherZonesHold = { [unowned shared] (key: SyncRecordKey) -> Bool in shared.coordinator.isInZone(key) }
        if kind == .mac {
            // The coordinator has no hold of its own yet (package M2 adds
            // one); its push filter does the job here.
            for link in [shared, own] {
                link.coordinator.pushOnly = { [unowned link] (record: SyncRecord) -> Bool in !link.library.isHeldBack(record.key) }
            }
        }
        if kind == .phone {
            sharedWriter = PhoneSyncWriter(
                coordinator: shared.coordinator, zone: .shared,
                libraryWritePolicy: self.hasSharingList
                    ? .stage3(isOwner: { true }, ownerSharedTripIDs: { [unowned self] in self.sharingList?.sharedTripIDs ?? [] }) : .disabled
            )
            if self.hasSharingList {
                shared.coordinator.zoneIsComplete = false
                sharedWriter?.ownerRemovalScope = { [unowned self] in self.actedOn }
                sharedWriter?.removalsAreCurrent = { [unowned self] in self.actedOn == self.endedTrips }
            }
            ownWriter = PhoneSyncWriter(
                coordinator: own.coordinator,
                zone: .own(belongs: { [unowned self] (record: SyncRecord) -> Bool in
                    let lookup = { [unowned self] (key: SyncRecordKey) -> SyncRecord? in self.local.record(for: key) }
                    return self.phoneScope().verdict(for: record, lookup: lookup) == .belongs
                })
            )
        }
    }

    var links: [ZoneLink] { [shared, own] }

    var sharingList: OwnerSharingScopeLedger? {
        SyncMerger.decodeOwnerSharingScope(local.record(for: Self.sharingListKey)?.string("memberPersonIDs"))
    }

    /// Whether the own zone has this device's list of shared trips.
    var ownZoneHasSharingList: Bool {
        sharingList == SyncMerger.decodeOwnerSharingScope(own.coordinator.state.base(for: Self.sharingListKey)?.string("memberPersonIDs"))
    }

    /// Writes the owner's new choice into the list, each time a second later.
    private func noteSharing() {
        var list = sharingList ?? OwnerSharingScopeLedger(shareEpoch: 1)
        guard list.sharedTripIDs != sharedTrips else { return }
        let now = (list.entries.values.map(\.updatedAt).max() ?? SyncFixtures.at(0)).addingTimeInterval(1)
        list.record(tripIDs: list.sharedTripIDs.subtracting(sharedTrips), shared: false, at: now)
        list.record(tripIDs: sharedTrips.subtracting(list.sharedTripIDs), shared: true, at: now)
        var row = local.record(for: Self.sharingListKey) ?? SyncRecord(type: .peopleGroup, id: Self.sharingListKey.id, fields: ["name": .string("list")])
        row["memberPersonIDs"] = SyncMerger.encodeOwnerSharingScope(list).map { .string($0) }
        row["updatedAt"] = .date(now)
        if kind == .mac { macEdit(row) } else { phoneWrite(row) }
        OwnerSharingScopeLedger.noteWrite()
        if kind == .phone { actOnSharingList() }
    }

    private var endedTrips: PhoneSyncWriter.RemovalScope {
        sharingList.map { list in .init(epoch: list.shareEpoch, ids: Set(list.entries.filter { !$0.value.shared }.keys)) } ?? .init()
    }

    /// The iPhone's controller hands the ended trips to the sync.
    func actOnSharingList() {
        actedOn = endedTrips
        sharedWriter?.refreshRemovals(force: false)
    }

    // MARK: The Mac

    /// What the Mac app does after a change or a push: fetch every zone,
    /// work out the shared scope, compare the library with each zone and
    /// send.
    func macSync() {
        precondition(kind == .mac)
        for link in links { fetch(link) }
        syncSharedZone()
        syncOwnZone()
    }

    /// Fetches one zone, then decides what it dropped while the other zone
    /// still holds it: on a Mac, the other person's deletion of a link on
    /// this person's photo is a deletion; everything else stays and is held
    /// back from that zone (``ZoneSharedLocalStore``).
    func fetch(_ link: ZoneLink) {
        link.driver.fetch()
        if link.coordinator.state.isCatchingUpAfterRestore { readSinceRestore.insert(link.isOwnZone) }
        let isMac: Bool = kind == .mac
        link.coordinator.settleDroppedAfterFetch { (_: SyncRecord) -> Bool in false }
        link.library.settleDropped { [unowned link] (record: SyncRecord) -> Bool in
            isMac && !link.isOwnZone && ZoneSharedLocalStore.linkWasDeleted(record, zoneHolds: link.coordinator.isInZone)
        }
        guard hasSharingList else { return }
        if !link.isOwnZone { link.coordinator.zoneIsComplete = true }
        if kind == .phone, link.isOwnZone, actsOnSharingList { actOnSharingList() }
        if kind == .mac, link.isOwnZone, let list = sharingList, list.sharedTripIDs != sharedTrips { sharedTrips = list.sharedTripIDs }
    }

    /// The same, one zone at a time: the zones are fetched separately (on
    /// her side they are in two databases, so two engines), and a pass may
    /// run between them.
    func macSyncZoneByZone(ownFirst: Bool) {
        precondition(kind == .mac)
        let steps: [() -> Void] = [
            { [unowned self] () -> Void in self.fetch(self.shared); self.syncSharedZone() },
            { [unowned self] () -> Void in self.fetch(self.own); self.syncOwnZone() }
        ]
        for step in ownFirst ? steps.reversed() : steps { step() }
    }

    /// The first pass after the whole zone was read ends the catch-up.
    private func finishCatchingUp(_ link: ZoneLink, keys: Set<SyncRecordKey>) {
        guard readSinceRestore.remove(link.isOwnZone) != nil else { return }
        link.coordinator.zoneIsComplete = true
        _ = try? link.coordinator.finishCatchingUpAfterRestore(localRecords: Array(local.records.values), sharedKeys: keys)
    }

    /// The shared zone's part of ``macSync()``, without fetching.
    func syncSharedZone(sending: Bool = true) {
        precondition(kind == .mac)
        finishCatchingUp(shared, keys: sharedScope())
        let keys: Set<SyncRecordKey> = sharedScope()
        shared.library.release(outside: keys)
        // A scope update uploads what enters the scope without asking the
        // push filter, so what this zone dropped and the device kept stays
        // out of the scope the coordinator sees.
        shared.coordinator.updateSharedKeys(keys.subtracting(shared.library.heldKeys))
        shared.coordinator.reconcile(localRecords: Array(local.records.values))
        if sending { shared.driver.send() }
    }

    /// The own zone's part of ``macSync()``, without fetching. The own zone
    /// gets its scope from ``OwnZoneScope``, and reconcile sees only the
    /// records in it: given the whole library, the coordinator would let the
    /// other person's photo in because its trip is in the zone (see
    /// ``FourDeviceSyncModelTests/testTheOwnZoneMustReconcileOnlyItsOwnView()``).
    func syncOwnZone() {
        precondition(kind == .mac)
        finishCatchingUp(own, keys: ownZoneScope().includedKeys(records: Array(local.records.values)))
        let scope: Set<SyncRecordKey> = ownZoneScope().includedKeys(records: Array(local.records.values))
        own.library.release(outside: scope)
        let keys: Set<SyncRecordKey> = scope.subtracting(own.library.heldKeys)
        own.coordinator.updateSharedKeys(keys)
        own.coordinator.reconcile(localRecords: ownView(keys))
        own.driver.send()
    }

    /// The rule for this device's person. On his devices every trip is his;
    /// on hers the trips that came from the shared zone, or that hold his
    /// photos, are his.
    func ownZoneScope() -> OwnZoneScope {
        var others = Set<String>()
        if !isOwner {
            others = OwnZoneScope.receivedTrips(records: Array(local.records.values), accounts: own.coordinator.accounts)
            let fromZone = local.records.keys.filter { (key: SyncRecordKey) -> Bool in
                key.type == .trip && shared.coordinator.isInZone(key)
            }
            others.formUnion(fromZone.map(\.id))
        }
        return OwnZoneScope(accounts: own.coordinator.accounts, othersTrips: others)
    }

    func ownView(_ keys: Set<SyncRecordKey>) -> [SyncRecord] {
        local.records.values.filter { (record: SyncRecord) -> Bool in keys.contains(record.key) }
    }

    /// His Mac shares the trips he chose; her Mac the trips that came from
    /// the shared zone (never her own library).
    private func sharedScope() -> Set<SyncRecordKey> {
        let trips: Set<String>
        if isOwner {
            trips = sharedTrips
        } else {
            let inZone = local.records.keys.filter { $0.type == .trip && shared.coordinator.isInZone($0) }
            trips = Set(inZone.map(\.id))
        }
        return SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: Array(local.records.values))
    }

    /// An edit on the Mac. The app does not report single edits; the next
    /// ``macSync()`` finds it.
    func macEdit(_ record: SyncRecord) {
        precondition(kind == .mac)
        local.write(record)
    }

    // MARK: The phone

    /// What the phone does: fetch, then send what it queued. No scope, no
    /// reconcile: a library that is missing something (still downloading,
    /// cleared to save space, restored from an old backup) must never read
    /// as deletions.
    func phoneSync() {
        precondition(kind == .phone)
        for link in links {
            fetch(link)
            link.driver.send()
        }
    }

    /// What the app does after each fetch and at launch.
    func phoneCatchUp() {
        precondition(kind == .phone)
        for writer in phoneWriters { writer.catchUp(localRecords: Array(local.records.values)) }
    }

    /// An edit on the phone. Each zone's ``PhoneSyncWriter`` decides whether
    /// it may go out.
    func phoneWrite(_ record: SyncRecord) {
        precondition(kind == .phone)
        local.write(record)
        for writer in phoneWriters {
            writer.saved([record.key], deleted: [])
        }
    }

    /// Something deleted by hand on the phone. Each zone's ``PhoneSyncWriter``
    /// decides whether the deletion may go out.
    func phoneDelete(_ key: SyncRecordKey) {
        precondition(kind == .phone)
        local.remove(key)
        for writer in phoneWriters {
            writer.saved([], deleted: [key])
        }
    }

    private var phoneWriters: [PhoneSyncWriter] {
        [sharedWriter, ownWriter].compactMap { $0 }
    }

    /// The phone never sends trips or photos, so the trips it counts as the
    /// other person's matter only for chapters' rows, which it does not send
    /// either. On her phone they are the ones from the shared zone.
    private func phoneScope() -> OwnZoneScope {
        var others = Set<String>()
        if !isOwner {
            for key in local.records.keys where key.type == .trip && shared.coordinator.isInZone(key) {
                others.insert(key.id)
            }
        }
        return OwnZoneScope(accounts: own.coordinator.accounts, othersTrips: others)
    }

    // MARK: Reading

    func text(of memoryID: String) -> String? {
        local.record(for: SyncRecordKey(.memory, memoryID))?["text"]?.stringValue
    }

    func has(_ type: SyncRecordType, _ id: String) -> Bool {
        local.record(for: SyncRecordKey(type, id)) != nil
    }

    var nothingQueued: Bool {
        links.allSatisfy { $0.coordinator.pending.isEmpty }
    }
}

final class FourDeviceSyncModelTests: XCTestCase {
    private var sharedZone: InMemorySyncServer!
    private var hisZone: InMemorySyncServer!
    private var herZone: InMemorySyncServer!
    private var hisMac: ModelDevice!
    private var hisPhone: ModelDevice!
    private var herMac: ModelDevice!
    private var herPhone: ModelDevice!

    /// His library: trip t1 (shared) with photo m1, trip t2 (not shared)
    /// with photo m2, a memory on each, a favorite.
    private static let hisLibrary: [SyncRecord] = [
        SyncFixtures.trip("t1", name: "Shared trip"), SyncFixtures.trip("t2", name: "His private trip"),
        SyncFixtures.place("p-city", name: "Synthetic City"),
        SyncFixtures.place("p-spot", name: "Synthetic Spot", parent: "p-city"),
        SyncFixtures.media("m1", trip: "t1", place: "p-spot"),
        SyncFixtures.media("m2", trip: "t2"),
        SyncFixtures.memory("mem1", media: "m1", text: "his words"),
        SyncFixtures.memory("mem2", media: "m2", text: "his private words"),
        SyncFixtures.favorite(media: "m1", on: true)
    ]

    /// Her library: her own trip tb with photo mb, and a memory on it.
    private static let herLibrary: [SyncRecord] = [
        SyncFixtures.trip("tb", name: "Her private trip"),
        SyncFixtures.media("mb", trip: "tb", day: "2023-12-01"),
        SyncFixtures.memory("memb", media: "mb", text: "her private words")
    ]

    override func setUpWithError() throws {
        try build()
    }

    private func build(
        herMacTransport: ((InMemorySyncServer) -> (SyncRecord, String) -> SyncRecord)? = nil,
        herMacReceive: ((SyncRecord, String) -> SyncRecord)? = nil
    ) throws {
        sharedZone = InMemorySyncServer()
        hisZone = InMemorySyncServer()
        herZone = InMemorySyncServer()
        hisMac = try ModelDevice(kind: .mac, isOwner: true, sharedZone: sharedZone, ownZone: hisZone, records: Self.hisLibrary)
        hisPhone = try ModelDevice(kind: .phone, isOwner: true, sharedZone: sharedZone, ownZone: hisZone)
        herMac = try ModelDevice(
            kind: .mac, isOwner: false, sharedZone: sharedZone, ownZone: herZone, records: Self.herLibrary,
            transport: herMacTransport, receive: herMacReceive
        )
        herPhone = try ModelDevice(kind: .phone, isOwner: false, sharedZone: sharedZone, ownZone: herZone)
        hisMac.sharedTrips = ["t1"]
        settle()
    }

    /// Every device syncs until nothing is left to send: Macs first, as
    /// they are the ones that fill the zones.
    private func settle(file: StaticString = #filePath, line: UInt = #line) {
        for _ in 0..<4 {
            hisMac.macSync()
            herMac.macSync()
            hisPhone.phoneSync()
            herPhone.phoneSync()
        }
        for device in [hisMac!, herMac!, hisPhone!, herPhone!] {
            XCTAssertTrue(device.nothingQueued, "every device has sent everything", file: file, line: line)
        }
    }

    private func zoneIDs(_ zone: InMemorySyncServer, _ type: SyncRecordType, _ ids: [String]) -> [String] {
        ids.filter { zone.record(type: type, recordName: SyncRecordName.make(type: type, id: $0)) != nil }
    }

    // MARK: Who sees what

    func testEachDeviceSeesWhatItsPersonMaySee() {
        // His phone: his whole library, through his own zone.
        for (type, id) in [(SyncRecordType.trip, "t1"), (.trip, "t2"), (.mediaItem, "m1"), (.mediaItem, "m2")] {
            XCTAssertTrue(hisPhone.has(type, id), "his phone has \(type) \(id)")
        }
        XCTAssertEqual(hisPhone.text(of: "mem2"), "his private words")
        // Her phone: the shared trip and her own library; nothing of his
        // private trip.
        XCTAssertEqual(herPhone.text(of: "mem1"), "his words")
        XCTAssertEqual(herPhone.text(of: "memb"), "her private words")
        for device in [herMac!, herPhone!] {
            XCTAssertFalse(device.has(.trip, "t2"))
            XCTAssertFalse(device.has(.mediaItem, "m2"))
            XCTAssertNil(device.text(of: "mem2"))
        }
        for device in [hisMac!, hisPhone!] {
            XCTAssertFalse(device.has(.trip, "tb"))
            XCTAssertNil(device.text(of: "memb"))
        }
        // The shared zone holds the shared trip only.
        XCTAssertEqual(zoneIDs(sharedZone, .trip, ["t1", "t2", "tb"]), ["t1"])
        XCTAssertEqual(zoneIDs(sharedZone, .memory, ["mem1", "mem2", "memb"]), ["mem1"])
        // Each own zone holds its person's library, and nothing of the
        // other person's: not his shared trip, photo or the places only his
        // photos use.
        XCTAssertEqual(zoneIDs(hisZone, .memory, ["mem1", "mem2", "memb"]), ["mem1", "mem2"])
        XCTAssertEqual(zoneIDs(herZone, .memory, ["mem1", "mem2", "memb"]), ["memb"])
        XCTAssertEqual(zoneIDs(hisZone, .trip, ["t1", "t2", "tb"]), ["t1", "t2"])
        XCTAssertEqual(zoneIDs(herZone, .trip, ["t1", "t2", "tb"]), ["tb"])
        XCTAssertEqual(zoneIDs(herZone, .mediaItem, ["m1", "m2", "mb"]), ["mb"])
        XCTAssertEqual(zoneIDs(hisZone, .place, ["p-city", "p-spot"]), ["p-city", "p-spot"])
        XCTAssertEqual(zoneIDs(herZone, .place, ["p-city", "p-spot"]), [])
        XCTAssertEqual(zoneIDs(hisZone, .favorite, ["m1:" + SyncFixtures.ownerAccount]), ["m1:" + SyncFixtures.ownerAccount])
        // Who wrote what reads the same on every device.
        let onHerPhone: SyncRecord? = herPhone.local.record(for: SyncRecordKey(.memory, "mem1"))
        XCTAssertEqual(herPhone.shared.coordinator.accounts.role(of: onHerPhone?["authorAccountID"]?.stringValue), .partner)
        let onHisPhone: SyncRecord? = hisPhone.local.record(for: SyncRecordKey(.memory, "mem1"))
        XCTAssertEqual(hisPhone.shared.coordinator.accounts.role(of: onHisPhone?["authorAccountID"]?.stringValue), .me)
    }

    func testWordsOnTheOtherPersonsPhotoEnterNeitherOwnZone() {
        herPhone.phoneWrite(SyncFixtures.memory("her-on-m1", media: "m1", text: "her words on his photo", at: 10))
        XCTAssertTrue(herPhone.own.coordinator.pending.isEmpty, "her phone keeps her words on his photo out of her zone")
        settle()
        XCTAssertEqual(hisMac.text(of: "her-on-m1"), "her words on his photo")
        XCTAssertEqual(hisPhone.text(of: "her-on-m1"), "her words on his photo", "his phone reads her words from the shared zone")
        XCTAssertEqual(herMac.text(of: "her-on-m1"), "her words on his photo")
        XCTAssertEqual(zoneIDs(hisZone, .memory, ["her-on-m1"]), [], "only his own writing goes into his zone")
        XCTAssertEqual(zoneIDs(herZone, .memory, ["her-on-m1"]), [], "her words go where his photo goes: the shared zone only")
        XCTAssertEqual(zoneIDs(sharedZone, .memory, ["her-on-m1"]), ["her-on-m1"])
    }

    /// His reply to her comment rests on her comment, so it stays out of
    /// his zone like her comment does; his comment on his own memory goes in.
    func testAReplyToTheOtherPersonsCommentStaysOutOfTheOwnZone() {
        herPhone.phoneWrite(SyncFixtures.comment("her-c", memory: "mem1", text: "her comment", author: SyncFixtures.partnerAccount, at: 10))
        settle()
        hisPhone.phoneWrite(SyncFixtures.comment("his-reply", memory: "mem1", parent: "her-c", text: "his reply", at: 11))
        hisPhone.phoneWrite(SyncFixtures.comment("his-c", memory: "mem1", text: "his own comment", at: 12))
        settle()
        XCTAssertEqual(zoneIDs(hisZone, .comment, ["her-c", "his-reply", "his-c"]), ["his-c"])
        XCTAssertEqual(zoneIDs(herZone, .comment, ["her-c", "his-reply", "his-c"]), [])
        XCTAssertEqual(zoneIDs(sharedZone, .comment, ["her-c", "his-reply", "his-c"]), ["her-c", "his-reply", "his-c"])
        XCTAssertTrue(herMac.has(.comment, "his-reply"))
    }

    // MARK: One library, two zones

    func testHisPhoneMemoryOnASharedPhotoReachesEveryDevice() {
        hisPhone.phoneWrite(SyncFixtures.memory("phone-mem", media: "m1", text: "written on his phone", at: 20))
        XCTAssertEqual(hisPhone.shared.coordinator.pending.count, 1, "the photo is in the shared zone: the words go there at once")
        XCTAssertEqual(hisPhone.own.coordinator.pending.count, 1)
        settle()
        for device in [hisMac!, herMac!, herPhone!] {
            XCTAssertEqual(device.text(of: "phone-mem"), "written on his phone")
        }
        let onHerMac: SyncRecord? = herMac.local.record(for: SyncRecordKey(.memory, "phone-mem"))
        XCTAssertEqual(onHerMac?["authorAccountID"], .string(SyncFixtures.ownerAccount))
        XCTAssertEqual(zoneIDs(sharedZone, .memory, ["phone-mem"]), ["phone-mem"])
        XCTAssertEqual(zoneIDs(hisZone, .memory, ["phone-mem"]), ["phone-mem"])
    }

    func testHisPhoneMemoryOnAPrivatePhotoStaysInHisZone() {
        hisPhone.phoneWrite(SyncFixtures.memory("phone-private", media: "m2", text: "only for me", at: 20))
        XCTAssertTrue(hisPhone.shared.coordinator.pending.isEmpty, "the photo is not shared: nothing for the shared zone")
        settle()
        XCTAssertEqual(hisMac.text(of: "phone-private"), "only for me", "his Mac gets it through his own zone")
        XCTAssertEqual(zoneIDs(sharedZone, .memory, ["phone-private"]), [], "his Mac does not share it either")
        XCTAssertNil(herMac.text(of: "phone-private"))
        XCTAssertNil(herPhone.text(of: "phone-private"))
    }

    func testWordsFromHisPhoneFollowATripHisMacSharesLater() {
        hisPhone.phoneWrite(SyncFixtures.memory("phone-private", media: "m2", text: "now shared", at: 20))
        settle()
        hisMac.sharedTrips = ["t1", "t2"]
        settle()
        // Arrived on his Mac from his own zone; his Mac then put it in the
        // shared zone with the trip.
        XCTAssertEqual(herMac.text(of: "phone-private"), "now shared")
        XCTAssertEqual(herPhone.text(of: "phone-private"), "now shared")
        XCTAssertEqual(herPhone.text(of: "mem2"), "his private words")
    }

    func testAnEditOnHisMacReachesHisPhoneThroughBothZonesWithoutAConflict() {
        var trip: SyncRecord = hisMac.local.record(for: SyncRecordKey(.trip, "t1"))!
        trip["name"] = .string("Renamed on his Mac")
        trip["updatedAt"] = .date(SyncFixtures.at(30))
        hisMac.macEdit(trip)
        hisMac.macSync()
        var merges: [SyncMergeResult] = []
        for link in hisPhone.links { merges += link.driver.fetch() }
        // The second zone brings what the first already put in the
        // library: the coordinator merges it as if edited here, finds
        // nothing to send and no conflict.
        XCTAssertTrue(merges.allSatisfy { $0.conflictingFields.isEmpty && !$0.needsUpload })
        XCTAssertTrue(hisPhone.nothingQueued)
        settle()
        for device in [hisPhone!, herMac!, herPhone!] {
            XCTAssertEqual(device.local.record(for: SyncRecordKey(.trip, "t1"))?["name"], .string("Renamed on his Mac"))
        }
    }

    func testOfflineEditsOnHisMacAndPhoneEndTheSameInBothZones() {
        var onMac: SyncRecord = hisMac.local.record(for: SyncRecordKey(.memory, "mem1"))!
        onMac["text"] = .string("Mac version")
        onMac["updatedAt"] = .date(SyncFixtures.at(100))
        hisMac.macEdit(onMac)
        var onPhone: SyncRecord = hisPhone.local.record(for: SyncRecordKey(.memory, "mem1"))!
        onPhone["text"] = .string("phone version")
        onPhone["updatedAt"] = .date(SyncFixtures.at(200))
        hisPhone.phoneWrite(onPhone)

        hisMac.macSync()
        settle()

        for device in [hisMac!, hisPhone!, herMac!, herPhone!] {
            XCTAssertEqual(device.text(of: "mem1"), "phone version", "the later edit wins everywhere")
        }
        for zone in [sharedZone!, hisZone!] {
            let record: SyncRecord? = zone.record(type: .memory, recordName: SyncRecordName.make(type: .memory, id: "mem1"))
            XCTAssertEqual(record?["text"], .string("phone version"))
        }
        // The losing words are kept once, under one ID, on his devices.
        for device in [hisMac!, hisPhone!] {
            let kept: [SyncRecord] = device.local.records.values.filter { $0.type == .memoryRevision }
            XCTAssertEqual(kept.map { $0["text"] }, [.string("Mac version")])
        }
    }

    /// The two zones can briefly disagree: her rename reached the shared
    /// zone, his later rename only his own zone so far. His phone takes
    /// both in and keeps the later one. Without ``SyncCoordinator/pushOnly``
    /// it would read his rename as an edit made on the phone and send the
    /// trip to the shared zone; with it, it sends nothing, and his Mac
    /// settles the shared zone on its next sync.
    func testZonesThatDisagreeForAMomentNeverMakeThePhoneSendATrip() throws {
        try zonesDisagree(ownZoneFirst: true)
        try build()
        try zonesDisagree(ownZoneFirst: false)
    }

    private func zonesDisagree(ownZoneFirst: Bool, file: StaticString = #filePath, line: UInt = #line) throws {
        var hers: SyncRecord = herMac.local.record(for: SyncRecordKey(.trip, "t1"))!
        hers["name"] = .string("her name")
        hers["updatedAt"] = .date(SyncFixtures.at(95))
        herMac.macEdit(hers)
        herMac.macSync()
        var his: SyncRecord = hisMac.local.record(for: SyncRecordKey(.trip, "t1"))!
        his["name"] = .string("his name")
        his["updatedAt"] = .date(SyncFixtures.at(99))
        hisMac.macEdit(his)
        // His Mac reaches only his own zone this time.
        hisMac.own.driver.fetch()
        hisMac.syncOwnZone()

        var merges: [SyncMergeResult] = []
        // In either order: the zone fetched second brings a name that
        // differs from the one the first put in the phone's library.
        let order: [ZoneLink] = ownZoneFirst ? [hisPhone.own, hisPhone.shared] : [hisPhone.shared, hisPhone.own]
        for link in order { merges += link.driver.fetch() }
        XCTAssertEqual(merges.map(\.conflictingFields), [["name"]], file: file, line: line)
        XCTAssertTrue(hisPhone.nothingQueued, "the phone sends no trip, even after a merge", file: file, line: line)
        XCTAssertEqual(hisPhone.local.record(for: SyncRecordKey(.trip, "t1"))?["name"], .string("his name"), file: file, line: line)

        settle()
        for device in [hisMac!, herMac!, hisPhone!, herPhone!] {
            XCTAssertEqual(device.local.record(for: SyncRecordKey(.trip, "t1"))?["name"], .string("his name"))
        }
        for zone in [sharedZone!, hisZone!] {
            XCTAssertEqual(zone.record(type: .trip, recordName: SyncRecordName.make(type: .trip, id: "t1"))?["name"], .string("his name"))
        }
    }

    // What left the share is gone from every device, new ones included.
    // These were the two known gaps of the first model (PR #286), where
    // each Mac mirrored its whole library into its own zone, the other
    // person's shared photos included; plan section 5.4 closes them with
    // ``OwnZoneScope``.

    /// She takes a photo back out of his shared trip: it was never in his
    /// zone, so it leaves his Mac, his phone and any new phone of his.
    func testHerPhotoThatLeftTheShareIsGoneFromHisNewPhone() throws {
        var hers: SyncRecord = SyncFixtures.media("hp", trip: "t1")
        herMac.macEdit(hers)
        herMac.macEdit(SyncFixtures.memory("hpm", media: "hp", text: "her words on her photo", at: 4))
        settle()
        XCTAssertTrue(hisPhone.has(.mediaItem, "hp"), "his phone sees her photo through the shared zone")
        XCTAssertEqual(zoneIDs(hisZone, .mediaItem, ["hp"]), [], "her photo in his shared trip never enters his zone")
        XCTAssertEqual(zoneIDs(herZone, .mediaItem, ["hp"]), ["hp"], "her photo in his trip is still hers")
        XCTAssertEqual(zoneIDs(herZone, .memory, ["hpm"]), ["hpm"])
        XCTAssertEqual(zoneIDs(herZone, .trip, ["t1"]), [], "his trip stays out of her zone")

        hers = herMac.local.record(for: SyncRecordKey(.mediaItem, "hp"))!
        hers["tripID"] = .reference("tb")
        hers["updatedAt"] = .date(SyncFixtures.at(5))
        herMac.macEdit(hers)
        settle()
        XCTAssertEqual(zoneIDs(sharedZone, .mediaItem, ["hp"]), [])
        XCTAssertFalse(hisMac.has(.mediaItem, "hp"))
        XCTAssertFalse(hisPhone.has(.mediaItem, "hp"), "his phone saw the shared zone's deletion")
        XCTAssertNil(hisPhone.text(of: "hpm"))

        XCTAssertEqual(zoneIDs(hisZone, .mediaItem, ["hp"]), [])
        let newPhone = try ModelDevice(kind: .phone, isOwner: true, sharedZone: sharedZone, ownZone: hisZone)
        newPhone.phoneSync()
        XCTAssertFalse(newPhone.has(.mediaItem, "hp"), "a new phone of his does not show it")
        XCTAssertNil(newPhone.text(of: "hpm"))
        XCTAssertTrue(newPhone.has(.mediaItem, "m1"), "his own photos are there")
        XCTAssertEqual(newPhone.text(of: "mem2"), "his private words")
        // Her phone keeps her photo: it left the shared zone, not her zone.
        XCTAssertEqual(herPhone.local.record(for: SyncRecordKey(.mediaItem, "hp"))?["tripID"], .reference("tb"))
        XCTAssertEqual(herPhone.text(of: "hpm"), "her words on her photo")
        // Her new phone has them too, from her zone.
        let herNewPhone = try ModelDevice(kind: .phone, isOwner: false, sharedZone: sharedZone, ownZone: herZone)
        herNewPhone.phoneSync()
        XCTAssertEqual(herNewPhone.local.record(for: SyncRecordKey(.mediaItem, "hp"))?["tripID"], .reference("tb"))
        XCTAssertEqual(herNewPhone.text(of: "hpm"), "her words on her photo")
    }

    /// He stops sharing a trip: his photo leaves the shared zone and her
    /// devices, and was never in her zone, so a new phone of hers does not
    /// show it either.
    func testHisPhotoIsGoneFromHerNewPhoneAfterHeUnshares() throws {
        XCTAssertEqual(zoneIDs(herZone, .mediaItem, ["m1"]), [], "his shared photo never enters her zone")
        hisMac.sharedTrips = []
        settle()
        XCTAssertEqual(zoneIDs(sharedZone, .mediaItem, ["m1"]), [])
        XCTAssertFalse(herMac.has(.mediaItem, "m1"))
        XCTAssertFalse(herPhone.has(.mediaItem, "m1"))

        XCTAssertEqual(zoneIDs(herZone, .mediaItem, ["m1"]), [])
        XCTAssertEqual(zoneIDs(herZone, .memory, ["mem1"]), [], "his words were never in her zone")
        let newPhone = try ModelDevice(kind: .phone, isOwner: false, sharedZone: sharedZone, ownZone: herZone)
        newPhone.phoneSync()
        XCTAssertFalse(newPhone.has(.mediaItem, "m1"), "a new phone of hers does not show it")
        XCTAssertFalse(newPhone.has(.trip, "t1"))
        XCTAssertEqual(newPhone.text(of: "memb"), "her private words")
        XCTAssertTrue(hisPhone.has(.mediaItem, "m1"), "his phone keeps his photo: it left the shared zone, not his zone")
        XCTAssertTrue(hisPhone.has(.trip, "t1"))
        XCTAssertEqual(hisPhone.text(of: "mem1"), "his words")
    }

    /// Deleted for good on his Mac: it leaves both zones, and so his phone.
    func testAPhotoDeletedOnHisMacLeavesHisPhoneThroughBothZones() {
        hisMac.local.remove(SyncRecordKey(.memory, "mem1"))
        hisMac.local.remove(SyncRecordKey(.favorite, "m1:" + SyncAccountMap.localAlias))
        hisMac.local.remove(SyncRecordKey(.mediaItem, "m1"))
        settle()
        for zone in [sharedZone!, hisZone!] {
            XCTAssertEqual(zoneIDs(zone, .mediaItem, ["m1"]), [])
        }
        for device in [hisPhone!, herMac!, herPhone!] {
            XCTAssertFalse(device.has(.mediaItem, "m1"))
            XCTAssertNil(device.text(of: "mem1"))
        }
    }

    /// A photo of his that turns out to be hers (two copies of one file met
    /// on the server and kept her as the owner) leaves his zone with what
    /// rests on it. His Mac keeps them; only the zone lets go.
    func testAPhotoThatStopsBeingHisLeavesHisZoneButNotHisMac() {
        XCTAssertEqual(zoneIDs(hisZone, .mediaItem, ["m2"]), ["m2"])
        var photo: SyncRecord = hisMac.local.record(for: SyncRecordKey(.mediaItem, "m2"))!
        photo["ownerAccountID"] = .string(SyncFixtures.partnerAccount)
        hisMac.macEdit(photo)
        settle()
        XCTAssertEqual(zoneIDs(hisZone, .mediaItem, ["m2"]), [])
        XCTAssertEqual(zoneIDs(hisZone, .memory, ["mem2"]), [], "his words on it went with it")
        XCTAssertTrue(hisMac.has(.mediaItem, "m2"), "the zone let go, not his Mac")
        XCTAssertEqual(hisMac.text(of: "mem2"), "his private words")
    }

    /// Why ``ModelDevice/syncOwnZone()`` hands reconcile only the own-zone
    /// view: given the whole library, the coordinator adds a changed record
    /// to its zone when what it rests on is there (right for the shared
    /// zone), and her photo rests on his trip, which is in his zone.
    func testTheOwnZoneMustReconcileOnlyItsOwnView() {
        herMac.macEdit(SyncFixtures.media("hp", trip: "t1"))
        settle()
        XCTAssertTrue(hisMac.has(.mediaItem, "hp"))
        hisMac.own.coordinator.reconcile(localRecords: Array(hisMac.local.records.values))
        let queued: [SyncRecordKey] = hisMac.own.coordinator.pending.nextBatch().map(\.key)
        XCTAssertTrue(queued.contains(SyncRecordKey(.mediaItem, "hp")), "the whole library would let her photo in")
    }

    /// The same for single edits: an edit of her photo's time zone on his
    /// Mac, reported to his own zone's coordinator, would take her photo
    /// in. So the own zone admits a changed record by ``OwnZoneScope``
    /// first (the scale test does it with the coordinator's filter).
    func testTheOwnZoneMustAdmitSingleEditsByTheRule() {
        herMac.macEdit(SyncFixtures.media("hp", trip: "t1"))
        settle()
        var hers: SyncRecord = hisMac.local.record(for: SyncRecordKey(.mediaItem, "hp"))!
        hers["timeZoneIdentifier"] = .string("Etc/GMT-2")
        hers["updatedAt"] = .date(SyncFixtures.at(30))
        hisMac.local.write(hers)
        hisMac.own.coordinator.localRecordChanged(hers.key)
        let queued: [SyncRecordKey] = hisMac.own.coordinator.pending.nextBatch().map(\.key)
        XCTAssertEqual(queued, [SyncRecordKey(.mediaItem, "hp")], "without the rule her photo would go in")
        let verdict: OwnZoneVerdict = hisMac.ownZoneScope().verdict(for: hers) { (key: SyncRecordKey) -> SyncRecord? in hisMac.local.record(for: key) }
        XCTAssertEqual(verdict, .excluded)
    }

    // MARK: The phone only pushes

    func testAPhoneMissingPartOfItsLibraryTakesNothingOutOfAnyZone() {
        let sharedBefore: Int = sharedZone.recordCount
        let hisBefore: Int = hisZone.recordCount
        // His phone lost most of its library (cleared to save space, or a
        // download cut short), then he writes something and it syncs.
        for key in Array(hisPhone.local.records.keys) where key.type != .memory {
            hisPhone.local.remove(key)
        }
        // Her phone too.
        for key in Array(herPhone.local.records.keys) where key.type == .trip || key.type == .mediaItem {
            herPhone.local.remove(key)
        }
        hisPhone.phoneWrite(SyncFixtures.comment("c1", memory: "mem1", text: "a comment from his phone", at: 40))
        herPhone.phoneWrite(SyncFixtures.favorite(media: "m1", on: true, at: 41))
        hisPhone.phoneSync()
        herPhone.phoneSync()

        XCTAssertEqual(sharedZone.recordCount, sharedBefore + 2, "only the two new records were added")
        // His phone no longer has the photo the comment rests on, so it
        // cannot tell whether the comment belongs in his zone and leaves
        // it to his Mac, which puts it there once it arrives.
        XCTAssertEqual(hisZone.recordCount, hisBefore)

        // Meanwhile his Mac renames the shared trip and writes more.
        var trip: SyncRecord = hisMac.local.record(for: SyncRecordKey(.trip, "t1"))!
        trip["name"] = .string("Renamed while the phones were partial")
        trip["updatedAt"] = .date(SyncFixtures.at(42))
        hisMac.macEdit(trip)
        hisMac.macEdit(SyncFixtures.memory("mem3", media: "m1", text: "more from his Mac", at: 43))
        settle()
        XCTAssertEqual(sharedZone.recordCount, sharedBefore + 3)
        XCTAssertEqual(hisZone.recordCount, hisBefore + 2)
        XCTAssertEqual(zoneIDs(hisZone, .comment, ["c1"]), ["c1"], "his Mac put his comment in his zone")
        XCTAssertEqual(hisPhone.text(of: "mem3"), "more from his Mac")
        XCTAssertEqual(herPhone.text(of: "mem3"), "more from his Mac")
        XCTAssertEqual(hisPhone.local.record(for: SyncRecordKey(.trip, "t1"))?["name"], .string("Renamed while the phones were partial"))
        XCTAssertTrue(hisMac.has(.trip, "t1"))
        XCTAssertTrue(herMac.has(.mediaItem, "m1"))
        XCTAssertEqual(herMac.text(of: "mem1"), "his words")
        XCTAssertTrue(herMac.has(.comment, "c1"))
        XCTAssertEqual(
            hisMac.local.record(for: SyncRecordKey(.favorite, "m1:" + SyncFixtures.partnerAccount))?["isFavorite"], .bool(true)
        )
    }

    /// With ``PhoneSyncWriter`` installed, the coordinator's phone guard
    /// refuses ``SyncCoordinator/reconcile(localRecords:)``, so missing
    /// records on a phone never queue saves or deletions.
    func testReconcileOnAPhoneMissingPartOfItsLibraryIsRefusedByThePhoneGuard() {
        hisPhone.local.remove(SyncRecordKey(.trip, "t1"))
        hisPhone.local.remove(SyncRecordKey(.mediaItem, "m1"))
        hisPhone.shared.coordinator.reconcile(localRecords: Array(hisPhone.local.records.values))
        XCTAssertTrue(
            hisPhone.shared.coordinator.pending.isEmpty,
            "phone guard refuses reconcile: 0 pending saves and 0 pending deletions"
        )
        XCTAssertTrue(hisPhone.nothingQueued)
    }

    func testThePhoneNeverSendsPhotosTripsOrTheOtherPersonsWords() {
        var photo: SyncRecord = hisPhone.local.record(for: SyncRecordKey(.mediaItem, "m1"))!
        photo["tripID"] = .reference("t2")
        hisPhone.phoneWrite(photo)
        var trip: SyncRecord = hisPhone.local.record(for: SyncRecordKey(.trip, "t1"))!
        trip["name"] = .string("renamed on a phone")
        hisPhone.phoneWrite(trip)
        var hers: SyncRecord = herPhone.local.record(for: SyncRecordKey(.memory, "mem1"))!
        hers["text"] = .string("tampered")
        herPhone.phoneWrite(hers)
        XCTAssertTrue(hisPhone.nothingQueued)
        XCTAssertTrue(herPhone.nothingQueued)
    }

    func testDeletingSomethingNotItsOwnOnAPhoneStaysOnThatPhone() {
        let sharedBefore: Int = sharedZone.recordCount
        let hisBefore: Int = hisZone.recordCount
        hisPhone.phoneDelete(SyncRecordKey(.trip, "t1"))
        hisPhone.phoneDelete(SyncRecordKey(.mediaItem, "m2"))
        herPhone.phoneDelete(SyncRecordKey(.memory, "mem1"))
        XCTAssertTrue(hisPhone.nothingQueued)
        XCTAssertTrue(herPhone.nothingQueued)
        settle()
        XCTAssertEqual(sharedZone.recordCount, sharedBefore)
        XCTAssertEqual(hisZone.recordCount, hisBefore)
        XCTAssertTrue(hisMac.has(.trip, "t1"))
        XCTAssertTrue(hisMac.has(.mediaItem, "m2"))
        XCTAssertEqual(herMac.text(of: "mem1"), "his words")
    }

    func testAMemoryDeletedByHandOnHisPhoneLeavesEveryDevice() {
        hisPhone.phoneDelete(SyncRecordKey(.memory, "mem1"))
        settle()
        for device in [hisMac!, herMac!, herPhone!] {
            XCTAssertNil(device.text(of: "mem1"))
        }
        XCTAssertEqual(zoneIDs(sharedZone, .memory, ["mem1"]), [])
        XCTAssertEqual(zoneIDs(hisZone, .memory, ["mem1"]), [])
        XCTAssertTrue(hisMac.has(.mediaItem, "m1"), "the photo stays")
    }

    /// His phone no longer has the photo (cleared to save space) when he
    /// deletes his memory on it. It cannot tell whether the memory belongs
    /// in his zone, but his zone holds it, so the deletion goes there as
    /// well as to the shared zone. Sent to the shared zone alone, his Mac
    /// would keep the memory (his zone still has it) and send it back.
    func testAMemoryDeletedOnAPhoneWithoutItsPhotoLeavesEveryDevice() {
        hisPhone.local.remove(SyncRecordKey(.mediaItem, "m1"))
        hisPhone.phoneDelete(SyncRecordKey(.memory, "mem1"))
        settle()
        for device in [hisMac!, hisPhone!, herMac!, herPhone!] {
            XCTAssertNil(device.text(of: "mem1"))
        }
        XCTAssertEqual(zoneIDs(sharedZone, .memory, ["mem1"]), [])
        XCTAssertEqual(zoneIDs(hisZone, .memory, ["mem1"]), [])
        XCTAssertTrue(hisMac.has(.mediaItem, "m1"), "the photo stays")
    }

    /// The same on a photo that is not shared: his zone is the only place
    /// the memory is, so only the phone's deletion there takes it away.
    func testAMemoryOnAPrivatePhotoDeletedOnAPhoneWithoutThePhotoLeavesHisMac() {
        hisPhone.local.remove(SyncRecordKey(.mediaItem, "m2"))
        hisPhone.phoneDelete(SyncRecordKey(.memory, "mem2"))
        settle()
        XCTAssertNil(hisMac.text(of: "mem2"))
        XCTAssertEqual(zoneIDs(hisZone, .memory, ["mem2"]), [])
        XCTAssertTrue(hisMac.has(.mediaItem, "m2"), "the photo stays")
    }

    /// A Mac fetches one zone and runs its pass before it fetches the other
    /// (on her side the two zones are in two databases, with an engine
    /// each). A deletion that reached both zones must not come back from
    /// the pass in between, on either side, in either order.
    func testADeletionStaysDeletedWhenAMacSyncsOneZoneAtATime() throws {
        for ownFirst in [false, true] {
            try build()
            herMac.macEdit(SyncFixtures.media("hp", trip: "t1"))
            herMac.macEdit(SyncFixtures.memory("hpm", media: "hp", text: "her words on her photo", at: 4))
            settle()
            XCTAssertEqual(zoneIDs(herZone, .memory, ["hpm"]), ["hpm"])
            XCTAssertEqual(zoneIDs(sharedZone, .memory, ["hpm"]), ["hpm"])

            hisPhone.phoneDelete(SyncRecordKey(.memory, "mem1"))
            herPhone.phoneDelete(SyncRecordKey(.memory, "hpm"))
            hisPhone.phoneSync()
            herPhone.phoneSync()
            for mac in [hisMac!, herMac!] {
                mac.macSyncZoneByZone(ownFirst: ownFirst)
                mac.macSyncZoneByZone(ownFirst: ownFirst)
            }
            XCTAssertNil(hisMac.text(of: "mem1"), "own zone first: \(ownFirst)")
            XCTAssertNil(herMac.text(of: "hpm"), "own zone first: \(ownFirst)")
            settle()
            for device in [hisMac!, hisPhone!, herMac!, herPhone!] {
                XCTAssertNil(device.text(of: "mem1"), "own zone first: \(ownFirst)")
                XCTAssertNil(device.text(of: "hpm"), "own zone first: \(ownFirst)")
            }
            for zone in [sharedZone!, hisZone!, herZone!] {
                XCTAssertEqual(zoneIDs(zone, .memory, ["mem1", "hpm"]), [], "own zone first: \(ownFirst)")
            }
            XCTAssertTrue(herPhone.has(.mediaItem, "hp"), "her photo stays")
        }
    }

    /// Her deletion of something both may change (a tag on his photo)
    /// reaches only the shared zone. His Mac sees the shared zone drop the
    /// tag while it still holds the photo, so the tag was deleted, not
    /// taken out of the share: his Mac deletes it and takes it out of his
    /// zone too; his phone, which kept it while his zone still held it,
    /// follows. Nothing sends it back.
    func testHerDeletingATagOnHisPhotoLeavesHisZoneToo() {
        let tagOnM1: SyncRecord = SyncFixtures.mediaTag(media: "m1", tag: "tag-x")
        hisMac.macEdit(SyncFixtures.tag("tag-x", name: "synthetic tag"))
        hisMac.macEdit(tagOnM1)
        settle()
        XCTAssertEqual(zoneIDs(sharedZone, .mediaTag, [tagOnM1.id]), [tagOnM1.id])
        XCTAssertEqual(zoneIDs(hisZone, .mediaTag, [tagOnM1.id]), [tagOnM1.id])
        XCTAssertTrue(herMac.has(.mediaTag, tagOnM1.id))

        herMac.local.remove(tagOnM1.key)
        herMac.macSync()
        XCTAssertEqual(zoneIDs(sharedZone, .mediaTag, [tagOnM1.id]), [])
        hisPhone.phoneSync()
        XCTAssertTrue(hisPhone.has(.mediaTag, tagOnM1.id), "his zone still holds it until his Mac has seen the deletion")
        settle()
        for device in [hisMac!, hisPhone!, herMac!, herPhone!] {
            XCTAssertFalse(device.has(.mediaTag, tagOnM1.id))
        }
        for zone in [sharedZone!, hisZone!] {
            XCTAssertEqual(zoneIDs(zone, .mediaTag, [tagOnM1.id]), [])
        }
        XCTAssertTrue(hisPhone.has(.mediaItem, "m1"))
    }

    /// Right after he stops sharing a trip, her photo is still in it on his
    /// Mac for a moment. The trip is still his: it stays in his zone and on
    /// his phone.
    func testHisTripStaysHisRightAfterHeStopsSharingIt() {
        herMac.macEdit(SyncFixtures.media("hp", trip: "t1"))
        settle()
        XCTAssertTrue(hisMac.has(.mediaItem, "hp"))
        XCTAssertEqual(zoneIDs(hisZone, .trip, ["t1"]), ["t1"], "his trip holding her photo is his")
        hisMac.sharedTrips = []
        // His own zone's pass first, while her photo is still in the trip.
        hisMac.macSyncZoneByZone(ownFirst: true)
        XCTAssertEqual(zoneIDs(hisZone, .trip, ["t1"]), ["t1"], "his trip stays in his zone")
        hisPhone.phoneSync()
        XCTAssertTrue(hisPhone.has(.trip, "t1"))
        settle()
        XCTAssertEqual(zoneIDs(hisZone, .trip, ["t1"]), ["t1"])
        XCTAssertTrue(hisPhone.has(.trip, "t1"))
        XCTAssertEqual(hisPhone.text(of: "mem1"), "his words")
    }

    /// His second Mac (the own zone keeps one person's Macs alike) sees his
    /// trip, photo and words leave the shared zone after he stops sharing
    /// the trip, before it knows he did. It must keep them, on every device
    /// of his, and must not share them again.
    func testHisOtherMacKeepsWhatLeftTheShareAndDoesNotShareItAgain() throws {
        let hisOtherMac = try ModelDevice(kind: .mac, isOwner: true, sharedZone: sharedZone, ownZone: hisZone)
        hisOtherMac.sharedTrips = ["t1"]
        for _ in 0..<3 { hisOtherMac.macSync() }
        XCTAssertEqual(hisOtherMac.text(of: "mem1"), "his words")

        hisMac.sharedTrips = []
        settle()
        XCTAssertEqual(zoneIDs(sharedZone, .mediaItem, ["m1"]), [])
        // His other Mac still thinks t1 is shared.
        for _ in 0..<3 { hisOtherMac.macSync() }
        settle()
        for device in [hisMac!, hisOtherMac, hisPhone!] {
            XCTAssertTrue(device.has(.trip, "t1"))
            XCTAssertTrue(device.has(.mediaItem, "m1"))
            XCTAssertEqual(device.text(of: "mem1"), "his words")
        }
        XCTAssertEqual(zoneIDs(hisZone, .mediaItem, ["m1"]), ["m1"])
        XCTAssertEqual(zoneIDs(hisZone, .memory, ["mem1"]), ["mem1"])
        XCTAssertEqual(zoneIDs(sharedZone, .mediaItem, ["m1"]), [], "not shared again")
        XCTAssertEqual(zoneIDs(sharedZone, .memory, ["mem1"]), [])
        XCTAssertFalse(herMac.has(.mediaItem, "m1"))
    }

    /// A tag both use: he takes it off his shared photo, so no shared photo
    /// uses it and his Mac takes it out of the shared zone. Her photo still
    /// carries it, so it stays with her.
    func testATagBothUseStaysWithHerWhenItLeavesTheShare() {
        let onHis: SyncRecord = SyncFixtures.mediaTag(media: "m1", tag: "tag-x")
        let onHers: SyncRecord = SyncFixtures.mediaTag(media: "mb", tag: "tag-x")
        hisMac.macEdit(SyncFixtures.tag("tag-x", name: "synthetic tag"))
        hisMac.macEdit(onHis)
        settle()
        herMac.macEdit(onHers)
        settle()
        XCTAssertEqual(zoneIDs(herZone, .tag, ["tag-x"]), ["tag-x"])

        hisMac.local.remove(onHis.key)
        settle()
        XCTAssertEqual(zoneIDs(sharedZone, .tag, ["tag-x"]), [])
        for device in [herMac!, herPhone!] {
            XCTAssertTrue(device.has(.tag, "tag-x"))
            XCTAssertTrue(device.has(.mediaTag, onHers.id))
            XCTAssertFalse(device.has(.mediaTag, onHis.id))
        }
        XCTAssertEqual(zoneIDs(herZone, .tag, ["tag-x"]), ["tag-x"])
    }

    /// Her photo in his trip, with a place and a tag only it uses: when he
    /// stops sharing the trip, they leave the shared zone, and stay with her.
    func testHerPlaceAndTagStayWithHerWhenHeStopsSharing() {
        herMac.macEdit(SyncFixtures.place("p-her", name: "Synthetic place of hers"))
        herMac.macEdit(SyncFixtures.media("hp", trip: "t1", place: "p-her"))
        herMac.macEdit(SyncFixtures.tag("tag-her", name: "synthetic tag of hers"))
        herMac.macEdit(SyncFixtures.mediaTag(media: "hp", tag: "tag-her"))
        settle()
        XCTAssertEqual(zoneIDs(sharedZone, .place, ["p-her"]), ["p-her"])
        XCTAssertEqual(zoneIDs(herZone, .place, ["p-her"]), ["p-her"])

        hisMac.sharedTrips = []
        settle()
        XCTAssertEqual(zoneIDs(sharedZone, .place, ["p-her"]), [])
        XCTAssertEqual(zoneIDs(sharedZone, .tag, ["tag-her"]), [])
        for device in [herMac!, herPhone!] {
            XCTAssertTrue(device.has(.mediaItem, "hp"))
            XCTAssertTrue(device.has(.place, "p-her"))
            XCTAssertTrue(device.has(.tag, "tag-her"))
        }
        XCTAssertEqual(zoneIDs(herZone, .place, ["p-her"]), ["p-her"])
        XCTAssertEqual(zoneIDs(herZone, .tag, ["tag-her"]), ["tag-her"])
    }

    /// His Mac fetches both zones while a memory his phone wrote is in
    /// both, before any pass; then his phone deletes it and his Mac fetches
    /// only his zone. The memory is held back from his zone, and the pass
    /// that follows (whose scope still holds the memory) must not upload it
    /// again: a scope update does not ask the push filter.
    func testARecordHeldBackFromAZoneStaysOutOfItWhenItsScopeStillHoldsIt() {
        let key = SyncRecordKey(.memory, "mem4")
        hisPhone.phoneWrite(SyncFixtures.memory("mem4", media: "m1", text: "phone words", at: 60))
        hisPhone.phoneSync()
        hisMac.fetch(hisMac.shared)
        hisMac.fetch(hisMac.own)
        hisPhone.phoneDelete(key)
        hisPhone.phoneSync()
        XCTAssertEqual(zoneIDs(hisZone, .memory, ["mem4"]), [])
        hisMac.fetch(hisMac.own)
        XCTAssertTrue(hisMac.own.library.isHeldBack(key))
        hisMac.syncSharedZone()
        hisMac.syncOwnZone()
        XCTAssertEqual(zoneIDs(hisZone, .memory, ["mem4"]), [], "held back from his zone")
        settle()
        for zone in [sharedZone!, hisZone!] {
            XCTAssertEqual(zoneIDs(zone, .memory, ["mem4"]), [])
        }
        for device in [hisMac!, hisPhone!, herMac!, herPhone!] {
            XCTAssertNil(device.text(of: "mem4"))
        }
    }

    /// He stops sharing a trip and shares it again before his Mac has
    /// fetched its own deletions. What his Mac deleted from the shared zone
    /// comes back from the fetch as deletions; they are his own, so they
    /// must not hold anything back: the trip reaches her again. (M2's fix
    /// for deletions of records a device never saw in a zone must keep this
    /// passing: section 3.7 of the design note.)
    func testATripSharedAgainBeforeHisMacFetchedItsOwnDeletionsReachesHerAgain() {
        hisMac.sharedTrips = []
        hisMac.macSync()
        XCTAssertEqual(zoneIDs(sharedZone, .mediaItem, ["m1"]), [])
        hisMac.sharedTrips = ["t1"]
        settle()
        XCTAssertEqual(zoneIDs(sharedZone, .mediaItem, ["m1"]), ["m1"])
        XCTAssertEqual(zoneIDs(sharedZone, .memory, ["mem1"]), ["mem1"])
        for device in [herMac!, herPhone!] {
            XCTAssertTrue(device.has(.mediaItem, "m1"))
            XCTAssertEqual(device.text(of: "mem1"), "his words")
        }
        XCTAssertTrue(hisMac.shared.library.heldKeys.isEmpty, "nothing held back")
        XCTAssertTrue(hisMac.own.library.heldKeys.isEmpty, "nothing held back")
    }

    func testHerPhoneDeletingHerCommentKeepsHisWords() {
        herPhone.phoneWrite(SyncFixtures.comment("hc", memory: "mem1", text: "her comment", at: 50))
        settle()
        XCTAssertTrue(hisPhone.has(.comment, "hc"))
        herPhone.phoneDelete(SyncRecordKey(.comment, "hc"))
        settle()
        for device in [hisMac!, hisPhone!, herMac!] {
            XCTAssertFalse(device.has(.comment, "hc"))
            XCTAssertEqual(device.text(of: "mem1"), "his words")
        }
    }

    // MARK: Known gaps package M2 has to close

    // Found by independent review of the rules in ``ZoneSharedLocalStore``:
    // races between the two zones that the model's store cannot close, as
    // they need the sync engine itself (package M2; the own-zone design
    // note, section 3.7, says what M2 builds). Each test asserts what
    // happens today, with "known gap" in its messages, so the gap cannot be
    // missed; M2 turns each into a must-pass test with the opposite result.
    // Three undo a deletion, or lose a link, on one person's own devices;
    // the fourth brings deleted words back to the other person's devices too.

    /// His phone writes a memory on his shared photo, and deletes it while
    /// his Mac is between the two zones: his Mac fetched the memory from the
    /// shared zone, but fetches his zone only after the deletion. Its own
    /// zone never had the memory, so today the deletion there is ignored
    /// and the Mac's pass uploads the memory again. M2: a fetched deletion
    /// of a record this device has, but never saw in that zone, goes the
    /// same way as any other (dropped and held back while the other zone
    /// holds it).
    func testKnownGapWordsHisPhoneDeletesWhileHisMacIsBetweenTheZonesComeBack() {
        hisPhone.phoneWrite(SyncFixtures.memory("mem5", media: "m1", text: "phone words", at: 61))
        hisPhone.phoneSync()
        hisMac.fetch(hisMac.shared)
        hisMac.syncSharedZone()
        hisPhone.phoneDelete(SyncRecordKey(.memory, "mem5"))
        hisPhone.phoneSync()
        hisMac.fetch(hisMac.own)
        hisMac.syncOwnZone()
        settle()
        XCTAssertEqual(zoneIDs(sharedZone, .memory, ["mem5"]), [])
        XCTAssertEqual(zoneIDs(hisZone, .memory, ["mem5"]), ["mem5"], "known gap: back in his zone")
        for device in [hisMac!, hisPhone!] {
            XCTAssertEqual(device.text(of: "mem5"), "phone words", "known gap: back on his devices")
        }
        for device in [herMac!, herPhone!] {
            XCTAssertNil(device.text(of: "mem5"))
        }
    }

    /// His phone has fetched the shared zone but not yet his zone when he
    /// deletes a memory his Mac wrote. The phone only deletes what it has
    /// seen in a zone, so today the deletion reaches the shared zone only,
    /// and his Mac keeps the memory as one that left the share. M2: a
    /// phone sends a deletion by hand to every zone whose rule may hold the
    /// record, seen there or not.
    func testKnownGapHisPhoneDeletingBeforeItFetchedHisZoneLeavesTheWordsWithHim() {
        hisMac.macEdit(SyncFixtures.memory("mem6", media: "m1", text: "mac words", at: 70))
        hisMac.macSync()
        XCTAssertEqual(zoneIDs(hisZone, .memory, ["mem6"]), ["mem6"])
        hisPhone.fetch(hisPhone.shared)
        XCTAssertTrue(hisPhone.has(.memory, "mem6"))
        hisPhone.phoneDelete(SyncRecordKey(.memory, "mem6"))
        hisPhone.shared.driver.send()
        hisPhone.own.driver.send()
        settle()
        XCTAssertEqual(zoneIDs(sharedZone, .memory, ["mem6"]), [])
        XCTAssertEqual(zoneIDs(hisZone, .memory, ["mem6"]), ["mem6"], "known gap: still in his zone")
        for device in [hisMac!, hisPhone!] {
            XCTAssertEqual(device.text(of: "mem6"), "mac words", "known gap: back on his devices")
        }
        for device in [herMac!, herPhone!] {
            XCTAssertNil(device.text(of: "mem6"))
        }
    }

    /// He stops sharing a trip. His Mac takes his photo and the tag on it
    /// out of the shared zone in separate batches, the tag first. His other
    /// Mac fetches between the two: the tag is gone while his photo is still
    /// there, which is how the other person deleting it looks, so today it
    /// deletes his tag, from his zone too. M2: a photo leaves a zone in one
    /// batch with every link on it, or the two cases are told apart some
    /// other way.
    func testKnownGapHisOtherMacFetchingBetweenTwoBatchesLosesHisTag() throws {
        let tagOnM1: SyncRecord = SyncFixtures.mediaTag(media: "m1", tag: "tag-x")
        hisMac.macEdit(SyncFixtures.tag("tag-x", name: "synthetic tag"))
        hisMac.macEdit(tagOnM1)
        settle()
        let hisOtherMac = try ModelDevice(kind: .mac, isOwner: true, sharedZone: sharedZone, ownZone: hisZone)
        hisOtherMac.sharedTrips = ["t1"]
        for _ in 0..<3 { hisOtherMac.macSync() }
        XCTAssertTrue(hisOtherMac.has(.mediaTag, tagOnM1.id))

        hisMac.sharedTrips = []
        hisMac.fetch(hisMac.shared)
        hisMac.fetch(hisMac.own)
        hisMac.syncSharedZone(sending: false)
        // The engine's own batches, made small, until the tag has left:
        // links go before photos. Once M2 sends a photo's links with it,
        // the photo leaves in the same batch.
        while zoneIDs(sharedZone, .mediaTag, [tagOnM1.id]) == [tagOnM1.id] {
            if !sendOneBatch(of: hisMac.shared.coordinator, to: sharedZone, limit: 1) { break }
        }
        XCTAssertEqual(zoneIDs(sharedZone, .mediaTag, [tagOnM1.id]), [])
        XCTAssertEqual(zoneIDs(sharedZone, .mediaItem, ["m1"]), ["m1"])
        hisOtherMac.macSync()
        hisMac.shared.driver.send()
        hisMac.syncOwnZone()
        for _ in 0..<3 { hisOtherMac.macSync() }
        settle()
        XCTAssertEqual(zoneIDs(hisZone, .mediaTag, [tagOnM1.id]), [], "known gap: his tag left his zone")
        for device in [hisMac!, hisOtherMac, hisPhone!] {
            XCTAssertFalse(device.has(.mediaTag, tagOnM1.id), "known gap: his tag is gone")
            XCTAssertTrue(device.has(.mediaItem, "m1"))
            XCTAssertEqual(device.text(of: "mem1"), "his words")
        }
    }

    /// His phone writes a memory on his shared photo, so it goes to both
    /// zones. His Mac has fetched only the shared zone when he deletes the
    /// memory by hand on the Mac, and its shared pass takes it out of the
    /// shared zone, so it leaves her devices. Today the Mac finds deletions
    /// by comparing with each zone; his zone's copy has not reached it, so
    /// nothing is deleted there, the next fetch of his zone brings the
    /// memory back, and his Mac shares it again: back on her devices too.
    /// M2: what a person deletes by hand stays deleted on that device (a
    /// mark, kept across a relaunch, that wins over the same record fetched
    /// from a zone this device had not seen it in) until the deletion has
    /// gone to every zone whose rule may hold it. The Mac app does not tell
    /// the engine about a single deletion today, so the mark needs a new
    /// call for a deletion by hand, which this test's deletion then uses.
    func testKnownGapWordsHisMacDeletesBeforeItFetchedHisZoneComeBackForBoth() {
        hisPhone.phoneWrite(SyncFixtures.memory("mem7", media: "m1", text: "phone words", at: 80))
        hisPhone.phoneSync()
        XCTAssertEqual(zoneIDs(hisZone, .memory, ["mem7"]), ["mem7"])
        hisMac.fetch(hisMac.shared)
        hisMac.syncSharedZone()
        XCTAssertEqual(hisMac.text(of: "mem7"), "phone words")
        hisMac.local.remove(SyncRecordKey(.memory, "mem7"))
        hisMac.syncSharedZone()
        XCTAssertEqual(zoneIDs(sharedZone, .memory, ["mem7"]), [])
        herMac.macSync()
        herPhone.phoneSync()
        for device in [herMac!, herPhone!] {
            XCTAssertNil(device.text(of: "mem7"), "gone from her devices first")
        }
        settle()
        for zone in [sharedZone!, hisZone!] {
            XCTAssertEqual(zoneIDs(zone, .memory, ["mem7"]), ["mem7"], "known gap: back in the zone")
        }
        for device in [hisMac!, hisPhone!, herMac!, herPhone!] {
            XCTAssertEqual(device.text(of: "mem7"), "phone words", "known gap: back on every device")
        }
    }

    /// Sends one batch the engine picks for a zone, of at most `limit`
    /// records, as the driver does. False when nothing is left to send.
    private func sendOneBatch(of coordinator: SyncCoordinator, to zone: InMemorySyncServer, limit: Int) -> Bool {
        let batch: [SyncOutgoing] = coordinator.outgoingBatch(limit: limit)
        for outgoing in batch {
            switch outgoing {
            case .save(let record, let name, let fields, let change):
                guard case .saved(let stored, let systemFields)? = zone.save(record, recordName: name, systemFields: fields) else {
                    XCTFail("the save of \(record.key) did not go through")
                    return false
                }
                coordinator.didSave(change, serverRecord: stored, recordName: name, systemFields: systemFields)
            case .delete(let type, let name, let change):
                XCTAssertTrue(zone.delete(type, recordName: name))
                coordinator.didDelete(change)
            }
        }
        return !batch.isEmpty
    }

    // MARK: Old and new versions side by side

    /// Stands in for a field that a newer version adds. Her Mac plays the
    /// older version that does not know it.
    private static let newField = "perceptualHash"

    /// The older app reads only the fields it knows.
    private static func olderReads(_ record: SyncRecord, _ name: String) -> SyncRecord {
        var copy = record
        copy.fields[newField] = nil
        return copy
    }

    /// The older app saves a record built from the server's bookkeeping
    /// with only the fields it knows set; the server keeps the rest. (This
    /// is how `CloudKitRecordCoding` builds a save; that CloudKit keeps the
    /// fields a save leaves out is still to be confirmed with a real zone.)
    private static func olderWrites(into zone: InMemorySyncServer) -> (SyncRecord, String) -> SyncRecord {
        { (record: SyncRecord, name: String) -> SyncRecord in
            guard var onServer = zone.record(type: record.type, recordName: name) else { return record }
            for field in record.type.spec.fields where field.name != newField {
                onServer.fields[field.name] = record.fields[field.name]
            }
            onServer.fields[SyncSchema.idField] = record.fields[SyncSchema.idField]
            onServer.id = record.id
            return onServer
        }
    }

    private func photoOnServer(_ id: String) -> SyncRecord? {
        sharedZone.record(type: .mediaItem, recordName: SyncRecordName.make(type: .mediaItem, id: id))
    }

    func testAnOlderVersionEditingARecordKeepsAFieldItDoesNotKnow() throws {
        try build(herMacTransport: Self.olderWrites(into:), herMacReceive: Self.olderReads)
        var photo: SyncRecord = hisMac.local.record(for: SyncRecordKey(.mediaItem, "m1"))!
        photo[Self.newField] = .string("written-by-the-new-version")
        photo["updatedAt"] = .date(SyncFixtures.at(60))
        hisMac.macEdit(photo)
        settle()
        XCTAssertNil(herMac.local.record(for: SyncRecordKey(.mediaItem, "m1"))?[Self.newField], "the older version never sees it")

        var onHerMac: SyncRecord = herMac.local.record(for: SyncRecordKey(.mediaItem, "m1"))!
        onHerMac["timeZoneIdentifier"] = .string("Etc/GMT-1")
        onHerMac["updatedAt"] = .date(SyncFixtures.at(70))
        herMac.macEdit(onHerMac)
        settle()

        XCTAssertEqual(photoOnServer("m1")?[Self.newField], .string("written-by-the-new-version"))
        XCTAssertEqual(photoOnServer("m1")?["timeZoneIdentifier"], .string("Etc/GMT-1"))
        for device in [hisMac!, hisPhone!] {
            let mine: SyncRecord? = device.local.record(for: SyncRecordKey(.mediaItem, "m1"))
            XCTAssertEqual(mine?[Self.newField], .string("written-by-the-new-version"))
            XCTAssertEqual(mine?["timeZoneIdentifier"], .string("Etc/GMT-1"))
        }
    }

    func testAnOlderVersionsConflictingEditKeepsAFieldItDoesNotKnow() throws {
        try build(herMacTransport: Self.olderWrites(into:), herMacReceive: Self.olderReads)
        var photo: SyncRecord = hisMac.local.record(for: SyncRecordKey(.mediaItem, "m1"))!
        photo[Self.newField] = .string("written-by-the-new-version")
        photo["updatedAt"] = .date(SyncFixtures.at(60))
        hisMac.macEdit(photo)
        var onHerMac: SyncRecord = herMac.local.record(for: SyncRecordKey(.mediaItem, "m1"))!
        onHerMac["timeZoneIdentifier"] = .string("Etc/GMT-1")
        onHerMac["updatedAt"] = .date(SyncFixtures.at(70))
        herMac.macEdit(onHerMac)
        // His save lands first; hers then meets a newer server copy.
        hisMac.macSync()
        herMac.macSync()
        settle()

        XCTAssertEqual(photoOnServer("m1")?[Self.newField], .string("written-by-the-new-version"))
        XCTAssertEqual(photoOnServer("m1")?["timeZoneIdentifier"], .string("Etc/GMT-1"))
        let onHisMac: SyncRecord? = hisMac.local.record(for: SyncRecordKey(.mediaItem, "m1"))
        XCTAssertEqual(onHisMac?[Self.newField], .string("written-by-the-new-version"))
        XCTAssertEqual(onHisMac?["timeZoneIdentifier"], .string("Etc/GMT-1"))
    }
}
