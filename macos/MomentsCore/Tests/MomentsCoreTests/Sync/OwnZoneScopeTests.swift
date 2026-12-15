import Foundation
import XCTest
@testable import MomentsCore

/// The rule for each person's own zone (iPhone plan, stage 2): whatever
/// rests on a photo goes where the photo goes. Records are in local
/// spelling: `local-me` is this device's person.
final class OwnZoneScopeTests: XCTestCase {
    private let me: String = SyncAccountMap.localAlias
    private let other: String = SyncFixtures.partnerAccount
    private let accounts = SyncAccountMap(currentAccountID: SyncFixtures.ownerAccount, partnerAccountID: SyncFixtures.partnerAccount)

    private func photo(_ id: String, trip: String?, place: String? = nil, owner: String? = nil) -> SyncRecord {
        var record: SyncRecord = SyncFixtures.media(id, trip: trip, place: place)
        if let owner { record["ownerAccountID"] = .string(owner) }
        return record
    }

    private func group(_ id: String, owner: String) -> SyncRecord {
        SyncRecord(type: .userGroup, id: id, fields: [
            "name": .string("Synthetic chapter"), "kindRaw": .string("chapter"), "rulesData": .data(Data()),
            "ownerAccountID": .string(owner), "createdAt": .date(SyncFixtures.t0), "updatedAt": .date(SyncFixtures.t0)
        ])
    }

    private func groupItem(_ id: String, group: String, media: String) -> SyncRecord {
        SyncRecord(type: .userGroupItem, id: id, fields: [
            "groupID": .reference(group), "mediaID": .reference(media), "addedBy": .string(me),
            "excluded": .bool(false), "addedAt": .date(SyncFixtures.t0)
        ])
    }

    private func revision(_ id: String, of target: String, by editor: String) -> SyncRecord {
        SyncRecord(type: .memoryRevision, id: id, fields: [
            "memoryID": .reference(target), "text": .string("earlier words"), "editedBy": .string(editor),
            "editedAt": .date(SyncFixtures.t0), "baseRevision": .int(1), "reason": .string("conflict")
        ])
    }

    private func override(_ id: String, place: String, media: String?, account: String) -> SyncRecord {
        var record = SyncRecord(type: .placeOverride, id: id, fields: [
            "placeID": .reference(place), "accountID": .string(account), "nameOverride": .string("my name"),
            "updatedAt": .date(SyncFixtures.t0)
        ])
        if let media { record["mediaID"] = .reference(media) }
        return record
    }

    /// His Mac once she has joined: his trip t1 shared, with his photo m1
    /// and her photo h1 in it; his trip t2 not shared.
    private var hisLibrary: [SyncRecord] {
        [
            SyncFixtures.trip("t1"), SyncFixtures.trip("t2"),
            SyncFixtures.place("city", name: "Synthetic City"),
            SyncFixtures.place("spot", name: "Synthetic Spot", parent: "city"),
            SyncFixtures.place("her-city", name: "Her Synthetic City"),
            SyncFixtures.place("her-spot", name: "Her Synthetic Spot", parent: "her-city"),
            photo("m1", trip: "t1", place: "spot"),
            photo("m2", trip: "t2", owner: me),
            photo("h1", trip: "t1", place: "her-spot", owner: other),
            SyncFixtures.memory("his-on-his", media: "m1", text: "his words"),
            SyncFixtures.memory("her-on-his", media: "m1", text: "her words", author: other),
            SyncFixtures.memory("his-on-hers", media: "h1", text: "his words on her photo"),
            SyncFixtures.memory("her-on-hers", media: "h1", text: "her words", author: other),
            SyncFixtures.comment("his-c", memory: "his-on-his", text: "his comment"),
            SyncFixtures.comment("her-c", memory: "his-on-his", text: "her comment", author: other),
            SyncFixtures.comment("his-reply", memory: "his-on-his", parent: "her-c", text: "his reply"),
            SyncFixtures.comment("his-reply-own", memory: "his-on-his", parent: "his-c", text: "his reply to himself"),
            SyncFixtures.comment("his-c-on-hers", memory: "her-on-hers", text: "his comment on her memory"),
            SyncFixtures.favorite(media: "m1", on: true),
            SyncFixtures.favorite(media: "h1", on: true),
            SyncFixtures.favorite(media: "m1", account: other, on: true),
            SyncFixtures.tag("tag-both", name: "both"), SyncFixtures.tag("tag-hers", name: "hers"), SyncFixtures.tag("tag-unused", name: "unused"),
            SyncFixtures.mediaTag(media: "m1", tag: "tag-both"),
            SyncFixtures.mediaTag(media: "h1", tag: "tag-both"),
            SyncFixtures.mediaTag(media: "h1", tag: "tag-hers"),
            group("g-his", owner: me), group("g-hers", owner: other),
            groupItem("gi-1", group: "g-his", media: "m1"),
            groupItem("gi-2", group: "g-his", media: "h1"),
            groupItem("gi-3", group: "g-hers", media: "m2"),
            revision("rev-his", of: "his-on-his", by: me),
            revision("rev-on-hers", of: "his-on-hers", by: me),
            revision("rev-orphan", of: "nothing-here", by: me),
            override("po-1:local-me", place: "spot", media: "m1", account: me),
            override("po-2:local-me", place: "her-spot", media: "h1", account: me),
            override("po-3:local-me", place: "her-city", media: nil, account: me),
            override("po-4:" + other, place: "spot", media: nil, account: other),
            SyncRecord(type: .previewAsset, id: "pv-m1", fields: ["mediaID": .reference("m1")]),
            SyncRecord(type: .previewAsset, id: "pv-h1", fields: ["mediaID": .reference("h1")])
        ]
    }

