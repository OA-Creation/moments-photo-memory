import Foundation
import XCTest
@testable import MomentsCore

/// The phone's write rule (``PhoneWriteRule``) on its own: which records it
/// sends, which deletions, and that it puts in the shared zone exactly what
/// the Mac's sharing rules would put there. All records are synthetic.
final class PhoneWriteRuleTests: XCTestCase {
    private let his = SyncAccountMap(currentAccountID: SyncFixtures.ownerAccount, partnerAccountID: SyncFixtures.partnerAccount)
    private let hers = SyncAccountMap(currentAccountID: SyncFixtures.partnerAccount, partnerAccountID: SyncFixtures.ownerAccount)

    private var sharedRule: PhoneWriteRule { PhoneWriteRule(accounts: his, zone: .shared) }

    // MARK: What the phone may send

    func testThePhoneSendsOnlyItsPersonsWordsAndChoices() {
        let rule: PhoneWriteRule = sharedRule
        let own: [SyncRecord] = [
            SyncFixtures.memory("mem", media: "m1", text: "mine"),
            SyncFixtures.comment("c", memory: "mem", text: "mine"),
            SyncFixtures.favorite(media: "m1", on: true),
            PhoneRuleFixtures.placeName(media: "m1", place: "p1"),
            PhoneRuleFixtures.photoNote("pn", media: "m1"),
            PhoneRuleFixtures.placeNote("pl", placeKey: "synthetic spot"),
            PhoneRuleFixtures.chapterNote("cn", trip: "t1"),
            PhoneRuleFixtures.revision("r", of: "mem", by: SyncAccountMap.localAlias)
        ]
        for record in own {
            XCTAssertTrue(rule.isOwnWords(record), "\(record.type) is his own")
        }
        let partner: String = SyncFixtures.partnerAccount
        let notHis: [SyncRecord] = [
            SyncFixtures.memory("her-mem", media: "m1", text: "hers", author: partner),
            SyncFixtures.comment("her-c", memory: "mem", text: "hers", author: partner),
            SyncFixtures.favorite(media: "m1", account: partner, on: true),
            PhoneRuleFixtures.revision("her-r", of: "her-mem", by: partner),
            // Organizing, even of his own library: the Macs do that.
            SyncFixtures.trip("t1"),
            SyncFixtures.media("m1", trip: "t1"),
            SyncFixtures.place("p1", name: "Synthetic Spot"),
            SyncFixtures.tag("tag", name: "Synthetic"),
            SyncFixtures.mediaTag(media: "m1", tag: "tag")
        ]
        for record in notHis {
            XCTAssertFalse(rule.isOwnWords(record), "\(record.type) \(record.id) is not his to send")
        }
    }

    func testIntoTheSharedZoneOnlyWhatRestsOnSomethingAlreadyThere() {
        let zone = FakeZoneCopy([
            SyncFixtures.trip("t1"),
            SyncFixtures.place("p1", name: "Synthetic Spot"),
            SyncFixtures.media("m1", trip: "t1", place: "p1", day: "2023-11-14"),
            SyncFixtures.memory("mem", media: "m1", text: "his words")
        ])
        let rule: PhoneWriteRule = sharedRule
        let goes: [SyncRecord] = [
            SyncFixtures.memory("new", media: "m1", text: "on a shared photo"),
            SyncFixtures.comment("c", memory: "mem", text: "on a shared memory"),
            SyncFixtures.favorite(media: "m1", on: true),
            PhoneRuleFixtures.placeName(media: "m1", place: "p1"),
            PhoneRuleFixtures.placeName(media: nil, place: "p1"),
            PhoneRuleFixtures.chapterNote("cn", trip: "t1"),
            PhoneRuleFixtures.dayNote("dn", day: "2023-11-14"),
            PhoneRuleFixtures.placeNote("pl", placeKey: "synthetic spot"),
            PhoneRuleFixtures.revision("r", of: "mem", by: SyncAccountMap.localAlias)
        ]
        for record in goes {
            XCTAssertTrue(rule.maySend(record, in: zone), "\(record.type) \(record.id) rests on the shared chapter")
        }
        let stays: [SyncRecord] = [
            SyncFixtures.memory("new2", media: "m2", text: "on a photo the zone lacks"),
            SyncFixtures.comment("c2", memory: "mem2", text: "on a memory the zone lacks"),
            PhoneRuleFixtures.placeName(media: "m2", place: "p1"),
            PhoneRuleFixtures.chapterNote("cn2", trip: "t2"),
            PhoneRuleFixtures.dayNote("dn2", day: "2023-12-01"),
            PhoneRuleFixtures.placeNote("pl2", placeKey: "elsewhere")
        ]
        for record in stays {
            XCTAssertFalse(rule.maySend(record, in: zone), "\(record.type) \(record.id) rests on nothing shared")
        }
    }

