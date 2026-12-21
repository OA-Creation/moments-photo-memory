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

    // MARK: - PhoneWriteRule `.circle(id:belongs:)` & cross-zone isolation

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

        let ownMeta = sampleCircleMeta(id: "circle-1", owner: me)
        let ownMoment = sampleDailyMoment(id: "dm-1", author: me)
        let ownReply = sampleDailyReply(id: "dr-1", momentID: "dm-1", author: me)
        let orphanReply = sampleDailyReply(id: "dr-orphan", momentID: "dm-missing", author: me)
        let ownReaction = sampleDailyReaction(momentID: "dm-1", account: me)
        let partnerMoment = sampleDailyMoment(id: "dm-partner", author: SyncFixtures.partnerAccount)
        let partnerReply = sampleDailyReply(id: "dr-partner", momentID: "dm-1", author: SyncFixtures.partnerAccount)
        let libraryPhoto = SyncFixtures.media("m1", trip: "t1")
        let libraryMemory = SyncFixtures.memory("mem1", media: "m1", text: "library")

        let circle1Keys: Set<SyncRecordKey> = [
            ownMeta.key, ownMoment.key, ownReply.key, orphanReply.key, ownReaction.key, partnerMoment.key, partnerReply.key
        ]
        let writer = PhoneSyncWriter(
            coordinator: coordinator,
            zone: .circle(id: "circle-1", belongs: { circle1Keys.contains($0.key) })
        )
        let rule = writer.rule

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

        let ownMoment = sampleDailyMoment(id: "dm-couple-1", author: me)
        let ownMeta = sampleCircleMeta(id: "circle-1", owner: me)
        let ownReply = sampleDailyReply(id: "dr-couple-1", momentID: "dm-couple-1", author: me)
        let ownReaction = sampleDailyReaction(momentID: "dm-couple-1", account: me)
        let coupleKeys: Set<SyncRecordKey> = [ownMoment.key, ownReply.key, ownReaction.key]

        // Fail-closed by default when `sharedDailyBelongs` is omitted (for DailyMoment, DailyReply, and DailyReaction).
        let failClosedRule = PhoneWriteRule(accounts: accounts, zone: .shared)
        XCTAssertFalse(failClosedRule.maySend(ownMoment, in: coordinator), ".shared must fail closed for DailyMoment without membership predicate")

        let rule = PhoneWriteRule(
            accounts: accounts,
            zone: .shared,
            sharedDailyBelongs: { coupleKeys.contains($0.key) }
        )

        XCTAssertTrue(rule.maySend(ownMoment, in: coordinator), "phone may send new couple DailyMoment directly into .shared")
        XCTAssertFalse(rule.maySend(ownMeta, in: coordinator), "CircleMeta must never enter .shared")
        XCTAssertFalse(rule.maySend(ownReply, in: coordinator), "DailyReply requires its DailyMoment in .shared or queued")

        state.setBase(ownMoment, recordName: SyncRecordName.make(type: .dailyMoment, id: ownMoment.id), systemFields: nil)
        XCTAssertTrue(rule.maySend(ownReply, in: coordinator))
        XCTAssertTrue(rule.maySend(ownReaction, in: coordinator))
        XCTAssertFalse(failClosedRule.maySend(ownReply, in: coordinator), ".shared must fail closed for DailyReply without membership predicate")
        XCTAssertFalse(failClosedRule.maySend(ownReaction, in: coordinator), ".shared must fail closed for DailyReaction without membership predicate")
    }

    func testPhoneWriteRuleCrossZoneIsolationPreventsCoupleAndCircleLeakage() throws {
        let folder = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let circleAMeta = sampleCircleMeta(id: "circle-A", owner: me)
        let circleAMoment = sampleDailyMoment(id: "dm-A", author: me)
        let circleAReply = sampleDailyReply(id: "dr-A", momentID: "dm-A", author: me)
        let circleAReaction = sampleDailyReaction(momentID: "dm-A", account: me)

        let circleBMeta = sampleCircleMeta(id: "circle-B", owner: me)
        let circleBMoment = sampleDailyMoment(id: "dm-B", author: me)

        let coupleMoment = sampleDailyMoment(id: "dm-couple", author: me)
        let coupleReply = sampleDailyReply(id: "dr-couple", momentID: "dm-couple", author: me)
        let coupleReaction = sampleDailyReaction(momentID: "dm-couple", account: me)

        let circleAKeys: Set<SyncRecordKey> = [circleAMeta.key, circleAMoment.key, circleAReply.key, circleAReaction.key]
        let circleBKeys: Set<SyncRecordKey> = [circleBMeta.key, circleBMoment.key]
        let coupleKeys: Set<SyncRecordKey> = [coupleMoment.key, coupleReply.key, coupleReaction.key]

        let sharedState = try SyncStateStore(folder: folder.appendingPathComponent("shared"))
        let sharedCoord = SyncCoordinator(accounts: accounts, state: sharedState, database: .privateDatabase, space: .shared, local: InMemorySyncLocalStore())
        sharedState.setBase(coupleMoment, recordName: SyncRecordName.make(type: .dailyMoment, id: coupleMoment.id), systemFields: nil)
        let sharedRule = PhoneWriteRule(accounts: accounts, zone: .shared, sharedDailyBelongs: { coupleKeys.contains($0.key) })

        let circleAState = try SyncStateStore(folder: folder.appendingPathComponent("circle-A"))
        let circleACoord = SyncCoordinator(accounts: accounts, state: circleAState, database: .privateDatabase, space: .circle, local: InMemorySyncLocalStore())
        circleAState.setBase(circleAMoment, recordName: SyncRecordName.make(type: .dailyMoment, id: circleAMoment.id), systemFields: nil)
        let circleARule = PhoneWriteRule(accounts: accounts, zone: .circle(id: "circle-A", belongs: { circleAKeys.contains($0.key) }))

        let circleBState = try SyncStateStore(folder: folder.appendingPathComponent("circle-B"))
        let circleBCoord = SyncCoordinator(accounts: accounts, state: circleBState, database: .privateDatabase, space: .circle, local: InMemorySyncLocalStore())
        circleBState.setBase(circleBMoment, recordName: SyncRecordName.make(type: .dailyMoment, id: circleBMoment.id), systemFields: nil)
        let circleBRule = PhoneWriteRule(accounts: accounts, zone: .circle(id: "circle-B", belongs: { circleBKeys.contains($0.key) }))

        // 1. Circle-A records must never leak into Circle-B or .shared.
        for record in [circleAMeta, circleAMoment, circleAReply, circleAReaction] {
            XCTAssertFalse(circleBRule.maySend(record, in: circleBCoord), "\(record.key) from circle-A must be blocked in circle-B")
            XCTAssertFalse(sharedRule.maySend(record, in: sharedCoord), "\(record.key) from circle-A must be blocked in .shared")
        }

        // 2. Couple records must never leak into Circle-A or Circle-B.
        for record in [coupleMoment, coupleReply, coupleReaction] {
            XCTAssertFalse(circleARule.maySend(record, in: circleACoord), "couple \(record.key) must be blocked in circle-A")
            XCTAssertFalse(circleBRule.maySend(record, in: circleBCoord), "couple \(record.key) must be blocked in circle-B")
        }

        // 3. Hard circleID guard on CircleMeta: mismatched ID is rejected even if `belongs` returns true.
        let permissiveCircleARule = PhoneWriteRule(accounts: accounts, zone: .circle(id: "circle-A", belongs: { _ in true }))
        XCTAssertTrue(permissiveCircleARule.maySend(circleAMeta, in: circleACoord))
        XCTAssertFalse(permissiveCircleARule.maySend(circleBMeta, in: circleACoord), "CircleMeta with mismatched ID must always be rejected")
    }

    // MARK: - SharingScopeResolver & SyncCoordinator Mac `.selectedTrips` daily safety

    func testSharingScopeSelectedTripsIncludesCoupleDailyAndExcludesFriendCircles() {
        let trip = SyncFixtures.trip("t1")
        let coupleMoment = sampleDailyMoment(id: "dm-couple", author: me)
        let coupleReply = sampleDailyReply(id: "dr-couple", momentID: "dm-couple", author: SyncFixtures.partnerAccount)
        let coupleReaction = sampleDailyReaction(momentID: "dm-couple", account: me)
        let friendMoment = sampleDailyMoment(id: "dm-friend", author: me)
        let friendReply = sampleDailyReply(id: "dr-friend", momentID: "dm-friend", author: me)
        let friendReaction = sampleDailyReaction(momentID: "dm-friend", account: me)
        let circleMeta = sampleCircleMeta(id: "circle-A", owner: me)
        let allRecords = [trip, coupleMoment, coupleReply, coupleReaction, friendMoment, friendReply, friendReaction, circleMeta]

        // Default (no sharedDailyMomentIDs) fails closed so friend circles are never swept into .shared.
        let defaultIncluded = SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: allRecords)
        XCTAssertEqual(defaultIncluded, [trip.key])

        // With explicit couple allowlist, couple daily 3 types are included while friend-circle records stay excluded.
        let included = SharingScopeResolver.includedKeys(
            scope: .selectedTrips(["t1"]),
            records: allRecords,
            sharedDailyMomentIDs: ["dm-couple"]
        )
        XCTAssertTrue(included.contains(trip.key))
        XCTAssertTrue(included.contains(coupleMoment.key))
        XCTAssertTrue(included.contains(coupleReply.key))
        XCTAssertTrue(included.contains(coupleReaction.key))
        XCTAssertFalse(included.contains(friendMoment.key))
        XCTAssertFalse(included.contains(friendReply.key))
        XCTAssertFalse(included.contains(friendReaction.key))
        XCTAssertFalse(included.contains(circleMeta.key))

        // `.selectedTrips([])` (zero shared trips) still preserves couple daily records and excludes friend circles.
        let zeroTripsIncluded = SharingScopeResolver.includedKeys(
            scope: .selectedTrips([]),
            records: allRecords,
            sharedDailyMomentIDs: ["dm-couple"]
        )
        XCTAssertEqual(zeroTripsIncluded, [coupleMoment.key, coupleReply.key, coupleReaction.key])

        // `.wholeLibrary` also respects `sharedDailyMomentIDs` so friend-circle daily records never leak.
        let wholeIncluded = SharingScopeResolver.includedKeys(
            scope: .wholeLibrary,
            records: allRecords,
            sharedDailyMomentIDs: ["dm-couple"]
        )
        XCTAssertTrue(wholeIncluded.contains(coupleMoment.key))
        XCTAssertFalse(wholeIncluded.contains(friendMoment.key))
    }

    func testMacSelectedTripsUpdateSharedKeysPreservesCoupleDailyAndJoinSharedSetQueuesNewDaily() throws {
        let folder = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let trip = SyncFixtures.trip("t1")
        let ownerMoment = sampleDailyMoment(id: "dm-couple-owner", author: me)
        let ownerReply = sampleDailyReply(id: "dr-couple-owner", momentID: "dm-couple-owner", author: me)
        let ownerReaction = sampleDailyReaction(momentID: "dm-couple-owner", account: me)
        let partnerMoment = sampleDailyMoment(id: "dm-couple-partner", author: SyncFixtures.partnerAccount)
        let partnerReply = sampleDailyReply(id: "dr-couple-partner", momentID: "dm-couple-partner", author: SyncFixtures.partnerAccount)

        let baseRecords = [trip, ownerMoment, ownerReply, ownerReaction, partnerMoment, partnerReply]
        let coupleIDs: Set<String> = ["dm-couple-owner", "dm-couple-partner"]

        // 1. Owner Mac (`.privateDatabase`): updateSharedKeys(.selectedTrips) must never enqueue deletes for couple daily records.
        let ownerState = try SyncStateStore(folder: folder.appendingPathComponent("owner"))
        let ownerLocal = InMemorySyncLocalStore(baseRecords)
        let ownerCoord = SyncCoordinator(accounts: accounts, state: ownerState, database: .privateDatabase, space: .shared, local: ownerLocal)
        for rec in baseRecords {
            ownerState.setBase(rec, recordName: SyncRecordName.make(type: rec.type, id: rec.id), systemFields: nil)
        }
        let ownerScopeKeys = SharingScopeResolver.includedKeys(
            scope: .selectedTrips(["t1"]),
            records: baseRecords,
            sharedDailyMomentIDs: coupleIDs
        )
        ownerCoord.updateSharedKeys(ownerScopeKeys)
        for rec in [ownerMoment, ownerReply, ownerReaction, partnerMoment, partnerReply] {
            XCTAssertNotEqual(ownerCoord.pending.pending(rec.key)?.operation, .delete, "owner Mac must not delete \(rec.key)")
        }

        // 2. Partner Mac (`.sharedDatabase`, zoneIsComplete = true): updateSharedKeys(.selectedTrips) must never delete partner's own daily records.
        let partnerAccounts = SyncAccountMap(currentAccountID: SyncFixtures.partnerAccount, partnerAccountID: SyncFixtures.ownerAccount)
        let partnerOwnMoment = sampleDailyMoment(id: "dm-couple-partner", author: me)
        let partnerOwnReply = sampleDailyReply(id: "dr-couple-partner", momentID: "dm-couple-partner", author: me)
        let partnerOwnReaction = sampleDailyReaction(momentID: "dm-couple-partner", account: me)
        let partnerRecords = [trip, partnerOwnMoment, partnerOwnReply, partnerOwnReaction]

        let partnerState = try SyncStateStore(folder: folder.appendingPathComponent("partner"))
        let partnerLocal = InMemorySyncLocalStore(partnerRecords)
        let partnerCoord = SyncCoordinator(accounts: partnerAccounts, state: partnerState, database: .sharedDatabase, space: .shared, local: partnerLocal)
        partnerCoord.zoneIsComplete = true
        for rec in partnerRecords {
            partnerState.setBase(rec, recordName: SyncRecordName.make(type: rec.type, id: rec.id), systemFields: nil)
        }
        let partnerScopeKeys = SharingScopeResolver.includedKeys(
            scope: .selectedTrips(["t1"]),
            records: partnerRecords,
            sharedDailyMomentIDs: coupleIDs
        )
        partnerCoord.updateSharedKeys(partnerScopeKeys)
        for rec in [partnerOwnMoment, partnerOwnReply, partnerOwnReaction] {
            XCTAssertNotEqual(partnerCoord.pending.pending(rec.key)?.operation, .delete, "partner Mac must not delete \(rec.key)")
        }

        // 3. `joinSharedSet` on Mac: fail-closed when `dailyBelongsToZone` is nil; queues couple DailyMoment (and its reply) when predicate accepts; blocks friend-circle DailyMoment.
        let newCoupleMoment = sampleDailyMoment(id: "dm-mac-couple-new", author: me)
        let newCoupleReply = sampleDailyReply(id: "dr-mac-couple-new", momentID: "dm-mac-couple-new", author: me)
        let newFriendMoment = sampleDailyMoment(id: "dm-mac-friend-new", author: me)
        ownerLocal.write(newCoupleMoment)
        ownerLocal.write(newCoupleReply)
        ownerLocal.write(newFriendMoment)

        // With nil predicate, standalone DailyMoment does not slip into sharedKeys.
        ownerCoord.localRecordChanged(newFriendMoment.key)
        XCTAssertNil(ownerCoord.pending.pending(newFriendMoment.key))

        // With membership predicate installed, couple DailyMoment and its reply join sharedKeys and enqueue saves; friend-circle stays blocked.
        ownerCoord.dailyBelongsToZone = { ($0.string("dailyMomentID") ?? $0.id) == "dm-mac-couple-new" }
        ownerCoord.localRecordChanged(newCoupleMoment.key)
        ownerCoord.localRecordChanged(newCoupleReply.key)
        ownerCoord.localRecordChanged(newFriendMoment.key)

        XCTAssertEqual(ownerCoord.pending.pending(newCoupleMoment.key)?.operation, .save)
        XCTAssertEqual(ownerCoord.pending.pending(newCoupleReply.key)?.operation, .save)
        XCTAssertNil(ownerCoord.pending.pending(newFriendMoment.key))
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
