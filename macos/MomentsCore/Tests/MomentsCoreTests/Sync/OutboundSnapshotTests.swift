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
        XCTAssertEqual(switched.coordinator.pending.pending(authored.key)?.operation, .save)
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

    func testSnapshotReadsLiveAuthorAndParentBeforeQueueingAndBatching() throws {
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
        XCTAssertEqual(local.lookups, rows.count, "Read each live row once, including the trip")
        local.apply(F.memory("m", media: "p", text: "updated before send", at: 2))
        let outgoing = coordinator.outgoingBatch()
        XCTAssertEqual(local.lookups, rows.count * 2, "Reuse live ancestors only within one batch")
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
    var beforeRead: (() -> Void)?
    var lookups = 0
    var bulkReads = 0
    func livePhotos(ids: [String]) -> [SyncRecord] {
        bulkReads += 1
        return ids.compactMap { rows[SyncRecordKey(.mediaItem, $0)] }
    }
    var rows: [SyncRecordKey: SyncRecord] = [:]
    func record(for key: SyncRecordKey) -> SyncRecord? {
        lookups += 1
        beforeRead?()
        return rows[key]
    }
    func apply(_ record: SyncRecord) { rows[record.key] = record }
    func applyDeletion(_ key: SyncRecordKey) -> Set<SyncRecordKey> {
        rows[key] = nil
        return [key]
    }
}

extension OutboundSnapshotTests {
    func testUnauthorizedPayloadDoesNotDiscardANewerDelete() throws {
        let folder = F.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let local = LookupStore()
        let state = try SyncStateStore(folder: folder)
        let coordinator = SyncCoordinator(
            accounts: SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount),
            state: state, database: .privateDatabase, local: local
        )
        state.setBase(memory, recordName: "m", systemFields: nil)
        coordinator.updateSharedKeys([memory.key], wholeLibrary: true)
        local.apply(F.memory("m", media: "p", text: "edited", at: 1))
        coordinator.localRecordChanged(memory.key)
        XCTAssertEqual(coordinator.pending.pending(memory.key)?.operation, .save)
        local.apply(F.memory("m", media: "p", text: "partner", author: F.partnerAccount))
        local.beforeRead = { [weak coordinator] in
            _ = coordinator?.removeFromSharedZoneOnly([self.memory.key])
        }
        XCTAssertTrue(coordinator.outgoingBatch().isEmpty)
        XCTAssertEqual(coordinator.pending.pending(memory.key)?.operation, .delete)
    }

    func testReshareSnapshotCannotAuthorizePartnerAuthoredLiveMemoryAfterOldAck() throws {
        try checkReshare(replaceBeforeReconcile: true)
    }

    func testLiveAuthorChangesAfterReshareBeforeBatch() throws {
        try checkReshare(replaceBeforeReconcile: false)
    }

    private func checkReshare(replaceBeforeReconcile: Bool) throws {
        let owner = try device([trip, photo])
        applySnapshot(owner)
        _ = owner.driver.send()
        owner.local.write(memory)
        applySnapshot(owner, changes: [memory.key])
        guard case let .save(first, name, fields, change) = try XCTUnwrap(
            owner.coordinator.outgoingBatch().first(where: { $0.change.key == memory.key })
        ) else { return XCTFail("expected initial memory save") }

        applySnapshot(owner, trips: [])
        let snapshot = Array(owner.local.records.values)
        let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(["t"]), records: snapshot)
        let partner = F.memory("m", media: "p", text: "partner words", author: F.partnerAccount, at: 4)
        if replaceBeforeReconcile { owner.local.write(partner) }
        owner.coordinator.reconcileSharedSnapshot(snapshot, keys: keys, memoryChanges: nil)
        if replaceBeforeReconcile {
            XCTAssertNil(owner.coordinator.pending.pending(memory.key), "Unshare cancelled the retry and the partner row cannot requeue it")
        } else {
            XCTAssertNotEqual(owner.coordinator.pending.pending(memory.key)?.sequence, change.sequence)
            owner.local.write(partner)
        }
        owner.coordinator.didSave(change, serverRecord: first, recordName: name, systemFields: fields)
        XCTAssertTrue(owner.coordinator.outgoingBatch().isEmpty)
        XCTAssertNil(owner.coordinator.pending.pending(memory.key))
    }

    func testScopeAdditionUsesEditableLiveMemoryWhenSnapshotIsPartnerAuthored() throws {
        let owner = try device([trip, photo])
        applySnapshot(owner)
        _ = owner.driver.send()
        let partner = F.memory("m", media: "p", text: "stale partner snapshot", author: F.partnerAccount)
        let snapshot = [trip, photo, partner]
        let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(["t"]), records: snapshot)
        owner.local.write(memory)
        owner.coordinator.reconcileSharedSnapshot(snapshot, keys: keys, memoryChanges: nil)
        XCTAssertEqual(owner.coordinator.pending.pending(memory.key)?.operation, .save)
        guard case let .save(sent, _, _, _) = try XCTUnwrap(
            owner.coordinator.outgoingBatch().first(where: { $0.change.key == memory.key })
        ) else { return XCTFail("expected editable live memory save") }
        XCTAssertEqual(sent["text"]?.stringValue, "first")
        XCTAssertEqual(sent["authorAccountID"]?.stringValue, F.ownerAccount)
    }
}

