import Foundation
import XCTest
@testable import MomentsCore

// Stage 1 of the iPhone app (iPhone build plan, S3): two people, each with
// a Mac and an iPhone, and the one shared zone of today. The Macs work as
// the app does (fetch, scope, reconcile, send). The phones follow
// ``PhoneWriteRule`` through the object the app uses, ``PhoneSyncWriter``:
// they hand over what they saved and deleted, catch up after each fetch,
// and never reconcile or work out a scope.
//
// All records are synthetic.

/// A Mac or an iPhone on the shared zone.
final class StageOneDevice {
    enum Kind { case mac, phone }

    let kind: Kind
    let isOwner: Bool
    let local: InMemorySyncLocalStore
    let coordinator: SyncCoordinator
    let driver: InMemorySyncDriver
    /// The phone's way in, as the app makes it.
    private(set) var writer: PhoneSyncWriter?
    /// On his Mac: the chapters he shares.
    var sharedTrips: Set<String> = []
    private let folder: URL

    init(kind: Kind, isOwner: Bool, zone: InMemorySyncServer, records: [SyncRecord] = []) throws {
        let folder: URL = SyncFixtures.temporaryFolder()
        let state: SyncStateStore = try SyncStateStore(folder: folder)
        let account: String = isOwner ? SyncFixtures.ownerAccount : SyncFixtures.partnerAccount
        let partner: String = isOwner ? SyncFixtures.partnerAccount : SyncFixtures.ownerAccount
        let accounts = SyncAccountMap(currentAccountID: account, partnerAccountID: partner)
        let local = InMemorySyncLocalStore(records)
        // The shared zone is in his private database and her shared one.
        let database: SyncDatabaseScope = isOwner ? .privateDatabase : .sharedDatabase
        let coordinator = SyncCoordinator(accounts: accounts, state: state, database: database, local: local)
        self.kind = kind
        self.isOwner = isOwner
        self.local = local
        self.coordinator = coordinator
        self.folder = folder
        self.driver = InMemorySyncDriver(coordinator: coordinator, server: zone)
        if kind == .phone { writer = PhoneSyncWriter(coordinator: coordinator, zone: .shared) }
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    /// The Mac's pass: fetch, scope, reconcile, send.
    func macSync() {
        precondition(kind == .mac)
        driver.fetch()
        let trips: Set<String>
        if isOwner {
            trips = sharedTrips
        } else {
            let inZone = local.records.keys.filter { $0.type == .trip && coordinator.isInZone($0) }
            trips = Set(inZone.map(\.id))
        }
        let records: [SyncRecord] = Array(local.records.values)
        coordinator.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: records))
        coordinator.reconcile(localRecords: records)
        driver.send()
    }

    /// The phone's pass: fetch, catch up, send what it queued.
    func phoneSync() {
        precondition(kind == .phone)
        driver.fetch()
        writer!.catchUp(localRecords: Array(local.records.values))
        driver.send()
    }

    /// One save on the phone: records written and records deleted, as the
    /// app's save notification lists them.
    func phoneSave(writing written: [SyncRecord] = [], deleting deleted: Set<SyncRecordKey> = []) {
        precondition(kind == .phone)
        for record in written { local.write(record) }
        for key in deleted { local.remove(key) }
        writer!.saved(Set(written.map(\.key)), deleted: deleted)
    }

    func macEdit(_ record: SyncRecord) {
        precondition(kind == .mac)
        local.write(record)
    }

    func text(of memoryID: String) -> String? {
        local.record(for: SyncRecordKey(.memory, memoryID))?["text"]?.stringValue
    }

    func has(_ type: SyncRecordType, _ id: String) -> Bool {
        local.record(for: SyncRecordKey(type, id)) != nil
    }

    func record(_ type: SyncRecordType, _ id: String) -> SyncRecord? {
        local.record(for: SyncRecordKey(type, id))
    }
}

final class PhoneWriteRuleModelTests: XCTestCase {
    private var zone: InMemorySyncServer!
    private var hisMac: StageOneDevice!
    private var hisPhone: StageOneDevice!
    private var herMac: StageOneDevice!
    private var herPhone: StageOneDevice!

