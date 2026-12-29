import CloudKit
import os
import SwiftData
import XCTest
import MomentsCore
@testable import MomentsPhone

/// The owner stops sharing a chapter and goes on at once: nothing that could
/// go into the shared zone leaves before the person's other devices know, and
/// the iPhone sends nothing there before it follows the new list.
/// The rule itself is tested in `SharingEndedTests` (MomentsCore).
@MainActor
final class SharingEndedEngineTests: XCTestCase {
    private var folders: [URL] = []
    private var containers: [ModelContainer] = []
    private let t0 = Date(timeIntervalSince1970: 1_720_000_000)
    private let ownKey = Data(repeating: 0x3A, count: 32)
    private let ownerAccount = "_synthetic-owner"
    private let partnerAccount = "_synthetic-partner"
    private let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
    private let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)

    override func tearDown() async throws {
        SaveProblems.guard.injectFailure = nil
        containers.removeAll()
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders.removeAll()
    }

    private func tempDir(_ label: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "SharingEndedEngineTests-\(label)-\(UUID().uuidString)", directoryHint: .isDirectory)
        folders.append(url)
        return url
    }

    /// A device of the owner, who shares t1 and t3, with a photo in t1.
    private func device(_ label: String, isPhone: Bool) async throws -> (container: ModelContainer, engine: CloudSyncEngine, controller: SharingController) {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let context = container.mainContext
        for id in ["t1", "t3"] {
            context.insert(Trip(id: id, name: "Synthetic \(id)", startDate: t0, endDate: t0, updatedAt: t0, updatedBy: MomentsAccount.localID))
        }
        try context.save()
        try addPhoto("m1", to: container)
        let zones: [CloudSyncEngine.ZoneRegistration] = isPhone ? [
            .init(space: .shared, zoneID: sharedZoneID, stateFolder: tempDir("\(label)-shared"),
                  phonePushOnly: true, isOwner: true, ownerSharedTripIDsProvider: { ["t1", "t3"] }),
            .init(space: .own, zoneID: ownZoneID, stateFolder: tempDir("\(label)-own"), phonePushOnly: true, isOwner: true, recordNameKey: ownKey)
        ] : [
            .init(space: .shared, zoneID: sharedZoneID, stateFolder: tempDir("\(label)-shared")),
            .init(space: .own, zoneID: ownZoneID, stateFolder: tempDir("\(label)-own"), recordNameKey: ownKey)
        ]
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase, zones: zones,
            accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            previews: SharedPreviewFiles(folder: tempDir("\(label)-previews"))
        )
        let settings = SyncStateStore.Settings(
            scope: .selectedTrips(["t1", "t3"]), partnerAccountID: partnerAccount,
            role: .owner, zoneOwnerName: ownerAccount, sharingSince: t0
        )
        let store = try SyncStateStore(folder: tempDir("\(label)-settings"))
        try store.saveSettings(settings)
        let controller = SharingController(phonePushOnly: isPhone)
        controller.testConfigureAccountSwitchState(
            container: container, accountID: ownerAccount, settingsStore: store,
            settings: settings, ownZoneKey: ownKey, privateEngine: engine
        )
        return (container, engine, controller)
    }

    private func addPhoto(_ id: String, to container: ModelContainer) throws {
        let context = container.mainContext
        let photo = MediaItem(id: id, captureDate: t0, kind: .photo, source: .file, tripID: "t1", updatedAt: t0, updatedBy: MomentsAccount.localID)
        photo.sourceRaw = SyncModelCoding.sharedSourceRaw
        photo.ownerAccountID = MomentsAccount.localID
        photo.trip = try context.fetch(FetchDescriptor<Trip>()).first { $0.id == "t1" }
        context.insert(photo)
        try context.save()
    }

    private func ids(_ records: [CKRecord]) -> Set<String> {
        Set(records.compactMap { ($0[SyncSchema.idField] ?? $0.encryptedValues[SyncSchema.idField]) as? String })
    }

    /// The shared zone was read once, and it has t1, t3 and m1.
    private func readSharedZone(on phone: (container: ModelContainer, engine: CloudSyncEngine, controller: SharingController)) async throws {
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let context = phone.container.mainContext
        let trips: [SyncRecord] = try context.fetch(FetchDescriptor<Trip>()).map { SyncModelCoding.record($0) }
        let photos: [SyncRecord] = try context.fetch(FetchDescriptor<MediaItem>()).map { SyncModelCoding.record($0) }
        let rows = trips + photos
        let records = try rows.map { (row: SyncRecord) -> CKRecord in
            var wire = accounts.toWire(row)
            wire.fields[SyncSchema.idField] = .string(row.id)
            wire.fields[SyncSchema.formatField] = .int(SyncFormat.current)
            return try XCTUnwrap(CloudKitRecordCoding.ckRecord(
                from: wire, space: .shared, recordName: SyncRecordName.make(type: row.type, id: row.id),
                zoneID: sharedZoneID, systemFields: nil, currentAccountID: ownerAccount, assetFileByField: { _, _ in nil }
            ))
        }
        await phone.engine.testApplyFetched(modifications: records, finishFetch: false)
        await phone.engine.testCompleteFetchPass(forZoneID: sharedZoneID)
        await phone.engine.testCompleteFetchPass(forZoneID: ownZoneID)
    }

    func testTheListOfSharedChaptersLeavesTheMacFirst() async throws {
        let mac = try await device("mac", isPhone: false)
        mac.controller.setTrip("t1", shared: false)
        await mac.engine.reconcile(sharingScope: mac.controller.testSettingsSnapshot.scope)

        let first = ids(await mac.engine.testBuildOutgoingRecords(for: .own).saves)
        XCTAssertTrue(first.contains(CrossDeviceSyncKeys.ownerSharingScopeRecordID))
        XCTAssertTrue(first.isDisjoint(with: ["t1", "t3", "m1"]), "the iPhone could still pass these on")

        // iCloud has it: now the rest may go.
        await mac.engine.testPassOverOwnZone()
        let second = ids(await mac.engine.testBuildOutgoingRecords(for: .own).saves)
        XCTAssertTrue(second.isSuperset(of: ["t1", "t3", "m1"]))
    }

    /// Changes were waiting already: the choice holds them back from the
    /// moment it is saved, before a pass has queued the list.
    func testAChoiceHoldsWhatWasWaitingAtOnce() async throws {
        let mac = try await device("mac-waiting", isPhone: false)
        await mac.engine.reconcile(sharingScope: mac.controller.testSettingsSnapshot.scope)
        let before = ids(await mac.engine.testBuildOutgoingRecords(for: .own).saves)
        XCTAssertTrue(before.isSuperset(of: ["t1", "t3", "m1"]))

        XCTAssertTrue(mac.controller.recordOwnerSharingScope(tripIDs: ["t1"], shared: false))
        let after = ids(await mac.engine.testBuildOutgoingRecords(for: .own).saves)
        XCTAssertTrue(after.isDisjoint(with: ["t1", "t3", "m1"]))
    }

    func testTheIPhoneSendsNothingBeforeItFollowsTheList() async throws {
        let phone = try await device("phone", isPhone: true)
        let isCurrent = OSAllocatedUnfairLock(initialState: true)
        await phone.engine.setPhoneRemovalIDs({ .init(epoch: 1, ids: []) }, areCurrent: { isCurrent.withLock { $0 } })
        try await readSharedZone(on: phone)
        try addPhoto("m2", to: phone.container)
        await phone.engine.phoneSyncPrepare(saved: [SyncRecordKey(.mediaItem, "m2")], deleted: [])
        await phone.engine.testPassOverOwnZone()

        isCurrent.withLock { $0 = false }
        let early = await phone.engine.testBuildOutgoingRecords(for: .shared)
        XCTAssertTrue(early.saves.isEmpty)

        // Nor before a pass has read the own zone to its end.
        isCurrent.withLock { $0 = true }
        await phone.engine.endOwnZonePass()
        let unread = await phone.engine.testBuildOutgoingRecords(for: .shared)
        XCTAssertTrue(unread.saves.isEmpty)

        await phone.engine.testPassOverOwnZone()
        let later = await phone.engine.testBuildOutgoingRecords(for: .shared)
        XCTAssertTrue(ids(later.saves).contains("m2"))
    }

    /// The Mac's list reaches the iPhone's engine; its controller follows a
    /// moment later. What the iPhone has waiting for t1 never goes, and what
    /// it has for a chapter that is still shared does.
    func testTheListFromTheMacStopsOnlyTheEndedChapter() async throws {
        for ended in ["t1", "t3"] {
            let mac = try await device("mac-\(ended)", isPhone: false)
            mac.controller.setTrip(ended, shared: false)
            await mac.engine.reconcile(sharingScope: mac.controller.testSettingsSnapshot.scope)
            let list = await mac.engine.testBuildOutgoingRecords(for: .own).saves
                .filter { ids([$0]) == [CrossDeviceSyncKeys.ownerSharingScopeRecordID] }
            XCTAssertEqual(list.count, 1)

            let phone = try await device("phone-\(ended)", isPhone: true)
            await phone.controller.testWireConfiguredEngines()
            try await readSharedZone(on: phone)
            try addPhoto("m2", to: phone.container)
            await phone.engine.phoneSyncPrepare(saved: [SyncRecordKey(.mediaItem, "m2")], deleted: [])
            await phone.engine.testApplyFetched(modifications: list)

            var sent = Set<String>()
            for _ in 0..<50 {
                await phone.engine.testPassOverOwnZone()
                sent.formUnion(ids(await phone.engine.testBuildOutgoingRecords(for: .shared).saves))
                if ended == "t3", sent.contains("m2") { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(phone.controller.sharedTripIDs, Set(["t1", "t3"]).subtracting([ended]))
            XCTAssertEqual(sent.contains("m2"), ended == "t3", "\(ended) ended")
        }
    }

    /// The Mac's choice counts only once its list has it: the next read of an
    /// older list would share the chapter again.
    func testAChoiceTheMacCannotSaveIsNotMade() async throws {
        let mac = try await device("mac-full", isPhone: false)
        SaveProblems.guard.injectFailure = { _ in CocoaError(.fileWriteOutOfSpace) }
        mac.controller.setTrip("t1", shared: false)
        XCTAssertEqual(mac.controller.sharedTripIDs, ["t1", "t3"])
        XCTAssertEqual(mac.controller.testSettingsSnapshot.scope, .selectedTrips(["t1", "t3"]))

        SaveProblems.guard.injectFailure = nil
        mac.controller.setTrip("t1", shared: false)
        XCTAssertEqual(mac.controller.sharedTripIDs, ["t3"])
        mac.controller.reloadOwnerSharingScopeFromStore()
        XCTAssertEqual(mac.controller.sharedTripIDs, ["t3"])
    }
}
