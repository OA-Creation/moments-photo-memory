import XCTest
@testable import MomentsCore

final class OutboundSnapshotTests: XCTestCase {
    private typealias F = SyncFixtures
    private let trip = F.trip("t")
    private let photo = F.media("p", trip: "t")
    private let memory = F.memory("m", media: "p", text: "first")

    private func device(_ records: [SyncRecord], account: String = F.ownerAccount) throws -> SimulatedDevice {
        try SimulatedDevice(account: account, partner: account == F.ownerAccount ? F.partnerAccount : F.ownerAccount,
                            server: InMemorySyncServer(), database: .privateDatabase, records: records)
    }

    private func reconcile(_ device: SimulatedDevice, trips: Set<String> = ["t"]) {
        let records = Array(device.local.records.values)
        let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: records)
        device.coordinator.updateSharedKeys(keys)
        device.coordinator.reconcile(localRecords: records)
    }

    func testEditDuringSendSurvivesAcknowledgementAndNextSnapshot() throws {
        let owner = try device([trip, photo])
        reconcile(owner)
        _ = owner.driver.send()
        owner.local.write(memory)
        reconcile(owner)
        let batch = owner.coordinator.outgoingBatch()
        guard case let .save(sent, name, _, change) = try XCTUnwrap(batch.first) else { return XCTFail() }
        XCTAssertEqual(sent["text"]?.stringValue, "first")
        owner.local.write(F.memory("m", media: "p", text: "second", at: 2))
        owner.coordinator.didSave(change, serverRecord: sent, recordName: name, systemFields: nil)
        reconcile(owner)
        guard case let .save(next, _, _, _) = try XCTUnwrap(owner.coordinator.outgoingBatch().first) else { return XCTFail() }
        XCTAssertEqual(next["text"]?.stringValue, "second")
    }

    func testUnsharingSendsTombstonesAndResharingReconsidersAllRecords() throws {
        let owner = try device([trip, photo, memory])
        reconcile(owner)
        _ = owner.driver.send()
        owner.local.write(F.memory("m", media: "p", text: "private", at: 2))
        reconcile(owner, trips: [])
        let outgoing = owner.coordinator.outgoingBatch()
        XCTAssertTrue(outgoing.allSatisfy { $0.change.operation == .delete })
        XCTAssertEqual(Set(outgoing.map { $0.change.key }), [trip.key, photo.key, memory.key])
        _ = owner.driver.send()
        reconcile(owner)
        XCTAssertEqual(Set(owner.coordinator.pending.keys(for: .save)), [trip.key, photo.key, memory.key])
    }

    func testMovingPhotoToPrivateTripAndDeletingMemory() throws {
        let owner = try device([trip, photo, memory, F.trip("private")])
        reconcile(owner)
        _ = owner.driver.send()
        owner.local.remove(memory.key)
        reconcile(owner)
        XCTAssertEqual(owner.coordinator.pending.keys(for: .delete), [memory.key])
        _ = owner.driver.send()
        owner.local.write(F.media("p", trip: "private"))
        reconcile(owner)
        XCTAssertEqual(owner.coordinator.pending.keys(for: .delete), [photo.key])
        XCTAssertTrue(owner.coordinator.pending.keys(for: .save).isEmpty)
    }

    func testAccountChangeRechecksAuthorshipAndNeverQueuesPartnerMemory() throws {
        let authored = F.memory("m", media: "p", text: "partner", author: F.partnerAccount)
        let records = [trip, photo, authored]
        let owner = try device(records)
        reconcile(owner)
        XCTAssertNil(owner.coordinator.pending.pending(authored.key))
        let switched = try device(records, account: F.partnerAccount)
        reconcile(switched)
        XCTAssertEqual(switched.coordinator.pending.pending(authored.key)?.operation, SyncPendingChange.Operation.save)
    }

    func testPrivateTitleIsMaskedAndOnlyPreviouslySharedRowsReceiveTombstones() throws {
        let alias = SyncRecord(type: .peopleGroup, id: SyncMerger.privateChapterNamesRecordID,
                               fields: ["name": .string("private title")])
        let owner = try device([trip, photo, memory, alias])
        reconcile(owner)
        XCTAssertNil(owner.coordinator.pending.pending(alias.key))
        _ = owner.driver.send()
        owner.local.write(F.memory("m", media: "p", text: "private words", at: 3))
        reconcile(owner, trips: [])
        let changes = owner.coordinator.outgoingBatch().map(\.change)
        XCTAssertEqual(Set(changes.map(\.key)), [trip.key, photo.key, memory.key])
        XCTAssertTrue(changes.allSatisfy { $0.operation == .delete })
    }
}