extension OutboundSnapshotTests {
    func testPartnerSnapshotCannotAuthorizeReplacementOnPrivatePhoto() throws {
        for hasBase in [true, false] {
            let hidden = F.media("hidden", trip: "private")
            let owner = try device([trip, photo, hidden, F.trip("private")])
            applySnapshot(owner)
            _ = owner.driver.send()
            if hasBase {
                let base = F.memory("m", media: "p", text: "original", author: F.partnerAccount)
                owner.coordinator.state.setBase(base, recordName: "m", systemFields: nil)
            }
            owner.local.write(F.memory("m", media: "p", text: "partner edit", author: F.partnerAccount))
            applySnapshot(owner)
            XCTAssertTrue(owner.coordinator.pending.isEmpty)
            let rows = Array(owner.local.records.values)
            let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(["t"]), records: rows)
            XCTAssertTrue(keys.contains(memory.key))
            owner.local.write(F.memory("m", media: hidden.id, text: "private replacement"))
            owner.coordinator.reconcileSharedSnapshot(rows, keys: keys, memoryChanges: nil)
            XCTAssertNil(owner.coordinator.pending.pending(memory.key))
            XCTAssertTrue(owner.coordinator.outgoingBatch().isEmpty)

            // An editable replacement with the original shared parent is safe.
            owner.local.write(memory)
            owner.coordinator.reconcileSharedSnapshot(rows, keys: keys, memoryChanges: nil)
            XCTAssertEqual(owner.coordinator.pending.keys(for: .save), [memory.key])
        }
    }

    func testQueuedMemoryRechecksBothPhotoAndTripBeforeSending() throws {
        for movePhoto in [true, false] {
            let hidden = F.media("hidden", trip: "private")
            let owner = try device([trip, photo, hidden, F.trip("private")])
            applySnapshot(owner)
            _ = owner.driver.send()
            owner.local.write(memory)
            applySnapshot(owner, changes: [memory.key])
            XCTAssertEqual(owner.coordinator.pending.keys(for: .save), [memory.key])
            if movePhoto { owner.local.write(F.media("p", trip: "private")) }
            owner.local.write(F.memory("m", media: movePhoto ? "p" : hidden.id, text: "private edit"))
            XCTAssertTrue(owner.coordinator.outgoingBatch().isEmpty)
            XCTAssertNil(owner.coordinator.pending.pending(memory.key))
            owner.local.write(photo)
            owner.local.write(memory)
            applySnapshot(owner)
            XCTAssertEqual(owner.coordinator.outgoingBatch().map(\.change.key), [memory.key])
        }
    }
}

