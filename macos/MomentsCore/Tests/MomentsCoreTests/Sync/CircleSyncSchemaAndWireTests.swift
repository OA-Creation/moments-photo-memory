import Foundation
import XCTest
@testable import MomentsCore

/// Pins the S1 step-2 security and compatibility invariants:
/// - `SyncSpace.circle` allowlist / blocklist (library & face types never enter `.circle`),
/// - `SyncWireNames.encryptedFields` gate (`.own` / `.ownPreviews` encrypt, `.shared` / `.circle` never encrypt),
/// - `SyncFormat.current` remains `1` (purely additive schema),
/// - `PhoneWriteRule.Zone.circle` and `isPhoneDailyWrite` allowlist while keeping the `reconcile` ban intact.
final class CircleSyncSchemaAndWireTests: XCTestCase {
    private let accounts = SyncAccountMap(
        currentAccountID: SyncFixtures.ownerAccount,
        partnerAccountID: SyncFixtures.partnerAccount
    )
    private let me = SyncAccountMap.localAlias

    // MARK: - Format compatibility & field privacy

    func testSyncFormatRemainsVersionOne() {
        XCTAssertEqual(SyncFormat.current, 1)
    }

    func testDailyMomentSchemaExcludesCoordinatesEXIFAndPeopleFields() {
        let fields = SyncRecordType.dailyMoment.spec.fieldNames
        let forbidden = [
            "latitude", "longitude",
            "personID", "faceID", "embedding", "cropData",
            "originalFileName", "originalBookmarkData",
            "photosLocalIdentifier", "photosCloudIdentifier",
            "promotedMediaID", "promotedTripID"
        ]
        for name in forbidden {
            XCTAssertFalse(fields.contains(name), "DailyMoment must never sync \(name)")
        }
        let expected: Set<String> = [
            "authorAccountID", "authorDisplayName", "captureDate", "createdAt", "updatedAt",
            "preview", "mediaKindRaw", "motionClip", "originalContentHash",
            "placeName", "remarkText", "aiPlaceName", "aiPlaceNote", "deletedAt"
        ]
        XCTAssertEqual(fields, expected)
    }

    // MARK: - Circle space isolation & blocklist

    func testCircleSpaceBlocklistAndAllowlistAreExact() {
        let forbiddenInCircle: [SyncRecordType] = [
            .trip, .mediaItem, .memory, .memoryRevision, .comment,
            .person, .faceObservation, .peopleGroup, .knownPlaceBook,
            .place, .tag, .mediaTag, .favorite, .placeOverride,
            .userGroup, .userGroupItem, .photoNote, .placeNote, .collectionMemory,
            .previewAsset
        ]
        for type in forbiddenInCircle {
            XCTAssertFalse(type.spaces.contains(.circle), "\(type.rawValue) must never enter SyncSpace.circle")
            XCTAssertNil(SyncWireNames.recordTypeName(type, in: .circle), "\(type.rawValue) must have no wire name in .circle")
            XCTAssertNil(SyncWireNames.decode(recordTypeName: type.rawValue, in: .circle))
        }

        let allowedInCircle = Set(SyncRecordType.allCases.filter { $0.spaces.contains(.circle) })
        XCTAssertEqual(allowedInCircle, [.circleMeta, .dailyMoment, .dailyReply, .dailyReaction])

        XCTAssertEqual(SyncRecordType.circleMeta.spaces, [.circle])
        XCTAssertEqual(SyncRecordType.dailyMoment.spaces, [.shared, .circle])
        XCTAssertEqual(SyncRecordType.dailyReply.spaces, [.shared, .circle])
        XCTAssertEqual(SyncRecordType.dailyReaction.spaces, [.shared, .circle])

        // Daily types never enter own zones and are excluded by OwnZoneScope.
        let ownScope = OwnZoneScope(accounts: accounts)
        for record in sampleDailyRecords() {
            XCTAssertFalse(record.type.spaces.contains(.own))
            XCTAssertFalse(record.type.spaces.contains(.ownPreviews))
            XCTAssertNil(SyncWireNames.recordTypeName(record.type, in: .own))
            XCTAssertNil(SyncWireNames.recordTypeName(record.type, in: .ownPreviews))
            XCTAssertEqual(ownScope.verdict(for: record, lookup: { _ in nil }), .excluded)
        }
    }

    // MARK: - Encryption gate (`OwnZoneWire`)

