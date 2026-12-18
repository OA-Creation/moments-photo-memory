import CloudKit
import Foundation
import MomentsCore
import os
import SwiftData
import XCTest
@testable import Moments

/// Tests PR #729 Must-Fix #1 (`.circle` `announcesArrivals` lifecycle, initial-fetch
/// silence without state contamination, and race-window suppression when a circle is
/// left, deleted locally, or remotely ended).
final class DailyCircleArrivalEngineTests: XCTestCase {
    private var folder: URL!
    private var defaultsSuiteName: String!
    private var defaults: UserDefaults!
    private var containers: [ModelContainer] = []
    private let t0 = Date(timeIntervalSince1970: 1_770_600_000)
    private let accounts = SyncAccountMap(currentAccountID: "_owner", partnerAccountID: "_partner")
    private let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: "_partner")

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "DailyCircleArrivalEngineTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defaultsSuiteName = "com.moments.tests.daily-arrivals.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuiteName))
        DailyCirclesFlag.setEnabled(true, in: defaults)
    }

    override func tearDown() {
        containers.removeAll()
        if let defaultsSuiteName { UserDefaults().removePersistentDomain(forName: defaultsSuiteName) }
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private func dir(_ name: String) -> URL { folder.appending(path: name, directoryHint: .isDirectory) }

    private func circleZoneID(_ id: String, ownerName: String = "_friendOwner") -> CKRecordZone.ID {
        CKRecordZone.ID(zoneName: SyncStateStore.circleZoneName(for: id), ownerName: ownerName)
    }

    private func makeCircleMomentCK(
        id: String, authorID: String, authorName: String, remark: String, zoneID: CKRecordZone.ID
    ) throws -> CKRecord {
        try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: SyncRecord(type: .dailyMoment, id: id, fields: [
                "authorAccountID": .string(authorID), "authorDisplayName": .string(authorName),
                "captureDate": .date(t0), "createdAt": .date(t0), "updatedAt": .date(t0),
                "mediaKindRaw": .string("photo"), "remarkText": .string(remark),
                SyncSchema.idField: .string(id), SyncSchema.formatField: .int(1)
            ]),
            space: .circle,
            recordName: SyncRecordName.make(type: .dailyMoment, id: id),
            zoneID: zoneID, systemFields: nil, assetFile: { _ in nil }
        ))
    }

    private func makeCircleReplyCK(
        id: String, momentID: String, authorID: String, authorName: String, text: String, zoneID: CKRecordZone.ID
    ) throws -> CKRecord {
        try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: SyncRecord(type: .dailyReply, id: id, fields: [
                "dailyMomentID": .string(momentID),
                "authorAccountID": .string(authorID), "authorDisplayName": .string(authorName),
                "text": .string(text), "createdAt": .date(t0), "updatedAt": .date(t0),
                SyncSchema.idField: .string(id), SyncSchema.formatField: .int(1)
            ]),
            space: .circle,
            recordName: SyncRecordName.make(type: .dailyReply, id: id),
            zoneID: zoneID, systemFields: nil, assetFile: { _ in nil }
        ))
    }

    @MainActor
    func testCircleSlotSilentOnInitialFetchSkipsStateContaminationThenAnnounces() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let circleID = "c-friends"
        let zoneID = circleZoneID(circleID)
        let circleFolder = dir("circle-init")

        container.mainContext.insert(DailyCircle(
            id: circleID, zoneName: zoneID.zoneName, zoneOwnerName: zoneID.ownerName,
            isSharedDatabase: true, name: "Good Friends", kind: .group,
            ownerAccountID: "_friendOwner", createdAt: t0, updatedAt: t0
        ))
        try container.mainContext.save()

        let flagProvider: @Sendable () -> Bool = { [defaults = self.defaults!] in
            DailyCirclesFlag.isEnabled(in: defaults)
        }
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .sharedDatabase,
            zones: [.init(kind: .partnerShared, zoneID: sharedZoneID, stateFolder: dir("shared-init"))],
            accounts: accounts, previews: SharedPreviewFiles(folder: dir("previews-init")),
            dailyCirclesEnabled: flagProvider
        )
        let received = OSAllocatedUnfairLock<[[SyncArrival]]>(initialState: [])
        await engine.setArrivalsHandler { batch in received.withLock { $0.append(batch) } }

        let registered = try await engine.registerCircleSlot(
            .init(kind: .circle(id: circleID), zoneID: zoneID, stateFolder: circleFolder)
        )
        XCTAssertTrue(registered)

        // 1. Newly joined circle must stay silent during initial fetch and must NOT persist engine state yet.
        try await engine.testPersistEngineState(Data("dummy-state".utf8))
        let stateStore = try SyncStateStore(folder: circleFolder)
        XCTAssertNil(stateStore.engineState(for: .sharedDatabase), "initial-fetch circle slot must not persist engine state")

        let initialMoment = try makeCircleMomentCK(id: "dm-old", authorID: "_friend1", authorName: "Ajie", remark: "Old post", zoneID: zoneID)
        await engine.testApplyFetched(modifications: [initialMoment])
        XCTAssertTrue(received.withLock { $0.isEmpty }, "initial fetch of newly joined circle must not announce backlog")

        // 2. After initial fetch finishes, new friend share and reply announce with circleName.
        await engine.testCompleteFetchPass(forZoneID: zoneID)
        let isAnnouncing = await engine.testIsAnnouncingArrivals(forZoneID: zoneID)
        XCTAssertTrue(isAnnouncing)

        let freshMoment = try makeCircleMomentCK(id: "dm-new", authorID: "_friend1", authorName: "Ajie", remark: "Orange cat", zoneID: zoneID)
        let freshReply = try makeCircleReplyCK(id: "dr-new", momentID: "dm-new", authorID: "_friend2", authorName: "Mia", text: "So cute!", zoneID: zoneID)
        await engine.testApplyFetched(modifications: [freshMoment, freshReply])

        let batches = received.withLock { $0 }
        XCTAssertEqual(batches.count, 1)
        XCTAssertEqual(batches[0].map(\.kind), [.dailyMoment, .dailyReply])
        XCTAssertEqual(batches[0][0].circleName, "Good Friends")
        XCTAssertEqual(batches[0][0].authorName, "Ajie")
        XCTAssertEqual(batches[0][1].circleName, "Good Friends")
        XCTAssertEqual(batches[0][1].dailyMomentID, "dm-new")

        // 3. Turning DailyCirclesFlag off suppresses daily/circle arrivals completely.
        DailyCirclesFlag.setEnabled(false, in: defaults)
        let flagOffMoment = try makeCircleMomentCK(id: "dm-flag-off", authorID: "_friend1", authorName: "Ajie", remark: "Muted", zoneID: zoneID)
        await engine.testApplyFetched(modifications: [flagOffMoment])
        XCTAssertEqual(received.withLock { $0.count }, 1, "flag-off must emit zero daily/circle arrivals")
    }

    @MainActor
    func testEndedSuppressedAndLocallyDeletedCirclesNeverAnnounce() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let circleID = "c-leave"
        let zoneID = circleZoneID(circleID)
        let circle = DailyCircle(
            id: circleID, zoneName: zoneID.zoneName, zoneOwnerName: zoneID.ownerName,
            isSharedDatabase: true, name: "Weekend Crew", kind: .group,
            ownerAccountID: "_friendOwner", createdAt: t0, updatedAt: t0
        )
        container.mainContext.insert(circle)
        try container.mainContext.save()

        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .sharedDatabase,
            zones: [.init(kind: .circle(id: circleID), zoneID: zoneID, stateFolder: dir("circle-leave"))],
            accounts: accounts, previews: SharedPreviewFiles(folder: dir("previews-leave")),
            dailyCirclesEnabled: { true }
        )
        let received = OSAllocatedUnfairLock<[[SyncArrival]]>(initialState: [])
        await engine.setArrivalsHandler { batch in received.withLock { $0.append(batch) } }
        await engine.testCompleteFetchPass(forZoneID: zoneID)

        // 1. Suppressing arrivals during leave network await silences late fetches immediately.
        await engine.setCircleArrivalsSuppressed(true, zoneID: zoneID)
        let duringLeave = try makeCircleMomentCK(id: "dm-during-leave", authorID: "_friend1", authorName: "Ajie", remark: "Late", zoneID: zoneID)
        await engine.testApplyFetched(modifications: [duringLeave])
        XCTAssertTrue(received.withLock { $0.isEmpty })

        // Restoring after a failed leave re-enables announcements while circle still exists locally.
        await engine.setCircleArrivalsSuppressed(false, zoneID: zoneID)
        let afterRetry = try makeCircleMomentCK(id: "dm-after-retry", authorID: "_friend1", authorName: "Ajie", remark: "Still here", zoneID: zoneID)
        await engine.testApplyFetched(modifications: [afterRetry])
        XCTAssertEqual(received.withLock { $0.count }, 1)

        // 2. Deleting DailyCircle locally stops arrivals even before unregisterCircleSlot completes.
        container.mainContext.delete(circle)
        try container.mainContext.save()
        let afterLocalDelete = try makeCircleMomentCK(id: "dm-after-delete", authorID: "_friend1", authorName: "Ajie", remark: "Ghost", zoneID: zoneID)
        await engine.testApplyFetched(modifications: [afterLocalDelete])
        XCTAssertEqual(received.withLock { $0.count }, 1, "locally deleted circle must never announce")

        // 3. Re-insert circle and trigger remote circleZoneEnded -> clearSlotRuntimeAndState immediately resets announcesArrivals.
        container.mainContext.insert(DailyCircle(
            id: circleID, zoneName: zoneID.zoneName, zoneOwnerName: zoneID.ownerName,
            isSharedDatabase: true, name: "Weekend Crew", kind: .group,
            ownerAccountID: "_friendOwner", createdAt: t0, updatedAt: t0
        ))
        try container.mainContext.save()
        await engine.testSimulateCircleZoneEnded(forZoneID: zoneID)
        let announcingAfterEnd = await engine.testIsAnnouncingArrivals(forZoneID: zoneID)
        XCTAssertFalse(announcingAfterEnd)
        let afterEnded = try makeCircleMomentCK(id: "dm-after-ended", authorID: "_friend1", authorName: "Ajie", remark: "After end", zoneID: zoneID)
        await engine.testApplyFetched(modifications: [afterEnded])
        XCTAssertEqual(received.withLock { $0.count }, 1, "ended circle must never announce even before unregisterCircleSlot")
    }

    @MainActor
    func testLeaveCircleSilencesSlotBeforeCloudCallAndRestoresOnFailure() async throws {
        @MainActor
        final class SpyCloud: CircleSharingCloud {
            var leaveShouldFail = false
            var onLeaveCalled: (() -> Void)?
            func createCircleZoneAndShare(zoneID: CKRecordZone.ID, title: String) async throws -> CircleShareRecord { .init(zoneID: zoneID, share: nil, participantAccountIDs: []) }
            func fetchOrCreateShare(zoneID: CKRecordZone.ID, title: String) async throws -> CircleShareRecord { .init(zoneID: zoneID, share: nil, participantAccountIDs: []) }
            func acceptInvitation(_ metadata: CKShare.Metadata?) async throws {}
            func removeParticipant(accountID: String, from zoneID: CKRecordZone.ID) async throws -> [String] { [] }
            func leaveSharedCircle(zoneID: CKRecordZone.ID) async throws {
                onLeaveCalled?()
                if leaveShouldFail { throw CKError(.networkUnavailable) }
            }
            func deleteOwnedCircleZone(zoneID: CKRecordZone.ID) async throws {}
            func invitationItemProvider(for share: CKShare) -> NSItemProvider? { nil }
        }

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let accountFolder = dir("account-leave")
        let circleID = "c-spy"
        let zoneID = circleZoneID(circleID)
        container.mainContext.insert(DailyCircle(
            id: circleID, zoneName: zoneID.zoneName, zoneOwnerName: zoneID.ownerName,
            isSharedDatabase: true, name: "Spy Circle", kind: .group,
            ownerAccountID: "_friendOwner", createdAt: t0, updatedAt: t0
        ))
        try container.mainContext.save()
        var index = CircleAccountIndex()
        index.entries[circleID] = .init(isSharedDatabase: true, zoneOwnerName: zoneID.ownerName)
        try index.save(accountFolder: accountFolder)

        var events: [String] = []
        let cloud = SpyCloud()
        cloud.leaveShouldFail = true
        cloud.onLeaveCalled = { events.append("cloud.leave") }

        let manager = CircleSharingManager(
            contextProvider: {
                CircleSharingContext(
                    modelContainer: container, accountFolder: accountFolder, currentAccountID: "_owner",
                    phonePushOnly: false, cloud: cloud,
                    registerSlot: { _, _ in 1 },
                    unregisterSlot: { _, _, _ in events.append("unregister"); return true },
                    setZonePendingDeletion: { _, _ in },
                    setCircleArrivalsSuppressed: { suppressed, _, _ in events.append("suppress:\(suppressed)") },
                    scheduleSync: { _ in }
                )
            },
            isDailyCirclesEnabled: { true }
        )

        do {
            try await manager.leaveCircle(circleID: circleID)
            XCTFail("expected networkUnavailable")
        } catch {}
        XCTAssertEqual(events, ["suppress:true", "cloud.leave", "suppress:false"])

        events.removeAll()
        cloud.leaveShouldFail = false
        try await manager.leaveCircle(circleID: circleID)
        XCTAssertEqual(events, ["suppress:true", "cloud.leave", "unregister"])
    }

    @MainActor
    func testMultiZoneAndMultiPageFetchPassCoalescesArrivalsIntoSingleCallback() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let c1 = "c-alpha", c2 = "c-beta"
        let z1 = circleZoneID(c1), z2 = circleZoneID(c2)
        for (id, zone, name) in [(c1, z1, "Alpha"), (c2, z2, "Beta")] {
            container.mainContext.insert(DailyCircle(
                id: id, zoneName: zone.zoneName, zoneOwnerName: zone.ownerName,
                isSharedDatabase: true, name: name, kind: .group,
                ownerAccountID: "_friendOwner", createdAt: t0, updatedAt: t0
            ))
        }
        try container.mainContext.save()

        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .sharedDatabase,
            zones: [
                .init(kind: .circle(id: c1), zoneID: z1, stateFolder: dir("coal-1")),
                .init(kind: .circle(id: c2), zoneID: z2, stateFolder: dir("coal-2")),
            ],
            accounts: accounts, previews: SharedPreviewFiles(folder: dir("previews-coal")),
            dailyCirclesEnabled: { true }
        )
        let received = OSAllocatedUnfairLock<[[SyncArrival]]>(initialState: [])
        await engine.setArrivalsHandler { batch in received.withLock { $0.append(batch) } }
        await engine.testCompleteFetchPass(forZoneID: z1)
        await engine.testCompleteFetchPass(forZoneID: z2)

        await engine.testBeginFetchArrivalBatch()
        await engine.testApplyFetched(modifications: [
            try makeCircleMomentCK(id: "dm-a1", authorID: "_f1", authorName: "Ajie", remark: "A1", zoneID: z1),
            try makeCircleMomentCK(id: "dm-a2", authorID: "_f1", authorName: "Ajie", remark: "A2", zoneID: z1),
        ])
        await engine.testApplyFetched(modifications: [
            try makeCircleMomentCK(id: "dm-b1", authorID: "_f2", authorName: "Mia", remark: "B1", zoneID: z2),
            try makeCircleMomentCK(id: "dm-b2", authorID: "_f2", authorName: "Mia", remark: "B2", zoneID: z2),
        ])
        XCTAssertTrue(received.withLock { $0.isEmpty }, "arrivals must buffer until fetch pass ends")
        await engine.testEndFetchArrivalBatch()

        let batches = received.withLock { $0 }
        XCTAssertEqual(batches.count, 1, "multi-zone/multi-page catch-up must emit one coalesced batch")
        XCTAssertEqual(batches[0].count, 4)
        XCTAssertEqual(SyncArrivalNotices.notices(for: batches[0]), [.dailySummary(count: 4)])
    }

    @MainActor
    func testEngineUsesCircleMemberNameScrubsRawIDAndSuppressesReplyOnDeletedMoment() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let circleID = "c-sanitize"
        let zoneID = circleZoneID(circleID)
        let rawFriendID = "_a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4"
        container.mainContext.insert(DailyCircle(
            id: circleID, zoneName: zoneID.zoneName, zoneOwnerName: zoneID.ownerName,
            isSharedDatabase: true, name: "Hikers", kind: .group,
            ownerAccountID: "_friendOwner",
            memberNamesJSON: CircleMemberMap.encodeMemberNames([rawFriendID: "Nora"]),
            createdAt: t0, updatedAt: t0
        ))
        let deletedMoment = DailyMoment(
            id: "dm-soft-deleted", circleID: circleID, authorAccountID: rawFriendID,
            authorDisplayName: "Nora", captureDate: t0, createdAt: t0, updatedAt: t0,
            remarkText: "Gone", deletedAt: t0
        )
        container.mainContext.insert(deletedMoment)
        try container.mainContext.save()

        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .sharedDatabase,
            zones: [.init(kind: .circle(id: circleID), zoneID: zoneID, stateFolder: dir("sanitize"))],
            accounts: accounts, previews: SharedPreviewFiles(folder: dir("previews-sanitize")),
            dailyCirclesEnabled: { true }
        )
        let received = OSAllocatedUnfairLock<[[SyncArrival]]>(initialState: [])
        await engine.setArrivalsHandler { batch in received.withLock { $0.append(batch) } }
        await engine.testCompleteFetchPass(forZoneID: zoneID)

        // Moment carries raw CloudKit account ID as authorDisplayName -> scrubbed & resolved from CircleMeta.memberNamesJSON.
        let momentWithRawID = try makeCircleMomentCK(
            id: "dm-raw-1", authorID: rawFriendID, authorName: rawFriendID, remark: "Trailhead", zoneID: zoneID
        )
        // Reply on soft-deleted parent moment -> must be suppressed.
        let replyOnDeleted = try makeCircleReplyCK(
            id: "dr-on-deleted", momentID: "dm-soft-deleted", authorID: rawFriendID, authorName: "Nora", text: "Ghost reply", zoneID: zoneID
        )
        await engine.testApplyFetched(modifications: [momentWithRawID, replyOnDeleted])

        let batches = received.withLock { $0 }
        XCTAssertEqual(batches.count, 1)
        XCTAssertEqual(batches[0].count, 1)
        XCTAssertEqual(batches[0][0].recordID, "dm-raw-1")
        XCTAssertEqual(batches[0][0].authorName, "Nora")
        XCTAssertEqual(batches[0][0].circleName, "Hikers")
        XCTAssertTrue(batches[0][0].isCircle)
    }

    @MainActor
    func testInitialFetchCircleFlushesCachedEngineStateOnDidFetchChangesSoRestartAnnouncesImmediately() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let circleID = "c-flush"
        let zoneID = circleZoneID(circleID)
        let circleFolder = dir("circle-flush-state")
        container.mainContext.insert(DailyCircle(
            id: circleID, zoneName: zoneID.zoneName, zoneOwnerName: zoneID.ownerName,
            isSharedDatabase: true, name: "Book Club", kind: .group,
            ownerAccountID: "_friendOwner", createdAt: t0, updatedAt: t0
        ))
        try container.mainContext.save()

        let engine1 = try CloudSyncEngine.makeForTesting(
            container: container, scope: .sharedDatabase,
            zones: [.init(kind: .partnerShared, zoneID: sharedZoneID, stateFolder: dir("shared-flush"))],
            accounts: accounts, previews: SharedPreviewFiles(folder: dir("previews-flush")),
            dailyCirclesEnabled: { true }
        )
        _ = try await engine1.registerCircleSlot(.init(kind: .circle(id: circleID), zoneID: zoneID, stateFolder: circleFolder))

        // .stateUpdate during initial fetch caches state in memory without contaminating disk yet.
        let serializedToken = Data("ck-state-v1".utf8)
        try await engine1.testPersistEngineState(serializedToken)
        let diskStore = try SyncStateStore(folder: circleFolder)
        XCTAssertNil(diskStore.engineState(for: .sharedDatabase), "must not persist circle state before initial fetch finishes")

        // .didFetchChanges finishes initial fetch and flushes cached engine state to disk.
        await engine1.testCompleteFetchPass(forZoneID: zoneID)
        XCTAssertEqual(diskStore.engineState(for: .sharedDatabase), serializedToken, "didFetchChanges must flush cached engine state to newly fetched circle slot")

        // Next app launch constructs a fresh engine on the same folder: start() must see saved state and announce immediately.
        let engine2 = try CloudSyncEngine.makeForTesting(
            container: container, scope: .sharedDatabase,
            zones: [.init(kind: .circle(id: circleID), zoneID: zoneID, stateFolder: circleFolder)],
            accounts: accounts, previews: SharedPreviewFiles(folder: dir("previews-flush")),
            dailyCirclesEnabled: { true }
        )
        let received = OSAllocatedUnfairLock<[[SyncArrival]]>(initialState: [])
        await engine2.setArrivalsHandler { batch in received.withLock { $0.append(batch) } }
        await engine2.testInitializeSlotsForStart()
        let announcingOnRestart = await engine2.testIsAnnouncingArrivals(forZoneID: zoneID)
        XCTAssertTrue(announcingOnRestart, "restarted engine must announce circle arrivals immediately without re-fetching from scratch")

        let launchMoment = try makeCircleMomentCK(id: "dm-next-launch", authorID: "_friend1", authorName: "Ajie", remark: "Next morning", zoneID: zoneID)
        await engine2.testApplyFetched(modifications: [launchMoment])
        XCTAssertEqual(received.withLock { $0.flatMap { $0 }.map(\.recordID) }, ["dm-next-launch"])
    }

    @MainActor
    func testLeavingOrUnregisteringCircleDropsQueuedArrivalsAndStopMidFetchDoesNotStrand() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let cA = "c-drop-a", cB = "c-keep-b", cC = "c-unreg-c"
        let zA = circleZoneID(cA), zB = circleZoneID(cB), zC = circleZoneID(cC)
        for (id, zone, name) in [(cA, zA, "DropA"), (cB, zB, "KeepB"), (cC, zC, "UnregC")] {
            container.mainContext.insert(DailyCircle(
                id: id, zoneName: zone.zoneName, zoneOwnerName: zone.ownerName,
                isSharedDatabase: true, name: name, kind: .group,
                ownerAccountID: "_friendOwner", createdAt: t0, updatedAt: t0
            ))
        }
        try container.mainContext.save()

        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .sharedDatabase,
            zones: [
                .init(kind: .circle(id: cA), zoneID: zA, stateFolder: dir("q-a")),
                .init(kind: .circle(id: cB), zoneID: zB, stateFolder: dir("q-b")),
                .init(kind: .circle(id: cC), zoneID: zC, stateFolder: dir("q-c")),
            ],
            accounts: accounts, previews: SharedPreviewFiles(folder: dir("previews-q")),
            dailyCirclesEnabled: { true }
        )
        let received = OSAllocatedUnfairLock<[[SyncArrival]]>(initialState: [])
        await engine.setArrivalsHandler { batch in received.withLock { $0.append(batch) } }
        await engine.testCompleteFetchPass(forZoneID: zA)
        await engine.testCompleteFetchPass(forZoneID: zB)
        await engine.testCompleteFetchPass(forZoneID: zC)

        // 1. Buffer arrivals for A, B, C during a multi-zone fetch pass; suppress A and unregister C (forgetState: false) before pass ends.
        await engine.testBeginFetchArrivalBatch()
        await engine.testApplyFetched(modifications: [
            try makeCircleMomentCK(id: "dm-q-a", authorID: "_f1", authorName: "Ajie", remark: "A", zoneID: zA),
            try makeCircleMomentCK(id: "dm-q-b", authorID: "_f2", authorName: "Mia", remark: "B", zoneID: zB),
            try makeCircleMomentCK(id: "dm-q-c", authorID: "_f3", authorName: "Leo", remark: "C", zoneID: zC),
        ])
        await engine.setCircleArrivalsSuppressed(true, zoneID: zA)
        _ = try await engine.unregisterCircleSlot(zoneID: zC, forgetState: false)
        await engine.testEndFetchArrivalBatch()

        XCTAssertEqual(received.withLock { $0.flatMap { $0 }.map(\.recordID) }, ["dm-q-b"], "suppressed and unregistered circles must drop queued arrivals")

        // 2. Calling stop() mid-fetch (without didFetchChanges) must reset engineFetchBatchOpen so future arrivals are not stranded.
        await engine.testBeginFetchArrivalBatch()
        await engine.stop()
        await engine.testCompleteFetchPass(forZoneID: zB)
        let postStopMoment = try makeCircleMomentCK(id: "dm-after-stop", authorID: "_f2", authorName: "Mia", remark: "After stop", zoneID: zB)
        await engine.testApplyFetched(modifications: [postStopMoment])
        XCTAssertEqual(received.withLock { $0.flatMap { $0 }.map(\.recordID) }, ["dm-q-b", "dm-after-stop"], "stop() mid-fetch must not strand future notifications")
    }
}