    func testWordsOnWordsQueuedToSaveMayFollowThem() {
        let photo: SyncRecord = SyncFixtures.media("m1", trip: "t1")
        let library: [SyncRecord] = [photo, PhoneRuleFixtures.photoNote("pn", media: "m1")]
        let zoneHas: [SyncRecord] = [SyncFixtures.trip("t1"), photo]
        let queued = FakeZoneCopy(zoneHas, queued: [SyncRecordKey(.memory, "pm"), SyncRecordKey(.photoNote, "pn")], library: library)
        let notQueued = FakeZoneCopy(zoneHas, library: library)
        let following: [SyncRecord] = [
            SyncFixtures.comment("pc", memory: "pm", text: "on a memory on its way up"),
            PhoneRuleFixtures.revision("pr", of: "pm", by: SyncAccountMap.localAlias),
            PhoneRuleFixtures.placeNote("pl", placeKey: "made up", source: "pn"),
            PhoneRuleFixtures.collectionMemory("ev", scope: "event", key: "e1", source: "pn")
        ]
        for record in following {
            XCTAssertTrue(sharedRule.maySend(record, in: queued), "\(record.type) \(record.id)")
            XCTAssertFalse(sharedRule.maySend(record, in: notQueued), "\(record.type) \(record.id)")
        }
        // A photo is never the phone's to queue, so nothing rests on one
        // that is only queued.
        let photoQueued = FakeZoneCopy([], queued: [SyncRecordKey(.mediaItem, "m9")])
        XCTAssertFalse(sharedRule.maySend(SyncFixtures.memory("x", media: "m9", text: "his"), in: photoQueued))
    }

    func testAnEditOfHisOwnRecordGoesToTheZoneThatHoldsItAndHersNever() {
        let partner: String = SyncFixtures.partnerAccount
        let zone = FakeZoneCopy([
            SyncFixtures.memory("mem", media: "m1", text: "his"),
            SyncFixtures.memory("her", media: "m1", text: "hers", author: partner),
            SyncFixtures.trip("t1")
        ])
        let rule: PhoneWriteRule = sharedRule
        XCTAssertTrue(rule.maySend(SyncFixtures.memory("mem", media: "m1", text: "edited"), in: zone))
        XCTAssertFalse(rule.maySend(SyncFixtures.memory("her", media: "m1", text: "tampered", author: partner), in: zone))
        XCTAssertFalse(rule.maySend(SyncFixtures.trip("t1", name: "renamed on a phone"), in: zone))
        let ownerStage3 = PhoneWriteRule(accounts: his, zone: .shared, libraryWritePolicy: .stage3(isOwner: true))
        let partnerStage3 = PhoneWriteRule(accounts: hers, zone: .shared, libraryWritePolicy: .stage3(isOwner: false))
        XCTAssertTrue(ownerStage3.maySend(SyncFixtures.trip("t1", name: "renamed on a phone"), in: zone))
        XCTAssertFalse(partnerStage3.maySend(SyncFixtures.trip("t1", name: "renamed on a phone"), in: zone))
        var lostItsAuthor: SyncRecord = SyncFixtures.memory("her", media: "m1", text: "hers")
        lostItsAuthor["authorAccountID"] = nil
        XCTAssertTrue(rule.isOwnWords(lostItsAuthor), "on the phone, no author reads as this person's")
        XCTAssertFalse(rule.maySend(lostItsAuthor, in: zone), "the zone's copy says whose words they are")
    }

