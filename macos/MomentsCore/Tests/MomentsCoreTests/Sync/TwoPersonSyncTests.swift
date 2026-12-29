import Foundation
import XCTest
@testable import MomentsCore

final class SharingScopeResolverTests: XCTestCase {
    private func library() -> [SyncRecord] {
        var spot: SyncRecord = SyncFixtures.place("p-spot", name: "Synthetic Spot", parent: "p-city")
        spot["kindRaw"] = .string("spot")
        let city: SyncRecord = SyncFixtures.place("p-city", name: "Synthetic City")
        let otherPlace: SyncRecord = SyncFixtures.place("p-other", name: "Elsewhere")
        let placeNote = SyncRecord(type: .placeNote, id: "pn1", fields: [
            "placeKey": .string("synthetic spot"), "placeName": .string("Synthetic Spot"),
            "text": .string("a quiet corner"), "authorAccountID": .string(SyncAccountMap.localAlias),
            "updatedAt": .date(SyncFixtures.t0)
        ])
        let privateNote = SyncRecord(type: .placeNote, id: "pn2", fields: [
            "placeKey": .string("elsewhere"), "text": .string("not shared"),
            "authorAccountID": .string(SyncAccountMap.localAlias), "updatedAt": .date(SyncFixtures.t0)
        ])
        let dayMemory = SyncRecord(type: .collectionMemory, id: "cm-day", fields: [
            "scopeRaw": .string("day"), "scopeKey": .string("2023-11-14"), "text": .string("a day"),
            "authorAccountID": .string(SyncAccountMap.localAlias), "updatedAt": .date(SyncFixtures.t0)
        ])
        let tripMemory = SyncRecord(type: .collectionMemory, id: "cm-t2", fields: [
            "scopeRaw": .string("trip"), "scopeKey": .string("t2"), "text": .string("other trip"),
            "authorAccountID": .string(SyncAccountMap.localAlias), "updatedAt": .date(SyncFixtures.t0)
        ])
        let revision = SyncRecord(type: .memoryRevision, id: "rev1", fields: [
            "memoryID": .reference("mem1"), "text": .string("older words"), "editedAt": .date(SyncFixtures.t0)
        ])
        let chapter = SyncRecord(type: .userGroup, id: "g1", fields: ["name": .string("Synthetic chapter"), "updatedAt": .date(SyncFixtures.t0)])
        let chapterItem = SyncRecord(type: .userGroupItem, id: "gi1", fields: [
            "groupID": .reference("g1"), "mediaID": .reference("m1"), "addedAt": .date(SyncFixtures.t0)
        ])
        return [
            SyncFixtures.trip("t1"), SyncFixtures.trip("t2"),
            spot, city, otherPlace,
            SyncFixtures.media("m1", trip: "t1", place: "p-spot"),
            SyncFixtures.media("m2", trip: "t2", place: "p-other", day: "2024-01-01"),
            SyncFixtures.media("m3", trip: nil),
            SyncFixtures.memory("mem1", media: "m1", text: "shared words"),
            SyncFixtures.memory("mem2", media: "m2", text: "private words"),
            SyncFixtures.tag("tg1", name: "Beach"), SyncFixtures.tag("tg2", name: "Unused"),
            SyncFixtures.mediaTag(media: "m1", tag: "tg1"), SyncFixtures.mediaTag(media: "m2", tag: "tg2"),
            SyncFixtures.favorite(media: "m1", on: true), SyncFixtures.favorite(media: "m2", on: true),
            placeNote, privateNote, dayMemory, tripMemory, revision, chapter, chapterItem
        ]
    }

    func testOnlyTheChosenTripAndWhatHangsOffItAreShared() {
        let keys: Set<SyncRecordKey> = SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: library())
        let names: [String] = keys.sorted().map(\.description)
        XCTAssertEqual(names, [
            "Place/p-city", "Place/p-spot", "Tag/tg1", "UserGroup/g1",
            "Trip/t1",
            "MediaItem/m1",
            "Favorite/m1:local-me", "MediaTag/m1:tg1", "Memory/mem1", "UserGroupItem/gi1",
            "CollectionMemory/cm-day", "MemoryRevision/rev1", "PlaceNote/pn1"
        ])
    }

    func testWholeLibraryIncludesEverything() {
        let records: [SyncRecord] = library()
        XCTAssertEqual(SharingScopeResolver.includedKeys(scope: .wholeLibrary, records: records).count, records.count)
    }

    func testNoTripsSharesNothing() {
        XCTAssertTrue(SharingScopeResolver.includedKeys(scope: .selectedTrips([]), records: library()).isEmpty)
    }

    func testScopeEditing() {
        let scope: SharingScope = SharingScope.selectedTrips(["t1"]).adding(tripID: "t2").removing(tripID: "t1")
        XCTAssertEqual(scope, .selectedTrips(["t2"]))
        XCTAssertTrue(SharingScope.wholeLibrary.contains(tripID: "anything"))
    }
}

/// Two people, three Macs (the owner has two), one shared zone.
final class TwoPersonSyncTests: XCTestCase {
    private var server: InMemorySyncServer!
    private var owner: SimulatedDevice!
    private var partner: SimulatedDevice!

    override func setUpWithError() throws {
        server = InMemorySyncServer()
        let records: [SyncRecord] = [
            SyncFixtures.trip("t1", name: "Shared trip"), SyncFixtures.trip("t2", name: "Private trip"),
            SyncFixtures.place("p-city", name: "Synthetic City"),
            SyncFixtures.place("p-spot", name: "Synthetic Spot", parent: "p-city"),
            SyncFixtures.media("m1", trip: "t1", place: "p-spot"),
            SyncFixtures.media("m2", trip: "t2"),
            SyncFixtures.memory("mem1", media: "m1", text: "his words"),
            SyncFixtures.memory("mem2", media: "m2", text: "private words"),
            SyncFixtures.tag("tg1", name: "Beach"),
            SyncFixtures.mediaTag(media: "m1", tag: "tg1"),
            SyncFixtures.favorite(media: "m1", on: true)
        ]
        owner = try SimulatedDevice(account: SyncFixtures.ownerAccount, partner: SyncFixtures.partnerAccount, server: server, database: .privateDatabase, records: records)
        partner = try SimulatedDevice(account: SyncFixtures.partnerAccount, partner: SyncFixtures.ownerAccount, server: server, database: .sharedDatabase)
        owner.coordinator.updateSharedKeys(sharedKeys(of: owner, trips: ["t1"]))
        owner.driver.send()
        partner.driver.fetch()
        partner.coordinator.updateSharedKeys(sharedKeys(of: partner, trips: tripIDs(of: partner)))
    }

