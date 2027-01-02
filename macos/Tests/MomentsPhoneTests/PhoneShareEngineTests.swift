import CloudKit
import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import os
import SwiftData
import UniformTypeIdentifiers
import XCTest
@testable import MomentsPhone

/// Headless engine-wiring tests for P-PhoneShare PS-2:
/// - Three-endpoint (`Owner iPhone` <-> `Owner Mac` <-> `Partner`) `phoneShareTrips` / `phoneUnshareTrips`
/// - Cross-device `OwnerSharingScopeLedger` sync & out-of-order Mac adoption fallback
/// - `PhoneDailyStore.promoteOwn` & `ShareExtensionInbox.drain` with append-only `OwnPreviewTransport.uploadOwnPhonePreviews`
/// - Missing-preview backfill on Mac-originated chapters with zero `PreviewAsset` deletions
/// - Delete guard unbroken + Q5 A on-demand `moments-own` creation + R7 participant guard
/// - `stopSharing` clears scope ledger and allows clean restart without stale tombstones
@MainActor
final class PhoneShareEngineTests: XCTestCase {
    private var folders: [URL] = []
    private var containers: [ModelContainer] = []
    private let t0 = Date(timeIntervalSince1970: 1_720_000_000)
    private let ownKey = Data(repeating: 0x3A, count: 32)
    private let ownerAccount = "_synthetic-owner"
    private let partnerAccount = "_synthetic-partner"
    private let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
    private let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
    private let ownPreviewsZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)

    override func tearDown() async throws {
        containers.removeAll()
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders.removeAll()
    }

    /// What goes out once the zone's copies were read: a removal by scope waits for that.
    private func outgoingAfterReads(_ engine: CloudSyncEngine, now: Date = .now) async -> (saves: [CKRecord], deletes: [CKRecord.ID]) {
        let unread = await engine.testBuildOutgoingRecords(for: .shared, now: now)
        XCTAssertTrue(unread.deletes.isEmpty, "nothing leaves the share unread")
        await engine.testConfirmRemovals()
        return await engine.testBuildOutgoingRecords(for: .shared, now: now)
    }

    private func makeInMemoryContainer() throws -> ModelContainer {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        return container
    }

    private func copyRecord(_ record: CKRecord, toZoneID zoneID: CKRecordZone.ID) -> CKRecord {
        let copied = CKRecord(recordType: record.recordType, recordID: CKRecord.ID(recordName: record.recordID.recordName, zoneID: zoneID))
        for key in record.allKeys() {
            if let asset = record[key] as? CKAsset, let url = asset.fileURL {
                copied[key] = CKAsset(fileURL: url)
            } else {
                copied[key] = record[key]
            }
        }
        return copied
    }

    private func tempDir(_ label: String) -> URL {
        let base = FileManager.default.temporaryDirectory.standardizedFileURL
        let url = base.appending(path: "PhoneShareEngineTests-\(label)-\(UUID().uuidString)", directoryHint: .isDirectory)
        precondition(url.standardizedFileURL.path.hasPrefix(base.path), "Test folder must stay inside temporaryDirectory")
        folders.append(url)
        return url
    }

    private func makeJPEG(width: Int = 96, height: Int = 96) throws -> Data {
        let cs = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        ctx.setFillColor(red: 0.65, green: 0.42, blue: 0.30, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(ctx.makeImage())
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }

    private final actor RecordingOwnPreviewBackend: OwnPreviewCloudBackend {
        var listCalls = 0
        var ensureCalls = 0
        var savedRecords: [String: CKRecord] = [:]
        var deletedRecordIDs: [CKRecord.ID] = []
        var failModify = false
        private var storedRecords: [String: CKRecord] = [:]

        func setFailModify(_ fail: Bool) {
            failModify = fail
        }

        func seedRecord(_ record: CKRecord) {
            storedRecords[record.recordID.recordName] = record
        }

        func ensureZone(_ zoneID: CKRecordZone.ID) async throws {
            ensureCalls += 1
        }

        func listPresentRecordNames(in zoneID: CKRecordZone.ID) async throws -> Set<String> {
            listCalls += 1
            return Set(storedRecords.keys)
        }

        func modifyRecords(saving: [CKRecord], deleting: [CKRecord.ID]) async throws -> (saved: Set<CKRecord.ID>, deleted: Set<CKRecord.ID>) {
            let outcome = try await modifyRecordsDetailed(saving: saving, deleting: deleting)
            return (outcome.saved, outcome.deleted)
        }

        func modifyRecordsDetailed(saving: [CKRecord], deleting: [CKRecord.ID]) async throws -> OwnPreviewModifyOutcome {
            if failModify {
                throw CKError(.networkUnavailable)
            }
            var saved = Set<CKRecord.ID>()
            for r in saving {
                savedRecords[r.recordID.recordName] = r
                storedRecords[r.recordID.recordName] = r
                saved.insert(r.recordID)
            }
            var deleted = Set<CKRecord.ID>()
            for id in deleting {
                deletedRecordIDs.append(id)
                storedRecords.removeValue(forKey: id.recordName)
                deleted.insert(id)
            }
            return OwnPreviewModifyOutcome(saved: saved, deleted: deleted)
        }

        func fetchRecord(with id: CKRecord.ID) async throws -> CKRecord? {
            storedRecords[id.recordName]
        }

        func stats() -> (listCalls: Int, ensureCalls: Int, savedNames: Set<String>, deletedCount: Int) {
            (listCalls, ensureCalls, Set(savedRecords.keys), deletedRecordIDs.count)
        }
    }

    // MARK: 1. Three-endpoint share subgraph push + unshare from shared-only

    func testPhoneShareTripPushesSubgraphAndUnshareRemovesFromSharedOnly() async throws {
        let jpeg = try makeJPEG()
        let ownerAccounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let partnerAccounts = SyncAccountMap(currentAccountID: partnerAccount, partnerAccountID: ownerAccount)

        let phoneContainer = try makeInMemoryContainer()
        let macContainer = try makeInMemoryContainer()
        let partnerContainer = try makeInMemoryContainer()

        let phonePreviews = SharedPreviewFiles(folder: tempDir("t1-phone-previews"))
        let partnerPreviews = SharedPreviewFiles(folder: tempDir("t1-partner-previews"))

        // Seed owner iPhone with trip t1, own photo, preview file, and memory.
        let phoneCtx = phoneContainer.mainContext
        let t1 = Trip(id: "t1", name: "Lisbon", startDate: t0, endDate: t0, updatedAt: t0, updatedBy: MomentsAccount.localID)
        let p1 = MediaItem(id: "m1", captureDate: t0, kind: .photo, source: .file, tripID: "t1", updatedAt: t0, updatedBy: MomentsAccount.localID, localDayKey: "2024-07-03")
        p1.sourceRaw = SyncModelCoding.sharedSourceRaw
        p1.ownerAccountID = MomentsAccount.localID
        p1.trip = t1
        let mem1 = Memory(id: "mem1", text: "Warm evening tram", author: .me, authorAccountID: MomentsAccount.localID, createdAt: t0, updatedAt: t0, updatedBy: MomentsAccount.localID, mediaItem: p1)
        phoneCtx.insert(t1); phoneCtx.insert(p1); phoneCtx.insert(mem1)
        try phoneCtx.save()
        _ = try phonePreviews.write(jpeg, mediaID: "m1")

        let sharedScopeBox = OSAllocatedUnfairLock<Set<String>>(initialState: ["t1"])
        let phoneEngine = try CloudSyncEngine.makeForTesting(
            container: phoneContainer,
            scope: .privateDatabase,
            zones: [
                .init(
                    space: .shared, zoneID: sharedZoneID, stateFolder: tempDir("t1-phone-shared"),
                    phonePushOnly: true, isOwner: true, ownerSharedTripIDsProvider: { sharedScopeBox.withLock { $0 } }
                ),
                .init(
                    space: .own, zoneID: ownZoneID, stateFolder: tempDir("t1-phone-own"),
                    phonePushOnly: true, isOwner: true, ownerSharedTripIDsProvider: { sharedScopeBox.withLock { $0 } }, recordNameKey: ownKey
                ),
            ],
            accounts: ownerAccounts,
            previews: phonePreviews
        )
        let partnerZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: ownerAccount)
        let partnerEngine = try CloudSyncEngine.makeForTesting(
            container: partnerContainer,
            scope: .sharedDatabase,
            zones: [
                .init(space: .shared, zoneID: partnerZoneID, stateFolder: tempDir("t1-partner-shared"), phonePushOnly: true, isPartner: true),
            ],
            accounts: partnerAccounts,
            previews: partnerPreviews
        )
        let macEngine = try CloudSyncEngine.makeForTesting(
            container: macContainer,
            scope: .privateDatabase,
            zones: [
                .init(space: .own, zoneID: ownZoneID, stateFolder: tempDir("t1-mac-own"), recordNameKey: ownKey),
            ],
            accounts: ownerAccounts,
            previews: SharedPreviewFiles(folder: tempDir("t1-mac-previews"))
        )

        // First push t1 + m1 + mem1 to moments-own so Mac also has it in .own.
        await phoneEngine.phoneSyncPrepare(
            saved: [SyncRecordKey(.trip, "t1"), SyncRecordKey(.mediaItem, "m1"), SyncRecordKey(.memory, "mem1")],
            deleted: []
        )
        let ownOut = await phoneEngine.testBuildOutgoingRecords(for: .own, now: t0)
        await phoneEngine.testApplyFetched(modifications: ownOut.saves)
        await macEngine.testApplyFetched(modifications: ownOut.saves)

        // Now iPhone explicitly shares t1 into moments-shared.
        let queued = await phoneEngine.phoneShareTrips(["t1"])
        XCTAssertTrue(queued.contains(SyncRecordKey(.trip, "t1")))
        XCTAssertTrue(queued.contains(SyncRecordKey(.mediaItem, "m1")))
        XCTAssertTrue(queued.contains(SyncRecordKey(.previewAsset, SharedPreview.recordID(mediaID: "m1"))))
        XCTAssertTrue(queued.contains(SyncRecordKey(.memory, "mem1")))

        await phoneEngine.testPassOverOwnZone(now: t0)
        let sharedOut = await phoneEngine.testBuildOutgoingRecords(for: .shared, now: t0)
        // Confirm into owner's base (as server ack does) and deliver to Partner (in partner's shared zoneID).
        await phoneEngine.testApplyFetched(modifications: sharedOut.saves)
        let partnerRecords = sharedOut.saves.map { copyRecord($0, toZoneID: partnerZoneID) }
        await partnerEngine.testApplyFetched(modifications: partnerRecords)

        let partnerCtx = partnerContainer.mainContext
        XCTAssertEqual(try partnerCtx.fetch(FetchDescriptor<Trip>()).map(\.id), ["t1"])
        XCTAssertEqual(try partnerCtx.fetch(FetchDescriptor<MediaItem>()).map(\.id), ["m1"])
        XCTAssertEqual(try partnerCtx.fetch(FetchDescriptor<Memory>()).map(\.text), ["Warm evening tram"])
        XCTAssertTrue(SharedPreviewFiles.isNonEmptyFile(at: partnerPreviews.url(mediaID: "m1")))

        // Now owner iPhone unshares t1: must remove from moments-shared ONLY, leaving local + .own intact.
        sharedScopeBox.withLock { $0 = [] }
        let removed = await phoneEngine.phoneUnshareTrips(["t1"], remainingSharedTripIDs: [])
        XCTAssertTrue(removed.contains(SyncRecordKey(.trip, "t1")))
        XCTAssertTrue(removed.contains(SyncRecordKey(.mediaItem, "m1")))

        let unshareOut = await outgoingAfterReads(phoneEngine, now: t0.addingTimeInterval(30))
        XCTAssertFalse(unshareOut.deletes.isEmpty)
        let partnerDeletions: [(id: CKRecord.ID, type: CKRecord.RecordType)] = unshareOut.deletes.compactMap { delID in
            guard let orig = sharedOut.saves.first(where: { $0.recordID.recordName == delID.recordName }) else { return nil }
            return (CKRecord.ID(recordName: delID.recordName, zoneID: partnerZoneID), orig.recordType)
        }
        await partnerEngine.testApplyFetched(modifications: [], deletions: partnerDeletions)

        XCTAssertTrue(try partnerCtx.fetch(FetchDescriptor<Trip>()).isEmpty, "Partner must lose unshared trip")
        XCTAssertTrue(try partnerCtx.fetch(FetchDescriptor<MediaItem>()).isEmpty, "Partner must lose unshared photo")
        XCTAssertEqual(try phoneCtx.fetch(FetchDescriptor<Trip>()).map(\.id), ["t1"], "Owner iPhone local trip must stay intact")
        XCTAssertEqual(try phoneCtx.fetch(FetchDescriptor<MediaItem>()).map(\.id), ["m1"], "Owner iPhone local photo must stay intact")
        let ownAfterUnshare = await phoneEngine.testBuildOutgoingRecords(for: .own, now: t0.addingTimeInterval(40))
        XCTAssertTrue(ownAfterUnshare.deletes.isEmpty, "Unsharing must emit ZERO deletes to moments-own")
        XCTAssertEqual(try macContainer.mainContext.fetch(FetchDescriptor<Trip>()).map(\.id), ["t1"])
    }

    func testDelayedFirstUploadAfterUnshareAndReshareBeforeRemoval() async throws {
        let folder = tempDir("delayed")
        precondition(folder.deletingLastPathComponent().standardizedFileURL == FileManager.default.temporaryDirectory.standardizedFileURL)
        let container = try makeInMemoryContainer()
        let trip = Trip(id: "late", name: "Synthetic", startDate: t0, endDate: t0, updatedAt: t0, updatedBy: MomentsAccount.localID)
        container.mainContext.insert(trip)
        try container.mainContext.save()
        let selected = OSAllocatedUnfairLock<Set<String>>(initialState: ["late"])
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase,
            zones: [.init(space: .shared, zoneID: sharedZoneID, stateFolder: folder,
                          phonePushOnly: true, isOwner: true, ownerSharedTripIDsProvider: { selected.withLock { $0 } })],
            accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            previews: SharedPreviewFiles(folder: tempDir("delayed-previews")))
        await engine.testCompleteFetchPass(forZoneID: sharedZoneID)
        await engine.phoneShareTrips(["late"])
        let upload = await engine.testEncodeNextBatch(for: .shared)
        let first = try XCTUnwrap(upload.saves.first)
        selected.withLock { $0 = [] }
        await engine.phoneUnshareTrips(["late"], remainingSharedTripIDs: [])
        await engine.testAcknowledgePhoneSaves(upload.saves)
        let removal = await outgoingAfterReads(engine)
        XCTAssertEqual(removal.deletes, [first.recordID])
        selected.withLock { $0 = ["late"] }
        await engine.phoneShareTrips(["late"])
        let reshared = await engine.testBuildOutgoingRecords(for: .shared)
        XCTAssertTrue(reshared.deletes.isEmpty)
        XCTAssertEqual(try container.mainContext.fetch(FetchDescriptor<Trip>()).map(\.id), ["late"])
    }

    func testSameSecondReplacementAndTombstoneOnlyReload() async throws {
        let folder = tempDir("epoch")
        precondition(folder.deletingLastPathComponent().standardizedFileURL == FileManager.default.temporaryDirectory.standardizedFileURL)
        let container = try makeInMemoryContainer()
        let settings = SyncStateStore.Settings(scope: .selectedTrips([]), partnerAccountID: partnerAccount,
            role: .owner, zoneOwnerName: ownerAccount, sharingSince: t0)
        let controller = SharingController(phonePushOnly: true)
        let store = try SyncStateStore(folder: folder)
        try store.saveSettings(settings)
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase,
            zones: [.init(space: .shared, zoneID: sharedZoneID, stateFolder: tempDir("epoch-zone"),
                          phonePushOnly: true, isOwner: true, ownerSharedTripIDsProvider: { [] })],
            accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            previews: SharedPreviewFiles(folder: tempDir("epoch-previews")))
        controller.testConfigureAccountSwitchState(container: container, accountID: ownerAccount, settingsStore: store,
                                                   settings: settings, privateEngine: engine)
        await controller.testWireConfiguredEngines()
        XCTAssertTrue(controller.recordOwnerSharingScope(tripIDs: ["old"], shared: false, now: t0, replaceEpoch: true))
        XCTAssertTrue(controller.recordOwnerSharingScope(tripIDs: ["A"], shared: false, now: t0, replaceEpoch: true))
        let context = ModelContext(container)
        var ledger = try XCTUnwrap(CrossDeviceSyncKeys.loadOwnerSharingScope(in: context))
        XCTAssertEqual(ledger.shareEpoch, OwnerSharingScopeLedger.shareEpoch(from: t0) + 1)
        XCTAssertFalse(controller.reloadOwnerSharingScopeFromStore())
        ledger.record(tripID: "B", shared: false, at: t0.addingTimeInterval(2))
        XCTAssertTrue(try CrossDeviceSyncKeys.saveOwnerSharingScope(ledger, in: context))
        try context.save()
        XCTAssertTrue(controller.reloadOwnerSharingScopeFromStore())
        XCTAssertFalse(controller.reloadOwnerSharingScopeFromStore())
        let coordinator = await engine.testCoordinator(for: .shared)
        let coord = try XCTUnwrap(coordinator)
        for id in ["old", "A", "B"] {
            coord.state.setBase(SyncRecord(type: .trip, id: id), recordName: id, systemFields: nil)
        }
        _ = await controller.unsentChanges()
        await engine.testFinishEmptyIncrementalRead()
        let outgoing = await engine.testBuildOutgoingRecords(for: .shared)
        XCTAssertEqual(Set(outgoing.deletes.map(\.recordName)), ["A", "B"])
    }

    /// Removals on their way up cannot be read yet: the next try waits
    /// instead of starting over at once, again and again.
    func testRemovalsOnTheirWayUpAreNotReadOverAndOver() async throws {
        let folder = tempDir("in-flight")
        precondition(folder.deletingLastPathComponent().standardizedFileURL == FileManager.default.temporaryDirectory.standardizedFileURL)
        let container = try makeInMemoryContainer()
        let state = try SyncStateStore(folder: folder)
        try state.saveEngineState(Data("synthetic-token".utf8), for: .privateDatabase)
        let trip = Trip(id: "A", name: "Synthetic", startDate: t0, endDate: t0, updatedAt: t0, updatedBy: MomentsAccount.localID)
        container.mainContext.insert(trip)
        try container.mainContext.save()
        state.setBase(SyncModelCoding.record(trip), recordName: SyncRecordName.make(type: .trip, id: "A"), systemFields: nil)
        try state.flushBases()
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase,
            zones: [.init(space: .shared, zoneID: sharedZoneID, stateFolder: folder,
                          phonePushOnly: true, isOwner: true, ownerSharedTripIDsProvider: { [] })],
            accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            previews: SharedPreviewFiles(folder: tempDir("in-flight-previews")))
        await engine.setPhoneRemovalIDs { .init(epoch: 1, ids: ["A"]) }
        await engine.testInitializeSlotsForStart()
        await engine.testFinishEmptyIncrementalRead()
        await engine.testSimulateEngineFetchReadingNoZone()
        await engine.testConfirmRemovals()
        let sent = await engine.testEncodeNextBatch(for: .shared)
        XCTAssertEqual(sent.deletes.count, 1)
        await engine.testConfigureDirectRead { _, _ in nil }
        let scheduled = await engine.testScheduleOwnerExitRetry()
        XCTAssertTrue(scheduled)
        let retry = await engine.testOwnerExitRetryState()
        XCTAssertGreaterThan(retry.delay, 10)
        await engine.stop()
    }

    func testWarmPhoneEmptyIncrementalReadThenNoZoneFetch() async throws {
        let folder = tempDir("warm")
        precondition(folder.deletingLastPathComponent().standardizedFileURL == FileManager.default.temporaryDirectory.standardizedFileURL)
        let container = try makeInMemoryContainer()
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let state = try SyncStateStore(folder: folder)
        try state.saveEngineState(Data("synthetic-token".utf8), for: .privateDatabase)
        for id in ["A", "B"] {
            let trip = Trip(id: id, name: "Synthetic", startDate: t0, endDate: t0, updatedAt: t0, updatedBy: MomentsAccount.localID)
            container.mainContext.insert(trip)
            state.setBase(SyncModelCoding.record(trip), recordName: SyncRecordName.make(type: .trip, id: id), systemFields: nil)
        }
        try container.mainContext.save()
        try state.flushBases()
        let removals = OSAllocatedUnfairLock<Set<String>>(initialState: ["A"])
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase,
            zones: [.init(space: .shared, zoneID: sharedZoneID, stateFolder: folder,
                          phonePushOnly: true, isOwner: true,
                          ownerSharedTripIDsProvider: { removals.withLock { Set(["A", "B"]).subtracting($0) } })],
            accounts: accounts, previews: SharedPreviewFiles(folder: tempDir("warm-previews")))
        await engine.setPhoneRemovalIDs { removals.withLock { .init(epoch: 1, ids: $0) } }
        await engine.testInitializeSlotsForStart()
        let status = await engine.testStatus(for: .shared)
        XCTAssertEqual(status?.isInitialFetch, false)
        await engine.testFinishEmptyIncrementalRead()
        await engine.testSimulateEngineFetchReadingNoZone()
        let first = await outgoingAfterReads(engine)
        XCTAssertEqual(first.deletes.map(\.recordName), [SyncRecordName.make(type: .trip, id: "A")])
        removals.withLock { $0 = ["B"] }
        let second = await outgoingAfterReads(engine)
        XCTAssertEqual(second.deletes.map(\.recordName), [SyncRecordName.make(type: .trip, id: "B")])
    }

    /// The shared zone delivers a chapter before the inviter's phone hears it
    /// was chosen: words on it may go out, so it must not count as private.
    func testAChapterTheZoneHoldsIsKnownBeforeTheListOfChosenChapters() throws {
        let folder = tempDir("zone-first")
        let settings = SyncStateStore.Settings(scope: .selectedTrips(["A"]), partnerAccountID: partnerAccount,
            role: .owner, zoneOwnerName: ownerAccount, sharingSince: t0)
        let controller = SharingController(phonePushOnly: true)
        controller.testConfigureLifecycleState(
            container: try makeInMemoryContainer(), settingsStore: try SyncStateStore(folder: folder),
            settings: settings, phase: .shared(isOwner: true)
        )
        controller.testSetSyncedSharedTripIDs(["A", "B"])
        let status = PhoneStatus(sharing: controller, network: NetworkWatch())
        XCTAssertFalse(status.sharedTripIDs.contains("B"))
        XCTAssertTrue(status.zoneTripIDs.contains("B"))
    }

    /// "Only you can see this" needs the shared zone to be known not to hold
    /// the photo, not just an empty answer.
    func testWhatTheSharedZoneHoldsIsUnknownUntilTheZonesAreRead() {
        let controller = SharingController(phonePushOnly: true)
        XCTAssertNil(controller.sharedZoneHolds(photoIDs: ["a"]))
        controller.testSetSharedZone(photoIDs: ["a"], hasRead: false)
        XCTAssertNil(controller.sharedZoneHolds(photoIDs: ["b"]))
        controller.testSetSharedZone(photoIDs: ["a"], hasRead: true, catchingUp: true)
        XCTAssertNil(controller.sharedZoneHolds(photoIDs: ["b"]))
        controller.testSetSharedZone(photoIDs: nil, hasRead: true)
        XCTAssertNil(controller.sharedZoneHolds(photoIDs: ["b"]))

        controller.testSetSharedZone(photoIDs: ["a"], hasRead: true)
        XCTAssertEqual(controller.sharedZoneHolds(photoIDs: ["a"]), true)
        XCTAssertEqual(controller.sharedZoneHolds(photoIDs: ["b"]), false)
        XCTAssertNil(controller.sharedZoneHolds(photoIDs: ["a", "b"]))
        XCTAssertTrue(controller.hasReadSharedZones(since: t0))

        // A failed pass ends like any other, and proves nothing.
        controller.testEndPass()
        controller.testSetSharedZone(photoIDs: ["a"], hasRead: false)
        XCTAssertFalse(controller.hasReadSharedZones(since: t0))
        controller.testSetSharedZone(photoIDs: ["a"], hasRead: true, readAt: t0)
        XCTAssertFalse(controller.hasReadSharedZones(since: t0.addingTimeInterval(1)), "read before, not since")
        XCTAssertTrue(controller.hasReadSharedZones(since: t0.addingTimeInterval(-1)))
        controller.testSetSharedZone(photoIDs: ["a"], hasRead: true, trouble: .busy)
        XCTAssertFalse(controller.hasReadSharedZones(since: t0))
        controller.testSetSharedZone(photoIDs: ["a"], hasRead: true, catchingUp: true)
        XCTAssertFalse(controller.hasReadSharedZones(since: t0))

        let shared = CKRecordZone.ID(zoneName: "moments-shared"), circle = CKRecordZone.ID(zoneName: "moments-circle-a")
        XCTAssertTrue(SharedZoneReads().isDone, "an engine without such zones has nothing to wait for")
        XCTAssertFalse(SharedZoneReads(wanted: [shared, circle], read: [shared]).isDone, "a circle not read yet can hold a copy")
        XCTAssertTrue(SharedZoneReads(wanted: [shared], read: [shared, circle]).isDone, "a circle that was left")
    }

    /// Sharing started on the Mac while the phone stayed open: the phone
    /// still says "not shared", but the own zone brought the chosen chapters.
    func testChaptersChosenOnTheMacLeaveNotSharedUnsettled() throws {
        let container = try makeInMemoryContainer()
        let controller = SharingController(phonePushOnly: true)
        controller.testConfigureLifecycleState(
            container: container, settingsStore: try SyncStateStore(folder: tempDir("chosen-elsewhere")),
            settings: SyncStateStore.Settings(), phase: .notShared
        )
        let status = PhoneStatus(sharing: controller, network: NetworkWatch())
        status.connection = .connected
        XCTAssertTrue(status.isShareStateSettled)
        XCTAssertFalse(controller.hasSharingChosenElsewhere)

        let context = ModelContext(container)
        var ledger = OwnerSharingScopeLedger(shareEpoch: 1)
        ledger.record(tripIDs: ["A"], shared: true, at: t0)
        XCTAssertTrue(try CrossDeviceSyncKeys.saveOwnerSharingScope(ledger, in: context))
        try context.save()
        XCTAssertTrue(controller.hasSharingChosenElsewhere)
        XCTAssertFalse(status.isShareStateSettled)

        XCTAssertTrue(try CrossDeviceSyncKeys.clearOwnerSharingScope(in: context))
        try context.save()
        XCTAssertFalse(controller.hasSharingChosenElsewhere)
        XCTAssertTrue(status.isShareStateSettled)
    }

    /// The usual launch: nothing is new in any zone, so CKSyncEngine reads none
    /// of them and only the direct read proves they are all here.
    func testAQuietLaunchStillCountsEveryZoneAsRead() async throws {
        let circleID = UUID().uuidString.lowercased()
        let circleZoneID = CKRecordZone.ID(zoneName: SyncStateStore.circleZoneName(for: circleID), ownerName: CKCurrentUserDefaultName)
        let sharedFolder = tempDir("quiet-shared"), circleFolder = tempDir("quiet-circle")
        for folder in [sharedFolder, circleFolder] {
            try SyncStateStore(folder: folder).saveEngineState(Data("synthetic-token".utf8), for: .privateDatabase)
        }
        let engine = try CloudSyncEngine.makeForTesting(
            container: try makeInMemoryContainer(), scope: .privateDatabase,
            zones: [
                .init(space: .shared, zoneID: sharedZoneID, stateFolder: sharedFolder, phonePushOnly: true, isOwner: true),
                .init(space: .circle, zoneID: circleZoneID, stateFolder: circleFolder, phonePushOnly: true)
            ],
            accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            previews: SharedPreviewFiles(folder: tempDir("quiet-previews")),
            dailyCirclesEnabled: { true }
        )
        await engine.testInitializeSlotsForStart()
        await engine.testSimulateEngineFetchReadingNoZone()
        var reads = await engine.sharedZoneReads
        XCTAssertEqual(reads, SharedZoneReads(wanted: [sharedZoneID, circleZoneID], read: []))

        await engine.testFinishEmptyIncrementalRead(forZoneID: sharedZoneID)
        await engine.testSimulateEngineFetchReadingNoZone()
        reads = await engine.sharedZoneReads
        XCTAssertFalse(reads.isDone, "the circle was not read")

        await engine.testFinishEmptyIncrementalRead(forZoneID: circleZoneID)
        await engine.testSimulateEngineFetchReadingNoZone()
        reads = await engine.sharedZoneReads
        XCTAssertTrue(reads.isDone, "a fetch that finds nothing new does not take back what was read")

        await engine.testInitializeSlotsForStart()
        reads = await engine.sharedZoneReads
        XCTAssertFalse(reads.isDone, "a new launch reads again")
    }

    func testLedgerSaveFailureAllowsImmediateUnshareRetry() throws {
        let folder = tempDir("retry")
        precondition(folder.deletingLastPathComponent().standardizedFileURL == FileManager.default.temporaryDirectory.standardizedFileURL)
        let container = try makeInMemoryContainer()
        let store = try SyncStateStore(folder: folder)
        let settings = SyncStateStore.Settings(scope: .selectedTrips(["A"]), partnerAccountID: partnerAccount,
            role: .owner, zoneOwnerName: ownerAccount, sharingSince: t0)
        try store.saveSettings(settings)
        let controller = SharingController(phonePushOnly: true)
        controller.testConfigureAccountSwitchState(container: container, accountID: ownerAccount, settingsStore: store, settings: settings)
        let status = PhoneStatus(sharing: controller, network: NetworkWatch())
        defer { SaveProblems.guard.injectFailure = nil }
        SaveProblems.guard.injectFailure = { _ in CocoaError(.fileWriteOutOfSpace) }
        status.setTrip("A", shared: false)
        XCTAssertEqual(status.sharedTripIDs, ["A"])
        XCTAssertFalse(status.isUnsharingTrip("A"))
        SaveProblems.guard.injectFailure = nil
        status.setTrip("A", shared: false)
        XCTAssertTrue(status.sharedTripIDs.isEmpty)
        XCTAssertEqual(CrossDeviceSyncKeys.loadOwnerSharingScope(in: ModelContext(container))?.entries["A"]?.shared, false)
    }

    func testRestartAfterDeselectionRemovesChapterAfterFirstFetchWithoutMac() async throws {
        let folder = tempDir("restart")
        precondition(folder.deletingLastPathComponent().standardizedFileURL == FileManager.default.temporaryDirectory.standardizedFileURL)
        let container = try makeInMemoryContainer()
        let settings = SyncStateStore.Settings(scope: .selectedTrips(["t1"]), partnerAccountID: partnerAccount,
            role: .owner, zoneOwnerName: ownerAccount, sharingSince: t0)
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let trip = Trip(id: "t1", name: "Synthetic", startDate: t0, endDate: t0, updatedAt: t0, updatedBy: MomentsAccount.localID)
        container.mainContext.insert(trip)
        try container.mainContext.save()
        do {
            let before = SharingController(phonePushOnly: true)
            let store = try SyncStateStore(folder: folder)
            try store.saveSettings(settings)
            before.testConfigureAccountSwitchState(container: container, accountID: ownerAccount, settingsStore: store, settings: settings)
            before.setTrip("t1", shared: false)
            // Terminate before an engine exists to drain the request.
        }

        let store = try SyncStateStore(folder: folder)
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase,
            zones: [.init(space: .shared, zoneID: sharedZoneID, stateFolder: tempDir("restart-zone"),
                          phonePushOnly: true, isOwner: true, ownerSharedTripIDsProvider: { [] })],
            accounts: accounts, previews: SharedPreviewFiles(folder: tempDir("restart-previews")))
        let after = SharingController(phonePushOnly: true)
        after.testConfigureAccountSwitchState(container: container, accountID: ownerAccount, settingsStore: store,
                                              settings: store.loadSettings(), privateEngine: engine)
        _ = after.reloadOwnerSharingScopeFromStore()
        await after.testWireConfiguredEngines()
        XCTAssertTrue(after.sharedTripIDs.isEmpty)
        _ = await after.unsentChanges()
        var wire = accounts.toWire(SyncModelCoding.record(trip))
        wire.fields[SyncSchema.idField] = .string("t1")
        wire.fields[SyncSchema.formatField] = .int(SyncFormat.current)
        let remote = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: wire, space: .shared, recordName: SyncRecordName.make(type: .trip, id: "t1"),
            zoneID: sharedZoneID, systemFields: nil, currentAccountID: ownerAccount, assetFileByField: { _, _ in nil }))
        await engine.testApplyFetched(modifications: [remote], finishFetch: false)
        await engine.testPhoneCatchUp(for: .shared)
        let partial = await engine.testBuildOutgoingRecords(for: .shared)
        XCTAssertTrue(partial.deletes.isEmpty)
        await engine.testCompleteFetchPass(forZoneID: sharedZoneID)
        await engine.testPhoneCatchUp(for: .shared)
        let outgoing = await outgoingAfterReads(engine)
        XCTAssertEqual(outgoing.deletes, [remote.recordID])
        XCTAssertTrue(outgoing.saves.isEmpty)
        XCTAssertEqual(try container.mainContext.fetch(FetchDescriptor<Trip>()).map(\.id), ["t1"])

        // Re-sharing must revoke even the persisted authorization before a send.
        after.setTrip("t1", shared: true)
        let reshared = await engine.testBuildOutgoingRecords(for: .shared)
        XCTAssertTrue(reshared.deletes.isEmpty)
    }

    // MARK: 2. Owner Mac adopts phone scope change (normal + out-of-order) and never reverts

    func testOwnerMacAdoptsPhoneScopeChangeAndNeverRevertsSharedOrUnsharedTrip() async throws {
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let phoneContainer = try makeInMemoryContainer()
        let macContainer = try makeInMemoryContainer()
        // Seed identical trips t1, t2, t3 on both Owner iPhone and Owner Mac.
        for container in [phoneContainer, macContainer] {
            let ctx = container.mainContext
            for (id, name) in [("t1", "Old Shared"), ("t2", "Phone Added"), ("t3", "Out of Order")] {
                let trip = Trip(id: id, name: name, startDate: t0, endDate: t0, updatedAt: t0, updatedBy: MomentsAccount.localID)
                let photo = MediaItem(id: "m-\(id)", captureDate: t0, kind: .photo, source: .file, tripID: id, updatedAt: t0, updatedBy: MomentsAccount.localID)
                photo.ownerAccountID = MomentsAccount.localID
                photo.trip = trip
                ctx.insert(trip); ctx.insert(photo)
            }
            try ctx.save()
        }

        let phoneSettingsStore = try SyncStateStore(folder: tempDir("t2-phone-settings"))
        let macSettingsStore = try SyncStateStore(folder: tempDir("t2-mac-settings"))
        let initialSettings = SyncStateStore.Settings(
            scope: .selectedTrips(["t1"]),
            partnerAccountID: partnerAccount,
            role: .owner,
            zoneOwnerName: ownerAccount,
            sharingSince: t0
        )
        try phoneSettingsStore.saveSettings(initialSettings)
        try macSettingsStore.saveSettings(initialSettings)

        let phoneController = SharingController(phonePushOnly: true)
        let macController = SharingController(phonePushOnly: false)

        let phoneEngine = try CloudSyncEngine.makeForTesting(
            container: phoneContainer,
            scope: .privateDatabase,
            zones: [
                .init(
                    space: .shared, zoneID: sharedZoneID, stateFolder: tempDir("t2-phone-shared"),
                    phonePushOnly: true, isOwner: true, ownerSharedTripIDsProvider: { ["t1", "t2", "t3"] }
                ),
                .init(
                    space: .own, zoneID: ownZoneID, stateFolder: tempDir("t2-phone-own"),
                    phonePushOnly: true, isOwner: true, recordNameKey: ownKey
                ),
            ],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: tempDir("t2-phone-previews"))
        )
        let macEngine = try CloudSyncEngine.makeForTesting(
            container: macContainer,
            scope: .privateDatabase,
            zones: [
                .init(space: .shared, zoneID: sharedZoneID, stateFolder: tempDir("t2-mac-shared")),
                .init(space: .own, zoneID: ownZoneID, stateFolder: tempDir("t2-mac-own"), recordNameKey: ownKey),
            ],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: tempDir("t2-mac-previews"))
        )

        phoneController.testConfigureAccountSwitchState(
            container: phoneContainer, accountID: ownerAccount, settingsStore: phoneSettingsStore,
            settings: initialSettings, ownZoneKey: ownKey, privateEngine: phoneEngine
        )
        macController.testConfigureAccountSwitchState(
            container: macContainer, accountID: ownerAccount, settingsStore: macSettingsStore,
            settings: initialSettings, ownZoneKey: ownKey, privateEngine: macEngine
        )
        await phoneController.testWireConfiguredEngines()
        await macController.testWireConfiguredEngines()

        // Seed Mac's initial shared zone with t1 already synced.
        await macEngine.reconcile(sharingScope: .selectedTrips(["t1"]))
        await macEngine.testPassOverOwnZone(now: t0)
        _ = await macEngine.testSendAndConfirmNextBatch(forZoneID: sharedZoneID, now: t0)

        // (A) iPhone shares t2 -> writes ownerSharingScope -> pushes via .own -> Mac adopts & keeps t2.
        phoneController.setTrip("t2", shared: true)
        await phoneController.testWaitForPendingSync()
        let phoneOwnAdd = await phoneEngine.testBuildOutgoingRecords(for: .own, now: t0.addingTimeInterval(10))
        let phoneSharedAdd = await phoneEngine.testBuildOutgoingRecords(for: .shared, now: t0.addingTimeInterval(10))
        await macEngine.testApplyFetched(modifications: phoneOwnAdd.saves + phoneSharedAdd.saves)
        _ = macController.reloadOwnerSharingScopeFromStore()
        XCTAssertTrue(macController.sharedTripIDs.contains("t2"))

        await macEngine.reconcile(sharingScope: macController.testSettingsSnapshot.scope)
        let macAfterAdd = await macEngine.testBuildOutgoingRecords(for: .shared, now: t0.addingTimeInterval(15))
        XCTAssertTrue(macAfterAdd.deletes.isEmpty, "Mac must NOT delete t2 that iPhone just shared")

        // (B) iPhone unshares t1 -> Mac adopts tombstone -> reconcile must NOT re-upload t1.
        phoneController.setTrip("t1", shared: false)
        await phoneController.testWaitForPendingSync()
        let phoneOwnUnshare = await phoneEngine.testBuildOutgoingRecords(for: .own, now: t0.addingTimeInterval(30))
        await macEngine.testApplyFetched(modifications: phoneOwnUnshare.saves)
        _ = macController.reloadOwnerSharingScopeFromStore()
        XCTAssertFalse(macController.sharedTripIDs.contains("t1"))
        XCTAssertTrue(macController.sharedTripIDs.contains("t2"))

        await macEngine.reconcile(sharingScope: macController.testSettingsSnapshot.scope)
        let macAfterUnshare = await macEngine.testBuildOutgoingRecords(for: .shared, now: t0.addingTimeInterval(35))
        let reuploadedTripIDs = Set(macAfterUnshare.saves.filter { $0.recordType == "Trip" }.compactMap { $0[SyncSchema.idField] as? String })
        XCTAssertFalse(reuploadedTripIDs.contains("t1"), "Mac must NEVER re-upload a trip iPhone unshared")

        // (C) Out-of-order: Mac receives t3 in moments-shared BEFORE moments-own syncs ownerSharingScope.
        let t3Record = CKRecord(recordType: "Trip", recordID: CKRecord.ID(recordName: SyncRecordName.make(type: .trip, id: "t3"), zoneID: sharedZoneID))
        t3Record[SyncSchema.idField] = "t3"
        t3Record["name"] = "Out of Order"
        t3Record["updatedAt"] = t0.addingTimeInterval(60)
        t3Record[SyncSchema.formatField] = Int64(SyncFormat.current)
        await macEngine.testApplyFetched(modifications: [t3Record])
        // Let the MainActor callback from onOwnerSharedTripsFetched settle.
        for _ in 0..<50 {
            if macController.sharedTripIDs.contains("t3") { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(macController.sharedTripIDs.contains("t3"), "Out-of-order shared trip t3 must be adopted on owner Mac")

        await macEngine.reconcile(sharingScope: macController.testSettingsSnapshot.scope)
        let macAfterOutOfOrder = await macEngine.testBuildOutgoingRecords(for: .shared, now: t0.addingTimeInterval(65))
        let deletedT3 = macAfterOutOfOrder.deletes.contains { $0.recordName == SyncRecordName.make(type: .trip, id: "t3") }
        XCTAssertFalse(deletedT3, "Mac must NOT delete out-of-order phone-shared trip t3 before moments-own arrives")
    }

    // MARK: 3. Daily promoteOwn + ShareExtensionInbox push own media/preview without leaking private to .shared

    func testPhoneDailyPromoteAndShareExtensionPushOwnMediaAndPreviewWithoutLeakingToShared() async throws {
        let jpeg = try makeJPEG()
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let container = try makeInMemoryContainer()
        let previews = SharedPreviewFiles(folder: tempDir("t3-previews"))
        let backend = RecordingOwnPreviewBackend()
        let transport = OwnPreviewTransport(backend: backend, zoneID: ownPreviewsZoneID, nameKey: ownKey, previews: previews)

        // Seed a preexisting shared trip `t-shared` and an own DailyMoment to promote into a NEW private chapter.
        let ctx = container.mainContext
        let sharedTrip = Trip(id: "t-shared", name: "Shared Chapter", startDate: t0, endDate: t0, updatedAt: t0, updatedBy: MomentsAccount.localID)
        let daily = DailyMoment(
            id: "dm-1", circleID: SyncModelCoding.coupleCircleID, authorAccountID: MomentsAccount.localID,
            authorDisplayName: "Me", captureDate: t0, createdAt: t0, updatedAt: t0,
            mediaKind: .photo, originalContentHash: "hash-dm-1", placeName: "Harbor", remarkText: "Quiet harbor morning"
        )
        ctx.insert(sharedTrip)
        ctx.insert(daily)
        try ctx.save()
        _ = try previews.write(jpeg, mediaID: SharedPreview.dailyMomentPreviewKey(momentID: "dm-1"))

        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                .init(
                    space: .shared, zoneID: sharedZoneID, stateFolder: tempDir("t3-shared"),
                    phonePushOnly: true, isOwner: true, ownerSharedTripIDsProvider: { ["t-shared"] }
                ),
                .init(
                    space: .own, zoneID: ownZoneID, stateFolder: tempDir("t3-own"),
                    phonePushOnly: true, isOwner: true, recordNameKey: ownKey
                ),
            ],
            accounts: accounts,
            previews: previews
        )
        // Mark `t-shared` as already present in moments-shared base.
        let sharedTripRecord = CKRecord(recordType: "Trip", recordID: CKRecord.ID(recordName: SyncRecordName.make(type: .trip, id: "t-shared"), zoneID: sharedZoneID))
        sharedTripRecord[SyncSchema.idField] = "t-shared"
        sharedTripRecord["name"] = "Shared Chapter"
        sharedTripRecord["updatedAt"] = t0
        sharedTripRecord[SyncSchema.formatField] = Int64(SyncFormat.current)
        await engine.testApplyFetched(modifications: [sharedTripRecord])

        let settingsStore = try SyncStateStore(folder: tempDir("t3-settings"))
        let settings = SyncStateStore.Settings(scope: .selectedTrips(["t-shared"]), partnerAccountID: partnerAccount, role: .owner, zoneOwnerName: ownerAccount, sharingSince: t0)
        let controller = SharingController(phonePushOnly: true)
        controller.testConfigureAccountSwitchState(
            container: container, accountID: ownerAccount, settingsStore: settingsStore,
            settings: settings, ownZoneKey: ownKey, ownPreviewTransport: transport, privateEngine: engine
        )

        // (A) Promote own DailyMoment into a NEW private chapter via PhoneDailyStore.promoteOwn.
        let shelf = ChapterShelf(store: LibraryStore())
        let dailyStore = PhoneDailyStore(
            container: container,
            shelf: shelf,
            previews: previews,
            sharingScope: { .selectedTrips(["t-shared"]) },
            dailyCirclesEnabled: { true },
            onLocalSave: { saved, deleted in controller.notePhoneSave(saved: saved, deleted: deleted) }
        )
        let promo = try dailyStore.promoteOwn(momentID: "dm-1", to: .newChapter(name: "Private Diary"), now: t0.addingTimeInterval(10))

        // (B) Drain ShareExtensionInbox batch into the SHARED chapter `t-shared`.
        let inbox = ShareExtensionInbox(rootURL: tempDir("t3-inbox"))
        controller.testInboxLookup = { [ownerAccount, partnerAccount, t0] in (ownerAccount, partnerAccount, t0) }
        await controller.verifyInboxShare()
        let identity = ShareExtensionIdentity(library: "test-library", share: controller.inboxShareGeneration)
        _ = try inbox.queue.stageBatch(identity: identity,
            id: "share-ext-batch-1",
            destination: .chapter(id: "t-shared", name: "Shared Chapter"),
            memoryText: "Added from Share Extension",
            images: [ShareExtensionStagedImage(jpegData: jpeg, captureDate: t0.addingTimeInterval(20), placeName: "Cafe")],
            now: t0.addingTimeInterval(20)
        )
        let drained = await inbox.drain(currentIdentity: { identity },
            container: container, previews: previews, sharing: controller,
            authorDisplayName: "Me", dailyCirclesEnabled: true, now: t0.addingTimeInterval(20)
        )
        XCTAssertEqual(drained.importedImages, 1)

        // Run the scheduled phone sync pass immediately (zero sleep).
        _ = controller.scheduleSync(after: 0)
        await controller.testWaitForPendingSync()

        let ownOut = await engine.testBuildOutgoingRecords(for: .own, now: t0.addingTimeInterval(30))
        await engine.testPassOverOwnZone(now: t0.addingTimeInterval(30))
        let sharedOut = await engine.testBuildOutgoingRecords(for: .shared, now: t0.addingTimeInterval(30))

        // Private promoted chapter & media go to .own, NEVER to .shared.
        let ownTripNames = Set(ownOut.saves.filter { $0.recordType == "OwnTrip" }.compactMap { $0.encryptedValues[SyncSchema.idField] as? String })
        let ownMediaIDs = Set(ownOut.saves.filter { $0.recordType == "OwnMediaItem" }.compactMap { $0.encryptedValues[SyncSchema.idField] as? String })
        XCTAssertTrue(ownTripNames.contains(promo.tripID))
        XCTAssertTrue(ownMediaIDs.contains(promo.mediaItemID))

        let sharedIDs = Set(sharedOut.saves.compactMap { $0[SyncSchema.idField] as? String })
        XCTAssertFalse(sharedIDs.contains(promo.tripID), "Private promoted trip MUST NOT leak into moments-shared")
        XCTAssertFalse(sharedIDs.contains(promo.mediaItemID), "Private promoted photo MUST NOT leak into moments-shared")

        // Share Extension photo in `t-shared` goes to BOTH .own and .shared (including PreviewAsset + Memory).
        let extMediaIDs = ownMediaIDs.subtracting([promo.mediaItemID])
        let extMediaID: String = try XCTUnwrap(extMediaIDs.first)
        XCTAssertTrue(sharedIDs.contains(extMediaID), "Share Extension photo in shared trip must push to moments-shared")
        XCTAssertTrue(sharedIDs.contains(SharedPreview.recordID(mediaID: extMediaID)), "Share Extension preview must push to moments-shared")

        // OwnPreviewTransport must have uploaded BOTH previews append-only: 0 list calls, 0 deletes!
        let stats = await backend.stats()
        XCTAssertEqual(stats.listCalls, 0, "uploadOwnPhonePreviews must NEVER call listPresentRecordNames")
        XCTAssertEqual(stats.deletedCount, 0, "uploadOwnPhonePreviews must NEVER delete server previews")
        XCTAssertTrue(stats.savedNames.contains(OwnPreviewTransport.recordName(mediaID: promo.mediaItemID, key: ownKey)))
        XCTAssertTrue(stats.savedNames.contains(OwnPreviewTransport.recordName(mediaID: extMediaID, key: ownKey)))
    }

    // MARK: 4. Mac-originated chapter missing local preview: backfill without emitting PreviewAsset delete

    func testPhoneShareMacOriginatedChapterBackfillsMissingPreviewWithoutEmittingPreviewDeletion() async throws {
        let jpeg = try makeJPEG()
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let container = try makeInMemoryContainer()
        let phonePreviews = SharedPreviewFiles(folder: tempDir("t4-phone-previews"))
        let macPreviews = SharedPreviewFiles(folder: tempDir("t4-mac-previews"))

        // Seed Mac's encrypted OwnPreviewAsset in the fake OwnPreviewCloudBackend (NOT yet on phone disk!).
        _ = try macPreviews.write(jpeg, mediaID: "m-mac")
        let backend = RecordingOwnPreviewBackend()
        let macTransport = OwnPreviewTransport(backend: backend, zoneID: ownPreviewsZoneID, nameKey: ownKey, previews: macPreviews)
        _ = await macTransport.uploadOwnPhonePreviews(mediaIDs: ["m-mac"])

        // Phone has Mac's trip + photo metadata, but ZERO local preview file on disk.
        let ctx = container.mainContext
        let trip = Trip(id: "t-mac", name: "Mac Chapter", startDate: t0, endDate: t0, updatedAt: t0, updatedBy: MomentsAccount.localID)
        let photo = MediaItem(id: "m-mac", captureDate: t0, kind: .photo, source: .file, tripID: "t-mac", updatedAt: t0, updatedBy: MomentsAccount.localID)
        photo.sourceRaw = SyncModelCoding.sharedSourceRaw
        photo.ownerAccountID = MomentsAccount.localID
        photo.trip = trip
        ctx.insert(trip); ctx.insert(photo)
        try ctx.save()
        XCTAssertFalse(SharedPreviewFiles.isNonEmptyFile(at: phonePreviews.url(mediaID: "m-mac")))

        let phoneEngine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                .init(
                    space: .shared, zoneID: sharedZoneID, stateFolder: tempDir("t4-phone-shared"),
                    phonePushOnly: true, isOwner: true, ownerSharedTripIDsProvider: { ["t-mac"] }
                ),
            ],
            accounts: accounts,
            previews: phonePreviews
        )

        // (A) Without fetchMissingPreview (e.g. offline): shares metadata with ZERO PreviewAsset deletions.
        _ = await phoneEngine.phoneShareTrips(["t-mac"], fetchMissingPreview: nil)
        let offlineOut = await phoneEngine.testBuildOutgoingRecords(for: .shared, now: t0)
        XCTAssertTrue(offlineOut.deletes.isEmpty, "Missing local preview must NEVER emit a PreviewAsset deletion")
        XCTAssertFalse(offlineOut.saves.contains { $0.recordType == "PreviewAsset" })

        // (B) With OwnPreviewTransport.fetchPreview backfill: fetches JPEG on demand and queues PreviewAsset.
        let phoneTransport = OwnPreviewTransport(backend: backend, zoneID: ownPreviewsZoneID, nameKey: ownKey, previews: phonePreviews)
        let queued = await phoneEngine.phoneShareTrips(["t-mac"]) { mediaID in
            await phoneTransport.fetchPreview(mediaID: mediaID)
        }
        XCTAssertTrue(SharedPreviewFiles.isNonEmptyFile(at: phonePreviews.url(mediaID: "m-mac")))
        XCTAssertTrue(queued.contains(SyncRecordKey(.previewAsset, SharedPreview.recordID(mediaID: "m-mac"))))
        let onlineOut = await phoneEngine.testBuildOutgoingRecords(for: .shared, now: t0.addingTimeInterval(10))
        XCTAssertTrue(onlineOut.deletes.isEmpty)
        XCTAssertTrue(onlineOut.saves.contains { $0.recordType == "PreviewAsset" })
    }

    // MARK: 5. Delete guard, Q5 A own-zone on-demand rule, append-only OwnPreviewTransport, and R7 participant guard

    func testPhoneOwnZoneDeleteGuardUnbrokenAndQ5AAndParticipantGuards() async throws {
        // Q5 A: phonePushOnly creates moments-own on .zoneNotFound ONLY for explicit pendingSaves.
        XCTAssertFalse(
            CloudSyncEngine.shouldQueueZoneSave(scope: .privateDatabase, hasSavedEngineState: false, zonePendingDeletion: false, phonePushOnly: true),
            "start() must never blindly create moments-own on phonePushOnly"
        )
        XCTAssertFalse(
            CloudSyncEngine.shouldCreateOwnZoneOnZoneNotFound(scope: .privateDatabase, phonePushOnly: true, hasSavedBases: false, zonePendingDeletion: false, hasPendingSaves: false),
            "Q5 A: empty pendingSaves must NOT create moments-own on phonePushOnly"
        )
        XCTAssertTrue(
            CloudSyncEngine.shouldCreateOwnZoneOnZoneNotFound(scope: .privateDatabase, phonePushOnly: true, hasSavedBases: false, zonePendingDeletion: false, hasPendingSaves: true),
            "Q5 A: explicit pendingSaves on fresh pure-iPhone account MUST allow creating moments-own"
        )
        XCTAssertFalse(
            CloudSyncEngine.shouldCreateOwnZoneOnZoneNotFound(scope: .privateDatabase, phonePushOnly: true, hasSavedBases: true, zonePendingDeletion: false, hasPendingSaves: true),
            "Q5 A: zone with prior saved bases follows remote-deletion recovery, not blind recreate"
        )

        // Append-only OwnPreviewTransport.uploadOwnPhonePreviews never lists or prunes existing server strays.
        let jpeg = try makeJPEG()
        let previews = SharedPreviewFiles(folder: tempDir("t5-previews"))
        _ = try previews.write(jpeg, mediaID: "m-new")
        let backend = RecordingOwnPreviewBackend()
        let stray = CKRecord(recordType: "OwnPreviewAsset", recordID: CKRecord.ID(recordName: OwnPreviewTransport.recordName(mediaID: "m-stray", key: ownKey), zoneID: ownPreviewsZoneID))
        await backend.seedRecord(stray)
        let transport = OwnPreviewTransport(backend: backend, zoneID: ownPreviewsZoneID, nameKey: ownKey, previews: previews)
        let uploaded = await transport.uploadOwnPhonePreviews(mediaIDs: ["m-new"])
        XCTAssertEqual(uploaded, ["m-new"])
        let stats = await backend.stats()
        XCTAssertEqual(stats.listCalls, 0)
        XCTAssertEqual(stats.deletedCount, 0)

        // R7: Participant cannot call phoneShareTrips or phoneUnshareTrips.
        let container = try makeInMemoryContainer()
        let partnerEngine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .sharedDatabase,
            zones: [.init(space: .shared, zoneID: sharedZoneID, stateFolder: tempDir("t5-partner"), phonePushOnly: true, isPartner: true)],
            accounts: SyncAccountMap(currentAccountID: partnerAccount, partnerAccountID: ownerAccount),
            previews: previews
        )
        let partnerQueued = await partnerEngine.phoneShareTrips(["t1"])
        let partnerRemoved = await partnerEngine.phoneUnshareTrips(["t1"], remainingSharedTripIDs: [])
        XCTAssertTrue(partnerQueued.isEmpty)
        XCTAssertTrue(partnerRemoved.isEmpty)
    }

    // MARK: 6. stopSharing clears scope ledger and allows clean restart without stale tombstones

    func testStopSharingClearsScopeLedgerAndAllowsCleanRestart() async throws {
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let container = try makeInMemoryContainer()
        let settingsStore = try SyncStateStore(folder: tempDir("t6-settings"))
        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                .init(space: .shared, zoneID: sharedZoneID, stateFolder: tempDir("t6-shared"), phonePushOnly: true, isOwner: true, ownerSharedTripIDsProvider: { ["t1", "t2"] }),
                .init(space: .own, zoneID: ownZoneID, stateFolder: tempDir("t6-own"), phonePushOnly: true, isOwner: true, recordNameKey: ownKey),
            ],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: tempDir("t6-previews"))
        )
        let initialSettings = SyncStateStore.Settings(
            scope: .selectedTrips(["t1"]), partnerAccountID: partnerAccount, role: .owner,
            zoneOwnerName: ownerAccount, sharingSince: t0
        )
        try settingsStore.saveSettings(initialSettings)

        let controller = SharingController(phonePushOnly: true)
        controller.testConfigureAccountSwitchState(
            container: container, accountID: ownerAccount, settingsStore: settingsStore,
            settings: initialSettings, ownZoneKey: ownKey, privateEngine: engine
        )

        // Share t1, then unshare t1 so a `t1: false` tombstone exists in the ledger.
        controller.recordOwnerSharingScope(tripIDs: ["t1"], shared: true, now: t0, replaceEpoch: true)
        controller.recordOwnerSharingScope(tripIDs: ["t1"], shared: false, now: t0.addingTimeInterval(10))
        let staleLedger = try XCTUnwrap(CrossDeviceSyncKeys.loadOwnerSharingScope(in: ModelContext(container)))
        XCTAssertEqual(staleLedger.entries["t1"]?.shared, false)

        // Stop sharing (forgetSyncing): clears local ownerSharingScope ledger and queues deletion in .own.
        await controller.testForgetSyncing(removingReceived: false)
        XCTAssertNil(CrossDeviceSyncKeys.loadOwnerSharingScope(in: ModelContext(container)), "stopSharing must clear local scope ledger")
        XCTAssertGreaterThan(controller.testPendingPhoneDeletedCount, 0, "stopSharing must queue ownerScope deletion in moments-own")

        // Restart a fresh share with [t2] (and even re-sharing t1) at a later epoch: stale tombstone must not interfere.
        let restartedSettings = SyncStateStore.Settings(
            scope: .selectedTrips(["t1", "t2"]), partnerAccountID: nil, role: .owner,
            zoneOwnerName: ownerAccount, sharingSince: t0.addingTimeInterval(600)
        )
        controller.testConfigureAccountSwitchState(
            container: container, accountID: ownerAccount, settingsStore: settingsStore,
            settings: restartedSettings, ownZoneKey: ownKey
        )
        controller.recordOwnerSharingScope(tripIDs: ["t1", "t2"], shared: true, now: t0.addingTimeInterval(605), replaceEpoch: true)
        let freshLedger = try XCTUnwrap(CrossDeviceSyncKeys.loadOwnerSharingScope(in: ModelContext(container)))
        let mergedWithStale = OwnerSharingScopeLedger.merge(staleLedger, freshLedger)
        XCTAssertEqual(mergedWithStale.sharedTripIDs, ["t1", "t2"], "Fresh shareEpoch must completely discard pre-stopSharing tombstones")
        XCTAssertGreaterThan(freshLedger.shareEpoch, staleLedger.shareEpoch)

        // SyncMerger also merges concurrent ownerSharingScope OwnPeopleGroup edits losslessly in both timestamp orders.
        var macL = OwnerSharingScopeLedger(shareEpoch: freshLedger.shareEpoch)
        macL.record(tripID: "tA", shared: true, at: t0.addingTimeInterval(700))
        var phoneL = OwnerSharingScopeLedger(shareEpoch: freshLedger.shareEpoch)
        phoneL.record(tripID: "tB", shared: true, at: t0.addingTimeInterval(690))
        let recMac = SyncModelCoding.syncedDecisionRecord(key: CrossDeviceSyncKeys.ownerSharingScopeKey, payload: try XCTUnwrap(SyncMerger.encodeOwnerSharingScope(macL)), updatedAt: t0.addingTimeInterval(700))
        let recPhone = SyncModelCoding.syncedDecisionRecord(key: CrossDeviceSyncKeys.ownerSharingScopeKey, payload: try XCTUnwrap(SyncMerger.encodeOwnerSharingScope(phoneL)), updatedAt: t0.addingTimeInterval(690))
        let mergedRecord = SyncMerger.merge(base: nil, local: recMac, server: recPhone)
        let decodedMerged = try XCTUnwrap(SyncMerger.decodeOwnerSharingScope(mergedRecord.merged["memberPersonIDs"]?.stringValue))
        XCTAssertEqual(decodedMerged.sharedTripIDs, ["tA", "tB"])
        XCTAssertTrue(mergedRecord.conflictingFields.isEmpty)
    }

    // MARK: 7. MF-1: Partner iPhone never leaks owner's shared Trip into partner's moments-own

    func testPartnerPhoneNeverLeaksOwnerSharedTripIntoOwnZoneDuringLaunchRace() async throws {
        let partnerAccounts = SyncAccountMap(currentAccountID: partnerAccount, partnerAccountID: ownerAccount)
        let partnerZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: ownerAccount)
        let container = try makeInMemoryContainer()
        let ctx = container.mainContext

        // Owner's shared trips: one holding ONLY partner's own photo (0 owner photos), one empty.
        let ownerShared = Trip(id: "t-owner-shared", name: "Owner Shared", startDate: t0, endDate: t0, updatedAt: t0, updatedBy: ownerAccount)
        let partnerPhotoInOwnerTrip = MediaItem(id: "m-partner-in-owner", captureDate: t0, kind: .photo, source: .file, tripID: "t-owner-shared", updatedAt: t0, updatedBy: MomentsAccount.localID)
        partnerPhotoInOwnerTrip.ownerAccountID = MomentsAccount.localID
        partnerPhotoInOwnerTrip.trip = ownerShared
        let ownerEmpty = Trip(id: "t-owner-empty", name: "Owner Empty", startDate: t0, endDate: t0, updatedAt: t0, updatedBy: ownerAccount)
        // Partner's genuinely private chapter.
        let partnerPrivate = Trip(id: "t-partner-private", name: "My Private", startDate: t0, endDate: t0, updatedAt: t0, updatedBy: MomentsAccount.localID)
        let partnerPrivatePhoto = MediaItem(id: "m-partner-private", captureDate: t0, kind: .photo, source: .file, tripID: "t-partner-private", updatedAt: t0, updatedBy: MomentsAccount.localID)
        partnerPrivatePhoto.ownerAccountID = MomentsAccount.localID
        partnerPrivatePhoto.trip = partnerPrivate
        ctx.insert(ownerShared); ctx.insert(partnerPhotoInOwnerTrip); ctx.insert(ownerEmpty)
        ctx.insert(partnerPrivate); ctx.insert(partnerPrivatePhoto)
        try ctx.save()

        let sharedEngine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .sharedDatabase,
            zones: [.init(space: .shared, zoneID: partnerZoneID, stateFolder: tempDir("mf1-shared"), phonePushOnly: true, isPartner: true)],
            accounts: partnerAccounts,
            previews: SharedPreviewFiles(folder: tempDir("mf1-shared-previews"))
        )
        // Simulate launch race: othersTripsProvider initially returns [] because zoneMembership[.shared] isn't wired yet.
        let ownEngine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [.init(space: .own, zoneID: ownZoneID, stateFolder: tempDir("mf1-own"), phonePushOnly: true, isPartner: true, othersTripsProvider: { [] }, recordNameKey: ownKey)],
            accounts: partnerAccounts,
            previews: SharedPreviewFiles(folder: tempDir("mf1-own-previews"))
        )
        let settingsStore = try SyncStateStore(folder: tempDir("mf1-settings"))
        let partnerSettings = SyncStateStore.Settings(scope: .wholeLibrary, partnerAccountID: ownerAccount, role: .participant, zoneOwnerName: ownerAccount, sharingSince: t0)
        try settingsStore.saveSettings(partnerSettings)

        let controller = SharingController(phonePushOnly: true)
        controller.testConfigureAccountSwitchState(
            container: container, accountID: partnerAccount, settingsStore: settingsStore,
            settings: partnerSettings, ownZoneKey: ownKey, privateEngine: ownEngine, sharedEngine: sharedEngine
        )

        // (A) Before sharedEngine has fetched or has known keys: .own catchUp must defer (0 leaked owner trips).
        _ = controller.scheduleSync(after: 0)
        await controller.testWaitForPendingSync()
        let beforeReadyOut = await ownEngine.testBuildOutgoingRecords(for: .own, now: t0)
        let leakedBeforeReady = Set(beforeReadyOut.saves.filter { $0.recordType == "OwnTrip" }.compactMap { $0.encryptedValues[SyncSchema.idField] as? String })
        XCTAssertTrue(leakedBeforeReady.isEmpty, "Partner .own must defer while shared zone has no known keys and is not complete: \(leakedBeforeReady)")

        // (B) Shared zone fetches owner's trips (still WITHOUT wireAndStartEngine membership callback):
        // scheduleSync must refresh shared keys synchronously before calling priv.phoneSyncPrepare.
        var ownerCKs: [CKRecord] = []
        for id in ["t-owner-shared", "t-owner-empty"] {
            let rec = CKRecord(recordType: "Trip", recordID: CKRecord.ID(recordName: SyncRecordName.make(type: .trip, id: id), zoneID: partnerZoneID))
            rec[SyncSchema.idField] = id
            rec["name"] = id
            rec["updatedAt"] = t0
            rec["updatedBy"] = ownerAccount
            rec[SyncSchema.formatField] = Int64(SyncFormat.current)
            ownerCKs.append(rec)
        }
        await sharedEngine.testApplyFetched(modifications: ownerCKs)
        _ = controller.scheduleSync(after: 0)
        await controller.testWaitForPendingSync()

        let afterReadyOut = await ownEngine.testBuildOutgoingRecords(for: .own, now: t0.addingTimeInterval(10))
        let ownTripIDs = Set(afterReadyOut.saves.filter { $0.recordType == "OwnTrip" }.compactMap { $0.encryptedValues[SyncSchema.idField] as? String })
        XCTAssertFalse(ownTripIDs.contains("t-owner-shared"), "Owner's shared trip holding partner photo MUST NOT leak into partner's moments-own")
        XCTAssertFalse(ownTripIDs.contains("t-owner-empty"), "Owner's empty shared trip MUST NOT leak into partner's moments-own")
        XCTAssertTrue(ownTripIDs.contains("t-partner-private"), "Partner's own private trip must still push to moments-own once shared zone is ready")
    }

    /// The invited person's zones are in two engines, and the shared one starts
    /// first. A photo their own zone knows to be private stays private when
    /// the shared zone's first, older copy arrives before the own engine runs.
    func testPartnerPhonePrivatePhotoStaysPrivateBeforeTheOwnEngineStarts() async throws {
        let partnerAccounts = SyncAccountMap(currentAccountID: partnerAccount, partnerAccountID: ownerAccount)
        let partnerZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: ownerAccount)
        for registered in [true, false] {
            let container = try makeInMemoryContainer()
            let sharedEngine = try CloudSyncEngine.makeForTesting(
                container: container, scope: .sharedDatabase,
                zones: [.init(space: .shared, zoneID: partnerZoneID, stateFolder: tempDir("first-copy-shared"), phonePushOnly: true, isPartner: true)],
                accounts: partnerAccounts, previews: SharedPreviewFiles(folder: tempDir("first-copy-shared-previews"))
            )
            let ownEngine = try CloudSyncEngine.makeForTesting(
                container: container, scope: .privateDatabase,
                zones: [.init(space: .own, zoneID: ownZoneID, stateFolder: tempDir("first-copy-own"), phonePushOnly: true, isPartner: true, recordNameKey: ownKey)],
                accounts: partnerAccounts, previews: SharedPreviewFiles(folder: tempDir("first-copy-own-previews"))
            )

            func trip(_ id: String) -> SyncRecord {
                SyncRecord(type: .trip, id: id, fields: [
                    SyncSchema.idField: .string(id), "name": .string(id), "updatedAt": .date(t0),
                ])
            }
            func photo(in tripID: String, at date: Date) -> SyncRecord {
                SyncRecord(type: .mediaItem, id: "m-first-copy", fields: [
                    SyncSchema.idField: .string("m-first-copy"), "tripID": .reference(tripID),
                    "kindRaw": .string("photo"), "width": .int(640), "height": .int(480),
                    "ownerAccountID": .string(partnerAccount),
                    "updatedAt": .date(date), "updatedBy": .string(partnerAccount),
                ])
            }
            let own = try [trip("t-private"), photo(in: "t-private", at: t0)].map { record in
                try XCTUnwrap(CloudKitRecordCoding.ckRecord(
                    from: record, space: .own,
                    recordName: OwnZoneRecordName.make(type: record.type, wireID: record.id, key: ownKey),
                    zoneID: ownZoneID, systemFields: nil, assetFile: { _ in nil }
                ))
            }
            let shared = try [trip("t-open"), photo(in: "t-open", at: t0.addingTimeInterval(60))].map { record in
                try XCTUnwrap(CloudKitRecordCoding.ckRecord(
                    from: record, space: .shared,
                    recordName: SyncRecordName.make(type: record.type, id: record.id),
                    zoneID: partnerZoneID, systemFields: nil, assetFile: { _ in nil }
                ))
            }
            // What the own zone brought before the relaunch.
            await ownEngine.testApplyFetched(modifications: own)

            let controller = SharingController(phonePushOnly: true)
            if registered { await controller.registerZones(of: [sharedEngine, ownEngine], on: nil) }
            await sharedEngine.testApplyFetched(modifications: shared)

            let context = ModelContext(container)
            let photos = try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == "m-first-copy" }))
            XCTAssertEqual(photos.map(\.tripID), [registered ? "t-private" : "t-open"], "registered: \(registered)")
        }
    }

    // MARK: 8. MF-2A: Pre-PS-2 migration preserves Mac shared trips + discoverRole loads ledger

    func testPrePS2MigrationPreservesMacSharedTripsAndDiscoverRoleLoadsLedger() async throws {
        let container = try makeInMemoryContainer()
        let settingsStore = try SyncStateStore(folder: tempDir("mf2a-settings"))
        let prePS2Settings = SyncStateStore.Settings(
            scope: .selectedTrips(["t1", "t2"]), partnerAccountID: partnerAccount,
            role: .owner, zoneOwnerName: ownerAccount, sharingSince: t0
        )
        try settingsStore.saveSettings(prePS2Settings)

        let macController = SharingController(phonePushOnly: false)
        macController.testConfigureAccountSwitchState(
            container: container, accountID: ownerAccount, settingsStore: settingsStore,
            settings: prePS2Settings, ownZoneKey: ownKey
        )

        // (A) iPhone writes first ledger {t1: true, t3: true} without knowing Mac's pre-PS-2 shared trip t2.
        var phoneFirstLedger = OwnerSharingScopeLedger(shareEpoch: OwnerSharingScopeLedger.shareEpoch(from: t0))
        phoneFirstLedger.record(tripID: "t1", shared: true, at: t0)
        phoneFirstLedger.record(tripID: "t3", shared: true, at: t0.addingTimeInterval(10))
        let ctx = ModelContext(container)
        XCTAssertTrue(try CrossDeviceSyncKeys.saveOwnerSharingScope(phoneFirstLedger, in: ctx, updatedAt: t0.addingTimeInterval(10)))
        try ctx.save()

        XCTAssertTrue(macController.reloadOwnerSharingScopeFromStore())
        XCTAssertEqual(macController.sharedTripIDs, ["t1", "t2", "t3"], "Pre-PS-2 Mac shared trip t2 must be preserved alongside iPhone's t3")
        let persistedAfterMerge = try XCTUnwrap(CrossDeviceSyncKeys.loadOwnerSharingScope(in: ModelContext(container)))
        XCTAssertEqual(persistedAfterMerge.entries["t2"]?.shared, true, "Merged ledger must persist t2 back to SwiftData")

        // (B) Explicit remote tombstone {t1: false} still unshares t1 cleanly.
        var tombstoneLedger = persistedAfterMerge
        tombstoneLedger.record(tripID: "t1", shared: false, at: t0.addingTimeInterval(20))
        XCTAssertTrue(try CrossDeviceSyncKeys.saveOwnerSharingScope(tombstoneLedger, in: ctx, updatedAt: t0.addingTimeInterval(20)))
        try ctx.save()
        XCTAssertTrue(macController.reloadOwnerSharingScopeFromStore())
        XCTAssertEqual(macController.sharedTripIDs, ["t2", "t3"], "Explicit shared:false tombstone must unshare t1")

        // (C) Fresh post-stopSharing epoch replaces cleanly without carrying over old-epoch trips.
        var freshEpochLedger = OwnerSharingScopeLedger(shareEpoch: OwnerSharingScopeLedger.shareEpoch(from: t0.addingTimeInterval(600)))
        freshEpochLedger.record(tripID: "t4", shared: true, at: t0.addingTimeInterval(600))
        XCTAssertTrue(try CrossDeviceSyncKeys.saveOwnerSharingScope(freshEpochLedger, in: ctx, updatedAt: t0.addingTimeInterval(600)))
        try ctx.save()
        XCTAssertTrue(macController.reloadOwnerSharingScopeFromStore())
        XCTAssertEqual(macController.sharedTripIDs, ["t4"], "Fresher shareEpoch must replace old-epoch scope cleanly")

        // (D) discoverRole loads an existing ownerSharingScope ledger from SwiftData instead of ignoring it.
        let discoverStore = try SyncStateStore(folder: tempDir("mf2a-discover"))
        let discoverController = SharingController(phonePushOnly: true)
        discoverController.testConfigureAccountSwitchState(
            container: container, accountID: ownerAccount, settingsStore: discoverStore,
            settings: SyncStateStore.Settings(), ownZoneKey: ownKey
        )
        var discoverLedger = OwnerSharingScopeLedger(shareEpoch: OwnerSharingScopeLedger.shareEpoch(from: t0))
        discoverLedger.record(tripID: "t1", shared: false, at: t0.addingTimeInterval(30))
        discoverLedger.record(tripID: "t3", shared: true, at: t0.addingTimeInterval(30))
        XCTAssertTrue(try CrossDeviceSyncKeys.saveOwnerSharingScope(discoverLedger, in: ctx, updatedAt: t0.addingTimeInterval(30)))
        try ctx.save()
        discoverController.testRoleDiscoverySnapshot = { [ownerAccount, partnerAccount, t0] _ in
            ShareRoleDiscovery.Snapshot(
                currentAccountID: ownerAccount,
                privateZones: [
                    ShareRoleDiscovery.PrivateZone(
                        zoneName: SyncStateStore.defaultZoneName,
                        hasShare: true,
                        participants: [ShareRoleDiscovery.Participant(accountID: partnerAccount, isOwner: false, isAccepted: true)],
                        shareCreatedAt: t0,
                        tripIDs: ["t1"]
                    ),
                ]
            )
        }
        try await discoverController.testDiscoverRole(accountID: ownerAccount, store: discoverStore)
        XCTAssertEqual(discoverController.sharedTripIDs, ["t3"], "discoverRole must reload existing ownerSharingScope ledger from SwiftData")
    }

    // MARK: 9. MF-2B: adoptRemoteOwnerSharedTrips rejects partner resurrection & spurious Mac writes

    func testAdoptRemoteOwnerSharedTripsRejectsPartnerResurrectionAndSpuriousMacWrites() async throws {
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let macContainer = try makeInMemoryContainer()
        let ctx = macContainer.mainContext
        let t1 = Trip(id: "t1", name: "Original", startDate: t0, endDate: t0, updatedAt: t0, updatedBy: MomentsAccount.localID)
        let m1 = MediaItem(id: "m1", captureDate: t0, kind: .photo, source: .file, tripID: "t1", updatedAt: t0, updatedBy: MomentsAccount.localID)
        m1.ownerAccountID = MomentsAccount.localID; m1.trip = t1
        ctx.insert(t1); ctx.insert(m1); try ctx.save()

        let macSettingsStore = try SyncStateStore(folder: tempDir("mf2b-settings"))
        let initialSettings = SyncStateStore.Settings(
            scope: .selectedTrips(["t1"]), partnerAccountID: partnerAccount,
            role: .owner, zoneOwnerName: ownerAccount, sharingSince: t0
        )
        try macSettingsStore.saveSettings(initialSettings)

        let macEngine = try CloudSyncEngine.makeForTesting(
            container: macContainer,
            scope: .privateDatabase,
            zones: [
                .init(space: .shared, zoneID: sharedZoneID, stateFolder: tempDir("mf2b-shared")),
                .init(space: .own, zoneID: ownZoneID, stateFolder: tempDir("mf2b-own"), recordNameKey: ownKey),
            ],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: tempDir("mf2b-previews"))
        )
        let macController = SharingController(phonePushOnly: false)
        macController.testConfigureAccountSwitchState(
            container: macContainer, accountID: ownerAccount, settingsStore: macSettingsStore,
            settings: initialSettings, ownZoneKey: ownKey, privateEngine: macEngine
        )
        await macController.testWireConfiguredEngines()

        // Seed t1 into Mac's shared base.
        await macEngine.reconcile(sharingScope: .selectedTrips(["t1"]))
        await macEngine.testPassOverOwnZone(now: t0)
        _ = await macEngine.testSendAndConfirmNextBatch(forZoneID: sharedZoneID, now: t0)

        // (Probe 4B) Ordinary rename of already-shared Trip/t1 must write ZERO ownerSharingScope rows.
        let renameT1 = CKRecord(recordType: "Trip", recordID: CKRecord.ID(recordName: SyncRecordName.make(type: .trip, id: "t1"), zoneID: sharedZoneID))
        renameT1[SyncSchema.idField] = "t1"
        renameT1["name"] = "Renamed"
        renameT1["updatedAt"] = t0.addingTimeInterval(30)
        renameT1["updatedBy"] = ownerAccount
        renameT1[SyncSchema.formatField] = Int64(SyncFormat.current)
        await macEngine.testApplyFetched(modifications: [renameT1])
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(CrossDeviceSyncKeys.loadOwnerSharingScope(in: ModelContext(macContainer)), "Ordinary Trip rename must NOT emit spurious ownerSharingScope write")
        XCTAssertFalse(macController.adoptRemoteOwnerSharedTrips([(id: "t1", updatedAt: t0.addingTimeInterval(40))]))

        // (Probe 4A) Owner Mac unshares t1; partner's concurrent rename with skewed timestamp must NEVER resurrect t1.
        macController.setTrip("t1", shared: false)
        XCTAssertFalse(macController.sharedTripIDs.contains("t1"))
        await macEngine.reconcile(sharingScope: macController.testSettingsSnapshot.scope)
        _ = await macEngine.testSendAndConfirmNextBatch(forZoneID: sharedZoneID, now: t0.addingTimeInterval(50))

        let partnerEdit = CKRecord(recordType: "Trip", recordID: CKRecord.ID(recordName: SyncRecordName.make(type: .trip, id: "t1"), zoneID: sharedZoneID))
        partnerEdit[SyncSchema.idField] = "t1"
        partnerEdit["name"] = "Partner Skewed Rename"
        partnerEdit["updatedAt"] = Date().addingTimeInterval(120)
        partnerEdit["updatedBy"] = partnerAccount
        partnerEdit[SyncSchema.formatField] = Int64(SyncFormat.current)
        await macEngine.testApplyFetched(modifications: [partnerEdit])
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(macController.sharedTripIDs.contains("t1"), "Partner edit with skewed clock MUST NOT resurrect owner-unshared trip t1")

        // (.wholeLibrary) Must never write a partial ledger.
        let wholeContainer = try makeInMemoryContainer()
        let wholeStore = try SyncStateStore(folder: tempDir("mf2b-whole"))
        let wholeSettings = SyncStateStore.Settings(scope: .wholeLibrary, partnerAccountID: partnerAccount, role: .owner, zoneOwnerName: ownerAccount, sharingSince: t0)
        let wholeController = SharingController(phonePushOnly: false)
        wholeController.testConfigureAccountSwitchState(container: wholeContainer, accountID: ownerAccount, settingsStore: wholeStore, settings: wholeSettings, ownZoneKey: ownKey)
        XCTAssertFalse(wholeController.adoptRemoteOwnerSharedTrips([(id: "t-any", updatedAt: t0.addingTimeInterval(60))]))
        XCTAssertNil(CrossDeviceSyncKeys.loadOwnerSharingScope(in: ModelContext(wholeContainer)))
    }

    // MARK: 10. MF-3: phoneShareTrips releases heldBackKeys after Mac unshare while keeping other holds

    func testPhoneShareTripsReleasesHeldBackKeysAfterMacUnshareWhileKeepingOtherHolds() async throws {
        try await shareAgainAfterMacUnshare(finishFetch: true)
    }

    /// The same when the fetch that brought the deletions has not ended.
    func testPhoneShareTripsReleasesWhatAnUnfinishedFetchDropped() async throws {
        try await shareAgainAfterMacUnshare(finishFetch: false)
    }

    private func shareAgainAfterMacUnshare(finishFetch: Bool) async throws {
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let container = try makeInMemoryContainer()
        let previews = SharedPreviewFiles(folder: tempDir("mf3-previews"))
        let ctx = container.mainContext
        for (tid, mid) in [("t1", "m1"), ("t2", "m2")] {
            let trip = Trip(id: tid, name: tid, startDate: t0, endDate: t0, updatedAt: t0, updatedBy: MomentsAccount.localID)
            let photo = MediaItem(id: mid, captureDate: t0, kind: .photo, source: .file, tripID: tid, updatedAt: t0, updatedBy: MomentsAccount.localID)
            photo.sourceRaw = SyncModelCoding.sharedSourceRaw
            photo.ownerAccountID = MomentsAccount.localID
            photo.trip = trip
            ctx.insert(trip); ctx.insert(photo)
        }
        try ctx.save()

        let scopeBox = OSAllocatedUnfairLock<Set<String>>(initialState: ["t1", "t2"])
        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                .init(space: .shared, zoneID: sharedZoneID, stateFolder: tempDir("mf3-shared"), phonePushOnly: true, isOwner: true, ownerSharedTripIDsProvider: { scopeBox.withLock { $0 } }),
                .init(space: .own, zoneID: ownZoneID, stateFolder: tempDir("mf3-own"), phonePushOnly: true, isOwner: true, recordNameKey: ownKey),
            ],
            accounts: accounts,
            previews: previews
        )
        let membership = OSAllocatedUnfairLock<[SyncSpace: Set<SyncRecordKey>]>(initialState: [:])
        await engine.setZoneMembershipHandler { space, keys in membership.withLock { $0[space] = keys } }
        await engine.setExternalZoneHold { space, key in
            membership.withLock { map in map.contains { $0.key != space && $0.value.contains(key) } }
        }

        // Seed t1+m1 and t2+m2 into both .own and .shared bases.
        await engine.phoneSyncPrepare(
            saved: [SyncRecordKey(.trip, "t1"), SyncRecordKey(.mediaItem, "m1"), SyncRecordKey(.trip, "t2"), SyncRecordKey(.mediaItem, "m2")],
            deleted: []
        )
        let ownSeed = await engine.testBuildOutgoingRecords(for: .own, now: t0)
        await engine.testApplyFetched(modifications: ownSeed.saves)
        _ = await engine.phoneShareTrips(["t1", "t2"])
        await engine.testPassOverOwnZone(now: t0)
        let sharedSeed = await engine.testBuildOutgoingRecords(for: .shared, now: t0)
        await engine.testApplyFetched(modifications: sharedSeed.saves)
        await engine.testCompleteFetchPass(forZoneID: sharedZoneID)

        // Mac unshares both t1 and t2: iPhone fetches deletions from .shared while .own holds them -> heldBackKeys populated.
        let sharedDeletions: [(id: CKRecord.ID, type: CKRecord.RecordType)] = sharedSeed.saves.map { ($0.recordID, $0.recordType) }
        await engine.testApplyFetched(modifications: [], deletions: sharedDeletions, finishFetch: finishFetch)
        XCTAssertEqual(Set(try ctx.fetch(FetchDescriptor<Trip>()).map(\.id)), ["t1", "t2"], "Cross-zone hold must preserve both trips locally")

        // Owner explicitly re-shares ONLY t1 from iPhone -> must release t1's holds and queue Trip/t1 + MediaItem/m1.
        scopeBox.withLock { $0 = ["t1"] }
        let requeued = await engine.phoneShareTrips(["t1"])
        XCTAssertTrue(requeued.contains(SyncRecordKey(.trip, "t1")), "phoneShareTrips must release heldBackKeys for explicitly re-shared t1")
        XCTAssertTrue(requeued.contains(SyncRecordKey(.mediaItem, "m1")), "phoneShareTrips must release heldBackKeys for m1")

        // Nothing goes out before the fetch has ended.
        if !finishFetch { await engine.testApplyFetched(modifications: []) }

        // Other held-back trip t2 must remain blocked from phoneCatchUp even if scopeBox included it.
        scopeBox.withLock { $0 = ["t1", "t2"] }
        await engine.testPhoneCatchUp(for: .shared)
        await engine.testPassOverOwnZone(now: t0.addingTimeInterval(30))
        let out = await engine.testBuildOutgoingRecords(for: .shared, now: t0.addingTimeInterval(30))
        let savedIDs = Set(out.saves.compactMap { $0[SyncSchema.idField] as? String })
        XCTAssertTrue(savedIDs.contains("t1"))
        XCTAssertTrue(savedIDs.contains("m1"))
        XCTAssertFalse(savedIDs.contains("t2"), "Other Mac-unshared trip t2 must stay held back from phoneCatchUp")
        XCTAssertFalse(savedIDs.contains("m2"), "Other Mac-unshared photo m2 must stay held back from phoneCatchUp")
    }

    // MARK: 11. MF-4: Own preview upload filters partner/deleted and retries after nil transport or failure

    func testPhoneOwnPreviewUploadFiltersPartnerAndDeletedAndRetriesAfterNilOrFailure() async throws {
        let jpeg = try makeJPEG()
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let container = try makeInMemoryContainer()
        let previews = SharedPreviewFiles(folder: tempDir("mf4-previews"))
        let backend = RecordingOwnPreviewBackend()
        let transport = OwnPreviewTransport(backend: backend, zoneID: ownPreviewsZoneID, nameKey: ownKey, previews: previews)

        let ctx = container.mainContext
        let partnerPhoto = MediaItem(id: "m-partner", captureDate: t0, kind: .photo, source: .file, tripID: nil, updatedAt: t0, updatedBy: partnerAccount)
        partnerPhoto.sourceRaw = SyncModelCoding.sharedSourceRaw
        partnerPhoto.ownerAccountID = partnerAccount
        let deletedOwn = MediaItem(id: "m-deleted", captureDate: t0, kind: .photo, source: .file, tripID: nil, updatedAt: t0, updatedBy: MomentsAccount.localID)
        deletedOwn.ownerAccountID = MomentsAccount.localID
        deletedOwn.deletedAt = t0
        let ownPhoto = MediaItem(id: "m-own", captureDate: t0, kind: .photo, source: .file, tripID: nil, updatedAt: t0, updatedBy: MomentsAccount.localID)
        ownPhoto.ownerAccountID = MomentsAccount.localID
        let retryPhoto = MediaItem(id: "m-retry", captureDate: t0, kind: .photo, source: .file, tripID: nil, updatedAt: t0, updatedBy: MomentsAccount.localID)
        let replacedPhoto = MediaItem(id: "m-replaced", captureDate: t0, kind: .photo, source: .file, tripID: nil, updatedAt: t0, updatedBy: MomentsAccount.localID)
        retryPhoto.ownerAccountID = MomentsAccount.localID
        replacedPhoto.ownerAccountID = MomentsAccount.localID
        ctx.insert(partnerPhoto); ctx.insert(deletedOwn); ctx.insert(ownPhoto); ctx.insert(retryPhoto); ctx.insert(replacedPhoto)
        try ctx.save()
        for id in ["m-partner", "m-deleted", "m-own", "m-retry", "m-replaced"] { _ = try previews.write(jpeg, mediaID: id) }

        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [.init(space: .own, zoneID: ownZoneID, stateFolder: tempDir("mf4-own"), phonePushOnly: true, isOwner: true, recordNameKey: ownKey)],
            accounts: accounts,
            previews: previews
        )
        let settingsStore = try SyncStateStore(folder: tempDir("mf4-settings"))
        let settings = SyncStateStore.Settings(scope: .selectedTrips([]), partnerAccountID: partnerAccount, role: .owner, zoneOwnerName: ownerAccount, sharingSince: t0)
        let controller = SharingController(phonePushOnly: true)
        controller.testConfigureAccountSwitchState(
            container: container, accountID: ownerAccount, settingsStore: settingsStore,
            settings: settings, ownZoneKey: ownKey, ownPreviewTransport: transport, privateEngine: engine
        )

        // (Probe 5A) Partner and deleted media keys must NEVER upload to moments-own-previews.
        controller.notePhoneSave(saved: [SyncRecordKey(.mediaItem, "m-partner"), SyncRecordKey(.mediaItem, "m-deleted")], deleted: [])
        _ = controller.scheduleSync(after: 0)
        await controller.testWaitForPendingSync()
        let statsA = await backend.stats()
        XCTAssertTrue(statsA.savedNames.isEmpty, "Partner and deleted photos must NEVER upload to moments-own-previews: \(statsA.savedNames)")

        // (Probe 5B-1) Own photo saved while ownPreviewTransport == nil must survive and upload once transport attaches.
        controller.testSetOwnPreviewTransport(nil)
        controller.notePhoneSave(saved: [SyncRecordKey(.mediaItem, "m-own")], deleted: [])
        _ = controller.scheduleSync(after: 0)
        await controller.testWaitForPendingSync()
        let statsNil = await backend.stats()
        XCTAssertTrue(statsNil.savedNames.isEmpty)

        controller.testSetOwnPreviewTransport(transport)
        _ = controller.scheduleSync(after: 0)
        await controller.testWaitForPendingSync()
        let statsAttached = await backend.stats()
        XCTAssertTrue(statsAttached.savedNames.contains(OwnPreviewTransport.recordName(mediaID: "m-own", key: ownKey)), "Pending own preview must upload once transport attaches")

        // (Probe 5B-2) Failed/offline upload must re-queue and succeed on next sync when online.
        await backend.setFailModify(true)
        controller.notePhoneSave(saved: [SyncRecordKey(.mediaItem, "m-retry")], deleted: [])
        _ = controller.scheduleSync(after: 0)
        await controller.testWaitForPendingSync()
        let statsOffline = await backend.stats()
        XCTAssertFalse(statsOffline.savedNames.contains(OwnPreviewTransport.recordName(mediaID: "m-retry", key: ownKey)))

        await backend.setFailModify(false)
        _ = controller.scheduleSync(after: 0)
        await controller.testWaitForPendingSync()
        let statsOnline = await backend.stats()
        XCTAssertTrue(statsOnline.savedNames.contains(OwnPreviewTransport.recordName(mediaID: "m-retry", key: ownKey)), "Failed own preview upload must re-queue and upload when back online")

        // A pass that took the photo is replaced by another one right away.
        controller.notePhoneSave(saved: [SyncRecordKey(.mediaItem, "m-replaced")], deleted: [])
        _ = controller.scheduleSync(after: 0)
        for _ in 0..<1_000 where !controller.testPendingPhoneSavedKeys.isEmpty { await Task.yield() }
        XCTAssertTrue(controller.testPendingPhoneSavedKeys.isEmpty)
        _ = controller.scheduleSync(after: 0)
        await controller.testWaitForPendingSync()
        let statsReplaced = await backend.stats()
        XCTAssertTrue(statsReplaced.savedNames.contains(OwnPreviewTransport.recordName(mediaID: "m-replaced", key: ownKey)), "the pass that replaces another one sends its previews too")
    }

    // MARK: 12. MF-5A: ownerSharingScope .serverRecordChanged conflict notifies controller post-save

    func testOwnerSharingScopeConflictNotifiesControllerPostSave() async throws {
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let macContainer = try makeInMemoryContainer()
        let macSettingsStore = try SyncStateStore(folder: tempDir("mf5a-settings"))
        let initialSettings = SyncStateStore.Settings(
            scope: .selectedTrips(["t1"]), partnerAccountID: partnerAccount,
            role: .owner, zoneOwnerName: ownerAccount, sharingSince: t0
        )
        try macSettingsStore.saveSettings(initialSettings)

        let macEngine = try CloudSyncEngine.makeForTesting(
            container: macContainer,
            scope: .privateDatabase,
            zones: [.init(space: .own, zoneID: ownZoneID, stateFolder: tempDir("mf5a-own"), recordNameKey: ownKey)],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: tempDir("mf5a-previews"))
        )
        let macController = SharingController(phonePushOnly: false)
        macController.testConfigureAccountSwitchState(
            container: macContainer, accountID: ownerAccount, settingsStore: macSettingsStore,
            settings: initialSettings, ownZoneKey: ownKey, privateEngine: macEngine
        )
        await macController.testWireConfiguredEngines()

        // Mac locally shares t2 and queues ownerSharingScope save to .own.
        macController.recordOwnerSharingScope(tripIDs: ["t2"], shared: true, now: t0.addingTimeInterval(10))
        // Nothing observes saves here (`observeSaves`), and a pass the
        // controller began itself may have read the library before this one.
        await macEngine.reconcile(sharingScope: nil, localChanges: .unknown)
        let pendingOut = await macEngine.testBuildOutgoingRecords(for: .own, now: t0.addingTimeInterval(15))
        let pendingScope = try XCTUnwrap(pendingOut.saves.first { $0.encryptedValues[SyncSchema.idField] as? String == CrossDeviceSyncKeys.ownerSharingScopeRecordID })

        // Server concurrently holds iPhone's ledger {t1: true, t3: true} -> .serverRecordChanged conflict.
        var phoneLedger = OwnerSharingScopeLedger(shareEpoch: OwnerSharingScopeLedger.shareEpoch(from: t0))
        phoneLedger.record(tripID: "t1", shared: true, at: t0)
        phoneLedger.record(tripID: "t3", shared: true, at: t0.addingTimeInterval(20))
        var serverSyncRec = accounts.toWire(SyncModelCoding.syncedDecisionRecord(
            key: CrossDeviceSyncKeys.ownerSharingScopeKey,
            payload: try XCTUnwrap(CrossDeviceSyncKeys.encodeOwnerSharingScope(phoneLedger)),
            updatedAt: t0.addingTimeInterval(20)
        ))
        serverSyncRec.fields[SyncSchema.idField] = .string(CrossDeviceSyncKeys.ownerSharingScopeRecordID)
        serverSyncRec.fields[SyncSchema.formatField] = .int(SyncFormat.current)
        let serverCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: serverSyncRec, space: .own, recordName: pendingScope.recordID.recordName,
            zoneID: ownZoneID, systemFields: nil, currentAccountID: ownerAccount, assetFileByField: { _, _ in nil }
        ))

        let result = await macEngine.testSimulateServerRecordConflict(serverRecord: serverCK, for: .own, now: t0.addingTimeInterval(25))
        XCTAssertNotNil(result)

        for _ in 0..<50 {
            if macController.sharedTripIDs == ["t1", "t2", "t3"] { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(macController.sharedTripIDs, ["t1", "t2", "t3"], "Conflict merge on ownerSharingScope must invoke post-save reload on controller")
    }

    // MARK: 13. MF-5B: Fresh-launch sharedSlot phoneCatchUp waits until initial fetch completes

    func testFreshLaunchSharedSlotCatchUpWaitsUntilInitialFetchCompletes() async throws {
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let container = try makeInMemoryContainer()
        let previews = SharedPreviewFiles(folder: tempDir("mf5b-previews"))
        let ctx = container.mainContext

        // Fresh owner iPhone already has t1 + m1 (synced on server) plus m2 (created offline on phone)
        // before moments-shared completes its initial fetch.
        let t1 = Trip(id: "t1", name: "Already Shared", startDate: t0, endDate: t0, updatedAt: t0, updatedBy: MomentsAccount.localID)
        let m1 = MediaItem(id: "m1", captureDate: t0, kind: .photo, source: .file, tripID: "t1", updatedAt: t0, updatedBy: MomentsAccount.localID)
        m1.sourceRaw = SyncModelCoding.sharedSourceRaw
        m1.ownerAccountID = MomentsAccount.localID
        m1.trip = t1
        let m2 = MediaItem(id: "m2", captureDate: t0.addingTimeInterval(20), kind: .photo, source: .file, tripID: "t1", updatedAt: t0.addingTimeInterval(20), updatedBy: MomentsAccount.localID)
        m2.sourceRaw = SyncModelCoding.sharedSourceRaw
        m2.ownerAccountID = MomentsAccount.localID
        m2.trip = t1
        ctx.insert(t1); ctx.insert(m1); ctx.insert(m2); try ctx.save()

        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                .init(space: .shared, zoneID: sharedZoneID, stateFolder: tempDir("mf5b-shared"), phonePushOnly: true, isOwner: true, ownerSharedTripIDsProvider: { ["t1"] }),
                .init(space: .own, zoneID: ownZoneID, stateFolder: tempDir("mf5b-own"), phonePushOnly: true, isOwner: true, recordNameKey: ownKey),
            ],
            accounts: accounts,
            previews: previews
        )
        let statusBefore = await engine.testStatus(for: .shared)
        XCTAssertEqual(statusBefore?.isInitialFetch, true)

        // While sharedSlot is in initial fetch, phoneSyncPrepare / phoneCatchUp must NOT enqueue already-shared Trip/MediaItem.
        await engine.phoneSyncPrepare(saved: [], deleted: [])
        await engine.testPhoneCatchUp(for: .shared)
        let duringInitialFetch = await engine.testBuildOutgoingRecords(for: .shared, now: t0)
        let queuedDuringInitialFetch = await engine.testPendingKeys(for: sharedZoneID)
        XCTAssertTrue(queuedDuringInitialFetch.saves.isEmpty, "not even queued: a photo would only wait for the own zone")
        XCTAssertTrue(duringInitialFetch.saves.isEmpty, "Fresh-launch sharedSlot catchUp must NOT enqueue already-shared Trip/MediaItem during isInitialFetch")

        // Simulate moments-shared fetching its bases (t1, m1) and completing initial fetch.
        var t1Wire = accounts.toWire(SyncModelCoding.record(t1))
        t1Wire.fields[SyncSchema.idField] = .string("t1")
        t1Wire.fields[SyncSchema.formatField] = .int(SyncFormat.current)
        var m1Wire = accounts.toWire(SyncModelCoding.record(m1))
        m1Wire.fields[SyncSchema.idField] = .string("m1")
        m1Wire.fields[SyncSchema.formatField] = .int(SyncFormat.current)
        let t1CK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: t1Wire, space: .shared, recordName: SyncRecordName.make(type: .trip, id: "t1"),
            zoneID: sharedZoneID, systemFields: nil, currentAccountID: ownerAccount, assetFileByField: { _, _ in nil }
        ))
        let m1CK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: m1Wire, space: .shared, recordName: SyncRecordName.make(type: .mediaItem, id: "m1"),
            zoneID: sharedZoneID, systemFields: nil, currentAccountID: ownerAccount, assetFileByField: { _, _ in nil }
        ))
        await engine.testApplyFetched(modifications: [t1CK, m1CK], finishFetch: false)
        await engine.testCompleteFetchPass(forZoneID: sharedZoneID)
        await engine.testCompleteFetchPass(forZoneID: ownZoneID)

        // Post-initial-fetch launch catchUp pushes ONLY genuinely new m2 and emits ZERO spurious saves for t1/m1.
        await engine.phoneSyncPrepare(saved: [], deleted: [])
        await engine.testPassOverOwnZone(now: t0.addingTimeInterval(25))
        let newPhotoOut = await engine.testBuildOutgoingRecords(for: .shared, now: t0.addingTimeInterval(25))
        let savedIDs = Set(newPhotoOut.saves.compactMap { $0[SyncSchema.idField] as? String })
        XCTAssertEqual(savedIDs, ["m2"], "Post-initial-fetch catchUp must push only genuinely new own photo m2 and zero already-shared bases")
    }
    func testReplacementShareCannotCatchUpExtensionDailyPosts() async throws {
        for scenario in ["local", "missing-slot", "recreated", "last-check", "between-items", "delivered"] {
            let root = tempDir("extension-\(scenario)")
            guard root.resolvingSymlinksInPath().deletingLastPathComponent().path ==
                    FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path else {
                throw CocoaError(.fileWriteNoPermission)
            }
            let container = try makeInMemoryContainer()
            let previews = SharedPreviewFiles(folder: root.appending(path: "previews"))
            let inbox = ShareExtensionInbox(rootURL: root.appending(path: "inbox"))
            let store = try SyncStateStore(folder: root.appending(path: "settings"))
            let controller = SharingController(phonePushOnly: true)
            controller.testDailyCirclesEnabled = true
            func engine(_ label: String, partner: String, for session: SharingController) throws -> CloudSyncEngine {
                try CloudSyncEngine.makeForTesting(
                    container: container, scope: .privateDatabase,
                    zones: [.init(space: .shared, zoneID: sharedZoneID, stateFolder: root.appending(path: label),
                                  phonePushOnly: true, isOwner: true, inboxGate: session.inboxGate)],
                    accounts: .init(currentAccountID: ownerAccount, partnerAccountID: partner),
                    previews: previews, dailyCirclesEnabled: { true }
                )
            }
            let old = ["last-check", "between-items", "delivered"].contains(scenario)
                ? try engine("old", partner: partnerAccount, for: controller) : nil
            let settings = SyncStateStore.Settings(partnerAccountID: partnerAccount, role: .owner,
                                                   zoneOwnerName: ownerAccount, sharingSince: t0)
            controller.testConfigureAccountSwitchState(
                container: container, accountID: ownerAccount, settingsStore: store,
                settings: scenario == "local" ? .init() : settings, ownZoneKey: ownKey, privateEngine: old
            )
            controller.testInboxLookup = { [ownerAccount, partnerAccount, t0] in (ownerAccount, partnerAccount, t0) }
            await controller.verifyInboxShare()
            if scenario != "local" { XCTAssertNotNil(controller.inboxShareGeneration) }
            let identity = ShareExtensionIdentity(library: "synthetic", share: controller.inboxShareGeneration ?? "local")
            let count = scenario == "between-items" ? 2 : 1
            let batch = try inbox.queue.stageBatch(
                identity: identity, destination: .dailyCouple, memoryText: "Previous remark",
                images: Array(repeating: .init(jpegData: try makeJPEG()), count: count)
            )
            var checks = 0
            _ = await inbox.drain(currentIdentity: {
                checks += 1
                if (scenario == "last-check" && checks == 4) || (scenario == "between-items" && checks == 5) {
                    controller.invalidateInboxVerification()
                    return nil
                }
                return identity
            }, container: container, previews: previews, sharing: controller,
               authorDisplayName: "Synthetic", dailyCirclesEnabled: true)
            XCTAssertEqual(inbox.queue.pendingBatches().count, scenario == "delivered" ? 0 : 1, scenario)
            if let old {
                let pending = await old.testPendingKeys(for: sharedZoneID)
                if scenario == "last-check" { XCTAssertTrue(pending.saves.isEmpty) }
                if scenario == "between-items" { XCTAssertEqual(pending.saves.count, 1) }
                if scenario != "delivered" {
                    let blocked = await old.testBuildOutgoingRecords(for: .shared)
                    XCTAssertTrue(blocked.saves.isEmpty)
                    await controller.verifyInboxShare()
                    let retry = await inbox.drain(
                        currentIdentity: { .init(library: "synthetic", share: controller.inboxShareGeneration) },
                        container: container, previews: previews, sharing: controller,
                        authorDisplayName: "Synthetic", dailyCirclesEnabled: true
                    )
                    XCTAssertEqual(retry.skippedDuplicates, count)
                    XCTAssertTrue(inbox.queue.pendingBatches().isEmpty)
                }
                let outgoing = await old.testBuildOutgoingRecords(for: .shared)
                XCTAssertEqual(outgoing.saves.filter { $0["remarkText"] as? String == "Previous remark" }.count, count)
                XCTAssertEqual(outgoing.saves.filter { $0["preview"] is CKAsset }.count, count)
                // The share change reaches the engine before its main-actor callback.
                let share = CKShare(recordZoneID: sharedZoneID)
                await old.testApplyFetched(modifications: [share], finishFetch: false)
                XCTAssertNil(controller.inboxShareGeneration)
                let paused = await old.testBuildOutgoingRecords(for: .shared)
                XCTAssertTrue(paused.saves.isEmpty)
                await controller.verifyInboxShare()
                let sent = await old.testSendAndConfirmNextBatch(for: .shared)
                XCTAssertEqual(sent.count, count)
                let duplicate = await old.testSendAndConfirmNextBatch(for: .shared)
                XCTAssertTrue(duplicate.isEmpty)
            } else {
                XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<DailyMoment>()), 0)
            }
            if scenario != "local" { await controller.testForgetSyncing(removingReceived: false) }
            let partner = scenario == "missing-slot" ? "replacement" : partnerAccount
            let replacement = SharingController(phonePushOnly: true)
            let fresh = try engine("fresh", partner: partner, for: replacement)
            replacement.testConfigureAccountSwitchState(
                container: container, accountID: ownerAccount, settingsStore: store,
                settings: .init(partnerAccountID: partner, role: .owner, zoneOwnerName: ownerAccount,
                                sharingSince: t0.addingTimeInterval(0.25)), ownZoneKey: ownKey, privateEngine: fresh
            )
            replacement.testInboxLookup = { [ownerAccount, t0] in (ownerAccount, partner, t0.addingTimeInterval(0.25)) }
            await replacement.verifyInboxShare()
            XCTAssertNotNil(replacement.inboxShareGeneration)
            await fresh.testCompleteFetchPass(forZoneID: sharedZoneID)
            await fresh.testPhoneCatchUp(for: .shared)
            let records = await fresh.testBuildOutgoingRecords(for: .shared)
            XCTAssertFalse(records.saves.contains { $0["remarkText"] as? String == "Previous remark" }, scenario)
            XCTAssertFalse(records.saves.contains { $0["preview"] is CKAsset }, scenario)
            XCTAssertFalse(records.saves.contains { $0[SyncSchema.idField] as? String == batch.deterministicItemID(at: 0) }, scenario)
        }
    }

    func testCachedRoleCannotDrainDuringEngineStartup() async throws {
        for role in [SyncStateStore.Role.participant, .owner] {
            let root = tempDir("cached-role")
            guard root.resolvingSymlinksInPath().deletingLastPathComponent().path ==
                    FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path else {
                throw CocoaError(.fileWriteNoPermission)
            }
            let container = try makeInMemoryContainer()
            let store = try SyncStateStore(folder: SyncStateStore.accountFolder(root: root, accountID: ownerAccount))
            let settings = SyncStateStore.Settings(partnerAccountID: partnerAccount, role: role,
                zoneOwnerName: role == .owner ? ownerAccount : partnerAccount, sharingSince: t0)
            try store.saveSettings(settings)
            let inbox = ShareExtensionInbox(rootURL: root.appending(path: "inbox"))
            let previous = SharingController(phonePushOnly: true)
            previous.testConfigureAccountSwitchState(container: container, accountID: ownerAccount,
                                                     settingsStore: store, settings: settings, ownZoneKey: ownKey)
            previous.testInboxLookup = { [ownerAccount, partnerAccount, t0] in (ownerAccount, partnerAccount, t0) }
            await previous.verifyInboxShare()
            XCTAssertNotNil(previous.inboxShareGeneration)
            let identity = ShareExtensionIdentity(library: "synthetic", share: previous.inboxShareGeneration)
            try inbox.queue.stageBatch(identity: identity, destination: .dailyCouple, memoryText: "Cached",
                                       images: [.init(jpegData: try makeJPEG())])
            let reopened = SharingController(phonePushOnly: true)
            reopened.testFetchOwnerShareOverride = { _ in throw CKError(.networkUnavailable) }
            var started = false
            reopened.testOnRebuildEngines = { _ in
                started = true
                let result = await inbox.drain(currentIdentity: {
                    .init(library: "synthetic", share: reopened.inboxShareGeneration)
                }, container: container, previews: .init(folder: root.appending(path: "previews")),
                   sharing: reopened, authorDisplayName: "Synthetic", dailyCirclesEnabled: true)
                XCTAssertEqual(result.importedImages, 0)
                XCTAssertEqual(inbox.queue.pendingBatches().count, 1)
                XCTAssertNil(reopened.inboxShareGeneration)
            }
            await reopened.testApplyAccountAnswer(.signedIn(ownerAccount), root: root)
            XCTAssertTrue(started)
            reopened.testInboxLookup = { throw CKError(.networkUnavailable) }
            await reopened.verifyInboxShare()
            XCTAssertNil(reopened.inboxShareGeneration)
            reopened.testInboxLookup = { [ownerAccount, partnerAccount, t0] in
                (ownerAccount, partnerAccount, t0.addingTimeInterval(0.25))
            }
            await reopened.verifyInboxShare()
            XCTAssertNil(reopened.inboxShareGeneration)
            var sends = 0
            let result = await inbox.drain(currentIdentity: {
                .init(library: "synthetic", share: reopened.inboxShareGeneration)
            }, container: container, previews: .init(folder: root.appending(path: "previews")),
               sharing: reopened, authorDisplayName: "Synthetic", dailyCirclesEnabled: true,
               enqueueDailyMoments: { ids, _ in sends += ids.count })
            XCTAssertEqual(result.importedImages, 0)
            XCTAssertEqual(sends, 0)
            XCTAssertEqual(inbox.queue.pendingBatches().count, 1)
        }
    }
}

