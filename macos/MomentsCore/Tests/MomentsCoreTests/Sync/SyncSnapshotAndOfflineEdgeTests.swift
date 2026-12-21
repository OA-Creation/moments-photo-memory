import Foundation
import XCTest
@testable import MomentsCore

/// Edge-case coverage for PR #592 sync boundary scenarios at the pure
/// `MomentsCore` layer (runs on Linux CI and macOS):
/// 1. Consecutive edits and revert (A -> B -> A) coalescing and no-op reconcile.
/// 2. Out-of-order and duplicate remote record / deletion delivery (idempotency).
/// 3. Joining a share when the local library already holds the same photo(s)
///    (both `SyncCoordinator` ID collision and `SharedTripJoinPlanner` /
///    `SamePhotoMatcher` deduplication).
/// 4. Offline backlog of mixed inserts, edits, deletes and conflicts persisted
///    across relaunch and caught up in one pass (including >200-record batches
///    crossing `SyncPendingQueue.nextBatch(limit:)`).
///
/// Synthetic data and in-memory stores only.
final class SyncSnapshotAndOfflineEdgeTests: XCTestCase {
    // MARK: - 1. Consecutive edits and revert (A -> B -> A)

    func testConsecutiveEditsCoalesceAndRevertToOriginalStateProducesNoUpload() throws {
        let server = InMemorySyncServer()
        let owner = try SimulatedDevice(
            account: SyncFixtures.ownerAccount,
            partner: SyncFixtures.partnerAccount,
            server: server,
            database: .privateDatabase,
            records: [
                SyncFixtures.trip("t1", name: "Coast", at: 1),
                SyncFixtures.media("m1", trip: "t1"),
                SyncFixtures.memory("mem1", media: "m1", text: "Original words", at: 3),
                SyncFixtures.comment("c1", memory: "mem1", text: "Original comment", at: 4)
            ]
        )
        let partner = try SimulatedDevice(
            account: SyncFixtures.partnerAccount,
            partner: SyncFixtures.ownerAccount,
            server: server,
            database: .sharedDatabase
        )

        let initialKeys = SharingScopeResolver.includedKeys(
            scope: .selectedTrips(["t1"]),
            records: Array(owner.local.records.values)
        )
        owner.coordinator.updateSharedKeys(initialKeys)
        owner.driver.send()
        partner.driver.fetch()
        partner.coordinator.updateSharedKeys(
            SharingScopeResolver.includedKeys(
                scope: .selectedTrips(["t1"]),
                records: Array(partner.local.records.values)
            )
        )

        // Two consecutive edits to the same record before sending coalesce into one pending entry.
        var edit1 = owner.local.record(for: SyncRecordKey(.comment, "c1"))!
        edit1["text"] = .string("First edit")
        edit1["updatedAt"] = .date(SyncFixtures.at(10))
        owner.edit(edit1)
        let seq1 = try XCTUnwrap(owner.coordinator.pending.pending(edit1.key)?.sequence)

        var edit2 = owner.local.record(for: SyncRecordKey(.comment, "c1"))!
        edit2["text"] = .string("Second edit")
        edit2["updatedAt"] = .date(SyncFixtures.at(20))
        owner.edit(edit2)
        let seq2 = try XCTUnwrap(owner.coordinator.pending.pending(edit2.key)?.sequence)

        XCTAssertEqual(owner.coordinator.pending.count, 1, "consecutive edits on one key must coalesce")
        XCTAssertGreaterThan(seq2, seq1)
        owner.driver.send()
        partner.driver.fetch()
        XCTAssertEqual(partner.local.record(for: edit2.key)?["text"], .string("Second edit"))

        // Edit A -> B -> A (same fields and timestamp) before reconcile must queue nothing.
        let baseline = owner.local.record(for: SyncRecordKey(.memory, "mem1"))!
        var temporary = baseline
        temporary["text"] = .string("Temporary draft")
        temporary["updatedAt"] = .date(SyncFixtures.at(30))
        owner.local.write(temporary)
        owner.local.write(baseline)
        owner.coordinator.reconcile(localRecords: Array(owner.local.records.values))
        XCTAssertTrue(owner.coordinator.pending.isEmpty, "editing and reverting to the base state before reconcile must not queue an upload")

        // Edit A -> B (synced), then revert back to A's text with a newer timestamp -> syncs cleanly.
        var syncedEdit = baseline
        syncedEdit["text"] = .string("Changed words")
        syncedEdit["updatedAt"] = .date(SyncFixtures.at(40))
        owner.edit(syncedEdit)
        owner.driver.send()
        partner.driver.fetch()
        XCTAssertEqual(partner.text(of: "mem1"), "Changed words")

        var reverted = syncedEdit
        reverted["text"] = .string("Original words")
        reverted["updatedAt"] = .date(SyncFixtures.at(50))
        owner.local.write(reverted)
        owner.coordinator.reconcile(localRecords: Array(owner.local.records.values))
        XCTAssertEqual(owner.coordinator.pending.count, 1)
        owner.driver.send()
        partner.driver.fetch()
        XCTAssertEqual(partner.text(of: "mem1"), "Original words")

        owner.coordinator.reconcile(localRecords: Array(owner.local.records.values))
        partner.coordinator.reconcile(localRecords: Array(partner.local.records.values))
        XCTAssertTrue(owner.coordinator.pending.isEmpty)
        XCTAssertTrue(partner.coordinator.pending.isEmpty)
    }