    /// His library: chapter t1 (shared) with photo m1, chapter t2 (not
    /// shared) with photo m2, his words on both, an earlier version of one.
    private static let hisLibrary: [SyncRecord] = [
        SyncFixtures.trip("t1", name: "Shared chapter"), SyncFixtures.trip("t2", name: "His private chapter"),
        SyncFixtures.place("p-city", name: "Synthetic City"),
        SyncFixtures.place("p-spot", name: "Synthetic Spot", parent: "p-city"),
        SyncFixtures.media("m1", trip: "t1", place: "p-spot", day: "2023-11-14"),
        SyncFixtures.media("m2", trip: "t2", day: "2023-12-01"),
        SyncFixtures.memory("mem1", media: "m1", text: "his words"),
        SyncFixtures.memory("mem2", media: "m2", text: "his private words"),
        PhoneRuleFixtures.revision("r1", of: "mem1", by: SyncAccountMap.localAlias),
        SyncFixtures.favorite(media: "m1", on: true),
        SyncFixtures.tag("tag", name: "Synthetic"),
        SyncFixtures.mediaTag(media: "m1", tag: "tag")
    ]

    private static let herLibrary: [SyncRecord] = [
        SyncFixtures.trip("tb", name: "Her private chapter"),
        SyncFixtures.media("mb", trip: "tb", day: "2023-12-02"),
        SyncFixtures.memory("memb", media: "mb", text: "her private words")
    ]

    override func setUpWithError() throws {
        zone = InMemorySyncServer()
        hisMac = try StageOneDevice(kind: .mac, isOwner: true, zone: zone, records: Self.hisLibrary)
        herMac = try StageOneDevice(kind: .mac, isOwner: false, zone: zone, records: Self.herLibrary)
        hisPhone = try StageOneDevice(kind: .phone, isOwner: true, zone: zone)
        herPhone = try StageOneDevice(kind: .phone, isOwner: false, zone: zone)
        hisMac.sharedTrips = ["t1"]
        settle()
    }

    /// Every device syncs until nothing is left to send.
    private func settle(file: StaticString = #filePath, line: UInt = #line) {
        for _ in 0..<4 {
            hisMac.macSync()
            herMac.macSync()
            hisPhone.phoneSync()
            herPhone.phoneSync()
        }
        for device in devices {
            XCTAssertTrue(device.coordinator.pending.isEmpty, "every device has sent everything", file: file, line: line)
        }
    }

    private var devices: [StageOneDevice] { [hisMac, herMac, hisPhone, herPhone] }

    private func inZone(_ type: SyncRecordType, _ id: String) -> Bool {
        zone.record(type: type, recordName: SyncRecordName.make(type: type, id: id)) != nil
    }

    // MARK: Writing on a phone

    func testThePhonesSeeTheSharedChapterOnly() {
        for phone in [hisPhone!, herPhone!] {
            XCTAssertTrue(phone.has(.trip, "t1"))
            XCTAssertEqual(phone.text(of: "mem1"), "his words")
            XCTAssertFalse(phone.has(.trip, "t2"), "stage 1: the phone reaches only the shared zone")
            XCTAssertFalse(phone.has(.mediaItem, "mb"))
        }
    }

    func testWordsWrittenOnEitherPhoneReachEveryDevice() {
        hisPhone.phoneSave(writing: [SyncFixtures.memory("phone-mem", media: "m1", text: "from his phone", at: 20)])
        herPhone.phoneSave(writing: [
            SyncFixtures.comment("her-c", memory: "mem1", text: "from her phone", at: 21),
            SyncFixtures.favorite(media: "m1", on: true, at: 22),
            SyncFixtures.memory("her-mem", media: "m1", text: "her words on his photo", at: 23)
        ])
        XCTAssertEqual(hisPhone.coordinator.pending.count, 1)
        XCTAssertEqual(herPhone.coordinator.pending.count, 3)
        settle()
        for device in devices {
            XCTAssertEqual(device.text(of: "phone-mem"), "from his phone")
            XCTAssertEqual(device.text(of: "her-mem"), "her words on his photo")
            XCTAssertTrue(device.has(.comment, "her-c"))
        }
        let onHisMac: SyncRecord? = hisMac.record(.memory, "phone-mem")
        XCTAssertEqual(hisMac.coordinator.accounts.role(of: onHisMac?["authorAccountID"]?.stringValue), .me)
        let hersOnHisMac: SyncRecord? = hisMac.record(.memory, "her-mem")
        XCTAssertEqual(hisMac.coordinator.accounts.role(of: hersOnHisMac?["authorAccountID"]?.stringValue), .partner)
        XCTAssertEqual(hisMac.record(.favorite, "m1:" + SyncFixtures.partnerAccount)?["isFavorite"], .bool(true))
    }