    private func ids(_ keys: Set<SyncRecordKey>, _ type: SyncRecordType) -> [String] {
        keys.filter { (key: SyncRecordKey) -> Bool in key.type == type }.map(\.id).sorted()
    }

    func testOnTheInvitersMacOnlyHisOwnLibraryIsIncluded() {
        let keys: Set<SyncRecordKey> = OwnZoneScope(accounts: accounts).includedKeys(records: hisLibrary)
        XCTAssertEqual(ids(keys, .trip), ["t1", "t2"], "both trips are his, the shared one too")
        XCTAssertEqual(ids(keys, .mediaItem), ["m1", "m2"], "her photo in his trip stays hers")
        XCTAssertEqual(ids(keys, .memory), ["his-on-his"], "her words, and his words on her photo, stay out")
        XCTAssertEqual(ids(keys, .comment), ["his-c", "his-reply-own"], "a reply to her comment follows her comment")
        XCTAssertEqual(ids(keys, .favorite), ["m1:local-me"])
        XCTAssertEqual(ids(keys, .mediaTag), ["m1:tag-both"])
        XCTAssertEqual(ids(keys, .tag), ["tag-both"], "a tag only her photos use stays out, and so does an unused one")
        XCTAssertEqual(ids(keys, .userGroup), ["g-his"])
        XCTAssertEqual(ids(keys, .userGroupItem), ["gi-1"])
        XCTAssertEqual(ids(keys, .memoryRevision), ["rev-his"])
        XCTAssertEqual(ids(keys, .placeOverride), ["po-1:local-me", "po-3:local-me"], "his name for a place goes in; his name for her photo's place does not")
        XCTAssertEqual(ids(keys, .place), ["city", "her-city", "spot"], "places his photos use, with their parents, and the place he named")
        XCTAssertEqual(ids(keys, .previewAsset), [], "previews never go in the own zone")
        let previews: Set<SyncRecordKey> = OwnZoneScope(accounts: accounts).previewKeys(records: hisLibrary, ownKeys: keys)
        XCTAssertEqual(ids(previews, .previewAsset), ["pv-m1"])
    }

    func testOnTheParticipantsDevicesHisTripsStayOut() {
        // Her Mac: his shared trip t1 with his photo, her photo joined into
        // it, her own trip.
        let herAccounts = SyncAccountMap(currentAccountID: SyncFixtures.partnerAccount, partnerAccountID: SyncFixtures.ownerAccount)
        let him: String = SyncFixtures.ownerAccount
        let records: [SyncRecord] = [
            SyncFixtures.trip("t1"), SyncFixtures.trip("tb"), SyncFixtures.trip("t-empty"),
            photo("m1", trip: "t1", owner: him), photo("hp", trip: "t1"), photo("hb", trip: "tb"),
            SyncFixtures.memory("hpm", media: "hp", text: "her words on her photo"),
            collectionMemory("cm-his", scope: "trip", key: "t1", text: "her words about his trip"),
            collectionMemory("cm-hers", scope: "trip", key: "tb", text: "her words about her trip"),
            collectionMemory("cm-day", scope: "day", key: "2023-11-12", text: "her words about a day")
        ]
        let received: Set<String> = OwnZoneScope.receivedTrips(records: records, accounts: herAccounts)
        XCTAssertEqual(received, ["t1"])
        let keys: Set<SyncRecordKey> = OwnZoneScope(accounts: herAccounts, othersTrips: received).includedKeys(records: records)
        XCTAssertEqual(ids(keys, .trip), ["t-empty", "tb"], "her trips, even an empty one; never his")
        XCTAssertEqual(ids(keys, .mediaItem), ["hb", "hp"], "her photo joined into his trip is still hers")
        XCTAssertEqual(ids(keys, .memory), ["hpm"])
        XCTAssertEqual(ids(keys, .collectionMemory), ["cm-day", "cm-hers"], "her words about his trip go where his trip goes")
    }

