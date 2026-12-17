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

    // MARK: - Privacy & Zero Notification Arrivals

    func testWishlistAndMilestoneSchemaPrivacyAndZeroNotifications() {
        let wishlistFields = SyncRecordType.wishlistPlace.spec.fieldNames
        let expectedWishlistFields: Set<String> = [
            "displayName", "cityName", "countryCode", "latitude", "longitude",
            "proposedByAccountID", "reason", "visitedAt", "visitedTripID",
            "createdAt", "updatedAt", "updatedBy",
        ]
        XCTAssertEqual(wishlistFields, expectedWishlistFields)
        for forbidden in ["budget", "hotel", "season", "photo", "mediaID", "reminderEnabled"] {
            XCTAssertFalse(wishlistFields.contains(forbidden))
        }

        let milestoneFields = SyncRecordType.milestoneDate.spec.fieldNames
        XCTAssertFalse(milestoneFields.contains("reminderEnabled"))
        XCTAssertFalse(milestoneFields.contains("reminderOffsetDays"))

        // Neither emits arrival notifications.
        let partnerMs = milestone(id: "ms-notify", createdBy: partner, updatedBy: partner)
        let partnerWp = wishlist(id: "wp-notify", proposedBy: partner, updatedBy: partner)
        XCTAssertNil(SyncArrivalNotices.arrival(of: partnerMs, known: false, accounts: ownerAccounts, author: { _ in nil }))
        XCTAssertNil(SyncArrivalNotices.arrival(of: partnerWp, known: false, accounts: ownerAccounts, author: { _ in nil }))
    }
}