    /// Notes about the shared chapter, one of its days and one of its
    /// places go in from the phone, and his Mac's next scope keeps them
    /// there: the phone follows the same sharing rules.
    func testNotesAboutTheSharedChapterGoInAndStay() {
        hisPhone.phoneSave(writing: [
            PhoneRuleFixtures.chapterNote("cn", trip: "t1"),
            PhoneRuleFixtures.dayNote("dn", day: "2023-11-14"),
            PhoneRuleFixtures.placeNote("pl", placeKey: "synthetic spot")
        ])
        XCTAssertEqual(hisPhone.coordinator.pending.count, 3)
        settle()
        for (type, id) in [(SyncRecordType.collectionMemory, "cn"), (.collectionMemory, "dn"), (.placeNote, "pl")] {
            XCTAssertTrue(inZone(type, id), "\(id) stays in the zone after his Mac's scope")
            XCTAssertTrue(herMac.has(type, id))
            XCTAssertTrue(herPhone.has(type, id))
            XCTAssertTrue(hisMac.has(type, id))
        }
    }

    /// In stage 1 the phone reaches only the shared zone: words about
    /// something not shared have nowhere to go, and stay on the phone.
    func testWordsAboutSomethingNotSharedStayOnThePhone() {
        hisPhone.phoneSave(writing: [
            PhoneRuleFixtures.dayNote("dn2", day: "2023-12-01"),
            PhoneRuleFixtures.chapterNote("cn2", trip: "t2")
        ])
        XCTAssertTrue(hisPhone.coordinator.pending.isEmpty)
        settle()
        XCTAssertTrue(hisPhone.has(.collectionMemory, "dn2"))
        XCTAssertFalse(inZone(.collectionMemory, "dn2"))
        XCTAssertFalse(herMac.has(.collectionMemory, "cn2"))
    }

    func testThePhoneNeverSendsPhotosChaptersPlacesTagsOrTheOtherPersonsWords() {
        let sizeBefore: Int = zone.recordCount
        var trip: SyncRecord = hisPhone.record(.trip, "t1")!
        trip["name"] = .string("renamed on a phone")
        var photo: SyncRecord = hisPhone.record(.mediaItem, "m1")!
        photo["tripID"] = .reference("elsewhere")
        var place: SyncRecord = hisPhone.record(.place, "p-spot")!
        place["name"] = .string("renamed on a phone")
        var hers: SyncRecord = herPhone.record(.memory, "mem1")!
        hers["text"] = .string("tampered")
        hisPhone.phoneSave(writing: [
            trip, photo, place,
            SyncFixtures.trip("new-trip"), SyncFixtures.media("new-photo", trip: "t1"),
            SyncFixtures.tag("new-tag", name: "Phone"), SyncFixtures.mediaTag(media: "m1", tag: "new-tag")
        ])
        herPhone.phoneSave(writing: [hers])
        XCTAssertTrue(hisPhone.coordinator.pending.isEmpty)
        XCTAssertTrue(herPhone.coordinator.pending.isEmpty)
        settle()
        XCTAssertEqual(zone.recordCount, sizeBefore)
        XCTAssertEqual(hisMac.record(.trip, "t1")?["name"], .string("Shared chapter"))
        XCTAssertEqual(herMac.text(of: "mem1"), "his words")
    }

    // MARK: Deleting on a phone

    func testDeletingSomethingNotItsOwnOnAPhoneStaysOnThatPhone() {
        let sizeBefore: Int = zone.recordCount
        hisPhone.phoneSave(deleting: [SyncRecordKey(.trip, "t1"), SyncRecordKey(.place, "p-spot"), SyncRecordKey(.mediaTag, "m1:tag")])
        herPhone.phoneSave(deleting: [SyncRecordKey(.memory, "mem1"), SyncRecordKey(.mediaItem, "m1")])
        XCTAssertTrue(hisPhone.coordinator.pending.isEmpty)
        XCTAssertTrue(herPhone.coordinator.pending.isEmpty)
        settle()
        XCTAssertEqual(zone.recordCount, sizeBefore)
        XCTAssertTrue(hisMac.has(.trip, "t1"))
        XCTAssertTrue(herMac.has(.mediaItem, "m1"))
        XCTAssertEqual(herMac.text(of: "mem1"), "his words")
    }