    private func collectionMemory(_ id: String, scope: String, key: String, text: String) -> SyncRecord {
        SyncRecord(type: .collectionMemory, id: id, fields: [
            "scopeRaw": .string(scope), "scopeKey": .string(key), "text": .string(text),
            "authorAccountID": .string(me), "createdAt": .date(SyncFixtures.t0), "updatedAt": .date(SyncFixtures.t0)
        ])
    }

    func testReceivedTripsAreTheTripsHoldingTheOtherPersonsPhotos() {
        let records: [SyncRecord] = [
            SyncFixtures.trip("t1"), SyncFixtures.trip("t2"), photo("h1", trip: "t1", owner: other), photo("m2", trip: "t2"),
            photo("h9", trip: "t-gone", owner: other),
            SyncFixtures.trip("t3"), photo("x3", trip: "t3", owner: "_someoneelse000000000000000000000")
        ]
        XCTAssertEqual(
            OwnZoneScope.receivedTrips(records: records, accounts: accounts), ["t1"],
            "only trips on this device, and only the other person's photos"
        )
    }

    func testAPhotoOfAnUnknownAccountIsNotThisPersons() {
        let records: [SyncRecord] = [SyncFixtures.trip("t1"), photo("x", trip: "t1", owner: "_someoneelse000000000000000000000")]
        XCTAssertEqual(ids(OwnZoneScope(accounts: accounts).includedKeys(records: records), .mediaItem), [])
    }

    // MARK: One record at a time (a phone)

    func testAPhoneDecidesOneRecordAsTheWholeLibraryDoes() {
        let library: [SyncRecord] = hisLibrary
        let byKey: [SyncRecordKey: SyncRecord] = Dictionary(uniqueKeysWithValues: library.map { (record: SyncRecord) -> (SyncRecordKey, SyncRecord) in (record.key, record) })
        let scope = OwnZoneScope(accounts: accounts)
        let keys: Set<SyncRecordKey> = scope.includedKeys(records: library)
        for record in library {
            let verdict: OwnZoneVerdict = scope.verdict(for: record, lookup: { (key: SyncRecordKey) -> SyncRecord? in byKey[key] })
            switch record.type {
            case .place, .tag:
                XCTAssertEqual(verdict, .undecided, "\(record.key)")
            default:
                XCTAssertEqual(verdict == .belongs, keys.contains(record.key), "\(record.key): \(verdict)")
            }
        }
    }

    func testAPhoneWithoutThePhotoCannotDecide() {
        let scope = OwnZoneScope(accounts: accounts)
        let memory: SyncRecord = SyncFixtures.memory("x", media: "not-on-this-phone", text: "words")
        XCTAssertEqual(scope.verdict(for: memory, lookup: { (_: SyncRecordKey) -> SyncRecord? in nil }), .undecided)
        let hers: SyncRecord = SyncFixtures.memory("y", media: "m1", text: "words", author: other)
        XCTAssertEqual(scope.verdict(for: hers, lookup: { (_: SyncRecordKey) -> SyncRecord? in nil }), .excluded, "not his: no need to look further")
        var broken: SyncRecord = SyncFixtures.memory("z", media: "m1", text: "words")
        broken["mediaID"] = nil
        XCTAssertEqual(scope.verdict(for: broken, lookup: { (_: SyncRecordKey) -> SyncRecord? in nil }), .excluded)
    }

    /// Random libraries from both sides: the phone's answer and the Mac's
    /// agree, the zone never holds anything of the other person's, and
    /// nothing in it rests on something outside it.
    func testRandomLibrariesKeepTheRule() {
        for seed in UInt64(1)...UInt64(12) {
            for side in [OwnZoneLibrary.Side.inviter, .participant] {
                let library = OwnZoneLibrary.make(side: side, photos: 300, otherPhotos: 200, seed: seed, richness: Int(seed % 3) + 1)
                checkRule(library, accounts: accounts, label: "seed \(seed) \(side)")
            }
        }
    }