    func testEncryptionGateEncryptsOnlyOwnAndOwnPreviewsNeverSharedOrCircle() {
        for type in SyncRecordType.allCases {
            // `.shared` and `.circle` use zone-wide CKShare where CloudKit forbids ENCRYPTED fields.
            XCTAssertTrue(
                SyncWireNames.encryptedFields(type, in: .shared).isEmpty,
                "\(type.rawValue) must never have encrypted fields in .shared"
            )
            XCTAssertTrue(
                SyncWireNames.encryptedFields(type, in: .circle).isEmpty,
                "\(type.rawValue) must never have encrypted fields in .circle"
            )

            // `.own` and `.ownPreviews` must still encrypt every non-asset field plus `mid` and `fmt`.
            for ownSpace in [SyncSpace.own, SyncSpace.ownPreviews] {
                let encrypted = SyncWireNames.encryptedFields(type, in: ownSpace)
                if type.spaces.contains(ownSpace) {
                    XCTAssertEqual(SyncWireNames.recordTypeName(type, in: ownSpace), "Own" + type.rawValue)
                    XCTAssertTrue(encrypted.contains(SyncSchema.idField), "\(type.rawValue) in \(ownSpace) must encrypt mid")
                    XCTAssertTrue(encrypted.contains(SyncSchema.formatField), "\(type.rawValue) in \(ownSpace) must encrypt fmt")
                    for field in type.spec.fields {
                        if field.kind == .asset {
                            XCTAssertFalse(encrypted.contains(field.name), "asset \(field.name) uses CKAsset, not encryptedValues")
                        } else {
                            XCTAssertTrue(encrypted.contains(field.name), "\(type.rawValue).\(field.name) in \(ownSpace) must be encrypted")
                        }
                    }
                } else {
                    XCTAssertTrue(encrypted.isEmpty, "\(type.rawValue) does not belong to \(ownSpace)")
                }
            }
        }
    }

    func testCircleWireNameEncodingAndDecoding() {
        XCTAssertEqual(SyncWireNames.recordTypeName(.circleMeta, in: .circle), "CircleMeta")
        XCTAssertNil(SyncWireNames.recordTypeName(.circleMeta, in: .shared))
        let decodedMeta = SyncWireNames.decode(recordTypeName: "CircleMeta")
        XCTAssertEqual(decodedMeta?.type, .circleMeta)
        XCTAssertEqual(decodedMeta?.space, .circle)
        XCTAssertEqual(SyncWireNames.decode(recordTypeName: "CircleMeta", in: .circle), .circleMeta)
        XCTAssertNil(SyncWireNames.decode(recordTypeName: "CircleMeta", in: .shared))

        for type in [SyncRecordType.dailyMoment, .dailyReply, .dailyReaction] {
            XCTAssertEqual(SyncWireNames.recordTypeName(type, in: .shared), type.rawValue)
            XCTAssertEqual(SyncWireNames.recordTypeName(type, in: .circle), type.rawValue)
            XCTAssertEqual(SyncWireNames.decode(recordTypeName: type.rawValue, in: .shared), type)
            XCTAssertEqual(SyncWireNames.decode(recordTypeName: type.rawValue, in: .circle), type)
        }
    }

    func testCircleCoordinatorBlocksAllForbiddenLibraryAndFaceTypes() throws {
        let folder = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let state = try SyncStateStore(folder: folder)

        let forbidden: [SyncRecord] = [
            SyncFixtures.trip("t1"),
            SyncFixtures.media("m1", trip: "t1"),
            SyncFixtures.memory("mem1", media: "m1", text: "private"),
            SyncRecord(type: .comment, id: "c1", fields: [
                "memoryID": .reference("mem1"), "text": .string("hi"),
                "authorAccountID": .string(me), "createdAt": .date(SyncFixtures.t0), "updatedAt": .date(SyncFixtures.t0)
            ]),
            SyncRecord(type: .person, id: "p1", fields: [
                "name": .string("Name"), "ownerAccountID": .string(me),
                "createdAt": .date(SyncFixtures.t0), "updatedAt": .date(SyncFixtures.t0)
            ]),
            SyncRecord(type: .faceObservation, id: "f1", fields: [
                "mediaID": .reference("m1"), "ownerAccountID": .string(me),
                "createdAt": .date(SyncFixtures.t0), "updatedAt": .date(SyncFixtures.t0)
            ])
        ]
        let local = InMemorySyncLocalStore(forbidden)
        let coordinator = SyncCoordinator(
            accounts: accounts,
            state: state,
            database: .privateDatabase,
            space: .circle,
            local: local
        )

        for record in forbidden {
            coordinator.localRecordChanged(record.key)
            XCTAssertNil(coordinator.pending.pending(record.key), "circle localRecordChanged must block \(record.key)")
        }
        coordinator.reconcile(localRecords: forbidden)
        for record in forbidden {
            XCTAssertNil(coordinator.pending.pending(record.key), "circle reconcile must block \(record.key)")
            let wire = accounts.toWire(record)
            let name = SyncRecordName.make(type: record.type, id: wire.id)
            XCTAssertNil(coordinator.fetched(wire, recordName: name, systemFields: nil))
            XCTAssertFalse(coordinator.isInZone(record.key))
        }
    }