    private func sharedKeys(of device: SimulatedDevice, trips: Set<String>) -> Set<SyncRecordKey> {
        SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: Array(device.local.records.values))
    }

    private func tripIDs(of device: SimulatedDevice) -> Set<String> {
        Set(device.local.records.keys.filter { $0.type == .trip }.map(\.id))
    }

    /// Her Mac hears of his changes and does what the app does a moment
    /// later: recompute her scope, reconcile and send.
    private func partnerCatchesUp() {
        partner.driver.fetch()
        partner.coordinator.updateSharedKeys(sharedKeys(of: partner, trips: tripIDs(of: partner)))
        let records: [SyncRecord] = Array(partner.local.records.values)
        partner.coordinator.reconcile(localRecords: records)
        partner.driver.send()
    }

    func testPartnerReceivesOnlyTheSharedTrip() {
        XCTAssertEqual(server.recordCount, 8)
        let received: [String] = partner.local.records.keys.sorted().map(\.description)
        XCTAssertEqual(received, [
            "Place/p-city", "Place/p-spot", "Tag/tg1", "Trip/t1", "MediaItem/m1",
            "Favorite/m1:" + SyncFixtures.ownerAccount, "MediaTag/m1:tg1", "Memory/mem1"
        ])
        let memory: SyncRecord? = partner.local.record(for: SyncRecordKey(.memory, "mem1"))
        XCTAssertEqual(memory?["authorAccountID"], .string(SyncFixtures.ownerAccount))
        XCTAssertEqual(partner.coordinator.accounts.role(of: memory?["authorAccountID"]?.stringValue), .partner)
        XCTAssertNil(memory?[SyncSchema.idField])
        XCTAssertTrue(partner.coordinator.pending.isEmpty, "receiving must not queue anything to send back")
    }

    func testPartnersNewMemoryReachesTheOwnerUnderHerName() {
        partner.edit(SyncFixtures.memory("her-mem", media: "m1", text: "her words", at: 50))
        XCTAssertEqual(partner.coordinator.pending.count, 1, "a memory on a shared photo is shared at once")
        partner.driver.send()
        owner.driver.fetch()

        let seen: SyncRecord? = owner.local.record(for: SyncRecordKey(.memory, "her-mem"))
        XCTAssertEqual(seen?["text"], .string("her words"))
        XCTAssertEqual(seen?["authorAccountID"], .string(SyncFixtures.partnerAccount))
        XCTAssertEqual(owner.coordinator.accounts.role(of: SyncFixtures.partnerAccount), .partner)
        XCTAssertFalse(owner.coordinator.accounts.canEdit(seen!))
    }

    func testNobodyCanSendChangesToTheOtherPersonsMemory() {
        var hers: SyncRecord = partner.local.record(for: SyncRecordKey(.memory, "mem1"))!
        hers["text"] = .string("tampered")
        partner.edit(hers)
        XCTAssertTrue(partner.coordinator.pending.isEmpty)
        partner.driver.send()
        owner.driver.fetch()
        XCTAssertEqual(owner.text(of: "mem1"), "his words")
    }

    func testFirstMemoryUploadIsCancelledWhenTripIsUnsharedBeforeBatch() {
        var memory = SyncFixtures.memory("pending-unshare", media: "m1", text: "first words")
        owner.edit(memory)
        memory["text"] = .string("changed private words")
        owner.edit(memory)
        owner.coordinator.updateSharedKeys(sharedKeys(of: owner, trips: []))
        owner.coordinator.reconcile(localRecords: Array(owner.local.records.values))
        let batch = owner.coordinator.outgoingBatch(markInFlight: false)
        XCTAssertFalse(batch.contains { if case .save(let record, _, _, _) = $0 { return record.type == .memory }; return false })
    }

    func testFirstMemoryUploadIsCancelledWhenPhotoMovesToPrivateTripBeforeBatch() {
        let memory = SyncFixtures.memory("pending-move", media: "m1", text: "private words")
        owner.edit(memory)
        var photo = owner.local.record(for: SyncRecordKey(.mediaItem, "m1"))!
        photo["tripID"] = .reference("t2")
        owner.edit(photo)
        owner.coordinator.updateSharedKeys(sharedKeys(of: owner, trips: ["t1"]))
        owner.coordinator.reconcile(localRecords: Array(owner.local.records.values))
        let batch = owner.coordinator.outgoingBatch(markInFlight: false)
        XCTAssertFalse(batch.contains { if case .save(let record, _, _, _) = $0 { return record.key == SyncRecordKey(.memory, "pending-move") }; return false })
    }

    func testFirstMemoryUploadAcknowledgedAfterUnshareProducesDeleteAndReshareRestoresIt() {
        let key = SyncRecordKey(.memory, "pending-flight")
        owner.edit(SyncFixtures.memory(key.id, media: "m1", text: "first words"))
        let firstBatch = owner.coordinator.outgoingBatch()
        let sent = firstBatch.compactMap { item -> (SyncRecord, SyncPendingChange, String, Data?)? in
            if case .save(let record, let name, let fields, let change) = item, record.key == key { return (record, change, name, fields) }
            return nil
        }.first!
        owner.coordinator.updateSharedKeys(sharedKeys(of: owner, trips: []))
        owner.coordinator.reconcile(localRecords: Array(owner.local.records.values))
        owner.coordinator.didSave(sent.1, serverRecord: sent.0, recordName: sent.2, systemFields: sent.3)
        let afterAck = owner.coordinator.outgoingBatch(markInFlight: false)
        XCTAssertTrue(afterAck.contains { if case .delete(.memory, _, let change) = $0 { return change.key == key }; return false })

        owner.coordinator.updateSharedKeys(sharedKeys(of: owner, trips: ["t1"]))
        owner.coordinator.reconcile(localRecords: Array(owner.local.records.values))
        XCTAssertFalse(owner.coordinator.outgoingBatch(markInFlight: false).contains { if case .delete(.memory, _, let change) = $0 { return change.key == key }; return false })
    }


    private func uploadFirstMemory(on device: SimulatedDevice) throws
        -> (record: SyncRecord, name: String, fields: Data, change: SyncPendingChange) {
        let memory = SyncFixtures.memory("draft", media: "m1", text: "shared")
        device.edit(memory)
        device.coordinator.updateSharedKeys(sharedKeys(of: device, trips: ["t1"]))
        for item in device.coordinator.outgoingBatch() {
            guard case let .save(record, name, fields, change) = item, change.key == memory.key,
                  case let .saved(stored, tag)? = server.save(record, recordName: name, systemFields: fields)
            else { continue }
            return (stored, name, tag, change)
        }
        throw FixtureError.missingUpload
    }

    private enum FixtureError: Error { case missingUpload }

    private func unshare() {
        owner.coordinator.updateSharedKeys(sharedKeys(of: owner, trips: []))
        owner.coordinator.reconcile(localRecords: Array(owner.local.records.values))
    }

    private func checkEcho(beforeAck: Bool) throws {
        let sent = try uploadFirstMemory(on: owner)
        unshare()
        owner.edit(SyncFixtures.memory("draft", media: "m1", text: "private", at: 120))
        func echo() {
            owner.coordinator.fetched(sent.record, recordName: sent.name, systemFields: sent.fields)
        }
        if beforeAck { echo() }
        owner.coordinator.didSave(sent.change, serverRecord: sent.record, recordName: sent.name, systemFields: sent.fields)
        if !beforeAck { echo() }
        unshare()
        XCTAssertEqual(owner.coordinator.pending.pending(sent.change.key)?.operation, .delete)
        owner.driver.send()
        XCTAssertNil(server.record(type: .memory, recordName: sent.name))
        XCTAssertEqual(owner.text(of: "draft"), "private")
        owner.edit(SyncFixtures.memory("draft", media: "m1", text: "still private", at: 180))
        unshare()
        XCTAssertTrue(owner.coordinator.outgoingBatch().isEmpty)
    }

    func testFirstUploadEchoBeforeAcknowledgementDoesNotRestoreMembership() throws {
        try checkEcho(beforeAck: true)
    }

    func testFirstUploadEchoAfterAcknowledgementDoesNotRestoreMembership() throws {
        try checkEcho(beforeAck: false)
    }

    func testFirstUploadConflictAfterExitRemovesOnlyTheSharedCopy() throws {
        let sent = try uploadFirstMemory(on: owner)
        // The response was lost. Retry without a change tag, then unshare
        // before the conflict callback arrives.
        guard case let .conflict(current, tag)? = server.save(sent.record, recordName: sent.name, systemFields: nil)
        else { return XCTFail("Expected a conflict on the first write's retry") }
        unshare()
        owner.local.write(SyncFixtures.memory("draft", media: "m1", text: "private", at: 120))
        owner.coordinator.saveConflicted(sent.change, serverRecord: current, recordName: sent.name, systemFields: tag)
        owner.coordinator.outgoingBatch(markInFlight: false)
        XCTAssertEqual(owner.coordinator.pending.pending(sent.change.key)?.operation, .delete)
        owner.driver.send()
        XCTAssertNil(server.record(type: .memory, recordName: sent.name))
        XCTAssertEqual(owner.text(of: "draft"), "private")
    }

    func testFirstUploadConflictWithPartnerWordsCannotDeleteThem() throws {
        let sent = try uploadFirstMemory(on: owner)
        unshare()
        var theirs = sent.record
        theirs["authorAccountID"] = .string(SyncFixtures.partnerAccount)
        owner.coordinator.saveConflicted(sent.change, serverRecord: theirs, recordName: sent.name, systemFields: sent.fields)
        XCTAssertNil(owner.coordinator.pending.pending(sent.change.key))
    }

    func testReshareBeforeAckKeepsNewerEditAndDispatchesIt() throws {
        let sent = try uploadFirstMemory(on: owner)
        unshare()
        owner.local.write(SyncFixtures.memory("draft", media: "m1", text: "shared again", at: 180))
        owner.coordinator.updateSharedKeys(sharedKeys(of: owner, trips: ["t1"]))
        let newer = try XCTUnwrap(owner.coordinator.pending.pending(sent.change.key))
        XCTAssertGreaterThan(newer.sequence, sent.change.sequence)
        owner.coordinator.didSave(sent.change, serverRecord: sent.record, recordName: sent.name, systemFields: sent.fields)
        XCTAssertEqual(owner.coordinator.pending.pending(sent.change.key), newer)
        owner.driver.send()
        XCTAssertEqual(server.record(type: .memory, recordName: sent.name)?["text"], .string("shared again"))
    }

    func testSecondExitBeforeFirstAcknowledgementStillRemovesServerCopy() throws {
        let sent = try uploadFirstMemory(on: owner)
        unshare()
        owner.coordinator.updateSharedKeys(sharedKeys(of: owner, trips: ["t1"]))
        unshare()
        owner.coordinator.didSave(sent.change, serverRecord: sent.record, recordName: sent.name, systemFields: sent.fields)
        owner.driver.send()
        XCTAssertNil(server.record(type: .memory, recordName: sent.name))
    }

    func testFirstPartnerUploadWhileTripIsTemporarilyMissing() throws {
        let sent = try uploadFirstMemory(on: partner)
        partner.coordinator.zoneIsComplete = false
        let trip = SyncRecordKey(.trip, "t1")
        partner.local.remove(trip)
        partner.coordinator.updateSharedKeys(sharedKeys(of: partner, trips: []))
        partner.coordinator.reconcile(localRecords: Array(partner.local.records.values))
        XCTAssertNotNil(partner.local.record(for: trip))
        partner.coordinator.didSave(sent.change, serverRecord: sent.record, recordName: sent.name, systemFields: sent.fields)
        partner.driver.send()
        XCTAssertNotNil(server.record(type: .memory, recordName: sent.name))
    }

    func testDirectAdditionAcknowledgedBeforeNextScopeLeavesWithItsPhoto() throws {
        let memory = SyncFixtures.memory("fast", media: "m1", text: "shared")
        owner.edit(memory)
        owner.driver.send()
        XCTAssertTrue(owner.coordinator.isInZone(memory.key))
        owner.edit(SyncFixtures.memory("fast", media: "m1", text: "private", at: 100))
        unshare()
        XCTAssertEqual(owner.coordinator.pending.pending(memory.key)?.operation, .delete)
    }

    private func queueConflictRevision() throws -> SyncRecord {
        let second = try SimulatedDevice(account: SyncFixtures.ownerAccount, partner: SyncFixtures.partnerAccount,
                                         server: server, database: .privateDatabase)
        second.driver.fetch()
        second.coordinator.updateSharedKeys(sharedKeys(of: second, trips: ["t1"]))
        second.edit(SyncFixtures.memory("mem1", media: "m1", text: "winning edit", at: 120))
        second.driver.send()
        owner.edit(SyncFixtures.memory("mem1", media: "m1", text: "lost words", at: 60))
        let merges = owner.driver.fetch()
        return try XCTUnwrap(merges.flatMap(\.keptRevisions).first)
    }

    func testSharedConflictRevisionReachesPartnerOnSamePass() throws {
        let revision = try queueConflictRevision()
        owner.driver.send()
        partner.driver.fetch()
        XCTAssertEqual(partner.local.record(for: revision.key)?["text"], .string("lost words"))
    }

    func testSharedConflictRevisionStaysPrivateWhenParentLeavesBeforeSend() throws {
        let revision = try queueConflictRevision()
        XCTAssertTrue(owner.coordinator.pending.hasPendingSave(revision.key))
        unshare()
        owner.driver.send()
        XCTAssertTrue(server.records(of: .memoryRevision).isEmpty)
        XCTAssertNotNil(owner.local.record(for: revision.key))
    }

    private func checkServerMove(conflict: Bool, deferDestination: Bool = false) throws {
        let sync = owner.coordinator
        func resolve(_ trips: Set<String>) {
            sync.updateSharedKeys(sharedKeys(of: owner, trips: trips))
            sync.reconcile(localRecords: Array(owner.local.records.values))
        }
        resolve(["t1", "t2"])
        owner.driver.send()
        let photo = SyncFixtures.media("transition", trip: "t1")
        owner.local.write(photo)
        resolve(["t1", "t2"])
        let batch = sync.outgoingBatch()
        guard case let .save(record, name, fields, change)? = batch.first, change.key == photo.key,
              case let .saved(first, tag)? = server.save(record, recordName: name, systemFields: fields)
        else { return XCTFail("Missing first photo upload") }
        var other = first
        other["tripID"] = .reference("t2")
        other["updatedAt"] = .date(SyncFixtures.at(200))
        guard case let .saved(moved, nextTag)? = server.save(other, recordName: name, systemFields: tag)
        else { return XCTFail("Missing server move") }
        resolve(deferDestination ? [] : ["t2"])
        if conflict {
            guard case let .conflict(current, currentTag)? = server.save(first, recordName: name, systemFields: nil)
            else { return XCTFail("Retry should conflict") }
            sync.saveConflicted(change, serverRecord: current, recordName: name, systemFields: currentTag)
        } else {
            sync.fetched(moved, recordName: name, systemFields: nextTag)
        }
        XCTAssertNil(sync.pending.pending(photo.key))
        if deferDestination {
            XCTAssertNotNil(sync.pending.exitedWrites?[photo.key])
            XCTAssertEqual(owner.local.record(for: photo.key)?["tripID"], .reference("t1"))
        }
        resolve(["t2"])
        XCTAssertNil(sync.pending.pending(photo.key), "A server move needs no upload on the next pass")
        XCTAssertNil(sync.pending.exitedWrites?[photo.key])
        XCTAssertEqual(owner.local.record(for: photo.key)?["tripID"], .reference("t2"))
        owner.driver.send()
        XCTAssertEqual(server.record(type: .mediaItem, recordName: name)?["tripID"], .reference("t2"))
    }

    func testRetryConflictKeepsMoveIntoRemainingSharedTrip() throws {
        try checkServerMove(conflict: true)
    }

    func testFetchKeepsMoveIntoRemainingSharedTrip() throws {
        try checkServerMove(conflict: false)
    }

    func testUndecidedServerMoveWaitsForDestination() throws {
        try checkServerMove(conflict: false, deferDestination: true)
    }

    private func checkRestart(drainParents: Bool) throws {
        owner.driver.fetch()
        let token = owner.driver.token
        let sent = try uploadFirstMemory(on: owner)
        let key = sent.change.key
        unshare()
        owner.local.write(SyncFixtures.memory("draft", media: "m1", text: "private", at: 120))
        try owner.coordinator.flush(force: true)
        let reopened = try SimulatedDevice(account: SyncFixtures.ownerAccount, partner: SyncFixtures.partnerAccount,
            server: server, database: .privateDatabase, records: Array(owner.local.records.values), stateFolder: owner.folder)
        let sync = reopened.coordinator
        let transport = InMemorySyncDriver(coordinator: sync, server: server, token: token)
        func resolve(_ trips: Set<String>) {
            sync.updateSharedKeys(sharedKeys(of: reopened, trips: trips))
            sync.reconcile(localRecords: Array(reopened.local.records.values))
        }
        let evidence = try XCTUnwrap(sync.pending.exitedWrites?[key])
        XCTAssertEqual(evidence.sequence, sent.change.sequence)
        XCTAssertEqual(evidence.anchor, SyncRecordKey(.mediaItem, "m1"))
        XCTAssertEqual(sync.pending, owner.coordinator.pending)
        resolve([])
        if drainParents { sendParentDeletes(sync) }
        transport.fetch()
        resolve([])
        XCTAssertEqual(reopened.text(of: key.id), "private")
        XCTAssertEqual(sync.pending.pending(key)?.operation, .delete)
        try sync.flush(force: true)
        XCTAssertEqual(sync.state.loadPending().exitedWrites?[key], evidence)
        transport.send()
        try sync.flush(force: true)
        XCTAssertNil(sync.state.loadPending().exitedWrites)
        XCTAssertNil(server.record(type: .memory, recordName: sent.name))
        reopened.edit(SyncFixtures.memory("draft", media: "m1", text: "later private", at: 180))
        resolve([])
        XCTAssertTrue(sync.outgoingBatch().isEmpty)
        resolve(["t1"])
        transport.send()
        XCTAssertEqual(server.record(type: .memory, recordName: sent.name)?["text"], .string("later private"))
    }

    func testReloadedExitProtectsPrivateEditsThroughDelayedFetch() throws {
        try checkRestart(drainParents: false)
    }

    func testReloadedExitSurvivesSendingParentDeletesBeforeFetch() throws {
        try checkRestart(drainParents: true)
    }

    func testReshareClearsDurableExitBeforeCallback() throws {
        let sent = try uploadFirstMemory(on: owner)
        unshare()
        try owner.coordinator.flush(force: true)
        XCTAssertNotNil(owner.coordinator.state.loadPending().exitedWrites?[sent.change.key])
        owner.coordinator.updateSharedKeys(sharedKeys(of: owner, trips: ["t1"]))
        try owner.coordinator.flush(force: true)
        XCTAssertNil(owner.coordinator.state.loadPending().exitedWrites)
    }

    func testEchoThenGoneKeepsPrivateRowAndClearsExit() throws {
        let sent = try uploadFirstMemory(on: owner)
        unshare()
        owner.local.write(SyncFixtures.memory("draft", media: "m1", text: "private", at: 120))
        owner.coordinator.fetched(sent.record, recordName: sent.name, systemFields: sent.fields)
        owner.coordinator.saveFailedBecauseRecordIsGone(sent.change)
        XCTAssertEqual(owner.text(of: "draft"), "private")
        XCTAssertNil(owner.coordinator.pending.pending(sent.change.key))
        XCTAssertNil(owner.coordinator.pending.exitedWrites)
    }

    func testOldPendingFileLoadsWithoutEvidence() throws {
        let legacy = Data(#"{"entries":[],"nextSequence":42}"#.utf8)
        try legacy.write(to: owner.folder.appendingPathComponent("pending.json"))
        var queue = owner.coordinator.state.loadPending()
        XCTAssertNil(queue.exitedWrites)
        let key = SyncRecordKey(.memory, "legacy")
        queue.enqueueSave(key)
        XCTAssertEqual(queue.pending(key)?.sequence, 42)
    }

    private func refresh(_ device: SimulatedDevice, trips: Set<String> = ["t1"]) {
        device.coordinator.updateSharedKeys(sharedKeys(of: device, trips: trips))
        device.coordinator.reconcile(localRecords: Array(device.local.records.values))
    }

    private func reopenOwner() throws -> SimulatedDevice {
        try owner.coordinator.flush(force: true)
        return try SimulatedDevice(account: SyncFixtures.ownerAccount, partner: SyncFixtures.partnerAccount,
            server: server, database: .privateDatabase, records: Array(owner.local.records.values), stateFolder: owner.folder)
    }

    private enum PhotoResponse { case echo, ackThenEcho, restartThenEcho }

    private func checkPrivatePhotoMove(_ response: PhotoResponse) throws {
        let photo = SyncFixtures.media("uploaded", trip: "t1")
        owner.local.write(photo)
        refresh(owner)
        guard case let .save(record, name, fields, change)? = owner.coordinator.outgoingBatch().first,
              change.key == photo.key,
              case let .saved(first, tag)? = server.save(record, recordName: name, systemFields: fields)
        else { return XCTFail("Missing first photo upload") }
        var moved = photo
        moved["tripID"] = .reference("t2")
        moved["updatedAt"] = .date(SyncFixtures.at(400))
        owner.local.write(moved)
        let note = SyncFixtures.memory("private-child", media: photo.id, text: "private", at: 500)
        owner.local.write(note)
        refresh(owner)
        let device: SimulatedDevice = response == .restartThenEcho ? try reopenOwner() : owner
        refresh(device)
        let sync = device.coordinator
        if response == .ackThenEcho {
            sync.didSave(change, serverRecord: first, recordName: name, systemFields: tag)
        }
        sync.fetched(first, recordName: name, systemFields: tag)
        refresh(device)
        XCTAssertEqual(sync.pending.pending(photo.key)?.operation, .delete)
        XCTAssertNil(sync.pending.pending(note.key))
        device.driver.send()
        XCTAssertEqual(device.local.record(for: photo.key)?["tripID"], .reference("t2"))
        XCTAssertEqual(device.text(of: note.id), "private")
        XCTAssertNil(server.record(type: .mediaItem, recordName: name))
        XCTAssertFalse(server.records(of: .memory).contains { $0.key == note.key })
    }

    func testOriginalPhotoEchoCannotExposePrivateChild() throws {
        try checkPrivatePhotoMove(.echo)
    }

    func testOriginalPhotoAckThenEchoCannotExposePrivateChild() throws {
        try checkPrivatePhotoMove(.ackThenEcho)
    }

    func testOriginalPhotoEchoAfterRestartCannotExposePrivateChild() throws {
        try checkPrivatePhotoMove(.restartThenEcho)
    }

    func testReparentedMemoryRetainsPrivateWordsOnOriginalEcho() throws {
        let first = try uploadFirstMemory(on: owner)
        owner.local.write(SyncFixtures.memory("draft", media: "m2", text: "edited privately", at: 500))
        refresh(owner)
        owner.coordinator.fetched(first.record, recordName: first.name, systemFields: first.fields)
        refresh(owner)
        owner.driver.send()
        XCTAssertEqual(owner.text(of: "draft"), "edited privately")
        XCTAssertEqual(owner.local.record(for: first.change.key)?["mediaID"], .reference("m2"))
        XCTAssertNil(server.record(type: .memory, recordName: first.name))
    }

    private func checkChangedRetry(reuseSequence: Bool) throws {
        let first = try uploadFirstMemory(on: owner)
        let second = SyncFixtures.memory("draft", media: "m1", text: "second", at: 20)
        if reuseSequence {
            owner.local.write(second)
            refresh(owner)
        } else {
            owner.edit(second)
        }
        guard case let .save(record, name, fields, retry)? = owner.coordinator.outgoingBatch().first,
              case let .conflict(current, tag)? = server.save(record, recordName: name, systemFields: fields)
        else { return XCTFail("Expected the first version to have landed") }
        XCTAssertEqual(retry.sequence == first.change.sequence, reuseSequence)
        XCTAssertEqual(record["text"], .string("second"))
        unshare()
        let device = try reopenOwner()
        refresh(device, trips: [])
        device.coordinator.saveConflicted(retry, serverRecord: current, recordName: name, systemFields: tag)
        refresh(device, trips: [])
        device.driver.send()
        XCTAssertEqual(device.text(of: "draft"), "second")
        XCTAssertNil(server.record(type: .memory, recordName: name))
        XCTAssertNil(device.coordinator.pending.exitedWrites)
    }

    func testChangedRetryWithSameSequenceRecognizesEarlierUpload() throws {
        try checkChangedRetry(reuseSequence: true)
    }

    func testChangedRetryWithNewSequenceRecognizesEarlierUpload() throws {
        try checkChangedRetry(reuseSequence: false)
    }

    func testUnrelatedVersionAtOriginalAnchorIsNotAnEcho() throws {
        let first = try uploadFirstMemory(on: owner)
        unshare()
        var other = first.record
        other["text"] = .string("unrelated")
        owner.coordinator.saveConflicted(first.change, serverRecord: other, recordName: first.name, systemFields: first.fields)
        unshare()
        XCTAssertNil(owner.coordinator.pending.pending(first.change.key))
        XCTAssertNotNil(owner.coordinator.pending.exitedWrites?[first.change.key])
    }

    func testRefusedDeleteStaysTerminalAcrossRefreshAndRestart() throws {
        let first = try uploadFirstMemory(on: owner)
        unshare()
        owner.coordinator.didSave(first.change, serverRecord: first.record, recordName: first.name, systemFields: first.fields)
        let removal = try XCTUnwrap(owner.coordinator.pending.pending(first.change.key))
        XCTAssertEqual(removal.operation, .delete)
        owner.coordinator.sendRefused(removal)
        for _ in 0..<3 {
            unshare()
            XCTAssertNil(owner.coordinator.pending.pending(first.change.key))
        }
        let device = try reopenOwner()
        refresh(device, trips: [])
        device.edit(SyncFixtures.memory("draft", media: "m1", text: "private", at: 100))
        device.coordinator.fetched(first.record, recordName: first.name, systemFields: first.fields)
        refresh(device, trips: [])
        XCTAssertNil(device.coordinator.pending.pending(first.change.key))
        device.driver.send()
        XCTAssertEqual(device.text(of: "draft"), "private")
        XCTAssertEqual(server.record(type: .memory, recordName: first.name)?["text"], .string("shared"))
    }

    func testTransientDeleteFailureKeepsSameRemoval() throws {
        let first = try uploadFirstMemory(on: owner)
        unshare()
        owner.coordinator.didSave(first.change, serverRecord: first.record, recordName: first.name, systemFields: first.fields)
        let removal = try XCTUnwrap(owner.coordinator.pending.pending(first.change.key))
        server.isReachable = false
        owner.driver.send()
        unshare()
        XCTAssertEqual(owner.coordinator.pending.pending(first.change.key), removal)
        server.isReachable = true
        owner.driver.send()
        XCTAssertNil(server.record(type: .memory, recordName: first.name))
        XCTAssertNil(owner.coordinator.pending.exitedWrites)
    }

    func testHashedFetchedDeletionBeforeFirstBaseClearsExit() throws {
        let memory = SyncFixtures.memory("draft/unsafe", media: "m1", text: "private")
        owner.edit(memory)
        guard case let .save(_, name, _, change)? = owner.coordinator.outgoingBatch().first,
              change.key == memory.key else { return XCTFail("Expected memory upload") }
        XCTAssertNil(SyncRecordName.id(fromPlain: name, type: .memory))
        unshare()
        let device = try reopenOwner()
        let sync = device.coordinator
        XCTAssertNotNil(sync.pending.exitedWrites?[memory.key])
        XCTAssertFalse(sync.isInZone(memory.key))
        sync.fetchedDeletion(type: .memory, recordName: name)
        try sync.flush(force: true)
        XCTAssertNil(sync.state.loadPending().exitedWrites)
        XCTAssertEqual(device.text(of: memory.id), "private")
    }

    private enum MoveDelivery { case fetch, deferred, conflict }

    private func checkCompetingMoves(_ delivery: MoveDelivery) throws {
        let sync = owner.coordinator
        owner.local.write(SyncFixtures.trip("t3"))
        refresh(owner, trips: ["t1", "t2"])
        owner.driver.send()
        let photo = SyncFixtures.media("racing-photo", trip: "t1")
        owner.local.write(photo)
        refresh(owner, trips: ["t1", "t2"])
        guard case let .save(record, name, fields, change)? = sync.outgoingBatch().first,
              change.key == photo.key,
              case let .saved(first, tag)? = server.save(record, recordName: name, systemFields: fields)
        else { return XCTFail("Missing first photo upload") }
        var remote = first
        remote["tripID"] = .reference("t2")
        remote["updatedAt"] = .date(SyncFixtures.at(200))
        guard case let .saved(moved, nextTag)? = server.save(remote, recordName: name, systemFields: tag)
        else { return XCTFail("Missing server move") }

        var local = photo
        local["tripID"] = .reference("t3")
        local["updatedAt"] = .date(SyncFixtures.at(400))
        owner.local.write(local)
        let note = SyncFixtures.memory("local-child", media: photo.id, text: "private", at: 500)
        owner.local.write(note)
        refresh(owner, trips: delivery == .deferred ? [] : ["t2"])
        if delivery == .conflict {
            guard case let .conflict(current, currentTag)? = server.save(first, recordName: name, systemFields: nil)
            else { return XCTFail("Retry should conflict") }
            sync.saveConflicted(change, serverRecord: current, recordName: name, systemFields: currentTag)
        } else {
            sync.fetched(moved, recordName: name, systemFields: nextTag)
        }
        for _ in 0..<2 {
            refresh(owner, trips: ["t2"])
            XCTAssertEqual(owner.local.record(for: photo.key)?["tripID"], .reference("t3"))
            XCTAssertEqual(owner.text(of: note.id), "private")
            XCTAssertNil(sync.pending.pending(photo.key))
            XCTAssertNil(sync.pending.pending(note.key))
        }
        owner.driver.send()
        // Private here, so it leaves the zone, whichever came first.
        XCTAssertNil(server.record(type: .mediaItem, recordName: name))
        XCTAssertFalse(server.records(of: .memory).contains { $0.key == note.key })
    }

    func testFetchKeepsNewerPrivateMoveAndChild() throws {
        try checkCompetingMoves(.fetch)
    }

    func testDeferredFetchKeepsNewerPrivateMoveAndChild() throws {
        try checkCompetingMoves(.deferred)
    }

    func testRetryConflictKeepsNewerPrivateMoveAndChild() throws {
        try checkCompetingMoves(.conflict)
    }

    private enum LateDelivery { case heldFetch, heldFetchThenDelete, echoDeleteAckEcho }

    private func checkLateDelivery(_ delivery: LateDelivery) throws {
        let sync = owner.coordinator
        owner.driver.fetch()
        let first = try uploadFirstMemory(on: owner)
        unshare()
        owner.local.write(SyncFixtures.memory("draft", media: "m1", text: "private", at: 300))
        func echo() {
            sync.fetched(first.record, recordName: first.name, systemFields: first.fields)
        }
        func acknowledge() {
            sync.didSave(first.change, serverRecord: first.record, recordName: first.name, systemFields: first.fields)
        }
        if delivery == .echoDeleteAckEcho { echo() } else { acknowledge() }
        owner.driver.send()
        XCTAssertNil(server.record(type: .memory, recordName: first.name))
        if delivery == .echoDeleteAckEcho { acknowledge() }
        XCTAssertFalse(sync.isInZone(first.change.key))
        echo()
        XCTAssertFalse(sync.isInZone(first.change.key))
        XCTAssertEqual(owner.text(of: "draft"), "private")
        if delivery == .heldFetchThenDelete { owner.driver.fetch() }
        if delivery == .echoDeleteAckEcho { sync.saveFailedBecauseRecordIsGone(first.change) }
        unshare()
        XCTAssertNil(sync.pending.pending(first.change.key))
        owner.driver.send()
        XCTAssertEqual(owner.text(of: "draft"), "private")
        XCTAssertFalse(owner.local.records.keys.contains { $0.type == .memoryRevision })
        XCTAssertNil(server.record(type: .memory, recordName: first.name))

        refresh(owner)
        owner.driver.send()
        XCTAssertTrue(sync.isInZone(first.change.key))
        XCTAssertEqual(server.record(type: .memory, recordName: first.name)?["text"], .string("private"))
    }

    func testHeldFetchAfterZoneRemovalKeepsPrivateEdit() throws {
        try checkLateDelivery(.heldFetch)
    }

    func testHeldFetchThenDeletionKeepsPrivateEdit() throws {
        try checkLateDelivery(.heldFetchThenDelete)
    }

    func testEchoDeleteAckEchoAndGoneKeepPrivateEdit() throws {
        try checkLateDelivery(.echoDeleteAckEcho)
    }

    private enum ReshareDelivery { case ordinary, heldFetch, lateAck, lateAckThenEcho }

    private func checkPendingReshare(_ delivery: ReshareDelivery, identical: Bool = false) throws {
        let sync = owner.coordinator
        let first = try uploadFirstMemory(on: owner)
        func acknowledge() {
            sync.didSave(first.change, serverRecord: first.record, recordName: first.name, systemFields: first.fields)
        }
        func echo() {
            sync.fetched(first.record, recordName: first.name, systemFields: first.fields)
        }
        unshare()
        if !identical {
            owner.local.write(SyncFixtures.memory("draft", media: "m1", text: "private", at: 300))
        }
        let lateAck = delivery == .lateAck || delivery == .lateAckThenEcho
        if lateAck { echo() } else { acknowledge() }
        owner.driver.send()
        XCTAssertNil(server.record(type: .memory, recordName: first.name))

        refresh(owner)
        let text = identical ? "shared" : "reshared-edit"
        if !identical {
            owner.edit(SyncFixtures.memory("draft", media: "m1", text: text, at: 600))
        }
        XCTAssertTrue(sync.pending.hasPendingSave(first.change.key))
        if lateAck { acknowledge() }
        if delivery == .heldFetch || delivery == .lateAckThenEcho { echo() }
        XCTAssertFalse(sync.isInZone(first.change.key))
        refresh(owner)
        owner.driver.send()
        XCTAssertTrue(sync.isInZone(first.change.key))
        XCTAssertEqual(owner.text(of: "draft"), text)
        XCTAssertEqual(server.record(type: .memory, recordName: first.name)?["text"], .string(text))
        XCTAssertFalse(owner.local.records.keys.contains { $0.type == .memoryRevision })

        owner.edit(SyncFixtures.memory("draft", media: "m1", text: "later", at: 700))
        owner.driver.send()
        owner.driver.fetch()
        XCTAssertEqual(owner.text(of: "draft"), "later")
        XCTAssertEqual(server.record(type: .memory, recordName: first.name)?["text"], .string("later"))
    }

    func testOrdinaryReshareAfterCompletedRemoval() throws {
        try checkPendingReshare(.ordinary)
    }

    func testHeldFetchBeforeReshareSend() throws {
        try checkPendingReshare(.heldFetch)
    }

    func testLateAckBeforeReshareSend() throws {
        try checkPendingReshare(.lateAck)
    }

    func testLateAckThenEchoBeforeReshareSend() throws {
        try checkPendingReshare(.lateAckThenEcho)
    }

    func testIdenticalReshareAfterHeldFetch() throws {
        try checkPendingReshare(.heldFetch, identical: true)
    }

    private enum ReplacementOrder { case fetchFirst, parentsFirst, batchLost, changed, stay, tagged }

    private func checkReplacement(_ order: ReplacementOrder) throws {
        let sync = owner.coordinator
        let first = try uploadFirstMemory(on: owner)
        let key = first.change.key
        unshare()
        sync.didSave(first.change, serverRecord: first.record, recordName: first.name,
                     systemFields: first.fields, recordChangeTag: order == .tagged ? "old" : nil)
        owner.driver.send()
        owner.driver.fetch()
        XCTAssertNil(server.record(type: .memory, recordName: first.name))
        let token = owner.driver.token
        let text = order == .changed ? "current" : "shared"
        if order == .changed {
            owner.local.write(SyncFixtures.memory("draft", media: "m1", text: text, at: 700))
        }
        refresh(owner)
        var replacement: Data?
        for item in sync.outgoingBatch() {
            guard case let .save(record, name, fields, change) = item,
                  case let .saved(stored, tag)? = server.save(record, recordName: name, systemFields: fields)
            else { return XCTFail("Expected a successful replacement batch") }
            if change.key == key {
                XCTAssertEqual(stored == first.record, order != .changed)
                replacement = tag
            } else if order != .batchLost {
                sync.didSave(change, serverRecord: stored, recordName: name, systemFields: tag)
            }
        }
        let latest = try XCTUnwrap(replacement)
        XCTAssertNotEqual(first.fields, latest)
        if order != .stay {
            unshare()
            if order != .fetchFirst { sendParentDeletes(sync) }
        }
        let events = try XCTUnwrap(server.changes(since: token))
        let current = try XCTUnwrap(server.record(type: .memory, recordName: first.name))
        XCTAssertTrue(events.changes.contains(.saved(current, recordName: first.name, systemFields: latest)))
        if order == .tagged && sync.state.scaleEnabled {
            // A held snapshot can have different encoded metadata but the same tag.
            sync.fetched(first.record, recordName: first.name, systemFields: latest, recordChangeTag: "old")
            XCTAssertFalse(sync.isInZone(key))
            XCTAssertNil(sync.pending.pending(key))
            sync.fetched(first.record, recordName: first.name, systemFields: first.fields, recordChangeTag: "new")
        } else {
            owner.driver.fetch()
        }
        let selection: Set<String> = order == .stay ? ["t1"] : []
        refresh(owner, trips: selection)
        if order != .stay {
            XCTAssertTrue(sync.isInZone(key))
            XCTAssertEqual(sync.pending.pending(key)?.operation, .delete)
        }
        owner.driver.send()
        owner.driver.fetch()
        refresh(owner, trips: selection)
        owner.driver.send()
        XCTAssertEqual(owner.text(of: key.id), text)
        XCTAssertNil(sync.pending.pending(key))
        if order == .stay {
            XCTAssertEqual(server.record(type: .memory, recordName: first.name)?["text"], .string(text))
        } else {
            XCTAssertNil(server.record(type: .memory, recordName: first.name))
            XCTAssertFalse(sync.isInZone(key))
        }
    }

    func testLostIdenticalReplacementFetchedBeforeParentDeletes() throws {
        try checkReplacement(.fetchFirst)
    }

    func testLostIdenticalReplacementFetchedAfterParentDeletes() throws {
        try checkReplacement(.parentsFirst)
    }

    func testLostWholeReplacementBatchAfterSecondExit() throws {
        try checkReplacement(.batchLost)
    }

    func testLostChangedReplacementAfterSecondExit() throws {
        try checkReplacement(.changed)
    }

    func testLostIdenticalReplacementRemainsSharedWithoutSecondExit() throws {
        try checkReplacement(.stay)
    }

    func testSecondExitDistinguishesHeldFetchByChangeTag() throws {
        try checkReplacement(.tagged)
    }

    func testOrdinaryIdenticalReplacementAfterFirstExit() throws {
        let first = try uploadFirstMemory(on: owner)
        unshare()
        owner.coordinator.didSave(first.change, serverRecord: first.record, recordName: first.name, systemFields: first.fields)
        owner.driver.send()
        owner.driver.fetch()
        XCTAssertNil(server.record(type: .memory, recordName: first.name))
        refresh(owner)
        owner.driver.send()
        owner.driver.fetch()
        XCTAssertEqual(owner.text(of: first.change.key.id), "shared")
        XCTAssertEqual(server.record(type: .memory, recordName: first.name), first.record)
        XCTAssertNil(owner.coordinator.pending.pending(first.change.key))
    }

    // Deliver only the already queued deletes. A full send now also reads
    // unresolved exits, which would consume the delayed-fetch scenario.
    private func sendParentDeletes(_ sync: SyncCoordinator) {
        for item in sync.outgoingBatch() {
            guard case let .delete(type, name, change) = item,
                  server.delete(type, recordName: name) else { return XCTFail("Expected parent deletion") }
            sync.didDelete(change)
        }
    }

    private enum ExitReadOrder { case preExit, batchLost, tagged, firstGone, restart }

    private func checkExitRead(_ order: ExitReadOrder) throws {
        let sync = owner.coordinator
        let first = try uploadFirstMemory(on: owner)
        let key = first.change.key
        unshare()
        if order == .firstGone {
            XCTAssertTrue(server.delete(.memory, recordName: first.name))
            XCTAssertFalse(sync.isInZone(key))
            owner.driver.fetch()
            XCTAssertNil(sync.pending.exitedWrites?[key])
        } else {
            sync.didSave(first.change, serverRecord: first.record, recordName: first.name,
                         systemFields: first.fields, recordChangeTag: order == .tagged ? "old" : nil)
        }
        owner.driver.send()
        owner.driver.fetch()
        XCTAssertNil(server.record(type: .memory, recordName: first.name))
        refresh(owner)
        var replacement: Data?
        for item in sync.outgoingBatch() {
            guard case let .save(record, name, fields, change) = item,
                  case let .saved(stored, tag)? = server.save(record, recordName: name, systemFields: fields)
            else { return XCTFail("Expected replacement save") }
            if change.key == key {
                XCTAssertEqual(stored, first.record)
                replacement = tag
            } else if order != .batchLost {
                sync.didSave(change, serverRecord: stored, recordName: name, systemFields: tag)
            }
        }
        let tag = try XCTUnwrap(replacement)
        XCTAssertNotEqual(tag, first.fields)
        if order == .firstGone { unshare() }
        if order == .tagged {
            sync.fetched(first.record, recordName: first.name, systemFields: tag, recordChangeTag: "new")
        } else {
            owner.driver.fetch()
            XCTAssertEqual(owner.driver.token, server.latestToken)
        }
        unshare()
        XCTAssertNotNil(sync.pending.exitedWrites?[key])
        owner.local.write(SyncFixtures.memory("draft", media: "m1", text: "private", at: 300))
        let device: SimulatedDevice = order == .restart ? try reopenOwner() : owner
        refresh(device, trips: [])
        device.driver.send()
        XCTAssertNil(server.record(type: .memory, recordName: first.name))
        XCTAssertEqual(device.text(of: key.id), "private")
        XCTAssertNil(device.coordinator.pending.exitedWrites?[key])
        device.edit(SyncFixtures.memory("draft", media: "m1", text: "later", at: 400))
        device.driver.fetch()
        refresh(device, trips: [])
        device.driver.send()
        XCTAssertEqual(device.text(of: key.id), "later")
        XCTAssertNil(server.record(type: .memory, recordName: first.name))
    }

    func testExitVerifiesReplacementAfterTokenAdvanced() throws {
        try checkExitRead(.preExit)
    }

    func testExitVerifiesWholeLostBatchAfterTokenAdvanced() throws {
        try checkExitRead(.batchLost)
    }

    func testExitVerifiesTaggedReplacementFetchedWhileShared() throws {
        try checkExitRead(.tagged)
    }

    func testExitVerifiesReplacementAfterFirstDeletionWithoutBase() throws {
        try checkExitRead(.firstGone)
    }

    func testRestartBetweenSecondExitAndVerification() throws {
        try checkExitRead(.restart)
    }

    func testExitReadRetriesAfterNetworkFailureAndSettlesMissingRecord() throws {
        let first = try uploadFirstMemory(on: owner)
        unshare()
        XCTAssertTrue(server.delete(.memory, recordName: first.name))
        server.isReachable = false
        owner.driver.send()
        XCTAssertNotNil(owner.coordinator.pending.exitedWrites?[first.change.key])
        server.isReachable = true
        owner.driver.send()
        XCTAssertNil(owner.coordinator.pending.exitedWrites?[first.change.key])
        XCTAssertEqual(owner.text(of: "draft"), "shared")
    }

    func testExitReadOvertakenByReshareCannotRemoveLiveCopy() throws {
        let first = try uploadFirstMemory(on: owner)
        let sync = owner.coordinator
        unshare()
        let read = try XCTUnwrap(sync.unresolvedExitReads().first { $0.key == first.change.key })
        refresh(owner)
        sync.verifiedExit(read, record: first.record, systemFields: first.fields)
        XCTAssertTrue(sync.pending.hasPendingSave(first.change.key))
        owner.driver.send()
        XCTAssertEqual(server.record(type: .memory, recordName: first.name)?["text"], .string("shared"))
    }

    func testExitReadCannotDeleteAnotherWritersVersion() throws {
        let first = try uploadFirstMemory(on: owner)
        unshare()
        var other = first.record
        other["authorAccountID"] = .string(SyncFixtures.partnerAccount)
        other["text"] = .string("other writer")
        guard case .saved? = server.save(other, recordName: first.name, systemFields: first.fields)
        else { return XCTFail("Expected another writer's update") }
        owner.driver.send()
        XCTAssertEqual(server.record(type: .memory, recordName: first.name), other)
        XCTAssertEqual(owner.text(of: "draft"), "shared")
    }

    func testFavoritesArePerPersonAndNeverConflict() {
        partner.edit(SyncFixtures.favorite(media: "m1", on: true, at: 5))
        owner.edit(SyncFixtures.favorite(media: "m1", on: false, at: 6))
        partner.driver.send()
        let merges: [SyncMergeResult] = owner.driver.sync()
        XCTAssertTrue(merges.allSatisfy { $0.conflictingFields.isEmpty }, "two people's favorites never conflict")
        partner.driver.fetch()

        let hisOnHerMac: SyncRecord? = partner.local.record(for: SyncRecordKey(.favorite, "m1:" + SyncFixtures.ownerAccount))
        let hersOnHisMac: SyncRecord? = owner.local.record(for: SyncRecordKey(.favorite, "m1:" + SyncFixtures.partnerAccount))
        XCTAssertEqual(hisOnHerMac?["isFavorite"], .bool(false))
        XCTAssertEqual(hersOnHisMac?["isFavorite"], .bool(true))
        XCTAssertEqual(owner.local.record(for: SyncRecordKey(.favorite, "m1:local-me"))?["isFavorite"], .bool(false))
    }

    func testOfflineEditsOnTheOwnersTwoMacsKeepBothTexts() throws {
        let laptop = try SimulatedDevice(account: SyncFixtures.ownerAccount, partner: SyncFixtures.partnerAccount, server: server, database: .privateDatabase)
        laptop.driver.fetch()
        laptop.coordinator.updateSharedKeys(sharedKeys(of: laptop, trips: ["t1"]))
        XCTAssertEqual(laptop.text(of: "mem1"), "his words")

        var onDesktop: SyncRecord = owner.local.record(for: SyncRecordKey(.memory, "mem1"))!
        onDesktop["text"] = .string("desktop version")
        onDesktop["updatedAt"] = .date(SyncFixtures.at(100))
        owner.edit(onDesktop)
        var onLaptop: SyncRecord = laptop.local.record(for: SyncRecordKey(.memory, "mem1"))!
        onLaptop["text"] = .string("laptop version")
        onLaptop["updatedAt"] = .date(SyncFixtures.at(200))
        laptop.edit(onLaptop)

        owner.driver.send()
        let merges: [SyncMergeResult] = laptop.driver.send()
        XCTAssertEqual(merges.count, 1)
        XCTAssertEqual(merges.first?.conflictingFields, ["text"])
        owner.driver.fetch()
        partner.driver.fetch()

        XCTAssertEqual(owner.text(of: "mem1"), "laptop version")
        XCTAssertEqual(laptop.text(of: "mem1"), "laptop version")
        XCTAssertEqual(partner.text(of: "mem1"), "laptop version")
        let kept: [SyncRecord] = owner.local.records.values.filter { $0.type == .memoryRevision }
        XCTAssertEqual(kept.map { $0["text"] }, [.string("desktop version")])
        XCTAssertTrue(laptop.coordinator.pending.isEmpty)
    }

    func testAnOfflineEditDoesNotBringBackADeletedRecord() throws {
        let laptop = try SimulatedDevice(account: SyncFixtures.ownerAccount, partner: SyncFixtures.partnerAccount, server: server, database: .privateDatabase)
        laptop.driver.fetch()
        laptop.coordinator.updateSharedKeys(sharedKeys(of: laptop, trips: ["t1"]))
        var edited: SyncRecord = laptop.local.record(for: SyncRecordKey(.memory, "mem1"))!
        edited["text"] = .string("edited offline")
        edited["updatedAt"] = .date(SyncFixtures.at(300))
        laptop.edit(edited)

        owner.delete(SyncRecordKey(.memory, "mem1"))
        owner.driver.send()
        laptop.driver.send()
        partner.driver.fetch()

        XCTAssertNil(server.record(type: .memory, recordName: SyncRecordName.make(type: .memory, id: "mem1")))
        XCTAssertNil(laptop.text(of: "mem1"))
        XCTAssertNil(partner.text(of: "mem1"))
    }

    func testUnsharingATripRemovesItFromTheZoneButNotFromTheOwnersMac() {
        partner.edit(SyncFixtures.memory("her-mem", media: "m1", text: "her words"))
        partner.coordinator.updateSharedKeys(sharedKeys(of: partner, trips: tripIDs(of: partner)))
        partner.driver.send()
        owner.driver.fetch()
        owner.coordinator.updateSharedKeys(sharedKeys(of: owner, trips: ["t1"]))
        XCTAssertTrue(owner.coordinator.pending.isEmpty, "recomputing an unchanged scope sends nothing")

        owner.coordinator.updateSharedKeys(sharedKeys(of: owner, trips: []))
        XCTAssertFalse(owner.coordinator.pending.nextBatch().contains { $0.key.id == "her-mem" }, "her words are not his to take out")
        owner.driver.send()
        partnerCatchesUp()
        owner.driver.fetch()

        XCTAssertEqual(server.recordCount, 1)
        XCTAssertNotNil(server.record(type: .memory, recordName: SyncRecordName.make(type: .memory, id: "her-mem")), "her words wait there for the photo")
        XCTAssertEqual(Array(partner.local.records.keys), [SyncRecordKey(.memory, "her-mem")], "of the trip, only her own words stay on her Mac")
        XCTAssertEqual(owner.text(of: "mem1"), "his words")
        XCTAssertEqual(owner.text(of: "her-mem"), "her words", "what she wrote on his photo stays, as the app says")
        XCTAssertNotNil(owner.local.record(for: SyncRecordKey(.trip, "t1")))
    }

    func testUnsharingATripSticksAcrossARelaunch() throws {
        // He unshares the trip and the app quits before the next sync.
        try owner.coordinator.flush()
        let relaunched = SyncCoordinator(
            accounts: owner.coordinator.accounts,
            state: try SyncStateStore(folder: owner.folder),
            database: .privateDatabase,
            local: owner.local
        )
        relaunched.updateSharedKeys(sharedKeys(of: owner, trips: []))
        InMemorySyncDriver(coordinator: relaunched, server: server).send()
        partner.driver.fetch()

        XCTAssertEqual(server.recordCount, 0)
        XCTAssertTrue(partner.local.records.isEmpty)
        XCTAssertNotNil(owner.local.record(for: SyncRecordKey(.trip, "t1")))
    }

    /// Her personal place name on m1, then a relaunch with `trips` shared.
    private func relaunchAfterHerPlaceName(sharing trips: Set<String>, wholePlace: Bool = false) throws {
        var fields: [String: SyncValue] = [
            "placeID": .reference("p-spot"), "accountID": .string(SyncAccountMap.localAlias),
            "nameOverride": .string("Our bench"), "updatedAt": .date(SyncFixtures.at(9))
        ]
        if !wholePlace { fields["mediaID"] = .reference("m1") }
        let override = SyncRecord(type: .placeOverride, id: (wholePlace ? "p-spot:" : "m1:") + SyncAccountMap.localAlias, fields: fields)
        partner.edit(override)
        partner.driver.send()
        owner.driver.fetch()
        try owner.coordinator.flush()
        let relaunched = SyncCoordinator(
            accounts: owner.coordinator.accounts,
            state: try SyncStateStore(folder: owner.folder),
            database: .privateDatabase,
            local: owner.local
        )
        relaunched.updateSharedKeys(sharedKeys(of: owner, trips: trips))
        InMemorySyncDriver(coordinator: relaunched, server: server).send()
    }

    private func zoneHas(_ type: SyncRecordType, _ id: String) -> Bool {
        server.record(type: type, recordName: SyncRecordName.make(type: type, id: id)) != nil
    }

    func testARelaunchKeepsWhatHerSharedRecordsPointAt() throws {
        try relaunchAfterHerPlaceName(sharing: ["t1"])
        XCTAssertTrue(zoneHas(.place, "p-spot"))
        XCTAssertTrue(zoneHas(.place, "p-city"))
        XCTAssertTrue(zoneHas(.placeOverride, "m1:" + SyncFixtures.partnerAccount))
    }

    func testARelaunchAfterUnsharingRemovesHerNameForAWholePlaceToo() throws {
        try relaunchAfterHerPlaceName(sharing: [], wholePlace: true)
        partnerCatchesUp()
        XCTAssertEqual(server.recordCount, 0)
        XCTAssertNotNil(partner.local.record(for: SyncRecordKey(.placeOverride, "p-spot:" + SyncAccountMap.localAlias)), "her name for the place stays on her Mac")
    }

    func testARelaunchAfterUnsharingRemovesHerRecordsAndTheirPlacesToo() throws {
        try relaunchAfterHerPlaceName(sharing: [])
        partnerCatchesUp()
        XCTAssertEqual(server.recordCount, 0, "a place the partner sees no photo of is never left shared")
        XCTAssertNotNil(owner.local.record(for: SyncRecordKey(.place, "p-spot")))
        XCTAssertNotNil(partner.local.record(for: SyncRecordKey(.placeOverride, "m1:" + SyncAccountMap.localAlias)))
    }

    func testARelaunchWithTheSameScopeSendsNothing() throws {
        try owner.coordinator.flush()
        let relaunched = SyncCoordinator(
            accounts: owner.coordinator.accounts,
            state: try SyncStateStore(folder: owner.folder),
            database: .privateDatabase,
            local: owner.local
        )
        relaunched.updateSharedKeys(sharedKeys(of: owner, trips: ["t1"]))
        XCTAssertTrue(relaunched.pending.isEmpty)
    }

    func testAFavoriteAndAPersonalPlaceNameOnOnePhotoAreTwoRecords() {
        let override = SyncRecord(type: .placeOverride, id: "m1:" + SyncAccountMap.localAlias, fields: [
            "mediaID": .reference("m1"), "accountID": .string(SyncAccountMap.localAlias),
            "nameOverride": .string("Our bench"), "updatedAt": .date(SyncFixtures.at(9))
        ])
        partner.edit(SyncFixtures.favorite(media: "m1", on: true, at: 8))
        partner.edit(override)
        partner.driver.send()
        owner.driver.fetch()

        let wireID = "m1:" + SyncFixtures.partnerAccount
        XCTAssertEqual(owner.local.record(for: SyncRecordKey(.favorite, wireID))?["isFavorite"], .bool(true))
        XCTAssertEqual(owner.local.record(for: SyncRecordKey(.placeOverride, wireID))?["nameOverride"], .string("Our bench"))
        XCTAssertTrue(partner.coordinator.pending.isEmpty)
    }

    func testAFetchDoesNotOverwriteAnEditNotYetQueued() {
        var hers: SyncRecord = partner.local.record(for: SyncRecordKey(.trip, "t1"))!
        hers["overrideName"] = .string("Her name")
        hers["updatedAt"] = .date(SyncFixtures.at(20))
        partner.edit(hers)
        partner.driver.send()

        // He renames it too; the change is saved but reconcile hasn't run.
        var his: SyncRecord = owner.local.record(for: SyncRecordKey(.trip, "t1"))!
        his["overrideName"] = .string("His later name")
        his["updatedAt"] = .date(SyncFixtures.at(30))
        owner.local.apply(his)
        owner.driver.fetch()

        XCTAssertEqual(owner.local.record(for: SyncRecordKey(.trip, "t1"))?["overrideName"], .string("His later name"))
        owner.driver.send()
        partner.driver.fetch()
        XCTAssertEqual(partner.local.record(for: SyncRecordKey(.trip, "t1"))?["overrideName"], .string("His later name"))
    }

    func testSharingASecondTripLaterUploadsIt() {
        owner.coordinator.updateSharedKeys(sharedKeys(of: owner, trips: ["t1", "t2"]))
        owner.driver.send()
        partner.driver.fetch()
        XCTAssertEqual(partner.text(of: "mem2"), "private words")
        XCTAssertNotNil(partner.local.record(for: SyncRecordKey(.trip, "t2")))
    }

    func testOfflineChangesWaitAndSurviveARelaunch() throws {
        server.isReachable = false
        var renamed: SyncRecord = owner.local.record(for: SyncRecordKey(.trip, "t1"))!
        renamed["overrideName"] = .string("Renamed offline")
        renamed["updatedAt"] = .date(SyncFixtures.at(40))
        owner.edit(renamed)
        owner.driver.send()
        XCTAssertEqual(owner.coordinator.pending.count, 1)
        try owner.coordinator.flush()

        let relaunched = SyncCoordinator(
            accounts: owner.coordinator.accounts,
            state: try SyncStateStore(folder: owner.folder),
            database: .privateDatabase,
            local: owner.local
        )
        XCTAssertEqual(relaunched.pending.count, 1)
        server.isReachable = true
        relaunched.updateSharedKeys(sharedKeys(of: owner, trips: ["t1"]))
        InMemorySyncDriver(coordinator: relaunched, server: server).send()
        partner.driver.fetch()
        XCTAssertEqual(partner.local.record(for: SyncRecordKey(.trip, "t1"))?["overrideName"], .string("Renamed offline"))
    }

    func testADayMemoryWaitsForTheSharedSetToBeRecomputed() {
        let day = SyncRecord(type: .collectionMemory, id: "cm-day", fields: [
            "scopeRaw": .string("day"), "scopeKey": .string("2023-11-14"), "text": .string("a whole day"),
            "sourceNoteID": .reference(SourceNotes.chapters(["t1"])),
            "authorAccountID": .string(SyncAccountMap.localAlias), "createdAt": .date(SyncFixtures.t0),
            "updatedAt": .date(SyncFixtures.at(1))
        ])
        owner.edit(day)
        XCTAssertTrue(owner.coordinator.pending.isEmpty)
        owner.coordinator.updateSharedKeys(sharedKeys(of: owner, trips: ["t1"]))
        XCTAssertEqual(owner.coordinator.pending.pending(day.key)?.operation, .save)
    }

    func testATagAddedToASharedPhotoBringsTheTagAlong() {
        owner.edit(SyncFixtures.tag("tg-new", name: "Sunset"))
        XCTAssertTrue(owner.coordinator.pending.isEmpty, "a tag on its own is not shared")
        owner.edit(SyncFixtures.mediaTag(media: "m1", tag: "tg-new"))
        owner.driver.send()
        partner.driver.fetch()
        XCTAssertEqual(partner.local.record(for: SyncRecordKey(.tag, "tg-new"))?["displayName"], .string("Sunset"))
        XCTAssertNotNil(partner.local.record(for: SyncRecordKey(.mediaTag, "m1:tg-new")))
    }

    func testThePartnerNeverRemovesRecordsFromTheZoneByScope() {
        partner.coordinator.updateSharedKeys([])
        XCTAssertTrue(partner.coordinator.pending.isEmpty)
    }

    func testARecordDeletedBeforeItWasSentIsForgotten() {
        let memory: SyncRecord = SyncFixtures.memory("draft", media: "m1", text: "typo")
        owner.edit(memory)
        owner.delete(memory.key)
        XCTAssertTrue(owner.coordinator.pending.isEmpty)
    }

    func testOwnFetchedDeletesDoNotRemoveLocalRecords() {
        owner.coordinator.updateSharedKeys(sharedKeys(of: owner, trips: []))
        owner.driver.send()
        owner.driver.fetch()
        XCTAssertEqual(owner.text(of: "mem1"), "his words")
    }

    func testReconcileFindsEditsAndDeletesWithoutPerEditHooks() {
        var renamed: SyncRecord = owner.local.record(for: SyncRecordKey(.trip, "t1"))!
        renamed["overrideName"] = .string("Renamed quietly")
        owner.local.write(renamed)
        owner.local.remove(SyncRecordKey(.mediaTag, "m1:tg1"))
        owner.local.write(SyncFixtures.memory("new-mem", media: "m1", text: "new words"))
        owner.local.write(SyncFixtures.memory("private-new", media: "m2", text: "stays here"))

        owner.coordinator.reconcile(localRecords: Array(owner.local.records.values))
        let queued: [String] = owner.coordinator.pending.nextBatch().map { "\($0.operation.rawValue) \($0.key)" }
        XCTAssertEqual(queued, ["save Trip/t1", "save Memory/new-mem", "delete MediaTag/m1:tg1"])

        owner.driver.send()
        owner.coordinator.reconcile(localRecords: Array(owner.local.records.values))
        XCTAssertTrue(owner.coordinator.pending.isEmpty, "a second pass finds nothing new")
    }

    func testReconcileIgnoresSubMillisecondDateNoise() {
        var trip: SyncRecord = owner.local.record(for: SyncRecordKey(.trip, "t1"))!
        trip["updatedAt"] = .date(SyncFixtures.t0.addingTimeInterval(0.0001))
        owner.local.write(trip)
        owner.coordinator.reconcile(localRecords: Array(owner.local.records.values))
        XCTAssertTrue(owner.coordinator.pending.isEmpty)
    }

    func testReconcileTreatsAnEmptyOwnerAsThisDevicesPerson() {
        var item: SyncRecord = owner.local.record(for: SyncRecordKey(.mediaItem, "m1"))!
        XCTAssertNil(item["ownerAccountID"])
        owner.driver.fetch()
        item["ownerAccountID"] = nil
        owner.local.write(item)
        owner.coordinator.reconcile(localRecords: Array(owner.local.records.values))
        XCTAssertNil(owner.coordinator.pending.pending(item.key))
    }

    func testReconcileNeverDeletesThePartnersRecords() {
        partner.local.remove(SyncRecordKey(.memory, "mem1"))
        partner.coordinator.reconcile(localRecords: Array(partner.local.records.values))
        XCTAssertTrue(partner.coordinator.pending.isEmpty)
    }

    func testBothPeopleRenamingTheSameTripConverge() {
        var his: SyncRecord = owner.local.record(for: SyncRecordKey(.trip, "t1"))!
        his["overrideName"] = .string("His name")
        his["updatedAt"] = .date(SyncFixtures.at(10))
        his["updatedBy"] = .string(SyncAccountMap.localAlias)
        owner.edit(his)
        var hers: SyncRecord = partner.local.record(for: SyncRecordKey(.trip, "t1"))!
        hers["overrideName"] = .string("Her name")
        hers["updatedAt"] = .date(SyncFixtures.at(20))
        hers["updatedBy"] = .string(SyncAccountMap.localAlias)
        partner.edit(hers)

        owner.driver.send()
        partner.driver.sync()
        owner.driver.fetch()
        let onHis: SyncValue? = owner.local.record(for: SyncRecordKey(.trip, "t1"))?["overrideName"]
        let onHers: SyncValue? = partner.local.record(for: SyncRecordKey(.trip, "t1"))?["overrideName"]
        XCTAssertEqual(onHis, .string("Her name"))
        XCTAssertEqual(onHers, .string("Her name"))
        XCTAssertEqual(owner.local.record(for: SyncRecordKey(.trip, "t1"))?["updatedBy"], .string(SyncFixtures.partnerAccount))
    }
}
