import Foundation
import XCTest
@testable import MomentsCore

/// Tests for V13-3 vertical slice 1 (`MemoryStamp`, `TimeCapsule`,
/// `moments.capsule.openedIDs`, and `PhoneWriteRule.isPhoneCoupleRitualWrite`).
final class CoupleRitualSyncSlice1Tests: XCTestCase {
    private let owner = SyncFixtures.ownerAccount
    private let partner = SyncFixtures.partnerAccount
    private var ownerAccounts: SyncAccountMap { SyncAccountMap(currentAccountID: owner, partnerAccountID: partner) }
    private var partnerAccounts: SyncAccountMap { SyncAccountMap(currentAccountID: partner, partnerAccountID: owner) }

    private func memoryStamp(
        memoryID: String,
        accountID: String = SyncAccountMap.localAlias,
        kind: String? = "love",
        at seconds: Double = 10
    ) -> SyncRecord {
        var fields: [String: SyncValue] = [
            "memoryID": .reference(memoryID),
            "accountID": .string(accountID),
            "changedAt": .date(SyncFixtures.at(seconds)),
        ]
        if let kind { fields["stampKindRaw"] = .string(kind) }
        return SyncRecord(type: .memoryStamp, id: "\(memoryID):\(accountID)", fields: fields)
    }

    private func timeCapsule(
        id: String,
        mediaID: String? = nil,
        tripID: String? = nil,
        author: String = SyncAccountMap.localAlias,
        text: String = "Synthetic future note",
        unlockDayKey: String = "2027-12-17",
        at seconds: Double = 20
    ) -> SyncRecord {
        var fields: [String: SyncValue] = [
            "authorAccountID": .string(author),
            "text": .string(text),
            "unlockDayKey": .string(unlockDayKey),
            "sealedAt": .date(SyncFixtures.at(seconds)),
            "createdAt": .date(SyncFixtures.at(seconds)),
            "updatedAt": .date(SyncFixtures.at(seconds)),
        ]
        if let mediaID { fields["mediaID"] = .reference(mediaID) }
        if let tripID { fields["tripID"] = .reference(tripID) }
        return SyncRecord(type: .timeCapsule, id: id, fields: fields)
    }

    // MARK: - Privacy Isolation & SharingScopeResolver

