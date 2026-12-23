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
        let capsuleStandalone = timeCapsule(id: "cap-standalone", mediaID: nil, tripID: "t-private")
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
        XCTAssertFalse(sharedOn.contains(privateTrip.key), "a letter about a private chapter must not pull the chapter into .shared")
        XCTAssertFalse(sharedOn.contains(privateMedia.key))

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

    // MARK: - Review PR #714 Must-Fix #1: openedIDs fails closed in OwnZoneScope & PhoneWriteRule

    func testCapsuleOpenedIDsFailsClosedInOwnZoneScopeAndPhoneWriteRuleWhenFlagOff() throws {
        let openedRecord = SyncRecord(type: .peopleGroup, id: SyncMerger.capsuleOpenedIDsRecordID, fields: [
            "name": .string(SyncMerger.capsuleOpenedIDsDecisionKey),
            "memberPersonIDs": .string(#"["cap-1"]"#),
            "sortOrder": .int(-1),
            "ownerAccountID": .string(SyncAccountMap.localAlias),
            "updatedAt": .date(SyncFixtures.at(10)),
        ])
        let ownScopeOff = OwnZoneScope(accounts: ownerAccounts, coupleRitualsEnabled: false)
        XCTAssertFalse(ownScopeOff.includedKeys(records: [openedRecord]).contains(openedRecord.key))
        XCTAssertEqual(ownScopeOff.verdict(for: openedRecord, lookup: { _ in nil }), .excluded)

        let ownScopeOn = OwnZoneScope(accounts: ownerAccounts, coupleRitualsEnabled: true)
        XCTAssertTrue(ownScopeOn.includedKeys(records: [openedRecord]).contains(openedRecord.key))
        XCTAssertEqual(ownScopeOn.verdict(for: openedRecord, lookup: { _ in nil }), .belongs)

        // Seed state.base via an earlier flag-ON session, then test flag-OFF PhoneWriteRule & PhoneSyncWriter.
        let server = InMemorySyncServer()
        let folder = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let local = InMemorySyncLocalStore()
        local.write(openedRecord)
        let coord = SyncCoordinator(accounts: ownerAccounts, state: try SyncStateStore(folder: folder), database: .privateDatabase, space: .own, local: local)
        let writerOn = PhoneSyncWriter(coordinator: coord, zone: .own(belongs: { ownScopeOn.verdict(for: $0, lookup: local.record(for:)) == .belongs }), coupleRitualsEnabled: true)
        XCTAssertTrue(writerOn.rule.maySend(openedRecord, in: coord))
        writerOn.saved([openedRecord.key], deleted: [])
        XCTAssertEqual(coord.pending.keys(for: .save), [openedRecord.key])
        InMemorySyncDriver(coordinator: coord, server: server).send()
        XCTAssertTrue(coord.isInZone(openedRecord.key))

        // Flag OFF: maySend, deletionsToSend, saved, and catchUp all fail closed for openedIDs.
        let ruleOff = PhoneWriteRule(accounts: ownerAccounts, zone: .own(belongs: { _ in true }), coupleRitualsEnabled: false)
        XCTAssertFalse(ruleOff.maySend(openedRecord, in: coord))
        XCTAssertTrue(ruleOff.deletionsToSend([openedRecord.key], in: coord).isEmpty)

        var updated = openedRecord
        updated["memberPersonIDs"] = .string(#"["cap-1","cap-2"]"#)
        updated["updatedAt"] = .date(SyncFixtures.at(20))
        local.write(updated)
        let writerOff = PhoneSyncWriter(coordinator: coord, zone: .own(belongs: { _ in true }), coupleRitualsEnabled: false)
        writerOff.saved([openedRecord.key], deleted: [])
        writerOff.catchUp(localRecords: [updated])
        writerOff.saved([], deleted: [openedRecord.key])
        XCTAssertTrue(coord.pending.isEmpty, "flag-off PhoneSyncWriter must queue zero saves or deletes for openedIDs")
    }

    // MARK: - Review PR #714 Must-Fix #2: ON->OFF & restore/set-aside/dropped + iPhone deletions

    func testFlagOnToOffNeverSendsDeletesOrMutatesLocalCoupleRitualsAcrossRestoreSetAsideAndDropped() throws {
        let server = InMemorySyncServer()
        let sharedTrip = SyncFixtures.trip("t1", name: "Shared Trip")
        let sharedMedia = SyncFixtures.media("m1", trip: "t1")
        let sharedMem = SyncFixtures.memory("mem1", media: "m1", text: "Shared memory")
        let stamp = memoryStamp(memoryID: "mem1")
        let standaloneCap = timeCapsule(id: "cap-standalone", mediaID: nil)
        let sharedPhotoCap = timeCapsule(id: "cap-shared-photo", mediaID: "m1")
        let all = [sharedTrip, sharedMedia, sharedMem, stamp, standaloneCap, sharedPhotoCap]

        // 1) Mac ON -> OFF: reconcile, updateSharedKeys, outgoingBatch send zero deletes & discard stale pending.
        let mac = try SimulatedDevice(account: owner, partner: partner, server: server, database: .privateDatabase, records: all)
        mac.coordinator.coupleRitualsEnabled = { true }
        mac.coordinator.updateSharedKeys(
            SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: all, coupleRitualsEnabled: true)
        )
        mac.driver.send()
        XCTAssertTrue(mac.coordinator.isInZone(stamp.key))
        XCTAssertTrue(mac.coordinator.isInZone(standaloneCap.key))
        XCTAssertTrue(mac.coordinator.isInZone(sharedPhotoCap.key))

        // Queue pending changes while ON, then flip OFF and remove local rows.
        _ = mac.local.applyDeletion(stamp.key)
        mac.coordinator.localRecordDeleted(stamp.key)
        mac.coordinator.localRecordChanged(standaloneCap.key)
        XCTAssertFalse(mac.coordinator.pending.isEmpty)

        mac.coordinator.coupleRitualsEnabled = { false }
        _ = mac.local.applyDeletion(standaloneCap.key)
        _ = mac.local.applyDeletion(sharedPhotoCap.key)
        XCTAssertTrue(mac.coordinator.discardIgnoredPending())
        mac.coordinator.updateSharedKeys(
            SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: [sharedTrip, sharedMedia, sharedMem], coupleRitualsEnabled: false)
        )
        mac.coordinator.reconcile(localRecords: [sharedTrip, sharedMedia, sharedMem])
        XCTAssertTrue(mac.coordinator.pending.isEmpty, "turning flag OFF must never delete existing server couple rituals")
        XCTAssertTrue(mac.coordinator.outgoingBatch().isEmpty)

        // 2) finishCatchingUpAfterRestore while flag OFF must never locally delete partner MemoryStamp/TimeCapsule.
        var herMedia = SyncFixtures.media("m-her", trip: "t1")
        herMedia["ownerAccountID"] = .string(partner)
        var herMem = SyncFixtures.memory("mem-her", media: "m-her", text: "Her words")
        herMem["authorAccountID"] = .string(partner)
        let herStamp = memoryStamp(memoryID: "mem-her", accountID: partner)
        let herCap = timeCapsule(id: "cap-her", mediaID: "m-her", author: partner)
        let restoreLocalRecords = [sharedTrip, herMedia, herMem, herStamp, herCap]
        let restoreRoot = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: restoreRoot) }
        let restoreAccountFolder = SyncStateStore.accountFolder(root: restoreRoot, accountID: owner)
        try SyncStateStore(folder: restoreAccountFolder).saveSettings(
            SyncStateStore.Settings(scope: .selectedTrips(["t1"]), partnerAccountID: partner, role: .owner)
        )
        let restoreEngineFolder = SyncStateStore.engineFolder(accountFolder: restoreAccountFolder, role: .owner)
        _ = try SyncStateStore(folder: restoreEngineFolder)
        try SyncStateStore.forgetProgressAfterRestore(root: restoreRoot, restoredAt: SyncFixtures.at(50))
        let restoreState = try SyncStateStore(folder: restoreEngineFolder)
        XCTAssertTrue(restoreState.isCatchingUpAfterRestore)
        let restoreLocal = InMemorySyncLocalStore()
        for r in restoreLocalRecords { restoreLocal.write(r) }
        let restoreCoord = SyncCoordinator(accounts: ownerAccounts, state: restoreState, database: .privateDatabase, space: .shared, local: restoreLocal)
        restoreCoord.coupleRitualsEnabled = { false }
        restoreCoord.zoneIsComplete = true
        let scopeWithPartnerPhoto = SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: restoreLocalRecords, coupleRitualsEnabled: true)
        try restoreCoord.finishCatchingUpAfterRestore(localRecords: restoreLocalRecords, sharedKeys: scopeWithPartnerPhoto)
        XCTAssertNil(restoreLocal.record(for: herMedia.key), "partner photo gone from zone is let go")
        XCTAssertNotNil(restoreLocal.record(for: herStamp.key), "flag-off restore must never delete local MemoryStamp")
        XCTAssertNotNil(restoreLocal.record(for: herCap.key), "flag-off restore must never delete local TimeCapsule")

        // 3) restoreSetAside while flag OFF must never re-apply previously set-aside couple rituals.
        let setAsideServer = InMemorySyncServer()
        let ownerMac = try SimulatedDevice(account: owner, partner: partner, server: setAsideServer, database: .privateDatabase, records: [sharedTrip])
        let partnerMac = try SimulatedDevice(account: partner, partner: owner, server: setAsideServer, database: .sharedDatabase)
        ownerMac.coordinator.coupleRitualsEnabled = { true }
        partnerMac.coordinator.coupleRitualsEnabled = { true }
        ownerMac.coordinator.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: [sharedTrip], coupleRitualsEnabled: true))
        ownerMac.driver.send()
        partnerMac.driver.fetch()
        var pMedia = SyncFixtures.media("m-p", trip: "t1")
        pMedia["ownerAccountID"] = .string(SyncAccountMap.localAlias)
        let pMem = SyncFixtures.memory("mem-p", media: "m-p", text: "Partner memory")
        let pStamp = memoryStamp(memoryID: "mem-p", accountID: SyncAccountMap.localAlias)
        let pCap = timeCapsule(id: "cap-p", mediaID: "m-p", author: SyncAccountMap.localAlias)
        for r in [pMedia, pMem, pStamp, pCap] { partnerMac.local.write(r) }
        partnerMac.coordinator.reconcile(localRecords: Array(partnerMac.local.records.values))
        partnerMac.driver.send()
        ownerMac.driver.fetch()
        let partnerStampOnOwnerKey = SyncRecordKey(.memoryStamp, "mem-p:\(partner)")
        XCTAssertNotNil(ownerMac.local.record(for: partnerStampOnOwnerKey))
        XCTAssertNotNil(ownerMac.local.record(for: pCap.key))
        // Unshare t1 while ON -> partner's photo, stamp, and capsule are set aside (removed from local).
        ownerMac.coordinator.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips([]), records: Array(ownerMac.local.records.values), coupleRitualsEnabled: true))
        XCTAssertNil(ownerMac.local.record(for: pMedia.key))
        XCTAssertNil(ownerMac.local.record(for: partnerStampOnOwnerKey))
        XCTAssertNil(ownerMac.local.record(for: pCap.key))
        // Flip OFF and re-share t1 -> partner photo returns, but stamp & capsule must NOT be re-applied while OFF.
        ownerMac.coordinator.coupleRitualsEnabled = { false }
        ownerMac.coordinator.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: Array(ownerMac.local.records.values), coupleRitualsEnabled: false))
        XCTAssertNotNil(ownerMac.local.record(for: pMedia.key))
        XCTAssertNil(ownerMac.local.record(for: partnerStampOnOwnerKey), "flag-off restoreSetAside must not apply MemoryStamp")
        XCTAssertNil(ownerMac.local.record(for: pCap.key), "flag-off restoreSetAside must not apply TimeCapsule")

        // 4) settleDroppedAfterFetch while flag OFF must neither delete local row nor mutate heldBackKeys.
        let dropFolder = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: dropFolder) }
        let dropLocal = InMemorySyncLocalStore()
        dropLocal.write(sharedPhotoCap)
        let dropCoord = SyncCoordinator(accounts: ownerAccounts, state: try SyncStateStore(folder: dropFolder), database: .privateDatabase, space: .shared, local: dropLocal)
        dropCoord.coupleRitualsEnabled = { true }
        dropCoord.otherZonesHold = { _ in true }
        let wireCap = ownerAccounts.toWire(sharedPhotoCap)
        let capRecName = SyncRecordName.make(type: .timeCapsule, id: wireCap.id)
        _ = dropCoord.fetched(wireCap, recordName: capRecName, systemFields: nil)
        dropCoord.fetchedDeletion(type: .timeCapsule, recordName: capRecName)
        dropCoord.coupleRitualsEnabled = { false }
        dropCoord.settleDroppedAfterFetch(wasDeleted: { _ in true })
        XCTAssertNotNil(dropLocal.record(for: sharedPhotoCap.key), "flag-off settleDroppedAfterFetch must not delete TimeCapsule")
        XCTAssertFalse(dropCoord.heldBackKeys.contains(sharedPhotoCap.key))
    }

    func testPhoneDeletionPathsForCoupleRitualsAndPhotoCascadeProtection() throws {
        let server = InMemorySyncServer()
        let sharedTrip = SyncFixtures.trip("t1", name: "Shared Trip")
        let sharedMedia = SyncFixtures.media("m1", trip: "t1")
        let sharedMem = SyncFixtures.memory("mem1", media: "m1", text: "Shared memory")
        let ownStamp = memoryStamp(memoryID: "mem1")
        let standaloneCap = timeCapsule(id: "cap-retract", mediaID: nil)
        let sharedPhotoCap = timeCapsule(id: "cap-photo-cascade", mediaID: "m1")

        let mac = try SimulatedDevice(account: owner, partner: partner, server: server, database: .privateDatabase, records: [sharedTrip, sharedMedia, sharedMem, ownStamp, standaloneCap, sharedPhotoCap])
        mac.coordinator.coupleRitualsEnabled = { true }
        mac.coordinator.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: Array(mac.local.records.values), coupleRitualsEnabled: true))
        mac.driver.send()

        let partnerMac = try SimulatedDevice(account: partner, partner: owner, server: server, database: .sharedDatabase)
        partnerMac.coordinator.coupleRitualsEnabled = { true }
        partnerMac.driver.fetch()
        let partnerCap = timeCapsule(id: "cap-from-partner", mediaID: nil, author: SyncAccountMap.localAlias)
        let partnerStamp = memoryStamp(memoryID: "mem1", accountID: SyncAccountMap.localAlias)
        partnerMac.local.write(partnerCap)
        partnerMac.local.write(partnerStamp)
        partnerMac.coordinator.reconcile(localRecords: Array(partnerMac.local.records.values))
        partnerMac.driver.send()

        // Owner's phone fetches everything from `.shared`.
        let phoneFolder = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: phoneFolder) }
        let phoneLocal = InMemorySyncLocalStore()
        let phoneCoord = SyncCoordinator(accounts: ownerAccounts, state: try SyncStateStore(folder: phoneFolder), database: .privateDatabase, space: .shared, local: phoneLocal)
        phoneCoord.coupleRitualsEnabled = { true }
        let phoneDriver = InMemorySyncDriver(coordinator: phoneCoord, server: server)
        phoneDriver.fetch()
        let phoneWriter = PhoneSyncWriter(coordinator: phoneCoord, zone: .shared, coupleRitualsEnabled: true)

        // 1) Author's own capsule retraction (24h undo) goes out; partner's capsule & stamp are blocked.
        let partnerStampOnOwner = SyncRecordKey(.memoryStamp, "mem1:\(partner)")
        XCTAssertEqual(phoneWriter.rule.deletionsToSend([standaloneCap.key, partnerCap.key, partnerStampOnOwner], in: phoneCoord), [standaloneCap.key])
        _ = phoneLocal.applyDeletion(standaloneCap.key)
        phoneWriter.saved([], deleted: [standaloneCap.key, partnerCap.key, partnerStampOnOwner])
        XCTAssertEqual(phoneCoord.pending.keys(for: .delete), [standaloneCap.key])
        phoneDriver.send()
        XCTAssertFalse(phoneCoord.isInZone(standaloneCap.key))

        // 2) Photo-cascade deletion blocks deleting photo-attached capsule and memory stamp when photo does not leave.
        XCTAssertTrue(phoneWriter.rule.deletionsToSend([sharedMedia.key, sharedPhotoCap.key], in: phoneCoord).isEmpty)
        XCTAssertTrue(phoneWriter.rule.deletionsToSend([sharedMedia.key, sharedMem.key, ownStamp.key], in: phoneCoord).isEmpty)

        // 3) Deleting an in-flight save leaves a delete tombstone.
        let inFlightCap = timeCapsule(id: "cap-inflight-undo", mediaID: nil)
        phoneLocal.write(inFlightCap)
        phoneWriter.saved([inFlightCap.key], deleted: [])
        let batch = phoneCoord.outgoingBatch(markInFlight: true)
        XCTAssertEqual(batch.count, 1)
        _ = phoneLocal.applyDeletion(inFlightCap.key)
        phoneWriter.saved([], deleted: [inFlightCap.key])
        XCTAssertEqual(phoneCoord.pending.pending(inFlightCap.key)?.operation, .delete, "deleting an in-flight capsule save must leave a delete tombstone")
    }
}