    private func checkRule(_ library: OwnZoneLibrary, accounts: SyncAccountMap, label: String, file: StaticString = #filePath, line: UInt = #line) {
        let scope = OwnZoneScope(accounts: accounts, othersTrips: library.othersTrips)
        let keys: Set<SyncRecordKey> = scope.includedKeys(records: library.records)
        var byKey: [SyncRecordKey: SyncRecord] = [:]
        for record in library.records { byKey[record.key] = record }
        let lookup = { (key: SyncRecordKey) -> SyncRecord? in byKey[key] }
        var counts: [SyncRecordType: Int] = [:]
        for record in library.records {
            let included: Bool = keys.contains(record.key)
            if included { counts[record.type, default: 0] += 1 }
            let verdict: OwnZoneVerdict = scope.verdict(for: record, lookup: lookup)
            if !OwnZoneScope.pulledIn.contains(record.type) {
                XCTAssertEqual(verdict == .belongs, included, "\(label): \(record.key) \(verdict)", file: file, line: line)
            }
            guard included else { continue }
            // Nothing of the other person's.
            if record.type == .mediaItem {
                XCTAssertEqual(accounts.role(of: record["ownerAccountID"]?.stringValue), .me, "\(label): \(record.key)", file: file, line: line)
            }
            if case .shared = record.type.spec.ownership {} else {
                XCTAssertTrue(accounts.canEdit(record), "\(label): \(record.key) is not this person's", file: file, line: line)
            }
            if let media = record["mediaID"]?.stringValue {
                XCTAssertTrue(keys.contains(SyncRecordKey(.mediaItem, media)), "\(label): \(record.key) rests on a photo outside", file: file, line: line)
            }
            // Nothing points out of the zone, except a photo's trip.
            for field in record.type.spec.references {
                guard let target = field.target, let id = record[field.name]?.stringValue, target != .trip else { continue }
                if field.name == "sourceNoteID" { continue }
                // A kept version names its record by ID only: any type with
                // authored text (worked out from the schema, not copied from
                // the rule).
                let pointsAt: [SyncRecordKey] = field.name == "memoryID" && record.type == .memoryRevision
                    ? Self.typesWithAuthoredText.map { (type: SyncRecordType) -> SyncRecordKey in SyncRecordKey(type, id) }
                    : [SyncRecordKey(target, id)]
                let existing: [SyncRecordKey] = pointsAt.filter { (key: SyncRecordKey) -> Bool in byKey[key] != nil }
                guard !existing.isEmpty else { continue }
                XCTAssertTrue(existing.contains(where: keys.contains), "\(label): \(record.key).\(field.name) points outside the zone", file: file, line: line)
            }
            XCTAssertFalse(library.othersTrips.contains(record.id) && record.type == .trip, "\(label): \(record.key)", file: file, line: line)
            // Words about a whole trip only with the trip.
            if record.type == .collectionMemory, record["scopeRaw"]?.stringValue == "trip", let trip = record["scopeKey"]?.stringValue {
                XCTAssertTrue(keys.contains(SyncRecordKey(.trip, trip)), "\(label): \(record.key) is about a trip outside", file: file, line: line)
            }
        }
        for type: SyncRecordType in [.mediaItem, .memory, .trip, .place] {
            XCTAssertGreaterThan(counts[type] ?? 0, 0, "\(label): the library is not empty of \(type)", file: file, line: line)
        }
    }

    private static let typesWithAuthoredText: [SyncRecordType] = SyncRecordType.allCases.filter { (type: SyncRecordType) -> Bool in
        type.spec.fields.contains { (field: SyncFieldSpec) -> Bool in field.isAuthoredText }
    }

    func testAKeptVersionCanBeOfAnyRecordWithAuthoredText() {
        XCTAssertEqual(Set(OwnZoneScope.revisedTypes), Set(Self.typesWithAuthoredText))
    }

    // MARK: Chains and loops

    /// A conversation as long as people like, asked about in any order,
    /// gets the same answer on a phone and a Mac.
    func testALongReplyChainIsDecidedTheSameInAnyOrder() {
        for length in [1, 9, 10, 12, 3_000] {
            var records: [SyncRecord] = [photo("m1", trip: "t1"), SyncFixtures.trip("t1"), SyncFixtures.memory("mem", media: "m1", text: "his words")]
            for index in 0..<length {
                records.append(SyncFixtures.comment("r\(index)", memory: "mem", parent: index == 0 ? nil : "r\(index - 1)", text: "reply"))
            }
            let scope = OwnZoneScope(accounts: accounts)
            for order in [records, records.reversed()] {
                let keys: Set<SyncRecordKey> = scope.includedKeys(records: order)
                XCTAssertEqual(ids(keys, .comment).count, length, "\(length) replies")
            }
            var byKey: [SyncRecordKey: SyncRecord] = [:]
            for record in records { byKey[record.key] = record }
            let newest: SyncRecord = byKey[SyncRecordKey(.comment, "r\(length - 1)")]!
            let verdict: OwnZoneVerdict = scope.verdict(for: newest) { (key: SyncRecordKey) -> SyncRecord? in byKey[key] }
            XCTAssertEqual(verdict, .belongs, "\(length) replies")
        }
    }