    func testTheOwnZoneTakesWhatItsScopeSays() {
        let zone = FakeZoneCopy([])
        let rule = PhoneWriteRule(accounts: his, zone: .own(belongs: { (record: SyncRecord) -> Bool in record.id == "in-scope" }))
        XCTAssertTrue(rule.maySend(SyncFixtures.memory("in-scope", media: "m9", text: "his"), in: zone))
        XCTAssertFalse(rule.maySend(SyncFixtures.memory("out", media: "m9", text: "his"), in: zone))
        XCTAssertFalse(rule.maySend(SyncFixtures.trip("in-scope"), in: zone), "stage 1/2 default never sends a chapter")
        let stage3Own = PhoneWriteRule(
            accounts: his,
            zone: .own(belongs: { (record: SyncRecord) -> Bool in record.id == "in-scope" }),
            libraryWritePolicy: .stage3()
        )
        XCTAssertTrue(stage3Own.maySend(SyncFixtures.trip("in-scope"), in: zone), "stage 3 sends own chapter in scope")
        XCTAssertFalse(stage3Own.maySend(SyncFixtures.trip("partner-trip"), in: zone), "partner/out-of-scope chapter stays out")
        XCTAssertEqual(
            stage3Own.deletionsToSend([SyncRecordKey(.trip, "in-scope")], in: FakeZoneCopy([SyncFixtures.trip("in-scope")])),
            [],
            "chapter deletions never leave the phone"
        )
    }

    /// The phone puts a new record in the shared zone exactly when the
    /// sharing rules, which the Macs follow, would place it there: so the
    /// Mac that shares the chapter never takes it out again, and nothing
    /// the Mac would keep out gets in through the phone.
    func testThePhoneAgreesWithTheSharingRulesOnEveryRecord() {
        let library: [SyncRecord] = PhoneRuleFixtures.library
        let scope: SharingScope = .selectedTrips(["t1"])
        let placed: Set<SyncRecordKey> = SharingScopeResolver.includedKeys(scope: scope, records: library)
        var checked = 0
        for record in library where sharedRule.isOwnWords(record) {
            // The zone as the Mac fills it before this record is written.
            let others: [SyncRecord] = library.filter { $0.key != record.key }
            let before: Set<SyncRecordKey> = SharingScopeResolver.includedKeys(scope: scope, records: others)
            let zone = FakeZoneCopy(others.filter { before.contains($0.key) }, library: library)
            XCTAssertEqual(
                sharedRule.maySend(record, in: zone), placed.contains(record.key),
                "\(record.type) \(record.id): the phone and the sharing rules disagree"
            )
            checked += 1
        }
        XCTAssertGreaterThanOrEqual(checked, 16)
    }

    // MARK: What the phone may delete

    func testAMemoryDeletedByHandGoesWithItsEarlierVersions() {
        let zone = FakeZoneCopy([
            SyncFixtures.media("m1", trip: "t1"),
            SyncFixtures.memory("mem", media: "m1", text: "his"),
            PhoneRuleFixtures.revision("r", of: "mem", by: SyncAccountMap.localAlias)
        ])
        let deleted: Set<SyncRecordKey> = [SyncRecordKey(.memory, "mem"), SyncRecordKey(.memoryRevision, "r")]
        XCTAssertEqual(sharedRule.deletionsToSend(deleted, in: zone), [SyncRecordKey(.memory, "mem"), SyncRecordKey(.memoryRevision, "r")])
    }

    func testWhatLeftThePhoneWithAPhotoStaysInTheZone() {
        let zone = FakeZoneCopy([
            SyncFixtures.media("m1", trip: "t1"),
            SyncFixtures.memory("mem", media: "m1", text: "his"),
            PhoneRuleFixtures.revision("r", of: "mem", by: SyncAccountMap.localAlias),
            SyncFixtures.favorite(media: "m1", on: true),
            PhoneRuleFixtures.photoNote("pn", media: "m1")
        ])
        // SwiftData deletes a photo's memories with it, and their earlier
        // versions with them.
        let deleted: Set<SyncRecordKey> = [
            SyncRecordKey(.mediaItem, "m1"), SyncRecordKey(.memory, "mem"), SyncRecordKey(.memoryRevision, "r"),
            SyncRecordKey(.favorite, "m1:" + SyncAccountMap.localAlias), SyncRecordKey(.photoNote, "pn")
        ]
        XCTAssertEqual(sharedRule.deletionsToSend(deleted, in: zone), [])
    }