extension OutboundSnapshotTests {
    func testMissingPhotoWaitsForResolutionAndWholeLibraryAllowsUnfiledPhotos() throws {
        let owner = try device([trip, photo])
        applySnapshot(owner)
        _ = owner.driver.send()
        let rows = [trip, photo, memory]
        let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(["t"]), records: rows)
        owner.local.write(memory)
        owner.local.remove(photo.key)
        owner.coordinator.reconcileSharedSnapshot(rows, keys: keys, memoryChanges: nil)
        XCTAssertNil(owner.coordinator.pending.pending(memory.key))

        let unfiled = F.media("p", trip: nil)
        owner.local.write(unfiled)
        let fresh = [trip, unfiled, memory]
        let all = SharingScopeResolver.includedKeys(scope: .wholeLibrary, records: fresh)
        owner.coordinator.reconcileSharedSnapshot(fresh, keys: all, memoryChanges: nil, wholeLibrary: true)
        XCTAssertTrue(owner.coordinator.outgoingBatch().contains { $0.change.key == memory.key })
    }
}

extension OutboundSnapshotTests {
    func testReplacementRequiresResolvedReferencesBeforeQueueing() throws {
        try checkReplacementReferences(afterQueueing: false)
    }

    func testReplacementRequiresResolvedReferencesWhenBuildingBatch() throws {
        try checkReplacementReferences(afterQueueing: true)
    }

    private func checkReplacementReferences(afterQueueing: Bool) throws {
        for type in [SyncRecordType.comment, .memoryRevision, .collectionMemory] {
            let owner = try device([
                trip, photo, memory, F.trip("private"), F.media("hidden", trip: "private"),
                F.memory("secret", media: "hidden", text: "hidden memory")
            ])
            applySnapshot(owner)
            _ = owner.driver.send()

            func row(_ author: String, _ text: String, hidden: Bool = false) -> SyncRecord {
                let parent = hidden ? "secret" : memory.id
                if type == .comment { return F.comment("c", memory: parent, text: text, author: author) }
                if type == .memoryRevision {
                    return SyncRecord(type: type, id: "c", fields: [
                        "memoryID": .reference(parent), "text": .string(text),
                        "editedBy": .string(author), "editedAt": .date(F.at(1))
                    ])
                }
                return SyncRecord(type: type, id: "c", fields: [
                    "scopeRaw": .string("trip"), "scopeKey": .string(hidden ? "private" : trip.id),
                    "authorAccountID": .string(author), "text": .string(text), "updatedAt": .date(F.at(1))
                ])
            }

            let base = row(F.partnerAccount, "base")
            owner.coordinator.state.setBase(base, recordName: "c", systemFields: nil)
            owner.local.write(row(F.partnerAccount, "partner edit"))
            applySnapshot(owner)
            XCTAssertTrue(owner.coordinator.pending.isEmpty, type.rawValue)
            let snapshot = Array(owner.local.records.values)
            let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(["t"]), records: snapshot)
            XCTAssertTrue(keys.contains(base.key))
            let allowed = row(SyncAccountMap.localAlias, "shared edit")
            let privateRow = row(SyncAccountMap.localAlias, "private edit", hidden: true)
            let sync = owner.coordinator
            if afterQueueing {
                owner.local.write(allowed)
                sync.reconcileSharedSnapshot(snapshot, keys: keys, memoryChanges: nil)
                XCTAssertEqual(sync.pending.pending(base.key)?.operation, .save, type.rawValue)
            }
            owner.local.write(privateRow)
            if !afterQueueing {
                sync.reconcileSharedSnapshot(snapshot, keys: keys, memoryChanges: nil)
                XCTAssertNil(sync.pending.pending(base.key), type.rawValue)
            }
            XCTAssertTrue(sync.outgoingBatch().isEmpty, type.rawValue)
            XCTAssertNil(sync.pending.pending(base.key), type.rawValue)

            owner.local.write(allowed)
            sync.reconcileSharedSnapshot(snapshot, keys: keys, memoryChanges: nil)
            guard case let .save(sent, _, _, _) = try XCTUnwrap(sync.outgoingBatch().first) else {
                return XCTFail(type.rawValue)
            }
            XCTAssertEqual(sent["text"]?.stringValue, "shared edit", type.rawValue)
        }
    }

    func testChangedReferenceWaitsEvenWhenBothParentsAreShared() throws {
        let second = F.memory("second", media: "p", text: "second")
        let owner = try device([trip, photo, memory, second])
        applySnapshot(owner)
        _ = owner.driver.send()
        let first = F.comment("c", memory: memory.id, text: "first")
        owner.local.write(first)
        let snapshot = Array(owner.local.records.values)
        let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(["t"]), records: snapshot)
        owner.local.write(F.comment("c", memory: second.id, text: "moved"))
        owner.coordinator.reconcileSharedSnapshot(snapshot, keys: keys, memoryChanges: nil)
        XCTAssertTrue(owner.coordinator.outgoingBatch().isEmpty)
        applySnapshot(owner)
        XCTAssertEqual(owner.coordinator.outgoingBatch().map(\.change.key), [first.key])
    }
}