extension PhoneShareEngineTests {
    private func inboxTestRoot() throws -> URL {
        let root = tempDir("inbox-resume")
        guard root.resolvingSymlinksInPath().deletingLastPathComponent().path ==
                FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path else {
            throw CocoaError(.fileWriteNoPermission)
        }
        return root
    }

    private func openInboxSession(at root: URL, inbox: ShareExtensionInbox) async throws -> PhoneSession {
        let name = "InboxResume-" + UUID().uuidString
        let defaults = try XCTUnwrap(temporaryDefaults(name))
        let session = try await PhoneSession.openOwn(
            library: PhoneLibrary(folder: root.appending(path: "library")), defaults: defaults,
            lookUp: { .signedIn("synthetic") }, shareInbox: inbox,
            sharePreviews: SharedPreviewFiles(folder: root.appending(path: "previews"))
        )
        for _ in 0..<100 where session.isAsking { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(session.canDrainShareInbox)
        await session.drainShareInbox()
        return session
    }

    func testLocalChapterResumesWhenAccountCheckFinishesWithoutReactivation() async throws {
        let root = try inboxTestRoot()
        let inbox = ShareExtensionInbox(rootURL: root.appending(path: "inbox"))
        let session = try await openInboxSession(at: root, inbox: inbox)
        let controller = try XCTUnwrap(session.sharing)
        let store = try SyncStateStore(folder: root.appending(path: "sync"))
        let trip = Trip(id: "local", name: "Synthetic", startDate: t0, endDate: t0, updatedAt: t0)
        session.container.mainContext.insert(trip)
        try session.container.mainContext.save()
        let identity = try XCTUnwrap(inbox.queue.readContextSnapshot()?.identity)
        XCTAssertEqual(identity.share, "local")
        controller.testConfigureLifecycleState(container: session.container, settingsStore: store, settings: .init(), phase: .checking)
        try inbox.queue.stageBatch(
            identity: identity, destination: .chapter(id: trip.id, name: trip.name),
            memoryText: "Local note", images: [.init(jpegData: try makeJPEG())]
        )
        await session.drainShareInbox()
        XCTAssertEqual(inbox.queue.pendingBatches().count, 1)
        controller.testConfigureLifecycleState(container: session.container, settingsStore: store, settings: .init(), phase: .notShared)
        for _ in 0..<100 where !inbox.queue.pendingBatches().isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(inbox.queue.pendingBatches().isEmpty)
        XCTAssertEqual(try ModelContext(session.container).fetch(FetchDescriptor<MediaItem>()).map(\.tripID), [trip.id])
    }

    func testLeaveFlushRechecksRecipientAndSendsOnlyToTheOriginalShare() async throws {
        try await exercisePendingPost(.leave)
        try await exercisePendingPost(.switchDuringLeave)
    }

    func testVerifiedPostResumesAfterManifestRemovalExactlyOnce() async throws {
        try await exercisePendingPost(.resume)
    }

    private enum PendingScenario { case leave, switchDuringLeave, resume }

    private func exercisePendingPost(_ scenario: PendingScenario) async throws {
        let root = try inboxTestRoot()
        let inbox = ShareExtensionInbox(rootURL: root.appending(path: "inbox"))
        let session = try await openInboxSession(at: root, inbox: inbox)
        let controller = try XCTUnwrap(session.sharing)
        let store = try SyncStateStore(folder: root.appending(path: "settings"))
        let previews = SharedPreviewFiles(folder: root.appending(path: "previews"))
        let zone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: partnerAccount)
        controller.testDailyCirclesEnabled = true
        let engine = try CloudSyncEngine.makeForTesting(
            container: session.container, scope: .sharedDatabase,
            zones: [.init(space: .shared, zoneID: zone, stateFolder: root.appending(path: "zone"),
                          phonePushOnly: true, isPartner: true, inboxGate: controller.inboxGate)],
            accounts: .init(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            previews: previews, dailyCirclesEnabled: { true }
        )
        let settings = SyncStateStore.Settings(partnerAccountID: partnerAccount, role: .participant,
                                                zoneOwnerName: partnerAccount, sharingSince: t0)
        controller.testConfigureAccountSwitchState(
            container: session.container, accountID: ownerAccount, settingsStore: store,
            settings: settings, ownZoneKey: ownKey, sharedEngine: engine
        )
        let answer = (ownerAccount, partnerAccount, t0)
        controller.testInboxLookup = { answer }
        await controller.verifyInboxShare()
        let identity = try XCTUnwrap(inbox.queue.readContextSnapshot()?.identity)
        XCTAssertEqual(identity.share, controller.inboxShareGeneration)
        await Task.yield()
        let batch = try inbox.queue.stageBatch(
            identity: identity, destination: .dailyCouple, memoryText: "Synthetic post",
            images: [.init(jpegData: try makeJPEG())]
        )
        await inbox.drain(currentIdentity: { identity }, container: session.container, previews: previews,
                          sharing: controller, authorDisplayName: "Synthetic", dailyCirclesEnabled: true)
        await controller.testWaitForPendingSync()
        XCTAssertTrue(inbox.queue.pendingBatches().isEmpty)
        if scenario == .resume { controller.invalidateInboxVerification() }
        let backend = InboxBackend()
        await engine.testAttachFakeSyncBackend(backend)
        await engine.start()
        await engine.testCompleteFetchPass(forZoneID: zone)
        if scenario == .resume {
            _ = await engine.syncNow()
            XCTAssertTrue(backend.saved.isEmpty)
            XCTAssertTrue(backend.pendingRecordSaves.isEmpty)
            await controller.verifyInboxShare()
            for _ in 0..<100 where backend.saved.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(backend.saved.count, 1, "No manual send or fetch should be needed")
            await controller.verifyInboxShare()
            await controller.testWaitForPendingSync()
        } else {
            let before = await engine.testBuildOutgoingRecords(for: .shared)
            XCTAssertEqual(before.saves.count, 1)
            var verifiedWhileLeaving = false
            controller.testInboxLookup = { [weak controller] in
                if let controller, controller.isExiting {
                    verifiedWhileLeaving = true
                    XCTAssertNil(controller.inboxShareGeneration)
                    XCTAssertFalse(session.canDrainShareInbox)
                    if scenario == .switchDuringLeave {
                        // A replacement with the same partner arrives before
                        // the original lookup returns its stale answer.
                        var replacement = settings
                        replacement.sharingSince = answer.2.addingTimeInterval(1)
                        controller.testConfigureLifecycleState(
                            container: session.container, settingsStore: store,
                            settings: replacement, phase: .shared(isOwner: false)
                        )
                    }
                }
                return answer
            }
            await controller.leave(sendingFirst: true)
            XCTAssertTrue(verifiedWhileLeaving)
            controller.testInboxLookup = nil
        }
        let pending = await engine.testPendingKeys(for: zone)
        if scenario == .switchDuringLeave {
            XCTAssertTrue(backend.saved.isEmpty)
            XCTAssertEqual(pending.saves.count, 1)
        } else {
            XCTAssertEqual(backend.saved.map { $0[SyncSchema.idField] as? String }, [batch.deterministicItemID(at: 0)])
            XCTAssertTrue(backend.saved.first?["preview"] is CKAsset)
            XCTAssertTrue(pending.saves.isEmpty)
        }
        await engine.stop()
    }
}

/// A single existing shared zone, no remote records or account access.
private final class InboxBackend: TestFakeCloudSyncBackend, Sendable {
    private let registrations = OSAllocatedUnfairLock(initialState: Set<CKRecord.ID>())
    private let deliveries = OSAllocatedUnfairLock(initialState: [CKRecord]())
    var saved: [CKRecord] { deliveries.withLock { $0 } }
    var pendingZoneSaves: [CKRecordZone.ID] { [] }
    var pendingRecordDeletes: [CKRecord.ID] { [] }
    var pendingRecordSaves: [CKRecord.ID] { registrations.withLock { Array($0) } }
    func addPendingZoneSave(_ zoneID: CKRecordZone.ID) { XCTFail("Participant cannot create a zone") }
    func removePendingZoneSaves(for zoneID: CKRecordZone.ID) {}
    func addPendingRecordChanges(saves: [CKRecord.ID], deletes: [CKRecord.ID]) {
        XCTAssertTrue(deletes.isEmpty)
        registrations.withLock { $0.formUnion(saves) }
    }
    func removePendingRecordChanges(for zoneID: CKRecordZone.ID) {
        registrations.withLock { $0 = $0.filter { $0.zoneID != zoneID } }
    }
    func removePendingRecordChanges(_ ids: [CKRecord.ID]) { registrations.withLock { $0.subtract(ids) } }
    func directReadPage(zoneID: CKRecordZone.ID, desiredKeys: [CKRecord.FieldKey]?) async throws
        -> (modifications: [CKRecord], presentIDs: [CKRecord.ID]) { ([], []) }
    func fetchRecords(ids: [CKRecord.ID]) async throws -> [CKRecord.ID: Result<CKRecord, Error>] { [:] }
    func saveZones(_ zoneIDs: [CKRecordZone.ID]) async -> (saved: [CKRecordZone.ID], failed: [(CKRecordZone.ID, CKError)]) {
        ([], [])
    }
    func modifyRecords(saving: [CKRecord], deleting: [CKRecord.ID]) async -> (
        saved: [CKRecord], failedSaves: [(CKRecord, CKError)], deleted: [CKRecord.ID], failedDeletes: [(CKRecord.ID, CKError)]
    ) {
        deliveries.withLock { $0.append(contentsOf: saving) }
        return (saving, [], [], [])
    }
}
