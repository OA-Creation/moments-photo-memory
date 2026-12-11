import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Verifies Item 85 Package P10 (`C-25` Option 1 — Dual-Matrix Verification):
/// Keeps `PhotoReplica.isEnabled` unit-test host default untouched (`false`),
/// while explicitly running core `SyncModelApplier` lifecycle paths (add / edit
/// / soft-delete / restore / place rename), launch-snapshot cold restart, and
/// large-library incremental batches across BOTH `PhotoReplica.isEnabled = false`
/// and `PhotoReplica.isEnabled = true` (`usesSnapshot = true`).
@MainActor
final class PhotoReplicaDualMatrixP10Tests: XCTestCase {
    private let ownerAccount = "_owner0000000000000000000000000001"
    private let partnerAccount = "_partner00000000000000000000000002"
    private let baseDate = Date(timeIntervalSince1970: 1_716_000_000)

    private var rootFolder: URL!
    private var savedState: (
        isEnabled: Bool,
        usesSnapshot: Bool,
        quiet: Double,
        interval: Double,
        checkDelay: Double,
        settle: Double,
        fullReadThreshold: Int
    )!

    override func setUp() async throws {
        savedState = (
            PhotoReplica.isEnabled,
            PhotoReplica.usesSnapshot,
            PhotoReplica.snapshotQuietSeconds,
            PhotoReplica.snapshotIntervalSeconds,
            PhotoReplica.snapshotCheckDelaySeconds,
            PhotoReplica.snapshotSettleSeconds,
            PhotoReplica.fullReadThreshold
        )
        rootFolder = FileManager.default.temporaryDirectory
            .appending(path: "moments-replica-dual-matrix-p10-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: rootFolder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        PhotoReplica.isEnabled = savedState.isEnabled
        PhotoReplica.usesSnapshot = savedState.usesSnapshot
        PhotoReplica.snapshotQuietSeconds = savedState.quiet
        PhotoReplica.snapshotIntervalSeconds = savedState.interval
        PhotoReplica.snapshotCheckDelaySeconds = savedState.checkDelay
        PhotoReplica.snapshotSettleSeconds = savedState.settle
        PhotoReplica.fullReadThreshold = savedState.fullReadThreshold
        try? FileManager.default.removeItem(at: rootFolder)
        rootFolder = nil
    }

    // MARK: - Matrix Digest Helpers

    private struct ItemDigest: Equatable {
        let id: String
        let effectivePlaceName: String?
        let displayPlaceName: String?
        let tripID: String?
        let isFavorite: Bool
        let hasWrittenMemory: Bool
        let tagIDs: [String]
        let deletedAt: Date?
        let effectiveCaptureDate: Date?
    }

    private struct LibraryDigest: Equatable {
        let live: [ItemDigest]
        let deleted: [ItemDigest]
    }

    private func waitUntil(timeout: TimeInterval = 15, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    private func digest(of store: LibraryStore) -> LibraryDigest {
        func mapItem(_ item: MediaItem) -> ItemDigest {
            ItemDigest(
                id: item.id,
                effectivePlaceName: item.effectivePlaceName,
                displayPlaceName: item.displayPlaceName,
                tripID: item.trip?.id ?? item.tripID,
                isFavorite: item.isFavorite,
                hasWrittenMemory: item.hasWrittenMemory,
                tagIDs: item.tags.map(\.id).sorted(),
                deletedAt: item.deletedAt,
                effectiveCaptureDate: item.effectiveCaptureDate
            )
        }
        return LibraryDigest(
            live: store.items.map(mapItem).sorted { $0.id < $1.id },
            deleted: store.deletedItems.map(mapItem).sorted { $0.id < $1.id }
        )
    }

    private func assertReplicaMatchesLiveModels(
        _ store: LibraryStore,
        label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for item in store.items {
            guard let record = store.photoReplica.record(for: item.id) else {
                XCTFail("\(label): missing replica record for live item \(item.id)", file: file, line: line)
                continue
            }
            XCTAssertEqual(record, PhotoRecord(item), "\(label): PhotoRecord diverged for \(item.id)", file: file, line: line)
            guard let names = store.photoReplica.placeNames(of: record) else {
                XCTFail("\(label): missing replica placeNames for \(item.id)", file: file, line: line)
                continue
            }
            XCTAssertEqual(names.effective, item.effectivePlaceName, "\(label): effectivePlaceName diverged for \(item.id)", file: file, line: line)
            XCTAssertEqual(names.display, item.displayPlaceName, "\(label): displayPlaceName diverged for \(item.id)", file: file, line: line)
        }
        for deleted in store.deletedItems {
            XCTAssertNil(
                store.photoReplica.record(for: deleted.id),
                "\(label): soft-deleted item \(deleted.id) must not remain in live PhotoReplica records",
                file: file,
                line: line
            )
        }
    }

    private func makeSyncStore(context: ModelContext) -> SwiftDataSyncStore {
        SwiftDataSyncStore(
            context: context,
            accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            orphans: SyncOrphanLinks(file: nil)
        )
    }

    private func mediaRecord(
        id: String,
        offsetHours: Double,
        placeID: String?,
        tripID: String?,
        deletedAt: Date? = nil,
        correctedDate: Date? = nil,
        updatedAt: Date
    ) -> SyncRecord {
        var fields: [String: SyncValue] = [
            "captureDate": .date(baseDate.addingTimeInterval(offsetHours * 3600)),
            "width": .int(4000),
            "height": .int(3000),
            "kindRaw": .string(MediaKind.photo.rawValue),
            "isScreenshot": .bool(false),
            "ownerAccountID": .string(partnerAccount),
            "updatedAt": .date(updatedAt),
        ]
        if let placeID { fields["placeID"] = .reference(placeID) }
        if let tripID { fields["tripID"] = .string(tripID) }
        if let deletedAt { fields["deletedAt"] = .date(deletedAt) }
        if let correctedDate { fields["userCorrectedCaptureDateUTC"] = .date(correctedDate) }
        return SyncRecord(type: .mediaItem, id: id, fields: fields)
    }

    // MARK: - Test 1: Default Unit-Test Host Flag Unchanged

    func testUnitTestHostDefaultRemainsDisabled() {
        XCTAssertFalse(savedState.isEnabled, "Legacy fast unit-test host default for PhotoReplica.isEnabled must remain false")
    }

    // MARK: - Test 2: Core Sync Lifecycle Dual Matrix (Add / Edit / Soft-Delete / Restore / Place Rename)

    func testCoreSyncLifecycleDualMatrixProducesIdenticalStateAndZeroReplicaDivergence() async throws {
        let disabledDigests = try await runCoreSyncLifecycle(replicaEnabled: false)
        let enabledDigests = try await runCoreSyncLifecycle(replicaEnabled: true)

        XCTAssertEqual(enabledDigests.afterAdd, disabledDigests.afterAdd, "Post-add state must match across replica matrix")
        XCTAssertEqual(enabledDigests.afterEditAndPlaceRename, disabledDigests.afterEditAndPlaceRename, "Post-edit & place-rename state must match across replica matrix")
        XCTAssertEqual(enabledDigests.afterSoftDelete, disabledDigests.afterSoftDelete, "Post-soft-delete state must match across replica matrix")
        XCTAssertEqual(enabledDigests.afterRestore, disabledDigests.afterRestore, "Post-restore state must match across replica matrix")
    }

    private func runCoreSyncLifecycle(
        replicaEnabled: Bool
    ) async throws -> (
        afterAdd: LibraryDigest,
        afterEditAndPlaceRename: LibraryDigest,
        afterSoftDelete: LibraryDigest,
        afterRestore: LibraryDigest
    ) {
        PhotoReplica.isEnabled = replicaEnabled
        PhotoReplica.usesSnapshot = replicaEnabled
        PhotoReplica.snapshotQuietSeconds = 3_600
        PhotoReplica.snapshotIntervalSeconds = 0
        PhotoReplica.snapshotCheckDelaySeconds = 3_600
        PhotoReplica.snapshotSettleSeconds = 0

        let storeURL = rootFolder.appending(path: "core-\(replicaEnabled ? "on" : "off")-\(UUID().uuidString).store")
        let container = try MomentsPersistence.makeContainer(url: storeURL)
        let context = container.mainContext
        let store = LibraryStore()
        store.start(context: context)
        let sync = makeSyncStore(context: context)

        let t1 = baseDate.addingTimeInterval(60)
        // Step A: Sync Add (Place hierarchy, Trip, Tag, 12 photos, Favorites, Memories, PlaceOverride).
        sync.apply(SyncRecord(type: .place, id: "pl-city", fields: [
            "name": .string("Synthetic Harbour"),
            "kindRaw": .string(PlaceKind.city.rawValue),
            "updatedAt": .date(t1),
        ]))
        sync.apply(SyncRecord(type: .place, id: "pl-spot-001122", fields: [
            "name": .string("Spot 001122"),
            "kindRaw": .string(PlaceKind.spot.rawValue),
            "parentID": .reference("pl-city"),
            "updatedAt": .date(t1),
        ]))
        sync.apply(SyncRecord(type: .trip, id: "tr-coast", fields: [
            "name": .string("Synthetic Coast"),
            "startDate": .date(baseDate),
            "endDate": .date(baseDate.addingTimeInterval(86_400 * 3)),
            "updatedAt": .date(t1),
        ]))
        sync.apply(SyncRecord(type: .tag, id: "tg-sunset", fields: [
            "displayName": .string("Synthetic Sunset"),
            "normalizedName": .string("synthetic sunset"),
            "updatedAt": .date(t1),
        ]))
        for index in 0..<12 {
            let mediaID = "sync-photo-\(index)"
            sync.apply(mediaRecord(
                id: mediaID,
                offsetHours: Double(index) * 4,
                placeID: index % 2 == 0 ? "pl-spot-001122" : "pl-city",
                tripID: "tr-coast",
                updatedAt: t1
            ))
            if index % 3 == 0 {
                sync.apply(SyncRecord(type: .favorite, id: "fav-\(index)", fields: [
                    "mediaID": .reference(mediaID),
                    "accountID": .string(SyncAccountMap.localAlias),
                    "isFavorite": .bool(true),
                    "changedAt": .date(t1),
                ]))
                sync.apply(SyncRecord(type: .memory, id: "mem-\(index)", fields: [
                    "mediaID": .reference(mediaID),
                    "text": .string("Synthetic memory \(index)"),
                    "authorAccountID": .string(partnerAccount),
                    "createdAt": .date(t1),
                    "updatedAt": .date(t1),
                    "revision": .int(1),
                ]))
                sync.apply(SyncRecord(type: .mediaTag, id: "\(mediaID):tg-sunset", fields: [
                    "mediaID": .reference(mediaID),
                    "tagID": .reference("tg-sunset"),
                    "updatedAt": .date(t1),
                ]))
            }
        }
        try sync.save()
        XCTAssertNil(sync.lastApplyError)

        let addedReady = await waitUntil {
            store.items.count == 12 && (!replicaEnabled || (store.photoReplica.isCurrent && store.photoReplica.record(for: "sync-photo-11") != nil))
        }
        XCTAssertTrue(addedReady, "Store/replica did not settle after sync add (enabled=\(replicaEnabled))")
        if replicaEnabled { assertReplicaMatchesLiveModels(store, label: "afterAdd") }
        let afterAdd = digest(of: store)

        // Step B: Sync Edit + Place Rename (rename parent city + update memory + toggle favorite + adjust date).
        let t2 = baseDate.addingTimeInterval(120)
        sync.apply(SyncRecord(type: .place, id: "pl-city", fields: [
            "name": .string("Synthetic Emerald Bay"),
            "kindRaw": .string(PlaceKind.city.rawValue),
            "updatedAt": .date(t2),
        ]))
        sync.apply(SyncRecord(type: .favorite, id: "fav-0", fields: [
            "mediaID": .reference("sync-photo-0"),
            "accountID": .string(SyncAccountMap.localAlias),
            "isFavorite": .bool(false),
            "changedAt": .date(t2),
        ]))
        sync.apply(mediaRecord(
            id: "sync-photo-1",
            offsetHours: 4,
            placeID: "pl-city",
            tripID: "tr-coast",
            correctedDate: baseDate.addingTimeInterval(-86_400),
            updatedAt: t2
        ))
        sync.apply(SyncRecord(type: .placeOverride, id: "po-2", fields: [
            "mediaID": .reference("sync-photo-2"),
            "accountID": .string(SyncAccountMap.localAlias),
            "nameOverride": .string("Synthetic Lighthouse"),
            "updatedAt": .date(t2),
        ]))
        try sync.save()
        XCTAssertNil(sync.lastApplyError)

        let editReady = await waitUntil {
            let renamed = store.itemsByID["sync-photo-0"]?.displayPlaceName == "Synthetic Emerald Bay"
            let overridden = store.itemsByID["sync-photo-2"]?.effectivePlaceName == "Synthetic Lighthouse"
            guard renamed && overridden else { return false }
            if !replicaEnabled { return true }
            guard store.photoReplica.isCurrent,
                  let r0 = store.photoReplica.record(for: "sync-photo-0"),
                  let r2 = store.photoReplica.record(for: "sync-photo-2") else { return false }
            return store.photoReplica.placeNames(of: r0)?.display == "Synthetic Emerald Bay"
                && store.photoReplica.placeNames(of: r2)?.effective == "Synthetic Lighthouse"
        }
        XCTAssertTrue(editReady, "Store/replica did not reflect place rename & edit (enabled=\(replicaEnabled))")
        if replicaEnabled { assertReplicaMatchesLiveModels(store, label: "afterEditAndPlaceRename") }
        let afterEditAndPlaceRename = digest(of: store)

        // Step C: Sync Soft-Delete 3 items.
        let t3 = baseDate.addingTimeInterval(180)
        for index in [3, 4, 5] {
            sync.apply(mediaRecord(
                id: "sync-photo-\(index)",
                offsetHours: Double(index) * 4,
                placeID: index % 2 == 0 ? "pl-spot-001122" : "pl-city",
                tripID: "tr-coast",
                deletedAt: t3,
                updatedAt: t3
            ))
        }
        try sync.save()

        let deleteReady = await waitUntil {
            store.items.count == 9 && store.deletedItems.count == 3
                && (!replicaEnabled || (store.photoReplica.isCurrent && store.photoReplica.record(for: "sync-photo-3") == nil))
        }
        XCTAssertTrue(deleteReady, "Store/replica did not reflect soft-delete (enabled=\(replicaEnabled))")
        if replicaEnabled { assertReplicaMatchesLiveModels(store, label: "afterSoftDelete") }
        let afterSoftDelete = digest(of: store)

        // Step D: Sync Restore 2 of the 3 soft-deleted items.
        let t4 = baseDate.addingTimeInterval(240)
        for index in [3, 5] {
            sync.apply(mediaRecord(
                id: "sync-photo-\(index)",
                offsetHours: Double(index) * 4,
                placeID: index % 2 == 0 ? "pl-spot-001122" : "pl-city",
                tripID: "tr-coast",
                deletedAt: nil,
                updatedAt: t4
            ))
        }
        try sync.save()

        let restoreReady = await waitUntil {
            store.items.count == 11 && store.deletedItems.count == 1
                && (!replicaEnabled || (
                    store.photoReplica.isCurrent
                    && store.photoReplica.record(for: "sync-photo-3") != nil
                    && store.photoReplica.record(for: "sync-photo-4") == nil
                ))
        }
        XCTAssertTrue(restoreReady, "Store/replica did not reflect restore (enabled=\(replicaEnabled))")
        if replicaEnabled { assertReplicaMatchesLiveModels(store, label: "afterRestore") }
        let afterRestore = digest(of: store)

        withExtendedLifetime(container) {}
        return (afterAdd, afterEditAndPlaceRename, afterSoftDelete, afterRestore)
    }

    // MARK: - Test 3: Snapshot Cold-Restart Consistency After Sync Mutations

    func testSnapshotColdRestartAfterSyncMutationsMatchesFreshStore() async throws {
        PhotoReplica.isEnabled = true
        PhotoReplica.usesSnapshot = true
        PhotoReplica.snapshotQuietSeconds = 3_600
        PhotoReplica.snapshotIntervalSeconds = 0
        PhotoReplica.snapshotCheckDelaySeconds = 0.2
        PhotoReplica.snapshotSettleSeconds = 0

        let storeURL = rootFolder.appending(path: "snapshot-restart-\(UUID().uuidString).store")
        let firstContainer = try MomentsPersistence.makeContainer(url: storeURL)
        let firstStore = LibraryStore()
        firstStore.start(context: firstContainer.mainContext)
        let sync = makeSyncStore(context: firstContainer.mainContext)

        let t1 = baseDate.addingTimeInterval(60)
        sync.apply(SyncRecord(type: .place, id: "pl-town", fields: [
            "name": .string("Synthetic Old Town"),
            "kindRaw": .string(PlaceKind.city.rawValue),
            "updatedAt": .date(t1),
        ]))
        for idx in 0..<20 {
            sync.apply(mediaRecord(
                id: "snap-photo-\(idx)",
                offsetHours: Double(idx) * 2,
                placeID: "pl-town",
                tripID: nil,
                deletedAt: idx == 19 ? t1 : nil,
                updatedAt: t1
            ))
        }
        try sync.save()

        let firstReady = await waitUntil {
            firstStore.items.count == 19 && firstStore.deletedItems.count == 1 && firstStore.photoReplica.isCurrent
        }
        XCTAssertTrue(firstReady)
        let wroteInitial = await firstStore.photoReplica.writeSnapshotNow()
        XCTAssertTrue(wroteInitial, "Initial snapshot failed: \(firstStore.photoReplica.lastSnapshotWriteFailure ?? "")")

        // Apply post-snapshot sync mutations (place rename + restore deleted photo) and write updated snapshot.
        let t2 = baseDate.addingTimeInterval(180)
        sync.apply(SyncRecord(type: .place, id: "pl-town", fields: [
            "name": .string("Synthetic New Town"),
            "kindRaw": .string(PlaceKind.city.rawValue),
            "updatedAt": .date(t2),
        ]))
        sync.apply(mediaRecord(
            id: "snap-photo-19",
            offsetHours: 38,
            placeID: "pl-town",
            tripID: nil,
            deletedAt: nil,
            updatedAt: t2
        ))
        try sync.save()

        let updatedReady = await waitUntil {
            firstStore.items.count == 20
                && firstStore.deletedItems.isEmpty
                && firstStore.photoReplica.isCurrent
                && firstStore.photoReplica.record(for: "snap-photo-19")?.deletedAt == nil
                && firstStore.photoReplica.record(for: "snap-photo-0").flatMap { firstStore.photoReplica.placeNames(of: $0)?.display } == "Synthetic New Town"
        }
        XCTAssertTrue(updatedReady)
        let wroteUpdated = await firstStore.photoReplica.writeSnapshotNow()
        XCTAssertTrue(wroteUpdated, "Updated snapshot failed: \(firstStore.photoReplica.lastSnapshotWriteFailure ?? "")")
        let expectedDigest = digest(of: firstStore)

        // Cold relaunch on the same SQLite store: verify snapshot bootstrap AND post-check parity.
        let secondContainer = try MomentsPersistence.makeContainer(url: storeURL)
        let secondStore = LibraryStore()
        secondStore.start(context: secondContainer.mainContext)

        let snapshotRead = await waitUntil { secondStore.photoReplica.snapshotsRead == 1 }
        XCTAssertTrue(snapshotRead, "Relaunched replica should boot from snapshot")
        XCTAssertEqual(secondStore.photoReplica.snapshotsDropped, 0, secondStore.photoReplica.lastSnapshotDropReason ?? "")
        XCTAssertEqual(secondStore.photoReplica.record(for: "snap-photo-19")?.deletedAt, nil)
        XCTAssertEqual(
            secondStore.photoReplica.record(for: "snap-photo-0").flatMap { secondStore.photoReplica.placeNames(of: $0)?.display },
            "Synthetic New Town"
        )

        let fullyVerified = await waitUntil { secondStore.photoReplica.isCurrent && secondStore.items.count == 20 }
        XCTAssertTrue(fullyVerified)
        XCTAssertEqual(digest(of: secondStore), expectedDigest)
        assertReplicaMatchesLiveModels(secondStore, label: "coldRestart")
        withExtendedLifetime(firstContainer) {}
        withExtendedLifetime(secondContainer) {}
    }

    // MARK: - Test 4: Large-Library Incremental Batch Dual Matrix

    func testLargeLibraryIncrementalBatchDualMatrixParity() async throws {
        // Lower fullReadThreshold so the batch exercises both full-read swap and incremental patching.
        PhotoReplica.fullReadThreshold = 120
        let offDigest = try await runLargeIncrementalBatch(replicaEnabled: false)
        let onDigest = try await runLargeIncrementalBatch(replicaEnabled: true)
        XCTAssertEqual(onDigest, offDigest, "Large-library incremental sync batch must match across replica matrix")
    }

    private func runLargeIncrementalBatch(replicaEnabled: Bool) async throws -> LibraryDigest {
        PhotoReplica.isEnabled = replicaEnabled
        PhotoReplica.usesSnapshot = replicaEnabled
        PhotoReplica.snapshotQuietSeconds = 3_600
        PhotoReplica.snapshotIntervalSeconds = 0
        PhotoReplica.snapshotCheckDelaySeconds = 3_600
        PhotoReplica.snapshotSettleSeconds = 0

        let storeURL = rootFolder.appending(path: "large-\(replicaEnabled ? "on" : "off")-\(UUID().uuidString).store")
        let container = try MomentsPersistence.makeContainer(url: storeURL)
        let store = LibraryStore()
        store.start(context: container.mainContext)
        let sync = makeSyncStore(context: container.mainContext)

        let t1 = baseDate.addingTimeInterval(60)
        sync.apply(SyncRecord(type: .place, id: "pl-bulk", fields: [
            "name": .string("Synthetic Bulk City"),
            "kindRaw": .string(PlaceKind.city.rawValue),
            "updatedAt": .date(t1),
        ]))
        // First wave: 200 photos (exceeds fullReadThreshold = 120 when replica is enabled).
        for idx in 0..<200 {
            sync.apply(mediaRecord(
                id: String(format: "bulk-%04d", idx),
                offsetHours: Double(idx),
                placeID: "pl-bulk",
                tripID: nil,
                updatedAt: t1
            ))
        }
        try sync.save()

        let wave1Ready = await waitUntil {
            store.items.count == 200 && (!replicaEnabled || store.photoReplica.isCurrent)
        }
        XCTAssertTrue(wave1Ready)

        // Second wave: 25 incremental updates (5 soft-deletes, 20 new photos, 1 place rename).
        let t2 = baseDate.addingTimeInterval(180)
        sync.apply(SyncRecord(type: .place, id: "pl-bulk", fields: [
            "name": .string("Synthetic Bulk Metropolis"),
            "kindRaw": .string(PlaceKind.city.rawValue),
            "updatedAt": .date(t2),
        ]))
        for idx in 0..<5 {
            sync.apply(mediaRecord(
                id: String(format: "bulk-%04d", idx),
                offsetHours: Double(idx),
                placeID: "pl-bulk",
                tripID: nil,
                deletedAt: t2,
                updatedAt: t2
            ))
        }
        for idx in 200..<220 {
            sync.apply(mediaRecord(
                id: String(format: "bulk-%04d", idx),
                offsetHours: Double(idx),
                placeID: "pl-bulk",
                tripID: nil,
                updatedAt: t2
            ))
        }
        try sync.save()

        let wave2Ready = await waitUntil {
            store.items.count == 215 && store.deletedItems.count == 5
                && (!replicaEnabled || (
                    store.photoReplica.isCurrent
                    && store.photoReplica.record(for: "bulk-0219") != nil
                    && store.photoReplica.record(for: "bulk-0000") == nil
                ))
        }
        XCTAssertTrue(wave2Ready)
        if replicaEnabled { assertReplicaMatchesLiveModels(store, label: "largeBatch") }
        let result = digest(of: store)
        withExtendedLifetime(container) {}
        return result
    }
}
