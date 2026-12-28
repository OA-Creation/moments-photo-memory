import Foundation
import XCTest
@testable import MomentsCore

/// Each person's photos stay theirs once the other person's Mac holds them:
/// only the person who added a photo moves it between trips or deletes it,
/// the partner's Mac never deletes the owner's trip, and the same file
/// imported on both Macs never turns her copy into his.
final class PartnerPhotoOwnershipTests: XCTestCase {
    private var server: InMemorySyncServer!
    private var owner: SimulatedDevice!
    private var partner: SimulatedDevice!
    /// The trips he shares.
    private var sharedTrips: Set<String> = ["t1"]

    /// He shares trip t1 (photos m1, m2); she has her own trip with her photos.
    private func share(partnerRecords: [SyncRecord] = [], ownerRecords: [SyncRecord] = []) throws {
        server = InMemorySyncServer()
        let his: [SyncRecord] = [
            SyncFixtures.trip("t1", name: "Shared trip"),
            SyncFixtures.media("m1", trip: "t1"),
            SyncFixtures.media("m2", trip: "t1"),
            SyncFixtures.memory("his-mem", media: "m1", text: "his words")
        ] + ownerRecords
        owner = try SimulatedDevice(account: SyncFixtures.ownerAccount, partner: SyncFixtures.partnerAccount, server: server, database: .privateDatabase, records: his)
        partner = try SimulatedDevice(account: SyncFixtures.partnerAccount, partner: SyncFixtures.ownerAccount, server: server, database: .sharedDatabase, records: partnerRecords)
        updateOwnerScope()
        owner.driver.send()
        partner.driver.fetch()
        updatePartnerScope()
    }

