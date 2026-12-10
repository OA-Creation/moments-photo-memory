import Foundation
import XCTest
@testable import MomentsCore

/// Tests for own-zone private people, people-group, known-place and face
/// metadata codec helpers, privacy space guards, and own-zone conflict merge.
final class OwnZonePeopleCodecTests: XCTestCase {
    private let accounts = SyncAccountMap(
        currentAccountID: SyncFixtures.ownerAccount,
        partnerAccountID: SyncFixtures.partnerAccount
    )
    private let me = SyncAccountMap.localAlias

    // MARK: - OwnZonePeopleCodec

    func testMemberIDEncodingIsSortedDeduplicatedAndTrimmed() {
        let encoded = OwnZonePeopleCodec.encodeMemberIDs(["p-b", " p-a ", "", "  ", "p-b", "p-c"])
        XCTAssertEqual(encoded, "p-a,p-b,p-c")
        XCTAssertEqual(OwnZonePeopleCodec.decodeMemberIDs(encoded), ["p-a", "p-b", "p-c"])
        XCTAssertEqual(OwnZonePeopleCodec.encodeMemberIDs([]), "")
        XCTAssertEqual(OwnZonePeopleCodec.decodeMemberIDs(""), [])
        XCTAssertEqual(OwnZonePeopleCodec.decodeMemberIDs(nil), [])
        XCTAssertEqual(OwnZonePeopleCodec.decodeMemberIDs(" , p-1 , , p-2 "), ["p-1", "p-2"])
    }

    func testAvatarAssetHintIsDeterministicAndOpaque() {
        let hint = OwnZonePeopleCodec.avatarRecordAssetHint(personID: "person-secret-name-42")
        XCTAssertTrue(hint.hasPrefix("avatar-"))
        XCTAssertFalse(hint.contains("secret"))
        XCTAssertFalse(hint.contains("42"))
        XCTAssertEqual(hint, OwnZonePeopleCodec.avatarRecordAssetHint(personID: "person-secret-name-42"))
        XCTAssertNotEqual(hint, OwnZonePeopleCodec.avatarRecordAssetHint(personID: "person-other"))
    }

    func testKnownPlaceBookRoundTripsThroughCodec() {
        XCTAssertEqual(OwnZonePeopleCodec.knownPlaceBookRecordID, "known-place-book")
        var book = KnownPlaceBook()
        book.add(KnownPlace(
            id: "kp-home",
            name: "Synthetic Home",
            role: .home,
            centre: GeoPoint(latitude: 0.01, longitude: 0.02),
            since: SyncFixtures.t0,
            until: nil,
            addedAt: SyncFixtures.t0
        ))
        book.add(KnownPlace(
            id: "kp-work",
            name: "Synthetic Office",
            role: .work,
            centre: GeoPoint(latitude: 0.5, longitude: 0.5),
            since: SyncFixtures.t0,
            until: SyncFixtures.at(86_400),
            addedAt: SyncFixtures.t0
        ))
        book.decline(GeoPoint(latitude: 1.0, longitude: 1.0))
        book.markAsked([GeoPoint(latitude: 2.0, longitude: 2.0)])
        book.setLivedThereDays(45)
        book.longStaysThatLookLikeTravel = .stay

        let payload = OwnZonePeopleCodec.encodeKnownPlaceBook(book)
        XCTAssertFalse(payload.isEmpty)
        XCTAssertEqual(OwnZonePeopleCodec.decodeKnownPlaceBook(payload), book)
        XCTAssertEqual(OwnZonePeopleCodec.decodeKnownPlaceBook(nil), KnownPlaceBook())
        XCTAssertEqual(OwnZonePeopleCodec.decodeKnownPlaceBook(Data("not json".utf8)), KnownPlaceBook())
    }

    // MARK: - Privacy hard guards (never enter .shared)