    // MARK: - PhoneWriteRule `.circle(id:)` & `isPhoneDailyWrite`

    func testPhoneWriteRuleCircleAllowsOwnDailyWritesAndBlocksLibraryAndOthers() throws {
        let folder = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let state = try SyncStateStore(folder: folder)
        let local = InMemorySyncLocalStore()
        let coordinator = SyncCoordinator(
            accounts: accounts,
            state: state,
            database: .privateDatabase,
            space: .circle,
            local: local
        )
        let writer = PhoneSyncWriter(coordinator: coordinator, zone: .circle(id: "circle-1"))
        let rule = writer.rule

        let ownMeta = sampleCircleMeta(id: "meta-1", owner: me)
        let ownMoment = sampleDailyMoment(id: "dm-1", author: me)
        let ownReply = sampleDailyReply(id: "dr-1", momentID: "dm-1", author: me)
        let orphanReply = sampleDailyReply(id: "dr-orphan", momentID: "dm-missing", author: me)
        let ownReaction = sampleDailyReaction(momentID: "dm-1", account: me)
        let partnerMoment = sampleDailyMoment(id: "dm-partner", author: SyncFixtures.partnerAccount)
        let partnerReply = sampleDailyReply(id: "dr-partner", momentID: "dm-1", author: SyncFixtures.partnerAccount)
        let libraryPhoto = SyncFixtures.media("m1", trip: "t1")
        let libraryMemory = SyncFixtures.memory("mem1", media: "m1", text: "library")

        XCTAssertTrue(rule.isPhoneDailyWrite(ownMeta))
        XCTAssertTrue(rule.isPhoneDailyWrite(ownMoment))
        XCTAssertTrue(rule.isPhoneDailyWrite(ownReply))
        XCTAssertTrue(rule.isPhoneDailyWrite(ownReaction))
        XCTAssertFalse(rule.isPhoneDailyWrite(partnerMoment))
        XCTAssertFalse(rule.isPhoneDailyWrite(partnerReply))
        XCTAssertFalse(rule.isPhoneDailyWrite(libraryPhoto))
        XCTAssertFalse(rule.isPhoneDailyWrite(libraryMemory))

        // Before `dm-1` is in zone or queued: meta & moment allowed; reply/reaction wait for anchor.
        XCTAssertTrue(rule.maySend(ownMeta, in: coordinator))
        XCTAssertTrue(rule.maySend(ownMoment, in: coordinator))
        XCTAssertFalse(rule.maySend(ownReply, in: coordinator))
        XCTAssertFalse(rule.maySend(orphanReply, in: coordinator))
        XCTAssertFalse(rule.maySend(ownReaction, in: coordinator))
        XCTAssertFalse(rule.maySend(partnerMoment, in: coordinator))
        XCTAssertFalse(rule.maySend(libraryPhoto, in: coordinator))
        XCTAssertFalse(rule.maySend(libraryMemory, in: coordinator))

        // Saving parent and child in one pass sends both in parent-first order.
        local.write(ownMeta)
        local.write(ownMoment)
        local.write(ownReply)
        local.write(ownReaction)
        local.write(libraryPhoto)
        local.write(partnerMoment)
        writer.saved([ownMeta.key, ownMoment.key, ownReply.key, ownReaction.key, libraryPhoto.key, partnerMoment.key], deleted: [])

        XCTAssertNotNil(coordinator.pending.pending(ownMeta.key))
        XCTAssertNotNil(coordinator.pending.pending(ownMoment.key))
        XCTAssertNotNil(coordinator.pending.pending(ownReply.key))
        XCTAssertNotNil(coordinator.pending.pending(ownReaction.key))
        XCTAssertNil(coordinator.pending.pending(libraryPhoto.key))
        XCTAssertNil(coordinator.pending.pending(partnerMoment.key))

        // Phone reconcile ban stays intact: reconcile with empty local store must not delete zone records.
        state.setBase(ownMoment, recordName: SyncRecordName.make(type: .dailyMoment, id: ownMoment.id), systemFields: nil)
        coordinator.reconcile(localRecords: [])
        XCTAssertNotEqual(coordinator.pending.pending(ownMoment.key)?.operation, .delete)
    }