extension OutboundSnapshotTests {
    private func applySnapshot(_ owner: SimulatedDevice, trips: Set<String> = ["t"], changes: Set<SyncRecordKey>? = nil) {
        let rows = Array(owner.local.records.values)
        let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: rows)
        owner.coordinator.reconcileSharedSnapshot(rows, keys: keys, memoryChanges: changes)
    }

    func testDeferredPhotoJoinsOnScopeExpansionAndUnknownSaveRechecksAll() throws {
        let other = F.trip("other")
        let outside = F.media("outside", trip: "other")
        let owner = try device([trip, photo, memory, other, outside])
        applySnapshot(owner)
        _ = owner.driver.send()
        owner.local.write(F.memory("m", media: "p", text: "second", at: 2))
        applySnapshot(owner, changes: [memory.key])
        XCTAssertEqual(owner.coordinator.pending.keys(for: .save), [memory.key])
        _ = owner.driver.send()
        owner.local.write(F.trip("t", name: "renamed", at: 3))
        applySnapshot(owner)
        XCTAssertEqual(owner.coordinator.pending.keys(for: .save), [trip.key])
        _ = owner.driver.send()
        applySnapshot(owner, trips: ["t", "other"])
        XCTAssertEqual(Set(owner.coordinator.pending.keys(for: .save)), [other.key, outside.key])
        _ = owner.driver.send()
        applySnapshot(owner, trips: [], changes: [memory.key])
        XCTAssertEqual(Set(owner.coordinator.pending.keys(for: .delete)), [trip.key, photo.key, memory.key, other.key, outside.key])
    }

    func testAnOlderAcknowledgementDoesNotHideEditWhenAnotherMemoryChanges() throws {
        let owner = try device([trip, photo, memory])
        applySnapshot(owner)
        _ = owner.driver.send()
        owner.local.write(F.memory("m", media: "p", text: "in flight", at: 2))
        applySnapshot(owner, changes: [memory.key])
        guard case let .save(sent, name, _, change) = try XCTUnwrap(owner.coordinator.outgoingBatch().first) else {
            return XCTFail()
        }
        owner.local.write(F.memory("m", media: "p", text: "newest", at: 3))
        applySnapshot(owner, changes: [memory.key])
        owner.coordinator.didSave(change, serverRecord: sent, recordName: name, systemFields: nil)
        let another = F.memory("other", media: "p", text: "other")
        owner.local.write(another)
        applySnapshot(owner, changes: [another.key])
        XCTAssertEqual(Set(owner.coordinator.pending.keys(for: .save)), [memory.key, another.key])
    }

    func testSnapshotAvoidsPointReadsUntilBuildingTheBatch() throws {
        let local = LookupStore()
        let folder = F.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let coordinator = SyncCoordinator(
            accounts: SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount),
            state: try SyncStateStore(folder: folder), database: .privateDatabase, local: local, scaleEnabled: true
        )
        let rows = [trip, photo, memory]
        for row in rows { local.apply(row) }
        coordinator.reconcileSharedSnapshot(rows, keys: Set(rows.map(\.key)), memoryChanges: nil)
        // Scope additions deliberately consult the live row for ownership.
        XCTAssertEqual(local.lookups, rows.count)
        local.apply(F.memory("m", media: "p", text: "updated before send", at: 2))
        let outgoing = coordinator.outgoingBatch()
        XCTAssertEqual(local.lookups, rows.count * 2)
        guard case let .save(sent, _, _, _) = try XCTUnwrap(outgoing.first { $0.change.key == memory.key }) else {
            return XCTFail()
        }
        XCTAssertEqual(sent["text"]?.stringValue, "updated before send")
    }

    func testPartnerWordsAndPrivateAliasNeverJoinSnapshotUploads() throws {
        let partner = F.memory("theirs", media: "p", text: "theirs", author: F.partnerAccount)
        let alias = SyncRecord(type: .peopleGroup, id: SyncMerger.privateChapterNamesRecordID,
                               fields: ["name": .string("private title")])
        let owner = try device([trip, photo, partner, alias])
        applySnapshot(owner)
        XCTAssertEqual(Set(owner.coordinator.pending.keys(for: .save)), [trip.key, photo.key])
        _ = owner.driver.send()
        owner.local.write(memory)
        applySnapshot(owner, changes: [memory.key])
        XCTAssertEqual(owner.coordinator.pending.keys(for: .save), [memory.key])
        _ = owner.driver.send()
        owner.local.remove(memory.key)
        applySnapshot(owner)
        XCTAssertEqual(owner.coordinator.pending.keys(for: .delete), [memory.key])
    }
}