    private func privateRecords() -> [SyncRecord] {
        [
            SyncRecord(type: .person, id: "p1", fields: [
                "name": .string("Synthetic Person"),
                "hidden": .bool(false),
                "relation": .string("me"),
                "keyFaceID": .string("f1"),
                "avatar": .asset(SyncAssetRef(sha256: "aaaa", byteCount: 1024, pixelWidth: 256, pixelHeight: 256)),
                "ownerAccountID": .string(me),
                "createdAt": .date(SyncFixtures.t0),
                "updatedAt": .date(SyncFixtures.t0)
            ]),
            SyncRecord(type: .peopleGroup, id: "pg1", fields: [
                "name": .string("Family"),
                "memberPersonIDs": .string("p1"),
                "sortOrder": .int(0),
                "ownerAccountID": .string(me),
                "updatedAt": .date(SyncFixtures.t0)
            ]),
            SyncRecord(type: .knownPlaceBook, id: OwnZonePeopleCodec.knownPlaceBookRecordID, fields: [
                "payloadData": .data(OwnZonePeopleCodec.encodeKnownPlaceBook(KnownPlaceBook())),
                "ownerAccountID": .string(me),
                "updatedAt": .date(SyncFixtures.t0)
            ]),
            SyncRecord(type: .faceObservation, id: "f1", fields: [
                "mediaID": .reference("m1"),
                "personID": .reference("p1"),
                "rectX": .double(0.1), "rectY": .double(0.2), "rectWidth": .double(0.3), "rectHeight": .double(0.3),
                "quality": .double(0.9),
                "confirmed": .bool(true),
                "rejectedPersonIDs": .string(""),
                "assignmentSource": .string("user"),
                "ownerAccountID": .string(me),
                "createdAt": .date(SyncFixtures.t0),
                "updatedAt": .date(SyncFixtures.t0)
            ])
        ]
    }

    func testPrivateTypesHaveOwnOnlySpacesAndEncryptedWireNames() {
        let expected: [(SyncRecordType, String)] = [
            (.person, "OwnPerson"),
            (.peopleGroup, "OwnPeopleGroup"),
            (.knownPlaceBook, "OwnKnownPlaceBook"),
            (.faceObservation, "OwnFaceObservation")
        ]
        for (type, wireName) in expected {
            XCTAssertEqual(type.spaces, [.own], "\(type) must be own-only")
            XCTAssertNil(SyncWireNames.recordTypeName(type, in: .shared))
            XCTAssertNil(SyncWireNames.recordTypeName(type, in: .ownPreviews))
            XCTAssertEqual(SyncWireNames.recordTypeName(type, in: .own), wireName)
            XCTAssertNil(SyncWireNames.decode(recordTypeName: type.rawValue), "plaintext \(type.rawValue) must never decode")
            let decoded = SyncWireNames.decode(recordTypeName: wireName)
            XCTAssertEqual(decoded?.type, type)
            XCTAssertEqual(decoded?.space, .own)

            let encrypted = SyncWireNames.encryptedFields(type, in: .own)
            XCTAssertTrue(encrypted.contains(SyncSchema.idField))
            XCTAssertTrue(encrypted.contains(SyncSchema.formatField))
            for field in type.spec.fields {
                if field.kind == .asset {
                    XCTAssertFalse(encrypted.contains(field.name))
                } else {
                    XCTAssertTrue(encrypted.contains(field.name), "\(wireName).\(field.name) must be encrypted")
                }
            }
        }
    }