extension OutboundSnapshotTests {
    func testLiveAncestorsBeforeReconciliation() throws {
        try checkLiveAncestors(afterQueueing: false)
    }

    func testLiveAncestorsAtBatchConstruction() throws {
        try checkLiveAncestors(afterQueueing: true)
    }

    private func checkLiveAncestors(afterQueueing: Bool) throws {
        enum Change: CaseIterable { case memoryMove, photoMove, missingMemory, missingPhoto, missingTrip, ambiguous, shared }
        for type in [SyncRecordType.comment, .memoryRevision] {
            for change in Change.allCases {
                if change == .ambiguous && type != .memoryRevision { continue }
                let context = "\(type) \(change)"
                let owner = try device([trip, photo, memory, F.trip("private"), F.media("hidden", trip: "private")])
                let sync = owner.coordinator
                applySnapshot(owner)
                _ = owner.driver.send()
                func child(_ author: String, _ words: String) -> SyncRecord {
                    if type == .comment { return F.comment("c", memory: memory.id, text: words, author: author) }
                    return SyncRecord(type: type, id: "c", fields: [
                        "memoryID": .reference(memory.id), "editedBy": .string(author),
                        "text": .string(words), "editedAt": .date(F.at(1))
                    ])
                }
                let base = child(F.partnerAccount, "base")
                sync.state.setBase(base, recordName: "c", systemFields: nil)
                owner.local.write(child(F.partnerAccount, "partner edit"))
                applySnapshot(owner)
                XCTAssertTrue(sync.pending.isEmpty, context)
                let rows = Array(owner.local.records.values)
                let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(["t"]), records: rows)
                owner.local.write(child(SyncAccountMap.localAlias, "local edit"))
                if afterQueueing {
                    sync.reconcileSharedSnapshot(rows, keys: keys, memoryChanges: nil)
                    XCTAssertEqual(sync.pending.pending(base.key)?.operation, .save, context)
                }
                switch change {
                case .memoryMove: owner.local.write(F.memory(memory.id, media: "hidden", text: "moved"))
                case .photoMove: owner.local.write(F.media(photo.id, trip: "private"))
                case .missingMemory: owner.local.remove(memory.key)
                case .missingPhoto: owner.local.remove(photo.key)
                case .missingTrip: owner.local.remove(trip.key)
                case .ambiguous: owner.local.write(F.comment(memory.id, memory: memory.id, text: "same ID"))
                case .shared: break
                }
                if !afterQueueing {
                    sync.reconcileSharedSnapshot(rows, keys: keys, memoryChanges: nil)
                    if change != .shared { XCTAssertNil(sync.pending.pending(base.key), context) }
                }
                let batch = sync.outgoingBatch()
                if change == .shared {
                    XCTAssertEqual(batch.map(\.change.key), [base.key], context)
                    guard case let .save(sent, _, _, _) = try XCTUnwrap(batch.first) else { return XCTFail(context) }
                    XCTAssertEqual(sent.string("text"), "local edit", context)
                } else {
                    XCTAssertTrue(batch.isEmpty, context)
                    XCTAssertNil(sync.pending.pending(base.key), context)
                }
            }
        }
    }
}