private final class LookupStore: SyncLocalStore {
    var lookups = 0
    var rows: [SyncRecordKey: SyncRecord] = [:]
    func record(for key: SyncRecordKey) -> SyncRecord? {
        lookups += 1
        return rows[key]
    }
    func apply(_ record: SyncRecord) { rows[record.key] = record }
    func applyDeletion(_ key: SyncRecordKey) -> Set<SyncRecordKey> {
        rows[key] = nil
        return [key]
    }
}

extension OutboundSnapshotTests {
    func testReshareSnapshotCannotAuthorizePartnerAuthoredLiveMemoryAfterOldAck() throws {
        let trip = F.trip("t")
        let photo = F.media("p", trip: "t")
        let memory = F.memory("m", media: "p", text: "first")
        let owner = try device([trip, photo])
        applySnapshot(owner)
        _ = owner.driver.send()

        owner.local.write(memory)
        applySnapshot(owner, changes: [memory.key])
        guard case let .save(first, name, fields, firstChange) = try XCTUnwrap(
            owner.coordinator.outgoingBatch().first(where: { $0.change.key == memory.key })
        ) else { return XCTFail("expected initial memory save") }

        // The first save remains in flight while the share is removed and
        // added again. Its stale acknowledgement must not authorize a newer
        // pending sequence backed by a partner-authored live row.
        applySnapshot(owner, trips: [])
        let reshareSnapshot = Array(owner.local.records.values)
        let reshareKeys = SharingScopeResolver.includedKeys(scope: .selectedTrips(["t"]), records: reshareSnapshot)
        owner.coordinator.reconcileSharedSnapshot(reshareSnapshot, keys: reshareKeys, memoryChanges: nil)
        XCTAssertNotEqual(owner.coordinator.pending.pending(memory.key)?.sequence, firstChange.sequence)

        let partnerVersion = F.memory("m", media: "p", text: "partner words", author: F.partnerAccount, at: 4)
        owner.local.write(partnerVersion)
        owner.coordinator.didSave(firstChange, serverRecord: first, recordName: name, systemFields: fields)
        XCTAssertTrue(owner.coordinator.outgoingBatch().isEmpty)
        XCTAssertNil(owner.coordinator.pending.pending(memory.key))
    }

    func testScopeAdditionUsesEditableLiveMemoryWhenSnapshotIsPartnerAuthored() throws {
        let trip = F.trip("t")
        let photo = F.media("p", trip: "t")
        let memory = F.memory("m", media: "p", text: "first")
        let owner = try device([trip, photo])
        applySnapshot(owner)
        _ = owner.driver.send()

        let partnerSnapshot = F.memory("m", media: "p", text: "stale partner snapshot", author: F.partnerAccount)
        owner.local.write(memory)
        let snapshot = [trip, photo, partnerSnapshot]
        let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(["t"]), records: snapshot)
        owner.coordinator.reconcileSharedSnapshot(snapshot, keys: keys, memoryChanges: nil)

        XCTAssertEqual(owner.coordinator.pending.pending(memory.key)?.operation, SyncPendingChange.Operation.save)
        guard case let .save(sent, _, _, _) = try XCTUnwrap(
            owner.coordinator.outgoingBatch().first(where: { $0.change.key == memory.key })
        ) else { return XCTFail("expected editable live memory save") }
        XCTAssertEqual(sent["text"]?.stringValue, "first")
        XCTAssertEqual(sent["authorAccountID"]?.stringValue, F.ownerAccount)
    }

}