    /// Replies that point at each other (broken data) are undecided
    /// wherever the walk enters them, and so is a reply to them; nothing
    /// hangs or depends on the order.
    func testRepliesThatLoopAreUndecidedWhereverTheWalkStarts() {
        let records: [SyncRecord] = [
            photo("m1", trip: "t1"), SyncFixtures.trip("t1"), SyncFixtures.memory("mem", media: "m1", text: "his words"),
            SyncFixtures.comment("ca", memory: "mem", parent: "cb", text: "a"),
            SyncFixtures.comment("cb", memory: "mem", parent: "ca", text: "b"),
            SyncFixtures.comment("cc", memory: "mem", parent: "ca", text: "c"),
            SyncFixtures.comment("ok", memory: "mem", text: "fine")
        ]
        var byKey: [SyncRecordKey: SyncRecord] = [:]
        for record in records { byKey[record.key] = record }
        let scope = OwnZoneScope(accounts: accounts)
        for order in [records, records.reversed()] {
            let keys: Set<SyncRecordKey> = scope.includedKeys(records: order)
            XCTAssertEqual(ids(keys, .comment), ["ok"])
        }
        for id in ["ca", "cb", "cc"] {
            let verdict: OwnZoneVerdict = scope.verdict(for: byKey[SyncRecordKey(.comment, id)]!) { (key: SyncRecordKey) -> SyncRecord? in byKey[key] }
            XCTAssertEqual(verdict, .undecided, id)
        }
        // A loop that reaches something excluded is excluded.
        let hers: [SyncRecord] = records + [
            photo("h1", trip: "t1", owner: other), SyncFixtures.memory("her-mem", media: "h1", text: "hers", author: other),
            SyncFixtures.comment("cx", memory: "her-mem", parent: "cy", text: "x"),
            SyncFixtures.comment("cy", memory: "mem", parent: "cx", text: "y")
        ]
        for order in [hers, hers.reversed()] {
            let keys: Set<SyncRecordKey> = scope.includedKeys(records: order)
            XCTAssertEqual(ids(keys, .comment), ["ok"])
        }
        var hersByKey: [SyncRecordKey: SyncRecord] = [:]
        for record in hers { hersByKey[record.key] = record }
        for id in ["cx", "cy"] {
            let verdict: OwnZoneVerdict = scope.verdict(for: hersByKey[SyncRecordKey(.comment, id)]!) { (key: SyncRecordKey) -> SyncRecord? in hersByKey[key] }
            XCTAssertEqual(verdict, .excluded, id)
        }
    }

    /// A conflict over a comment keeps the losing words as a version of the
    /// comment; it goes where the comment goes.
    func testAKeptVersionOfACommentFollowsTheComment() {
        let records: [SyncRecord] = [
            photo("m1", trip: "t1"), SyncFixtures.trip("t1"), SyncFixtures.memory("mem", media: "m1", text: "his words"),
            SyncFixtures.comment("his-c", memory: "mem", text: "his comment"),
            SyncFixtures.comment("her-c", memory: "mem", text: "her comment", author: other),
            revision("rev-his-c", of: "his-c", by: me),
            revision("rev-her-c", of: "her-c", by: other)
        ]
        let keys: Set<SyncRecordKey> = OwnZoneScope(accounts: accounts).includedKeys(records: records)
        XCTAssertEqual(ids(keys, .memoryRevision), ["rev-his-c"])
    }

    // MARK: Spaces

    /// A tripwire, not the guard: today every type may go to the shared
    /// zone, so this passes whatever the rules pick. Once a type lists only
    /// the own zone (face data), it fails if the shared zone's rules pick
    /// that type. The guard itself (the send path refusing such a type)
    /// comes with package M2.
    func testWhatEachZonesRulesPickMayGoToThatZone() {
        let library = OwnZoneLibrary.make(side: .inviter, photos: 200, otherPhotos: 50, seed: 7)
        let trips = Set(library.records.filter { (record: SyncRecord) -> Bool in record.type == .trip }.map(\.id))
        for scope in [SharingScope.wholeLibrary, .selectedTrips(trips)] {
            let shared: Set<SyncRecordKey> = SharingScopeResolver.includedKeys(scope: scope, records: library.records)
            for key in shared {
                XCTAssertTrue(key.type.spaces.contains(.shared), "\(key) may not go to the shared zone")
            }
        }
        let own: Set<SyncRecordKey> = OwnZoneScope(accounts: accounts).includedKeys(records: library.records)
        for key in own {
            XCTAssertTrue(key.type.spaces.contains(.own), "\(key) may not go to the own zone")
        }
        XCTAssertEqual(SyncRecordType.previewAsset.spaces, [.shared, .ownPreviews])
    }

    func testStraysAreWhatTheZoneHoldsOutsideTheScope() {
        let zone: [SyncRecordKey] = [SyncRecordKey(.mediaItem, "m1"), SyncRecordKey(.mediaItem, "h1"), SyncRecordKey(.memory, "her-on-his")]
        let strays: [SyncRecordKey] = OwnZoneScope.strays(zoneKeys: zone, included: [SyncRecordKey(.mediaItem, "m1")])
        XCTAssertEqual(strays, [SyncRecordKey(.mediaItem, "h1"), SyncRecordKey(.memory, "her-on-his")], "whoever wrote them")
    }