extension OutboundSnapshotTests {
    func testRevisionRequiresUniqueSnapshotAndLiveParent() throws {
        let owner = try device([trip, photo, memory])
        applySnapshot(owner)
        _ = owner.driver.send()
        let revision = SyncRecord(type: .memoryRevision, id: "r", fields: [
            "memoryID": .reference(memory.id), "editedBy": .string(SyncAccountMap.localAlias),
            "text": .string("revision"), "editedAt": .date(F.at(1))
        ])
        owner.local.write(revision)
        let rows = Array(owner.local.records.values)
        for duplicate in [trip, photo, memory, F.comment(memory.id, memory: memory.id, text: "other type")] {
            let snapshot = rows + [duplicate]
            let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(["t"]), records: snapshot)
            owner.coordinator.reconcileSharedSnapshot(snapshot, keys: keys, memoryChanges: nil)
            XCTAssertNil(owner.coordinator.pending.pending(revision.key), duplicate.type.rawValue)
            XCTAssertFalse(owner.coordinator.outgoingBatch().contains { $0.change.key == revision.key })
        }
        applySnapshot(owner)
        XCTAssertTrue(owner.coordinator.outgoingBatch().contains { $0.change.key == revision.key })
    }
}

extension OutboundSnapshotTests {
    private enum ScopeMutation: CaseIterable {
        case unchanged, photoPrivate, photoDeleted, tripDeleted, dayChanged, placeRenamed, photoMovedPlace
        case placeDeleted, placeReparented, memoryPrivate, memoryDeleted, sourceDeleted, sourcePrivate
        case tagLinkDeleted, groupLinkDeleted, dailyPrivate, dailyDeleted, flagsOff
        case alternatePhoto, alternatePlace, alternateSource
    }

    func testSchemaMatrixBeforeQueueing() throws {
        try checkSchemaMatrix(afterQueueing: false)
    }

    func testSchemaMatrixBeforeBatching() throws {
        try checkSchemaMatrix(afterQueueing: true)
    }