    func testAMemoryDeletedByHandLeavesEveryDeviceWithItsEarlierVersion() {
        // SwiftData deletes the memory's earlier versions with it.
        hisPhone.phoneSave(deleting: [SyncRecordKey(.memory, "mem1"), SyncRecordKey(.memoryRevision, "r1")])
        settle()
        for device in [hisMac!, herMac!, herPhone!] {
            XCTAssertNil(device.text(of: "mem1"))
            XCTAssertFalse(device.has(.memoryRevision, "r1"))
            XCTAssertTrue(device.has(.mediaItem, "m1"), "the photo stays")
        }
        XCTAssertFalse(inZone(.memory, "mem1"))
        XCTAssertFalse(inZone(.memoryRevision, "r1"))
        XCTAssertNil(hisMac.text(of: "mem1"), "his Mac does not bring it back")
    }

    func testHerPhoneDeletingHerCommentKeepsHisWords() {
        herPhone.phoneSave(writing: [SyncFixtures.comment("hc", memory: "mem1", text: "her comment", at: 50)])
        settle()
        XCTAssertTrue(hisPhone.has(.comment, "hc"))
        herPhone.phoneSave(deleting: [SyncRecordKey(.comment, "hc")])
        settle()
        for device in devices {
            XCTAssertFalse(device.has(.comment, "hc"))
            XCTAssertEqual(device.text(of: "mem1"), "his words")
        }
    }

    /// A photo that leaves the phone (cleared to save space, or left with
    /// a library moved aside) takes its memories with it there; they stay
    /// in the zone and on every other device.
    func testAPhotoLeavingThePhoneTakesNothingOutOfTheZone() {
        let sizeBefore: Int = zone.recordCount
        hisPhone.phoneSave(deleting: [
            SyncRecordKey(.mediaItem, "m1"), SyncRecordKey(.memory, "mem1"), SyncRecordKey(.memoryRevision, "r1"),
            SyncRecordKey(.favorite, "m1:" + SyncAccountMap.localAlias)
        ])
        XCTAssertTrue(hisPhone.coordinator.pending.isEmpty)
        settle()
        XCTAssertEqual(zone.recordCount, sizeBefore)
        for device in [hisMac!, herMac!, herPhone!] {
            XCTAssertEqual(device.text(of: "mem1"), "his words")
            XCTAssertTrue(device.has(.memoryRevision, "r1"))
        }
    }

    /// A phone whose library lost most of its records (still downloading,
    /// cleared to save space, an old backup) writes and syncs: only the new
    /// records go in, nothing leaves the zone, and the Macs' later edits
    /// still reach it.
    func testAPhoneMissingPartOfItsLibraryTakesNothingOutOfTheZone() {
        let sizeBefore: Int = zone.recordCount
        for key in Array(hisPhone.local.records.keys) where key.type != .memory {
            hisPhone.local.remove(key)
        }
        for key in Array(herPhone.local.records.keys) where key.type == .trip || key.type == .mediaItem {
            herPhone.local.remove(key)
        }
        hisPhone.phoneSave(writing: [SyncFixtures.comment("c1", memory: "mem1", text: "from his phone", at: 40)])
        herPhone.phoneSave(writing: [SyncFixtures.favorite(media: "m1", on: true, at: 41)])
        hisPhone.phoneSync()
        herPhone.phoneSync()
        XCTAssertEqual(zone.recordCount, sizeBefore + 2, "only the two new records were added")

        var trip: SyncRecord = hisMac.record(.trip, "t1")!
        trip["name"] = .string("Renamed while the phones were partial")
        trip["updatedAt"] = .date(SyncFixtures.at(42))
        hisMac.macEdit(trip)
        hisMac.macEdit(SyncFixtures.memory("mem3", media: "m1", text: "more from his Mac", at: 43))
        settle()
        XCTAssertEqual(zone.recordCount, sizeBefore + 3)
        XCTAssertEqual(hisPhone.text(of: "mem3"), "more from his Mac")
        XCTAssertEqual(herPhone.text(of: "mem3"), "more from his Mac")
        XCTAssertEqual(hisPhone.record(.trip, "t1")?["name"], .string("Renamed while the phones were partial"))
        XCTAssertTrue(herMac.has(.mediaItem, "m1"))
        XCTAssertTrue(herMac.has(.comment, "c1"))
        XCTAssertEqual(hisMac.record(.favorite, "m1:" + SyncFixtures.partnerAccount)?["isFavorite"], .bool(true))
    }