    // MARK: - 2. Out-of-order and duplicate remote delivery (idempotency)

    func testOutOfOrderAndDuplicateRemoteDeliveryIsIdempotent() throws {
        let folder = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let local = InMemorySyncLocalStore()
        let accounts = SyncAccountMap(currentAccountID: SyncFixtures.partnerAccount, partnerAccountID: SyncFixtures.ownerAccount)
        let coordinator = SyncCoordinator(
            accounts: accounts,
            state: try SyncStateStore(folder: folder),
            database: .sharedDatabase,
            local: local
        )

        // Deliver a deletion for a record that has never arrived yet -> safe no-op.
        coordinator.fetchedDeletion(type: .comment, recordName: SyncRecordName.make(type: .comment, id: "c-early-del"))
        XCTAssertTrue(local.records.isEmpty)
        XCTAssertTrue(coordinator.pending.isEmpty)

        // Deliver children strictly before their parents (reverse dependency order).
        let comment = SyncFixtures.comment("c-early-del", memory: "mem-oo", text: "Arrived first", author: SyncFixtures.ownerAccount, at: 5)
        let memory = SyncFixtures.memory("mem-oo", media: "m-oo", text: "Memory before photo", author: SyncFixtures.ownerAccount, at: 4)
        let mediaTag = SyncFixtures.mediaTag(media: "m-oo", tag: "tg-oo")
        let favorite = SyncFixtures.favorite(media: "m-oo", account: SyncFixtures.ownerAccount, on: true, at: 4)
        var media = SyncFixtures.media("m-oo", trip: "t-oo", place: "p-spot-oo")
        media["ownerAccountID"] = .string(SyncFixtures.ownerAccount)
        let tag = SyncFixtures.tag("tg-oo", name: "Harbor")
        let spot = SyncFixtures.place("p-spot-oo", name: "Pier", parent: "p-city-oo")
        let city = SyncFixtures.place("p-city-oo", name: "Port City")
        let trip = SyncFixtures.trip("t-oo", name: "Harbor Walk", at: 1)

        let reverseOrdered = [comment, memory, mediaTag, favorite, media, tag, spot, city, trip]
        for (idx, record) in reverseOrdered.enumerated() {
            let wire = accounts.toWire(record)
            let name = SyncRecordName.make(type: wire.type, id: wire.id)
            coordinator.fetched(wire, recordName: name, systemFields: Data("tag-\(idx)".utf8))
        }
        coordinator.zoneIsComplete = true

        XCTAssertEqual(local.records.count, reverseOrdered.count)
        let snapshotAfterFirst = local.records

        // Duplicate delivery of the exact same batch (including refreshed systemFields) must be idempotent.
        for (idx, record) in reverseOrdered.enumerated() {
            let wire = accounts.toWire(record)
            let name = SyncRecordName.make(type: wire.type, id: wire.id)
            let merge = coordinator.fetched(wire, recordName: name, systemFields: Data("tag-dup-\(idx)".utf8))
            XCTAssertNil(merge, "duplicate delivery of unchanged server record must not trigger a merge")
        }
        XCTAssertEqual(local.records, snapshotAfterFirst, "duplicate delivery must leave local records identical")

        let scope = SharingScopeResolver.includedKeys(scope: .selectedTrips(["t-oo"]), records: Array(local.records.values))
        coordinator.updateSharedKeys(scope)
        coordinator.reconcile(localRecords: Array(local.records.values))
        XCTAssertTrue(coordinator.pending.isEmpty, "duplicate out-of-order delivery must not enqueue echoes")

        // Duplicate remote deletion of the same record is also idempotent.
        let commentName = SyncRecordName.make(type: .comment, id: "c-early-del")
        coordinator.fetchedDeletion(type: .comment, recordName: commentName)
        XCTAssertNil(local.record(for: comment.key))
        coordinator.fetchedDeletion(type: .comment, recordName: commentName)
        XCTAssertNil(local.record(for: comment.key))
        XCTAssertTrue(coordinator.pending.isEmpty)
    }