    private func checkSchemaMatrix(afterQueueing: Bool) throws {
        for change in ScopeMutation.allCases {
            let rows = matrixRows(change)
            let owner = try device(rows)
            let sync = owner.coordinator
            let store = owner.local
            var daily: Set<String> = ["post"]
            var flags = true
            sync.coupleRitualsEnabled = { flags }
            sync.voiceMemoriesEnabled = { flags }
            sync.dailyBelongsToZone = { row in
                daily.contains(row.string("dailyMomentID") ?? row.id)
            }
            func resolve(_ records: [SyncRecord]) -> Set<SyncRecordKey> {
                SharingScopeResolver.includedKeys(scope: .selectedTrips(["t"]), records: records,
                    sharedDailyMomentIDs: daily, coupleRitualsEnabled: flags, voiceMemoriesEnabled: flags)
            }
            let keys = resolve(rows)
            let context = "\(change), after queueing = \(afterQueueing)"
            XCTAssertEqual(Set(rows.map(\.type)), Set(SyncRecordType.allCases), context)
            XCTAssertEqual(Set(keys.map(\.type)), Set(SyncRecordType.allCases.filter { $0.spaces.contains(.shared) }), context)
            if afterQueueing {
                sync.reconcileSharedSnapshot(rows, keys: keys, memoryChanges: nil)
                XCTAssertEqual(Set(sync.pending.keys(for: .save)), keys, context)
            }
            switch change {
            case .unchanged: break
            case .photoPrivate, .alternatePhoto, .alternatePlace, .alternateSource:
                store.write(F.media("p", trip: "private", place: "spot"))
            case .photoDeleted: store.remove(photo.key)
            case .tripDeleted: store.remove(trip.key)
            case .dayChanged: store.write(F.media("p", trip: "t", place: "spot", day: "another"))
            case .placeRenamed: store.write(F.place("spot", name: "Hill", parent: "area"))
            case .photoMovedPlace: store.write(F.media("p", trip: "t", place: "elsewhere"))
            case .placeDeleted: store.remove(SyncRecordKey(.place, "spot"))
            case .placeReparented: store.write(F.place("spot", name: "Lake"))
            case .memoryPrivate: store.write(F.memory("m", media: "hidden", text: "private"))
            case .memoryDeleted: store.remove(memory.key)
            case .sourceDeleted: store.remove(SyncRecordKey(.photoNote, "source"))
            case .sourcePrivate:
                var source = try XCTUnwrap(store.record(for: SyncRecordKey(.photoNote, "source")))
                source["mediaID"] = .reference("hidden")
                store.write(source)
            case .tagLinkDeleted: store.remove(F.mediaTag(media: "p", tag: "tag").key)
            case .groupLinkDeleted: store.remove(F.groupItem(group: "group", media: "p").key)
            case .dailyPrivate: daily.removeAll()
            case .dailyDeleted:
                daily.removeAll()
                store.remove(SyncRecordKey(.dailyMoment, "post"))
            case .flagsOff: flags = false
            }
            let live = resolve(Array(store.records.values))
            if !afterQueueing {
                sync.reconcileSharedSnapshot(rows, keys: keys, memoryChanges: nil)
                XCTAssertEqual(Set(sync.pending.keys(for: .save)), live, context)
            }
            let sent = Set(sync.outgoingBatch().filter { $0.change.operation == .save }.map(\.change.key))
            XCTAssertEqual(sent, live, "\(context) extra \(sent.subtracting(live)), missing \(live.subtracting(sent))")
        }
    }