    /// An edit on his phone and on his Mac of the same memory while both
    /// were offline: the later one wins on every device and the earlier
    /// words are kept once.
    func testOfflineEditsOnHisMacAndPhoneEndTheSame() {
        var onMac: SyncRecord = hisMac.record(.memory, "mem1")!
        onMac["text"] = .string("Mac version")
        onMac["updatedAt"] = .date(SyncFixtures.at(100))
        hisMac.macEdit(onMac)
        var onPhone: SyncRecord = hisPhone.record(.memory, "mem1")!
        onPhone["text"] = .string("phone version")
        onPhone["updatedAt"] = .date(SyncFixtures.at(200))
        hisPhone.phoneSave(writing: [onPhone])
        hisMac.macSync()
        settle()
        for device in devices {
            XCTAssertEqual(device.text(of: "mem1"), "phone version")
        }
        let kept: [SyncRecord] = hisMac.local.records.values.filter { $0.type == .memoryRevision && $0.id != "r1" }
        XCTAssertEqual(kept.map { $0["text"] }, [.string("Mac version")])
    }
    // MARK: Words resting on words not sent yet

    func testAMemoryAndACommentOnItWrittenTogetherBothGoUp() {
        hisPhone.phoneSave(writing: [
            SyncFixtures.memory("pm", media: "m1", text: "new on his phone", at: 30),
            SyncFixtures.comment("pc", memory: "pm", text: "and a comment on it", at: 31),
            PhoneRuleFixtures.revision("pr", of: "pm", by: SyncAccountMap.localAlias)
        ])
        XCTAssertEqual(hisPhone.coordinator.pending.count, 3)
        settle()
        for device in [hisMac!, herMac!, herPhone!] {
            XCTAssertEqual(device.text(of: "pm"), "new on his phone")
            XCTAssertTrue(device.has(.comment, "pc"))
            XCTAssertTrue(device.has(.memoryRevision, "pr"))
        }
    }

    func testWordsOnAnUnsentNoteWrittenOfflineInTwoSavesBothGoUp() {
        hisPhone.driver.server.isReachable = false
        hisPhone.phoneSave(writing: [PhoneRuleFixtures.photoNote("pn", media: "m1")])
        hisPhone.phoneSave(writing: [PhoneRuleFixtures.placeNote("pl", placeKey: "made up", source: "pn")])
        hisPhone.phoneSync()
        XCTAssertEqual(hisPhone.coordinator.pending.count, 2)
        hisPhone.driver.server.isReachable = true
        settle()
        XCTAssertTrue(herMac.has(.photoNote, "pn"))
        XCTAssertTrue(herMac.has(.placeNote, "pl"))
    }

    /// A note about a day the zone did not hold goes up once his Mac
    /// shares a chapter with that day: the phone catches up after a fetch.
    func testANoteHeldBackGoesUpOnceWhatItRestsOnIsShared() {
        hisPhone.phoneSave(writing: [PhoneRuleFixtures.dayNote("dn2", day: "2023-12-01")])
        settle()
        XCTAssertFalse(inZone(.collectionMemory, "dn2"))
        hisMac.sharedTrips = ["t1", "t2"]
        settle()
        XCTAssertTrue(inZone(.collectionMemory, "dn2"))
        XCTAssertTrue(herMac.has(.collectionMemory, "dn2"))
        XCTAssertTrue(hisMac.has(.collectionMemory, "dn2"))
    }

    /// An earlier version sorts before a place note, and both have the
    /// same upload rank: written in one save, both still go in that pass.
    func testAPlaceNoteAndItsEarlierVersionWrittenTogetherGoUpTogether() {
        hisPhone.phoneSave(writing: [
            PhoneRuleFixtures.placeNote("pl", placeKey: "synthetic spot"),
            PhoneRuleFixtures.revision("plr", of: "pl", by: SyncAccountMap.localAlias)
        ])
        XCTAssertEqual(hisPhone.coordinator.pending.count, 2)
        settle()
        XCTAssertTrue(herMac.has(.placeNote, "pl"))
        XCTAssertTrue(herMac.has(.memoryRevision, "plr"))
    }