    func testOnlyHisOwnRecordsThatTheZoneHoldsAreDeleted() {
        let partner: String = SyncFixtures.partnerAccount
        let zone = FakeZoneCopy([
            SyncFixtures.trip("t1"),
            SyncFixtures.media("m1", trip: "t1"),
            SyncFixtures.memory("mem", media: "m1", text: "his"),
            SyncFixtures.memory("her", media: "m1", text: "hers", author: partner),
            SyncFixtures.comment("hc", memory: "mem", text: "hers", author: partner),
            SyncFixtures.comment("c", memory: "her", text: "his"),
            PhoneRuleFixtures.dayNote("dn", day: "2023-11-14")
        ])
        let deleted: Set<SyncRecordKey> = [
            SyncRecordKey(.trip, "t1"), SyncRecordKey(.mediaItem, "m1"), SyncRecordKey(.memory, "her"),
            SyncRecordKey(.comment, "hc"), SyncRecordKey(.collectionMemory, "dn"), SyncRecordKey(.memory, "never-sent")
        ]
        XCTAssertEqual(
            sharedRule.deletionsToSend(deleted, in: zone), [SyncRecordKey(.collectionMemory, "dn")],
            "his note about a day; nothing of hers, no chapter, no photo, nothing the zone never had"
        )
        XCTAssertEqual(sharedRule.deletionsToSend([SyncRecordKey(.comment, "c")], in: zone), [SyncRecordKey(.comment, "c")], "his comment on her memory")
        XCTAssertEqual(
            sharedRule.deletionsToSend([SyncRecordKey(.comment, "c"), SyncRecordKey(.memory, "her")], in: zone), [],
            "left the phone with her memory: it went with something he may not take out"
        )
    }

    func testHerPhoneDeletesHerWordsOnHisPhotoButNotHisPhoto() {
        let rule = PhoneWriteRule(accounts: hers, zone: .shared)
        let owner: String = SyncFixtures.ownerAccount
        let zone = FakeZoneCopy([
            SyncFixtures.media("m1", trip: "t1"),
            SyncFixtures.memory("mem", media: "m1", text: "his", author: owner),
            SyncFixtures.memory("her", media: "m1", text: "hers")
        ])
        XCTAssertEqual(rule.deletionsToSend([SyncRecordKey(.memory, "her")], in: zone), [SyncRecordKey(.memory, "her")])
        XCTAssertEqual(rule.deletionsToSend([SyncRecordKey(.memory, "mem"), SyncRecordKey(.mediaItem, "m1")], in: zone), [])
    }
}

/// A zone's copy as a fixed list of records, in local spelling, and what
/// the device has queued to save.
final class FakeZoneCopy: SyncZoneCopy {
    private let records: [SyncRecordKey: SyncRecord]
    private let queued: Set<SyncRecordKey>
    private let library: [SyncRecordKey: SyncRecord]

    init(_ records: [SyncRecord], queued: Set<SyncRecordKey> = [], library: [SyncRecord] = []) {
        self.library = Dictionary(uniqueKeysWithValues: library.map { ($0.key, $0) })
        self.records = Dictionary(records.map { ($0.key, $0) }, uniquingKeysWith: { (first: SyncRecord, _: SyncRecord) -> SyncRecord in first })
        self.queued = queued
    }

    func isInZone(_ key: SyncRecordKey) -> Bool { records[key] != nil }
    func zoneRecord(for key: SyncRecordKey) -> SyncRecord? { records[key] }
    func isQueuedToSave(_ key: SyncRecordKey) -> Bool { queued.contains(key) }
    func localRecord(for key: SyncRecordKey) -> SyncRecord? { library[key] }

    func zoneDayKeys() -> Set<String> {
        Set(records.values.filter { $0.type == .mediaItem }.compactMap { $0["localDayKey"]?.stringValue })
    }

    func zonePlaceNoteKeys() -> Set<String> {
        Set(records.values.filter { $0.type == .place }.compactMap { $0["name"]?.stringValue.map(SharingScopeResolver.placeNoteKey) })
    }
}

/// Synthetic records of the kinds ``SyncFixtures`` lacks.
enum PhoneRuleFixtures {
    static func photoNote(_ id: String, media: String, author: String = SyncAccountMap.localAlias) -> SyncRecord {
        SyncRecord(type: .photoNote, id: id, fields: [
            "mediaID": .reference(media),
            "authorAccountID": .string(author),
            "text": .string("a synthetic note"),
            "createdAt": .date(SyncFixtures.t0),
            "updatedAt": .date(SyncFixtures.t0)
        ])
    }

    static func placeNote(_ id: String, placeKey: String, source: String? = nil, author: String = SyncAccountMap.localAlias) -> SyncRecord {
        var record = SyncRecord(type: .placeNote, id: id, fields: [
            "placeKey": .string(placeKey),
            "placeName": .string(placeKey),
            "text": .string("a synthetic place note"),
            "authorAccountID": .string(author),
            "updatedAt": .date(SyncFixtures.t0)
        ])
        if let source { record["sourceNoteID"] = .reference(source) }
        return record
    }