    func testUnsharedPhotoTimeCapsuleStaysOutOfSharedAndStaysInOwn() {
        let sharedTrip = SyncFixtures.trip("t-shared", name: "Shared Trip")
        let privateTrip = SyncFixtures.trip("t-private", name: "Private Trip")
        let sharedMedia = SyncFixtures.media("m-shared", trip: "t-shared")
        let privateMedia = SyncFixtures.media("m-private", trip: "t-private")
        let sharedMem = SyncFixtures.memory("mem-shared", media: "m-shared", text: "Shared memory")
        let privateMem = SyncFixtures.memory("mem-private", media: "m-private", text: "Private memory")

        let stampShared = memoryStamp(memoryID: "mem-shared")
        let stampPrivate = memoryStamp(memoryID: "mem-private")
        let capsuleStandalone = timeCapsule(id: "cap-standalone", mediaID: nil)
        let capsuleSharedPhoto = timeCapsule(id: "cap-shared-photo", mediaID: "m-shared")
        let capsulePrivatePhoto = timeCapsule(id: "cap-private-photo", mediaID: "m-private")

        let all = [
            sharedTrip, privateTrip, sharedMedia, privateMedia, sharedMem, privateMem,
            stampShared, stampPrivate, capsuleStandalone, capsuleSharedPhoto, capsulePrivatePhoto,
        ]

        // Flag OFF -> zero couple ritual records in `.shared` or `.own`.
        let sharedOff = SharingScopeResolver.includedKeys(scope: .selectedTrips(["t-shared"]), records: all, coupleRitualsEnabled: false)
        XCTAssertFalse(sharedOff.contains(stampShared.key))
        XCTAssertFalse(sharedOff.contains(capsuleStandalone.key))
        XCTAssertFalse(sharedOff.contains(capsuleSharedPhoto.key))
        XCTAssertFalse(sharedOff.contains(capsulePrivatePhoto.key))

        let wholeOff = SharingScopeResolver.includedKeys(scope: .wholeLibrary, records: all, coupleRitualsEnabled: false)
        XCTAssertFalse(wholeOff.contains(stampShared.key))
        XCTAssertFalse(wholeOff.contains(capsuleStandalone.key))

        let ownOff = OwnZoneScope(accounts: ownerAccounts, coupleRitualsEnabled: false).includedKeys(records: all)
        XCTAssertFalse(ownOff.contains(stampShared.key))
        XCTAssertFalse(ownOff.contains(capsuleStandalone.key))
        XCTAssertFalse(ownOff.contains(capsulePrivatePhoto.key))

        // Flag ON -> shared photo capsule & standalone capsule enter `.shared`;
        // unshared photo capsule NEVER enters `.shared`, but DOES enter `.own`.
        let sharedOn = SharingScopeResolver.includedKeys(scope: .selectedTrips(["t-shared"]), records: all, coupleRitualsEnabled: true)
        XCTAssertTrue(sharedOn.contains(stampShared.key))
        XCTAssertFalse(sharedOn.contains(stampPrivate.key))
        XCTAssertTrue(sharedOn.contains(capsuleStandalone.key))
        XCTAssertTrue(sharedOn.contains(capsuleSharedPhoto.key))
        XCTAssertFalse(sharedOn.contains(capsulePrivatePhoto.key), "private-photo capsule must never leak into .shared")

        // Even with zero shared trips, standalone couple capsule still enters `.shared`.
        let emptyTripsOn = SharingScopeResolver.includedKeys(scope: .selectedTrips([]), records: all, coupleRitualsEnabled: true)
        XCTAssertTrue(emptyTripsOn.contains(capsuleStandalone.key))
        XCTAssertFalse(emptyTripsOn.contains(capsuleSharedPhoto.key))
        XCTAssertFalse(emptyTripsOn.contains(capsulePrivatePhoto.key))
        XCTAssertFalse(emptyTripsOn.contains(stampShared.key))

        // Own zone includes owner's own capsules (including private-photo capsule) and own stamp on own memory.
        let ownOn = OwnZoneScope(accounts: ownerAccounts, coupleRitualsEnabled: true).includedKeys(records: all)
        XCTAssertTrue(ownOn.contains(stampShared.key))
        XCTAssertTrue(ownOn.contains(stampPrivate.key))
        XCTAssertTrue(ownOn.contains(capsuleStandalone.key))
        XCTAssertTrue(ownOn.contains(capsuleSharedPhoto.key))
        XCTAssertTrue(ownOn.contains(capsulePrivatePhoto.key))

        // Partner's stamp/capsule and own stamp on partner's memory stay out of owner's `.own`.
        var partnerMem = SyncFixtures.memory("mem-partner", media: "m-shared", text: "Partner words")
        partnerMem["authorAccountID"] = .string(partner)
        let ownStampOnPartnerMem = memoryStamp(memoryID: "mem-partner", accountID: SyncAccountMap.localAlias)
        let partnerCapsule = timeCapsule(id: "cap-partner", author: partner)
        let ownWithPartner = OwnZoneScope(accounts: ownerAccounts, coupleRitualsEnabled: true)
            .includedKeys(records: all + [partnerMem, ownStampOnPartnerMem, partnerCapsule])
        XCTAssertFalse(ownWithPartner.contains(ownStampOnPartnerMem.key))
        XCTAssertFalse(ownWithPartner.contains(partnerCapsule.key))
    }

    // MARK: - Monotonic Union for moments.capsule.openedIDs & No Revision Leak on TimeCapsule

