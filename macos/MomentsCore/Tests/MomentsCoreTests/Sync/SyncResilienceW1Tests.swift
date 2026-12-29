import Foundation
import XCTest
@testable import MomentsCore

/// W1 backend resilience unit tests (pure `MomentsCore`, runs on Linux):
/// - S-02: `.save` preserves `entry.recordName` so `inFlight` matches archived `systemFields`;
/// - S-04: delete-vs-edit authored text rescue on `fetchedDeletion` and
///   `saveFailedBecauseRecordIsGone`, Mac cascade deletion rescue parity, and
///   `.comment` anchor support for `MemoryRevision`;
/// - S-07: `PhoneSettingsRule.syncDiagnostics` owner/partner role, error codes,
///   and `SyncDiagnostics.OwnZone` rendering.
final class SyncResilienceW1Tests: XCTestCase {
    // MARK: - S-02: Preserve existing recordName on save

    func testOutgoingSavePreservesExistingServerRecordNameEvenWhenKeyChanges() throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "sync-resilience-s02-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }

        let state = try SyncStateStore(folder: dir)
        let local = InMemorySyncLocalStore()
        let accounts = SyncAccountMap(currentAccountID: SyncFixtures.ownerAccount, partnerAccountID: nil)
        let newKey = Data(repeating: 0xAA, count: 32)
        let coordinator = SyncCoordinator(
            accounts: accounts,
            state: state,
            database: .privateDatabase,
            space: .own,
            local: local,
            recordNameBuilder: { type, wireID in
                OwnZoneRecordName.make(type: type, wireID: wireID, key: newKey)
            }
        )

        // Simulate a record originally fetched under an older key's recordName.
        let legacyRecordName = "ok-legacy-0123456789abcdef"
        var trip = SyncFixtures.trip("t-legacy", name: "Old Name", at: 10)
        trip[SyncSchema.idField] = .string("t-legacy")
        let fakeSystemFields = Data("legacy-system-fields".utf8)
        coordinator.fetched(trip, recordName: legacyRecordName, systemFields: fakeSystemFields)

        // Edit the trip locally under the new key.
        var edited = local.record(for: SyncRecordKey(.trip, "t-legacy"))!
        edited["name"] = .string("Renamed Locally")
        edited["updatedAt"] = .date(SyncFixtures.at(20))
        local.apply(edited)
        coordinator.updateSharedKeys([edited.key])
        coordinator.reconcile(localRecords: Array(local.records.values))

        let batch = coordinator.outgoingBatch()
        XCTAssertEqual(batch.count, 1)
        guard case .save(_, let outgoingName, let systemFields, let change) = batch[0] else {
            return XCTFail("expected a .save outgoing item")
        }
        XCTAssertEqual(
            outgoingName,
            legacyRecordName,
            "saving an existing record with systemFields must preserve its existing server recordName"
        )
        XCTAssertEqual(systemFields, fakeSystemFields)