    private func matrixRows(_ change: ScopeMutation) -> [SyncRecord] {
        func row(_ type: SyncRecordType, _ id: String, _ fields: [String: SyncValue] = [:]) -> SyncRecord {
            var result = SyncRecord(type: type, id: id, fields: fields)
            switch type.spec.ownership {
            case .perAccount(let field), .authored(let field): result[field] = .string(SyncAccountMap.localAlias)
            case .shared, .appendOnly: break
            }
            return result
        }
        let media: [String: SyncValue] = ["mediaID": .reference("p")]
        let daily: [String: SyncValue] = ["dailyMomentID": .reference("post")]
        var rows = [
            trip, F.trip("private"), F.media("p", trip: "t", place: "spot"), F.media("hidden", trip: "private"),
            F.place("spot", name: " Lake ", parent: "area"), F.place("area", name: "Area"),
            F.tag("tag", name: "Tag"), F.mediaTag(media: "p", tag: "tag"),
            F.group("group", name: "Group"), F.groupItem(group: "group", media: "p"),
            memory, F.comment("comment", memory: "m", text: "comment"), F.favorite(media: "p", on: true),
            row(.previewAsset, "preview", media), row(.placeOverride, "override", media),
            row(.placeOverride, "areaOverride", ["placeID": .reference("area")]),
            row(.photoNote, "source", media), row(.placeNote, "lake", ["placeKey": .string("lake")]),
            row(.placeNote, "areaNote", ["placeKey": .string("area")]),
            row(.placeNote, "bySource", ["sourceNoteID": .reference("source")]),
            row(.collectionMemory, "day", [
                "scopeRaw": .string("day"), "scopeKey": .string("2023-11-14"), "sourceNoteID": .reference(SourceNotes.chapters(["t"]))
            ]),
            row(.collectionMemory, "chapter", ["scopeRaw": .string("trip"), "scopeKey": .string("t")]),
            row(.collectionMemory, "fromPhoto", ["sourceNoteID": .reference("source")]),
            row(.dailyMoment, "post"), row(.dailyReply, "reply", daily), row(.dailyReaction, "reaction", daily),
            row(.memoryStamp, "stamp", ["memoryID": .reference("m")]), row(.voiceMemory, "voice", media),
            row(.timeCapsule, "letter", media), row(.timeCapsule, "standalone"),
            row(.milestoneDate, "milestone"), row(.wishlistPlace, "wish"),
            row(.person, "person"), row(.peopleGroup, "people"), row(.knownPlaceBook, "book"),
            row(.faceObservation, "face", media), row(.circleMeta, "circle")
        ]
        if change == .alternatePhoto || change == .alternatePlace || change == .alternateSource {
            let place = change == .alternatePhoto ? "spot" : "second"
            rows.append(F.media("q", trip: "t", place: place))
            rows.append(F.mediaTag(media: "q", tag: "tag"))
            rows.append(F.groupItem(group: "group", media: "q"))
            if change == .alternatePlace { rows.append(F.place("second", name: "LAKE", parent: "area")) }
            if change == .alternateSource {
                rows.append(row(.photoNote, "otherSource", ["mediaID": .reference("q")]))
                rows.append(row(.placeNote, "both", ["placeKey": .string("lake"), "sourceNoteID": .reference("otherSource")]))
            }
        }
        for parent in ["m", "comment", "lake", "day", "source", "chapter", "fromPhoto", "areaNote", "bySource"] {
            var fields: [String: SyncValue] = ["memoryID": .reference(parent)]
            if let text = rows.first(where: { $0.id == parent && ($0.type == .placeNote || $0.type == .collectionMemory) }) {
                fields["reason"] = .string(SyncMerger.conflictReason(for: text.type, source: text.string("sourceNoteID")))
            }
            rows.append(row(.memoryRevision, "revision-" + parent, fields))
        }
        return rows
    }
}

extension OutboundSnapshotTests {
    func testBulkLivePhotosExpireBeforeBatching() throws {
        let folder = F.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let local = LookupStore()
        let sync = SyncCoordinator(
            accounts: SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount),
            state: try SyncStateStore(folder: folder), database: .privateDatabase, local: local, scaleEnabled: true
        )
        let rows = [trip, photo, F.media("q", trip: "t"), memory]
        for row in rows { local.apply(row) }
        local.apply(F.media("q", trip: "private"))
        sync.reconcileSharedSnapshot(rows, keys: Set(rows.map(\.key)), memoryChanges: nil)
        XCTAssertEqual(local.bulkReads, 1)
        XCTAssertEqual(Set(sync.pending.keys(for: .save)), [trip.key, photo.key, memory.key])
        local.apply(F.media("p", trip: "private"))
        XCTAssertEqual(sync.outgoingBatch().map(\.change.key), [trip.key])
    }
}

extension OutboundSnapshotTests {
    func testBlockedRetryKeepsFirstWriteEvidenceUntilResolvedExit() throws {
        let owner = try device([trip, photo, F.trip("private")])
        applySnapshot(owner)
        _ = owner.driver.send()
        owner.edit(memory)
        let sync = owner.coordinator
        guard case let .save(sent, name, fields, change) = try XCTUnwrap(sync.outgoingBatch().first) else {
            return XCTFail("A direct addition on a selected photo should upload immediately")
        }
        owner.local.write(F.media(photo.id, trip: "private"))
        XCTAssertTrue(sync.outgoingBatch().isEmpty)
        applySnapshot(owner)
        XCTAssertNil(sync.pending.pending(memory.key))
        sync.didSave(change, serverRecord: sent, recordName: name, systemFields: fields)
        XCTAssertEqual(sync.pending.pending(memory.key)?.operation, .delete)
        XCTAssertEqual(owner.local.record(for: memory.key), memory)
    }
}