    /// A phone store older than its sync state (restored apart from it)
    /// holds older words than the zone: catching up leaves the newer ones.
    func testCatchingUpNeverSendsOlderWordsOverNewerOnes() {
        var newer: SyncRecord = hisMac.record(.memory, "mem1")!
        newer["text"] = .string("newer words")
        newer["updatedAt"] = .date(SyncFixtures.at(300))
        hisMac.macEdit(newer)
        settle()
        XCTAssertEqual(hisPhone.text(of: "mem1"), "newer words")
        var older: SyncRecord = newer
        older["text"] = .string("his words")
        older["updatedAt"] = .date(SyncFixtures.at(0))
        hisPhone.local.write(older)
        settle()
        XCTAssertEqual(hisMac.text(of: "mem1"), "newer words")
        XCTAssertEqual(herPhone.text(of: "mem1"), "newer words")
        XCTAssertEqual(hisPhone.text(of: "mem1"), "his words", "known gap: the phone keeps the older words until part 2")
    }

    /// Written while sync was off, so the app never handed them over: the
    /// first catch-up lets both out, the note before its earlier version.
    func testCatchingUpLetsAPlaceNoteAndItsEarlierVersionOutInOnePass() {
        hisPhone.local.write(PhoneRuleFixtures.placeNote("pl", placeKey: "synthetic spot"))
        hisPhone.local.write(PhoneRuleFixtures.revision("plr", of: "pl", by: SyncAccountMap.localAlias))
        hisPhone.writer!.catchUp(localRecords: Array(hisPhone.local.records.values))
        XCTAssertEqual(hisPhone.coordinator.pending.count, 2)
        settle()
        XCTAssertTrue(herMac.has(.placeNote, "pl"))
        XCTAssertTrue(herMac.has(.memoryRevision, "plr"))
    }

    // MARK: Known gaps

    /// Her memory on his photo, deleted by hand on her phone while his photo
    /// is missing there (cleared to save space). The rule sends the
    /// deletion, but the coordinator's own deletion path, written for the
    /// Mac, takes the missing photo for one the other person took out and
    /// lets the memory go without sending. Part 2 of S3 (the coordinator's
    /// phone guard, after #341) turns these assertions round.
    func testKnownGapAHandDeletionWhileThePhotoIsMissingOnThePhoneIsNotSent() {
        herPhone.phoneSave(writing: [SyncFixtures.memory("her-mem", media: "m1", text: "her words", at: 60)])
        settle()
        herPhone.local.remove(SyncRecordKey(.mediaItem, "m1"))
        let rule: PhoneWriteRule = herPhone.writer!.rule
        XCTAssertEqual(rule.deletionsToSend([SyncRecordKey(.memory, "her-mem")], in: herPhone.coordinator), [SyncRecordKey(.memory, "her-mem")])
        herPhone.phoneSave(deleting: [SyncRecordKey(.memory, "her-mem")])
        settle()
        XCTAssertTrue(inZone(.memory, "her-mem"), "known gap: the deletion did not go out")
        XCTAssertEqual(hisMac.text(of: "her-mem"), "her words", "known gap")
    }

    /// Her comment is on its way up (the engine took the batch) when she
    /// deletes it by hand. The phone forgets the unsent save, the save
    /// then lands, and nothing on the phone ever sends the deletion (on a
    /// Mac a reconcile would). Part 2's coordinator guard turns a deletion
    /// of words on their way up into one sent after the save; then these
    /// assertions turn round.
    func testKnownGapADeletionWhileTheFirstSaveIsOnItsWayIsNotSent() {
        herPhone.phoneSave(writing: [SyncFixtures.comment("typo", memory: "mem1", text: "typo", at: 70)])
        let batch: [SyncOutgoing] = herPhone.coordinator.outgoingBatch()
        XCTAssertEqual(batch.count, 1)
        herPhone.phoneSave(deleting: [SyncRecordKey(.comment, "typo")])
        guard case .save(let record, let name, let fields, let change) = batch[0],
              case .saved(let stored, let systemFields)? = zone.save(record, recordName: name, systemFields: fields) else {
            return XCTFail("the comment was sent and saved")
        }
        herPhone.coordinator.didSave(change, serverRecord: stored, recordName: name, systemFields: systemFields)
        settle()
        XCTAssertFalse(herPhone.has(.comment, "typo"))
        XCTAssertTrue(inZone(.comment, "typo"), "known gap: the deletion did not go out")
        XCTAssertTrue(hisMac.has(.comment, "typo"), "known gap")
    }