    // MARK: - 3. Joining a share when local already holds the same photos (dedup)

    func testJoiningShareDeduplicatesMultipleMatchingLocalPhotosAtCoordinatorAndPlannerLayers() throws {
        // Part A: SyncCoordinator layer — 3 matching-ID local photos + 2 owner-only photos.
        let server = InMemorySyncServer()
        var ownerRecords: [SyncRecord] = [SyncFixtures.trip("t1", name: "Shared Coast", at: 1)]
        for i in 1...3 {
            ownerRecords.append(SyncFixtures.media("m-same-\(i)", trip: "t1"))
            ownerRecords.append(SyncFixtures.memory("his-mem-\(i)", media: "m-same-\(i)", text: "His note \(i)", at: Double(i + 10)))
        }
        for i in 1...2 {
            ownerRecords.append(SyncFixtures.media("m-his-\(i)", trip: "t1"))
            ownerRecords.append(SyncFixtures.memory("his-only-mem-\(i)", media: "m-his-\(i)", text: "His only \(i)", at: Double(i + 30)))
        }

        var partnerLocalRecords: [SyncRecord] = [SyncFixtures.trip("her-trip", name: "My Coast", at: 1)]
        for i in 1...3 {
            partnerLocalRecords.append(SyncFixtures.media("m-same-\(i)", trip: "her-trip"))
            partnerLocalRecords.append(SyncFixtures.memory("her-priv-\(i)", media: "m-same-\(i)", text: "Private \(i)", at: Double(i + 5)))
        }

        let owner = try SimulatedDevice(
            account: SyncFixtures.ownerAccount,
            partner: SyncFixtures.partnerAccount,
            server: server,
            database: .privateDatabase,
            records: ownerRecords
        )
        let partner = try SimulatedDevice(
            account: SyncFixtures.partnerAccount,
            partner: SyncFixtures.ownerAccount,
            server: server,
            database: .sharedDatabase,
            records: partnerLocalRecords
        )

        owner.coordinator.updateSharedKeys(
            SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: Array(owner.local.records.values))
        )
        owner.driver.send()
        partner.driver.fetch()

        let partnerZoneTrips = Set(partner.local.records.keys.filter {
            $0.type == .trip && partner.coordinator.isInZone($0)
        }.map(\.id))
        partner.coordinator.updateSharedKeys(
            SharingScopeResolver.includedKeys(scope: .selectedTrips(partnerZoneTrips), records: Array(partner.local.records.values))
        )
        partner.coordinator.reconcile(localRecords: Array(partner.local.records.values))
        partner.driver.send()
        owner.driver.fetch()