    private func updateOwnerScope() {
        let records: [SyncRecord] = Array(owner.local.records.values)
        owner.coordinator.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(sharedTrips), records: records))
    }

    /// What the app does a moment after saves settle on her Mac: moves of
    /// his photos undone, one snapshot, the scope from it, then reconcile
    /// against that snapshot.
    private func partnerReconciles() {
        partner.coordinator.putBackMoves(in: Array(partner.local.records.values))
        let records: [SyncRecord] = Array(partner.local.records.values)
        updatePartnerScope(records)
        partner.coordinator.reconcile(localRecords: records)
    }

    private func updatePartnerScope(_ snapshot: [SyncRecord]? = nil) {
        let records: [SyncRecord] = snapshot ?? Array(partner.local.records.values)
        let zoneTrips: Set<String> = Set(records.filter { (record: SyncRecord) -> Bool in
            record.type == .trip && partner.coordinator.isInZone(record.key)
        }.map(\.id))
        partner.coordinator.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(zoneTrips), records: records))
    }

    /// The same on his Mac.
    private func ownerReconciles() {
        owner.coordinator.putBackMoves(in: Array(owner.local.records.values))
        let records: [SyncRecord] = Array(owner.local.records.values)
        owner.coordinator.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(sharedTrips), records: records))
        owner.coordinator.reconcile(localRecords: records)
    }

    /// Her Mac hears of his changes, reconciles and sends; his Mac hears back.
    private func partnerCatchesUp() {
        partner.driver.fetch()
        partnerReconciles()
        partner.driver.send()
        owner.driver.fetch()
    }

    private func queued(_ device: SimulatedDevice) -> [String] {
        device.coordinator.pending.nextBatch().map { (change: SyncPendingChange) -> String in
            "\(change.operation.rawValue) \(change.key)"
        }
    }

    private func media(_ device: SimulatedDevice, _ id: String) -> SyncRecord? {
        device.local.record(for: SyncRecordKey(.mediaItem, id))
    }

    private func zoneHas(_ type: SyncRecordType, _ id: String) -> Bool {
        server.record(type: type, recordName: SyncRecordName.make(type: type, id: id)) != nil
    }

    /// She puts one of her own photos into his shared trip, as joining does.
    private func herPhotoJoins(_ id: String) {
        var moved: SyncRecord = media(partner, id)!
        moved["tripID"] = .reference("t1")
        moved["updatedAt"] = .date(SyncFixtures.at(30))
        partner.local.write(moved)
        partnerReconciles()
        partner.driver.send()
        owner.driver.fetch()
    }

    // MARK: The same file on both Macs

    func testTheSameFileOnBothMacsStaysHersWithHerPrivateWordsAtHome() throws {
        // She imported the same file he shared (same checksum, same ID)
        // into her own trip and wrote something only for herself.
        try share(partnerRecords: [
            SyncFixtures.trip("her-trip"),
            SyncFixtures.media("m1", trip: "her-trip"),
            SyncFixtures.memory("her-private", media: "m1", text: "only for me")
        ])
        partnerReconciles()
        partner.driver.send()
        owner.driver.fetch()

        let hers: SyncRecord? = media(partner, "m1")
        XCTAssertEqual(hers?["tripID"], .reference("her-trip"), "her copy stays in her trip")
        XCTAssertNil(hers?["ownerAccountID"], "her copy stays hers")
        XCTAssertFalse(zoneHas(.memory, "her-private"), "her private words never leave her Mac")
        XCTAssertNil(owner.local.record(for: SyncRecordKey(.memory, "her-private")))
        XCTAssertEqual(media(owner, "m1")?["tripID"], .reference("t1"), "his photo is untouched")
        XCTAssertFalse(partner.coordinator.isInZone(SyncRecordKey(.mediaItem, "m1")))
    }

    func testHisWordsOnThatFileStillReachHer() throws {
        try share(partnerRecords: [SyncFixtures.trip("her-trip"), SyncFixtures.media("m1", trip: "her-trip")])
        XCTAssertEqual(partner.text(of: "his-mem"), "his words")
        XCTAssertNotNil(media(partner, "m2"), "his other photos arrive as usual")
    }

    func testWhenSheAddsThatFileToTheSharedTripTheTwoBecomeOnePhoto() throws {
        try share(partnerRecords: [
            SyncFixtures.trip("her-trip"),
            SyncFixtures.media("m1", trip: "her-trip"),
            SyncFixtures.memory("her-words", media: "m1", text: "now for both of us")
        ])
        herPhotoJoins("m1")
        partner.driver.sync()

        let onHers: SyncRecord? = media(partner, "m1")
        XCTAssertEqual(onHers?["tripID"], .reference("t1"))
        XCTAssertEqual(onHers?["ownerAccountID"], .string(SyncFixtures.ownerAccount), "the copy already shared is the one kept")
        XCTAssertEqual(owner.text(of: "her-words"), "now for both of us", "joining shares what she wrote on it")
        let ownerOnHis: String? = media(owner, "m1")?["ownerAccountID"]?.stringValue
        XCTAssertEqual(owner.coordinator.accounts.role(of: ownerOnHis), .me, "his photo is still his")
    }

    // MARK: Only the person who added a photo moves or deletes it

    func testHerMacCannotMoveHisPhotoOutOfHisTrip() throws {
        try share(partnerRecords: [SyncFixtures.trip("her-trip")])
        var moved: SyncRecord = media(partner, "m1")!
        moved["tripID"] = .reference("her-trip")
        moved["updatedAt"] = .date(SyncFixtures.at(40))
        partner.local.write(moved)
        partnerReconciles()

        XCTAssertEqual(queued(partner), [])
        XCTAssertEqual(media(partner, "m1")?["tripID"], .reference("t1"), "his photo goes back into his trip here too")
        partner.driver.send()
        owner.driver.fetch()
        XCTAssertEqual(media(owner, "m1")?["tripID"], .reference("t1"))
    }

    func testHerMacCannotDeleteHisPhoto() throws {
        try share()
        var deleted: SyncRecord = media(partner, "m1")!
        deleted["deletedAt"] = .date(SyncFixtures.at(40))
        deleted["deletedBy"] = .string(SyncAccountMap.localAlias)
        partner.edit(deleted)

        XCTAssertTrue(partner.coordinator.pending.isEmpty)
        XCTAssertNil(media(partner, "m1")?["deletedAt"])
    }

    func testHerOtherChangesToHisPhotoStillGoThrough() throws {
        try share(partnerRecords: [SyncFixtures.trip("her-trip")])
        var edited: SyncRecord = media(partner, "m1")!
        edited["tripID"] = .reference("her-trip")
        edited["timeZoneIdentifier"] = .string("Etc/GMT-1")
        edited["updatedAt"] = .date(SyncFixtures.at(40))
        partner.local.write(edited)
        partnerReconciles()
        partner.driver.send()
        owner.driver.fetch()

        let onHis: SyncRecord? = media(owner, "m1")
        XCTAssertEqual(onHis?["timeZoneIdentifier"], .string("Etc/GMT-1"))
        XCTAssertEqual(onHis?["tripID"], .reference("t1"))
    }

    func testAnEditNotYetQueuedIsCheckedWhenHisChangeArrives() throws {
        try share(partnerRecords: [SyncFixtures.trip("her-trip")])
        var moved: SyncRecord = media(partner, "m1")!
        moved["tripID"] = .reference("her-trip")
        moved["updatedAt"] = .date(SyncFixtures.at(40))
        partner.local.write(moved)
        var his: SyncRecord = media(owner, "m1")!
        his["timeZoneIdentifier"] = .string("Etc/GMT-2")
        his["updatedAt"] = .date(SyncFixtures.at(50))
        owner.edit(his)
        owner.driver.send()
        partner.driver.fetch()

        XCTAssertTrue(partner.coordinator.pending.isEmpty)
        XCTAssertEqual(media(partner, "m1")?["tripID"], .reference("t1"))
        XCTAssertEqual(media(partner, "m1")?["timeZoneIdentifier"], .string("Etc/GMT-2"))
    }

    func testHisMacCannotMoveHerPhotoOutEither() throws {
        try share(partnerRecords: [SyncFixtures.trip("her-trip"), SyncFixtures.media("her-1", trip: "her-trip")])
        herPhotoJoins("her-1")
        XCTAssertEqual(media(owner, "her-1")?["tripID"], .reference("t1"))
        updateOwnerScope()
        XCTAssertTrue(owner.coordinator.pending.isEmpty)

        var moved: SyncRecord = media(owner, "her-1")!
        moved["tripID"] = nil
        moved["updatedAt"] = .date(SyncFixtures.at(60))
        owner.local.write(moved)
        ownerReconciles()

        XCTAssertEqual(queued(owner), [], "neither sent nor taken out of the zone")
        XCTAssertEqual(media(owner, "her-1")?["tripID"], .reference("t1"))
        ownerReconciles()
        XCTAssertTrue(owner.coordinator.pending.isEmpty, "the next pass finds nothing to do")
    }

    func testUnsharingTheTripGivesHerPhotosBackWithHerWords() throws {
        try share(partnerRecords: [
            SyncFixtures.trip("her-trip"),
            SyncFixtures.media("her-1", trip: "her-trip"),
            SyncFixtures.memory("her-mem", media: "her-1", text: "her words"),
            SyncFixtures.comment("her-c", memory: "her-mem", text: "and a note")
        ])
        herPhotoJoins("her-1")
        sharedTrips = []
        updateOwnerScope()
        XCTAssertFalse(queued(owner).contains { (line: String) -> Bool in line.contains("her-") }, "his Mac never deletes her things")
        owner.driver.send()
        XCTAssertNil(media(owner, "her-1"), "her photo leaves his Mac")
        XCTAssertNil(owner.text(of: "her-mem"))

        partner.driver.fetch()
        partnerReconciles()
        partner.driver.send()

        XCTAssertEqual(server.recordCount, 0, "nothing is left in the zone")
        XCTAssertNotNil(media(partner, "her-1"), "her photo stays on her Mac")
        XCTAssertEqual(partner.text(of: "her-mem"), "her words", "and so do her words")
        XCTAssertNotNil(partner.local.record(for: SyncRecordKey(.comment, "her-c")))
    }

    // MARK: Her photos follow his trip

    func testHisMacMergingHisSharedTripsTakesHerPhotoAlong() throws {
        sharedTrips = ["t1", "t3"]
        try share(
            partnerRecords: [
                SyncFixtures.trip("her-trip"),
                SyncFixtures.media("her-1", trip: "her-trip"),
                SyncFixtures.memory("her-mem", media: "her-1", text: "her words")
            ],
            ownerRecords: [SyncFixtures.trip("t3", name: "Second shared trip"), SyncFixtures.media("m3", trip: "t3")]
        )
        herPhotoJoins("her-1")

        // He merges t1 into t3.
        for id in ["m1", "m2", "her-1"] {
            var moved: SyncRecord = media(owner, id)!
            moved["tripID"] = .reference("t3")
            moved["updatedAt"] = .date(SyncFixtures.at(90))
            owner.local.write(moved)
        }
        owner.local.remove(SyncRecordKey(.trip, "t1"))
        ownerReconciles()
        owner.driver.send()
        partner.driver.fetch()
        partnerReconciles()
        partner.driver.send()

        XCTAssertEqual(media(owner, "her-1")?["tripID"], .reference("t3"))
        XCTAssertEqual(media(partner, "her-1")?["tripID"], .reference("t3"), "on her Mac too")
        XCTAssertEqual(partner.text(of: "her-mem"), "her words")
        XCTAssertTrue(zoneHas(.mediaItem, "her-1"))
        XCTAssertTrue(zoneHas(.memory, "her-mem"))
        XCTAssertTrue(partner.coordinator.pending.isEmpty)
    }

    func testHisMacDeletingHisSharedTripGivesHerPhotoBack() throws {
        try share(partnerRecords: [
            SyncFixtures.trip("her-trip"),
            SyncFixtures.media("her-1", trip: "her-trip"),
            SyncFixtures.memory("her-mem", media: "her-1", text: "her words")
        ])
        herPhotoJoins("her-1")

        // Deleting the trip leaves its photos in no trip.
        for id in ["m1", "m2", "her-1"] {
            var moved: SyncRecord = media(owner, id)!
            moved["tripID"] = nil
            moved["updatedAt"] = .date(SyncFixtures.at(90))
            owner.local.write(moved)
        }
        owner.local.remove(SyncRecordKey(.trip, "t1"))
        ownerReconciles()
        XCTAssertFalse(queued(owner).contains { (line: String) -> Bool in line.contains("her-") }, "his Mac never deletes her things")
        owner.driver.send()
        XCTAssertNil(media(owner, "her-1"), "her photo leaves his Mac")

        partner.driver.fetch()
        partnerReconciles()
        partner.driver.send()

        XCTAssertNotNil(media(partner, "her-1"))
        XCTAssertEqual(partner.text(of: "her-mem"), "her words", "her words stay on her Mac")
        XCTAssertEqual(server.recordCount, 0)
    }

    func testHisMacMovingHerPhotoOutKeepsHerCommentsToo() throws {
        try share(partnerRecords: [
            SyncFixtures.trip("her-trip"),
            SyncFixtures.media("her-1", trip: "her-trip"),
            SyncFixtures.memory("her-mem", media: "her-1", text: "her words"),
            SyncFixtures.comment("her-c", memory: "her-mem", text: "and a note")
        ])
        herPhotoJoins("her-1")
        XCTAssertNotNil(owner.local.record(for: SyncRecordKey(.comment, "her-c")))

        var moved: SyncRecord = media(owner, "her-1")!
        moved["tripID"] = nil
        moved["updatedAt"] = .date(SyncFixtures.at(60))
        owner.local.write(moved)
        ownerReconciles()

        XCTAssertEqual(queued(owner), [])
        XCTAssertTrue(zoneHas(.comment, "her-c"))
        XCTAssertEqual(media(owner, "her-1")?["tripID"], .reference("t1"))
    }

    // MARK: The same file, seen from his Mac

    func testHerTagsOnTheSameFileSurviveHisRelaunch() throws {
        try share(
            partnerRecords: [
                SyncFixtures.trip("her-trip"),
                SyncFixtures.media("x1", trip: "her-trip"),
                SyncFixtures.tag("tg", name: "beach"),
                SyncFixtures.mediaTag(media: "x1", tag: "tg")
            ],
            ownerRecords: [SyncFixtures.trip("his-other"), SyncFixtures.media("x1", trip: "his-other")]
        )
        herPhotoJoins("x1")
        XCTAssertEqual(media(owner, "x1")?["tripID"], .reference("his-other"), "his own copy is untouched")
        updateOwnerScope()
        XCTAssertEqual(queued(owner), [])
        try owner.coordinator.flush()

        let relaunched = SyncCoordinator(
            accounts: owner.coordinator.accounts,
            state: try SyncStateStore(folder: owner.folder),
            database: .privateDatabase,
            local: owner.local
        )
        let records: [SyncRecord] = Array(owner.local.records.values)
        relaunched.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(sharedTrips), records: records))
        relaunched.reconcile(localRecords: records)

        XCTAssertTrue(relaunched.pending.isEmpty, "nothing of hers is deleted after a relaunch")
        XCTAssertTrue(zoneHas(.mediaTag, "x1:tg"))
        XCTAssertTrue(zoneHas(.tag, "tg"))
    }

    // MARK: Checked again as changes leave and arrive

    func testAMoveAfterASaveWasQueuedNeverLeavesHerMac() throws {
        try share(partnerRecords: [SyncFixtures.trip("her-trip")])
        var edited: SyncRecord = media(partner, "m1")!
        edited["timeZoneIdentifier"] = .string("Etc/GMT-1")
        edited["updatedAt"] = .date(SyncFixtures.at(40))
        partner.edit(edited)
        XCTAssertEqual(queued(partner), ["save MediaItem/m1"])

        // Moved before the queued save went out, with no reconcile between.
        var moved: SyncRecord = media(partner, "m1")!
        moved["tripID"] = .reference("her-trip")
        partner.local.write(moved)
        partner.driver.send()
        owner.driver.fetch()

        XCTAssertEqual(media(owner, "m1")?["tripID"], .reference("t1"))
        XCTAssertEqual(media(owner, "m1")?["timeZoneIdentifier"], .string("Etc/GMT-1"))
        XCTAssertEqual(media(partner, "m1")?["tripID"], .reference("t1"))
    }

    func testAMoveStampedAfterHisChangeSendsNothing() throws {
        try share(partnerRecords: [SyncFixtures.trip("her-trip")])
        var moved: SyncRecord = media(partner, "m1")!
        moved["tripID"] = .reference("her-trip")
        moved["updatedAt"] = .date(SyncFixtures.at(60))
        partner.local.write(moved)
        var his: SyncRecord = media(owner, "m1")!
        his["timeZoneIdentifier"] = .string("Etc/GMT-2")
        his["updatedAt"] = .date(SyncFixtures.at(50))
        owner.edit(his)
        owner.driver.send()
        partner.driver.fetch()

        XCTAssertTrue(partner.coordinator.pending.isEmpty)
        XCTAssertEqual(media(partner, "m1")?["tripID"], .reference("t1"))
    }

    // MARK: His trip missing on her Mac

    func testHisTripMissingHereKeepsHerPhotosInTheZone() throws {
        try share(partnerRecords: [SyncFixtures.trip("her-trip"), SyncFixtures.media("her-1", trip: "her-trip")])
        herPhotoJoins("her-1")
        partner.local.remove(SyncRecordKey(.trip, "t1"))
        partnerReconciles()

        XCTAssertEqual(queued(partner), [])
        XCTAssertNotNil(partner.local.record(for: SyncRecordKey(.trip, "t1")))
        XCTAssertTrue(zoneHas(.mediaItem, "her-1"))
    }

    func testHisTripMissingWithAnEditQueuedComesBack() throws {
        try share()
        var renamed: SyncRecord = partner.local.record(for: SyncRecordKey(.trip, "t1"))!
        renamed["name"] = .string("Renamed here")
        renamed["updatedAt"] = .date(SyncFixtures.at(40))
        partner.edit(renamed)
        partner.local.remove(SyncRecordKey(.trip, "t1"))
        partnerReconciles()
        partner.driver.send()

        XCTAssertNotNil(partner.local.record(for: SyncRecordKey(.trip, "t1")), "his trip comes back")
        XCTAssertNotNil(owner.local.record(for: SyncRecordKey(.trip, "t1")))
        XCTAssertTrue(zoneHas(.trip, "t1"))
    }

    // MARK: His trip stays his

    func testHerMacCannotDeleteHisTrip() throws {
        try share()
        partner.local.remove(SyncRecordKey(.trip, "t1"))
        partnerReconciles()

        XCTAssertEqual(queued(partner), [])
        XCTAssertNotNil(partner.local.record(for: SyncRecordKey(.trip, "t1")), "his trip comes back on her Mac")
        partner.driver.send()
        owner.driver.fetch()
        XCTAssertNotNil(owner.local.record(for: SyncRecordKey(.trip, "t1")))
    }

    func testHerMacCannotDeleteHisTripThroughADeleteHookEither() throws {
        try share()
        partner.delete(SyncRecordKey(.trip, "t1"))
        XCTAssertTrue(partner.coordinator.pending.isEmpty)
        XCTAssertNotNil(partner.local.record(for: SyncRecordKey(.trip, "t1")))
    }

    func testHerMacMergingHisTripIntoHersChangesNothingForHim() throws {
        // "Merge with" picked the wrong way round: his trip into hers.
        try share(partnerRecords: [SyncFixtures.trip("her-trip"), SyncFixtures.media("her-1", trip: "her-trip")])
        for id in ["m1", "m2"] {
            var moved: SyncRecord = media(partner, id)!
            moved["tripID"] = .reference("her-trip")
            moved["updatedAt"] = .date(SyncFixtures.at(70))
            partner.local.write(moved)
        }
        partner.local.remove(SyncRecordKey(.trip, "t1"))
        partnerReconciles()
        partner.driver.send()
        owner.driver.fetch()

        XCTAssertTrue(partner.coordinator.pending.isEmpty)
        XCTAssertNotNil(owner.local.record(for: SyncRecordKey(.trip, "t1")))
        XCTAssertEqual(media(owner, "m1")?["tripID"], .reference("t1"))
        XCTAssertEqual(media(owner, "m2")?["tripID"], .reference("t1"))
        XCTAssertEqual(media(partner, "m1")?["tripID"], .reference("t1"))
    }

    func testTheOwnerStillDeletesHisOwnTrip() throws {
        try share()
        owner.delete(SyncRecordKey(.trip, "t1"))
        XCTAssertEqual(queued(owner), ["delete Trip/t1"])
    }

    // MARK: Her photos leave his Mac when she takes them out

    func testTakingHerPhotoBackOutRemovesItAndHerWordsFromHisMac() throws {
        try share(partnerRecords: [
            SyncFixtures.trip("her-trip"),
            SyncFixtures.media("her-1", trip: "her-trip"),
            SyncFixtures.memory("her-mem", media: "her-1", text: "her words"),
            SyncFixtures.comment("her-c", memory: "her-mem", text: "and a note")
        ])
        herPhotoJoins("her-1")
        XCTAssertEqual(owner.text(of: "her-mem"), "her words")
        var his: SyncRecord = SyncFixtures.memory("his-on-hers", media: "her-1", text: "his reply")
        his["updatedAt"] = .date(SyncFixtures.at(35))
        owner.edit(his)
        owner.driver.send()
        partner.driver.fetch()

        var back: SyncRecord = media(partner, "her-1")!
        back["tripID"] = .reference("her-trip")
        back["updatedAt"] = .date(SyncFixtures.at(80))
        partner.local.write(back)
        partnerReconciles()
        XCTAssertEqual(Set(queued(partner)), ["delete Memory/her-mem", "delete MediaItem/her-1", "delete Comment/her-c"])
        partner.driver.send()
        owner.driver.fetch()

        XCTAssertNil(media(owner, "her-1"))
        XCTAssertNil(owner.text(of: "her-mem"))
        XCTAssertNil(owner.local.record(for: SyncRecordKey(.comment, "her-c")), "her comments leave with it")
        XCTAssertEqual(owner.text(of: "his-on-hers"), "his reply", "her Mac never sends a delete for his words (the app removes them with her photo here)")
        XCTAssertFalse(zoneHas(.mediaItem, "her-1"))
        XCTAssertEqual(media(partner, "her-1")?["tripID"], .reference("her-trip"), "her photo stays on her Mac")
    }

    func testAPhotoTakenOutWhileTheAppWasClosedLeavesAfterARelaunch() throws {
        try share(partnerRecords: [SyncFixtures.trip("her-trip"), SyncFixtures.media("her-1", trip: "her-trip")])
        herPhotoJoins("her-1")
        try partner.coordinator.flush()

        var back: SyncRecord = media(partner, "her-1")!
        back["tripID"] = .reference("her-trip")
        partner.local.write(back)
        let relaunched = SyncCoordinator(
            accounts: partner.coordinator.accounts,
            state: try SyncStateStore(folder: partner.folder),
            database: .sharedDatabase,
            local: partner.local
        )
        let records: [SyncRecord] = Array(partner.local.records.values)
        let keys: Set<SyncRecordKey> = SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: records)
        relaunched.updateSharedKeys(keys)
        XCTAssertNil(relaunched.pending.pending(SyncRecordKey(.mediaItem, "her-1")), "nothing leaves before the first fetch")
        // The first fetch after launch, then the tidy-up it asks for.
        let driver = InMemorySyncDriver(coordinator: relaunched, server: server)
        driver.fetch()
        relaunched.updateSharedKeys(keys)
        relaunched.reconcile(localRecords: records)
        driver.send()

        XCTAssertFalse(zoneHas(.mediaItem, "her-1"))
        XCTAssertTrue(zoneHas(.mediaItem, "m1"), "his photos stay in the zone")
    }

    func testRecomputingHerScopeWithNothingMovedSendsNothing() throws {
        try share(partnerRecords: [SyncFixtures.trip("her-trip"), SyncFixtures.media("her-1", trip: "her-trip")])
        herPhotoJoins("her-1")
        partnerReconciles()
        XCTAssertTrue(partner.coordinator.pending.isEmpty)
        XCTAssertTrue(zoneHas(.mediaItem, "her-1"))
    }

    // MARK: Fixtures for her other words

    private func dayMemory(_ id: String, day: String = "2023-11-14", text: String) -> SyncRecord {
        SyncRecord(type: .collectionMemory, id: id, fields: [
            "scopeRaw": .string("day"), "scopeKey": .string(day), "text": .string(text),
            "sourceNoteID": .reference(SourceNotes.chapters(["t1"])),
            "authorAccountID": .string(SyncAccountMap.localAlias), "createdAt": .date(SyncFixtures.t0),
            "updatedAt": .date(SyncFixtures.t0)
        ])
    }

    private func placeNote(_ id: String, place name: String, text: String) -> SyncRecord {
        SyncRecord(type: .placeNote, id: id, fields: [
            "placeKey": .string(SharingScopeResolver.placeNoteKey(name)), "placeName": .string(name),
            "text": .string(text), "authorAccountID": .string(SyncAccountMap.localAlias),
            "updatedAt": .date(SyncFixtures.t0)
        ])
    }

    private func wholePlaceName(_ place: String, name: String) -> SyncRecord {
        SyncRecord(type: .placeOverride, id: place + ":" + SyncAccountMap.localAlias, fields: [
            "placeID": .reference(place), "accountID": .string(SyncAccountMap.localAlias),
            "nameOverride": .string(name), "updatedAt": .date(SyncFixtures.t0)
        ])
    }

    private func preview(of media: String) -> SyncRecord {
        SyncRecord(type: .previewAsset, id: "preview:" + media, fields: [
            "mediaID": .reference(media), "updatedAt": .date(SyncFixtures.t0)
        ])
    }

    private func chapter(_ id: String, with media: String) -> [SyncRecord] {
        [
            SyncRecord(type: .userGroup, id: id, fields: ["name": .string("Synthetic chapter"), "updatedAt": .date(SyncFixtures.t0)]),
            SyncRecord(type: .userGroupItem, id: id + ":" + media, fields: [
                "groupID": .reference(id), "mediaID": .reference(media), "addedAt": .date(SyncFixtures.t0)
            ])
        ]
    }

    private func deletes(_ device: SimulatedDevice, containing text: String) -> [String] {
        queued(device).filter { (line: String) -> Bool in line.hasPrefix("delete") && line.contains(text) }
    }

    // MARK: The same file on her Mac never touches his records

    func testHisTagChapterAndPreviewOnTheSameFileStayWhenHerScopeIsRecomputed() throws {
        try share(
            partnerRecords: [SyncFixtures.trip("her-trip"), SyncFixtures.media("m1", trip: "her-trip")],
            ownerRecords: [SyncFixtures.tag("tg", name: "beach"), SyncFixtures.mediaTag(media: "m1", tag: "tg"), preview(of: "m1")]
                + chapter("g1", with: "m1")
        )
        partnerReconciles()
        XCTAssertEqual(queued(partner), [], "his tag, chapter row and preview hang off his photo, not hers")
        partner.driver.send()
        owner.driver.fetch()
        XCTAssertTrue(zoneHas(.mediaTag, "m1:tg"))
        XCTAssertTrue(zoneHas(.previewAsset, "preview:m1"))
        XCTAssertTrue(zoneHas(.userGroupItem, "g1:m1"))
        XCTAssertNotNil(owner.local.record(for: SyncRecordKey(.mediaTag, "m1:tg")))
    }

    // MARK: Everything she wrote stays hers when he stops sharing

    /// Her photo in her places three levels deep, with a note about the
    /// day, a note about the place and her own name for it, all joined to
    /// his trip, and his scope recomputed with them in it.
    private func shareHerWholeDay() throws {
        try share(partnerRecords: [
            SyncFixtures.trip("her-trip"),
            SyncFixtures.place("her-city", name: "Her City"),
            SyncFixtures.place("her-area", name: "Her Area", parent: "her-city"),
            SyncFixtures.place("her-spot", name: "Her Spot", parent: "her-area"),
            SyncFixtures.media("her-1", trip: "her-trip", place: "her-spot"),
            dayMemory("her-day", text: "a long walk"),
            placeNote("her-pn", place: "Her Spot", text: "the bench by the water"),
            wholePlaceName("her-spot", name: "Our bench")
        ])
        herPhotoJoins("her-1")
        ownerReconciles()
        XCTAssertTrue(owner.coordinator.pending.isEmpty)
        for (type, id) in [(SyncRecordType.collectionMemory, "her-day"), (.placeNote, "her-pn"), (.place, "her-city")] {
            XCTAssertTrue(zoneHas(type, id), id)
            XCTAssertNotNil(owner.local.record(for: SyncRecordKey(type, id)), id)
        }
    }

    private func assertHerWordsStayedHers(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(server.recordCount, 0, "nothing is left in the zone", file: file, line: line)
        XCTAssertNotNil(media(partner, "her-1"), file: file, line: line)
        XCTAssertEqual(partner.local.record(for: SyncRecordKey(.collectionMemory, "her-day"))?["text"], .string("a long walk"), file: file, line: line)
        XCTAssertEqual(partner.local.record(for: SyncRecordKey(.placeNote, "her-pn"))?["text"], .string("the bench by the water"), file: file, line: line)
        XCTAssertEqual(partner.local.record(for: SyncRecordKey(.placeOverride, "her-spot:" + SyncAccountMap.localAlias))?["nameOverride"], .string("Our bench"), file: file, line: line)
        XCTAssertNil(owner.local.record(for: SyncRecordKey(.collectionMemory, "her-day")), "her words leave his Mac", file: file, line: line)
        XCTAssertNil(owner.local.record(for: SyncRecordKey(.placeNote, "her-pn")), file: file, line: line)
        XCTAssertNil(media(owner, "her-1"), file: file, line: line)
    }

    func testUnsharingAfterARecomputeKeepsHerDayPlaceNotesAndPlaceName() throws {
        try shareHerWholeDay()
        sharedTrips = []
        ownerReconciles()
        XCTAssertEqual(deletes(owner, containing: "her-day") + deletes(owner, containing: "her-pn") + deletes(owner, containing: "her-1"), [], "his Mac never takes her words out")
        owner.driver.send()
        partnerCatchesUp()
        assertHerWordsStayedHers()
    }

    func testDeletingHisTripAfterARecomputeKeepsHerWordsToo() throws {
        try shareHerWholeDay()
        for id in ["m1", "m2", "her-1"] {
            var moved: SyncRecord = media(owner, id)!
            moved["tripID"] = nil
            moved["updatedAt"] = .date(SyncFixtures.at(90))
            owner.local.write(moved)
        }
        owner.local.remove(SyncRecordKey(.trip, "t1"))
        ownerReconciles()
        owner.driver.send()
        partnerCatchesUp()
        assertHerWordsStayedHers()
    }

    func testHisOwnWordsOnHerPhotoStayWithHerPhoto() throws {
        try share(partnerRecords: [
            SyncFixtures.trip("her-trip"),
            SyncFixtures.media("her-1", trip: "her-trip"),
            SyncFixtures.memory("her-mem", media: "her-1", text: "her words")
        ])
        herPhotoJoins("her-1")
        owner.edit(SyncFixtures.memory("his-on-hers", media: "her-1", text: "his reply", at: 35))
        owner.edit(SyncFixtures.favorite(media: "her-1", on: true, at: 35))
        owner.edit(SyncFixtures.comment("his-c", memory: "her-mem", text: "a note from him", at: 36))
        owner.driver.send()
        partner.driver.fetch()
        ownerReconciles()
        XCTAssertEqual(partner.text(of: "his-on-hers"), "his reply")

        sharedTrips = []
        ownerReconciles()
        XCTAssertEqual(queued(owner).filter { (line: String) -> Bool in line.contains("her-") || line.contains("his-on-hers") || line.contains("his-c") }, [], "nothing on her photo is deleted from the zone")
        // Her photo leaves his Mac; his words on it stay, here and in the zone.
        XCTAssertNil(owner.local.record(for: SyncRecordKey(.mediaItem, "her-1")))
        XCTAssertEqual(owner.text(of: "his-on-hers"), "his reply")
        owner.driver.send()
        partnerCatchesUp()

        XCTAssertEqual(partner.text(of: "his-on-hers"), "his reply", "his words stay with her photo on her Mac")
        XCTAssertNotNil(partner.local.record(for: SyncRecordKey(.comment, "his-c")))
        XCTAssertEqual(partner.text(of: "her-mem"), "her words")
        XCTAssertFalse(zoneHas(.mediaItem, "her-1"), "her Mac took her photo out")
        XCTAssertTrue(zoneHas(.memory, "his-on-hers"))

        // His Mac deletes nothing.
        ownerReconciles()
        XCTAssertEqual(queued(owner), [])
        XCTAssertEqual(owner.text(of: "his-on-hers"), "his reply")
        XCTAssertTrue(owner.coordinator.isInZone(SyncRecordKey(.memory, "his-on-hers")), "known to be there still")
    }

    func testTheSameFileJoinedThenUnsharedKeepsHerWordsOnHerMac() throws {
        try share(partnerRecords: [
            SyncFixtures.trip("her-trip"),
            SyncFixtures.media("m1", trip: "her-trip"),
            SyncFixtures.memory("her-words", media: "m1", text: "now for both of us")
        ])
        herPhotoJoins("m1")
        partner.local.ownImports = ["m1"]
        partner.driver.sync()
        ownerReconciles()
        XCTAssertEqual(owner.text(of: "her-words"), "now for both of us")

        sharedTrips = []
        ownerReconciles()
        XCTAssertEqual(deletes(owner, containing: "her-words"), [])
        owner.driver.send()
        partnerCatchesUp()

        XCTAssertEqual(partner.text(of: "her-words"), "now for both of us", "her words on that file stay hers")
        XCTAssertEqual(owner.text(of: "her-words"), "now for both of us", "and stay on his photo, as the app says")
        XCTAssertEqual(server.recordCount, 0)
    }

    // MARK: Undone before her Mac heard of it

    func testSharingTheTripAgainBringsHerPhotoAndWordsBack() throws {
        try share(partnerRecords: [
            SyncFixtures.trip("her-trip"),
            SyncFixtures.media("her-1", trip: "her-trip"),
            SyncFixtures.memory("her-mem", media: "her-1", text: "her words")
        ])
        herPhotoJoins("her-1")
        owner.edit(SyncFixtures.memory("his-on-hers", media: "her-1", text: "his reply", at: 35))
        owner.driver.send()
        partner.driver.fetch()
        ownerReconciles()
        sharedTrips = []
        ownerReconciles()
        owner.driver.send()
        XCTAssertNil(media(owner, "her-1"))

        sharedTrips = ["t1"]
        ownerReconciles()
        owner.driver.send()
        partnerCatchesUp()

        XCTAssertEqual(media(owner, "her-1")?["tripID"], .reference("t1"), "her photo is back in his trip")
        XCTAssertEqual(owner.text(of: "her-mem"), "her words")
        XCTAssertEqual(owner.text(of: "his-on-hers"), "his reply", "his words on it come back too")
        XCTAssertTrue(zoneHas(.mediaItem, "her-1"))
        XCTAssertEqual(media(partner, "her-1")?["tripID"], .reference("t1"))
        ownerReconciles()
        XCTAssertTrue(owner.coordinator.pending.isEmpty, "nothing more to do")
    }

    /// He deletes his words on her photo, then unshares the trip before his
    /// Mac sent the delete, and shares it again. The delete goes out: his
    /// words stay deleted when her photo comes back, and leave her Mac.
    func testHisWordsDeletedJustBeforeHeUnsharesStayDeletedWhenHeSharesAgain() throws {
        try share(partnerRecords: [
            SyncFixtures.trip("her-trip"),
            SyncFixtures.media("her-1", trip: "her-trip"),
            SyncFixtures.memory("her-mem", media: "her-1", text: "her words")
        ])
        herPhotoJoins("her-1")
        owner.edit(SyncFixtures.memory("his-on-hers", media: "her-1", text: "his reply", at: 35))
        owner.driver.send()
        partner.driver.fetch()
        ownerReconciles()
        XCTAssertEqual(partner.text(of: "his-on-hers"), "his reply")

        owner.local.remove(SyncRecordKey(.memory, "his-on-hers"))
        ownerReconciles()
        sharedTrips = []
        ownerReconciles()
        owner.driver.send()
        XCTAssertFalse(zoneHas(.memory, "his-on-hers"), "his delete went out")
        XCTAssertTrue(zoneHas(.mediaItem, "her-1"), "her photo waits in the zone for her Mac")

        sharedTrips = ["t1"]
        ownerReconciles()
        owner.driver.send()
        partnerCatchesUp()

        XCTAssertEqual(media(owner, "her-1")?["tripID"], .reference("t1"), "her photo is back in his trip")
        XCTAssertEqual(owner.text(of: "her-mem"), "her words")
        XCTAssertNil(owner.text(of: "his-on-hers"), "his words he deleted stay deleted")
        XCTAssertNil(partner.text(of: "his-on-hers"), "and leave her Mac")
        XCTAssertEqual(partner.text(of: "her-mem"), "her words")
        ownerReconciles()
        XCTAssertTrue(owner.coordinator.pending.isEmpty, "nothing more to do")
    }

    func testUndoingTheTripDeleteBeforeItWentOutKeepsEverything() throws {
        try share(partnerRecords: [
            SyncFixtures.trip("her-trip"),
            SyncFixtures.media("her-1", trip: "her-trip"),
            SyncFixtures.memory("her-mem", media: "her-1", text: "her words")
        ])
        herPhotoJoins("her-1")
        ownerReconciles()
        let before: [SyncRecord] = ["m1", "m2"].map { media(owner, $0)! }
        let trip: SyncRecord = owner.local.record(for: SyncRecordKey(.trip, "t1"))!

        for record in before {
            var moved: SyncRecord = record
            moved["tripID"] = nil
            owner.local.write(moved)
        }
        var herMoved: SyncRecord = media(owner, "her-1")!
        herMoved["tripID"] = nil
        owner.local.write(herMoved)
        owner.local.remove(trip.key)
        ownerReconciles()
        XCTAssertNil(media(owner, "her-1"))

        // Undo, before anything was sent.
        owner.local.write(trip)
        for record in before { owner.local.write(record) }
        ownerReconciles()
        XCTAssertEqual(queued(owner), [], "the trip's removal never goes out")
        XCTAssertEqual(media(owner, "her-1")?["tripID"], .reference("t1"))
        XCTAssertEqual(owner.text(of: "her-mem"), "her words")
        owner.driver.send()
        partnerCatchesUp()
        XCTAssertTrue(zoneHas(.trip, "t1"))
        XCTAssertTrue(zoneHas(.mediaItem, "her-1"))
    }

    // MARK: After a relaunch

    func testAMergeQueuedBeforeQuittingStillGoesOutAfterARelaunch() throws {
        sharedTrips = ["t1", "t3"]
        try share(
            partnerRecords: [SyncFixtures.trip("her-trip"), SyncFixtures.media("her-1", trip: "her-trip")],
            ownerRecords: [SyncFixtures.trip("t3", name: "Second shared trip"), SyncFixtures.media("m3", trip: "t3")]
        )
        herPhotoJoins("her-1")
        ownerReconciles()
        for id in ["m1", "m2", "her-1"] {
            var moved: SyncRecord = media(owner, id)!
            moved["tripID"] = .reference("t3")
            moved["updatedAt"] = .date(SyncFixtures.at(90))
            owner.local.write(moved)
        }
        owner.local.remove(SyncRecordKey(.trip, "t1"))
        ownerReconciles()
        XCTAssertTrue(queued(owner).contains("save MediaItem/her-1"))
        try owner.coordinator.flush()

        // She changes her photo meanwhile; his Mac relaunches and hears of
        // it before its first scope update. The merge waits for selection.
        var edited: SyncRecord = media(partner, "her-1")!
        edited["timeZoneIdentifier"] = .string("Etc/GMT-1")
        edited["updatedAt"] = .date(SyncFixtures.at(95))
        partner.edit(edited)
        partner.driver.send()
        let relaunched = SyncCoordinator(
            accounts: owner.coordinator.accounts,
            state: try SyncStateStore(folder: owner.folder),
            database: .privateDatabase,
            local: owner.local
        )
        let driver = InMemorySyncDriver(coordinator: relaunched, server: server)
        driver.fetch()
        XCTAssertEqual(media(owner, "her-1")?["tripID"], .reference("t3"), "the merge is not undone by her change")
        XCTAssertFalse(relaunched.outgoingBatch().contains { $0.change.operation == .save })
        relaunched.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(sharedTrips),
                                                                     records: Array(owner.local.records.values)))
        driver.send()

        let zone: SyncRecord? = server.record(type: .mediaItem, recordName: SyncRecordName.make(type: .mediaItem, id: "her-1"))
        XCTAssertEqual(zone?["tripID"], .reference("t3"))
        XCTAssertEqual(zone?["timeZoneIdentifier"], .string("Etc/GMT-1"))
    }

    // MARK: Only whole-trip changes move her photo on his Mac

    func testHisMacCannotMoveHerPhotoIntoAnotherSharedTripByHand() throws {
        sharedTrips = ["t1", "t3"]
        try share(
            partnerRecords: [SyncFixtures.trip("her-trip"), SyncFixtures.media("her-1", trip: "her-trip")],
            ownerRecords: [SyncFixtures.trip("t3", name: "Second shared trip"), SyncFixtures.media("m3", trip: "t3")]
        )
        herPhotoJoins("her-1")
        var moved: SyncRecord = media(owner, "her-1")!
        moved["tripID"] = .reference("t3")
        moved["updatedAt"] = .date(SyncFixtures.at(60))
        owner.local.write(moved)
        ownerReconciles()

        XCTAssertEqual(queued(owner), [])
        XCTAssertEqual(media(owner, "her-1")?["tripID"], .reference("t1"), "t1 is still here and shared: her photo stays in it")
    }

    // MARK: Purged on his Mac

    func testHisMacPurgingHerPhotoLeavesHerTagsInTheZone() throws {
        try share(partnerRecords: [
            SyncFixtures.trip("her-trip"),
            SyncFixtures.media("her-1", trip: "her-trip"),
            SyncFixtures.tag("tg", name: "beach"),
            SyncFixtures.mediaTag(media: "her-1", tag: "tg")
        ])
        herPhotoJoins("her-1")
        ownerReconciles()
        XCTAssertNotNil(owner.local.record(for: SyncRecordKey(.mediaTag, "her-1:tg")))

        // The purge takes the photo and, with it, its tag rows.
        owner.local.remove(SyncRecordKey(.mediaItem, "her-1"))
        owner.local.remove(SyncRecordKey(.mediaTag, "her-1:tg"))
        ownerReconciles()

        XCTAssertEqual(queued(owner), [])
        XCTAssertTrue(zoneHas(.mediaTag, "her-1:tg"))
        XCTAssertTrue(zoneHas(.mediaItem, "her-1"))
    }

    func testHisMacStillTakesATagOffHerPhoto() throws {
        try share(partnerRecords: [
            SyncFixtures.trip("her-trip"),
            SyncFixtures.media("her-1", trip: "her-trip"),
            SyncFixtures.tag("tg", name: "beach"),
            SyncFixtures.mediaTag(media: "her-1", tag: "tg")
        ])
        herPhotoJoins("her-1")
        owner.local.remove(SyncRecordKey(.mediaTag, "her-1:tg"))
        ownerReconciles()

        XCTAssertEqual(queued(owner), ["delete MediaTag/her-1:tg"], "the photo is still here: the tag was taken off it")
        owner.driver.send()
        partner.driver.fetch()
        XCTAssertNil(partner.local.record(for: SyncRecordKey(.mediaTag, "her-1:tg")))
    }

    // MARK: Merging on her Mac keeps his photo's trip

    func testAConflictNeverCarriesHerMoveOfHisPhoto() throws {
        try share(partnerRecords: [SyncFixtures.trip("her-trip")])
        var edited: SyncRecord = media(partner, "m1")!
        edited["timeZoneIdentifier"] = .string("Etc/GMT-1")
        edited["updatedAt"] = .date(SyncFixtures.at(40))
        partner.edit(edited)
        let change: SyncPendingChange = try XCTUnwrap(partner.coordinator.pending.nextBatch().first)

        var his: SyncRecord = media(owner, "m1")!
        his["timeZoneIdentifier"] = .string("Etc/GMT-2")
        his["updatedAt"] = .date(SyncFixtures.at(50))
        owner.edit(his)
        owner.driver.send()

        // Moved on her Mac while her save was out, then the server says no.
        var moved: SyncRecord = media(partner, "m1")!
        moved["tripID"] = .reference("her-trip")
        partner.local.write(moved)
        let name: String = SyncRecordName.make(type: .mediaItem, id: "m1")
        let onServer: SyncRecord = try XCTUnwrap(server.record(type: .mediaItem, recordName: name))
        let result: SyncMergeResult? = partner.coordinator.saveConflicted(change, serverRecord: onServer, recordName: name, systemFields: nil)

        XCTAssertEqual(result?.merged["tripID"], .reference("t1"))
        XCTAssertEqual(media(partner, "m1")?["tripID"], .reference("t1"))
    }

    // MARK: Her notes wait while his trip is only missing on her Mac

    func testHerDayNoteStaysInTheZoneWhileHisTripIsOnlyMissingHere() throws {
        try share(partnerRecords: [
            SyncFixtures.trip("her-trip"),
            SyncFixtures.media("her-1", trip: "her-trip"),
            dayMemory("her-day", text: "a long walk")
        ])
        herPhotoJoins("her-1")
        XCTAssertTrue(zoneHas(.collectionMemory, "her-day"))
        partner.local.remove(SyncRecordKey(.trip, "t1"))
        partnerReconciles()

        XCTAssertEqual(queued(partner), [])
        XCTAssertTrue(zoneHas(.collectionMemory, "her-day"))
    }

    // MARK: Her Mac before the whole zone has arrived

    func testHerSecondMacTakesNothingOutWhileTheZoneIsStillArriving() throws {
        try share(partnerRecords: [
            SyncFixtures.trip("her-trip"),
            SyncFixtures.media("her-1", trip: "her-trip"),
            dayMemory("her-day", text: "a long walk")
        ])
        herPhotoJoins("her-1")
        partner.edit(SyncFixtures.memory("her-on-his", media: "m1", text: "her words on his photo"))
        partnerReconciles()
        partner.driver.send()

        // Her second Mac has heard of her own photo and words, not yet of
        // his trip and photos, and reconciles in between.
        let second = try SimulatedDevice(account: SyncFixtures.partnerAccount, partner: SyncFixtures.ownerAccount, server: server, database: .sharedDatabase)
        second.coordinator.zoneIsComplete = false
        for (type, id) in [(SyncRecordType.mediaItem, "her-1"), (.collectionMemory, "her-day"), (.memory, "her-on-his")] {
            let name: String = SyncRecordName.make(type: type, id: id)
            let record: SyncRecord = try XCTUnwrap(server.record(type: type, recordName: name))
            second.coordinator.fetched(record, recordName: name, systemFields: nil)
        }
        let records: [SyncRecord] = Array(second.local.records.values)
        second.coordinator.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips([]), records: records))
        second.coordinator.reconcile(localRecords: records)

        XCTAssertTrue(second.coordinator.pending.isEmpty, "nothing of hers leaves the zone on a partial view")
        XCTAssertTrue(second.coordinator.waitedForWholeZone, "the app tidies again once the zone is all here")
    }

    // MARK: A day leaving his scope and coming back

    func testHerDayNoteStaysOnHisMacWhenHisDayLeavesAndComesBack() throws {
        try share(partnerRecords: [
            SyncFixtures.trip("her-trip"),
            SyncFixtures.media("her-1", trip: "her-trip"),
            dayMemory("her-day", text: "a long walk")
        ])
        herPhotoJoins("her-1")
        ownerReconciles()
        XCTAssertEqual(owner.local.record(for: SyncRecordKey(.collectionMemory, "her-day"))?["text"], .string("a long walk"))

        // He moves his photos of that day out of the shared trip, then back.
        let before: [SyncRecord] = ["m1", "m2"].map { media(owner, $0)! }
        owner.local.write(SyncFixtures.trip("his-other"))
        for record in before {
            var moved: SyncRecord = record
            moved["tripID"] = .reference("his-other")
            owner.local.write(moved)
        }
        ownerReconciles()
        for record in before { owner.local.write(record) }
        ownerReconciles()
        owner.driver.send()
        partnerCatchesUp()

        XCTAssertEqual(owner.local.record(for: SyncRecordKey(.collectionMemory, "her-day"))?["text"], .string("a long walk"), "her note was never his to take away")
        XCTAssertTrue(zoneHas(.collectionMemory, "her-day"))
    }

    // MARK: Previews come back with her photo

    func testHerPreviewStaysHereWhileHerPhotoIsSetAside() throws {
        try share(partnerRecords: [
            SyncFixtures.trip("her-trip"),
            SyncFixtures.media("her-1", trip: "her-trip"),
            preview(of: "her-1")
        ])
        herPhotoJoins("her-1")
        ownerReconciles()
        let previewKey = SyncRecordKey(.previewAsset, "preview:her-1")
        XCTAssertNotNil(owner.local.record(for: previewKey))

        sharedTrips = []
        ownerReconciles()
        XCTAssertNil(media(owner, "her-1"))
        XCTAssertNotNil(owner.local.record(for: previewKey), "the preview file stays for the photo's return")
        sharedTrips = ["t1"]
        ownerReconciles()

        XCTAssertNotNil(media(owner, "her-1"))
        XCTAssertTrue(owner.coordinator.isInZone(previewKey), "nothing of it was let go")
        XCTAssertEqual(queued(owner), [])
        XCTAssertTrue(zoneHas(.previewAsset, "preview:her-1"))
    }

    // MARK: A hand move just before quitting

    func testAHandMoveMadeJustBeforeQuittingIsUndoneAtRelaunch() throws {
        sharedTrips = ["t1", "t3"]
        try share(
            partnerRecords: [SyncFixtures.trip("her-trip"), SyncFixtures.media("her-1", trip: "her-trip")],
            ownerRecords: [SyncFixtures.trip("t3", name: "Second shared trip"), SyncFixtures.media("m3", trip: "t3")]
        )
        herPhotoJoins("her-1")
        ownerReconciles()
        try owner.coordinator.state.saveSettings(SyncStateStore.Settings(scope: .selectedTrips(["t1", "t3"]), role: .owner))
        try owner.coordinator.flush()

        // Moved by hand and quit before any reconcile; her change arrives
        // first after the relaunch.
        var moved: SyncRecord = media(owner, "her-1")!
        moved["tripID"] = .reference("t3")
        owner.local.write(moved)
        var edited: SyncRecord = media(partner, "her-1")!
        edited["timeZoneIdentifier"] = .string("Etc/GMT-1")
        edited["updatedAt"] = .date(SyncFixtures.at(95))
        partner.edit(edited)
        partner.driver.send()
        let relaunched = SyncCoordinator(
            accounts: owner.coordinator.accounts,
            state: try SyncStateStore(folder: owner.folder),
            database: .privateDatabase,
            local: owner.local
        )
        let driver = InMemorySyncDriver(coordinator: relaunched, server: server)
        driver.fetch()
        driver.send()

        XCTAssertEqual(media(owner, "her-1")?["tripID"], .reference("t1"), "t1 is still here and shared")
        let zone: SyncRecord? = server.record(type: .mediaItem, recordName: SyncRecordName.make(type: .mediaItem, id: "her-1"))
        XCTAssertEqual(zone?["tripID"], .reference("t1"))
    }

    // MARK: What his words hang off, deleted or taken out

    func testHisPurgeOfHerDeletedPhotoKeepsHisWordsWithHerPhoto() throws {
        try share(partnerRecords: [SyncFixtures.trip("her-trip"), SyncFixtures.media("her-1", trip: "her-trip")])
        herPhotoJoins("her-1")
        owner.edit(SyncFixtures.memory("his-on-hers", media: "her-1", text: "his words", at: 35))
        owner.driver.send()
        partner.driver.fetch()
        ownerReconciles()

        var deleted: SyncRecord = media(partner, "her-1")!
        deleted["deletedAt"] = .date(SyncFixtures.at(40))
        deleted["deletedBy"] = .string(SyncAccountMap.localAlias)
        deleted["updatedAt"] = .date(SyncFixtures.at(40))
        partner.edit(deleted)
        partner.driver.send()
        owner.driver.fetch()

        // He empties Recently Deleted: the photo and its memories go here.
        owner.local.remove(SyncRecordKey(.mediaItem, "her-1"))
        owner.local.remove(SyncRecordKey(.memory, "his-on-hers"))
        ownerReconciles()
        XCTAssertEqual(queued(owner), [], "nothing on her photo is deleted from the zone")
        owner.driver.send()

        // She puts her photo back.
        var restored: SyncRecord = media(partner, "her-1")!
        restored["deletedAt"] = nil
        restored["deletedBy"] = nil
        restored["updatedAt"] = .date(SyncFixtures.at(50))
        partner.edit(restored)
        partner.driver.sync()
        XCTAssertEqual(partner.text(of: "his-on-hers"), "his words", "his words stay with her photo")
    }

    func testHisMacDeletesNothingOfHisWhenSheDeletesHerPhotoForGood() throws {
        try share(partnerRecords: [SyncFixtures.trip("her-trip"), SyncFixtures.media("her-1", trip: "her-trip")])
        herPhotoJoins("her-1")
        owner.edit(SyncFixtures.memory("his-on-hers", media: "her-1", text: "his words", at: 35))
        owner.driver.send()
        partner.driver.fetch()
        ownerReconciles()
        herPhotoGoesToRecentlyDeleted("her-1", at: 40)
        ownerReconciles()

        // She empties Recently Deleted; the app deletes the photo's
        // memories with it on both Macs.
        partner.local.remove(SyncRecordKey(.mediaItem, "her-1"))
        partner.local.remove(SyncRecordKey(.memory, "his-on-hers"))
        partnerReconciles()
        partner.driver.send()
        owner.driver.fetch()
        owner.local.remove(SyncRecordKey(.memory, "his-on-hers"))
        ownerReconciles()

        XCTAssertEqual(queued(owner), [], "his Mac cannot tell a photo deleted for good from one taken out")
        XCTAssertFalse(zoneHas(.mediaItem, "her-1"))
        XCTAssertNil(partner.text(of: "his-on-hers"))
        XCTAssertNil(owner.text(of: "his-on-hers"))
    }

    func testHerPhotoMovedIntoAnotherSharedTripBringsItsWordsBack() throws {
        sharedTrips = ["t1", "t3"]
        try share(
            partnerRecords: [
                SyncFixtures.trip("her-trip"),
                SyncFixtures.media("her-1", trip: "her-trip"),
                SyncFixtures.memory("her-mem", media: "her-1", text: "her words")
            ],
            ownerRecords: [SyncFixtures.trip("t3", name: "Second shared trip"), SyncFixtures.media("m3", trip: "t3")]
        )
        herPhotoJoins("her-1")
        owner.edit(SyncFixtures.memory("his-on-hers", media: "her-1", text: "his words", at: 35))
        owner.driver.send()
        partner.driver.fetch()
        ownerReconciles()

        // He stops sharing t1; before her Mac hears of it she moves her
        // photo into t3, which he still shares.
        sharedTrips = ["t3"]
        ownerReconciles()
        owner.driver.send()
        XCTAssertEqual(owner.text(of: "his-on-hers"), "his words")
        var moved: SyncRecord = media(partner, "her-1")!
        moved["tripID"] = .reference("t3")
        moved["updatedAt"] = .date(SyncFixtures.at(60))
        partner.local.write(moved)
        partnerReconciles()
        partner.driver.send()
        owner.driver.fetch()
        ownerReconciles()

        XCTAssertEqual(media(owner, "her-1")?["tripID"], .reference("t3"))
        XCTAssertEqual(owner.text(of: "his-on-hers"), "his words", "his words come back with her photo")
        XCTAssertEqual(owner.text(of: "her-mem"), "her words", "and hers")
        XCTAssertEqual(queued(owner).filter { (line: String) -> Bool in line.hasPrefix("delete") }, [])

        // A relaunch finds everything in place.
        try owner.coordinator.flush()
        let relaunched = SyncCoordinator(
            accounts: owner.coordinator.accounts,
            state: try SyncStateStore(folder: owner.folder),
            database: .privateDatabase,
            local: owner.local
        )
        let records: [SyncRecord] = Array(owner.local.records.values)
        relaunched.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(sharedTrips), records: records))
        relaunched.reconcile(localRecords: records)
        XCTAssertFalse(relaunched.pending.nextBatch().contains { (change: SyncPendingChange) -> Bool in change.operation == .delete })
    }

    func testHisWordsStayWithHerPhotoWhenSheTakesItBackOut() throws {
        try share(partnerRecords: [
            SyncFixtures.trip("her-trip"),
            SyncFixtures.media("her-1", trip: "her-trip"),
            SyncFixtures.memory("her-mem", media: "her-1", text: "her words")
        ])
        herPhotoJoins("her-1")
        owner.edit(SyncFixtures.memory("his-on-hers", media: "her-1", text: "his words", at: 35))
        owner.driver.send()
        partner.driver.fetch()
        ownerReconciles()

        // She takes her photo back into her own trip.
        var back: SyncRecord = media(partner, "her-1")!
        back["tripID"] = .reference("her-trip")
        back["updatedAt"] = .date(SyncFixtures.at(60))
        partner.local.write(back)
        partnerReconciles()
        partner.driver.send()
        owner.driver.fetch()
        // The app deletes the photo's memories with it on his Mac.
        owner.local.remove(SyncRecordKey(.memory, "his-on-hers"))
        ownerReconciles()

        XCTAssertEqual(queued(owner), [], "his Mac deletes nothing on her photo")
        owner.driver.send()
        partner.driver.sync()
        XCTAssertTrue(zoneHas(.memory, "his-on-hers"))
        XCTAssertEqual(partner.text(of: "his-on-hers"), "his words", "his words stay with her photo on her Mac")
        XCTAssertEqual(partner.text(of: "her-mem"), "her words")
        XCTAssertFalse(owner.coordinator.isInZone(SyncRecordKey(.memory, "his-on-hers")))
    }

    // MARK: Fifth review

    private func herPhotoGoesToRecentlyDeleted(_ id: String, at seconds: Double) {
        var deleted: SyncRecord = media(partner, id)!
        deleted["deletedAt"] = .date(SyncFixtures.at(seconds))
        deleted["deletedBy"] = .string(SyncAccountMap.localAlias)
        deleted["updatedAt"] = .date(SyncFixtures.at(seconds))
        partner.edit(deleted)
        partner.driver.send()
        owner.driver.fetch()
    }

    private func revision(_ id: String, memory: String, text: String) -> SyncRecord {
        SyncRecord(type: .memoryRevision, id: id, fields: [
            "memoryID": .reference(memory),
            "text": .string(text),
            "editedBy": .string(SyncAccountMap.localAlias),
            "editedAt": .date(SyncFixtures.at(36)),
            "baseRevision": .int(1)
        ])
    }

    func testHisEarlierVersionAndReplyUnderHisMemoryStayWhenSheTakesHerPhotoOut() throws {
        try share(partnerRecords: [SyncFixtures.trip("her-trip"), SyncFixtures.media("her-1", trip: "her-trip")])
        herPhotoJoins("her-1")
        owner.edit(SyncFixtures.memory("his-on-hers", media: "her-1", text: "his words v2", at: 35))
        owner.edit(revision("his-rev", memory: "his-on-hers", text: "his words v1"))
        owner.edit(SyncFixtures.comment("his-c", memory: "his-on-hers", text: "and a p.s.", at: 37))
        owner.driver.send()
        partner.driver.fetch()
        partnerReconciles()
        partner.driver.send()
        owner.driver.fetch()
        ownerReconciles()

        var back: SyncRecord = media(partner, "her-1")!
        back["tripID"] = .reference("her-trip")
        back["updatedAt"] = .date(SyncFixtures.at(60))
        partner.local.write(back)
        partnerReconciles()
        partner.driver.send()
        owner.driver.fetch()
        // The app deletes the photo's memories, and their earlier
        // versions, with it; comments stay.
        owner.local.remove(SyncRecordKey(.memory, "his-on-hers"))
        owner.local.remove(SyncRecordKey(.memoryRevision, "his-rev"))
        ownerReconciles()

        XCTAssertEqual(queued(owner), [])
        owner.driver.send()
        partner.driver.sync()
        XCTAssertNotNil(partner.local.record(for: SyncRecordKey(.memoryRevision, "his-rev")))
        XCTAssertNotNil(partner.local.record(for: SyncRecordKey(.comment, "his-c")))
        XCTAssertEqual(partner.text(of: "his-on-hers"), "his words v2")
    }

    func testHisReplyStaysWhenHerMemoryLeavesBeforeHerPhoto() throws {
        try share(partnerRecords: [
            SyncFixtures.trip("her-trip"),
            SyncFixtures.media("her-1", trip: "her-trip"),
            SyncFixtures.memory("her-mem", media: "her-1", text: "her words")
        ])
        herPhotoJoins("her-1")
        owner.edit(SyncFixtures.comment("his-c", memory: "her-mem", text: "his reply", at: 35))
        owner.driver.send()
        partner.driver.fetch()
        partnerReconciles()
        ownerReconciles()

        var back: SyncRecord = media(partner, "her-1")!
        back["tripID"] = .reference("her-trip")
        back["updatedAt"] = .date(SyncFixtures.at(60))
        partner.local.write(back)
        partnerReconciles()
        // Her first send holds only the memory's removal; his Mac fetches
        // in between.
        for outgoing in partner.coordinator.outgoingBatch(limit: 1) {
            guard case .delete(let type, let name, let change) = outgoing else { continue }
            XCTAssertTrue(server.delete(type, recordName: name))
            partner.coordinator.didDelete(change)
        }
        owner.driver.fetch()
        ownerReconciles()
        XCTAssertEqual(queued(owner), [])
        partner.driver.send()
        owner.driver.fetch()
        ownerReconciles()
        owner.driver.send()
        partner.driver.sync()

        XCTAssertTrue(zoneHas(.comment, "his-c"))
        XCTAssertNotNil(partner.local.record(for: SyncRecordKey(.comment, "his-c")))
    }

    func testHisWordsSurviveAnUnshareWhileHerPhotoIsInRecentlyDeleted() throws {
        try share(partnerRecords: [SyncFixtures.trip("her-trip"), SyncFixtures.media("her-1", trip: "her-trip")])
        herPhotoJoins("her-1")
        owner.edit(SyncFixtures.memory("his-on-hers", media: "her-1", text: "his words", at: 35))
        owner.driver.send()
        partner.driver.fetch()
        ownerReconciles()
        herPhotoGoesToRecentlyDeleted("her-1", at: 40)
        ownerReconciles()

        sharedTrips = []
        ownerReconciles()
        owner.driver.send()
        partner.driver.fetch()
        partnerReconciles()
        partner.driver.send()
        owner.driver.fetch()
        ownerReconciles()
        XCTAssertEqual(queued(owner), [])
        owner.driver.send()
        partner.driver.sync()

        XCTAssertNotNil(media(partner, "her-1"), "still in her Recently Deleted")
        XCTAssertEqual(partner.text(of: "his-on-hers"), "his words")
    }

    func testBothPurgingHerPhotoDeletesNothingOfHisOnTheWay() throws {
        try share(partnerRecords: [SyncFixtures.trip("her-trip"), SyncFixtures.media("her-1", trip: "her-trip")])
        herPhotoJoins("her-1")
        owner.edit(SyncFixtures.memory("his-on-hers", media: "her-1", text: "his words", at: 35))
        owner.driver.send()
        partner.driver.fetch()
        ownerReconciles()
        herPhotoGoesToRecentlyDeleted("her-1", at: 40)
        ownerReconciles()

        owner.local.remove(SyncRecordKey(.mediaItem, "her-1"))
        owner.local.remove(SyncRecordKey(.memory, "his-on-hers"))
        ownerReconciles()
        owner.driver.send()
        partner.local.remove(SyncRecordKey(.mediaItem, "her-1"))
        partner.local.remove(SyncRecordKey(.memory, "his-on-hers"))
        partnerReconciles()
        partner.driver.send()
        owner.driver.fetch()
        ownerReconciles()

        XCTAssertEqual(queued(owner), [])
        XCTAssertFalse(zoneHas(.mediaItem, "her-1"))
        XCTAssertNil(owner.text(of: "his-on-hers"))
        XCTAssertNil(partner.text(of: "his-on-hers"))
    }

    // MARK: Sixth review

    func testHisPlaceAndTripNotesMadeFromANoteOnHerPhotoStayHis() throws {
        try share(partnerRecords: [SyncFixtures.trip("her-trip"), SyncFixtures.media("her-1", trip: "her-trip")])
        herPhotoJoins("her-1")
        owner.edit(SyncRecord(type: .photoNote, id: "his-note", fields: [
            "mediaID": .reference("her-1"), "authorAccountID": .string(SyncAccountMap.localAlias),
            "text": .string("a note under her photo"), "createdAt": .date(SyncFixtures.t0), "updatedAt": .date(SyncFixtures.t0)
        ]))
        var placeText: SyncRecord = placeNote("his-pn", place: "Old Town", text: "years of his words about this place")
        placeText["sourceNoteID"] = .reference("his-note")
        owner.edit(placeText)
        // The words that lost a conflict between two of his Macs.
        var kept: SyncRecord = SyncMerger.keptRevision(of: placeText, text: "his older words about this place")
        kept["editedBy"] = .string(SyncAccountMap.localAlias)
        owner.edit(kept)
        owner.edit(SyncRecord(type: .collectionMemory, id: "his-trip-line", fields: [
            "scopeRaw": .string("trip"), "scopeKey": .string("t1"), "text": .string("his line about his trip"),
            "authorAccountID": .string(SyncAccountMap.localAlias), "createdAt": .date(SyncFixtures.t0),
            "sourceNoteID": .reference("his-note"), "updatedAt": .date(SyncFixtures.t0)
        ]))
        ownerReconciles()
        owner.driver.send()
        partner.driver.fetch()

        sharedTrips = []
        ownerReconciles()
        owner.driver.send()
        XCTAssertNotNil(owner.local.record(for: SyncRecordKey(.placeNote, "his-pn")), "his place note stays on his Mac")
        XCTAssertNotNil(owner.local.record(for: kept.key), "with its earlier version")
        XCTAssertNotNil(owner.local.record(for: SyncRecordKey(.collectionMemory, "his-trip-line")))

        partnerCatchesUp()
        ownerReconciles()
        owner.driver.send()
        try owner.coordinator.flush()
        let relaunched = SyncCoordinator(
            accounts: owner.coordinator.accounts,
            state: try SyncStateStore(folder: owner.folder),
            database: .privateDatabase,
            local: owner.local
        )
        let records: [SyncRecord] = Array(owner.local.records.values)
        relaunched.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(sharedTrips), records: records))
        relaunched.reconcile(localRecords: records)
        InMemorySyncDriver(coordinator: relaunched, server: server).send()

        XCTAssertNotNil(owner.local.record(for: SyncRecordKey(.placeNote, "his-pn")), "and after a relaunch")
        XCTAssertNotNil(owner.local.record(for: kept.key))
        XCTAssertNotNil(owner.local.record(for: SyncRecordKey(.collectionMemory, "his-trip-line")))
    }

    func testHisPlaceNoteFromANoteOnHisUnsharedPhotoLeavesWhenHeUnsharesBeforeQuitting() throws {
        try share(ownerRecords: [
            SyncFixtures.place("p1", name: "Old Town"),
            SyncFixtures.trip("t9"), SyncFixtures.media("m9", trip: "t9")
        ])
        var m1: SyncRecord = media(owner, "m1")!
        m1["placeID"] = .reference("p1")
        owner.edit(m1)
        owner.edit(SyncRecord(type: .photoNote, id: "his-own-note", fields: [
            "mediaID": .reference("m9"), "authorAccountID": .string(SyncAccountMap.localAlias),
            "text": .string("a note under his unshared photo"), "createdAt": .date(SyncFixtures.t0), "updatedAt": .date(SyncFixtures.t0)
        ]))
        var fromNote: SyncRecord = placeNote("his-pn", place: "Old Town", text: "his words about the place")
        // An earlier version sent it: only new words wait for their source.
        owner.edit(fromNote)
        owner.edit(placeNote("his-pn2", place: "Old Town", text: "typed by hand"))
        ownerReconciles()
        owner.driver.send()
        XCTAssertTrue(zoneHas(.placeNote, "his-pn"))
        XCTAssertTrue(zoneHas(.placeNote, "his-pn2"))
        fromNote["sourceNoteID"] = .reference("his-own-note")
        owner.edit(fromNote)
        ownerReconciles()
        owner.driver.send()
        XCTAssertTrue(zoneHas(.placeNote, "his-pn"), "what is there stays while the place is shared")

        // He unshares and the app quits before the scope update runs.
        try owner.coordinator.flush()
        sharedTrips = []
        let relaunched = SyncCoordinator(
            accounts: owner.coordinator.accounts,
            state: try SyncStateStore(folder: owner.folder),
            database: .privateDatabase,
            local: owner.local
        )
        let records: [SyncRecord] = Array(owner.local.records.values)
        relaunched.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(sharedTrips), records: records))
        relaunched.reconcile(localRecords: records)
        InMemorySyncDriver(coordinator: relaunched, server: server).send()
        XCTAssertFalse(zoneHas(.placeNote, "his-pn2"))
        XCTAssertFalse(zoneHas(.placeNote, "his-pn"), "made from a note or typed, his place note leaves")
        XCTAssertNotNil(owner.local.record(for: SyncRecordKey(.placeNote, "his-pn")))
    }

    func testHerMacWaitsForTheWholeZoneOnlyWhenSomethingWouldLeave() throws {
        try share(partnerRecords: [SyncFixtures.trip("her-trip"), SyncFixtures.media("her-1", trip: "her-trip")])
        herPhotoJoins("her-1")

        // A scope update during a fetch, with nothing to take out.
        partner.coordinator.zoneIsComplete = false
        partnerReconciles()
        XCTAssertFalse(partner.coordinator.waitedForWholeZone, "no tidy-up is asked for when nothing would leave")

        // Her photo back in her own trip: it waits for the fetch to end.
        var back: SyncRecord = media(partner, "her-1")!
        back["tripID"] = .reference("her-trip")
        partner.local.write(back)
        partnerReconciles()
        XCTAssertTrue(partner.coordinator.waitedForWholeZone)
        XCTAssertNil(partner.coordinator.pending.pending(SyncRecordKey(.mediaItem, "her-1")).flatMap { (change: SyncPendingChange) -> SyncPendingChange? in change.operation == .delete ? change : nil })
        partner.coordinator.zoneIsComplete = true
        partner.coordinator.waitedForWholeZone = false
        partnerReconciles()
        partner.driver.send()
        XCTAssertFalse(zoneHas(.mediaItem, "her-1"))
    }

    // MARK: Eighth review

    func testHisHandMoveOfHerPhotoKeepsHisPlaceNoteMadeFromHisNoteOnIt() throws {
        try share(partnerRecords: [SyncFixtures.trip("her-trip"), SyncFixtures.media("her-1", trip: "her-trip")])
        herPhotoJoins("her-1")
        owner.edit(SyncRecord(type: .photoNote, id: "his-note", fields: [
            "mediaID": .reference("her-1"), "authorAccountID": .string(SyncAccountMap.localAlias),
            "text": .string("a note under her photo"), "createdAt": .date(SyncFixtures.t0), "updatedAt": .date(SyncFixtures.t0)
        ]))
        var placeText: SyncRecord = placeNote("his-pn", place: "Old Town", text: "years of his words about this place")
        placeText["sourceNoteID"] = .reference("his-note")
        owner.edit(placeText)
        ownerReconciles()
        owner.driver.send()
        partner.driver.fetch()
        XCTAssertNotNil(partner.local.record(for: SyncRecordKey(.placeNote, "his-pn")))

        var moved: SyncRecord = media(owner, "her-1")!
        moved["tripID"] = nil
        moved["updatedAt"] = .date(SyncFixtures.at(60))
        owner.local.write(moved)
        ownerReconciles()
        XCTAssertEqual(queued(owner), [], "a hand move that is undone sends nothing")
        XCTAssertEqual(media(owner, "her-1")?["tripID"], .reference("t1"))
        owner.driver.send()
        partner.driver.fetch()
        XCTAssertNotNil(partner.local.record(for: SyncRecordKey(.placeNote, "his-pn")), "his words stay on her Mac")
    }

    func testHerHandMoveOfHisPhotoKeepsHerPlaceNoteMadeFromHerNoteOnIt() throws {
        try share(partnerRecords: [SyncFixtures.trip("her-trip")])
        partner.edit(SyncRecord(type: .photoNote, id: "her-note", fields: [
            "mediaID": .reference("m1"), "authorAccountID": .string(SyncAccountMap.localAlias),
            "text": .string("a note under his photo"), "createdAt": .date(SyncFixtures.t0), "updatedAt": .date(SyncFixtures.t0)
        ]))
        var placeText: SyncRecord = placeNote("her-pn", place: "Old Town", text: "her words about this place")
        placeText["sourceNoteID"] = .reference("her-note")
        partner.edit(placeText)
        partnerReconciles()
        partner.driver.send()
        owner.driver.fetch()
        XCTAssertNotNil(owner.local.record(for: SyncRecordKey(.placeNote, "her-pn")))

        var moved: SyncRecord = media(partner, "m1")!
        moved["tripID"] = .reference("her-trip")
        moved["updatedAt"] = .date(SyncFixtures.at(40))
        partner.local.write(moved)
        partnerReconciles()
        XCTAssertEqual(queued(partner), [], "a hand move that is undone sends nothing")
        XCTAssertEqual(media(partner, "m1")?["tripID"], .reference("t1"))
        partner.driver.send()
        owner.driver.fetch()
        XCTAssertNotNil(owner.local.record(for: SyncRecordKey(.placeNote, "her-pn")), "her words stay on his Mac")
    }
}
