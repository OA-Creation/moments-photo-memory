import CloudKit
import Foundation
import MomentsCore
import os
import SwiftData
import XCTest
@testable import Moments

@MainActor
final class CircleSharingLifecycleTests: XCTestCase {
    private var folder: URL!
    private var containers: [ModelContainer] = []
    private let t0 = Date(timeIntervalSince1970: 1_770_500_000)

    override func setUp() async throws {
        try await super.setUp()
        folder = FileManager.default.temporaryDirectory
            .appending(path: "moments-circle-lifecycle-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        containers.removeAll()
        if let folder { try? FileManager.default.removeItem(at: folder) }
        try await super.tearDown()
    }

    // MARK: - Fake CloudKit Transport

    @MainActor
    final class FakeCircleCloud: CircleSharingCloud {
        var createdZones: [(zoneID: CKRecordZone.ID, title: String)] = []
        var fetchedShares: [(zoneID: CKRecordZone.ID, title: String)] = []
        var acceptedCount = 0
        var removedParticipants: [(accountID: String, zoneID: CKRecordZone.ID)] = []
        var leftZones: [CKRecordZone.ID] = []
        var deletedOwnedZones: [CKRecordZone.ID] = []
        var participantsByZone: [CKRecordZone.ID: [String]] = [:]

        var createError: (any Error)?
        var fetchShareError: (any Error)?
        var acceptError: (any Error)?
        var removeError: (any Error)?
        var leaveError: (any Error)?
        var deleteZoneError: (any Error)?

        var totalCallCount: Int {
            createdZones.count + fetchedShares.count + acceptedCount
                + removedParticipants.count + leftZones.count + deletedOwnedZones.count
        }

        func createCircleZoneAndShare(zoneID: CKRecordZone.ID, title: String) async throws -> CircleShareRecord {
            createdZones.append((zoneID, title))
            if let createError { throw createError }
            return CircleShareRecord(zoneID: zoneID, share: nil, participantAccountIDs: participantsByZone[zoneID] ?? [])
        }

        func fetchOrCreateShare(zoneID: CKRecordZone.ID, title: String) async throws -> CircleShareRecord {
            fetchedShares.append((zoneID, title))
            if let fetchShareError { throw fetchShareError }
            return CircleShareRecord(zoneID: zoneID, share: nil, participantAccountIDs: participantsByZone[zoneID] ?? [])
        }

        func acceptInvitation(_ metadata: CKShare.Metadata?) async throws {
            _ = metadata
            acceptedCount += 1
            if let acceptError { throw acceptError }
        }

        func removeParticipant(accountID: String, from zoneID: CKRecordZone.ID) async throws -> [String] {
            removedParticipants.append((accountID, zoneID))
            if let removeError { throw removeError }
            var current = participantsByZone[zoneID] ?? []
            guard let index = current.firstIndex(of: accountID) else {
                throw CircleSharingError.participantNotFound
            }
            current.remove(at: index)
            participantsByZone[zoneID] = current
            return current
        }

        func leaveSharedCircle(zoneID: CKRecordZone.ID) async throws {
            leftZones.append(zoneID)
            if let leaveError {
                if LiveCircleSharingCloud.isZoneOrShareGone(leaveError) { return }
                throw leaveError
            }
        }

        func deleteOwnedCircleZone(zoneID: CKRecordZone.ID) async throws {
            deletedOwnedZones.append(zoneID)
            if let deleteZoneError {
                if LiveCircleSharingCloud.isZoneOrShareGone(deleteZoneError) { return }
                throw deleteZoneError
            }
        }

        func invitationItemProvider(for share: CKShare) -> NSItemProvider? {
            _ = share
            return nil
        }
    }

    // MARK: - Helpers

    private func dir(_ name: String) -> URL {
        folder.appending(path: name, directoryHint: .isDirectory)
    }

    private func makeContainer() throws -> ModelContainer {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        return container
    }

    private func makeSharedTripCK(id: String, name: String, zoneID: CKRecordZone.ID) throws -> CKRecord {
        try XCTUnwrap(
            CloudKitRecordCoding.ckRecord(
                from: SyncRecord(type: .trip, id: id, fields: [
                    "name": .string(name),
                    "updatedAt": .date(t0),
                    "updatedBy": .string("_partner"),
                    SyncSchema.idField: .string(id),
                    SyncSchema.formatField: .int(1)
                ]),
                space: .shared,
                recordName: SyncRecordName.make(type: .trip, id: id),
                zoneID: zoneID,
                systemFields: nil,
                assetFile: { _ in nil }
            )
        )
    }

    private func makeCircleMetaCK(circleID: String, name: String, ownerAccountID: String, zoneID: CKRecordZone.ID) throws -> CKRecord {
        try XCTUnwrap(
            CloudKitRecordCoding.ckRecord(
                from: SyncRecord(type: .circleMeta, id: circleID, fields: [
                    "name": .string(name),
                    "kindRaw": .string(DailyCircle.Kind.group.rawValue),
                    "iconGlyph": .string(""),
                    "ownerAccountID": .string(ownerAccountID),
                    "memberNamesJSON": .string("{}"),
                    "createdAt": .date(t0),
                    "updatedAt": .date(t0),
                    SyncSchema.idField: .string(circleID),
                    SyncSchema.formatField: .int(1)
                ]),
                space: .circle,
                recordName: SyncRecordName.make(type: .circleMeta, id: circleID),
                zoneID: zoneID,
                systemFields: nil,
                assetFile: { _ in nil }
            )
        )
    }

    private func seedDailyStream(
        circleID: String,
        momentID: String,
        replyID: String,
        reactionID: String,
        in container: ModelContainer
    ) throws {
        let context = ModelContext(container)
        context.insert(DailyMoment(id: momentID, circleID: circleID, createdAt: t0, updatedAt: t0, remarkText: "Hi \(circleID)"))
        context.insert(DailyReply(id: replyID, dailyMomentID: momentID, text: "Reply \(circleID)", createdAt: t0, updatedAt: t0))
        context.insert(DailyReaction(id: reactionID, dailyMomentID: momentID, accountID: MomentsAccount.localID, isLiked: true, changedAt: t0))
        try context.save()
    }

    private func seedLibraryFixture(in container: ModelContainer) throws {
        let context = ModelContext(container)
        let trip = Trip(id: "trip-couple-1", name: "Lisbon", startDate: t0, endDate: t0.addingTimeInterval(3600))
        let media = MediaItem(
            id: "media-couple-1",
            captureDate: t0,
            kind: .photo,
            width: 100,
            height: 100,
            source: .file,
            tripID: trip.id,
            trip: trip,
            updatedAt: t0
        )
        media.sourceRaw = SyncModelCoding.sharedSourceRaw
        let memory = Memory(
            id: "mem-couple-1",
            text: "Sunset",
            author: .partner,
            authorAccountID: "acct-partner",
            createdAt: t0,
            updatedAt: t0,
            updatedBy: "acct-partner",
            mediaItem: media
        )
        let comment = Comment(id: "comment-couple-1", memoryID: memory.id, text: "Loved it", authorAccountID: "acct-partner")
        let person = Person(id: "person-own-1", name: "Alice")
        context.insert(trip)
        context.insert(media)
        context.insert(memory)
        context.insert(comment)
        context.insert(person)
        try context.save()
    }

    // MARK: - 1. Flag Off Refuses All APIs With Zero Side Effects

    func testAllCircleLifecycleAPIsRefusedWithZeroSideEffectsWhenFlagIsOff() async throws {
        let suiteName = "circle-flag-off-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(temporaryDefaults(suiteName))
        XCTAssertTrue(DailyCirclesFlag.isEnabled(in: defaults))
        DailyCirclesFlag.setEnabled(false, in: defaults)
        XCTAssertFalse(DailyCirclesFlag.isEnabled(in: defaults))

        let container = try makeContainer()
        try seedLibraryFixture(in: container)
        let ctx = ModelContext(container)
        ctx.insert(DailyCircle(
            id: "owned-1",
            zoneName: SyncStateStore.circleZoneName(for: "owned-1"),
            zoneOwnerName: CKCurrentUserDefaultName,
            isSharedDatabase: false,
            name: "Owned",
            ownerAccountID: MomentsAccount.localID,
            memberNamesJSON: CircleMemberMap.encodeMemberNames(["_friend1": "Bob"])
        ))
        ctx.insert(DailyCircle(
            id: "joined-1",
            zoneName: SyncStateStore.circleZoneName(for: "joined-1"),
            zoneOwnerName: "_friendOwner",
            isSharedDatabase: true,
            name: "Joined",
            ownerAccountID: "_friendOwner"
        ))
        try ctx.save()
        try seedDailyStream(circleID: "owned-1", momentID: "dm-o1", replyID: "dr-o1", reactionID: "dx-o1", in: container)
        try seedDailyStream(circleID: "joined-1", momentID: "dm-j1", replyID: "dr-j1", reactionID: "dx-j1", in: container)

        let storeFolder = dir("flag-off-store")
        let settingsStore = try SyncStateStore(folder: storeFolder)
        let originalSettings = SyncStateStore.Settings(
            scope: .selectedTrips(["trip-couple-1"]),
            partnerAccountID: "acct-partner",
            zoneName: SyncStateStore.defaultZoneName,
            role: .owner,
            zoneOwnerName: "acct-me",
            sharingSince: t0
        )
        try settingsStore.saveSettings(originalSettings)

        let accounts = SyncAccountMap(currentAccountID: "acct-me", partnerAccountID: "acct-partner")
        let sharedZone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let ownZone = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let ownKey = Data(repeating: 0x33, count: 32)
        let privEngine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                .init(kind: .partnerShared, zoneID: sharedZone, stateFolder: dir("fo-shared")),
                .init(kind: .own, zoneID: ownZone, stateFolder: dir("fo-own"), recordNameKey: ownKey)
            ],
            excludedZoneIDs: [CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: dir("fo-previews")),
            dailyCirclesEnabled: { false }
        )

        let fakeCloud = FakeCircleCloud()
        let controller = SharingController(phonePushOnly: false)
        controller.testCircleCloud = fakeCloud
        controller.testDailyCirclesEnabled = false
        controller.testConfigureAccountSwitchState(
            container: container,
            accountID: "acct-me",
            settingsStore: settingsStore,
            settings: originalSettings,
            ownZoneKey: ownKey,
            privateEngine: privEngine
        )

        await XCTAssertThrowsErrorAsync(try await controller.createCircle(id: "new-c", name: "New")) { error in
            XCTAssertEqual(error as? CircleSharingError, .featureDisabled)
        }
        await XCTAssertThrowsErrorAsync(try await controller.prepareCircleInvitation(forCircleID: "owned-1")) { error in
            XCTAssertEqual(error as? CircleSharingError, .featureDisabled)
        }
        await XCTAssertThrowsErrorAsync(
            try await controller.acceptCircleInvitation(
                .init(zoneName: SyncStateStore.circleZoneName(for: "incoming-1"), zoneOwnerName: "_friend2", ownerAccountID: "_friend2")
            )
        ) { error in
            XCTAssertEqual(error as? CircleSharingError, .featureDisabled)
        }
        await XCTAssertThrowsErrorAsync(try await controller.removeCircleMember(accountID: "_friend1", fromCircleID: "owned-1")) { error in
            XCTAssertEqual(error as? CircleSharingError, .featureDisabled)
        }
        await XCTAssertThrowsErrorAsync(try await controller.leaveCircle(circleID: "joined-1")) { error in
            XCTAssertEqual(error as? CircleSharingError, .featureDisabled)
        }
        await XCTAssertThrowsErrorAsync(try await controller.dissolveCircle(circleID: "owned-1")) { error in
            XCTAssertEqual(error as? CircleSharingError, .featureDisabled)
        }

        XCTAssertEqual(fakeCloud.totalCallCount, 0, "flag-off APIs must never touch CloudKit")
        let privCircleIDs = await privEngine.registeredCircleZoneIDs
        XCTAssertTrue(privCircleIDs.isEmpty)
        XCTAssertNil(controller.testSharedEngine)
        XCTAssertEqual(controller.phase, .shared(isOwner: true))
        XCTAssertEqual(controller.testSettingsSnapshot, originalSettings)

