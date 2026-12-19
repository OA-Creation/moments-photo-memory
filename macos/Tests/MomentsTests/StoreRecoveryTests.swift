import CloudKit
import MomentsCore
import os
import SwiftData
import XCTest
@testable import Moments

/// Temp directories only: these tests never touch the user's store.
@MainActor
final class StoreRecoveryTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        let temp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let candidate = temp.appending(path: "moments-recovery-\(UUID().uuidString)", directoryHint: .isDirectory)
        guard candidate.resolvingSymlinksInPath().deletingLastPathComponent().path == temp.path else {
            throw CocoaError(.fileWriteNoPermission)
        }
        folder = candidate
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    func testCorruptLibraryRestartsWithoutDeletingUnchangedOwnZone() throws {
        let url = folder.appending(path: "Moments.store")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: folder.lastPathComponent))
        defer { defaults.removePersistentDomain(forName: folder.lastPathComponent) }
        let accounts = SyncAccountMap(currentAccountID: "_owner", partnerAccountID: "_partner")
        let account = SyncStateStore.accountFolder(root: folder.appending(path: "Sync"), accountID: "_owner")
        let own = SyncStateStore.engineFolder(accountFolder: account, space: .own)
        let shared = SyncStateStore.engineFolder(accountFolder: account, role: .owner)
        let settings = SyncStateStore.Settings(scope: .selectedTrips(["one"]), partnerAccountID: "_partner", role: .owner)
        let server = ["one", "two"].map { id in
            SyncRecord(type: .trip, id: id, fields: ["name": .string(id), "updatedBy": .string("_owner")])
        }
        do {
            try SyncStateStore(folder: account).saveSettings(settings)
            try SyncStateStore(folder: shared).saveEngineState(Data([1]), for: .privateDatabase)
            let state = try SyncStateStore(folder: own)
            for record in server {
                state.setBase(record, recordName: record.id, systemFields: nil, recordChangeTag: "unchanged")
            }
            try state.flushBases()
            try state.saveEngineState(Data([1]), for: .privateDatabase)
        }
        try Data("synthetic corrupt store".utf8).write(to: url)
        XCTAssertNotNil(try MomentsPersistence.openWithRecovery(url: url, notices: defaults).recovery)
        let sharedState = try SyncStateStore(folder: shared)
        XCTAssertNil(sharedState.engineState(for: .privateDatabase))
        XCTAssertTrue(sharedState.isCatchingUpAfterRestore)

        // An unchanged zone returns no delta for the old cursor. Without one,
        // deliver the full listing in two pages with a relaunch in between.
        for page in server.indices {
            let container = try MomentsPersistence.openWithRecovery(url: url, notices: defaults).container
            let local = SwiftDataSyncStore(context: container.mainContext, accounts: accounts, orphans: SyncOrphanLinks(file: nil))
            let state = try SyncStateStore(folder: own)
            let sync = SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, space: .own, local: local)
            XCTAssertEqual(state.loadAccountSettings(), settings)
            let cursor = state.engineState(for: .privateDatabase)
            XCTAssertEqual(cursor, page == 0 ? nil : Data([2]))
            let resumed = cursor == Data([1])
            if page == 0 { XCTAssertTrue(state.allBaseKeys().isEmpty) }
            sync.zoneIsComplete = resumed || page == server.count - 1
            if !resumed {
                let record = server[page]
                sync.fetched(record, recordName: record.id, systemFields: nil, recordChangeTag: "unchanged")
                try local.save()
            }
            let records = try local.allRecords()
            let keys = Set(records.map(\.key))
            _ = try sync.finishCatchingUpAfterRestore(localRecords: records, sharedKeys: keys, saveLibrary: local.save)
            sync.updateSharedKeys(keys)
            sync.reconcile(localRecords: records)
            XCTAssertEqual(sync.outgoingBatch(deletesOnly: true), [])
            XCTAssertEqual(state.isCatchingUpAfterRestore, page == 0)
            try sync.flush(force: true)
            if !resumed { try state.saveEngineState(Data([2]), for: .privateDatabase) }
        }
        let reopened = try MomentsPersistence.openWithRecovery(url: url, notices: defaults).container
        XCTAssertEqual(try reopened.mainContext.fetch(FetchDescriptor<Trip>()).map(\.id).sorted(), ["one", "two"])
    }

    func testCirclesSurviveFailedQuarantineAndRebuildFromTheirOwnAccount() async throws {
        let root = folder.appending(path: "Sync")
        let account = SyncStateStore.accountFolder(root: root, accountID: "_me")
        let other = SyncStateStore.accountFolder(root: root, accountID: "_other")
        let index = CircleAccountIndex(entries: [
            "owned": .init(isSharedDatabase: false, zoneOwnerName: CKCurrentUserDefaultName),
            "joined": .init(isSharedDatabase: true, zoneOwnerName: "_friend"),
            "self": .init(isSharedDatabase: true, zoneOwnerName: "_me"),
            "invalid": .init(isSharedDatabase: false, zoneOwnerName: "_stranger")
        ])
        try index.save(accountFolder: account)
        let foreign = CircleAccountIndex(entries: ["foreign": .init(isSharedDatabase: true, zoneOwnerName: "_otherFriend")])
        try foreign.save(accountFolder: other)
        let draft = account.appending(path: "daily-send-unsent.json")
        try Data([42]).write(to: draft)
        for id in ["owned", "joined"] {
            let state = try SyncStateStore(folder: SyncStateStore.circleEngineFolder(accountFolder: account, circleID: id))
            try state.saveEngineState(Data([1]), for: id == "owned" ? .privateDatabase : .sharedDatabase)
            state.setBase(SyncRecord(type: .dailyMoment, id: "old"), recordName: "old", systemFields: nil)
            try state.flushBases()
        }
        let url = folder.appending(path: "Moments.store")
        let blocked = folder.appending(path: "Backups")
        let notices = try XCTUnwrap(UserDefaults(suiteName: folder.lastPathComponent))
        defer { notices.removePersistentDomain(forName: folder.lastPathComponent) }
        try Data("broken".utf8).write(to: url)
        try Data().write(to: blocked)
        XCTAssertThrowsError(try MomentsPersistence.openWithRecovery(url: url, notices: notices))
        XCTAssertEqual(CircleAccountIndex.load(accountFolder: account), index)
        XCTAssertEqual(CircleAccountIndex.load(accountFolder: other), foreign)
        XCTAssertEqual(try Data(contentsOf: draft), Data([42]))
        try FileManager.default.removeItem(at: blocked)
        XCTAssertNotNil(try MomentsPersistence.openWithRecovery(url: url, notices: notices).recovery)
        let container = try MomentsPersistence.openWithRecovery(url: url, notices: notices).container
        let controller = SharingController(phonePushOnly: false)
        controller.testDailyCirclesEnabled = true
        controller.testConfigureAccountSwitchState(container: container, accountID: "_me", settingsStore: try SyncStateStore(folder: account))
        let regs = controller.testPersistedCircleRegistrations(folder: account)
        XCTAssertTrue(controller.testPersistedCircleRegistrations(folder: other).sharedZoneIDs.isEmpty)
        let foreignEngine = SyncStateStore.circleEngineFolder(accountFolder: other, circleID: "foreign")
        XCTAssertTrue(try SyncStateStore(folder: foreignEngine).isRebuildingEmptyLibrary)
        XCTAssertEqual(regs.privateZoneIDs, [.init(zoneName: "moments-circle-owned", ownerName: CKCurrentUserDefaultName)])
        XCTAssertEqual(regs.sharedZoneIDs, [.init(zoneName: "moments-circle-joined", ownerName: "_friend")])
        for zone in regs.privateZoneIDs + regs.sharedZoneIDs {
            let id = try XCTUnwrap(CircleZoneDiscovery.circleID(fromZoneName: zone.zoneName))
            let scope: SyncDatabaseScope = id == "owned" ? .privateDatabase : .sharedDatabase
            let path = SyncStateStore.circleEngineFolder(accountFolder: account, circleID: id)
            let state = try SyncStateStore(folder: path)
            XCTAssertNil(state.engineState(for: scope))
            XCTAssertTrue(state.allBaseKeys().isEmpty)
            let engine = try CloudSyncEngine.makeForTesting(
                container: container, scope: scope, zones: [.init(kind: .circle(id: id), zoneID: zone, stateFolder: path)],
                accounts: SyncAccountMap(currentAccountID: "_me", partnerAccountID: nil),
                previews: SharedPreviewFiles(folder: folder.appending(path: "previews")), dailyCirclesEnabled: { true }
            )
            let owner = id == "owned" ? "_me" : "_friend"
            let records = [
                SyncRecord(type: .circleMeta, id: id, fields: ["name": .string(id), "ownerAccountID": .string(owner)]),
                SyncRecord(type: .dailyMoment, id: "post-\(id)", fields: ["authorAccountID": .string(owner)]),
                SyncRecord(type: .dailyReply, id: "reply-\(id)", fields: ["dailyMomentID": .reference("post-\(id)"), "authorAccountID": .string(owner)]),
                SyncRecord(type: .dailyReaction, id: "post-\(id):\(owner)", fields: ["dailyMomentID": .reference("post-\(id)"), "accountID": .string(owner), "isLiked": .bool(true)])
            ]
            let wire = try records.map { record in
                var value = record
                value[SyncSchema.idField] = .string(record.id)
                value[SyncSchema.formatField] = .int(1)
                return try XCTUnwrap(CloudKitRecordCoding.ckRecord(from: value, space: .circle,
                    recordName: SyncRecordName.make(type: record.type, id: record.id), zoneID: zone, systemFields: nil, assetFile: { _ in nil }))
            }
            await engine.testApplyFetched(modifications: [wire[0]], finishFetch: false)
            await engine.stop()
            XCTAssertEqual(controller.testPersistedCircleRegistrations(folder: account).sharedZoneIDs, regs.sharedZoneIDs)
            let restarted = try CloudSyncEngine.makeForTesting(
                container: MomentsPersistence.openWithRecovery(url: url, notices: notices).container,
                scope: scope, zones: [.init(kind: .circle(id: id), zoneID: zone, stateFolder: path)],
                accounts: SyncAccountMap(currentAccountID: "_me", partnerAccountID: nil),
                previews: SharedPreviewFiles(folder: folder.appending(path: "previews")), dailyCirclesEnabled: { true }
            )
            await restarted.testApplyFetched(modifications: Array(wire.dropFirst()))
            await restarted.testCompleteFetchPass(forZoneID: zone)
            _ = await restarted.reconcile(sharingScope: nil)
            let pending = await restarted.testPendingKeys(for: zone)
            XCTAssertTrue(pending.deletes.isEmpty)
            XCTAssertFalse(try SyncStateStore(folder: path).isCatchingUpAfterRestore)
        }
        let context = ModelContext(container)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<DailyMoment>()), 2)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<DailyReply>()), 2)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<DailyReaction>()), 2)
        XCTAssertEqual(controller.testPersistedCircleRegistrations(folder: account).sharedZoneIDs, regs.sharedZoneIDs)
    }

    func testParticipantProbeRequiresDefiniteCurrentZoneLoss() async throws {
        let zone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: "_owner")
        let other = CKRecordZone.ID(zoneName: zone.zoneName, ownerName: "_other")
        func partial(_ errors: [AnyHashable: Error]) -> CKError {
            CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: errors])
        }
        let gone = CKError(.zoneNotFound)
        let first = CKRecord.ID(recordName: "first", zoneID: zone)
        let second = CKRecord.ID(recordName: "second", zoneID: zone)
        let mixed = partial([first: gone, second: CKError(.networkFailure)])
        let nested = partial([zone: mixed])
        let allGone = partial([zone: partial([first: gone, second: CKError(.userDeletedZone)])])
        let share = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zone)
        XCTAssertTrue(SharingController.meansShareIsGone(partial([share: CKError(.unknownItem)]), in: zone))
        XCTAssertFalse(SharingController.meansShareIsGone(partial([other: gone]), in: zone))
        XCTAssertFalse(SharingController.meansShareIsGone(partial([zone: partial([share: gone, zone: CKError(.networkFailure)])]), in: zone))
        for (name, error, overlap, shouldEnd) in [
            ("mixed", mixed, false, false), ("nested", nested, false, false),
            ("lateMixed", mixed, true, false), ("lateGone", gone, true, false),
            ("wrongOwner", partial([other: gone]), false, false),
            ("empty", partial([:]), false, false), ("allGone", allGone, false, true)
        ] {
            let root = folder.appending(path: name)
            let account = SyncStateStore.accountFolder(root: root, accountID: "_me")
            let path = SyncStateStore.engineFolder(accountFolder: account, role: .participant)
            let settings = SyncStateStore.Settings(partnerAccountID: "_owner", role: .participant, zoneOwnerName: "_owner")
            try SyncStateStore(folder: account).saveSettings(settings)
            try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: .now, rebuildingEmptyLibrary: true)
            let container = try MomentsPersistence.makeContainer(inMemory: true)
            let engine = try CloudSyncEngine.makeForTesting(container: container, scope: .sharedDatabase,
                zones: [.init(space: .shared, zoneID: zone, stateFolder: path, isPartner: true)],
                accounts: SyncAccountMap(currentAccountID: "_me", partnerAccountID: "_owner"),
                previews: SharedPreviewFiles(folder: root.appending(path: "previews")))
            let record = SyncRecord(type: .trip, id: "partner", fields: [
                SyncSchema.idField: .string("partner"), SyncSchema.formatField: .int(1), "name": .string("Partner")
            ])
            let wire = try XCTUnwrap(CloudKitRecordCoding.ckRecord(from: record, space: .shared,
                recordName: SyncRecordName.make(type: .trip, id: record.id), zoneID: zone, systemFields: nil, assetFile: { _ in nil }))
            await engine.testApplyFetched(modifications: [wire], finishFetch: false)
            let ended = OSAllocatedUnfairLock(initialState: 0)
            await engine.setShareEndedHandler { ended.withLock { $0 += 1 } }
            let probed = OSAllocatedUnfairLock(initialState: false)
            await engine.testConfigureTokenTake(active: true) { [weak engine] id in
                probed.withLock { $0 = true }
                if overlap { await engine?.testSimulateEngineFetchedZone(forZoneID: id) }
                return error
            }
            await engine.testSimulateEngineFetchReadingNoZone()
            while await engine.testIsDirectReading() { await Task.yield() }
            XCTAssertTrue(probed.withLock { $0 }, name)
            XCTAssertEqual(ended.withLock { $0 }, shouldEnd ? 1 : 0, name)
            if !shouldEnd {
                XCTAssertEqual(try SyncStateStore(folder: account).loadSettings(), settings, name)
                XCTAssertTrue(try SyncStateStore(folder: path).hasBase(for: record.key), name)
                XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<Trip>()), 1, name)
            }
        }
    }

    func testDissolvedCirclesCannotBeRecreatedByRecovery() async throws {
        for pending in [true, false] {
            let id = pending ? "lost-response" : "remote-dissolution"
            let root = folder.appending(path: id)
            let account = SyncStateStore.accountFolder(root: root, accountID: "_me")
            let path = SyncStateStore.circleEngineFolder(accountFolder: account, circleID: id)
            try CircleAccountIndex(entries: [id: .init(isSharedDatabase: false, zoneOwnerName: CKCurrentUserDefaultName)])
                .save(accountFolder: account)
            try SyncStateStore(folder: path).setZonePendingDeletion(pending)
            try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: .now, rebuildingEmptyLibrary: true)
            XCTAssertEqual(try SyncStateStore(folder: path).isZonePendingDeletion, pending)
            let container = try MomentsPersistence.makeContainer(inMemory: true)
            let controller = SharingController(phonePushOnly: false)
            controller.testDailyCirclesEnabled = true
            controller.testConfigureAccountSwitchState(container: container, accountID: "_me", settingsStore: try SyncStateStore(folder: account))
            let zone = try XCTUnwrap(controller.testPersistedCircleRegistrations(folder: account).privateZoneIDs.first)
            let engine = try CloudSyncEngine.makeForTesting(container: container, scope: .privateDatabase,
                zones: [.init(kind: .circle(id: id), zoneID: zone, stateFolder: path)],
                accounts: SyncAccountMap(currentAccountID: "_me", partnerAccountID: nil),
                previews: SharedPreviewFiles(folder: root.appending(path: "previews")), dailyCirclesEnabled: { true })
            let backend = FakeCloudSyncBackend()
            await engine.testAttachFakeSyncBackend(backend)
            controller.testCircleCloud = CircleSharingLifecycleTests.FakeCircleCloud()
            let ended = OSAllocatedUnfairLock(initialState: 0)
            await engine.setCircleZoneEndedHandler { circle, target in
                XCTAssertEqual(circle, id)
                XCTAssertEqual(target, zone)
                ended.withLock { $0 += 1 }
            }
            await engine.start()
            XCTAssertTrue(backend.pendingZoneSaves.isEmpty)
            _ = await engine.syncNow(readZone: true)
            XCTAssertEqual(backend.zoneSaveCount(for: zone), 0)
            XCTAssertFalse(backend.hasZone(zone))
            XCTAssertEqual(backend.directReadAttemptCount(for: zone), 1)
            XCTAssertEqual(ended.withLock { $0 }, 1)
            if ended.withLock({ $0 }) == 1 {
                _ = await controller.handleRemoteCircleZoneEnded(circleID: id, zoneID: zone, isSharedDatabase: false)
                XCTAssertNil(CircleAccountIndex.load(accountFolder: account).entries[id])
            }
        }
    }

    func testCircleRecoveryRetriesAnIncompleteListingWithoutCreatingTheZone() async throws {
        let root = folder.appending(path: "Sync")
        let account = SyncStateStore.accountFolder(root: root, accountID: "_me")
        let path = SyncStateStore.circleEngineFolder(accountFolder: account, circleID: "live")
        let zone = CKRecordZone.ID(zoneName: "moments-circle-live", ownerName: CKCurrentUserDefaultName)
        _ = try SyncStateStore(folder: path)
        try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: .now, rebuildingEmptyLibrary: true)
        let record = SyncRecord(type: .circleMeta, id: "live", fields: [
            SyncSchema.idField: .string("live"), SyncSchema.formatField: .int(1),
            "ownerAccountID": .string("_me"), "name": .string("Live")
        ])
        let wire = try XCTUnwrap(CloudKitRecordCoding.ckRecord(from: record, space: .circle,
            recordName: SyncRecordName.make(type: .circleMeta, id: "live"), zoneID: zone, systemFields: nil, assetFile: { _ in nil }))
        let backend = FakeCloudSyncBackend(initialZones: [zone], initialRecords: [wire])
        backend.nextRecordError.withLock { $0 = CKError(.networkFailure) }
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let engine = try CloudSyncEngine.makeForTesting(container: container, scope: .privateDatabase,
            zones: [.init(kind: .circle(id: "live"), zoneID: zone, stateFolder: path)],
            accounts: SyncAccountMap(currentAccountID: "_me", partnerAccountID: nil),
            previews: SharedPreviewFiles(folder: folder.appending(path: "previews")), dailyCirclesEnabled: { true })
        await engine.testAttachFakeSyncBackend(backend)
        await engine.start()
        _ = await engine.syncNow()
        let status = await engine.status(for: zone)
        XCTAssertEqual(status.trouble, .offline)
        XCTAssertTrue(try SyncStateStore(folder: path).isRebuildingEmptyLibrary)
        XCTAssertTrue(backend.pendingRecordSaves.isEmpty)
        XCTAssertTrue(backend.pendingRecordDeletes.isEmpty)
        let later = Date.now.addingTimeInterval(60)
        await engine.testConfigureDirectRead(now: { later }, handler: nil)
        _ = await engine.syncNow()
        _ = await engine.reconcile(sharingScope: nil)
        XCTAssertEqual(backend.directReadAttemptCount(for: zone), 2)
        XCTAssertEqual(backend.zoneSaveCount(for: zone), 0)
        XCTAssertFalse(try SyncStateStore(folder: path).isRebuildingEmptyLibrary)
    }

    func testOmittedParticipantZoneRetriesBeforeReleasingPrivateChanges() async throws {
        let root = folder.appending(path: "Sync")
        let account = SyncStateStore.accountFolder(root: root, accountID: "_me")
        let own = SyncStateStore.engineFolder(accountFolder: account, space: .own)
        let shared = SyncStateStore.engineFolder(accountFolder: account, role: .participant)
        let settings = SyncStateStore.Settings(partnerAccountID: "_owner", role: .participant, zoneOwnerName: "_owner")
        try SyncStateStore(folder: account).saveSettings(settings)
        _ = try SyncStateStore(folder: own)
        try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: .now, rebuildingEmptyLibrary: true)
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        container.mainContext.insert(Trip(id: "mine", name: "Mine"))
        try container.mainContext.save()
        let accounts = SyncAccountMap(currentAccountID: "_me", partnerAccountID: "_owner")
        let previews = SharedPreviewFiles(folder: folder.appending(path: "previews"))
        let zone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: "_owner")
        let partner = try CloudSyncEngine.makeForTesting(container: container, scope: .sharedDatabase,
            zones: [.init(space: .shared, zoneID: zone, stateFolder: shared, isPartner: true)], accounts: accounts, previews: previews)
        let mine = try CloudSyncEngine.makeForTesting(container: container, scope: .privateDatabase,
            zones: [.init(space: .own, zoneID: .init(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName),
                          stateFolder: own, recordNameKey: Data(repeating: 1, count: 32))], accounts: accounts, previews: previews)
        await mine.testMarkZoneComplete(for: .own)
        let controller = SharingController(phonePushOnly: false)
        controller.testConfigureAccountSwitchState(container: container, accountID: "_me",
            settingsStore: try SyncStateStore(folder: account), settings: settings, sharedEngine: partner)
        controller.testRemoveReceivedOverride = {}
        controller.onTranslationReset = {}
        let rebuilt = expectation(description: "Share ended and the account engine is rebuilt")
        controller.testOnRebuildEngines = { _ in rebuilt.fulfill() }
        await controller.testWireConfiguredEngines()
        let probes = OSAllocatedUnfairLock(initialState: 0)
        await partner.testConfigureTokenTake(active: true) { expected in
            XCTAssertEqual(expected, zone)
            let first = probes.withLock { $0 += 1; return $0 == 1 }
            return CKError(first ? .networkFailure : .zoneNotFound)
        }
        for attempt in 1...2 {
            let now = Date(timeIntervalSince1970: Double(attempt * 60))
            await partner.testConfigureDirectRead(now: { now }, handler: nil)
            await partner.testSimulateEngineFetchReadingNoZone()
            while await partner.testIsDirectReading() { await Task.yield() }
            XCTAssertEqual(probes.withLock { $0 }, attempt)
            if attempt == 2 { await fulfillment(of: [rebuilt], timeout: 3) }
            let gone = controller.testSettingsSnapshot.role == nil
            XCTAssertEqual(gone, attempt == 2)
            if attempt == 1 {
                let status = await partner.testStatus(for: .shared)
                XCTAssertEqual(status?.trouble, .offline)
            }
            let complete = await partner.testIsZoneComplete(for: .shared)
            XCTAssertFalse(complete)
            _ = await mine.reconcile(sharingScope: nil, isPartner: !gone, sharedZoneReady: complete)
            let outgoing = await mine.testBuildOutgoingRecords(for: .own)
            XCTAssertEqual(outgoing.saves.isEmpty, attempt == 1)
            XCTAssertTrue(outgoing.deletes.isEmpty)
            XCTAssertEqual(try SyncStateStore(folder: own).isCatchingUpAfterRestore, attempt == 1)
        }
    }

    func testSyncResetFailureStopsBeforeQuarantine() throws {
        let url = folder.appending(path: "Moments.store")
        let bytes = Data("synthetic corrupt store".utf8)
        try bytes.write(to: url)
        try Data().write(to: folder.appending(path: "Sync"))
        XCTAssertThrowsError(try MomentsPersistence.openWithRecovery(url: url))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appending(path: "Backups").path))
    }

    func testRecoveryMarkPrecedesQuarantineAndBlocksQueuedDeletesUntilSaved() throws {
        let url = folder.appending(path: "Moments.store")
        let root = folder.appending(path: "Sync")
        let account = SyncStateStore.accountFolder(root: root, accountID: "_owner")
        let own = SyncStateStore.engineFolder(accountFolder: account, space: .own)
        try SyncStateStore(folder: own).saveEngineState(Data([1]), for: .privateDatabase)
        try Data("synthetic corrupt store".utf8).write(to: url)
        try Data().write(to: folder.appending(path: "Backups"))
        XCTAssertThrowsError(try MomentsPersistence.openWithRecovery(url: url))

        // Simulate a relaunch before the first store file could move.
        let state = try SyncStateStore(folder: own)
        XCTAssertTrue(state.isCatchingUpAfterRestore)
        XCTAssertNil(state.engineState(for: .privateDatabase))
        let sync = SyncCoordinator(
            accounts: SyncAccountMap(currentAccountID: "_owner", partnerAccountID: "_partner"),
            state: state, database: .privateDatabase, space: .own, local: InMemorySyncLocalStore()
        )
        let trip = SyncRecord(type: .trip, id: "one")
        state.setBase(trip, recordName: trip.id, systemFields: nil)
        sync.localRecordDeleted(trip.key)
        XCTAssertFalse(sync.pending.isEmpty)
        XCTAssertEqual(sync.pendingRecordNames(), [])
        XCTAssertEqual(sync.outgoingBatch(deletesOnly: true), [])
        sync.zoneIsComplete = true
        XCTAssertThrowsError(try sync.finishCatchingUpAfterRestore(localRecords: [], sharedKeys: []) {
            throw CocoaError(.fileWriteUnknown)
        })
        XCTAssertEqual(sync.outgoingBatch(), [])
        _ = try sync.finishCatchingUpAfterRestore(localRecords: [], sharedKeys: [])
        XCTAssertEqual(sync.pendingRecordNames(), [.delete(recordName: trip.id)])
    }

    func testUnreadableStoreIsBackedUpByteForByteAndAFreshStoreOpens() throws {
        let storeURL = folder.appending(path: "Moments.store")
        let garbage = Data("synthetic corrupt store bytes".utf8)
        let walBytes = Data("synthetic wal".utf8)
        try garbage.write(to: storeURL)
        try walBytes.write(to: folder.appending(path: "Moments.store-wal"))
        let support = folder.appending(path: ".Moments_SUPPORT/_EXTERNAL_DATA", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try Data("synthetic blob".utf8).write(to: support.appending(path: "blob"))

        let defaults = try XCTUnwrap(UserDefaults(suiteName: "moments-recovery-\(UUID().uuidString)"))
        XCTAssertTrue(MomentsPersistence.isProvablyCorrupt(storeURL))
        let opened = try MomentsPersistence.openWithRecovery(url: storeURL, now: Date(timeIntervalSince1970: 1_767_225_600), notices: defaults)
        let recovery = try XCTUnwrap(opened.recovery)
        XCTAssertEqual(defaults.string(forKey: StoreRecoveryNotice.defaultsKey), recovery.backupFolder.path)

        XCTAssertEqual(recovery.backupFolder.deletingLastPathComponent().lastPathComponent, "Backups")
        XCTAssertEqual(try Data(contentsOf: recovery.backupFolder.appending(path: "Moments.store")), garbage)
        XCTAssertEqual(try Data(contentsOf: recovery.backupFolder.appending(path: "Moments.store-wal")), walBytes)
        XCTAssertTrue(FileManager.default.fileExists(atPath: recovery.backupFolder.appending(path: ".Moments_SUPPORT/_EXTERNAL_DATA/blob").path))

        // The fresh store at the normal path works.
        let context = opened.container.mainContext
        context.insert(MediaItem(id: "synthetic-after-recovery"))
        try context.save()
        XCTAssertEqual(try context.fetch(FetchDescriptor<MediaItem>()).map(\.id), ["synthetic-after-recovery"])

    }

    func testReadableLegacyStoreWithRealDataIsNeverMoved() throws {
        let storeURL = folder.appending(path: "Moments.store")
        do {
            let legacy = try MomentsPersistence.makeV1Container(url: storeURL)
            legacy.mainContext.insert(SchemaV1.MediaItem(id: "synthetic-legacy-real", source: .file))
            try legacy.mainContext.save()
        }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "moments-recovery-\(UUID().uuidString)"))
        XCTAssertFalse(MomentsPersistence.isProvablyCorrupt(storeURL))
        XCTAssertThrowsError(try MomentsPersistence.openWithRecovery(url: storeURL, notices: defaults)) { error in
            XCTAssertEqual(error as? MomentsStoreError, .protectedLegacyStore)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: storeURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appending(path: "Backups").path))
        XCTAssertNil(defaults.string(forKey: StoreRecoveryNotice.defaultsKey))
    }

    func testNoticeKeepsEveryPendingBackup() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "moments-recovery-\(UUID().uuidString)"))
        StoreRecoveryNotice.record(StoreRecovery(backupFolder: folder.appending(path: "Backups/one")), in: defaults)
        StoreRecoveryNotice.record(StoreRecovery(backupFolder: folder.appending(path: "Backups/two")), in: defaults)
        let paths = defaults.string(forKey: StoreRecoveryNotice.defaultsKey)?.split(separator: "\n").map(String.init) ?? []
        XCTAssertEqual(paths.map { URL(fileURLWithPath: $0).lastPathComponent }, ["one", "two"])
    }

    func testReadableStoreOpensWithoutBackup() throws {
        let storeURL = folder.appending(path: "Moments.store")
        _ = try MomentsPersistence.makeContainer(url: storeURL)
        let opened = try MomentsPersistence.openWithRecovery(url: storeURL)
        XCTAssertNil(opened.recovery)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appending(path: "Backups").path))
    }

    func testFailedBackupLeavesTheStoreInPlaceAndRethrows() throws {
        let storeURL = folder.appending(path: "Moments.store")
        let garbage = Data("synthetic corrupt store bytes".utf8)
        try garbage.write(to: storeURL)
        // A file named "Backups" makes the backup folder impossible to create.
        try Data().write(to: folder.appending(path: "Backups"))

        XCTAssertThrowsError(try MomentsPersistence.openWithRecovery(url: storeURL))
        XCTAssertEqual(try Data(contentsOf: storeURL), garbage)
    }
}
