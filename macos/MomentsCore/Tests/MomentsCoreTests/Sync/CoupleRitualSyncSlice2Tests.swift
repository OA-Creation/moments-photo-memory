import Foundation
import XCTest
@testable import MomentsCore

/// Tests for V13-4 vertical slice 2 (`MilestoneDate` + `WishlistPlace` sync records,
/// singleton convergence, `.shared`/`.own` scoping, iPhone write allowlist, privacy, and flag gating).
final class CoupleRitualSyncSlice2Tests: XCTestCase {
    private let owner = SyncFixtures.ownerAccount
    private let partner = SyncFixtures.partnerAccount
    private var ownerAccounts: SyncAccountMap { SyncAccountMap(currentAccountID: owner, partnerAccountID: partner) }
    private var partnerAccounts: SyncAccountMap { SyncAccountMap(currentAccountID: partner, partnerAccountID: owner) }

    private func milestone(
        id: String = "couple:together-start",
        title: String = "Together",
        kindRaw: String = "togetherStart",
        dayKey: String = "2022-06-15",
        createdBy: String = SyncAccountMap.localAlias,
        updatedBy: String? = SyncAccountMap.localAlias,
        at seconds: Double = 10
    ) -> SyncRecord {
        var fields: [String: SyncValue] = [
            "title": .string(title),
            "kindRaw": .string(kindRaw),
            "dayKey": .string(dayKey),
            "repeatsYearly": .bool(true),
            "createdByAccountID": .string(createdBy),
            "createdAt": .date(SyncFixtures.at(10)),
            "updatedAt": .date(SyncFixtures.at(seconds)),
        ]
        if let updatedBy { fields["updatedBy"] = .string(updatedBy) }
        return SyncRecord(type: .milestoneDate, id: id, fields: fields)
    }

    private func wishlist(
        id: String = "wish-1",
        displayName: String = "Synthetic Harbor",
        proposedBy: String = SyncAccountMap.localAlias,
        reason: String? = "Autumn light",
        visitedAt: Date? = nil,
        visitedTripID: String? = nil,
        updatedBy: String? = SyncAccountMap.localAlias,
        at seconds: Double = 20
    ) -> SyncRecord {
        var fields: [String: SyncValue] = [
            "displayName": .string(displayName),
            "cityName": .string("Synthetic Harbor"),
            "countryCode": .string("JP"),
            "latitude": .double(0.015),
            "longitude": .double(0.025),
            "proposedByAccountID": .string(proposedBy),
            "createdAt": .date(SyncFixtures.at(10)),
            "updatedAt": .date(SyncFixtures.at(seconds)),
        ]
        if let reason { fields["reason"] = .string(reason) }
        if let visitedAt { fields["visitedAt"] = .date(visitedAt) }
        if let visitedTripID { fields["visitedTripID"] = .reference(visitedTripID) }
        if let updatedBy { fields["updatedBy"] = .string(updatedBy) }
        return SyncRecord(type: .wishlistPlace, id: id, fields: fields)
    }

    // MARK: - Singleton "couple:together-start" Concurrent Convergence