    // MARK: CloudKit spelling

    func testOwnZoneRecordTypesAreSeparateAndEncrypted() {
        var ownNames = Set<String>()
        var namesBySpace: [SyncSpace: Set<String>] = [:]
        for type in SyncRecordType.allCases {
            for space in SyncSpace.allCases {
                guard let name = SyncWireNames.recordTypeName(type, in: space) else {
                    XCTAssertFalse(type.spaces.contains(space))
                    XCTAssertTrue(SyncWireNames.encryptedFields(type, in: space).isEmpty)
                    continue
                }
                XCTAssertTrue(namesBySpace[space, default: []].insert(name).inserted, "\(name) names one type within \(space)")
                XCTAssertNotNil(name.range(of: "^[A-Za-z][A-Za-z0-9_]*$", options: .regularExpression), name)
                XCTAssertEqual(SyncWireNames.decode(recordTypeName: name, in: space), type)
                let encrypted: Set<String> = SyncWireNames.encryptedFields(type, in: space)
                switch space {
                case .shared, .circle:
                    XCTAssertEqual(name, type.rawValue, "CKShare spaces (\(space)) keep plain record types without Own prefix")
                    XCTAssertFalse(name.hasPrefix(SyncWireNames.ownPrefix))
                    XCTAssertTrue(encrypted.isEmpty, "CKShare spaces (\(space)) cannot use encrypted fields")
                    let decoded = SyncWireNames.decode(recordTypeName: name)
                    XCTAssertEqual(decoded?.type, type)
                    XCTAssertTrue(decoded?.space == .shared || decoded?.space == .circle)
                case .own, .ownPreviews:
                    XCTAssertTrue(ownNames.insert(name).inserted, "\(name) names one type in one own space globally")
                    XCTAssertTrue(name.hasPrefix(SyncWireNames.ownPrefix))
                    let decoded = SyncWireNames.decode(recordTypeName: name)
                    XCTAssertEqual(decoded?.type, type)
                    XCTAssertEqual(decoded?.space, space)
                    let plain: [String] = type.spec.fields.filter { (field: SyncFieldSpec) -> Bool in field.kind != .asset }.map(\.name)
                    let wireOnly: Set<String> = [SyncSchema.idField, SyncSchema.formatField]
                    XCTAssertEqual(encrypted, Set(plain).union(wireOnly), "\(name): every field but assets")
                }
            }
        }
        XCTAssertNil(SyncWireNames.decode(recordTypeName: "OwnSomething"))
        XCTAssertNil(SyncWireNames.decode(recordTypeName: "OwnPreviewAssetX"))
        XCTAssertEqual(SyncWireNames.recordTypeName(.memory, in: .own), "OwnMemory")
        XCTAssertNil(SyncWireNames.recordTypeName(.previewAsset, in: .own))
        XCTAssertEqual(SyncWireNames.recordTypeName(.previewAsset, in: .ownPreviews), "OwnPreviewAsset")
    }

    // MARK: One library, several zones

    func testALibraryKeepsWhatOneZoneDroppedWhileAnotherHoldsIt() {
        let t1 = SyncRecordKey(.trip, "t1")
        let local = InMemorySyncLocalStore([SyncFixtures.trip("t1")])
        var held: Set<SyncRecordKey> = [t1]
        let view = ZoneSharedLocalStore(library: local, otherZonesHold: { (key: SyncRecordKey) -> Bool in held.contains(key) })
        view.applyDeletion(t1)
        view.settleDropped { (_: SyncRecord) -> Bool in false }
        XCTAssertNotNil(local.record(for: t1), "the other zone still holds it")
        XCTAssertTrue(view.isHeldBack(t1), "and this zone does not get it back from here")
        view.release(outside: [t1])
        XCTAssertTrue(view.isHeldBack(t1), "still in the zone's scope: still held")
        held = []
        view.applyDeletion(t1)
        XCTAssertNil(local.record(for: t1), "the last zone dropped it")
        XCTAssertFalse(view.isHeldBack(t1))
    }

    func testAHoldEndsWhenTheZoneSendsTheRecordOrItsScopeLetsGo() {
        let t1 = SyncRecordKey(.trip, "t1")
        let local = InMemorySyncLocalStore([SyncFixtures.trip("t1")])
        let view = ZoneSharedLocalStore(library: local, otherZonesHold: { (_: SyncRecordKey) -> Bool in true })
        view.applyDeletion(t1)
        view.settleDropped { (_: SyncRecord) -> Bool in false }
        view.apply(SyncFixtures.trip("t1", name: "back in the zone"))
        XCTAssertFalse(view.isHeldBack(t1), "the zone sent it again")
        view.applyDeletion(t1)
        view.settleDropped { (_: SyncRecord) -> Bool in false }
        view.release(outside: [])
        XCTAssertFalse(view.isHeldBack(t1), "out of the zone's scope: a later return is an ordinary upload")
        XCTAssertNotNil(local.record(for: t1))
    }

