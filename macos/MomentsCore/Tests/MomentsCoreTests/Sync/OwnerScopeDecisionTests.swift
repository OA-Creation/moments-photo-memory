import Foundation
import XCTest
@testable import MomentsCore

final class OwnerScopeDecisionTests: XCTestCase {
    private typealias F = SyncFixtures
    private let trip = F.trip("chosen")
    private let photo = F.media("photo", trip: "chosen")
    private let draft = F.memory("draft", media: "photo", text: "first")

    private func resolve(_ device: SimulatedDevice, trips: Set<String>, snapshot: Bool = false) {
        let rows = Array(device.local.records.values)
        let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: rows)
        if snapshot {
            device.coordinator.reconcileSharedSnapshot(rows, keys: keys, memoryChanges: nil)
        } else {
            device.coordinator.updateSharedKeys(keys)
            device.coordinator.reconcile(localRecords: rows)
        }
    }

    func testMovedPhotoBlocksRegistrationAndLiveWordsUntilGenuineReturn() throws {
        try checkReturn(restart: false)
    }

    func testUnsentFirstSaveIsHeldOnReopenUntilGenuineReturn() throws {
        try checkReturn(restart: true)
    }

    private func checkReturn(restart: Bool) throws {
        let folder = F.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let server = InMemorySyncServer()
        var uploads: [SyncRecord] = []
        func open(_ rows: [SyncRecord]) throws -> SimulatedDevice {
            try SimulatedDevice(account: F.ownerAccount, partner: F.partnerAccount, server: server,
                                database: .privateDatabase, records: rows, stateFolder: folder) { row, _ in
                if row.type == .memory { uploads.append(row) }
                return row
            }
        }
        var device = try open([trip, photo, F.trip("private")])
        resolve(device, trips: [trip.id])
        device.driver.send()
        device.edit(draft)
        let registration = PendingRecordRegistration.save(recordName: SyncRecordName.make(type: .memory, id: draft.id))
        XCTAssertEqual(device.coordinator.pendingRecordNames(), [registration])
        if restart {
            resolve(device, trips: [])
            try device.coordinator.flush()
            device = try open(Array(device.local.records.values))
        } else {
            device.edit(F.media(photo.id, trip: "private"))
        }
        device.local.write(F.memory(draft.id, media: photo.id, text: "private", at: 10))
        let sync = device.coordinator
        let held = try XCTUnwrap(sync.pending.pending(draft.key))
        XCTAssertEqual(held.operation, .save)
        func assertPrivate() {
            XCTAssertFalse(sync.pendingRecordNames().contains(registration))
            XCTAssertFalse(sync.outgoingBatch().contains { $0.change.key == draft.key })
            device.driver.send()
            XCTAssertTrue(uploads.isEmpty)
            XCTAssertTrue(server.records(of: .memory).isEmpty)
        }
        assertPrivate()
        XCTAssertEqual(sync.pending.pending(draft.key), held)
        resolve(device, trips: restart ? [] : [trip.id])
        assertPrivate()
        XCTAssertNil(sync.pending.pending(draft.key))
        device.local.write(photo)
        device.local.write(F.memory(draft.id, media: photo.id, text: "returned", at: 20))
        resolve(device, trips: [trip.id])
        XCTAssertEqual(sync.pendingRecordNames().filter { $0 == registration }, [registration])
        device.driver.send()
        device.driver.send()
        XCTAssertEqual(uploads.map { $0.string("text") }, ["returned"])
        XCTAssertEqual(server.records(of: .memory).map { $0.string("text") }, ["returned"])
        XCTAssertTrue(sync.pendingRecordNames().isEmpty)
    }

    func testReopenedSaveResumesOnFirstInclusiveDecision() throws {
        let server = InMemorySyncServer()
        let device = try SimulatedDevice(account: F.ownerAccount, partner: F.partnerAccount, server: server,
                                         database: .privateDatabase, records: [trip, photo])
        resolve(device, trips: [trip.id])
        device.driver.send()
        device.edit(draft)
        try device.coordinator.flush()
        let reopened = try SimulatedDevice(account: F.ownerAccount, partner: F.partnerAccount, server: server,
            database: .privateDatabase, records: Array(device.local.records.values), stateFolder: device.folder)
        let sync = reopened.coordinator
        XCTAssertTrue(sync.pendingRecordNames().isEmpty)
        XCTAssertTrue(sync.outgoingBatch().isEmpty)
        XCTAssertEqual(sync.pending, device.coordinator.pending)
        resolve(reopened, trips: [trip.id], snapshot: true)
        XCTAssertEqual(sync.pendingRecordNames(), [.save(recordName: SyncRecordName.make(type: .memory, id: draft.id))])
        reopened.driver.send()
        XCTAssertEqual(server.records(of: .memory).map { $0.string("text") }, ["first"])
        XCTAssertTrue(sync.outgoingBatch().isEmpty)
    }

    func testRevisionRechecksMovedGrandparentAfterRegistration() throws {
        let server = InMemorySyncServer()
        let device = try SimulatedDevice(account: F.ownerAccount, partner: F.partnerAccount, server: server,
                                         database: .privateDatabase, records: [trip, photo, draft])
        resolve(device, trips: [trip.id])
        device.driver.send()
        let revision = SyncRecord(type: .memoryRevision, id: "earlier", fields: [
            "memoryID": .reference(draft.id), "editedBy": .string(SyncAccountMap.localAlias),
            "text": .string("earlier words"), "editedAt": .date(F.at(1))
        ])
        device.edit(revision)
        let sync = device.coordinator
        XCTAssertEqual(sync.pendingRecordNames().count, 1)
        device.local.write(F.media(photo.id, trip: "private"))
        XCTAssertTrue(sync.pendingRecordNames().isEmpty)
        XCTAssertTrue(sync.outgoingBatch().isEmpty)
        XCTAssertTrue(sync.pending.hasPendingSave(revision.key))
        device.driver.send()
        XCTAssertTrue(server.records(of: .memoryRevision).isEmpty)
    }

    func testMovedPhotoKeepsChangedRestoredCopyAndIncomingWordsLocal() throws {
        let root = F.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let account = SyncStateStore.accountFolder(root: root, accountID: F.ownerAccount)
        let folder = SyncStateStore.engineFolder(accountFolder: account, role: .owner)
        try SyncStateStore(folder: account).saveSettings(.init(scope: .selectedTrips([trip.id]), role: .owner))
        try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: F.at(5))
        let state = try SyncStateStore(folder: folder)
        XCTAssertTrue(state.isCatchingUpAfterRestore)
        try state.saveRestoredCopies([draft])
        let device = try SimulatedDevice(account: F.ownerAccount, partner: F.partnerAccount,
            server: InMemorySyncServer(), database: .privateDatabase, records: [trip, photo, draft], stateFolder: folder)
        let sync = device.coordinator
        sync.updateSharedKeys([trip.key, photo.key, draft.key])
        device.local.write(F.media(photo.id, trip: "private"))
        device.local.write(F.memory(draft.id, media: photo.id, text: "local later", at: 20))
        let remote = F.memory(draft.id, media: photo.id, text: "remote earlier", at: 10)
        sync.fetched(remote, recordName: SyncRecordName.make(type: .memory, id: draft.id), systemFields: nil)
        XCTAssertEqual(device.text(of: draft.id), "local later")
        let revisions = device.local.records.values.filter { $0.type == .memoryRevision }
        XCTAssertEqual(revisions.compactMap { $0.string("text") }, ["remote earlier"])
        XCTAssertTrue(sync.pendingRecordNames().isEmpty)
        XCTAssertTrue(sync.outgoingBatch().isEmpty)
    }

    func testFetchMergesUnqueuedEditWhenScopeGateRejectsUpload() throws {
        let server = InMemorySyncServer()
        let device = try SimulatedDevice(account: F.ownerAccount, partner: F.partnerAccount, server: server,
                                         database: .privateDatabase, records: [trip, photo, draft])
        resolve(device, trips: [trip.id])
        device.driver.send()
        let sync = device.coordinator
        device.local.write(F.memory(draft.id, media: photo.id, text: "local later", at: 20))
        sync.ownerScopeIsCurrent = { false }
        let remote = F.memory(draft.id, media: photo.id, text: "remote earlier", at: 10)
        let merged = sync.fetched(remote, recordName: SyncRecordName.make(type: .memory, id: draft.id),
                                  systemFields: nil)
        XCTAssertEqual(device.text(of: draft.id), "local later")
        XCTAssertEqual(merged?.keptRevisions.map { $0.string("text") }, ["remote earlier"])
        XCTAssertTrue(sync.pendingRecordNames().isEmpty)
        XCTAssertTrue(sync.outgoingBatch().isEmpty)
        XCTAssertTrue(server.records(of: .memory).contains { $0.string("text") == "first" })
        XCTAssertTrue(server.records(of: .memoryRevision).isEmpty)
    }

    func testRestartBeforeResolvedExitDoesNotLetDelayedFetchAuthorizePrivateText() throws {
        let server = InMemorySyncServer()
        let device = try SimulatedDevice(account: F.ownerAccount, partner: F.partnerAccount, server: server,
                                         database: .privateDatabase, records: [trip, photo])
        resolve(device, trips: [trip.id])
        device.driver.sync()
        device.edit(draft)
        try device.coordinator.flush()
        guard case let .save(wire, name, fields, _)? = device.coordinator.outgoingBatch().first,
              case .saved? = server.save(wire, recordName: name, systemFields: fields)
        else { return XCTFail("Expected a lost acknowledgement") }
        let reopened = try SimulatedDevice(account: F.ownerAccount, partner: F.partnerAccount, server: server,
            database: .privateDatabase, records: Array(device.local.records.values), stateFolder: device.folder)
        resolve(reopened, trips: [])
        let delayed = InMemorySyncDriver(coordinator: reopened.coordinator, server: server, token: device.driver.token)
        delayed.fetch()
        reopened.edit(F.memory(draft.id, media: photo.id, text: "private", at: 100))
        resolve(reopened, trips: [])
        let sync = reopened.coordinator
        XCTAssertFalse(sync.pendingRecordNames().contains(.save(recordName: name)))
        XCTAssertFalse(sync.outgoingBatch().contains { $0.change.key == draft.key && $0.change.operation == .save })
        delayed.send()
        XCTAssertEqual(reopened.text(of: draft.id), "private")
        XCTAssertFalse(server.records(of: .memory).contains { $0.string("text") == "private" })
        resolve(reopened, trips: [trip.id])
        delayed.send()
        XCTAssertEqual(server.records(of: .memory).map { $0.string("text") }, ["private"])
    }

    func testInvalidatedSnapshotHoldsSavesWithoutBlockingDeletes() throws {
        let server = InMemorySyncServer()
        let extra = F.trip("extra")
        let device = try SimulatedDevice(account: F.ownerAccount, partner: F.partnerAccount, server: server,
                                         database: .privateDatabase, records: [trip, photo, extra])
        resolve(device, trips: [trip.id, extra.id], snapshot: true)
        device.driver.send()
        device.edit(draft)
        device.delete(extra.key)
        let sync = device.coordinator
        let held = try XCTUnwrap(sync.pending.pending(draft.key))
        sync.ownerScopeIsCurrent = { false }
        XCTAssertEqual(sync.pendingRecordNames(), [.delete(recordName: SyncRecordName.make(type: .trip, id: extra.id))])
        XCTAssertEqual(sync.outgoingBatch().map { $0.change.key }, [extra.key])
        device.driver.send()
        XCTAssertEqual(sync.pending.pending(draft.key), held)
        XCTAssertTrue(server.records(of: .memory).isEmpty)
        resolve(device, trips: [trip.id], snapshot: true)
        XCTAssertTrue(sync.pendingRecordNames().isEmpty, "A stale pass cannot reopen the gate")
        sync.ownerScopeIsCurrent = { true }
        resolve(device, trips: [trip.id], snapshot: true)
        device.driver.send()
        XCTAssertEqual(server.records(of: .memory).map { $0.string("text") }, ["first"])
    }

    func testDirectPhotoPlaceAndParentLeaveTogetherOnAckOrEcho() throws {
        for echo in [false, true] {
            let server = InMemorySyncServer()
            let city = F.place("city", name: "City")
            let spot = F.place("spot", name: "Spot", parent: city.id)
            let device = try SimulatedDevice(account: F.ownerAccount, partner: F.partnerAccount, server: server,
                                             database: .privateDatabase, records: [trip, spot, city])
            resolve(device, trips: [trip.id])
            device.driver.send()
            device.edit(F.media(photo.id, trip: trip.id, place: spot.id))
            let sync = device.coordinator
            let batch = sync.outgoingBatch()
            XCTAssertEqual(Set(batch.map { $0.change.key }), [spot.key, city.key, photo.key])
            for item in batch {
                guard case .save(let row, let name, let fields, let change) = item,
                      case .saved(let stored, let tag)? = server.save(row, recordName: name, systemFields: fields)
                else { return XCTFail("Expected first upload") }
                if echo { sync.fetched(stored, recordName: name, systemFields: tag) }
                else { sync.didSave(change, serverRecord: stored, recordName: name, systemFields: tag) }
            }
            device.local.write(F.media(photo.id, trip: "private", place: spot.id))
            device.edit(F.place(spot.id, name: "Private", parent: city.id))
            XCTAssertTrue(sync.pendingRecordNames().isEmpty)
            XCTAssertTrue(sync.outgoingBatch().isEmpty)
            resolve(device, trips: [trip.id])
            device.driver.send()
            XCTAssertTrue(server.records(of: .place).isEmpty)
            XCTAssertEqual(device.local.record(for: spot.key)?.string("name"), "Private")
        }
    }
}