    func testSharingScopeWholeLibraryEmitsZeroPrivateRecords() {
        let trip = SyncFixtures.trip("t1")
        let photo = SyncFixtures.media("m1", trip: "t1")
        let records = [trip, photo] + privateRecords()

        let whole = SharingScopeResolver.includedKeys(scope: .wholeLibrary, records: records)
        let selected = SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: records)
        for record in privateRecords() {
            XCTAssertFalse(whole.contains(record.key), "\(record.key) leaked into wholeLibrary shared scope")
            XCTAssertFalse(selected.contains(record.key), "\(record.key) leaked into selectedTrips shared scope")
        }
    }

    func testSharedCoordinatorBlocksAndDiscardsAllFourPrivateTypesAtEveryEntry() throws {
        let folder = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let state = try SyncStateStore(folder: folder)
        let trip = SyncFixtures.trip("t1")
        let photo = SyncFixtures.media("m1", trip: "t1")
        let privates = privateRecords()
        let local = InMemorySyncLocalStore([trip, photo] + privates)
        let coordinator = SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, space: .shared, local: local)

        for record in privates {
            coordinator.localRecordChanged(record.key)
            XCTAssertNil(coordinator.pending.pending(record.key), "localRecordChanged must block \(record.key)")
        }

        coordinator.reconcile(localRecords: [trip, photo] + privates)
        for record in privates {
            XCTAssertNil(coordinator.pending.pending(record.key), "reconcile must filter out \(record.key)")
        }

        coordinator.updateSharedKeys(Set(([trip, photo] + privates).map(\.key)))
        for record in privates {
            XCTAssertFalse(coordinator.sharedKeys?.contains(record.key) ?? false)
            XCTAssertNil(coordinator.pending.pending(record.key))
        }

        for record in privates {
            let wire = accounts.toWire(record)
            let name = SyncRecordName.make(type: record.type, id: wire.id)
            XCTAssertNil(coordinator.arrival(of: wire))
            XCTAssertNil(coordinator.fetched(wire, recordName: name, systemFields: nil))
            XCTAssertFalse(coordinator.isInZone(record.key))
            coordinator.fetchedDeletion(type: record.type, recordName: name)
        }

        // Dirty pending queue loaded from disk must discard all private records in outgoingBatch.
        var dirty = coordinator.pending
        for record in privates { dirty.enqueueSave(record.key) }
        try state.savePending(dirty)
        let reloaded = SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, space: .shared, local: local)
        let batch = reloaded.outgoingBatch()
        for record in privates {
            XCTAssertFalse(batch.contains(where: { $0.change.key == record.key }))
            XCTAssertNil(reloaded.pending.pending(record.key))
        }
    }

    // MARK: - Own-zone sync & conflict merge

    func testOwnCoordinatorSyncsAndMergesConflictsForAllFourPrivateTypes() throws {
        let folderA = SyncFixtures.temporaryFolder()
        let folderB = SyncFixtures.temporaryFolder()
        defer {
            try? FileManager.default.removeItem(at: folderA)
            try? FileManager.default.removeItem(at: folderB)
        }
        let key = Data(repeating: 0x33, count: 32)
        let server = InMemorySyncServer()
        let photo = SyncFixtures.media("m1", trip: "t1")
        let privates = privateRecords()
        let localA = InMemorySyncLocalStore([photo] + privates)
        let localB = InMemorySyncLocalStore()

        let coordA = SyncCoordinator(
            accounts: accounts,
            state: try SyncStateStore(folder: folderA),
            database: .privateDatabase,
            space: .own,
            local: localA,
            recordNameBuilder: { OwnZoneRecordName.make(type: $0, wireID: $1, key: key) }
        )
        let coordB = SyncCoordinator(
            accounts: accounts,
            state: try SyncStateStore(folder: folderB),
            database: .privateDatabase,
            space: .own,
            local: localB,
            recordNameBuilder: { OwnZoneRecordName.make(type: $0, wireID: $1, key: key) }
        )
        let driverA = InMemorySyncDriver(coordinator: coordA, server: server)
        let driverB = InMemorySyncDriver(coordinator: coordB, server: server)

        let ownKeys = OwnZoneScope(accounts: accounts).includedKeys(records: [photo] + privates)
        XCTAssertEqual(ownKeys, Set(([photo] + privates).map(\.key)))
        coordA.updateSharedKeys(ownKeys)
        coordA.reconcile(localRecords: [photo] + privates)
        driverA.send()
        driverB.fetch()

        for record in privates {
            XCTAssertEqual(localB.record(for: record.key), record, "device B received \(record.key)")
        }

        // Concurrent disjoint edit on Person: A changes name (t+10), B changes relation (t+20).
        var personA = try XCTUnwrap(localA.record(for: SyncRecordKey(.person, "p1")))
        personA["name"] = .string("Renamed Person")
        personA["updatedAt"] = .date(SyncFixtures.at(10))
        localA.write(personA)
        coordA.localRecordChanged(personA.key)
        driverA.send()

        var personB = try XCTUnwrap(localB.record(for: SyncRecordKey(.person, "p1")))
        personB["relation"] = .string("partner")
        personB["updatedAt"] = .date(SyncFixtures.at(20))
        localB.write(personB)
        coordB.localRecordChanged(personB.key)
        driverB.send()
        driverA.fetch()

        XCTAssertEqual(localA.record(for: personA.key)?["name"], .string("Renamed Person"))
        XCTAssertEqual(localA.record(for: personA.key)?["relation"], .string("partner"))
        XCTAssertEqual(localB.record(for: personA.key)?["name"], .string("Renamed Person"))
        XCTAssertEqual(localB.record(for: personA.key)?["relation"], .string("partner"))
    }
}