    func testOnlyTheOtherPersonsDeletionOfALinkOnAPhotoIsADeletion() {
        let tagOnM1: SyncRecord = SyncFixtures.mediaTag(media: "m1", tag: "tag-x")
        let row: SyncRecord = groupItem("gi", group: "g1", media: "m1")
        let local = InMemorySyncLocalStore([tagOnM1, row, SyncFixtures.memory("mem", media: "m1", text: "his words")])
        let view = ZoneSharedLocalStore(library: local, otherZonesHold: { (_: SyncRecordKey) -> Bool in true })
        var zone: Set<SyncRecordKey> = [SyncRecordKey(.mediaItem, "m1"), SyncRecordKey(.userGroup, "g1")]
        let holds = { (key: SyncRecordKey) -> Bool in zone.contains(key) }
        for key in [tagOnM1.key, row.key, SyncRecordKey(.memory, "mem")] { view.applyDeletion(key) }
        view.settleDropped { (record: SyncRecord) -> Bool in ZoneSharedLocalStore.linkWasDeleted(record, zoneHolds: holds) }
        XCTAssertNil(local.record(for: tagOnM1.key), "a tag on a photo the zone still holds: deleted")
        XCTAssertNil(local.record(for: row.key), "a chapter row whose photo and chapter the zone still holds: deleted")
        XCTAssertNotNil(local.record(for: SyncRecordKey(.memory, "mem")), "his words: only his devices delete them, from every zone")

        // Gone together with the photo: the photo left the zone.
        local.write(tagOnM1)
        zone = []
        view.applyDeletion(tagOnM1.key)
        view.settleDropped { (record: SyncRecord) -> Bool in ZoneSharedLocalStore.linkWasDeleted(record, zoneHolds: holds) }
        XCTAssertNotNil(local.record(for: tagOnM1.key))
    }

    // MARK: Private people, groups, known places & face metadata