        let partnerPhotos = partner.local.records.values.filter { $0.type == .mediaItem }
        XCTAssertEqual(partnerPhotos.count, 5, "3 local + 2 owner-only photos, zero duplicates")
        for i in 1...3 {
            let localCopy = partner.local.record(for: SyncRecordKey(.mediaItem, "m-same-\(i)"))
            XCTAssertEqual(localCopy?["tripID"], .reference("her-trip"), "local photo \(i) stays in her trip until joined")
            XCTAssertNil(localCopy?["ownerAccountID"], "local photo \(i) stays hers")
            XCTAssertEqual(partner.text(of: "his-mem-\(i)"), "His note \(i)", "his memory on shared photo still arrives")
            XCTAssertNil(owner.local.record(for: SyncRecordKey(.memory, "her-priv-\(i)")), "her private memory stays private")
        }

        // Moving all 3 matching photos into his shared trip merges them into single photos and shares her notes.
        for i in 1...3 {
            var moved = partner.local.record(for: SyncRecordKey(.mediaItem, "m-same-\(i)"))!
            moved["tripID"] = .reference("t1")
            moved["updatedAt"] = .date(SyncFixtures.at(100 + Double(i)))
            partner.local.write(moved)
        }
        partner.coordinator.updateSharedKeys(
            SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: Array(partner.local.records.values))
        )
        partner.coordinator.reconcile(localRecords: Array(partner.local.records.values))
        partner.driver.send()
        partner.driver.sync()
        owner.driver.fetch()

        XCTAssertEqual(partner.local.records.values.filter { $0.type == .mediaItem }.count, 5)
        XCTAssertEqual(owner.local.records.values.filter { $0.type == .mediaItem }.count, 5)
        for i in 1...3 {
            XCTAssertEqual(owner.text(of: "her-priv-\(i)"), "Private \(i)")
            XCTAssertEqual(partner.local.record(for: SyncRecordKey(.mediaItem, "m-same-\(i)"))?["tripID"], .reference("t1"))
        }

        // Part B: SharedTripJoinPlanner + SamePhotoMatcher — different IDs, same file checksum & perceptual hash.
        let away = GeoPoint(latitude: 0.5, longitude: 0.5)
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let sharedTrip = SharedTripPhotos(tripID: "t-shared", photos: [
            JoinPhoto(id: "his-1", captureDate: baseDate, dayKey: "2023-11-14", location: away, tripID: "t-shared", pixelWidth: 4032, pixelHeight: 3024, perceptualHash: "0f0f0f0f0f0f0f0f", fileChecksum: "sha-exact-1"),
            JoinPhoto(id: "his-2", captureDate: baseDate.addingTimeInterval(120), dayKey: "2023-11-14", location: away, tripID: "t-shared", pixelWidth: 4032, pixelHeight: 3024, perceptualHash: "aaaaaaaaaaaaaaaa"),
            JoinPhoto(id: "his-3", captureDate: baseDate.addingTimeInterval(240), dayKey: "2023-11-14", location: away, tripID: "t-shared", pixelWidth: 4032, pixelHeight: 3024, perceptualHash: "1111111111111111")
        ])
        let mine: [JoinPhoto] = [
            // Same file checksum under a different local ID.
            JoinPhoto(id: "her-dup-checksum", captureDate: baseDate.addingTimeInterval(10), dayKey: "2023-11-14", location: away, tripID: "her-local", pixelWidth: 4032, pixelHeight: 3024, perceptualHash: nil, fileChecksum: "sha-exact-1"),
            // Same photo from Apple Photos (1-bit dHash diff, 0.3s apart).
            JoinPhoto(id: "her-dup-lookalike", captureDate: baseDate.addingTimeInterval(120.3), dayKey: "2023-11-14", location: away, tripID: "her-local", pixelWidth: 4032, pixelHeight: 3024, perceptualHash: "aaaaaaaaaaaaaaab"),
            // Different picture taken in the same second as his-3 -> must NOT be deduped.
            JoinPhoto(id: "her-distinct-same-sec", captureDate: baseDate.addingTimeInterval(240.2), dayKey: "2023-11-14", location: away, tripID: "her-local", pixelWidth: 4032, pixelHeight: 3024, perceptualHash: "ffffffffffffffff"),
            // Genuinely unique new photo.
            JoinPhoto(id: "her-new", captureDate: baseDate.addingTimeInterval(360), dayKey: "2023-11-14", location: away, tripID: "her-local", pixelWidth: 4032, pixelHeight: 3024, perceptualHash: "1234567890abcdef")
        ]

        let suggestions = SharedTripJoinPlanner().suggestions(shared: [sharedTrip], mine: mine)
        let suggestion = try XCTUnwrap(suggestions.first)
        XCTAssertEqual(suggestion.tripID, "t-shared")
        XCTAssertEqual(suggestion.samePhotos, [
            "her-dup-checksum": "his-1",
            "her-dup-lookalike": "his-2"
        ])
        XCTAssertEqual(suggestion.photoIDs.count, 4)
        XCTAssertEqual(suggestion.newPhotoCount, 2, "only the 2 distinct photos count as new")
    }

    // MARK: - 4. Offline backlog recovery in one pass (including relaunch & >200 batching)

    func testOfflineBacklogPersistsAcrossRelaunchAndCatchesUpInOnePass() throws {
        let server = InMemorySyncServer()
        let ownerFolder = SyncFixtures.temporaryFolder()
        let partnerFolder = SyncFixtures.temporaryFolder()
        defer {
            try? FileManager.default.removeItem(at: ownerFolder)
            try? FileManager.default.removeItem(at: partnerFolder)
        }

        let ownerLocal = InMemorySyncLocalStore([
            SyncFixtures.trip("t1", name: "Initial Trip", at: 1),
            SyncFixtures.media("m1", trip: "t1"),
            SyncFixtures.media("m2", trip: "t1"),
            SyncFixtures.memory("mem1", media: "m1", text: "Initial memory", at: 4),
            SyncFixtures.comment("c1", memory: "mem1", text: "To be deleted offline", at: 5),
            SyncFixtures.tag("tg1", name: "Old Tag"),
            SyncFixtures.mediaTag(media: "m1", tag: "tg1")
        ])
        let partnerLocal = InMemorySyncLocalStore()

        let ownerAccounts = SyncAccountMap(currentAccountID: SyncFixtures.ownerAccount, partnerAccountID: SyncFixtures.partnerAccount)
        let partnerAccounts = SyncAccountMap(currentAccountID: SyncFixtures.partnerAccount, partnerAccountID: SyncFixtures.ownerAccount)

        var ownerSync = SyncCoordinator(accounts: ownerAccounts, state: try SyncStateStore(folder: ownerFolder), database: .privateDatabase, local: ownerLocal)
        var partnerSync = SyncCoordinator(accounts: partnerAccounts, state: try SyncStateStore(folder: partnerFolder), database: .sharedDatabase, local: partnerLocal)
        var ownerDriver = InMemorySyncDriver(coordinator: ownerSync, server: server)
        var partnerDriver = InMemorySyncDriver(coordinator: partnerSync, server: server)

        ownerSync.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: Array(ownerLocal.records.values)))
        ownerDriver.send()
        partnerDriver.fetch()
        partnerSync.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: Array(partnerLocal.records.values)))
        try ownerSync.flush()
        try partnerSync.flush()

        let ownerTokenBeforeOffline = ownerDriver.token
        let partnerTokenBeforeOffline = partnerDriver.token

        // Go offline: both sides accumulate a rich mixed backlog.
        server.isReachable = false

        // Owner offline backlog: new place, new tag, 5 photos, 3 memories, 2 comments, 1 favorite,
        // edit trip + mem1, delete c1 + m1:tg1, plus create-then-delete ephemeral comment.
        ownerLocal.write(SyncFixtures.place("p-off", name: "Offline Cove"))
        ownerLocal.write(SyncFixtures.tag("tg-off", name: "Offline Tag"))
        for i in 1...5 {
            ownerLocal.write(SyncFixtures.media("m-off-\(i)", trip: "t1", place: "p-off"))
        }
        for i in 1...3 {
            ownerLocal.write(SyncFixtures.memory("mem-off-\(i)", media: "m-off-\(i)", text: "Offline memory \(i)", at: Double(30 + i)))
        }
        ownerLocal.write(SyncFixtures.comment("c-off-1", memory: "mem-off-1", text: "Offline comment 1", at: 35))
        ownerLocal.write(SyncFixtures.comment("c-off-2", memory: "mem-off-2", text: "Offline comment 2", at: 36))
        ownerLocal.write(SyncFixtures.favorite(media: "m-off-1", on: true, at: 37))
        ownerLocal.write(SyncFixtures.mediaTag(media: "m-off-1", tag: "tg-off"))

        var ownerTrip = ownerLocal.record(for: SyncRecordKey(.trip, "t1"))!
        ownerTrip["name"] = .string("Owner Offline Name")
        ownerTrip["updatedAt"] = .date(SyncFixtures.at(40))
        ownerLocal.write(ownerTrip)

        var ownerMem = ownerLocal.record(for: SyncRecordKey(.memory, "mem1"))!
        ownerMem["text"] = .string("Owner offline updated memory")
        ownerMem["updatedAt"] = .date(SyncFixtures.at(41))
        ownerLocal.write(ownerMem)

        ownerLocal.remove(SyncRecordKey(.comment, "c1"))
        ownerLocal.remove(SyncRecordKey(.mediaTag, "m1:tg1"))

        let ephemeral = SyncFixtures.comment("c-ephemeral", memory: "mem1", text: "Created and deleted offline", at: 42)
        ownerLocal.write(ephemeral)
        ownerSync.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: Array(ownerLocal.records.values)))
        ownerSync.reconcile(localRecords: Array(ownerLocal.records.values))
        // Delete ephemeral record while still offline before it was ever uploaded.
        ownerLocal.remove(ephemeral.key)
        ownerSync.localRecordDeleted(ephemeral.key)
        XCTAssertNil(ownerSync.pending.pending(ephemeral.key), "record deleted before upload must be dropped from pending")

        // Attempting to send while offline must preserve the entire backlog.
        let ownerQueuedBeforeOfflineSend = ownerSync.pending.count
        XCTAssertGreaterThan(ownerQueuedBeforeOfflineSend, 15)
        ownerDriver.send()
        XCTAssertEqual(ownerSync.pending.count, ownerQueuedBeforeOfflineSend, "offline send must not drop pending changes")
        try ownerSync.flush()

        // Partner offline backlog: 2 memories, 2 comments, 1 favorite, 1 placeOverride, concurrent trip rename (later timestamp).
        partnerLocal.write(SyncFixtures.memory("her-off-mem-1", media: "m2", text: "Her offline memory 1", at: 50))
        partnerLocal.write(SyncFixtures.memory("her-off-mem-2", media: "m2", text: "Her offline memory 2", at: 51))
        partnerLocal.write(SyncFixtures.comment("her-off-c-1", memory: "mem1", text: "Her offline comment 1", at: 52))
        partnerLocal.write(SyncFixtures.comment("her-off-c-2", memory: "mem1", text: "Her offline comment 2", at: 53))
        partnerLocal.write(SyncFixtures.favorite(media: "m1", on: true, at: 54))
        partnerLocal.write(SyncRecord(type: .placeOverride, id: "her-po-1", fields: [
            "mediaID": .reference("m1"),
            "accountID": .string(SyncAccountMap.localAlias),
            "nameOverride": .string("Our Favorite Bench"),
            "updatedAt": .date(SyncFixtures.at(55)),
            "updatedBy": .string(SyncAccountMap.localAlias)
        ]))

        var partnerTrip = partnerLocal.record(for: SyncRecordKey(.trip, "t1"))!
        partnerTrip["name"] = .string("Partner Later Offline Name")
        partnerTrip["updatedAt"] = .date(SyncFixtures.at(60))
        partnerLocal.write(partnerTrip)

        partnerSync.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: Array(partnerLocal.records.values)))
        partnerSync.reconcile(localRecords: Array(partnerLocal.records.values))
        let partnerQueuedBeforeOfflineSend = partnerSync.pending.count
        XCTAssertEqual(partnerQueuedBeforeOfflineSend, 7)
        partnerDriver.send()
        XCTAssertEqual(partnerSync.pending.count, partnerQueuedBeforeOfflineSend)
        try partnerSync.flush()

        // Simulate app relaunch on BOTH devices before coming back online.
        ownerSync = SyncCoordinator(accounts: ownerAccounts, state: try SyncStateStore(folder: ownerFolder), database: .privateDatabase, local: ownerLocal)
        partnerSync = SyncCoordinator(accounts: partnerAccounts, state: try SyncStateStore(folder: partnerFolder), database: .sharedDatabase, local: partnerLocal)
        ownerDriver = InMemorySyncDriver(coordinator: ownerSync, server: server, token: ownerTokenBeforeOffline)
        partnerDriver = InMemorySyncDriver(coordinator: partnerSync, server: server, token: partnerTokenBeforeOffline)

        XCTAssertEqual(ownerSync.pending.count, ownerQueuedBeforeOfflineSend, "owner backlog must survive relaunch")
        XCTAssertEqual(partnerSync.pending.count, partnerQueuedBeforeOfflineSend, "partner backlog must survive relaunch")
        ownerSync.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: Array(ownerLocal.records.values)))

        // Back online: one catch-up pass drains both backlogs and converges all state.
        server.isReachable = true
        ownerDriver.send()
        XCTAssertTrue(ownerSync.pending.isEmpty)

        partnerDriver.sync()
        XCTAssertTrue(partnerSync.pending.isEmpty)

        ownerDriver.fetch()
        partnerDriver.fetch()

        // Ephemeral record never touched the server or partner.
        XCTAssertNil(server.record(type: .comment, recordName: SyncRecordName.make(type: .comment, id: "c-ephemeral")))
        XCTAssertNil(partnerLocal.record(for: ephemeral.key))

        // Verify inserts, edits, deletes and conflict resolution converged on both sides.
        for i in 1...5 {
            XCTAssertNotNil(partnerLocal.record(for: SyncRecordKey(.mediaItem, "m-off-\(i)")))
        }
        for i in 1...3 {
            XCTAssertEqual(partnerLocal.record(for: SyncRecordKey(.memory, "mem-off-\(i)"))?["text"], .string("Offline memory \(i)"))
        }
        XCTAssertEqual(partnerLocal.record(for: SyncRecordKey(.comment, "c-off-1"))?["text"], .string("Offline comment 1"))
        XCTAssertEqual(partnerLocal.record(for: SyncRecordKey(.comment, "c-off-2"))?["text"], .string("Offline comment 2"))
        XCTAssertNil(partnerLocal.record(for: SyncRecordKey(.comment, "c1")))
        XCTAssertNil(partnerLocal.record(for: SyncRecordKey(.mediaTag, "m1:tg1")))
        XCTAssertEqual(partnerLocal.record(for: SyncRecordKey(.memory, "mem1"))?["text"], .string("Owner offline updated memory"))

        XCTAssertEqual(ownerLocal.record(for: SyncRecordKey(.memory, "her-off-mem-1"))?["text"], .string("Her offline memory 1"))
        XCTAssertEqual(ownerLocal.record(for: SyncRecordKey(.memory, "her-off-mem-2"))?["text"], .string("Her offline memory 2"))
        XCTAssertEqual(ownerLocal.record(for: SyncRecordKey(.comment, "her-off-c-1"))?["text"], .string("Her offline comment 1"))
        XCTAssertEqual(ownerLocal.record(for: SyncRecordKey(.comment, "her-off-c-2"))?["text"], .string("Her offline comment 2"))
        XCTAssertEqual(ownerLocal.record(for: SyncRecordKey(.placeOverride, "her-po-1"))?["nameOverride"], .string("Our Favorite Bench"))
        XCTAssertEqual(ownerLocal.record(for: SyncRecordKey(.trip, "t1"))?["name"], .string("Partner Later Offline Name"))
        XCTAssertEqual(partnerLocal.record(for: SyncRecordKey(.trip, "t1"))?["name"], .string("Partner Later Offline Name"))

        // Settling reconcile must queue zero echoes.
        ownerSync.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: Array(ownerLocal.records.values)))
        ownerSync.reconcile(localRecords: Array(ownerLocal.records.values))
        partnerSync.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: Array(partnerLocal.records.values)))
        partnerSync.reconcile(localRecords: Array(partnerLocal.records.values))
        XCTAssertTrue(ownerSync.pending.isEmpty)
        XCTAssertTrue(partnerSync.pending.isEmpty)
    }

    func testOfflineBacklogExceedingSingleBatchLimitDrainsInDependencyOrder() throws {
        let server = InMemorySyncServer()
        let owner = try SimulatedDevice(
            account: SyncFixtures.ownerAccount,
            partner: SyncFixtures.partnerAccount,
            server: server,
            database: .privateDatabase,
            records: [SyncFixtures.trip("t1", name: "Big Backlog", at: 1)]
        )
        let partner = try SimulatedDevice(
            account: SyncFixtures.partnerAccount,
            partner: SyncFixtures.ownerAccount,
            server: server,
            database: .sharedDatabase
        )

        // Seed 20 photos + 20 memories that we will later delete while offline.
        for i in 0..<20 {
            owner.local.write(SyncFixtures.media("m-del-\(i)", trip: "t1"))
            owner.local.write(SyncFixtures.memory("mem-del-\(i)", media: "m-del-\(i)", text: "Old \(i)", at: Double(i + 2)))
        }
        owner.coordinator.updateSharedKeys(
            SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: Array(owner.local.records.values))
        )
        owner.driver.send()
        partner.driver.fetch()

        // Go offline and accumulate 260 new saves + 40 deletes (= 300 pending items > 200 single-batch cap).
        server.isReachable = false
        for i in 0..<130 {
            owner.local.write(SyncFixtures.media("m-new-\(i)", trip: "t1"))
            owner.local.write(SyncFixtures.memory("mem-new-\(i)", media: "m-new-\(i)", text: "Backlog \(i)", at: Double(100 + i)))
        }
        for i in 0..<20 {
            owner.local.remove(SyncRecordKey(.memory, "mem-del-\(i)"))
            owner.local.remove(SyncRecordKey(.mediaItem, "m-del-\(i)"))
        }
        owner.coordinator.updateSharedKeys(
            SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: Array(owner.local.records.values))
        )
        owner.coordinator.reconcile(localRecords: Array(owner.local.records.values))
        XCTAssertEqual(owner.coordinator.pending.count, 300)

        // Inspect batch ordering: first batch of 200 has only saves in ascending uploadRank (mediaItem before memory).
        let firstBatch = owner.coordinator.pending.nextBatch(limit: 200)
        XCTAssertEqual(firstBatch.count, 200)
        XCTAssertTrue(firstBatch.allSatisfy { $0.operation == .save })
        for idx in 1..<firstBatch.count {
            XCTAssertLessThanOrEqual(
                firstBatch[idx - 1].key.type.uploadRank,
                firstBatch[idx].key.type.uploadRank,
                "saves must stay ordered parents before children"
            )
        }
        // Full 300-item order puts all deletes after all saves, children (memory) before parents (mediaItem).
        let fullOrder = owner.coordinator.pending.nextBatch(limit: 400)
        let deleteSlice = fullOrder.filter { $0.operation == .delete }
        XCTAssertEqual(deleteSlice.count, 40)
        for idx in 1..<deleteSlice.count {
            XCTAssertGreaterThanOrEqual(
                deleteSlice[idx - 1].key.type.uploadRank,
                deleteSlice[idx].key.type.uploadRank,
                "deletes must stay ordered children before parents"
            )
        }

        // Back online: one send() drains all 300 items across batches, and partner catches up completely.
        server.isReachable = true
        owner.driver.send()
        XCTAssertTrue(owner.coordinator.pending.isEmpty)

        partner.driver.fetch()
        XCTAssertEqual(partner.local.records.values.filter { $0.type == .mediaItem }.count, 130)
        XCTAssertEqual(partner.local.records.values.filter { $0.type == .memory }.count, 130)
        for i in 0..<20 {
            XCTAssertNil(partner.local.record(for: SyncRecordKey(.mediaItem, "m-del-\(i)")))
            XCTAssertNil(partner.local.record(for: SyncRecordKey(.memory, "mem-del-\(i)")))
        }
    }
}