        let verify = ModelContext(container)
        XCTAssertEqual(Set(try verify.fetch(FetchDescriptor<DailyCircle>()).map(\.id)), ["owned-1", "joined-1"])
        XCTAssertEqual(Set(try verify.fetch(FetchDescriptor<DailyMoment>()).map(\.id)), ["dm-o1", "dm-j1"])
        XCTAssertEqual(Set(try verify.fetch(FetchDescriptor<DailyReply>()).map(\.id)), ["dr-o1", "dr-j1"])
        XCTAssertEqual(Set(try verify.fetch(FetchDescriptor<DailyReaction>()).map(\.id)), ["dx-o1", "dx-j1"])
    }

    // MARK: - 2. Create Circle & Invite Preserves Partner Shared + Own Slots

    func testCreateCircleAndPrepareInvitationRegistersSlotWithoutTouchingPartnerOrOwnSlots() async throws {
        let container = try makeContainer()
        try seedLibraryFixture(in: container)
        try seedDailyStream(circleID: SyncModelCoding.coupleCircleID, momentID: "dm-couple", replyID: "dr-couple", reactionID: "dx-couple", in: container)

        let storeFolder = dir("create-store")
        let settingsStore = try SyncStateStore(folder: storeFolder)
        let originalSettings = SyncStateStore.Settings(
            scope: .selectedTrips(["trip-couple-1"]),
            partnerAccountID: "acct-partner",
            zoneName: SyncStateStore.defaultZoneName,
            role: .owner,
            zoneOwnerName: "acct-me",
            sharingSince: t0
        )
        try settingsStore.saveSettings(originalSettings)

        let accounts = SyncAccountMap(currentAccountID: "acct-me", partnerAccountID: "acct-partner")
        let sharedZone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let ownZone = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let ownKey = Data(repeating: 0x44, count: 32)
        let privEngine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                .init(kind: .partnerShared, zoneID: sharedZone, stateFolder: dir("cr-shared")),
                .init(kind: .own, zoneID: ownZone, stateFolder: dir("cr-own"), recordNameKey: ownKey)
            ],
            excludedZoneIDs: [CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: dir("cr-previews")),
            dailyCirclesEnabled: { true }
        )

        await privEngine.testApplyFetched(modifications: [try makeSharedTripCK(id: "trip-couple-1", name: "Lisbon", zoneID: sharedZone)])
        let sharedKeysBefore = await privEngine.currentZoneKeys(zoneID: sharedZone)
        let ownKeysBefore = await privEngine.currentZoneKeys(zoneID: ownZone)
        let sharedZoneIDBefore = await privEngine.zoneID(for: .partnerShared)
        let ownZoneIDBefore = await privEngine.zoneID(for: .own)

        let fakeCloud = FakeCircleCloud()
        let controller = SharingController(phonePushOnly: false)
        controller.testCircleCloud = fakeCloud
        controller.testDailyCirclesEnabled = true
        controller.testConfigureAccountSwitchState(
            container: container,
            accountID: "acct-me",
            settingsStore: settingsStore,
            settings: originalSettings,
            ownZoneKey: ownKey,
            privateEngine: privEngine
        )

        let created = try await controller.createCircle(
            id: "weekend-crew",
            name: "Weekend Crew",
            kind: .group,
            iconGlyph: "sun.max",
            ownerDisplayName: "Alice"
        )
        let expectedZone = CKRecordZone.ID(zoneName: "moments-circle-weekend-crew", ownerName: CKCurrentUserDefaultName)
        XCTAssertEqual(created.circleID, "weekend-crew")
        XCTAssertEqual(created.zoneID, expectedZone)
        XCTAssertEqual(fakeCloud.createdZones.map(\.zoneID), [expectedZone])
        XCTAssertEqual(fakeCloud.createdZones.map(\.title), ["Weekend Crew"])

        // Registered circle slot exists, while partnerShared & own slots remain intact.
        let registeredZones = await privEngine.registeredZoneIDs
        let registeredCircleZones = await privEngine.registeredCircleZoneIDs
        XCTAssertEqual(registeredZones, [sharedZone, ownZone, expectedZone])
        XCTAssertEqual(registeredCircleZones, [expectedZone])
        let sharedZoneIDAfter = await privEngine.zoneID(for: .partnerShared)
        let ownZoneIDAfter = await privEngine.zoneID(for: .own)
        let sharedKeysAfter = await privEngine.currentZoneKeys(zoneID: sharedZone)
        let ownKeysAfter = await privEngine.currentZoneKeys(zoneID: ownZone)
        XCTAssertEqual(sharedZoneIDAfter, sharedZoneIDBefore)
        XCTAssertEqual(ownZoneIDAfter, ownZoneIDBefore)
        XCTAssertEqual(sharedKeysAfter, sharedKeysBefore)
        XCTAssertEqual(ownKeysAfter, ownKeysBefore)
        XCTAssertEqual(controller.phase, .shared(isOwner: true))
        XCTAssertEqual(controller.testSettingsSnapshot, originalSettings)

        // Local DailyCircle persisted accurately.
        let verify = ModelContext(container)
        let circles = try verify.fetch(FetchDescriptor<DailyCircle>())
        XCTAssertEqual(circles.count, 1)
        let circle = try XCTUnwrap(circles.first)
        XCTAssertEqual(circle.id, "weekend-crew")
        XCTAssertEqual(circle.zoneName, "moments-circle-weekend-crew")
        XCTAssertEqual(circle.zoneOwnerName, CKCurrentUserDefaultName)
        XCTAssertFalse(circle.isSharedDatabase)
        XCTAssertEqual(circle.ownerAccountID, MomentsAccount.localID)
        XCTAssertEqual(CircleMemberMap.decodeMemberNames(circle.memberNamesJSON), ["acct-me": "Alice"])

        // Prepare invitation reuses the owned circle share without creating a duplicate slot.
        let invitation = try await controller.prepareCircleInvitation(forCircleID: "weekend-crew")
        XCTAssertEqual(invitation.circleID, "weekend-crew")
        XCTAssertEqual(invitation.zoneID, expectedZone)
        XCTAssertEqual(fakeCloud.fetchedShares.count, 1)
        let circleZonesAfterInvite = await privEngine.registeredCircleZoneIDs
        XCTAssertEqual(circleZonesAfterInvite, [expectedZone])

        // Reserved / malformed IDs are always refused.
        for badID in ["", "   ", SyncModelCoding.coupleCircleID, SyncStateStore.defaultZoneName, SyncStateStore.ownZoneName, "moments-circle-nested"] {
            await XCTAssertThrowsErrorAsync(try await controller.createCircle(id: badID, name: "Bad")) { error in
                XCTAssertEqual(error as? CircleSharingError, .invalidCircleID)
            }
        }

        // CloudKit failure during create leaves zero local rows and zero new slots.
        fakeCloud.createError = CKError(.networkUnavailable)
        await XCTAssertThrowsErrorAsync(try await controller.createCircle(id: "failed-circle", name: "Offline")) { _ in }
        let circlesAfterFail = try ModelContext(container).fetch(FetchDescriptor<DailyCircle>())
        XCTAssertEqual(circlesAfterFail.map(\.id), ["weekend-crew"])
        let zonesAfterFail = await privEngine.registeredCircleZoneIDs
        XCTAssertEqual(zonesAfterFail, [expectedZone])
    }

    // MARK: - 3. Accept Circle Invitation Via #617 Routing Hook Leaves Partner Share Intact

    func testAcceptCircleInvitationViaPrefixHookRegistersSharedSlotWithoutTouchingCoupleShare() async throws {
        // Case A: Couple share owner (sharedEngine initially nil) accepts a friend's circle invite.
        let containerA = try makeContainer()
        try seedLibraryFixture(in: containerA)
        let storeA = try SyncStateStore(folder: dir("accept-owner-store"))
        let ownerSettings = SyncStateStore.Settings(
            scope: .selectedTrips(["trip-couple-1"]),
            partnerAccountID: "acct-partner",
            zoneName: SyncStateStore.defaultZoneName,
            role: .owner,
            zoneOwnerName: "acct-me",
            sharingSince: t0
        )
        try storeA.saveSettings(ownerSettings)
        let accountsA = SyncAccountMap(currentAccountID: "acct-me", partnerAccountID: "acct-partner")
        let sharedZoneA = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let ownZoneA = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let ownKey = Data(repeating: 0x55, count: 32)
        let privEngineA = try CloudSyncEngine.makeForTesting(
            container: containerA,
            scope: .privateDatabase,
            zones: [
                .init(kind: .partnerShared, zoneID: sharedZoneA, stateFolder: dir("accA-shared")),
                .init(kind: .own, zoneID: ownZoneA, stateFolder: dir("accA-own"), recordNameKey: ownKey)
            ],
            excludedZoneIDs: [CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)],
            accounts: accountsA,
            previews: SharedPreviewFiles(folder: dir("accA-previews")),
            dailyCirclesEnabled: { true }
        )
        let fakeCloudA = FakeCircleCloud()
        let controllerA = SharingController(phonePushOnly: false)
        controllerA.testCircleCloud = fakeCloudA
        controllerA.testDailyCirclesEnabled = true
        controllerA.testConfigureAccountSwitchState(
            container: containerA,
            accountID: "acct-me",
            settingsStore: storeA,
            settings: ownerSettings,
            ownZoneKey: ownKey,
            privateEngine: privEngineA
        )
        controllerA.testConfigureExitProblem(.unsent(2), lastError: "2 changes pending", lastErrorCode: nil)

        var partnerAcceptCalls = 0
        let inviteA = SharingController.IncomingInvitation(
            zoneName: "moments-circle-coffee-club",
            zoneOwnerName: "_friendAlice",
            ownerAccountID: "_friendAlice",
            sharingSince: t0,
            shareTitle: "Coffee Club"
        )
        let outcome = await controllerA.routeAndAccept(
            inviteA,
            dailyCirclesEnabled: true,
            acceptCloudShare: { partnerAcceptCalls += 1 },
            refreshAccountAfterAccept: { XCTFail("must not run couple account refresh") },
            rebuildAndSync: { _ in XCTFail("must not rebuild couple engines") }
        )

        XCTAssertEqual(outcome, .routedToCircleHook(circleID: "coffee-club", zoneName: "moments-circle-coffee-club"))
        XCTAssertEqual(partnerAcceptCalls, 0)
        XCTAssertEqual(fakeCloudA.acceptedCount, 1)
        XCTAssertEqual(controllerA.phase, .shared(isOwner: true))
        XCTAssertEqual(controllerA.testSettingsSnapshot, ownerSettings)
        XCTAssertEqual(storeA.loadSettings(), ownerSettings)
        XCTAssertEqual(controllerA.exitProblem, .unsent(2))
        XCTAssertEqual(controllerA.lastError, "2 changes pending")
        XCTAssertNil(controllerA.joining)

        let createdSharedEngineA = try XCTUnwrap(controllerA.testSharedEngine)
        let sharedScopeA = await createdSharedEngineA.scope
        XCTAssertEqual(sharedScopeA, .sharedDatabase)
        let expectedZoneA = CKRecordZone.ID(zoneName: "moments-circle-coffee-club", ownerName: "_friendAlice")
        let sharedZonesA = await createdSharedEngineA.registeredZoneIDs
        XCTAssertEqual(sharedZonesA, [expectedZoneA])
        let privZonesA = await privEngineA.registeredZoneIDs
        XCTAssertEqual(privZonesA, [sharedZoneA, ownZoneA])

        let savedCircleA = try XCTUnwrap(ModelContext(containerA).fetch(FetchDescriptor<DailyCircle>()).first)
        XCTAssertEqual(savedCircleA.id, "coffee-club")
        XCTAssertTrue(savedCircleA.isSharedDatabase)
        XCTAssertEqual(savedCircleA.zoneOwnerName, "_friendAlice")
        XCTAssertEqual(savedCircleA.name, "Coffee Club")

        // Case B: Couple share participant (sharedEngine already hosts partnerShared) accepts a circle invite.
        let containerB = try makeContainer()
        let storeB = try SyncStateStore(folder: dir("accept-partner-store"))
        let partnerSettings = SyncStateStore.Settings(
            scope: .wholeLibrary,
            partnerAccountID: "_coupleOwner",
            zoneName: SyncStateStore.defaultZoneName,
            role: .participant,
            zoneOwnerName: "_coupleOwner",
            sharingSince: t0
        )
        try storeB.saveSettings(partnerSettings)
        let partnerSharedZone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: "_coupleOwner")
        let sharedEngineB = try CloudSyncEngine.makeForTesting(
            container: containerB,
            scope: .sharedDatabase,
            zones: [.init(kind: .partnerShared, zoneID: partnerSharedZone, stateFolder: dir("accB-shared"))],
            accounts: SyncAccountMap(currentAccountID: "_partnerMe", partnerAccountID: "_coupleOwner"),
            previews: SharedPreviewFiles(folder: dir("accB-previews")),
            dailyCirclesEnabled: { true }
        )
        await sharedEngineB.testApplyFetched(modifications: [try makeSharedTripCK(id: "t-couple-keep", name: "Keep", zoneID: partnerSharedZone)])
        let partnerKeysBefore = await sharedEngineB.currentZoneKeys(zoneID: partnerSharedZone)

        let fakeCloudB = FakeCircleCloud()
        let controllerB = SharingController(phonePushOnly: false)
        controllerB.testCircleCloud = fakeCloudB
        controllerB.testDailyCirclesEnabled = true
        controllerB.testConfigureAccountSwitchState(
            container: containerB,
            accountID: "_partnerMe",
            settingsStore: storeB,
            settings: partnerSettings,
            sharedEngine: sharedEngineB
        )

        let acceptedID = try await controllerB.acceptCircleInvitation(
            .init(zoneName: "moments-circle-hiking", zoneOwnerName: "_friendBob", ownerAccountID: "_friendBob", shareTitle: "Hiking")
        )
        XCTAssertEqual(acceptedID, "hiking")
        let expectedZoneB = CKRecordZone.ID(zoneName: "moments-circle-hiking", ownerName: "_friendBob")
        let zonesB = await sharedEngineB.registeredZoneIDs
        XCTAssertEqual(zonesB, [partnerSharedZone, expectedZoneB])
        let partnerKeysAfter = await sharedEngineB.currentZoneKeys(zoneID: partnerSharedZone)
        XCTAssertEqual(partnerKeysAfter, partnerKeysBefore)
        XCTAssertEqual(controllerB.phase, .shared(isOwner: false))
        XCTAssertEqual(controllerB.testSettingsSnapshot, partnerSettings)
    }

    // MARK: - 4. Remove Member, Leave, Dissolve & Remote zoneNotFound Isolation

    func testRemoveMemberLeaveDissolveAndRemoteZoneNotFoundIsolateCircleData() async throws {
        let container = try makeContainer()
        try seedLibraryFixture(in: container)
        try seedDailyStream(circleID: SyncModelCoding.coupleCircleID, momentID: "dm-couple", replyID: "dr-couple", reactionID: "dx-couple", in: container)

        let storeFolder = dir("lifecycle-store")
        let settingsStore = try SyncStateStore(folder: storeFolder)
        let partnerSettings = SyncStateStore.Settings(
            scope: .wholeLibrary,
            partnerAccountID: "_coupleOwner",
            zoneName: SyncStateStore.defaultZoneName,
            role: .participant,
            zoneOwnerName: "_coupleOwner",
            sharingSince: t0
        )
        try settingsStore.saveSettings(partnerSettings)

        let accounts = SyncAccountMap(currentAccountID: "_meAccount", partnerAccountID: "_coupleOwner")
        let coupleZone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: "_coupleOwner")
        let ownZone = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let ownKey = Data(repeating: 0x66, count: 32)

        let privEngine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [.init(kind: .own, zoneID: ownZone, stateFolder: dir("lc-own"), recordNameKey: ownKey)],
            excludedZoneIDs: [CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: dir("lc-priv-previews")),
            dailyCirclesEnabled: { true }
        )
        let sharedEngine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .sharedDatabase,
            zones: [.init(kind: .partnerShared, zoneID: coupleZone, stateFolder: dir("lc-shared"))],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: dir("lc-shared-previews")),
            dailyCirclesEnabled: { true }
        )
        let coupleShareEndedCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        await sharedEngine.setShareEndedHandler { coupleShareEndedCount.withLock { $0 += 1 } }
        await sharedEngine.testApplyFetched(modifications: [try makeSharedTripCK(id: "trip-couple-1", name: "Lisbon", zoneID: coupleZone)])
        let coupleKeysBefore = await sharedEngine.currentZoneKeys(zoneID: coupleZone)

        let fakeCloud = FakeCircleCloud()
        let controller = SharingController(phonePushOnly: false)
        controller.testCircleCloud = fakeCloud
        controller.testDailyCirclesEnabled = true
        controller.testConfigureAccountSwitchState(
            container: container,
            accountID: "_meAccount",
            settingsStore: settingsStore,
            settings: partnerSettings,
            ownZoneKey: ownKey,
            privateEngine: privEngine,
            sharedEngine: sharedEngine
        )
        await controller.testWireCircleZoneEndedHandlers()

        // Create two owned circles and accept three invited circles.
        _ = try await controller.createCircle(id: "owned-keep", name: "Owned Keep", ownerDisplayName: "Me")
        let dissolveCreated = try await controller.createCircle(id: "owned-dissolve", name: "Owned Dissolve", ownerDisplayName: "Me")
        _ = try await controller.acceptCircleInvitation(.init(zoneName: "moments-circle-joined-leave", zoneOwnerName: "_owner1", ownerAccountID: "_owner1"))
        _ = try await controller.acceptCircleInvitation(.init(zoneName: "moments-circle-joined-remote", zoneOwnerName: "_owner2", ownerAccountID: "_owner2"))
        _ = try await controller.acceptCircleInvitation(.init(zoneName: "moments-circle-joined-keep", zoneOwnerName: "_owner3", ownerAccountID: "_owner3"))

        // Seed members on owned-keep and daily rows across all 5 circles.
        let seedCtx = ModelContext(container)
        let ownedKeep = try XCTUnwrap(seedCtx.fetch(FetchDescriptor<DailyCircle>(predicate: #Predicate { $0.id == "owned-keep" })).first)
        ownedKeep.memberNamesJSON = CircleMemberMap.encodeMemberNames(["_meAccount": "Me", "_bob": "Bob", "_carol": "Carol"])
        try seedCtx.save()
        fakeCloud.participantsByZone[CKRecordZone.ID(zoneName: "moments-circle-owned-keep", ownerName: CKCurrentUserDefaultName)] = ["_bob", "_carol"]

        for cid in ["owned-keep", "owned-dissolve", "joined-leave", "joined-remote", "joined-keep"] {
            try seedDailyStream(circleID: cid, momentID: "dm-\(cid)", replyID: "dr-\(cid)", reactionID: "dx-\(cid)", in: container)
        }

        // 4a. Owner removes _bob from owned-keep; _carol & posts stay, owner cannot remove self.
        try await controller.removeCircleMember(accountID: "_bob", fromCircleID: "owned-keep")
        let updatedOwnedKeep = try XCTUnwrap(ModelContext(container).fetch(FetchDescriptor<DailyCircle>(predicate: #Predicate { $0.id == "owned-keep" })).first)
        XCTAssertEqual(CircleMemberMap.decodeMemberNames(updatedOwnedKeep.memberNamesJSON), ["_meAccount": "Me", "_carol": "Carol"])
        await XCTAssertThrowsErrorAsync(try await controller.removeCircleMember(accountID: "_meAccount", fromCircleID: "owned-keep")) { error in
            XCTAssertEqual(error as? CircleSharingError, .cannotRemoveOwner)
        }
        await XCTAssertThrowsErrorAsync(try await controller.removeCircleMember(accountID: "_owner3", fromCircleID: "joined-keep")) { error in
            XCTAssertEqual(error as? CircleSharingError, .notOwner)
        }

        // 4b. Participant leaves joined-leave (offline first preserves everything, then succeeds).
        fakeCloud.leaveError = CKError(.networkUnavailable)
        await XCTAssertThrowsErrorAsync(try await controller.leaveCircle(circleID: "joined-leave")) { _ in }
        let joinedLeaveStillPresent = try ModelContext(container).fetch(FetchDescriptor<DailyCircle>(predicate: #Predicate { $0.id == "joined-leave" }))
        XCTAssertEqual(joinedLeaveStillPresent.count, 1)

        fakeCloud.leaveError = nil
        try await controller.leaveCircle(circleID: "joined-leave")
        await XCTAssertThrowsErrorAsync(try await controller.leaveCircle(circleID: "owned-keep")) { error in
            XCTAssertEqual(error as? CircleSharingError, .cannotLeaveOwnedCircle)
        }

        // 4c. Owner dissolves owned-dissolve (offline first rolls back pending deletion, then succeeds).
        fakeCloud.deleteZoneError = CKError(.serviceUnavailable)
        await XCTAssertThrowsErrorAsync(try await controller.dissolveCircle(circleID: "owned-dissolve")) { _ in }
        let dissolveStillRegistered = await privEngine.registeredCircleZoneIDs.contains(dissolveCreated.zoneID)
        XCTAssertTrue(dissolveStillRegistered)

        fakeCloud.deleteZoneError = nil
        try await controller.dissolveCircle(circleID: "owned-dissolve")

        // 4d. Remote owner deletes joined-remote after initial sync -> participant receives zoneNotFound on sharedEngine.
        let remoteGoneZone = CKRecordZone.ID(zoneName: "moments-circle-joined-remote", ownerName: "_owner2")
        await sharedEngine.testApplyFetched(modifications: [try makeCircleMetaCK(circleID: "joined-remote", name: "Remote", ownerAccountID: "_owner2", zoneID: remoteGoneZone)])
        await sharedEngine.testSimulateZoneNotFound(.zoneNotFound, forZoneID: remoteGoneZone)
        // Allow the async Task in setCircleZoneEndedHandler to settle.
        for _ in 0..<40 {
            let remaining = await sharedEngine.registeredCircleZoneIDs
            if !remaining.contains(remoteGoneZone) { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        // Verify slots: only surviving circles remain; partnerShared & own are untouched.
        let finalPrivCircles = await privEngine.registeredCircleZoneIDs
        XCTAssertEqual(finalPrivCircles, [CKRecordZone.ID(zoneName: "moments-circle-owned-keep", ownerName: CKCurrentUserDefaultName)])
        let finalSharedCircles = await sharedEngine.registeredCircleZoneIDs
        XCTAssertEqual(finalSharedCircles, [CKRecordZone.ID(zoneName: "moments-circle-joined-keep", ownerName: "_owner3")])
        let finalOwnZone = await privEngine.zoneID(for: .own)
        let finalCoupleZone = await sharedEngine.zoneID(for: .partnerShared)
        let coupleKeysAfter = await sharedEngine.currentZoneKeys(zoneID: coupleZone)
        XCTAssertEqual(finalOwnZone, ownZone)
        XCTAssertEqual(finalCoupleZone, coupleZone)
        XCTAssertEqual(coupleKeysAfter, coupleKeysBefore)
        XCTAssertEqual(coupleShareEndedCount.withLock { $0 }, 0, "circle zoneNotFound must never end partner share")
        XCTAssertEqual(controller.phase, .shared(isOwner: false))
        XCTAssertEqual(controller.testSettingsSnapshot, partnerSettings)

        // Verify SwiftData: dissolved/left/remotely-ended circles' daily rows are gone;
        // surviving circles, couple daily stream, and all library records are intact.
        let verify = ModelContext(container)
        XCTAssertEqual(Set(try verify.fetch(FetchDescriptor<DailyCircle>()).map(\.id)), ["owned-keep", "joined-keep"])
        XCTAssertEqual(
            Set(try verify.fetch(FetchDescriptor<DailyMoment>()).map(\.id)),
            ["dm-couple", "dm-owned-keep", "dm-joined-keep"]
        )
        XCTAssertEqual(
            Set(try verify.fetch(FetchDescriptor<DailyReply>()).map(\.id)),
            ["dr-couple", "dr-owned-keep", "dr-joined-keep"]
        )
        XCTAssertEqual(
            Set(try verify.fetch(FetchDescriptor<DailyReaction>()).map(\.id)),
            ["dx-couple", "dx-owned-keep", "dx-joined-keep"]
        )
        XCTAssertEqual(try verify.fetch(FetchDescriptor<Trip>()).map(\.id), ["trip-couple-1"])
        XCTAssertEqual(try verify.fetch(FetchDescriptor<MediaItem>()).map(\.id), ["media-couple-1"])
        XCTAssertEqual(try verify.fetch(FetchDescriptor<Memory>()).map(\.id), ["mem-couple-1"])
        XCTAssertEqual(try verify.fetch(FetchDescriptor<Comment>()).map(\.id), ["comment-couple-1"])
        XCTAssertEqual(try verify.fetch(FetchDescriptor<Person>()).map(\.id), ["person-own-1"])
    }

    // MARK: - 5. Direct-Read zoneNotFound Cleans Only That Circle

    func testDirectReadZoneNotFoundTriggersRemoteCircleCleanupWithoutEndingPartnerShare() async throws {
        let container = try makeContainer()
        let storeFolder = dir("dr-cleanup-store")
        let settingsStore = try SyncStateStore(folder: storeFolder)
        let partnerSettings = SyncStateStore.Settings(
            scope: .wholeLibrary,
            partnerAccountID: "_coupleOwner",
            zoneName: SyncStateStore.defaultZoneName,
            role: .participant,
            zoneOwnerName: "_coupleOwner",
            sharingSince: t0
        )
        try settingsStore.saveSettings(partnerSettings)

        let coupleZone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: "_coupleOwner")
        let sharedEngine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .sharedDatabase,
            zones: [.init(kind: .partnerShared, zoneID: coupleZone, stateFolder: dir("dr-shared"))],
            accounts: SyncAccountMap(currentAccountID: "_me", partnerAccountID: "_coupleOwner"),
            previews: SharedPreviewFiles(folder: dir("dr-previews")),
            dailyCirclesEnabled: { true }
        )
        let partnerEnded = OSAllocatedUnfairLock<Int>(initialState: 0)
        await sharedEngine.setShareEndedHandler { partnerEnded.withLock { $0 += 1 } }

        let fakeCloud = FakeCircleCloud()
        let controller = SharingController(phonePushOnly: false)
        controller.testCircleCloud = fakeCloud
        controller.testDailyCirclesEnabled = true
        controller.testConfigureAccountSwitchState(
            container: container,
            accountID: "_me",
            settingsStore: settingsStore,
            settings: partnerSettings,
            sharedEngine: sharedEngine
        )
        await controller.testWireCircleZoneEndedHandlers()

        _ = try await controller.acceptCircleInvitation(.init(zoneName: "moments-circle-dr-gone", zoneOwnerName: "_friendX", ownerAccountID: "_friendX"))
        try seedDailyStream(circleID: "dr-gone", momentID: "dm-dr-gone", replyID: "dr-dr-gone", reactionID: "dx-dr-gone", in: container)
        let goneZone = CKRecordZone.ID(zoneName: "moments-circle-dr-gone", ownerName: "_friendX")
        await sharedEngine.testApplyFetched(modifications: [try makeCircleMetaCK(circleID: "dr-gone", name: "DR Gone", ownerAccountID: "_friendX", zoneID: goneZone)])

        await sharedEngine.testConfigureDirectRead(
            policy: .init(maxZonesPerBatch: 3, interBatchDelay: 0, defaultRetryAfter: 5, maxRetriesPerZone: 1, maxSingleBackoff: 60),
            now: { [t0] in t0 },
            sleep: { _ in },
            handler: { zoneID, _ in zoneID == goneZone ? CKError(.zoneNotFound) : nil }
        )
        _ = await sharedEngine.readZoneDirectly()

        for _ in 0..<40 {
            let remaining = await sharedEngine.registeredCircleZoneIDs
            if !remaining.contains(goneZone) { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let remainingZones = await sharedEngine.registeredCircleZoneIDs
        XCTAssertTrue(remainingZones.isEmpty)
        XCTAssertEqual(partnerEnded.withLock { $0 }, 0)
        XCTAssertEqual(controller.phase, .shared(isOwner: false))
        XCTAssertTrue(try ModelContext(container).fetch(FetchDescriptor<DailyCircle>()).isEmpty)
        XCTAssertTrue(try ModelContext(container).fetch(FetchDescriptor<DailyMoment>()).isEmpty)
    }

    // MARK: - 6. Zero Identity Information In Logs

    func testCircleLifecycleLogsContainZeroIdentityInformation() async throws {
        let canaries = [
            "_canarySelfAccount772",
            "_canaryOwnerRecord991",
            "_canaryRemovedMember883",
            "canary-circle-owned-554",
            "canary-circle-joined-665",
            "CanarySecretGroupTitle",
            "CanaryPrivateDisplayName"
        ]

        let container = try makeContainer()
        let storeFolder = dir("log-audit-store")
        let settingsStore = try SyncStateStore(folder: storeFolder)
        let accounts = SyncAccountMap(currentAccountID: "_canarySelfAccount772", partnerAccountID: nil)
        let ownZone = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let ownKey = Data(repeating: 0x77, count: 32)
        let privEngine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [.init(kind: .own, zoneID: ownZone, stateFolder: dir("la-own"), recordNameKey: ownKey)],
            excludedZoneIDs: [CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: dir("la-previews")),
            dailyCirclesEnabled: { true }
        )

        let fakeCloud = FakeCircleCloud()
        let controller = SharingController(phonePushOnly: false)
        controller.testCircleCloud = fakeCloud
        controller.testConfigureAccountSwitchState(
            container: container,
            accountID: "_canarySelfAccount772",
            settingsStore: settingsStore,
            settings: SyncStateStore.Settings(),
            ownZoneKey: ownKey,
            privateEngine: privEngine
        )

        let baselineEvents = MomentsLog.journal.recent

        // Flag-off refusals
        controller.testDailyCirclesEnabled = false
        _ = try? await controller.createCircle(id: "canary-circle-owned-554", name: "CanarySecretGroupTitle")
        _ = try? await controller.prepareCircleInvitation(forCircleID: "canary-circle-owned-554")
        _ = try? await controller.acceptCircleInvitation(
            .init(zoneName: "moments-circle-canary-circle-joined-665", zoneOwnerName: "_canaryOwnerRecord991", ownerAccountID: "_canaryOwnerRecord991")
        )
        _ = try? await controller.removeCircleMember(accountID: "_canaryRemovedMember883", fromCircleID: "canary-circle-owned-554")
        _ = try? await controller.leaveCircle(circleID: "canary-circle-joined-665")
        _ = try? await controller.dissolveCircle(circleID: "canary-circle-owned-554")

        // Flag-on full lifecycle
        controller.testDailyCirclesEnabled = true
        let created = try await controller.createCircle(
            id: "canary-circle-owned-554",
            name: "CanarySecretGroupTitle",
            ownerDisplayName: "CanaryPrivateDisplayName"
        )
        fakeCloud.participantsByZone[created.zoneID] = ["_canaryRemovedMember883"]
        _ = try await controller.prepareCircleInvitation(forCircleID: "canary-circle-owned-554")
        try await controller.removeCircleMember(accountID: "_canaryRemovedMember883", fromCircleID: "canary-circle-owned-554")
        _ = try await controller.acceptCircleInvitation(
            .init(
                zoneName: "moments-circle-canary-circle-joined-665",
                zoneOwnerName: "_canaryOwnerRecord991",
                ownerAccountID: "_canaryOwnerRecord991",
                shareTitle: "CanarySecretGroupTitle"
            )
        )
        try await controller.leaveCircle(circleID: "canary-circle-joined-665")
        try await controller.dissolveCircle(circleID: "canary-circle-owned-554")

        let allEvents = MomentsLog.journal.recent
        let newEvents = Array(allEvents.dropFirst(baselineEvents.count))
        XCTAssertGreaterThanOrEqual(newEvents.count, 10, "expected fixed circle lifecycle events in journal")

        for event in newEvents {
            if event.name.hasPrefix("circle-") {
                XCTAssertNil(event.idPrefix, "circle event \(event.name) must not log an id prefix")
            }
            let lines = [event.codeLine, event.line].joined(separator: "\n")
            for canary in canaries {
                XCTAssertFalse(lines.contains(canary), "log leaked identity/canary string \(canary): \(lines)")
                let prefix = String(canary.prefix(8))
                XCTAssertFalse(lines.contains(prefix), "log leaked canary prefix \(prefix): \(lines)")
            }
        }
    }

    // MARK: - 7. Group 1 Regression: Cross-Account Isolation & Shared Engine Teardown

    func testAccountSwitchIsolatesPersistedCirclesAndBlocksCrossAccountMutations() async throws {
        let container = try makeContainer()
        let root = dir("acct-switch-root")
        let folderA = SyncStateStore.accountFolder(root: root, accountID: "_acctA")
        let folderB = SyncStateStore.accountFolder(root: root, accountID: "_acctB")
        let storeA = try SyncStateStore(folder: folderA)
        let storeB = try SyncStateStore(folder: folderB)

        let fakeCloud = FakeCircleCloud()
        let controller = SharingController(phonePushOnly: false)
        controller.testCircleCloud = fakeCloud
        controller.testDailyCirclesEnabled = true
        controller.testConfigureAccountSwitchState(
            container: container,
            accountID: "_acctA",
            settingsStore: storeA,
            settings: SyncStateStore.Settings()
        )

        let ownedA = try await controller.createCircle(id: "acctA-owned", name: "A Owned", ownerDisplayName: "Alice")
        _ = try await controller.acceptCircleInvitation(
            .init(zoneName: "moments-circle-acctA-joined", zoneOwnerName: "_friendOfA", ownerAccountID: "_friendOfA", shareTitle: "A Joined")
        )
        try seedDailyStream(circleID: "acctA-owned", momentID: "dm-a-own", replyID: "dr-a-own", reactionID: "dx-a-own", in: container)
        try seedDailyStream(circleID: "acctA-joined", momentID: "dm-a-join", replyID: "dr-a-join", reactionID: "dx-a-join", in: container)

        let regsA = controller.testPersistedCircleRegistrations(folder: folderA)
        XCTAssertEqual(regsA.privateZoneIDs, [ownedA.zoneID])
        XCTAssertEqual(regsA.sharedZoneIDs, [CKRecordZone.ID(zoneName: "moments-circle-acctA-joined", ownerName: "_friendOfA")])

        // Switch Mac library to Account B.
        controller.testConfigureAccountSwitchState(
            container: container,
            accountID: "_acctB",
            settingsStore: storeB,
            settings: SyncStateStore.Settings()
        )

        let regsB = controller.testPersistedCircleRegistrations(folder: folderB)
        XCTAssertTrue(regsB.privateZoneIDs.isEmpty, "Account A owned circles must never register under Account B")
        XCTAssertTrue(regsB.sharedZoneIDs.isEmpty, "Account A joined circles must never register under Account B")

        let callsBeforeB = fakeCloud.totalCallCount
        await XCTAssertThrowsErrorAsync(try await controller.prepareCircleInvitation(forCircleID: "acctA-owned")) { error in
            XCTAssertEqual(error as? CircleSharingError, .circleNotFound)
        }
        await XCTAssertThrowsErrorAsync(try await controller.removeCircleMember(accountID: "_bob", fromCircleID: "acctA-owned")) { error in
            XCTAssertEqual(error as? CircleSharingError, .circleNotFound)
        }
        await XCTAssertThrowsErrorAsync(try await controller.dissolveCircle(circleID: "acctA-owned")) { error in
            XCTAssertEqual(error as? CircleSharingError, .circleNotFound)
        }
        await XCTAssertThrowsErrorAsync(try await controller.leaveCircle(circleID: "acctA-joined")) { error in
            XCTAssertEqual(error as? CircleSharingError, .circleNotFound)
        }
        XCTAssertEqual(fakeCloud.totalCallCount, callsBeforeB, "Account B must not issue CloudKit calls for Account A circles")

        // Simulated remote zoneNotFound under Account B must not purge Account A's SwiftData rows.
        let purgedUnderB = await controller.handleRemoteCircleZoneEnded(
            circleID: "acctA-joined",
            zoneID: CKRecordZone.ID(zoneName: "moments-circle-acctA-joined", ownerName: "_friendOfA"),
            isSharedDatabase: true
        )
        XCTAssertEqual(purgedUnderB, 0)

        let verify = ModelContext(container)
        XCTAssertEqual(Set(try verify.fetch(FetchDescriptor<DailyCircle>()).map(\.id)), ["acctA-owned", "acctA-joined"])
        XCTAssertEqual(Set(try verify.fetch(FetchDescriptor<DailyMoment>()).map(\.id)), ["dm-a-own", "dm-a-join"])

        // Switching back to Account A restores its circle registrations intact.
        controller.testConfigureAccountSwitchState(
            container: container,
            accountID: "_acctA",
            settingsStore: storeA,
            settings: SyncStateStore.Settings()
        )
        let regsRestoredA = controller.testPersistedCircleRegistrations(folder: folderA)
        XCTAssertEqual(regsRestoredA.privateZoneIDs, [ownedA.zoneID])
        XCTAssertEqual(regsRestoredA.sharedZoneIDs, [CKRecordZone.ID(zoneName: "moments-circle-acctA-joined", ownerName: "_friendOfA")])
    }

    func testResetStaleParticipantStateAndForgetSyncingPreserveCircleBasesWhileClearingStaleEngineState() async throws {
        let container = try makeContainer()
        let accountFolder = dir("teardown-account")
        let settingsStore = try SyncStateStore(folder: accountFolder)
        let partnerSettings = SyncStateStore.Settings(
            scope: .wholeLibrary,
            partnerAccountID: "_coupleOwner",
            zoneName: SyncStateStore.defaultZoneName,
            role: .participant,
            zoneOwnerName: "_coupleOwner",
            sharingSince: t0
        )
        try settingsStore.saveSettings(partnerSettings)

        let coupleZone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: "_coupleOwner")
        let circleZone = CKRecordZone.ID(zoneName: SyncStateStore.circleZoneName(for: "coexist-circle"), ownerName: "_friendZ")
        let participantFolder = SyncStateStore.engineFolder(accountFolder: accountFolder, role: .participant)
        let circleFolder = SyncStateStore.circleEngineFolder(accountFolder: accountFolder, circleID: "coexist-circle")

        // Seed persisted base, pending change, and cached engine-shared.state on both participant and circle folders.
        let coupleKey = SyncRecordKey(.trip, "t-old-couple")
        let circleKey = SyncRecordKey(.dailyMoment, "dm-coexist-1")
        let participantState = try SyncStateStore(folder: participantFolder)
        participantState.setBase(SyncRecord(type: .trip, id: "t-old-couple"), recordName: SyncRecordName.make(type: .trip, id: "t-old-couple"), systemFields: Data("cf".utf8))
        try participantState.flushBases()
        try participantState.saveEngineState(Data("stale-couple-token".utf8), for: .sharedDatabase)

        let circleState = try SyncStateStore(folder: circleFolder)
        circleState.setBase(SyncRecord(type: .dailyMoment, id: "dm-coexist-1"), recordName: SyncRecordName.make(type: .dailyMoment, id: "dm-coexist-1"), systemFields: Data("df".utf8))
        try circleState.flushBases()
        var pendingQueue = SyncPendingQueue()
        pendingQueue.enqueueSave(circleKey)
        try circleState.savePending(pendingQueue)
        try circleState.saveEngineState(Data("stale-couple-token".utf8), for: .sharedDatabase)

        // Part A: resetStaleParticipantStateIfNeeded preserves friend circle bases/pending and clears stale engine-shared.state.
        let sharedEngineA = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .sharedDatabase,
            zones: [
                .init(kind: .partnerShared, zoneID: coupleZone, stateFolder: participantFolder),
                .init(kind: .circle(id: "coexist-circle"), zoneID: circleZone, stateFolder: circleFolder)
            ],
            accounts: SyncAccountMap(currentAccountID: "_me", partnerAccountID: "_coupleOwner"),
            previews: SharedPreviewFiles(folder: dir("td-previews-a")),
            dailyCirclesEnabled: { true }
        )
        let controllerA = SharingController(phonePushOnly: false)
        controllerA.testDailyCirclesEnabled = true
        controllerA.testConfigureAccountSwitchState(
            container: container,
            accountID: "_me",
            settingsStore: settingsStore,
            settings: partnerSettings,
            sharedEngine: sharedEngineA
        )

        try await controllerA.resetStaleParticipantStateIfNeeded(
            store: settingsStore,
            newZoneOwnerName: "_newCoupleOwner",
            newSharingSince: t0.addingTimeInterval(3600)
        )

        XCTAssertTrue(try SyncStateStore(folder: participantFolder).allBaseKeys().isEmpty, "stale partner bases must be cleared")
        let reloadedAfterReset = try SyncStateStore(folder: circleFolder)
        XCTAssertEqual(reloadedAfterReset.allBaseKeys(), [circleKey], "friend circle bases must survive partner share reset")
        XCTAssertTrue(reloadedAfterReset.loadPending().hasPendingSave(circleKey), "friend circle pending queue must survive partner share reset")
        XCTAssertNil(reloadedAfterReset.engineState(for: .sharedDatabase), "stale engine-shared.state must be cleared from circle folder")

        // Part B: forgetSyncing (leaving couple share) clears participant/ and stale engine-shared.state on circle folder while preserving circle bases/pending.
        let participantState2 = try SyncStateStore(folder: participantFolder)
        participantState2.setBase(SyncRecord(type: .trip, id: "t-old-couple"), recordName: SyncRecordName.make(type: .trip, id: "t-old-couple"), systemFields: Data("cf2".utf8))
        try participantState2.flushBases()
        try SyncStateStore(folder: circleFolder).saveEngineState(Data("stale-couple-token-2".utf8), for: .sharedDatabase)
        let sharedEngineB = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .sharedDatabase,
            zones: [
                .init(kind: .partnerShared, zoneID: coupleZone, stateFolder: participantFolder),
                .init(kind: .circle(id: "coexist-circle"), zoneID: circleZone, stateFolder: circleFolder)
            ],
            accounts: SyncAccountMap(currentAccountID: "_me", partnerAccountID: "_coupleOwner"),
            previews: SharedPreviewFiles(folder: dir("td-previews-b")),
            dailyCirclesEnabled: { true }
        )
        let controllerB = SharingController(phonePushOnly: false)
        controllerB.testDailyCirclesEnabled = true
        controllerB.testConfigureAccountSwitchState(
            container: container,
            accountID: "_me",
            settingsStore: settingsStore,
            settings: partnerSettings,
            sharedEngine: sharedEngineB
        )

        await controllerB.testForgetSyncing(removingReceived: false)

        XCTAssertFalse(try SyncStateStore(folder: participantFolder).allBaseKeys().contains(coupleKey))
        let reloadedAfterForget = try SyncStateStore(folder: circleFolder)
        XCTAssertEqual(reloadedAfterForget.allBaseKeys(), [circleKey], "friend circle bases must survive leaving couple share")
        XCTAssertTrue(reloadedAfterForget.loadPending().hasPendingSave(circleKey), "friend circle pending queue must survive leaving couple share")
        XCTAssertNil(reloadedAfterForget.engineState(for: .sharedDatabase), "stale engine-shared.state must be cleared after forgetSyncing")
    }

    // MARK: - 8. Group 2 Regression: Transient zoneNotFound Guard (iPhone Owner & Fresh Participant)

    func testPhoneOwnerAndFreshParticipantIgnoreTransientZoneNotFoundUntilConfirmedGone() async throws {
        // 1. iPhone owner (phonePushOnly: true, privateDatabase): empty circle ignores transient .zoneNotFound
        //    on both send and direct-read paths, while .userDeletedZone or post-base .zoneNotFound still purges.
        let phoneContainer = try makeContainer()
        let phoneStore = try SyncStateStore(folder: dir("g2-phone-store"))
        let ownZone = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let ownKey = Data(repeating: 0x88, count: 32)
        let phonePrivEngine = try CloudSyncEngine.makeForTesting(
            container: phoneContainer,
            scope: .privateDatabase,
            zones: [.init(kind: .own, zoneID: ownZone, stateFolder: dir("g2-phone-own"), phonePushOnly: true, recordNameKey: ownKey)],
            excludedZoneIDs: [CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)],
            accounts: SyncAccountMap(currentAccountID: "_phoneMe", partnerAccountID: nil),
            previews: SharedPreviewFiles(folder: dir("g2-phone-previews")),
            dailyCirclesEnabled: { true }
        )
        let phoneCloud = FakeCircleCloud()
        let phoneController = SharingController(phonePushOnly: true)
        phoneController.testCircleCloud = phoneCloud
        phoneController.testDailyCirclesEnabled = true
        phoneController.testConfigureAccountSwitchState(
            container: phoneContainer,
            accountID: "_phoneMe",
            settingsStore: phoneStore,
            settings: SyncStateStore.Settings(),
            ownZoneKey: ownKey,
            privateEngine: phonePrivEngine
        )
        await phoneController.testWireCircleZoneEndedHandlers()

        let emptyCircle = try await phoneController.createCircle(id: "phone-empty", name: "Phone Empty")
        try seedDailyStream(circleID: "phone-empty", momentID: "dm-pe", replyID: "dr-pe", reactionID: "dx-pe", in: phoneContainer)

        await phonePrivEngine.testSimulateZoneNotFound(.zoneNotFound, forZoneID: emptyCircle.zoneID)
        await phonePrivEngine.testConfigureDirectRead(
            policy: .init(maxZonesPerBatch: 3, interBatchDelay: 0, defaultRetryAfter: 5, maxRetriesPerZone: 1, maxSingleBackoff: 60),
            now: { [t0] in t0 },
            sleep: { _ in },
            handler: { zoneID, _ in zoneID == emptyCircle.zoneID ? CKError(.zoneNotFound) : nil }
        )
        _ = await phonePrivEngine.readZoneDirectly()
        try await Task.sleep(for: .milliseconds(50))

        let phoneZonesAfterTransient = await phonePrivEngine.registeredCircleZoneIDs
        XCTAssertEqual(phoneZonesAfterTransient, [emptyCircle.zoneID], "iPhone owner empty circle must survive transient zoneNotFound")
        XCTAssertEqual(try ModelContext(phoneContainer).fetch(FetchDescriptor<DailyCircle>()).map(\.id), ["phone-empty"])
        XCTAssertEqual(try ModelContext(phoneContainer).fetch(FetchDescriptor<DailyMoment>()).map(\.id), ["dm-pe"])

        // Confirmed .userDeletedZone on empty iPhone circle DOES purge.
        await phonePrivEngine.testSimulateZoneNotFound(.userDeletedZone, forZoneID: emptyCircle.zoneID)
        for _ in 0..<40 {
            let zones = await phonePrivEngine.registeredCircleZoneIDs
            if !zones.contains(emptyCircle.zoneID) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let phoneZonesAfterDelete = await phonePrivEngine.registeredCircleZoneIDs
        XCTAssertTrue(phoneZonesAfterDelete.isEmpty)
        XCTAssertTrue(try ModelContext(phoneContainer).fetch(FetchDescriptor<DailyCircle>()).isEmpty)

        // Post-base .zoneNotFound on iPhone circle DOES purge.
        let syncedPhoneCircle = try await phoneController.createCircle(id: "phone-synced", name: "Phone Synced")
        await phonePrivEngine.testApplyFetched(modifications: [try makeCircleMetaCK(circleID: "phone-synced", name: "Phone Synced", ownerAccountID: "_phoneMe", zoneID: syncedPhoneCircle.zoneID)])
        await phonePrivEngine.testSimulateZoneNotFound(.zoneNotFound, forZoneID: syncedPhoneCircle.zoneID)
        for _ in 0..<40 {
            let zones = await phonePrivEngine.registeredCircleZoneIDs
            if !zones.contains(syncedPhoneCircle.zoneID) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let phoneZonesAfterSynced = await phonePrivEngine.registeredCircleZoneIDs
        XCTAssertTrue(phoneZonesAfterSynced.isEmpty)
        XCTAssertTrue(try ModelContext(phoneContainer).fetch(FetchDescriptor<DailyCircle>()).isEmpty)

        // 2. Freshly accepted participant (sharedDatabase, no base/state/fetch): transient .zoneNotFound & network/busy
        //    must NOT purge; once a base exists (or on .userDeletedZone), dissolution purges cleanly without touching partnerShared.
        let partContainer = try makeContainer()
        let partStore = try SyncStateStore(folder: dir("g2-part-store"))
        let coupleZone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: "_coupleOwner")
        let partSharedEngine = try CloudSyncEngine.makeForTesting(
            container: partContainer,
            scope: .sharedDatabase,
            zones: [.init(kind: .partnerShared, zoneID: coupleZone, stateFolder: dir("g2-part-couple"))],
            accounts: SyncAccountMap(currentAccountID: "_partMe", partnerAccountID: "_coupleOwner"),
            previews: SharedPreviewFiles(folder: dir("g2-part-previews")),
            dailyCirclesEnabled: { true }
        )
        let coupleEnded = OSAllocatedUnfairLock<Int>(initialState: 0)
        await partSharedEngine.setShareEndedHandler { coupleEnded.withLock { $0 += 1 } }

        let partController = SharingController(phonePushOnly: false)
        partController.testCircleCloud = FakeCircleCloud()
        partController.testDailyCirclesEnabled = true
        partController.testConfigureAccountSwitchState(
            container: partContainer,
            accountID: "_partMe",
            settingsStore: partStore,
            settings: SyncStateStore.Settings(scope: .wholeLibrary, partnerAccountID: "_coupleOwner", zoneName: SyncStateStore.defaultZoneName, role: .participant, zoneOwnerName: "_coupleOwner", sharingSince: t0),
            sharedEngine: partSharedEngine
        )
        await partController.testWireCircleZoneEndedHandlers()

        _ = try await partController.acceptCircleInvitation(.init(zoneName: "moments-circle-fresh-join", zoneOwnerName: "_friendP", ownerAccountID: "_friendP"))
        let freshZone = CKRecordZone.ID(zoneName: "moments-circle-fresh-join", ownerName: "_friendP")
        try seedDailyStream(circleID: "fresh-join", momentID: "dm-fj", replyID: "dr-fj", reactionID: "dx-fj", in: partContainer)

        await partSharedEngine.testSimulateZoneNotFound(.zoneNotFound, forZoneID: freshZone)
        var nowTime = t0
        for err in [CKError(.zoneNotFound), CKError(.networkUnavailable), CKError(.zoneBusy), CKError(.requestRateLimited)] {
            nowTime = nowTime.addingTimeInterval(600)
            let snapNow = nowTime
            await partSharedEngine.testConfigureDirectRead(
                policy: .init(maxZonesPerBatch: 3, interBatchDelay: 0, defaultRetryAfter: 1, maxRetriesPerZone: 0, maxSingleBackoff: 10),
                now: { snapNow },
                sleep: { _ in },
                handler: { zoneID, _ in zoneID == freshZone ? err : nil }
            )
            _ = await partSharedEngine.readZoneDirectly()
        }
        try await Task.sleep(for: .milliseconds(50))

        let partZonesAfterTransient = await partSharedEngine.registeredCircleZoneIDs
        XCTAssertEqual(partZonesAfterTransient, [freshZone], "freshly accepted circle must survive propagation zoneNotFound and transient errors")
        XCTAssertEqual(try ModelContext(partContainer).fetch(FetchDescriptor<DailyCircle>()).map(\.id), ["fresh-join"])
        XCTAssertEqual(coupleEnded.withLock { $0 }, 0)

        // Round-2 regression A: broadcasting engine-shared.state into a fresh circle folder (.stateUpdate)
        // must NOT trick shouldEndCircleForZoneGone into purging on a propagation .zoneNotFound.
        let freshStateFolder = SyncStateStore.circleEngineFolder(accountFolder: partStore.folder, circleID: "fresh-join")
        try SyncStateStore(folder: freshStateFolder).saveEngineState(Data("broadcast-state-update".utf8), for: .sharedDatabase)
        await partSharedEngine.testSimulateZoneNotFound(.zoneNotFound, forZoneID: freshZone)
        nowTime = nowTime.addingTimeInterval(600)
        let snapAfterBroadcast = nowTime
        await partSharedEngine.testConfigureDirectRead(
            policy: .init(maxZonesPerBatch: 3, interBatchDelay: 0, defaultRetryAfter: 1, maxRetriesPerZone: 0, maxSingleBackoff: 10),
            now: { snapAfterBroadcast },
            sleep: { _ in },
            handler: { zoneID, _ in zoneID == freshZone ? CKError(.zoneNotFound) : nil }
        )
        _ = await partSharedEngine.readZoneDirectly()
        try await Task.sleep(for: .milliseconds(50))
        let zonesAfterEngineStateBroadcast = await partSharedEngine.registeredCircleZoneIDs
        XCTAssertEqual(zonesAfterEngineStateBroadcast, [freshZone], "broadcast engine-shared.state alone must not cause false dissolution on zoneNotFound")
        XCTAssertEqual(try ModelContext(partContainer).fetch(FetchDescriptor<DailyCircle>()).map(\.id), ["fresh-join"])
        XCTAssertEqual(try ModelContext(partContainer).fetch(FetchDescriptor<DailyMoment>()).map(\.id), ["dm-fj"])
        XCTAssertEqual(coupleEnded.withLock { $0 }, 0)

        // Round-2 regression B: an empty circle with a server-confirmed directReadToken (expired or saved)
        // and fetchedSinceStart == false, empty allBaseKeys MUST still clean up on .zoneNotFound without touching partnerShared.
        _ = try await partController.acceptCircleInvitation(.init(zoneName: "moments-circle-cold-empty", zoneOwnerName: "_friendQ", ownerAccountID: "_friendQ"))
        let coldEmptyZone = CKRecordZone.ID(zoneName: "moments-circle-cold-empty", ownerName: "_friendQ")
        let coldEmptyFolder = SyncStateStore.circleEngineFolder(accountFolder: partStore.folder, circleID: "cold-empty")
        ZoneChangeTokenFile(stateFolder: coldEmptyFolder, scope: SyncDatabaseScope.sharedDatabase.rawValue).noteExpired()
        await partSharedEngine.testSimulateZoneNotFound(.zoneNotFound, forZoneID: coldEmptyZone)
        for _ in 0..<40 {
            let zones = await partSharedEngine.registeredCircleZoneIDs
            if !zones.contains(coldEmptyZone) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let zonesAfterColdEmptyGone = await partSharedEngine.registeredCircleZoneIDs
        XCTAssertEqual(zonesAfterColdEmptyGone, [freshZone], "cold-start empty circle with expired directReadToken must clean up on zoneNotFound")
        XCTAssertEqual(try ModelContext(partContainer).fetch(FetchDescriptor<DailyCircle>()).map(\.id), ["fresh-join"])
        XCTAssertEqual(coupleEnded.withLock { $0 }, 0)

        // Once initial sync establishes a base, .zoneNotFound dissolves only this circle.
        await partSharedEngine.testApplyFetched(modifications: [try makeCircleMetaCK(circleID: "fresh-join", name: "Fresh", ownerAccountID: "_friendP", zoneID: freshZone)])
        await partSharedEngine.testSimulateZoneNotFound(.zoneNotFound, forZoneID: freshZone)
        for _ in 0..<40 {
            let zones = await partSharedEngine.registeredCircleZoneIDs
            if !zones.contains(freshZone) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let partZonesAfterSynced = await partSharedEngine.registeredCircleZoneIDs
        XCTAssertTrue(partZonesAfterSynced.isEmpty)
        XCTAssertTrue(try ModelContext(partContainer).fetch(FetchDescriptor<DailyCircle>()).isEmpty)
        XCTAssertEqual(coupleEnded.withLock { $0 }, 0)

        // LiveCircleSharingCloud.isZoneOrShareGone partialFailure mixed vs all-gone boundary.
        let mixedPartial = CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: [
            "a": CKError(.zoneNotFound),
            "b": CKError(.networkUnavailable)
        ]])
        let allGonePartial = CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: [
            "a": CKError(.zoneNotFound),
            "b": CKError(.unknownItem)
        ]])
        XCTAssertFalse(LiveCircleSharingCloud.isZoneOrShareGone(mixedPartial))
        XCTAssertTrue(LiveCircleSharingCloud.isZoneOrShareGone(allGonePartial))
    }

    // MARK: - 9. Group 3 Regression: .keepNotShared Direct Read, Engine Reclamation & Cross-Owner Guards

    func testKeepNotSharedDirectReadsSharedCircleEngineAndEmptyEngineIsReclaimed() async throws {
        let container = try makeContainer()
        let root = dir("g3-notshared-root")
        let accountFolder = SyncStateStore.accountFolder(root: root, accountID: "_soloMe")
        let store = try SyncStateStore(folder: accountFolder)

        let fakeCloud = FakeCircleCloud()
        let controller = SharingController(phonePushOnly: false)
        controller.testCircleCloud = fakeCloud
        controller.testDailyCirclesEnabled = true
        controller.testConfigureAccountSwitchState(
            container: container,
            accountID: "_soloMe",
            settingsStore: store,
            settings: SyncStateStore.Settings()
        )

        // Accept a circle while .notShared (privateEngine == nil, sharedEngine initially nil).
        _ = try await controller.acceptCircleInvitation(
            .init(zoneName: "moments-circle-solo-friend", zoneOwnerName: "_friendSolo", ownerAccountID: "_friendSolo", shareTitle: "Solo Friend")
        )
        let circleZone = CKRecordZone.ID(zoneName: "moments-circle-solo-friend", ownerName: "_friendSolo")
        try seedDailyStream(circleID: "solo-friend", momentID: "dm-sf", replyID: "dr-sf", reactionID: "dx-sf", in: container)
        let sharedEngine = try XCTUnwrap(controller.testSharedEngine)

        let readZones = OSAllocatedUnfairLock<[CKRecordZone.ID]>(initialState: [])
        await sharedEngine.testConfigureDirectRead(
            policy: .init(maxZonesPerBatch: 3, interBatchDelay: 0, defaultRetryAfter: 5, maxRetriesPerZone: 1, maxSingleBackoff: 60),
            now: { [t0] in t0 },
            sleep: { _ in },
            handler: { zoneID, _ in
                readZones.withLock { $0.append(zoneID) }
                return nil
            }
        )

        // .keepNotShared with readZoneIfKept: true must direct-read sharedEngine hosting circles even when no couple share exists.
        await controller.testApplyAccountAnswer(.signedIn("_soloMe"), root: root, readZoneIfKept: true)
        XCTAssertEqual(readZones.withLock { $0 }, [circleZone], ".keepNotShared must direct-read sharedEngine circles")

        // Flag-off handleRemoteCircleZoneEnded is a strict no-op.
        let purgedWhileOff = await controller.handleRemoteCircleZoneEnded(
            circleID: "solo-friend",
            zoneID: circleZone,
            isSharedDatabase: true,
            dailyCirclesEnabled: false
        )
        XCTAssertEqual(purgedWhileOff, 0)
        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<DailyCircle>()).map(\.id), ["solo-friend"])

        // Leaving the last circle reclaims the now-empty sharedEngine.
        try await controller.leaveCircle(circleID: "solo-friend")
        XCTAssertNil(controller.testSharedEngine, "empty circle-only sharedEngine should be reclaimed after last circle leaves")
        XCTAssertTrue(try ModelContext(container).fetch(FetchDescriptor<DailyCircle>()).isEmpty)
    }

    func testCrossOwnerAndCrossDatabaseSameCircleIDConflictsAreRejectedAndRemoteCleanupVerifiesOwnership() async throws {
        let container = try makeContainer()
        let accountFolder = dir("g3-conflict-store")
        let store = try SyncStateStore(folder: accountFolder)

        let fakeCloud = FakeCircleCloud()
        let controller = SharingController(phonePushOnly: false)
        controller.testCircleCloud = fakeCloud
        controller.testDailyCirclesEnabled = true
        controller.testConfigureAccountSwitchState(
            container: container,
            accountID: "_meConflict",
            settingsStore: store,
            settings: SyncStateStore.Settings()
        )

        // 1. Owned circle "weekend" rejects incoming invite with same circleID from another owner before touching CloudKit.
        _ = try await controller.createCircle(id: "weekend", name: "My Weekend")
        try seedDailyStream(circleID: "weekend", momentID: "dm-wk", replyID: "dr-wk", reactionID: "dx-wk", in: container)
        await XCTAssertThrowsErrorAsync(
            try await controller.acceptCircleInvitation(.init(zoneName: "moments-circle-weekend", zoneOwnerName: "_friendB", ownerAccountID: "_friendB"))
        ) { error in
            XCTAssertEqual(error as? CircleSharingError, .circleAlreadyExists)
        }
        XCTAssertEqual(fakeCloud.acceptedCount, 0, "conflicting invite must fail before calling cloud.acceptInvitation")
        let ownedCheck = try XCTUnwrap(ModelContext(container).fetch(FetchDescriptor<DailyCircle>(predicate: #Predicate { $0.id == "weekend" })).first)
        XCTAssertFalse(ownedCheck.isSharedDatabase)
        XCTAssertEqual(ownedCheck.zoneOwnerName, CKCurrentUserDefaultName)

        // 2. Friend A's invited circle "coffee" rejects both Friend B's same-ID invite and local createCircle(id: "coffee").
        _ = try await controller.acceptCircleInvitation(.init(zoneName: "moments-circle-coffee", zoneOwnerName: "_friendA", ownerAccountID: "_friendA", shareTitle: "A Coffee"))
        try seedDailyStream(circleID: "coffee", momentID: "dm-cf", replyID: "dr-cf", reactionID: "dx-cf", in: container)
        let acceptsAfterA = fakeCloud.acceptedCount
        let createsBeforeConflict = fakeCloud.createdZones.count

        await XCTAssertThrowsErrorAsync(
            try await controller.acceptCircleInvitation(.init(zoneName: "moments-circle-coffee", zoneOwnerName: "_friendB", ownerAccountID: "_friendB"))
        ) { error in
            XCTAssertEqual(error as? CircleSharingError, .circleAlreadyExists)
        }
        XCTAssertEqual(fakeCloud.acceptedCount, acceptsAfterA)

        await XCTAssertThrowsErrorAsync(try await controller.createCircle(id: "coffee", name: "Hijack Coffee")) { error in
            XCTAssertEqual(error as? CircleSharingError, .circleAlreadyExists)
        }
        XCTAssertEqual(fakeCloud.createdZones.count, createsBeforeConflict)

        // Idempotent re-accept from the same Friend A succeeds.
        _ = try await controller.acceptCircleInvitation(.init(zoneName: "moments-circle-coffee", zoneOwnerName: "_friendA", ownerAccountID: "_friendA"))
        XCTAssertEqual(fakeCloud.acceptedCount, acceptsAfterA + 1)

        // 3. Mismatched remote dissolution callbacks never purge local circles or moments.
        let wrongOwnerPurge = await controller.handleRemoteCircleZoneEnded(
            circleID: "coffee",
            zoneID: CKRecordZone.ID(zoneName: "moments-circle-coffee", ownerName: "_friendB"),
            isSharedDatabase: true
        )
        let wrongDBPurge = await controller.handleRemoteCircleZoneEnded(
            circleID: "weekend",
            zoneID: CKRecordZone.ID(zoneName: "moments-circle-weekend", ownerName: "_friendB"),
            isSharedDatabase: true
        )
        XCTAssertEqual(wrongOwnerPurge, 0)
        XCTAssertEqual(wrongDBPurge, 0)

        let verify = ModelContext(container)
        XCTAssertEqual(Set(try verify.fetch(FetchDescriptor<DailyCircle>()).map(\.id)), ["weekend", "coffee"])
        XCTAssertEqual(Set(try verify.fetch(FetchDescriptor<DailyMoment>()).map(\.id)), ["dm-wk", "dm-cf"])
    }

    /// The Mac's Apple Account changes before iCloud is asked, or while it
    /// answers: the group and its posts stay in the library.
    func testAnotherAccountMeanwhileTakesNoGroupAway() async throws {
        for changesBeforeAsking in [true, false] {
            let container = try makeContainer()
            let folder = dir("acct-changes-\(changesBeforeAsking)")
            let cloud = FakeCircleCloud()
            var isCurrent = true
            var checks = 0
            var leaving = false
            let manager = CircleSharingManager(
                contextProvider: {
                    CircleSharingContext(
                        modelContainer: container, accountFolder: folder, currentAccountID: "_me", phonePushOnly: false, cloud: cloud,
                        registerSlot: { _, _ in 1 },
                        unregisterSlot: { _, _, _ in true },
                        setZonePendingDeletion: { _, _ in },
                        setCircleArrivalsSuppressed: { _, _, _ in if leaving, changesBeforeAsking { isCurrent = false } },
                        scheduleSync: { _ in },
                        isCurrent: {
                            checks += 1
                            // The second question comes once iCloud has answered.
                            return isCurrent && !(leaving && !changesBeforeAsking && checks > 1)
                        }
                    )
                },
                isDailyCirclesEnabled: { true }
            )
            _ = try await manager.acceptCircleInvitation(.init(zoneName: "moments-circle-joined", zoneOwnerName: "_owner1", ownerAccountID: "_owner1", shareTitle: "Joined"))
            _ = try await manager.createCircle(id: "owned", name: "Owned")
            let context = ModelContext(container)
            for id in ["joined", "owned"] {
                context.insert(DailyMoment(id: "post-\(id)", circleID: id, authorAccountID: "_friend", createdAt: t0, updatedAt: t0, remarkText: "Hello"))
            }
            try context.save()

            leaving = true
            for id in ["joined", "owned"] {
                isCurrent = true
                checks = 0
                do {
                    if id == "joined" { try await manager.leaveCircle(circleID: id) } else { try await manager.dissolveCircle(circleID: id) }
                    XCTFail("\(id) must not be left")
                } catch {
                    XCTAssertEqual(error as? CircleSharingError, .notReady)
                }
            }
            let asked = changesBeforeAsking ? 0 : 1
            XCTAssertEqual(cloud.leftZones.count, asked)
            XCTAssertEqual(cloud.deletedOwnedZones.count, asked)
            let verify = ModelContext(container)
            XCTAssertEqual(Set(try verify.fetch(FetchDescriptor<DailyCircle>()).map(\.id)), ["joined", "owned"])
            XCTAssertEqual(Set(try verify.fetch(FetchDescriptor<DailyMoment>()).map(\.id)), ["post-joined", "post-owned"])
        }
    }

    func testCircleExitPathsClearBindingsAndRouteMacAndPhonePushOnlySync() async throws {
        let bindingKey = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.personRecipientBindingsRecordID)

        // 1. phonePushOnly: leaveCircle (partial delete -> saved key), dissolveCircle (last delete -> deleted key),
        //    and handleRemoteCircleDissolved (last delete -> deleted key).
        let phoneContainer = try makeContainer()
        let phoneAccount = dir("acct-circle-phone-bindings")
        let phoneCloud = FakeCircleCloud()
        var phoneSaved: [Set<SyncRecordKey>] = []
        var phoneDeleted: [Set<SyncRecordKey>] = []
        var phoneScheduled = 0
        let phoneManager = CircleSharingManager(
            contextProvider: {
                CircleSharingContext(
                    modelContainer: phoneContainer,
                    accountFolder: phoneAccount,
                    currentAccountID: "_mePhone",
                    phonePushOnly: true,
                    cloud: phoneCloud,
                    registerSlot: { _, _ in 1 },
                    unregisterSlot: { _, _, _ in true },
                    setZonePendingDeletion: { _, _ in },
                    scheduleSync: { _ in phoneScheduled += 1 },
                    notePhoneSave: { saved, deleted in
                        phoneSaved.append(saved)
                        phoneDeleted.append(deleted)
                    }
                )
            },
            isDailyCirclesEnabled: { true }
        )

        _ = try await phoneManager.acceptCircleInvitation(.init(zoneName: "moments-circle-joined", zoneOwnerName: "_owner1", ownerAccountID: "_owner1", shareTitle: "Joined"))
        _ = try await phoneManager.createCircle(id: "owned", name: "Owned")
        _ = try await phoneManager.acceptCircleInvitation(.init(zoneName: "moments-circle-remote", zoneOwnerName: "_owner2", ownerAccountID: "_owner2", shareTitle: "Remote"))

        let phoneCtx = ModelContext(phoneContainer)
        var seeded = try PersonRecipientBindings().setting(.circle("joined"), autoSend: false, for: "p-1", relation: .kind(.friend), updatedAt: t0)
        seeded = try seeded.setting(.circle("owned"), autoSend: false, for: "p-2", relation: .kind(.friend), updatedAt: t0)
        PersonBindingStore.write(seeded, in: phoneCtx, now: t0)
        try phoneCtx.save()

        // Leave "joined": "owned" binding still remains -> queues saved key on phonePushOnly.
        let scheduledBeforeLeave = phoneScheduled
        _ = try await phoneManager.leaveCircle(circleID: "joined")
        XCTAssertNil(PersonBindingStore.bindings(in: ModelContext(phoneContainer)).binding(for: "p-1"))
        XCTAssertEqual(PersonBindingStore.bindings(in: ModelContext(phoneContainer)).binding(for: "p-2")?.target, .circle("owned"))
        XCTAssertEqual(phoneSaved.last, [bindingKey])
        XCTAssertEqual(phoneDeleted.last, [])
        XCTAssertEqual(phoneScheduled, scheduledBeforeLeave, "phonePushOnly must route binding sync via notePhoneSave, not bare scheduleSync")

        // Dissolve "owned": last binding removed -> queues deleted key on phonePushOnly.
        _ = try await phoneManager.dissolveCircle(circleID: "owned")
        XCTAssertTrue(PersonBindingStore.bindings(in: ModelContext(phoneContainer)).isEmpty)
        XCTAssertEqual(phoneSaved.last, [])
        XCTAssertEqual(phoneDeleted.last, [bindingKey])

        // Re-seed binding on "remote" and trigger remote dissolution -> clears binding and queues deleted key.
        let remoteSeed = try PersonRecipientBindings().setting(.circle("remote"), autoSend: false, for: "p-3", relation: .kind(.friend), updatedAt: t0)
        PersonBindingStore.write(remoteSeed, in: phoneCtx, now: t0)
        try phoneCtx.save()
        let countBeforeRemote = phoneDeleted.count
        _ = await phoneManager.handleRemoteCircleDissolved(
            circleID: "remote",
            zoneID: CKRecordZone.ID(zoneName: "moments-circle-remote", ownerName: "_owner2"),
            isSharedDatabase: true
        )
        XCTAssertTrue(PersonBindingStore.bindings(in: ModelContext(phoneContainer)).isEmpty)
        XCTAssertEqual(phoneDeleted.count, countBeforeRemote + 1)
        XCTAssertEqual(phoneDeleted.last, [bindingKey])

        // 2. Mac (phonePushOnly: false): schedules sync ONLY when bindings were removed.
        let macContainer = try makeContainer()
        let macAccount = dir("acct-circle-mac-bindings")
        let macCloud = FakeCircleCloud()
        var macScheduleCount = 0
        var macPhoneSaveCount = 0
        let macManager = CircleSharingManager(
            contextProvider: {
                CircleSharingContext(
                    modelContainer: macContainer,
                    accountFolder: macAccount,
                    currentAccountID: "_meMac",
                    phonePushOnly: false,
                    cloud: macCloud,
                    registerSlot: { _, _ in 1 },
                    unregisterSlot: { _, _, _ in true },
                    setZonePendingDeletion: { _, _ in },
                    scheduleSync: { _ in macScheduleCount += 1 },
                    notePhoneSave: { _, _ in macPhoneSaveCount += 1 }
                )
            },
            isDailyCirclesEnabled: { true }
        )
        _ = try await macManager.createCircle(id: "unbound-c", name: "Unbound")
        _ = try await macManager.createCircle(id: "bound-c", name: "Bound")
        let macCtx = ModelContext(macContainer)
        PersonBindingStore.write(
            try PersonRecipientBindings().setting(.circle("bound-c"), autoSend: false, for: "p-mac", relation: .kind(.friend), updatedAt: t0),
            in: macCtx,
            now: t0
        )
        try macCtx.save()

        let scheduleBeforeUnbound = macScheduleCount
        _ = try await macManager.dissolveCircle(circleID: "unbound-c")
        XCTAssertEqual(macScheduleCount, scheduleBeforeUnbound, "dissolving a circle with no bindings must not trigger extra binding sync")

        _ = try await macManager.dissolveCircle(circleID: "bound-c")
        XCTAssertTrue(PersonBindingStore.bindings(in: ModelContext(macContainer)).isEmpty)
        XCTAssertEqual(macScheduleCount, scheduleBeforeUnbound + 1, "Mac circle exit must schedule sync when bindings changed")
        XCTAssertEqual(macPhoneSaveCount, 0)
    }

    // MARK: - Pictures of an ended circle leave the disk

    private func makeCircleMomentCK(id: String, picture: Data, zoneID: CKRecordZone.ID) throws -> CKRecord {
        let file: URL = folder.appending(path: "incoming-\(UUID().uuidString)", directoryHint: .notDirectory)
        try picture.write(to: file)
        let ref = SyncAssetRef(sha256: SharedPreview.sha256(picture), byteCount: picture.count, pixelWidth: 0, pixelHeight: 0)
        return try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: SyncRecord(type: .dailyMoment, id: id, fields: [
                "authorAccountID": .string("_friend"), "authorDisplayName": .string("Ajie"),
                "createdAt": .date(t0), "updatedAt": .date(t0),
                "mediaKindRaw": .string("photo"), "remarkText": .string("Hi"), "preview": .asset(ref),
                SyncSchema.idField: .string(id), SyncSchema.formatField: .int(1)
            ]),
            space: .circle, recordName: SyncRecordName.make(type: .dailyMoment, id: id),
            zoneID: zoneID, systemFields: nil, assetFile: { _ in file }
        ))
    }

    /// Received through the real engine, into the folder the app itself uses
    /// (a temporary one in tests), then ended in each of the three ways.
    func testEndedCirclesTakeTheirPicturesOffTheDiskAndLeaveAllOthers() async throws {
        let container = try makeContainer()
        let settingsStore = try SyncStateStore(folder: dir("pictures-store"))
        let controller = SharingController(phonePushOnly: false)
        controller.testCircleCloud = FakeCircleCloud()
        controller.testDailyCirclesEnabled = true
        controller.testConfigureAccountSwitchState(
            container: container, accountID: "_me", settingsStore: settingsStore, settings: SyncStateStore.Settings()
        )

        let run: String = UUID().uuidString.lowercased()
        let ids = (left: "left-\(run)", gone: "gone-\(run)", kept: "kept-\(run)", owned: "owned-\(run)")
        func zone(_ id: String, owner: String = "_friend") -> CKRecordZone.ID {
            CKRecordZone.ID(zoneName: SyncStateStore.circleZoneName(for: id), ownerName: owner)
        }
        for id in [ids.left, ids.gone, ids.kept] {
            _ = try await controller.acceptCircleInvitation(.init(zoneName: zone(id).zoneName, zoneOwnerName: "_friend", ownerAccountID: "_friend"))
        }
        _ = try await controller.createCircle(id: ids.owned, name: "Owned")

        let previews = try XCTUnwrap(SharedPreviewFiles.standard)
        let picture = Data("synthetic picture".utf8)
        func pictureURL(_ circleID: String) -> URL {
            previews.url(mediaID: SharedPreview.dailyMomentPreviewKey(momentID: "dm-\(circleID)"))
        }
        func isOnDisk(_ circleID: String) -> Bool { FileManager.default.fileExists(atPath: pictureURL(circleID).path) }
        let libraryPicture: URL = try previews.write(picture, mediaID: "media-\(run)")
        // The id of a moment is also a photo's id: only the daily picture goes.
        let sameIDPicture: URL = try previews.write(picture, mediaID: "dm-\(ids.left)")
        let couplePicture: URL = try previews.write(picture, mediaID: SharedPreview.dailyMomentPreviewKey(momentID: "dm-couple-\(run)"))
        try seedDailyStream(circleID: SyncModelCoding.coupleCircleID, momentID: "dm-couple-\(run)", replyID: "r-\(run)", reactionID: "x-\(run)", in: container)
        defer {
            for url in [libraryPicture, sameIDPicture, couplePicture] + [ids.left, ids.gone, ids.kept, ids.owned].map(pictureURL) {
                try? FileManager.default.removeItem(at: url)
            }
        }

        let sharedEngine = try XCTUnwrap(controller.testSharedEngine)
        let privateEngine = try XCTUnwrap(controller.testPrivateEngine)
        for id in [ids.left, ids.gone, ids.kept] {
            _ = await sharedEngine.testApplyFetched(modifications: [try makeCircleMomentCK(id: "dm-\(id)", picture: picture, zoneID: zone(id))])
        }
        let ownedZone = zone(ids.owned, owner: CKCurrentUserDefaultName)
        _ = await privateEngine.testApplyFetched(modifications: [try makeCircleMomentCK(id: "dm-\(ids.owned)", picture: picture, zoneID: ownedZone)])
        for id in [ids.left, ids.gone, ids.kept, ids.owned] {
            XCTAssertTrue(isOnDisk(id), "the picture must have arrived first: \(id)")
        }

        try await controller.leaveCircle(circleID: ids.left)
        XCTAssertFalse(isOnDisk(ids.left), "left by oneself")
        _ = await controller.handleRemoteCircleZoneEnded(circleID: ids.gone, zoneID: zone(ids.gone), isSharedDatabase: true)
        XCTAssertFalse(isOnDisk(ids.gone), "removed by the owner, or the owner ended it")
        try await controller.dissolveCircle(circleID: ids.owned)
        XCTAssertFalse(isOnDisk(ids.owned), "ended by its owner")

        XCTAssertTrue(isOnDisk(ids.kept), "another circle's picture stays")
        for url in [libraryPicture, sameIDPicture, couplePicture] {
            XCTAssertEqual(try? Data(contentsOf: url), picture)
        }

        // Joining the same circle again brings its picture again.
        _ = try await controller.acceptCircleInvitation(.init(zoneName: zone(ids.left).zoneName, zoneOwnerName: "_friend", ownerAccountID: "_friend"))
        _ = await sharedEngine.testApplyFetched(modifications: [try makeCircleMomentCK(id: "dm-\(ids.left)", picture: picture, zoneID: zone(ids.left))])
        XCTAssertTrue(isOnDisk(ids.left))
    }

    func testPurgeKeepsAPictureAnotherMomentStillUsesAndBearsAMissingFile() throws {
        let container = try makeContainer()
        let previews = SharedPreviewFiles(folder: dir("purge-previews"))
        let context = ModelContext(container)
        // The same id in two circles must not happen; if it does, keep the file.
        for (id, circleID) in [("dm-both", "ends"), ("dm-both", "stays"), ("dm-missing", "ends"), ("dm-only", "ends")] {
            context.insert(DailyMoment(id: id, circleID: circleID, createdAt: t0, updatedAt: t0))
        }
        try context.save()
        let both: URL = try previews.write(Data("both".utf8), mediaID: SharedPreview.dailyMomentPreviewKey(momentID: "dm-both"))
        let only: URL = try previews.write(Data("only".utf8), mediaID: SharedPreview.dailyMomentPreviewKey(momentID: "dm-only"))

        XCTAssertEqual(try CircleSharingManager.purgeLocalCircleData(circleID: "ends", in: container, previews: previews), 3)
        XCTAssertTrue(FileManager.default.fileExists(atPath: both.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: only.path))
        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<DailyMoment>()).map(\.circleID), ["stays"])
    }

    // MARK: - Small groups on a new device

    private func makeNewDevice(phone: Bool, name: String) throws -> (SharingController, SyncStateStore, ModelContainer) {
        let container = try makeContainer()
        let root = dir(name)
        let store = try SyncStateStore(folder: SyncStateStore.accountFolder(root: root, accountID: "_me"))
        let controller = SharingController(phonePushOnly: phone)
        controller.testCircleCloud = FakeCircleCloud()
        controller.testDailyCirclesEnabled = true
        controller.testConfigureAccountSwitchState(container: container, accountID: "_me", settingsStore: store)
        return (controller, store, container)
    }

    private func snapshot(owned: [String] = [], joined: [String] = []) -> ShareRoleDiscovery.Snapshot {
        var privateZones: [ShareRoleDiscovery.PrivateZone] = owned.map { (id: String) -> ShareRoleDiscovery.PrivateZone in
            ShareRoleDiscovery.PrivateZone(zoneName: SyncStateStore.circleZoneName(for: id), hasShare: true)
        }
        privateZones.append(ShareRoleDiscovery.PrivateZone(zoneName: SyncStateStore.ownZoneName, hasShare: false))
        let sharedZones: [ShareRoleDiscovery.SharedZone] = joined.map { (id: String) -> ShareRoleDiscovery.SharedZone in
            ShareRoleDiscovery.SharedZone(zoneName: SyncStateStore.circleZoneName(for: id), ownerName: "_friend")
        }
        return ShareRoleDiscovery.Snapshot(currentAccountID: "_me", privateZones: privateZones, sharedZones: sharedZones)
    }

    private func pass(_ engine: CloudSyncEngine, phone: Bool) async {
        if phone {
            await engine.phoneSyncPrepare(saved: [], deleted: [])
        } else {
            _ = await engine.reconcile(sharingScope: nil)
        }
    }

    /// Both roles on both kinds of device: the group and its posts come, and
    /// nothing is sent before the whole zone was read.
    func testSmallGroupsInICloudComeToANewDevice() async throws {
        for phone in [true, false] {
            let (controller, store, container) = try makeNewDevice(phone: phone, name: "new-device-\(phone)")
            let found = snapshot(owned: ["mine"], joined: ["theirs"])
            controller.testCircleZoneSnapshot = { _ in found }
            let root: URL = store.folder.deletingLastPathComponent()
            await controller.testApplyAccountAnswer(.signedIn("_me"), root: root)

            let groups: [(id: String, owner: String, engine: CloudSyncEngine?)] = [
                ("mine", CKCurrentUserDefaultName, controller.testPrivateEngine),
                ("theirs", "_friend", controller.testSharedEngine)
            ]
            for (id, owner, engine) in groups {
                let engine = try XCTUnwrap(engine, "\(id), phone: \(phone)")
                let zone = CKRecordZone.ID(zoneName: SyncStateStore.circleZoneName(for: id), ownerName: owner)
                let registered = await engine.registeredCircleZoneIDs
                XCTAssertEqual(Array(registered), [zone])
                let stateFolder: URL = SyncStateStore.circleEngineFolder(accountFolder: store.folder, circleID: id)

                let account: String = id == "mine" ? "_me" : "_friend"
                let meta: CKRecord = try makeCircleMetaCK(circleID: id, name: "Group \(id)", ownerAccountID: account, zoneID: zone)
                _ = await engine.testApplyFetched(modifications: [meta], finishFetch: false)
                await pass(engine, phone: phone)
                XCTAssertTrue(try SyncStateStore(folder: stateFolder).isRebuildingEmptyLibrary, "only part of the zone is here")

                let post: CKRecord = try makeCircleMomentCK(id: "post-\(id)", picture: Data("picture \(id)".utf8), zoneID: zone)
                _ = await engine.testApplyFetched(modifications: [post], finishFetch: false)
                await engine.testCompleteFetchPass(forZoneID: zone)
                await pass(engine, phone: phone)
                XCTAssertFalse(try SyncStateStore(folder: stateFolder).isCatchingUpAfterRestore, "\(id), phone: \(phone)")
                let pending = await engine.testPendingKeys(for: zone)
                XCTAssertTrue(pending.saves.isEmpty)
                XCTAssertTrue(pending.deletes.isEmpty)
            }

            let context = ModelContext(container)
            let circles: [DailyCircle] = try context.fetch(FetchDescriptor<DailyCircle>())
            XCTAssertEqual(Set(circles.map(\.name)), ["Group mine", "Group theirs"])
            XCTAssertEqual(Set(circles.filter(\.isSharedDatabase).map(\.id)), ["theirs"])
            XCTAssertEqual(Set(try context.fetch(FetchDescriptor<DailyMoment>()).map(\.circleID)), ["mine", "theirs"])

            // After a relaunch they are known like any other group, and a
            // second check starts nothing anew.
            let regs = controller.testPersistedCircleRegistrations(folder: store.folder)
            XCTAssertEqual(regs.privateZoneIDs.count, 1)
            XCTAssertEqual(regs.sharedZoneIDs.count, 1)
            await controller.testApplyAccountAnswer(.signedIn("_me"), root: root)
            for id in ["mine", "theirs"] {
                let stateFolder: URL = SyncStateStore.circleEngineFolder(accountFolder: store.folder, circleID: id)
                XCTAssertFalse(try SyncStateStore(folder: stateFolder).isCatchingUpAfterRestore)
            }
        }
    }

    func testAListingThatFailsOrClashesLeavesTheGroupsHereAlone() async throws {
        let (controller, store, container) = try makeNewDevice(phone: false, name: "clash")
        let context = ModelContext(container)
        // This person's own group of another account, with the same id.
        context.insert(DailyCircle(id: "clash", zoneName: SyncStateStore.circleZoneName(for: "clash"), zoneOwnerName: CKCurrentUserDefaultName, name: "Other account"))
        try context.save()
        let root: URL = store.folder.deletingLastPathComponent()

        controller.testCircleZoneSnapshot = { _ in throw CKError(.networkFailure) }
        await controller.testApplyAccountAnswer(.signedIn("_me"), root: root)
        XCTAssertTrue(CircleAccountIndex.load(accountFolder: store.folder).entries.isEmpty)

        let found = snapshot(joined: ["clash"])
        controller.testCircleZoneSnapshot = { _ in found }
        await controller.testApplyAccountAnswer(.signedIn("_me"), root: root)
        XCTAssertTrue(CircleAccountIndex.load(accountFolder: store.folder).entries.isEmpty)
        XCTAssertNil(controller.testSharedEngine)
        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<DailyCircle>()).map(\.name), ["Other account"])
    }

    /// A group is left or dissolved only once all of it is here. If its words
    /// can't be saved then, its rows stay, and the zone is never created again.
    func testAGroupGoesOnlyWhenAllOfItIsHereAndItsWordsAreSaved() async throws {
        for id in ["mine", "theirs"] {
            let (controller, store, container) = try makeNewDevice(phone: false, name: "going-\(id)")
            let cloud = FakeCircleCloud()
            controller.testCircleCloud = cloud
            let isMine: Bool = id == "mine"
            let found = isMine ? snapshot(owned: [id]) : snapshot(joined: [id])
            controller.testCircleZoneSnapshot = { _ in found }
            await controller.testApplyAccountAnswer(.signedIn("_me"), root: store.folder.deletingLastPathComponent())
            let engine = try XCTUnwrap(isMine ? controller.testPrivateEngine : controller.testSharedEngine)
            let zone = CKRecordZone.ID(zoneName: SyncStateStore.circleZoneName(for: id), ownerName: isMine ? CKCurrentUserDefaultName : "_friend")
            let stateFolder: URL = SyncStateStore.circleEngineFolder(accountFolder: store.folder, circleID: id)
            let meta: CKRecord = try makeCircleMetaCK(circleID: id, name: "Group", ownerAccountID: isMine ? "_me" : "_friend", zoneID: zone)
            _ = await engine.testApplyFetched(modifications: [meta], finishFetch: false)
            func go() async throws {
                if isMine { try await controller.dissolveCircle(circleID: id) } else { try await controller.leaveCircle(circleID: id) }
            }
            func groups() throws -> [String] { try ModelContext(container).fetch(FetchDescriptor<DailyCircle>()).map(\.id) }

            // Only a part is here.
            await XCTAssertThrowsErrorAsync(try await go()) { error in
                XCTAssertEqual(error as? CircleSharingError, .notReady)
            }
            XCTAssertEqual(cloud.totalCallCount, 0)
            XCTAssertEqual(try groups(), [id])

            await engine.testCompleteFetchPass(forZoneID: zone)
            await pass(engine, phone: false)
            XCTAssertFalse(try SyncStateStore(folder: stateFolder).isRebuildingEmptyLibrary)
            let context = ModelContext(container)
            context.insert(DailyMoment(id: "own", circleID: id, createdAt: t0, remarkText: "Own words"))
            try context.save()

            // A file where the folder for the words belongs: they can't be saved.
            let files = FileManager.default
            let words: URL = WordsKeptOnLeaving.folder(for: container)
            let aside: URL = dir("words-aside-\(id)").appendingPathComponent("words")
            let hadWords: Bool = files.fileExists(atPath: words.path)
            if hadWords { try files.moveItem(at: words, to: aside) }
            try Data().write(to: URL(fileURLWithPath: words.path))
            await XCTAssertThrowsErrorAsync(try await go()) { _ in }
            try files.removeItem(atPath: words.path)
            if hadWords { try files.moveItem(at: aside, to: words) }
            XCTAssertEqual(cloud.totalCallCount, 1)
            XCTAssertEqual(try groups(), [id])
            XCTAssertTrue(try SyncStateStore(folder: stateFolder).isRebuildingEmptyLibrary)

            // The next read finds the zone gone.
            _ = await controller.handleRemoteCircleZoneEnded(circleID: id, zoneID: zone, isSharedDatabase: !isMine)
            XCTAssertEqual(try groups(), [])
        }
    }

    /// The app may end before the group is cleared: from then on its zone is
    /// only read.
    func testAnEndedGroupIsOnlyReadUntilItIsCleared() async throws {
        let (controller, store, _) = try makeNewDevice(phone: false, name: "ended")
        let found = snapshot(owned: ["mine"])
        controller.testCircleZoneSnapshot = { _ in found }
        await controller.testApplyAccountAnswer(.signedIn("_me"), root: store.folder.deletingLastPathComponent())
        let engine = try XCTUnwrap(controller.testPrivateEngine)
        let zone = CKRecordZone.ID(zoneName: SyncStateStore.circleZoneName(for: "mine"), ownerName: CKCurrentUserDefaultName)
        let meta: CKRecord = try makeCircleMetaCK(circleID: "mine", name: "Group", ownerAccountID: "_me", zoneID: zone)
        _ = await engine.testApplyFetched(modifications: [meta], finishFetch: false)
        await engine.testCompleteFetchPass(forZoneID: zone)
        await pass(engine, phone: false)
        let stateFolder: URL = SyncStateStore.circleEngineFolder(accountFolder: store.folder, circleID: "mine")
        XCTAssertFalse(try SyncStateStore(folder: stateFolder).isRebuildingEmptyLibrary)

        await engine.setCircleZoneEndedHandler { _, _ in }
        await engine.testSimulateZoneNotFound(.zoneNotFound, forZoneID: zone)
        XCTAssertTrue(try SyncStateStore(folder: stateFolder).isRebuildingEmptyLibrary)

        // A sync that was already on its way, then one after the fetch that told.
        await pass(engine, phone: false)
        await engine.testEndRunningFetch(ofZoneID: zone)
        await pass(engine, phone: false)
        XCTAssertTrue(try SyncStateStore(folder: stateFolder).isRebuildingEmptyLibrary)
        let pending = await engine.testPendingKeys(for: zone)
        XCTAssertTrue(pending.saves.isEmpty)
        XCTAssertTrue(pending.deletes.isEmpty)
    }

    /// A fetch already running handed out pages of the zone before the group
    /// was registered: its end must not count as the whole zone.
    func testAGroupTakenUpDuringAFetchWaitsForAWholeRead() async throws {
        let (controller, store, _) = try makeNewDevice(phone: false, name: "mid-fetch")
        let root: URL = store.folder.deletingLastPathComponent()
        let first = snapshot(joined: ["first"]), both = snapshot(joined: ["first", "second"])
        controller.testCircleZoneSnapshot = { _ in first }
        await controller.testApplyAccountAnswer(.signedIn("_me"), root: root)
        let engine = try XCTUnwrap(controller.testSharedEngine)

        await engine.testSetEngineFetching(true)
        controller.testCircleZoneSnapshot = { _ in both }
        await controller.testApplyAccountAnswer(.signedIn("_me"), root: root)
        let zone = CKRecordZone.ID(zoneName: SyncStateStore.circleZoneName(for: "second"), ownerName: "_friend")
        let meta: CKRecord = try makeCircleMetaCK(circleID: "second", name: "Second", ownerAccountID: "_friend", zoneID: zone)
        _ = await engine.testApplyFetched(modifications: [meta], finishFetch: false)
        await engine.testEndRunningFetch(ofZoneID: zone)
        _ = await engine.reconcile(sharingScope: nil)
        let stateFolder: URL = SyncStateStore.circleEngineFolder(accountFolder: store.folder, circleID: "second")
        XCTAssertTrue(try SyncStateStore(folder: stateFolder).isRebuildingEmptyLibrary)
    }

    // MARK: - S7 Regression: notShared account check must not rebuild active circle engines

    func testNotSharedAccountCheckWithActiveCircleEngineNeverRebuildsOrStallsSync() async throws {
        let container = try makeContainer()
        let root = dir("s7-account-check-root")
        let accountFolder = SyncStateStore.accountFolder(root: root, accountID: "_partner")
        let settingsStore = try SyncStateStore(folder: accountFolder)
        let ownKey = Data(repeating: 0x7A, count: 32)
        let accounts = SyncAccountMap(currentAccountID: "_partner", partnerAccountID: nil)
        let ownZone = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let circleZone = CKRecordZone.ID(zoneName: SyncStateStore.circleZoneName(for: "lab-circle-1"), ownerName: "_owner")
        let circleFolder = SyncStateStore.circleEngineFolder(accountFolder: accountFolder, circleID: "lab-circle-1")

        let ctx = ModelContext(container)
        ctx.insert(DailyCircle(
            id: "lab-circle-1",
            zoneName: circleZone.zoneName,
            zoneOwnerName: circleZone.ownerName,
            isSharedDatabase: true,
            name: "Lab Circle",
            kind: .group,
            ownerAccountID: "_owner",
            createdAt: t0,
            updatedAt: t0
        ))
        try ctx.save()
        var index = CircleAccountIndex()
        index.entries["lab-circle-1"] = .init(isSharedDatabase: true, zoneOwnerName: circleZone.ownerName)
        try index.save(accountFolder: accountFolder)

        let privEngine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [.init(kind: .own, zoneID: ownZone, stateFolder: dir("s7-own"), recordNameKey: ownKey)],
            excludedZoneIDs: [CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: dir("s7-previews")),
            dailyCirclesEnabled: { true }
        )
        let sharedEngine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .sharedDatabase,
            zones: [.init(kind: .circle(id: "lab-circle-1"), zoneID: circleZone, stateFolder: circleFolder)],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: dir("s7-previews")),
            dailyCirclesEnabled: { true }
        )

        // Simulate the exact S7 lab state: circle-only sharedEngine has no persisted engine state yet
        // (because persistEngineState defers writes while circle isInitialFetch is true).
        try await sharedEngine.testPersistEngineState(Data("in-flight-state".utf8))
        XCTAssertNil(try SyncStateStore(folder: circleFolder).engineState(for: .sharedDatabase))

        let controller = SharingController(phonePushOnly: false)
        controller.testDailyCirclesEnabled = true
        controller.testConfigureAccountSwitchState(
            container: container,
            accountID: "_partner",
            settingsStore: settingsStore,
            settings: SyncStateStore.Settings(),
            ownZoneKey: ownKey,
            privateEngine: privEngine,
            sharedEngine: sharedEngine
        )
        await controller.testWireConfiguredEngines()

        var discoveryCalls = 0
        var rebuildCount = 0
        controller.testRoleDiscoverySnapshot = { accountID in
            discoveryCalls += 1
            return ShareRoleDiscovery.Snapshot(
                currentAccountID: accountID,
                zoneName: SharingController.zoneName,
                privateZones: [],
                sharedZones: [
                    ShareRoleDiscovery.SharedZone(
                        zoneName: circleZone.zoneName,
                        ownerName: circleZone.ownerName,
                        hasShare: false
                    )
                ]
            )
        }
        controller.testOnRebuildEngines = { _ in
            rebuildCount += 1
        }

        // 1. A `.fetchUserID` check while `.notShared` (e.g., from CKSyncEngine's initial `.accountChange(.signIn)`
        //    or CKAccountChanged) discovers `.none` and MUST leave running engines untouched instead of rebuilding.
        await controller.testApplyAccountAnswer(.signedIn("_partner"), root: root)
        XCTAssertEqual(discoveryCalls, 1)
        XCTAssertEqual(rebuildCount, 0, "rediscoverRoleWhileNotShared returning .none must never tear down and rebuild running engines")
        XCTAssertTrue(controller.testPrivateEngine === privEngine)
        XCTAssertTrue(controller.testSharedEngine === sharedEngine)
        XCTAssertEqual(controller.phase, .notShared)

        // labSyncNow / syncAndWait settles immediately without spinning on replaced pendingReconcile tasks.
        await controller.labSyncNow(pressingSyncNow: true)
        XCTAssertEqual(rebuildCount, 0)

        // 2. Initial account load (`rebuildWhenNone: true`) still rebuilds engines when role is `.none`.
        try await controller.testDiscoverRole(accountID: "_partner", store: settingsStore, rebuildWhenNone: true)
        XCTAssertEqual(rebuildCount, 1, "initial loadAccount discoverRole(.none) must still build engines")

        // 3. When no engines are running at all while `.notShared`, `.keepNotShared` rebuilds exactly once (not twice).
        let coldController = SharingController(phonePushOnly: false)
        coldController.testDailyCirclesEnabled = true
        coldController.testConfigureAccountSwitchState(
            container: container,
            accountID: "_partner",
            settingsStore: settingsStore,
            settings: SyncStateStore.Settings(),
            ownZoneKey: ownKey,
            privateEngine: nil,
            sharedEngine: nil
        )
        var coldRebuilds = 0
        coldController.testRoleDiscoverySnapshot = { accountID in
            ShareRoleDiscovery.Snapshot(currentAccountID: accountID, zoneName: SharingController.zoneName, privateZones: [], sharedZones: [])
        }
        coldController.testOnRebuildEngines = { _ in coldRebuilds += 1 }
        await coldController.testApplyAccountAnswer(.signedIn("_partner"), root: root)
        XCTAssertEqual(coldRebuilds, 1, "cold notShared check should build engines once, not rebuild a second time in discoverRole(.none)")

        // 4. When rediscoverRoleWhileNotShared genuinely discovers a partner share (`.participant`), it DOES rebuild.
        controller.testRoleDiscoverySnapshot = { accountID in
            ShareRoleDiscovery.Snapshot(
                currentAccountID: accountID,
                zoneName: SharingController.zoneName,
                privateZones: [],
                sharedZones: [
                    ShareRoleDiscovery.SharedZone(
                        zoneName: SharingController.zoneName,
                        ownerName: "_owner",
                        hasShare: true,
                        shareOwnerAccountID: "_owner",
                        shareCreatedAt: self.t0
                    )
                ]
            )
        }
        await controller.testApplyAccountAnswer(.signedIn("_partner"), root: root)
        XCTAssertEqual(controller.phase, .shared(isOwner: false))
        XCTAssertEqual(rebuildCount, 2, "discovering a real partner share must still rebuild engines")
    }

    func testCreatingSecondCircleOnWarmPrivateEngineRefreshesCircleMetaInSnapshot() async throws {
        let container = try makeContainer()
        let accountFolder = dir("warm-circle-acct")
        let settingsStore = try SyncStateStore(folder: accountFolder)
        let ownKey = Data(repeating: 0x52, count: 32)
        let accounts = SyncAccountMap(currentAccountID: "_owner", partnerAccountID: nil)
        let ownZone = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)

        let privEngine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [.init(kind: .own, zoneID: ownZone, stateFolder: dir("warm-own"), recordNameKey: ownKey)],
            excludedZoneIDs: [CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: dir("warm-previews")),
            dailyCirclesEnabled: { true }
        )

        let fakeCloud = FakeCircleCloud()
        let controller = SharingController(phonePushOnly: false)
        controller.testCircleCloud = fakeCloud
        controller.testDailyCirclesEnabled = true
        controller.testConfigureAccountSwitchState(
            container: container,
            accountID: "_owner",
            settingsStore: settingsStore,
            settings: SyncStateStore.Settings(),
            ownZoneKey: ownKey,
            privateEngine: privEngine
        )
        await controller.testWireConfiguredEngines()
        controller.testObserveSaves()
        _ = try await controller.createCircle(id: "lab-circle-1", name: "Circle One")
        await controller.labSyncNow(pressingSyncNow: false)
        let z1 = CKRecordZone.ID(zoneName: SyncStateStore.circleZoneName(for: "lab-circle-1"), ownerName: CKCurrentUserDefaultName)
        let pending1 = await privEngine.testPendingKeys(for: z1)
        XCTAssertTrue(pending1.saves.contains(SyncRecordKey(.circleMeta, "lab-circle-1")))

        // Create circle 2 after snapshot is already warm; observeSaves must observe DailyCircle so circle 2's CircleMeta queues.
        _ = try await controller.createCircle(id: "lab-circle-2", name: "Circle Two")
        // Give the MainActor save notification task one hop before reconciling.
        try? await Task.sleep(for: .milliseconds(50))
        await controller.labSyncNow(pressingSyncNow: false)
        let z2 = CKRecordZone.ID(zoneName: SyncStateStore.circleZoneName(for: "lab-circle-2"), ownerName: CKCurrentUserDefaultName)
        let pending2 = await privEngine.testPendingKeys(for: z2)
        XCTAssertTrue(
            pending2.saves.contains(SyncRecordKey(.circleMeta, "lab-circle-2")),
            "DailyCircle saves must invalidate the warm SyncLibrarySnapshot so lab-circle-2 CircleMeta syncs"
        )
    }

    func testOwnerScopeResolutionSurvivesEditsToOtherSelectedMemory() async throws {
        let container = try makeContainer()
        let chosen = Trip(id: "overlap-chosen", name: "Chosen", updatedAt: t0)
        let photoA = MediaItem(id: "overlap-photo-a", captureDate: t0, tripID: chosen.id, updatedAt: t0)
        let photoB = MediaItem(id: "overlap-photo-b", captureDate: t0, tripID: chosen.id, updatedAt: t0)
        let memoryA = Memory(id: "overlap-memory-a", text: "a0", createdAt: t0, updatedAt: t0, mediaItem: photoA)
        let memoryB = Memory(id: "overlap-memory-b", text: "b0", createdAt: t0, updatedAt: t0, mediaItem: photoB)
        container.mainContext.insert(chosen)
        container.mainContext.insert(photoA)
        container.mainContext.insert(photoB)
        container.mainContext.insert(memoryA)
        container.mainContext.insert(memoryB)
        try container.mainContext.save()
        let account = "_overlap-owner"
        let scope = SyncStateStore.Settings(scope: .selectedTrips([chosen.id]), role: .owner)
        let settingsStore = try SyncStateStore(folder: dir("overlap-settings"))
        let zone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase,
            zones: [.init(space: .shared, zoneID: zone, stateFolder: dir("overlap-state"))],
            accounts: SyncAccountMap(currentAccountID: account, partnerAccountID: "_overlap-partner"),
            previews: SharedPreviewFiles(folder: dir("overlap-previews")), scaleEnabled: { true }
        )
        let controller = SharingController(phonePushOnly: false)
        controller.testConfigureAccountSwitchState(container: container, accountID: account,
            settingsStore: settingsStore, settings: scope, privateEngine: engine)
        await controller.testWireConfiguredEngines()
        controller.testObserveSaves()
        await controller.labSyncNow(pressingSyncNow: false)
        _ = await engine.testSendAndConfirmNextBatch(for: .shared)
        memoryA.text = "a-authorized"
        memoryA.revision = 2
        memoryA.updatedAt = t0.addingTimeInterval(1)
        try container.mainContext.save()
        await controller.labSyncNow(pressingSyncNow: false)
        let aName = SyncRecordName.make(type: .memory, id: memoryA.id)
        let registrations = await engine.testMirrorPendingRegistrations(for: .shared)
        XCTAssertEqual(registrations, [.save(recordName: aName)])

        let delayLock = NSLock()
        var delays = 0
        await engine.testSetSharedDailyFetchError {
            delayLock.lock(); delays += 1; delayLock.unlock()
            usleep(650_000)
            return nil
        }
        let resolver = Task { @MainActor in await controller.labSyncNow(pressingSyncNow: false) }
        try await Task.sleep(for: .milliseconds(100))
        let start = ContinuousClock.now
        var attempts = 0
        var sentAt: ContinuousClock.Instant?
        var aSendCount = 0
        while start.duration(to: ContinuousClock.now) < .seconds(10) {
            memoryB.text = "b-\(attempts)"
            memoryB.revision += 1
            memoryB.updatedAt = t0.addingTimeInterval(Double(attempts + 2))
            try container.mainContext.save()
            let names = await engine.testSendAndConfirmNextBatch(for: .shared)
            if names.contains(aName) { aSendCount += 1; sentAt = sentAt ?? ContinuousClock.now }
            attempts += 1
            try await Task.sleep(for: .milliseconds(670))
        }
        await resolver.value
        await controller.labSyncNow(pressingSyncNow: false)
        await engine.testSetSharedDailyFetchError(nil)
        XCTAssertGreaterThanOrEqual(delays, 1)
        XCTAssertGreaterThanOrEqual(attempts, 5)
        XCTAssertNotNil(sentAt, "A must send while B edits overlap the delayed resolver")
        XCTAssertEqual(aSendCount, 1, "the actual batch request must send A exactly once")
        if let sentAt { XCTAssertLessThanOrEqual(start.duration(to: sentAt), .seconds(10)) }
        let duplicate = await engine.testSendAndConfirmNextBatch(for: .shared)
        XCTAssertFalse(duplicate.contains(aName))
    }

    func testUnrelatedSavesCannotPostponeRegisteredSharedBatch() async throws {
        let container = try makeContainer()
        let chosen = Trip(id: "progress-chosen", name: "Chosen", updatedAt: t0)
        let privateTrip = Trip(id: "progress-private", name: "Private", updatedAt: t0)
        let sharedPhoto = MediaItem(id: "progress-shared-photo", captureDate: t0, tripID: chosen.id, updatedAt: t0)
        let privatePhoto = MediaItem(id: "progress-private-photo", captureDate: t0, tripID: privateTrip.id, updatedAt: t0)
        let sharedMemory = Memory(id: "progress-memory", text: "before", createdAt: t0, updatedAt: t0, mediaItem: sharedPhoto)
        let unrelatedMemory = Memory(id: "progress-unrelated", text: "private", createdAt: t0, updatedAt: t0, mediaItem: privatePhoto)
        for model in [chosen, privateTrip] { container.mainContext.insert(model) }
        for model in [sharedPhoto, privatePhoto] { container.mainContext.insert(model) }
        container.mainContext.insert(sharedMemory)
        container.mainContext.insert(unrelatedMemory)
        try container.mainContext.save()

        let account = "_progress-owner"
        let settings = SyncStateStore.Settings(scope: .selectedTrips([chosen.id]), role: .owner)
        let store = try SyncStateStore(folder: dir("progress-settings"))
        let zone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase,
            zones: [.init(space: .shared, zoneID: zone, stateFolder: dir("progress-state"))],
            accounts: SyncAccountMap(currentAccountID: account, partnerAccountID: "_progress-partner"),
            previews: SharedPreviewFiles(folder: dir("progress-previews")),
            scaleEnabled: { true }
        )
        let controller = SharingController(phonePushOnly: false)
        controller.testConfigureAccountSwitchState(container: container, accountID: account,
            settingsStore: store, settings: settings, privateEngine: engine)
        await controller.testWireConfiguredEngines()
        controller.testObserveSaves()
        await controller.labSyncNow(pressingSyncNow: false)
        _ = await engine.testSendAndConfirmNextBatch(for: .shared)

        sharedMemory.text = "authorized edit"
        sharedMemory.revision += 1
        sharedMemory.updatedAt = t0.addingTimeInterval(1)
        try container.mainContext.save()
        await controller.labSyncNow(pressingSyncNow: false)

        let registrations = await engine.testMirrorPendingRegistrations(for: .shared)
        XCTAssertEqual(registrations, [.save(recordName: SyncRecordName.make(type: .memory, id: sharedMemory.id))])
        let burstStart = ContinuousClock.now
        let deadline = burstStart.advanced(by: .seconds(10))
        var sentAt: ContinuousClock.Instant?
        var iteration = 0
        while ContinuousClock.now < deadline {
            unrelatedMemory.text = "private \(iteration)"
            unrelatedMemory.updatedAt = t0.addingTimeInterval(Double(iteration + 2))
            try container.mainContext.save()
            try await Task.sleep(for: .milliseconds(500))
            let sent = await engine.testSendAndConfirmNextBatch(for: .shared)
            if sent.contains(SyncRecordName.make(type: .memory, id: sharedMemory.id)) {
                sentAt = ContinuousClock.now
            }
            iteration += 1
            if iteration >= 20 { break }
        }
        await controller.labSyncNow(pressingSyncNow: false)
        XCTAssertGreaterThanOrEqual(iteration, 3, "the burst must contain repeated real save notifications")
        XCTAssertNotNil(sentAt, "an actual encoded batch must send during the unrelated-save burst")
        if let sentAt {
            XCTAssertLessThanOrEqual(burstStart.duration(to: sentAt), .seconds(2), "bounded progress is two seconds")
        }
    }

    func testFetchProtectsMovedOwnerEditAndReconsidersItAfterReopen() async throws {
        for scaled in [false, true] {
            let root = dir("fetch-reopen-\(scaled)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let storeURL = root.appending(path: "library.sqlite")
            let stateFolder = root.appending(path: "sync-state", directoryHint: .isDirectory)
            let chosenID = "fetch-chosen-\(scaled)"
            let privateID = "fetch-private-\(scaled)"
            let photoID = "fetch-photo-\(scaled)"
            let memoryID = "fetch-memory-\(scaled)"
            let account = "_fetch-owner-\(scaled)"
            let zone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
            let initial = try MomentsPersistence.makeContainer(url: storeURL)
            containers.append(initial)
            let ctx = initial.mainContext
            let chosen = Trip(id: chosenID, name: "Chosen", updatedAt: t0)
            let privateTrip = Trip(id: privateID, name: "Private", updatedAt: t0)
            let photo = MediaItem(id: photoID, captureDate: t0, tripID: chosenID, updatedAt: t0)
            let memory = Memory(id: memoryID, text: "original", createdAt: t0, updatedAt: t0, mediaItem: photo)
            for model in [chosen, privateTrip] { ctx.insert(model) }
            ctx.insert(photo)
            ctx.insert(memory)
            try ctx.save()
            let settingsStore = try SyncStateStore(folder: root.appending(path: "settings", directoryHint: .isDirectory))
            let ownerSettings = SyncStateStore.Settings(scope: .selectedTrips([chosenID]), role: .owner)
            try settingsStore.saveSettings(ownerSettings)
            let engine = try CloudSyncEngine.makeForTesting(
                container: initial, scope: .privateDatabase,
                zones: [.init(space: .shared, zoneID: zone, stateFolder: stateFolder)],
                accounts: SyncAccountMap(currentAccountID: account, partnerAccountID: "_fetch-partner"),
                previews: SharedPreviewFiles(folder: root.appending(path: "previews", directoryHint: .isDirectory)),
                scaleEnabled: { scaled }
            )
            let controller = SharingController(phonePushOnly: false)
            controller.testConfigureAccountSwitchState(container: initial, accountID: account,
                settingsStore: settingsStore, settings: ownerSettings, privateEngine: engine)
            await controller.testWireConfiguredEngines()
            controller.testObserveSaves()
            await controller.labSyncNow(pressingSyncNow: false)
            let initialNames = await engine.testSendAndConfirmNextBatch(for: .shared)
            let name = SyncRecordName.make(type: .memory, id: memoryID)
            XCTAssertTrue(initialNames.contains(name))
            let state = await engine.testStateStore(for: .shared)
            let key = SyncRecordKey(.memory, memoryID)
            let remote = try XCTUnwrap(state?.base(for: key))
            XCTAssertEqual(remote.string("text"), "original")
            var remoteEdit = remote
            remoteEdit[SyncSchema.idField] = .string(memoryID)
            remoteEdit["authorAccountID"] = .string(account)
            remoteEdit["text"] = .string("remote earlier")
            remoteEdit["updatedAt"] = .date(t0.addingTimeInterval(10))
            remoteEdit["revision"] = .int(2)
            guard let incoming = CloudKitRecordCoding.ckRecord(from: remoteEdit, space: .shared,
                recordName: SyncRecordName.make(type: .memory, id: memoryID), zoneID: zone,
                systemFields: nil, currentAccountID: account, assetFileByField: { _, _ in nil })
            else { return XCTFail("could not encode synthetic fetch") }

            photo.tripID = privateID
            photo.updatedAt = t0.addingTimeInterval(20)
            memory.text = "local later"
            memory.revision = 3
            memory.updatedAt = t0.addingTimeInterval(20)
            try ctx.save() // Real ModelContext.didSave notification closes the owner gate synchronously.
            _ = await engine.testApplyFetched(modifications: [incoming])
            XCTAssertEqual(state?.base(for: key)?.string("text"), "remote earlier")
            let check = ModelContext(initial)
            XCTAssertEqual(try check.fetch(FetchDescriptor<Memory>()).map(\.text), ["local later"])
            XCTAssertEqual(try check.fetch(FetchDescriptor<MemoryRevision>()).map(\.text), ["remote earlier"])
            let blocked = await engine.testBuildOutgoingRecords(for: .shared)
            XCTAssertTrue(blocked.saves.isEmpty)

            // Drain the delayed task before opening a second engine on the same files.
            await controller.labSyncNow(pressingSyncNow: false)
            let afterMove = await engine.testBuildOutgoingRecords(for: .shared)
            XCTAssertTrue(afterMove.saves.isEmpty)
            containers.removeAll()
            let reopened = try MomentsPersistence.makeContainer(url: storeURL)
            containers.append(reopened)
            let reopenedPhoto = try XCTUnwrap(reopened.mainContext.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == photoID })).first)
            let reopenedMemory = try XCTUnwrap(reopened.mainContext.fetch(FetchDescriptor<Memory>(predicate: #Predicate { $0.id == memoryID })).first)
            XCTAssertEqual(reopenedMemory.text, "local later")
            XCTAssertTrue(reopenedMemory.revisions.contains { $0.text == "remote earlier" })

            let reopenedEngine = try CloudSyncEngine.makeForTesting(
                container: reopened, scope: .privateDatabase,
                zones: [.init(space: .shared, zoneID: zone, stateFolder: stateFolder)],
                accounts: SyncAccountMap(currentAccountID: account, partnerAccountID: "_fetch-partner"),
                previews: SharedPreviewFiles(folder: root.appending(path: "previews", directoryHint: .isDirectory)),
                scaleEnabled: { scaled }
            )

            let reopenedController = SharingController(phonePushOnly: false)
            reopenedController.testConfigureAccountSwitchState(container: reopened, accountID: account,
                settingsStore: settingsStore, settings: ownerSettings, privateEngine: reopenedEngine)
            await reopenedController.testWireConfiguredEngines()
            reopenedController.testObserveSaves()
            await reopenedController.labSyncNow(pressingSyncNow: false)
            let excludedWire = await reopenedEngine.testBuildOutgoingRecords(for: .shared)
            XCTAssertTrue(excludedWire.saves.isEmpty)

            reopenedPhoto.tripID = chosenID
            reopenedPhoto.updatedAt = t0.addingTimeInterval(30)
            try reopened.mainContext.save()
            await reopenedController.labSyncNow(pressingSyncNow: false)
            let batch = await reopenedEngine.testBuildOutgoingRecords(for: .shared)
            let wire = try batch.saves.map { row in
                try XCTUnwrap(CloudKitRecordCoding.syncRecord(from: row, expectedSpace: .shared, storeAsset: { _, _, _ in nil }))
            }
            XCTAssertEqual(wire.filter { $0.type == .memory }.compactMap { $0.string("text") }, ["local later"])
            XCTAssertEqual(wire.filter { $0.type == .memoryRevision }.compactMap { $0.string("text") }, ["remote earlier"])
            let firstSend = await reopenedEngine.testSendAndConfirmNextBatch(for: .shared)
            XCTAssertTrue(firstSend.contains(SyncRecordName.make(type: .memory, id: memoryID)))
            let secondSend = await reopenedEngine.testSendAndConfirmNextBatch(for: .shared)
            XCTAssertTrue(secondSend.isEmpty)
        }
    }
}

private func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ errorHandler: (Error) -> Void = { _ in }
) async {
    do {
        _ = try await expression()
        XCTFail("Expected error to be thrown", file: file, line: line)
    } catch {
        errorHandler(error)
    }
}