    /// His phone, offline, writes a memory on a photo of a chapter his Mac
    /// shares; his Mac stops sharing that chapter before the phone is back.
    /// The phone checked the rule when it queued the memory, so it still
    /// sends it, and his Mac leaves his own words it did not place. Part 2
    /// checks the rule again when a batch leaves and fetches before it
    /// sends, and must keep held-back words when their photo leaves the
    /// phone (next test); then these assertions turn round.
    func testKnownGapWordsQueuedBeforeHisMacStopsSharingTheChapterStillGoUp() {
        hisMac.sharedTrips = ["t1", "t2"]
        settle()
        XCTAssertTrue(hisPhone.has(.mediaItem, "m2"))
        hisPhone.driver.server.isReachable = false
        hisPhone.phoneSave(writing: [SyncFixtures.memory("late", media: "m2", text: "written while t2 was shared", at: 90)])
        hisPhone.driver.server.isReachable = true
        hisMac.sharedTrips = ["t1"]
        hisMac.macSync()
        XCTAssertFalse(inZone(.mediaItem, "m2"))
        settle()
        XCTAssertTrue(inZone(.memory, "late"), "known gap: it reached the shared zone after the chapter left it")
        XCTAssertTrue(herMac.has(.memory, "late"), "known gap")
    }

    /// The same, when the phone fetches before it sends, as the app will:
    /// the photo leaves the phone, and SwiftData deletes the memory with it
    /// (`MediaItem.memories` cascades; the model store does not, so the
    /// test does it). That deletion came from sync, so it is never handed
    /// over, and the queued save finds nothing to send: his words are
    /// gone from every device. Part 2 keeps them; then this turns round.
    func testKnownGapWordsQueuedOnAPhotoTheMacTakesOutAreLostWhenTheFetchComesFirst() {
        hisMac.sharedTrips = ["t1", "t2"]
        settle()
        hisPhone.driver.server.isReachable = false
        hisPhone.phoneSave(writing: [SyncFixtures.memory("late", media: "m2", text: "written while t2 was shared", at: 90)])
        hisPhone.driver.server.isReachable = true
        hisMac.sharedTrips = ["t1"]
        hisMac.macSync()
        hisPhone.driver.fetch()
        XCTAssertFalse(hisPhone.has(.mediaItem, "m2"))
        hisPhone.local.remove(SyncRecordKey(.memory, "late"))
        settle()
        XCTAssertFalse(hisPhone.has(.memory, "late"), "known gap: lost on the phone")
        XCTAssertFalse(inZone(.memory, "late"), "known gap: never sent")
        XCTAssertFalse(hisMac.has(.memory, "late"), "known gap: never reached his Mac")
    }

    /// His phone's clock runs behind his Mac's. An edit on the phone made
    /// after it fetched his Mac's newer words, whose save the app never
    /// handed over (killed first), carries an earlier stamp; catch-up takes
    /// it for an older copy and holds it back, and the two stay apart.
    /// Part 2 treats an older copy as a conflict: the zone's words win on
    /// the phone and the phone's are kept as an earlier version.
    func testKnownGapAPhoneEditStampedBeforeTheZonesWordsStaysOnThePhone() {
        var newer: SyncRecord = hisMac.record(.memory, "mem1")!
        newer["text"] = .string("mac words")
        newer["updatedAt"] = .date(SyncFixtures.at(300))
        hisMac.macEdit(newer)
        settle()
        var onPhone: SyncRecord = newer
        onPhone["text"] = .string("phone words, written later")
        onPhone["updatedAt"] = .date(SyncFixtures.at(290))
        hisPhone.local.write(onPhone)
        settle()
        XCTAssertEqual(hisMac.text(of: "mem1"), "mac words", "known gap: the phone's later words never went out")
        XCTAssertEqual(hisPhone.text(of: "mem1"), "phone words, written later", "known gap: the phone stays apart")
    }
}