    func testCapsuleOpenedIDsMonotonicUnionAndTimeCapsuleNeverCreatesRevision() {
        let base = SyncRecord(type: .peopleGroup, id: SyncMerger.capsuleOpenedIDsRecordID, fields: [
            "name": .string(SyncMerger.capsuleOpenedIDsDecisionKey),
            "memberPersonIDs": .string(#"["cap-0"]"#),
            "sortOrder": .int(-1),
            "ownerAccountID": .string(owner),
            "updatedAt": .date(SyncFixtures.at(10)),
        ])
        var local = base
        local["memberPersonIDs"] = .string(#"["cap-0","cap-mac"]"#)
        local["updatedAt"] = .date(SyncFixtures.at(20))

        var server = base
        server["memberPersonIDs"] = .string(#"["cap-0","cap-iphone"]"#)
        server["updatedAt"] = .date(SyncFixtures.at(25))

        let merged = SyncMerger.merge(base: base, local: local, server: server)
        XCTAssertEqual(merged.merged.string("memberPersonIDs"), #"["cap-0","cap-iphone","cap-mac"]"#)
        XCTAssertTrue(merged.needsUpload)

        // TimeCapsule.text explicitly disables `isAuthoredText` so concurrent edits never emit MemoryRevision.
        XCTAssertEqual(SyncRecordType.timeCapsule.spec.field("text")?.isAuthoredText, false)
        let capBase = timeCapsule(id: "cap-conflict", text: "Draft 1", at: 10)
        let capLocal = timeCapsule(id: "cap-conflict", text: "Draft 2 local", at: 20)
        let capServer = timeCapsule(id: "cap-conflict", text: "Draft 2 server", at: 25)
        let capMerge = SyncMerger.merge(base: capBase, local: capLocal, server: capServer)
        XCTAssertTrue(capMerge.keptRevisions.isEmpty, "sealed capsule text must never leak into MemoryRevision")

        // Soft-clear on MemoryStamp (`stampKindRaw == nil`) clears cleanly when newer.
        let stampBase = memoryStamp(memoryID: "mem-1", kind: "love", at: 10)
        let stampCleared = memoryStamp(memoryID: "mem-1", kind: nil, at: 20)
        let stampMerge = SyncMerger.merge(base: stampBase, local: stampCleared, server: stampBase)
        XCTAssertNil(stampMerge.merged.string("stampKindRaw"))
        XCTAssertTrue(stampMerge.needsUpload)
    }

    // MARK: - PhoneWriteRule.isPhoneCoupleRitualWrite & Flag-Off Zero Outbound

    func testPhoneWriteRuleAllowsOwnCoupleRitualsOnlyWhenFlagEnabledAndProtectsPrivatePhotos() throws {
        let server = InMemorySyncServer()
        let mac = try SimulatedDevice(
            account: owner,
            partner: partner,
            server: server,
            database: .privateDatabase,
            records: [
                SyncFixtures.trip("t1", name: "Shared Trip"),
                SyncFixtures.media("m1", trip: "t1"),
                SyncFixtures.memory("mem1", media: "m1", text: "Shared memory"),
            ]
        )
        mac.coordinator.updateSharedKeys(
            SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: Array(mac.local.records.values), coupleRitualsEnabled: true)
        )
        mac.driver.send()

        // Phone with flag OFF: zero couple-ritual writes allowed.
        let phoneOffState = try SyncStateStore(folder: SyncFixtures.temporaryFolder())
        defer { try? FileManager.default.removeItem(at: phoneOffState.folder) }
        let phoneOffLocal = InMemorySyncLocalStore()
        let phoneOffCoord = SyncCoordinator(accounts: ownerAccounts, state: phoneOffState, database: .privateDatabase, space: .shared, local: phoneOffLocal)
        let phoneOffDriver = InMemorySyncDriver(coordinator: phoneOffCoord, server: server)
        phoneOffDriver.fetch()
        let phoneOffWriter = PhoneSyncWriter(coordinator: phoneOffCoord, zone: .shared, coupleRitualsEnabled: false)

        let ownStamp = memoryStamp(memoryID: "mem1")
        let standaloneCap = timeCapsule(id: "cap-phone-standalone", mediaID: nil)
        let sharedPhotoCap = timeCapsule(id: "cap-phone-shared", mediaID: "m1")
        let privatePhotoCap = timeCapsule(id: "cap-phone-private", mediaID: "m-unshared")
        let partnerStamp = memoryStamp(memoryID: "mem1", accountID: partner)
        let partnerCap = timeCapsule(id: "cap-partner", author: partner)
        let forbiddenTrip = SyncFixtures.trip("t-new-from-phone", name: "Forbidden")

        XCTAssertFalse(PhoneWriteRule.isPhoneCoupleRitualWrite(ownStamp, accounts: ownerAccounts, coupleRitualsEnabled: false))
        XCTAssertFalse(PhoneWriteRule.isPhoneCoupleRitualWrite(standaloneCap, accounts: ownerAccounts, coupleRitualsEnabled: false))
        XCTAssertTrue(PhoneWriteRule.isPhoneCoupleRitualWrite(ownStamp, accounts: ownerAccounts, coupleRitualsEnabled: true))
        XCTAssertTrue(PhoneWriteRule.isPhoneCoupleRitualWrite(standaloneCap, accounts: ownerAccounts, coupleRitualsEnabled: true))
        XCTAssertFalse(PhoneWriteRule.isPhoneCoupleRitualWrite(partnerStamp, accounts: ownerAccounts, coupleRitualsEnabled: true))
        XCTAssertFalse(PhoneWriteRule.isPhoneCoupleRitualWrite(partnerCap, accounts: ownerAccounts, coupleRitualsEnabled: true))
        XCTAssertFalse(PhoneWriteRule.isPhoneCoupleRitualWrite(forbiddenTrip, accounts: ownerAccounts, coupleRitualsEnabled: true))

        for r in [ownStamp, standaloneCap, sharedPhotoCap, privatePhotoCap] { phoneOffLocal.write(r) }
        phoneOffWriter.saved([ownStamp.key, standaloneCap.key, sharedPhotoCap.key, privatePhotoCap.key], deleted: [])
        phoneOffWriter.catchUp(localRecords: Array(phoneOffLocal.records.values))
        XCTAssertTrue(phoneOffCoord.pending.isEmpty, "flag-off phone must send zero couple ritual records")

        // Phone with flag ON: allows own stamp on shared memory, standalone capsule, and shared-photo capsule;
        // blocks private-photo capsule, partner records, and Trip/MediaItem.
        let phoneOnState = try SyncStateStore(folder: SyncFixtures.temporaryFolder())
        defer { try? FileManager.default.removeItem(at: phoneOnState.folder) }
        let phoneOnLocal = InMemorySyncLocalStore()
        let phoneOnCoord = SyncCoordinator(accounts: ownerAccounts, state: phoneOnState, database: .privateDatabase, space: .shared, local: phoneOnLocal)
        let phoneOnDriver = InMemorySyncDriver(coordinator: phoneOnCoord, server: server)
        phoneOnDriver.fetch()
        let phoneOnWriter = PhoneSyncWriter(coordinator: phoneOnCoord, zone: .shared, coupleRitualsEnabled: true)

        for r in [ownStamp, standaloneCap, sharedPhotoCap, privatePhotoCap, partnerStamp, partnerCap, forbiddenTrip] {
            phoneOnLocal.write(r)
        }
        phoneOnWriter.saved(
            [ownStamp.key, standaloneCap.key, sharedPhotoCap.key, privatePhotoCap.key, partnerStamp.key, partnerCap.key, forbiddenTrip.key],
            deleted: []
        )
        let queued = Set(phoneOnCoord.pending.keys(for: .save))
        XCTAssertEqual(queued, [ownStamp.key, standaloneCap.key, sharedPhotoCap.key])
        XCTAssertFalse(queued.contains(privatePhotoCap.key), "phone must never leak unshared-photo capsule to .shared")
        XCTAssertFalse(queued.contains(partnerStamp.key))
        XCTAssertFalse(queued.contains(partnerCap.key))
        XCTAssertFalse(queued.contains(forbiddenTrip.key))

        // Phone reconcile ban still holds.
        phoneOnCoord.reconcile(localRecords: [])
        XCTAssertTrue(phoneOnCoord.pending.keys(for: .delete).isEmpty)
    }

    // MARK: - 1.0.2 Compatibility & ignoresKey Helper

    func testUnknownTypeSilentSkipAndCoupleRitualKeyGate() {
        // Older 1.0.2 clients reject unknown type names cleanly via `SyncWireNames.decode`.
        XCTAssertNil(SyncWireNames.decode(recordTypeName: "FutureUnknownRitual", in: .shared))
        XCTAssertNil(SyncWireNames.decode(recordTypeName: "OwnFutureUnknownRitual", in: .own))
        // Couple rituals never decode in `.circle`.
        XCTAssertNil(SyncWireNames.decode(recordTypeName: "MemoryStamp", in: .circle))
        XCTAssertNil(SyncWireNames.decode(recordTypeName: "TimeCapsule", in: .circle))
        XCTAssertNil(SyncWireNames.decode(recordTypeName: "OwnMemoryStamp", in: .circle))
        XCTAssertNil(SyncWireNames.decode(recordTypeName: "OwnTimeCapsule", in: .circle))

        // `SyncCoordinator.isCoupleRitualKey` catches both record types and `moments.capsule.openedIDs`.
        XCTAssertTrue(SyncCoordinator.isCoupleRitualKey(SyncRecordKey(.memoryStamp, "mem1:local-me")))
        XCTAssertTrue(SyncCoordinator.isCoupleRitualKey(SyncRecordKey(.timeCapsule, "cap-1")))
        XCTAssertTrue(SyncCoordinator.isCoupleRitualKey(SyncRecordKey(.peopleGroup, SyncMerger.capsuleOpenedIDsRecordID)))
        XCTAssertFalse(SyncCoordinator.isCoupleRitualKey(SyncRecordKey(.peopleGroup, "moments.decision:moments.recent.readActivityIDs")))
        XCTAssertFalse(SyncCoordinator.isCoupleRitualKey(SyncRecordKey(.memory, "mem1")))
    }

    func testSyncCoordinatorFailsClosedByDefaultAndSyncsCoupleRitualsWhenEnabled() throws {
        let server = InMemorySyncServer()
        let stamp = memoryStamp(memoryID: "mem1")
        let standaloneCap = timeCapsule(id: "cap-standalone", mediaID: nil)
        let sharedPhotoCap = timeCapsule(id: "cap-shared-photo", mediaID: "m1")
        let privatePhotoCap = timeCapsule(id: "cap-private-photo", mediaID: "m-private")
        let records = [
            SyncFixtures.trip("t1", name: "Shared Trip"),
            SyncFixtures.media("m1", trip: "t1"),
            SyncFixtures.memory("mem1", media: "m1", text: "Shared memory"),
            SyncFixtures.trip("t-private", name: "Private Trip"),
            SyncFixtures.media("m-private", trip: "t-private"),
            stamp, standaloneCap, sharedPhotoCap, privatePhotoCap,
        ]

        // Default `coupleRitualsEnabled` is false: reconcile never queues couple-ritual records.
        let macOff = try SimulatedDevice(account: owner, partner: partner, server: server, database: .privateDatabase, records: records)
        macOff.coordinator.updateSharedKeys(
            SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: records, coupleRitualsEnabled: false)
        )
        macOff.driver.send()
        macOff.coordinator.reconcile(localRecords: records)
        XCTAssertTrue(macOff.coordinator.pending.isEmpty, "flag-off coordinator must never auto-enqueue couple rituals on reconcile")

        // When enabled on both ends, shared stamp, standalone capsule, and shared-photo capsule sync;
        // private-photo capsule still never leaks into `.shared`.
        let partnerOff = try SimulatedDevice(account: partner, partner: owner, server: server, database: .sharedDatabase)
        let partnerOn = try SimulatedDevice(account: partner, partner: owner, server: server, database: .sharedDatabase)
        macOff.coordinator.coupleRitualsEnabled = { true }
        partnerOn.coordinator.coupleRitualsEnabled = { true }
        macOff.coordinator.updateSharedKeys(
            SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: records, coupleRitualsEnabled: true)
        )
        macOff.driver.send()

        let expectedPartnerStampKey = SyncRecordKey(.memoryStamp, "mem1:\(owner)")
        partnerOff.driver.fetch()
        XCTAssertNil(partnerOff.local.record(for: expectedPartnerStampKey), "flag-off receiver ignores couple rituals")
        XCTAssertNil(partnerOff.local.record(for: standaloneCap.key))

        partnerOn.driver.fetch()
        XCTAssertNotNil(partnerOn.local.record(for: expectedPartnerStampKey))
        XCTAssertNotNil(partnerOn.local.record(for: standaloneCap.key))
        XCTAssertNotNil(partnerOn.local.record(for: sharedPhotoCap.key))
        XCTAssertNil(partnerOn.local.record(for: privatePhotoCap.key), "private-photo capsule must never reach partner")
    }
}