    func testOwnOnlyPeopleAndFaceRecordsFollowOwnZoneScopeAndExcludePartnerPhotos() {
        let ownPerson = SyncRecord(type: .person, id: "person-1", fields: [
            "name": .string("Synthetic Person"),
            "hidden": .bool(false),
            "relation": .string("me"),
            "keyFaceID": .string("face-own"),
            "ownerAccountID": .string(me),
            "createdAt": .date(SyncFixtures.t0),
            "updatedAt": .date(SyncFixtures.t0)
        ])
        let partnerPerson = SyncRecord(type: .person, id: "person-other", fields: [
            "name": .string("Other Account Person"),
            "hidden": .bool(false),
            "ownerAccountID": .string(other),
            "createdAt": .date(SyncFixtures.t0),
            "updatedAt": .date(SyncFixtures.t0)
        ])
        let peopleGroup = SyncRecord(type: .peopleGroup, id: "pg-1", fields: [
            "name": .string("Family"),
            "memberPersonIDs": .string("person-1"),
            "sortOrder": .int(0),
            "ownerAccountID": .string(me),
            "updatedAt": .date(SyncFixtures.t0)
        ])
        let knownBook = SyncRecord(type: .knownPlaceBook, id: OwnZonePeopleCodec.knownPlaceBookRecordID, fields: [
            "payloadData": .data(Data("{}".utf8)),
            "ownerAccountID": .string(me),
            "updatedAt": .date(SyncFixtures.t0)
        ])
        let faceOnOwnPhoto = SyncRecord(type: .faceObservation, id: "face-own", fields: [
            "mediaID": .reference("m1"),
            "personID": .reference("person-1"),
            "rectX": .double(0.1), "rectY": .double(0.2), "rectWidth": .double(0.3), "rectHeight": .double(0.3),
            "quality": .double(0.95),
            "confirmed": .bool(true),
            "rejectedPersonIDs": .string(""),
            "assignmentSource": .string("user"),
            "ownerAccountID": .string(me),
            "createdAt": .date(SyncFixtures.t0),
            "updatedAt": .date(SyncFixtures.t0)
        ])
        let faceOnPartnerPhoto = SyncRecord(type: .faceObservation, id: "face-on-hers", fields: [
            "mediaID": .reference("h1"),
            "personID": .reference("person-1"),
            "rectX": .double(0.2), "rectY": .double(0.2), "rectWidth": .double(0.2), "rectHeight": .double(0.2),
            "quality": .double(0.8),
            "confirmed": .bool(true),
            "rejectedPersonIDs": .string(""),
            "assignmentSource": .string("user"),
            "ownerAccountID": .string(me),
            "createdAt": .date(SyncFixtures.t0),
            "updatedAt": .date(SyncFixtures.t0)
        ])
        let faceWithoutMedia = SyncRecord(type: .faceObservation, id: "face-no-media", fields: [
            "ownerAccountID": .string(me),
            "createdAt": .date(SyncFixtures.t0),
            "updatedAt": .date(SyncFixtures.t0)
        ])
        let faceMissingPhoto = SyncRecord(type: .faceObservation, id: "face-missing-photo", fields: [
            "mediaID": .reference("m-not-here"),
            "ownerAccountID": .string(me),
            "createdAt": .date(SyncFixtures.t0),
            "updatedAt": .date(SyncFixtures.t0)
        ])

        let records = hisLibrary + [
            ownPerson, partnerPerson, peopleGroup, knownBook,
            faceOnOwnPhoto, faceOnPartnerPhoto, faceWithoutMedia, faceMissingPhoto
        ]
        let scope = OwnZoneScope(accounts: accounts)
        let ownKeys = scope.includedKeys(records: records)
        XCTAssertEqual(ids(ownKeys, .person), ["person-1"])
        XCTAssertEqual(ids(ownKeys, .peopleGroup), ["pg-1"])
        XCTAssertEqual(ids(ownKeys, .knownPlaceBook), [OwnZonePeopleCodec.knownPlaceBookRecordID])
        XCTAssertEqual(ids(ownKeys, .faceObservation), ["face-own"], "faces on partner photos or missing media never enter own zone")

        let byKey = Dictionary(uniqueKeysWithValues: records.map { ($0.key, $0) })
        let lookup: (SyncRecordKey) -> SyncRecord? = { byKey[$0] }
        XCTAssertEqual(scope.verdict(for: ownPerson, lookup: lookup), .belongs)
        XCTAssertEqual(scope.verdict(for: partnerPerson, lookup: lookup), .excluded)
        XCTAssertEqual(scope.verdict(for: peopleGroup, lookup: lookup), .belongs)
        XCTAssertEqual(scope.verdict(for: knownBook, lookup: lookup), .belongs)
        XCTAssertEqual(scope.verdict(for: faceOnOwnPhoto, lookup: lookup), .belongs)
        XCTAssertEqual(scope.verdict(for: faceOnPartnerPhoto, lookup: lookup), .excluded)
        XCTAssertEqual(scope.verdict(for: faceWithoutMedia, lookup: lookup), .excluded)
        XCTAssertEqual(scope.verdict(for: faceMissingPhoto, lookup: lookup), .undecided)

        // None of the four private types ever enter the shared scope.
        let sharedWhole = SharingScopeResolver.includedKeys(scope: .wholeLibrary, records: records)
        for privateType: SyncRecordType in [.person, .peopleGroup, .knownPlaceBook, .faceObservation] {
            XCTAssertEqual(privateType.spaces, [.own])
            XCTAssertEqual(ids(sharedWhole, privateType), [], "\(privateType) must never enter shared scope")
        }
    }

    func testOwnZoneCoordinatorHoldsBackDeletesUntilZoneIsComplete() throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "OwnZoneIncomplete-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }

        let state = try SyncStateStore(folder: dir)
        let local = InMemorySyncLocalStore()
        let coordinator = SyncCoordinator(
            accounts: accounts,
            state: state,
            database: .privateDatabase,
            space: .own,
            local: local
        )

        // Simulate a partial initial fetch on a freshly reset Mac: a place
        // arrived before its photo and a trip is missing from the snapshot
        // while zoneIsComplete is still false.
        coordinator.zoneIsComplete = false
        let place = SyncFixtures.place("spot-1", name: "Spot")
        let trip = SyncFixtures.trip("trip-1")
        coordinator.fetched(accounts.toWire(place), recordName: "own-place-1", systemFields: nil)
        coordinator.fetched(accounts.toWire(trip), recordName: "own-trip-1", systemFields: nil)
        local.remove(trip.key)

        // Neither updateSharedKeys([]) nor reconcile(localRecords: []) may
        // enqueue any deletes while zoneIsComplete == false.
        coordinator.updateSharedKeys([])
        coordinator.reconcile(localRecords: [])
        XCTAssertTrue(coordinator.pending.keys(for: .delete).isEmpty)
        XCTAssertTrue(coordinator.waitedForWholeZone)

        // Once the fetch finishes without error, genuine deletions proceed.
        coordinator.zoneIsComplete = true
        coordinator.updateSharedKeys([])
        coordinator.reconcile(localRecords: [])
        XCTAssertEqual(Set(coordinator.pending.keys(for: .delete)), [place.key, trip.key])
    }
}