        // Confirming the save with the legacy recordName clears the pending queue.
        coordinator.didSave(change, serverRecord: edited, recordName: legacyRecordName, systemFields: fakeSystemFields)
        XCTAssertTrue(coordinator.pending.isEmpty)
    }

    // MARK: - X-10: Deletes still flow when saves are held (storage full)

    func testOutgoingBatchDeletesOnlyEmitsDeletesWhileHoldingSaves() throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "sync-resilience-x10-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }

        let state = try SyncStateStore(folder: dir)
        let local = InMemorySyncLocalStore()
        let accounts = SyncAccountMap(currentAccountID: SyncFixtures.ownerAccount, partnerAccountID: nil)
        let coordinator = SyncCoordinator(
            accounts: accounts,
            state: state,
            database: .privateDatabase,
            space: .shared,
            local: local
        )

        let existing = SyncFixtures.trip("t-del", name: "To Delete", at: 1)
        let fresh = SyncFixtures.trip("t-save", name: "New Trip", at: 2)
        state.setBase(existing, recordName: SyncRecordName.make(type: .trip, id: "t-del"), systemFields: nil)
        local.apply(fresh)
        coordinator.updateSharedKeys([fresh.key, existing.key])
        coordinator.localRecordChanged(fresh.key)
        coordinator.localRecordDeleted(existing.key)

        // While storage is full (`deletesOnly: true`), only the delete goes out and the save stays queued.
        let deletesOnly = coordinator.outgoingBatch(limit: 1, deletesOnly: true)
        XCTAssertEqual(deletesOnly.count, 1)
        guard case .delete(.trip, _, _) = deletesOnly[0] else {
            return XCTFail("expected only .delete when deletesOnly is true")
        }
        XCTAssertTrue(coordinator.pending.hasPendingSave(fresh.key), "held save must remain in pending queue")
    }

    // MARK: - S-04: Delete-vs-Edit Text Data-Loss Protection

    func testSaveFailedBecauseRecordIsGonePreservesUnsyncedAuthoredTextAsLocalRevision() throws {
        let server = InMemorySyncServer()
        let owner = try SimulatedDevice(account: SyncFixtures.ownerAccount, partner: SyncFixtures.partnerAccount, server: server, database: .privateDatabase)
        let laptop = try SimulatedDevice(account: SyncFixtures.ownerAccount, partner: SyncFixtures.partnerAccount, server: server, database: .privateDatabase)

        let trip = SyncFixtures.trip("t1", name: "Lisbon", at: 1)
        let photo = SyncFixtures.media("m1", trip: "t1")
        let memory = SyncFixtures.memory("mem1", media: "m1", text: "original words", at: 3)
        let placeNote = SyncRecord(type: .placeNote, id: "pn1", fields: [
            "placeKey": .string("lisbon"),
            "placeName": .string("Lisbon"),
            "text": .string("original place note"),
            "authorAccountID": .string(SyncAccountMap.localAlias),
            "createdAt": .date(SyncFixtures.at(3)),
            "updatedAt": .date(SyncFixtures.at(3))
        ])
        let collectionMemory = SyncRecord(type: .collectionMemory, id: "cm1", fields: [
            "scopeRaw": .string("trip"),
            "scopeKey": .string("t1"),
            "text": .string("original trip note"),
            "authorAccountID": .string(SyncAccountMap.localAlias),
            "createdAt": .date(SyncFixtures.at(3)),
            "updatedAt": .date(SyncFixtures.at(3))
        ])
        let comment = SyncFixtures.comment("c1", memory: "mem1", text: "original comment", at: 4)

        for record in [trip, photo, memory, placeNote, collectionMemory, comment] {
            owner.local.apply(record)
        }
        owner.coordinator.updateSharedKeys(Set([trip, photo, memory, placeNote, collectionMemory, comment].map(\.key)), wholeLibrary: true)
        owner.coordinator.reconcile(localRecords: Array(owner.local.records.values))
        owner.driver.send()
        laptop.driver.fetch()

        laptop.coordinator.updateSharedKeys(Set(laptop.local.records.keys), wholeLibrary: true)

        // Laptop edits all four authored text types offline.
        var editedMemory = laptop.local.record(for: memory.key)!
        editedMemory["text"] = .string("unsynced offline memory words")
        editedMemory["updatedAt"] = .date(SyncFixtures.at(50))
        laptop.edit(editedMemory)

        var editedPlaceNote = laptop.local.record(for: placeNote.key)!
        editedPlaceNote["text"] = .string("unsynced offline place note")
        editedPlaceNote["updatedAt"] = .date(SyncFixtures.at(50))
        laptop.edit(editedPlaceNote)

        var editedCollection = laptop.local.record(for: collectionMemory.key)!
        editedCollection["text"] = .string("unsynced offline trip note")
        editedCollection["updatedAt"] = .date(SyncFixtures.at(50))
        laptop.edit(editedCollection)

        var editedComment = laptop.local.record(for: comment.key)!
        editedComment["text"] = .string("unsynced offline comment")
        editedComment["updatedAt"] = .date(SyncFixtures.at(50))
        laptop.edit(editedComment)

        // Owner deletes those records and pushes first.
        for key in [memory.key, placeNote.key, collectionMemory.key, comment.key] {
            owner.delete(key)
        }
        owner.driver.send()

        // Laptop tries to push its offline edits and hits `.unknownItem` (`saveFailedBecauseRecordIsGone`).
        laptop.driver.send()

        // Deleted records must NOT be recreated on server or locally.
        XCTAssertNil(laptop.local.record(for: memory.key))
        XCTAssertNil(laptop.local.record(for: placeNote.key))
        XCTAssertNil(laptop.local.record(for: collectionMemory.key))
        XCTAssertNil(laptop.local.record(for: comment.key))
        XCTAssertNil(server.record(type: .memory, recordName: SyncRecordName.make(type: .memory, id: "mem1")))

        // Every unsynced offline text edit MUST be rescued as a local MemoryRevision.
        let revisions = laptop.local.records.values.filter { $0.type == .memoryRevision }
        let rescuedByTarget = Dictionary(uniqueKeysWithValues: revisions.compactMap { rev -> (String, (String, String))? in
            guard let target = rev["memoryID"]?.stringValue,
                  let text = rev["text"]?.stringValue,
                  let reason = rev["reason"]?.stringValue else { return nil }
            return (target, (text, reason))
        })
        XCTAssertEqual(rescuedByTarget["mem1"]?.0, "unsynced offline memory words")
        XCTAssertEqual(rescuedByTarget["mem1"]?.1, SyncMerger.deleteConflictReason)
        XCTAssertEqual(rescuedByTarget["pn1"]?.0, "unsynced offline place note")
        XCTAssertEqual(rescuedByTarget["pn1"]?.1, "deleteConflict:PlaceNote:")
        XCTAssertEqual(rescuedByTarget["cm1"]?.0, "unsynced offline trip note")
        XCTAssertEqual(rescuedByTarget["cm1"]?.1, "deleteConflict:CollectionMemory:")
        XCTAssertEqual(rescuedByTarget["c1"]?.0, "unsynced offline comment")
        XCTAssertEqual(rescuedByTarget["c1"]?.1, "deleteConflict:Comment")
    }

    func testFetchedDeletionPreservesUnsyncedLocalTextEditWithoutCreatingSpuriousRevisionsForUneditedDeletes() throws {
        let server = InMemorySyncServer()
        let owner = try SimulatedDevice(account: SyncFixtures.ownerAccount, partner: SyncFixtures.partnerAccount, server: server, database: .privateDatabase)
        let laptop = try SimulatedDevice(account: SyncFixtures.ownerAccount, partner: SyncFixtures.partnerAccount, server: server, database: .privateDatabase)

        let trip = SyncFixtures.trip("t1", name: "Porto", at: 1)
        let photo = SyncFixtures.media("m1", trip: "t1")
        let editedMem = SyncFixtures.memory("mem-edited", media: "m1", text: "before edit", at: 3)
        let untouchedMem = SyncFixtures.memory("mem-untouched", media: "m1", text: "never edited locally", at: 3)
        for r in [trip, photo, editedMem, untouchedMem] { owner.local.apply(r) }
        owner.coordinator.updateSharedKeys(Set([trip, photo, editedMem, untouchedMem].map(\.key)))
        owner.coordinator.reconcile(localRecords: Array(owner.local.records.values))
        owner.driver.send()
        laptop.driver.fetch()

        // Laptop edits only `mem-edited` offline (not yet sent).
        var localEdit = laptop.local.record(for: editedMem.key)!
        localEdit["text"] = .string("fresh offline paragraph")
        localEdit["updatedAt"] = .date(SyncFixtures.at(40))
        laptop.edit(localEdit)

        // Owner deletes both memories; laptop fetches BEFORE sending.
        owner.delete(editedMem.key)
        owner.delete(untouchedMem.key)
        owner.driver.send()
        laptop.driver.fetch()

        XCTAssertNil(laptop.local.record(for: editedMem.key))
        XCTAssertNil(laptop.local.record(for: untouchedMem.key))
        let revisions = laptop.local.records.values.filter { $0.type == .memoryRevision }
        XCTAssertEqual(revisions.count, 1, "only the record with unsynced local text edits produces a delete-conflict revision")
        XCTAssertEqual(revisions.first?["memoryID"], .reference("mem-edited"))
        XCTAssertEqual(revisions.first?["text"], .string("fresh offline paragraph"))
    }

    func testMacCascadeDeletionRescuesPartnersUnsentMemoryWhenOwnersPhotoIsDeleted() throws {
        let server = InMemorySyncServer()
        let owner = try SimulatedDevice(account: SyncFixtures.ownerAccount, partner: SyncFixtures.partnerAccount, server: server, database: .privateDatabase)
        let partner = try SimulatedDevice(account: SyncFixtures.partnerAccount, partner: SyncFixtures.ownerAccount, server: server, database: .sharedDatabase)
        partner.local.deletesAlongAsTheAppDoes = true

        let trip = SyncFixtures.trip("t1", name: "Kyoto", at: 1)
        let photo = SyncFixtures.media("m1", trip: "t1")
        owner.local.apply(trip)
        owner.local.apply(photo)
        owner.coordinator.updateSharedKeys([trip.key, photo.key])
        owner.coordinator.reconcile(localRecords: Array(owner.local.records.values))
        owner.driver.send()
        partner.driver.fetch()

        // Partner writes a brand-new memory on owner's photo while offline (Mac mode: isPhoneMode == false).
        let herMemory = SyncFixtures.memory("her-unsent-mem", media: "m1", text: "tea house by the river", at: 20)
        partner.edit(herMemory)
        XCTAssertTrue(partner.coordinator.pending.hasPendingSave(herMemory.key))

        // Owner deletes photo `m1` and pushes; partner Mac fetches deletion first (triggering SwiftData cascade).
        owner.delete(photo.key)
        owner.driver.send()
        partner.driver.fetch()

        XCTAssertNil(partner.local.record(for: photo.key), "owner's deleted photo leaves partner's Mac")
        XCTAssertEqual(
            partner.local.record(for: herMemory.key)?["text"],
            .string("tea house by the river"),
            "Mac cascade rescue must preserve partner's unsent memory when parent photo is deleted"
        )
    }

    func testMemoryRevisionAnchoredToCommentIsIncludedInSharingScopeAndSyncs() throws {
        let trip = SyncFixtures.trip("t1", name: "Sintra", at: 1)
        let photo = SyncFixtures.media("m1", trip: "t1")
        let memory = SyncFixtures.memory("mem1", media: "m1", text: "sunset", at: 3)
        let comment = SyncFixtures.comment("c1", memory: "mem1", text: "loved this", at: 4)
        let revision = SyncMerger.keptRevision(of: comment, text: "earlier comment text")

        // Anchor keys include `.comment`.
        XCTAssertTrue(revision.anchorKeys().contains(SyncRecordKey(.comment, "c1")))

        // SharingScopeResolver includes the comment's revision.
        let included = SharingScopeResolver.includedKeys(
            scope: .selectedTrips(["t1"]),
            records: [trip, photo, memory, comment, revision]
        )
        XCTAssertTrue(included.contains(comment.key))
        XCTAssertTrue(included.contains(revision.key), "comment conflict revision must enter shared scope")

        // End-to-end two-device conflict on a comment syncs its MemoryRevision.
        let server = InMemorySyncServer()
        let owner = try SimulatedDevice(account: SyncFixtures.ownerAccount, partner: SyncFixtures.partnerAccount, server: server, database: .privateDatabase)
        let laptop = try SimulatedDevice(account: SyncFixtures.ownerAccount, partner: SyncFixtures.partnerAccount, server: server, database: .privateDatabase)
        for r in [trip, photo, memory, comment] { owner.local.apply(r) }
        owner.coordinator.updateSharedKeys([trip.key, photo.key, memory.key, comment.key])
        owner.coordinator.reconcile(localRecords: Array(owner.local.records.values))
        owner.driver.send()
        laptop.driver.fetch()

        laptop.coordinator.updateSharedKeys(Set(laptop.local.records.keys))
        var ownerEdit = owner.local.record(for: comment.key)!
        ownerEdit["text"] = .string("desktop comment")
        ownerEdit["updatedAt"] = .date(SyncFixtures.at(100))
        owner.edit(ownerEdit)

        var laptopEdit = laptop.local.record(for: comment.key)!
        laptopEdit["text"] = .string("laptop comment")
        laptopEdit["updatedAt"] = .date(SyncFixtures.at(200))
        laptop.edit(laptopEdit)

        owner.driver.send()
        laptop.driver.send()
        owner.driver.fetch()

        let ownerRevisions = owner.local.records.values.filter { $0.type == .memoryRevision && $0["memoryID"] == .reference("c1") }
        XCTAssertEqual(ownerRevisions.map { $0["text"] }, [.string("desktop comment")])
    }

    // MARK: - S-07: Diagnostics Role & OwnSync Lines

    func testPhoneSettingsSyncDiagnosticsDistinguishesOwnerAndPartnerAndIncludesOwnSync() {
        let now = Date(timeIntervalSince1970: 1_700_000_500)
        let own = SyncDiagnostics.OwnZone(
            isActive: true,
            changesWaiting: 2,
            isSyncing: false,
            storageFull: true,
            lastSync: now,
            lastSyncError: "CKErrorDomain/25",
            lastSyncErrorMessage: "Quota exceeded for /Volumes/Synthetic/file.jpg"
        )
        let ownerDiag = PhoneSettingsRule.syncDiagnostics(
            facts: SyncStatusFacts(account: .signedIn, sharing: .joined, unsent: 1),
            sharedChapterCount: 3,
            isOwner: true,
            lastSync: now,
            lastSyncError: "CKErrorDomain/4",
            lastSharingError: "CKErrorDomain/9",
            ownSync: own
        )
        XCTAssertEqual(ownerDiag.state, .sharedOwner)
        XCTAssertEqual(ownerDiag.lastSyncError, "CKErrorDomain/4")
        XCTAssertEqual(ownerDiag.lastSharingError, "CKErrorDomain/9")
        XCTAssertEqual(ownerDiag.ownSync?.lastSyncErrorMessage, "Quota exceeded for <path>")

        let partnerDiag = PhoneSettingsRule.syncDiagnostics(
            facts: SyncStatusFacts(account: .signedIn, sharing: .joined, unsent: 1),
            sharedChapterCount: 3,
            isOwner: false
        )
        XCTAssertEqual(partnerDiag.state, .sharedPartner)

        let report = DiagnosticsReport(
            appVersion: "1.0.0",
            buildNumber: "1",
            systemVersion: "15.6",
            architecture: "arm64",
            sync: ownerDiag,
            counts: [],
            events: []
        )
        let text = report.text
        XCTAssertTrue(text.contains("  state: shared (owner side)\n"), text)
        XCTAssertTrue(text.contains("  own zone active: yes\n"), text)
        XCTAssertTrue(text.contains("  own changes waiting: 2\n"), text)
        XCTAssertTrue(text.contains("  own storage full: yes\n"), text)
        XCTAssertTrue(text.contains("  own last sync error: CKErrorDomain/25\n"), text)
        XCTAssertTrue(text.contains("  own last sync error message: Quota exceeded for <path>\n"), text)
        XCTAssertFalse(text.contains("Synthetic"), text)
    }
}