    func testTogetherStartSingletonConvergesDeterministicallyAcrossBothPartners() throws {
        let server = InMemorySyncServer()
        let hisStart = milestone(id: "couple:together-start", title: "Together", dayKey: "2022-06-15", createdBy: SyncAccountMap.localAlias, updatedBy: SyncAccountMap.localAlias, at: 10)
        let herStart = milestone(id: "couple:together-start", title: "Together", dayKey: "2022-06-16", createdBy: SyncAccountMap.localAlias, updatedBy: SyncAccountMap.localAlias, at: 30)

        let hisMac = try SimulatedDevice(account: owner, partner: partner, server: server, database: .privateDatabase, records: [hisStart])
        let herMac = try SimulatedDevice(account: partner, partner: owner, server: server, database: .sharedDatabase, records: [herStart])
        hisMac.coordinator.coupleRitualsEnabled = { true }
        herMac.coordinator.coupleRitualsEnabled = { true }

        // Both set `couple:together-start` independently with zero shared trips.
        hisMac.coordinator.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips([]), records: [hisStart], coupleRitualsEnabled: true))
        hisMac.driver.send()

        // Her Mac fetches/reconciles and pushes her newer timestamp; both converge to one row with the newer dayKey.
        herMac.coordinator.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips([]), records: [herStart], coupleRitualsEnabled: true))
        herMac.driver.fetch()
        herMac.driver.send()
        hisMac.driver.fetch()

        let hisMilestones = hisMac.local.records.values.filter { $0.type == .milestoneDate }
        let herMilestones = herMac.local.records.values.filter { $0.type == .milestoneDate }
        XCTAssertEqual(hisMilestones.count, 1, "singleton ID prevents duplicate together-start rows")
        XCTAssertEqual(herMilestones.count, 1)
        XCTAssertEqual(hisMilestones.first?.id, "couple:together-start")
        XCTAssertEqual(hisMilestones.first?.string("dayKey"), "2022-06-16")
        XCTAssertEqual(herMilestones.first?.string("dayKey"), "2022-06-16")
    }

    // MARK: - Scope Isolation (.shared couple-level, .own creator/proposer-only, .circle blocked, flag-off excluded)

    func testScopesAndFlagGateForMilestoneDateAndWishlistPlace() {
        let ownMilestone = milestone(id: "ms-own", createdBy: SyncAccountMap.localAlias)
        let partnerMilestone = milestone(id: "ms-partner", createdBy: partner)
        let ownWish = wishlist(id: "wp-own", proposedBy: SyncAccountMap.localAlias)
        let partnerWish = wishlist(id: "wp-partner", proposedBy: partner)
        let all = [ownMilestone, partnerMilestone, ownWish, partnerWish]

        // Flag OFF -> zero entries in `.shared` (selectedTrips or wholeLibrary) and zero in `.own`.
        XCTAssertTrue(SharingScopeResolver.includedKeys(scope: .selectedTrips([]), records: all, coupleRitualsEnabled: false).isEmpty)
        XCTAssertTrue(SharingScopeResolver.includedKeys(scope: .wholeLibrary, records: all, coupleRitualsEnabled: false).isEmpty)
        XCTAssertTrue(OwnZoneScope(accounts: ownerAccounts, coupleRitualsEnabled: false).includedKeys(records: all).isEmpty)

        // Flag ON -> both couple-level in `.shared` even with zero shared trips.
        let sharedOn = SharingScopeResolver.includedKeys(scope: .selectedTrips([]), records: all, coupleRitualsEnabled: true)
        XCTAssertEqual(sharedOn, [ownMilestone.key, partnerMilestone.key, ownWish.key, partnerWish.key])

        // Flag ON -> `.own` includes ONLY records created/proposed by this person.
        let ownOn = OwnZoneScope(accounts: ownerAccounts, coupleRitualsEnabled: true).includedKeys(records: all)
        XCTAssertEqual(ownOn, [ownMilestone.key, ownWish.key])
        XCTAssertFalse(ownOn.contains(partnerMilestone.key))
        XCTAssertFalse(ownOn.contains(partnerWish.key))

        // Neither type ever enters `.circle`.
        XCTAssertEqual(SyncRecordType.milestoneDate.spaces, [.shared, .own])
        XCTAssertEqual(SyncRecordType.wishlistPlace.spaces, [.shared, .own])
        XCTAssertNil(SyncWireNames.decode(recordTypeName: "MilestoneDate", in: .circle))
        XCTAssertNil(SyncWireNames.decode(recordTypeName: "WishlistPlace", in: .circle))
    }

    // MARK: - PhoneWriteRule allows MilestoneDate & WishlistPlace when flag ON, blocks Trip/MediaItem & flag OFF

    func testPhoneWriteRuleAllowsMilestoneAndWishlistWhenEnabledAndStillBlocksTripMediaAndFlagOff() throws {
        let server = InMemorySyncServer()
        let ms = milestone(id: "couple:together-start")
        let wp = wishlist(id: "wp-phone", proposedBy: partner)
        let forbiddenTrip = SyncFixtures.trip("t-phone", name: "Forbidden Trip")
        let forbiddenMedia = SyncFixtures.media("m-phone", trip: "t-phone")

        XCTAssertFalse(PhoneWriteRule.isPhoneCoupleRitualWrite(ms, accounts: ownerAccounts, coupleRitualsEnabled: false))
        XCTAssertFalse(PhoneWriteRule.isPhoneCoupleRitualWrite(wp, accounts: ownerAccounts, coupleRitualsEnabled: false))
        XCTAssertTrue(PhoneWriteRule.isPhoneCoupleRitualWrite(ms, accounts: ownerAccounts, coupleRitualsEnabled: true))
        XCTAssertTrue(PhoneWriteRule.isPhoneCoupleRitualWrite(wp, accounts: ownerAccounts, coupleRitualsEnabled: true))
        XCTAssertFalse(PhoneWriteRule.isPhoneCoupleRitualWrite(forbiddenTrip, accounts: ownerAccounts, coupleRitualsEnabled: true))
        XCTAssertFalse(PhoneWriteRule.isPhoneCoupleRitualWrite(forbiddenMedia, accounts: ownerAccounts, coupleRitualsEnabled: true))

        // Flag OFF phone queues zero saves.
        let offFolder = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: offFolder) }
        let offLocal = InMemorySyncLocalStore([ms, wp, forbiddenTrip, forbiddenMedia])
        let offCoord = SyncCoordinator(accounts: ownerAccounts, state: try SyncStateStore(folder: offFolder), database: .privateDatabase, space: .shared, local: offLocal)
        let offWriter = PhoneSyncWriter(coordinator: offCoord, zone: .shared, coupleRitualsEnabled: false)
        offWriter.saved([ms.key, wp.key, forbiddenTrip.key, forbiddenMedia.key], deleted: [])
        offWriter.catchUp(localRecords: [ms, wp, forbiddenTrip, forbiddenMedia])
        XCTAssertTrue(offCoord.pending.isEmpty)

        // Flag ON phone sends MilestoneDate & WishlistPlace (even partner-proposed shared wishlist),
        // blocks Trip/MediaItem, honors reconcile ban, and supports hand deletion + ON->OFF zero deletes.
        let onFolder = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: onFolder) }
        let onLocal = InMemorySyncLocalStore([ms, wp, forbiddenTrip, forbiddenMedia])
        let onCoord = SyncCoordinator(accounts: ownerAccounts, state: try SyncStateStore(folder: onFolder), database: .privateDatabase, space: .shared, local: onLocal)
        let onWriter = PhoneSyncWriter(coordinator: onCoord, zone: .shared, coupleRitualsEnabled: true)
        onWriter.saved([ms.key, wp.key, forbiddenTrip.key, forbiddenMedia.key], deleted: [])
        XCTAssertEqual(Set(onCoord.pending.keys(for: .save)), [ms.key, wp.key])
        InMemorySyncDriver(coordinator: onCoord, server: server).send()
        XCTAssertTrue(onCoord.isInZone(ms.key))
        XCTAssertTrue(onCoord.isInZone(wp.key))

        // Phone reconcile ban still holds.
        onCoord.reconcile(localRecords: [])
        XCTAssertTrue(onCoord.pending.keys(for: .delete).isEmpty)

        // Flag ON hand deletion works for shared wishlist; flag OFF never deletes server rows.
        XCTAssertEqual(onWriter.rule.deletionsToSend([wp.key], in: onCoord), [wp.key])
        let turnedOffWriter = PhoneSyncWriter(coordinator: onCoord, zone: .shared, coupleRitualsEnabled: false)
        XCTAssertTrue(turnedOffWriter.rule.deletionsToSend([ms.key, wp.key], in: onCoord).isEmpty)
        turnedOffWriter.saved([], deleted: [ms.key, wp.key])
        XCTAssertTrue(onCoord.pending.isEmpty)
    }

    func testPhoneOwnZoneWriteRuleNeverPushesPartnerMilestoneOrWishlistEvenWhenHeld() throws {
        let tempRoot = FileManager.default.temporaryDirectory.standardizedFileURL
        let ownFolder = SyncFixtures.temporaryFolder().standardizedFileURL
        guard ownFolder.path.hasPrefix(tempRoot.path) else {
            XCTFail("Test folder must live inside temporary directory")
            return
        }
        defer { try? FileManager.default.removeItem(at: ownFolder) }

        let server = InMemorySyncServer()
        let ownSingleton = milestone(id: "couple:together-start", dayKey: "2022-06-15", createdBy: SyncAccountMap.localAlias, updatedBy: SyncAccountMap.localAlias, at: 30)
        let ownWish = wishlist(id: "wp-own", proposedBy: SyncAccountMap.localAlias, at: 30)
        let partnerMilestone = milestone(id: "ms-partner", dayKey: "2023-01-01", createdBy: partner, updatedBy: partner, at: 30)
        let partnerWish = wishlist(id: "wp-partner", proposedBy: partner, at: 30)

        let ownLocal = InMemorySyncLocalStore([ownSingleton, ownWish, partnerMilestone, partnerWish])
        let ownCoord = SyncCoordinator(
            accounts: ownerAccounts,
            state: try SyncStateStore(folder: ownFolder),
            database: .privateDatabase,
            space: .own,
            local: ownLocal
        )
        let ownScopeOff = OwnZoneScope(accounts: ownerAccounts, coupleRitualsEnabled: false)
        let ownScopeOn = OwnZoneScope(accounts: ownerAccounts, coupleRitualsEnabled: true)

        // 1) Flag OFF in `.own`: even own-created milestone & wishlist are blocked.
        let writerOff = PhoneSyncWriter(
            coordinator: ownCoord,
            zone: .own(belongs: { ownScopeOff.verdict(for: $0, lookup: ownLocal.record(for:)) == .belongs }),
            coupleRitualsEnabled: false
        )
        XCTAssertFalse(writerOff.rule.maySend(ownSingleton, in: ownCoord))
        XCTAssertFalse(writerOff.rule.maySend(ownWish, in: ownCoord))
        writerOff.saved([ownSingleton.key, ownWish.key], deleted: [])
        writerOff.catchUp(localRecords: [ownSingleton, ownWish])
        XCTAssertTrue(ownCoord.pending.isEmpty)

        // 2) Flag ON in `.own`: own-created records go to `.own`; partner-created records stay out (`held == nil`).
        let writerOn = PhoneSyncWriter(
            coordinator: ownCoord,
            zone: .own(belongs: { ownScopeOn.verdict(for: $0, lookup: ownLocal.record(for:)) == .belongs }),
            coupleRitualsEnabled: true
        )
        XCTAssertTrue(writerOn.rule.maySend(ownSingleton, in: ownCoord))
        XCTAssertTrue(writerOn.rule.maySend(ownWish, in: ownCoord))
        XCTAssertFalse(writerOn.rule.maySend(partnerMilestone, in: ownCoord))
        XCTAssertFalse(writerOn.rule.maySend(partnerWish, in: ownCoord))

        writerOn.saved([ownSingleton.key, ownWish.key, partnerMilestone.key, partnerWish.key], deleted: [])
        XCTAssertEqual(Set(ownCoord.pending.keys(for: .save)), [ownSingleton.key, ownWish.key])
        InMemorySyncDriver(coordinator: ownCoord, server: server).send()
        XCTAssertTrue(ownCoord.isInZone(ownSingleton.key))
        XCTAssertTrue(ownCoord.isInZone(ownWish.key))
        XCTAssertFalse(ownCoord.isInZone(partnerMilestone.key))
        XCTAssertFalse(ownCoord.isInZone(partnerWish.key))

        // 3) `held != nil`: after `"couple:together-start"` converges to partner's creator in `.shared`,
        // iPhone MUST NOT push partner-owned updates into `.own` even though `.own` still holds `held`.
        let convergedNewer = milestone(
            id: "couple:together-start",
            dayKey: "2022-06-16",
            createdBy: partner,
            updatedBy: SyncAccountMap.localAlias,
            at: 50
        )
        ownLocal.write(convergedNewer)
        XCTAssertFalse(writerOn.rule.maySend(convergedNewer, in: ownCoord), "maySend must never bypass belongs(record) in .own when held != nil")
        writerOn.saved([convergedNewer.key], deleted: [])
        writerOn.catchUp(localRecords: [convergedNewer])
        XCTAssertTrue(ownCoord.pending.isEmpty, "partner-owned singleton must not queue a save into .own")

        // Also check older-stamped converged singleton in `catchUp`: must NOT overwrite local copy with stale `.own` base.
        let convergedOlder = milestone(
            id: "couple:together-start",
            dayKey: "2022-06-14",
            createdBy: partner,
            updatedBy: partner,
            at: 20
        )
        ownLocal.write(convergedOlder)
        writerOn.catchUp(localRecords: [convergedOlder])
        XCTAssertEqual(ownLocal.record(for: convergedOlder.key)?.string("createdByAccountID"), partner, "catchUp must not overwrite partner-owned singleton from .own base")
        XCTAssertEqual(ownLocal.record(for: convergedOlder.key)?.string("dayKey"), "2022-06-14")
        XCTAssertTrue(ownCoord.pending.isEmpty)

        // 3b) Even if `.own` somehow holds a partner-owned MilestoneDate or WishlistPlace,
        // `maySend` and `deletionsToSend` refuse it (while own-owned deletions still pass).
        _ = ownCoord.fetched(
            ownerAccounts.toWire(partnerMilestone),
            recordName: SyncRecordName.make(type: .milestoneDate, id: partnerMilestone.id),
            systemFields: nil
        )
        _ = ownCoord.fetched(
            ownerAccounts.toWire(partnerWish),
            recordName: SyncRecordName.make(type: .wishlistPlace, id: partnerWish.id),
            systemFields: nil
        )
        XCTAssertNotNil(ownCoord.zoneRecord(for: partnerMilestone.key))
        XCTAssertNotNil(ownCoord.zoneRecord(for: partnerWish.key))
        XCTAssertFalse(writerOn.rule.maySend(partnerMilestone, in: ownCoord))
        XCTAssertFalse(writerOn.rule.maySend(partnerWish, in: ownCoord))
        XCTAssertEqual(writerOn.rule.deletionsToSend([partnerMilestone.key, partnerWish.key], in: ownCoord), [])
        XCTAssertEqual(writerOn.rule.deletionsToSend([ownWish.key], in: ownCoord), [ownWish.key])

        // 4) Deleting an in-flight save for a new WishlistPlace in `.own` leaves a delete tombstone.
        let inFlightWish = wishlist(id: "wp-inflight", proposedBy: SyncAccountMap.localAlias, at: 60)
        ownLocal.write(inFlightWish)
        writerOn.saved([inFlightWish.key], deleted: [])
        let batch = ownCoord.outgoingBatch(markInFlight: true)
        XCTAssertEqual(batch.count, 1)
        _ = ownLocal.applyDeletion(inFlightWish.key)
        writerOn.saved([], deleted: [inFlightWish.key])
        XCTAssertEqual(ownCoord.pending.pending(inFlightWish.key)?.operation, .delete, "deleting an in-flight wishlist save must leave a delete tombstone")
    }

    func testPhoneSyncWriterLiveCoupleRitualsClosureTracksOffOnOff() throws {
        let folder = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        var enabled = false
        let ms = milestone(id: "ms-live", dayKey: "2024-06-15", createdBy: SyncAccountMap.localAlias, updatedBy: SyncAccountMap.localAlias, at: 10)
        let wp = wishlist(id: "wp-live", proposedBy: SyncAccountMap.localAlias, at: 10)
        let local = InMemorySyncLocalStore([ms, wp])
        let coord = SyncCoordinator(
            accounts: ownerAccounts,
            state: try SyncStateStore(folder: folder),
            database: .privateDatabase,
            space: .shared,
            local: local
        )
        let writer = PhoneSyncWriter(coordinator: coord, zone: .shared, coupleRitualsEnabled: { enabled })

        // OFF: blocked.
        writer.saved([ms.key, wp.key], deleted: [])
        XCTAssertTrue(coord.pending.isEmpty)

        // OFF -> ON: same writer immediately permits saves and catch-up.
        enabled = true
        writer.catchUp(localRecords: [ms, wp])
        XCTAssertEqual(coord.pending.pending(ms.key)?.operation, .save)
        XCTAssertEqual(coord.pending.pending(wp.key)?.operation, .save)
        _ = coord.discardIgnoredPending()

        // ON -> OFF: discards ignored pending and blocks new writes.
        enabled = false
        XCTAssertTrue(coord.discardIgnoredPending())
        let wp2 = wishlist(id: "wp-live-2", proposedBy: SyncAccountMap.localAlias, at: 20)
        local.write(wp2)
        writer.saved([wp2.key], deleted: [])
        XCTAssertTrue(coord.pending.isEmpty)
    }

    func testReleaseHoldsRetainsCoupleRitualKeysWhileFlagIsOffPreventingResurrection() throws {
        let folder = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        var enabled = true
        let wp = wishlist(id: "wp-held", proposedBy: SyncAccountMap.localAlias, at: 10)
        let local = InMemorySyncLocalStore([wp])
        let coord = SyncCoordinator(
            accounts: ownerAccounts,
            state: try SyncStateStore(folder: folder),
            database: .privateDatabase,
            space: .shared,
            local: local
        )
        coord.coupleRitualsEnabled = { enabled }
        coord.zoneIsComplete = true
        coord.otherZonesHold = { $0 == wp.key }

        // 1) Sync into `.shared` while ON.
        let server = InMemorySyncServer()
        coord.updateSharedKeys([wp.key])
        coord.reconcile(localRecords: [wp])
        InMemorySyncDriver(coordinator: coord, server: server).send()
        XCTAssertTrue(coord.isInZone(wp.key))

        // 2) Partner deletes `wp` from `.shared`; `.own` still holds it -> held back locally.
        coord.fetchedDeletion(type: .wishlistPlace, recordName: SyncRecordName.make(type: .wishlistPlace, id: wp.id))
        coord.settleDroppedAfterFetch(wasDeleted: { _ in false })
        XCTAssertTrue(coord.heldBackKeys.contains(wp.key))

        // 3) Flip ON -> OFF and call releaseHolds(outside: []) (as CloudSyncEngine.reconcile does).
        enabled = false
        coord.releaseHolds(outside: [])
        XCTAssertTrue(coord.heldBackKeys.contains(wp.key), "releaseHolds must retain ignored couple-ritual holds while flag OFF")

        // 4) Flip back OFF -> ON and reconcile: `wp` must stay held back and NEVER resurrect into `.shared`.
        enabled = true
        coord.updateSharedKeys([wp.key])
        coord.reconcile(localRecords: [wp])
        XCTAssertTrue(coord.pending.isEmpty, "partner-deleted ritual must not resurrect into .shared after ON -> OFF -> ON")
    }

    // MARK: - Privacy & Zero Notification Arrivals

    func testWishlistAndMilestoneSchemaPrivacyAndZeroNotifications() {
        let wishlistFields = SyncRecordType.wishlistPlace.spec.fieldNames
        let expectedWishlistFields: Set<String> = [
            "displayName", "cityName", "countryCode", "latitude", "longitude",
            "proposedByAccountID", "reason", "visitedAt", "visitedTripID",
            "createdAt", "updatedAt", "updatedBy",
        ]
        XCTAssertEqual(wishlistFields, expectedWishlistFields)
        for forbidden in ["budget", "hotel", "season", "photo", "mediaID", "reminderEnabled", "arrived", "dismissed", "ignored", "dismissedArrivals"] {
            XCTAssertFalse(wishlistFields.contains(forbidden))
        }
        XCTAssertNotEqual(WishlistDismissalState.decisionKey, SyncMerger.capsuleOpenedIDsDecisionKey)

        let milestoneFields = SyncRecordType.milestoneDate.spec.fieldNames
        XCTAssertFalse(milestoneFields.contains("reminderEnabled"))
        XCTAssertFalse(milestoneFields.contains("reminderOffsetDays"))

        // Neither emits arrival notifications.
        let partnerMs = milestone(id: "ms-notify", createdBy: partner, updatedBy: partner)
        let partnerWp = wishlist(id: "wp-notify", proposedBy: partner, updatedBy: partner)
        XCTAssertNil(SyncArrivalNotices.arrival(of: partnerMs, known: false, accounts: ownerAccounts, author: { _ in nil }))
        XCTAssertNil(SyncArrivalNotices.arrival(of: partnerWp, known: false, accounts: ownerAccounts, author: { _ in nil }))
    }

    // MARK: - Mac SyncCoordinator Default OFF & ON->OFF Transitions (PR #724 #3)

    func testSyncCoordinatorFailsClosedByDefaultAndHandlesFlagOnToOffForMilestoneAndWishlist() throws {
        let tempRoot = FileManager.default.temporaryDirectory.standardizedFileURL
        let ms = milestone(id: "couple:together-start", createdBy: SyncAccountMap.localAlias, updatedBy: SyncAccountMap.localAlias, at: 10)
        let wp = wishlist(id: "wp-mac-1", proposedBy: SyncAccountMap.localAlias, at: 20)
        let partnerMs = milestone(id: "ms-partner-1", createdBy: partner, updatedBy: partner, at: 15)
        let partnerWp = wishlist(id: "wp-partner-1", proposedBy: partner, at: 25)

        // 1) OwnZoneScope.verdict directly verifies flag-OFF exclusion and flag-ON creator/proposer scoping.
        let ownScopeOff = OwnZoneScope(accounts: ownerAccounts, coupleRitualsEnabled: false)
        XCTAssertEqual(ownScopeOff.verdict(for: ms, lookup: { _ in nil }), .excluded)
        XCTAssertEqual(ownScopeOff.verdict(for: wp, lookup: { _ in nil }), .excluded)
        let ownScopeOn = OwnZoneScope(accounts: ownerAccounts, coupleRitualsEnabled: true)
        XCTAssertEqual(ownScopeOn.verdict(for: ms, lookup: { _ in nil }), .belongs)
        XCTAssertEqual(ownScopeOn.verdict(for: wp, lookup: { _ in nil }), .belongs)
        XCTAssertEqual(ownScopeOn.verdict(for: partnerMs, lookup: { _ in nil }), .excluded)
        XCTAssertEqual(ownScopeOn.verdict(for: partnerWp, lookup: { _ in nil }), .excluded)

        // 2) Default flag-OFF Mac SyncCoordinator sends nothing on reconcile/localRecordChanged/Deleted
        // and ignores fetched records/deletions from the server.
        let server = InMemorySyncServer()
        let macOff = try SimulatedDevice(account: owner, partner: partner, server: server, database: .privateDatabase, records: [ms, wp])
        guard macOff.coordinator.state.folder.standardizedFileURL.path.hasPrefix(tempRoot.path) else {
            XCTFail("Test state folder must live inside temporary directory")
            return
        }
        macOff.coordinator.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips([]), records: [ms, wp], coupleRitualsEnabled: false))
        macOff.coordinator.reconcile(localRecords: [ms, wp])
        macOff.coordinator.localRecordChanged(ms.key)
        macOff.coordinator.localRecordChanged(wp.key)
        macOff.coordinator.localRecordDeleted(ms.key)
        macOff.coordinator.localRecordDeleted(wp.key)
        XCTAssertTrue(macOff.coordinator.pending.isEmpty, "default flag-off Mac must queue zero saves or deletes")

        // Partner with flag ON uploads both; flag-OFF receiver ignores both fetched records and fetched deletions.
        let senderOn = try SimulatedDevice(account: owner, partner: partner, server: server, database: .privateDatabase, records: [ms, wp])
        senderOn.coordinator.coupleRitualsEnabled = { true }
        senderOn.coordinator.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips([]), records: [ms, wp], coupleRitualsEnabled: true))
        senderOn.driver.send()
        XCTAssertTrue(senderOn.coordinator.isInZone(ms.key))
        XCTAssertTrue(senderOn.coordinator.isInZone(wp.key))

        let receiverOff = try SimulatedDevice(account: partner, partner: owner, server: server, database: .sharedDatabase)
        receiverOff.driver.fetch()
        XCTAssertFalse(receiverOff.coordinator.isInZone(ms.key))
        XCTAssertFalse(receiverOff.coordinator.isInZone(wp.key))
        XCTAssertNil(receiverOff.local.record(for: ms.key))
        XCTAssertNil(receiverOff.local.record(for: wp.key))

        // 3) Mac ON -> OFF transition: discards stale pending changes and sends zero server deletes
        // even when local rows are deleted while OFF.
        _ = senderOn.local.applyDeletion(ms.key)
        senderOn.coordinator.localRecordDeleted(ms.key)
        senderOn.coordinator.localRecordChanged(wp.key)
        XCTAssertFalse(senderOn.coordinator.pending.isEmpty)

        senderOn.coordinator.coupleRitualsEnabled = { false }
        _ = senderOn.local.applyDeletion(wp.key)
        XCTAssertTrue(senderOn.coordinator.discardIgnoredPending())
        senderOn.coordinator.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips([]), records: [], coupleRitualsEnabled: false))
        senderOn.coordinator.reconcile(localRecords: [])
        XCTAssertTrue(senderOn.coordinator.pending.isEmpty, "turning flag OFF must never enqueue server deletes for MilestoneDate or WishlistPlace")
        XCTAssertTrue(senderOn.coordinator.outgoingBatch().isEmpty)
        XCTAssertNotNil(server.record(type: .milestoneDate, recordName: SyncRecordName.make(type: .milestoneDate, id: ms.id)))
        XCTAssertNotNil(server.record(type: .wishlistPlace, recordName: SyncRecordName.make(type: .wishlistPlace, id: wp.id)))

        // 4) finishCatchingUpAfterRestore while flag OFF must never delete local MilestoneDate or WishlistPlace.
        let restoreRoot = SyncFixtures.temporaryFolder().standardizedFileURL
        guard restoreRoot.path.hasPrefix(tempRoot.path) else {
            XCTFail("Restore folder must live inside temporary directory")
            return
        }
        defer { try? FileManager.default.removeItem(at: restoreRoot) }
        let accountFolder = SyncStateStore.accountFolder(root: restoreRoot, accountID: owner)
        try SyncStateStore(folder: accountFolder).saveSettings(
            SyncStateStore.Settings(scope: .selectedTrips([]), partnerAccountID: partner, role: .owner)
        )
        let engineFolder = SyncStateStore.engineFolder(accountFolder: accountFolder, role: .owner)
        _ = try SyncStateStore(folder: engineFolder)
        try SyncStateStore.forgetProgressAfterRestore(root: restoreRoot, restoredAt: SyncFixtures.at(50))
        let restoreState = try SyncStateStore(folder: engineFolder)
        XCTAssertTrue(restoreState.isCatchingUpAfterRestore)
        let restoreLocal = InMemorySyncLocalStore([partnerMs, partnerWp])
        let restoreCoord = SyncCoordinator(accounts: ownerAccounts, state: restoreState, database: .privateDatabase, space: .shared, local: restoreLocal)
        restoreCoord.coupleRitualsEnabled = { false }
        restoreCoord.zoneIsComplete = true
        try restoreCoord.finishCatchingUpAfterRestore(
            localRecords: [partnerMs, partnerWp],
            sharedKeys: [partnerMs.key, partnerWp.key]
        )
        XCTAssertNotNil(restoreLocal.record(for: partnerMs.key), "flag-off restore must never delete MilestoneDate")
        XCTAssertNotNil(restoreLocal.record(for: partnerWp.key), "flag-off restore must never delete WishlistPlace")

        // 5) settleDroppedAfterFetch while flag OFF must neither delete local rows nor mutate heldBackKeys.
        let dropFolder = SyncFixtures.temporaryFolder().standardizedFileURL
        guard dropFolder.path.hasPrefix(tempRoot.path) else {
            XCTFail("Drop folder must live inside temporary directory")
            return
        }
        defer { try? FileManager.default.removeItem(at: dropFolder) }
        let dropLocal = InMemorySyncLocalStore([ms, wp])
        let dropCoord = SyncCoordinator(accounts: ownerAccounts, state: try SyncStateStore(folder: dropFolder), database: .privateDatabase, space: .shared, local: dropLocal)
        dropCoord.coupleRitualsEnabled = { true }
        dropCoord.otherZonesHold = { _ in true }
        let msRecName = SyncRecordName.make(type: .milestoneDate, id: ms.id)
        let wpRecName = SyncRecordName.make(type: .wishlistPlace, id: wp.id)
        _ = dropCoord.fetched(ownerAccounts.toWire(ms), recordName: msRecName, systemFields: nil)
        _ = dropCoord.fetched(ownerAccounts.toWire(wp), recordName: wpRecName, systemFields: nil)
        dropCoord.fetchedDeletion(type: .milestoneDate, recordName: msRecName)
        dropCoord.fetchedDeletion(type: .wishlistPlace, recordName: wpRecName)
        dropCoord.coupleRitualsEnabled = { false }
        dropCoord.settleDroppedAfterFetch(wasDeleted: { _ in true })
        XCTAssertNotNil(dropLocal.record(for: ms.key), "flag-off settleDroppedAfterFetch must not delete MilestoneDate")
        XCTAssertNotNil(dropLocal.record(for: wp.key), "flag-off settleDroppedAfterFetch must not delete WishlistPlace")
        XCTAssertFalse(dropCoord.heldBackKeys.contains(ms.key))
        XCTAssertFalse(dropCoord.heldBackKeys.contains(wp.key))
    }
}