    static func chapterNote(_ id: String, trip: String, author: String = SyncAccountMap.localAlias) -> SyncRecord {
        collectionMemory(id, scope: "trip", key: trip, author: author)
    }

    /// Words about a day, typed in the page of `trip`.
    static func dayNote(_ id: String, day: String, trip: String = "t1", author: String = SyncAccountMap.localAlias) -> SyncRecord {
        collectionMemory(id, scope: "day", key: day, source: SourceNotes.chapters([trip]), author: author)
    }

    static func collectionMemory(_ id: String, scope: String, key: String, source: String? = nil, author: String = SyncAccountMap.localAlias) -> SyncRecord {
        var record = SyncRecord(type: .collectionMemory, id: id, fields: [
            "scopeRaw": .string(scope),
            "scopeKey": .string(key),
            "text": .string("a synthetic note about a \(scope)"),
            "authorAccountID": .string(author),
            "createdAt": .date(SyncFixtures.t0),
            "updatedAt": .date(SyncFixtures.t0)
        ])
        if let source { record["sourceNoteID"] = .reference(source) }
        return record
    }

    /// A personal name for a place, on one photo or (with no photo) for
    /// the place itself.
    static func placeName(media: String?, place: String, account: String = SyncAccountMap.localAlias) -> SyncRecord {
        var record = SyncRecord(type: .placeOverride, id: (media ?? place) + ":" + account, fields: [
            "placeID": .reference(place),
            "accountID": .string(account),
            "nameOverride": .string("a synthetic name"),
            "updatedAt": .date(SyncFixtures.t0),
            "updatedBy": .string(account)
        ])
        if let media { record["mediaID"] = .reference(media) }
        return record
    }

    /// An earlier version of a memory, or of another text (`type`) that came from `source`.
    static func revision(
        _ id: String, of memory: String, by editor: String, type: SyncRecordType = .memory, source: String? = nil
    ) -> SyncRecord {
        SyncRecord(type: .memoryRevision, id: id, fields: [
            "memoryID": .reference(memory),
            "text": .string("earlier synthetic words"),
            "editedBy": .string(editor),
            "editedAt": .date(SyncFixtures.t0),
            "baseRevision": .int(1),
            "reason": .string(SyncMerger.conflictReason(for: type, source: source))
        ])
    }

    /// His library: chapter t1 (shared) and t2 (not), and every kind of
    /// words on and about both.
    static let library: [SyncRecord] = [
        SyncFixtures.trip("t1"), SyncFixtures.trip("t2"),
        SyncFixtures.place("p-city", name: "Synthetic City"),
        SyncFixtures.place("p1", name: "Synthetic Spot", parent: "p-city"),
        SyncFixtures.place("p2", name: "Private Spot"),
        SyncFixtures.media("m1", trip: "t1", place: "p1", day: "2023-11-14"),
        SyncFixtures.media("m2", trip: "t2", place: "p2", day: "2023-12-01"),
        SyncFixtures.memory("mem1", media: "m1", text: "shared words"),
        SyncFixtures.memory("mem2", media: "m2", text: "private words"),
        SyncFixtures.comment("c1", memory: "mem1", text: "a comment"),
        SyncFixtures.comment("c2", memory: "mem2", text: "a private comment"),
        SyncFixtures.favorite(media: "m1", on: true),
        SyncFixtures.favorite(media: "m2", on: true),
        placeName(media: "m1", place: "p1"),
        placeName(media: "m2", place: "p2"),
        placeName(media: nil, place: "p1"),
        placeName(media: nil, place: "p2"),
        photoNote("pn1", media: "m1"),
        photoNote("pn2", media: "m2"),
        placeNote("pl1", placeKey: "synthetic spot"),
        placeNote("pl2", placeKey: "private spot"),
        placeNote("pl3", placeKey: "made up", source: "pn1"),
        chapterNote("cn1", trip: "t1"),
        chapterNote("cn2", trip: "t2"),
        dayNote("dn1", day: "2023-11-14"),
        dayNote("dn2", day: "2023-12-01", trip: "t2"),
        collectionMemory("from-note", scope: "event", key: "e1", source: "pn1"),
        revision("r1", of: "mem1", by: SyncAccountMap.localAlias),
        revision("r2", of: "mem2", by: SyncAccountMap.localAlias),
        revision("r3", of: "cn1", by: SyncAccountMap.localAlias, type: .collectionMemory)
    ]
}