    func testPhoneWriteRuleSharedAllowsOwnDailyMomentWithoutMediaItemAndBlocksCircleMeta() throws {
        let folder = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let state = try SyncStateStore(folder: folder)
        let local = InMemorySyncLocalStore()
        let coordinator = SyncCoordinator(
            accounts: accounts,
            state: state,
            database: .privateDatabase,
            space: .shared,
            local: local
        )
        let rule = PhoneWriteRule(accounts: accounts, zone: .shared)

        let ownMoment = sampleDailyMoment(id: "dm-couple-1", author: me)
        let ownMeta = sampleCircleMeta(id: "meta-1", owner: me)
        let ownReply = sampleDailyReply(id: "dr-couple-1", momentID: "dm-couple-1", author: me)

        XCTAssertTrue(rule.maySend(ownMoment, in: coordinator), "phone may send new couple DailyMoment directly into .shared")
        XCTAssertFalse(rule.maySend(ownMeta, in: coordinator), "CircleMeta must never enter .shared")
        XCTAssertFalse(rule.maySend(ownReply, in: coordinator), "DailyReply requires its DailyMoment in .shared or queued")

        state.setBase(ownMoment, recordName: SyncRecordName.make(type: .dailyMoment, id: ownMoment.id), systemFields: nil)
        XCTAssertTrue(rule.maySend(ownReply, in: coordinator))
    }

    // MARK: - Helpers

    private func sampleCircleMeta(id: String, owner: String) -> SyncRecord {
        SyncRecord(type: .circleMeta, id: id, fields: [
            "name": .string("Coffee Friends"),
            "kindRaw": .string("group"),
            "iconGlyph": .string("cup.and.saucer"),
            "ownerAccountID": .string(owner),
            "memberNamesJSON": .string("{}"),
            "createdAt": .date(SyncFixtures.t0),
            "updatedAt": .date(SyncFixtures.t0)
        ])
    }

    private func sampleDailyMoment(id: String, author: String) -> SyncRecord {
        SyncRecord(type: .dailyMoment, id: id, fields: [
            "authorAccountID": .string(author),
            "authorDisplayName": .string("Me"),
            "captureDate": .date(SyncFixtures.t0),
            "createdAt": .date(SyncFixtures.t0),
            "updatedAt": .date(SyncFixtures.t0),
            "mediaKindRaw": .string("photo"),
            "placeName": .string("Synthetic Roastery"),
            "remarkText": .string("Morning coffee")
        ])
    }

    private func sampleDailyReply(id: String, momentID: String, author: String) -> SyncRecord {
        SyncRecord(type: .dailyReply, id: id, fields: [
            "dailyMomentID": .reference(momentID),
            "authorAccountID": .string(author),
            "authorDisplayName": .string("Me"),
            "text": .string("Looks great"),
            "createdAt": .date(SyncFixtures.t0),
            "updatedAt": .date(SyncFixtures.t0)
        ])
    }

    private func sampleDailyReaction(momentID: String, account: String) -> SyncRecord {
        SyncRecord(type: .dailyReaction, id: "\(momentID):\(account)", fields: [
            "dailyMomentID": .reference(momentID),
            "accountID": .string(account),
            "isLiked": .bool(true),
            "changedAt": .date(SyncFixtures.t0)
        ])
    }

    private func sampleDailyRecords() -> [SyncRecord] {
        [
            sampleCircleMeta(id: "meta-1", owner: me),
            sampleDailyMoment(id: "dm-1", author: me),
            sampleDailyReply(id: "dr-1", momentID: "dm-1", author: me),
            sampleDailyReaction(momentID: "dm-1", account: me)
        ]
    }
}
