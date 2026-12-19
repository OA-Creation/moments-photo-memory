import CloudKit
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// S2-6 tests: cross-device own-zone sync of `PersonRecipientBindings` behind
/// `DailyCirclesFlag` (default on, with explicit kill switch).
///
/// Covers:
/// - Flag-off equivalence with `main` (zero outbound records, zero inbound
///   writes/deletes, zero server deletions even after flag ON -> OFF toggle).
/// - Flag-on bidirectional Mac <-> iPhone sync through encrypted `OwnPeopleGroup`
///   in `moments-own` only (never `moments-shared` or `.circle`).
/// - Partial and full binding deletion sync from both Mac and iPhone
///   (`LocalDecision` deletion via `SyncLibrarySnapshot.resolveKeys` + `PhoneSyncWriter`).
/// - Last-modified conflict resolution, disjoint edits, delete-vs-edit, and
///   concurrent full deletion convergence.
/// - Strict privacy: zero face embeddings, prototypes, centroids, SFace outputs,
///   crop data, or person names anywhere in synced `SyncRecord` or `CKRecord`.
@MainActor
final class PersonBindingConfigSyncTests: XCTestCase {
    private let ownerAccount = "_owner-acct"
    private let partnerAccount = "_partner-acct"
    private let ownKey = Data(repeating: 0x3C, count: 32)
    private let t0 = Date(timeIntervalSince1970: 1_760_000_000)

    private var containers: [ModelContainer] = []
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "moments-s2-6-bindings-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        containers.removeAll()
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeContainer() throws -> ModelContainer {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        return container
    }

    private func makeContext(for container: ModelContainer) -> ModelContext {
        let ctx = ModelContext(container)
        ctx.autosaveEnabled = false
        return ctx
    }

    private func makeStore(
        _ context: ModelContext,
        dailyCirclesEnabled: @escaping @Sendable () -> Bool
    ) -> SwiftDataSyncStore {
        SwiftDataSyncStore(
            context: context,
            accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            orphans: SyncOrphanLinks(file: nil),
            dailyCirclesEnabled: dailyCirclesEnabled
        )
    }

    private func makeOwnPair(
        macContext: ModelContext,
        phoneContext: ModelContext,
        dailyCirclesEnabled: @escaping @Sendable () -> Bool
    ) throws -> (
        macStore: SwiftDataSyncStore,
        phoneStore: SwiftDataSyncStore,
        macCoord: SyncCoordinator,
        phoneCoord: SyncCoordinator,
        phoneWriter: PhoneSyncWriter,
        macDriver: InMemorySyncDriver,
        phoneDriver: InMemorySyncDriver,
        server: InMemorySyncServer
    ) {
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let macStore = makeStore(macContext, dailyCirclesEnabled: dailyCirclesEnabled)
        let phoneStore = makeStore(phoneContext, dailyCirclesEnabled: dailyCirclesEnabled)
        let server = InMemorySyncServer()
        let bindingKey = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.personRecipientBindingsRecordID)

        let macCoord = SyncCoordinator(
            accounts: accounts,
            state: try SyncStateStore(folder: folder.appending(path: "mac-\(UUID().uuidString)")),
            database: .privateDatabase,
            space: .own,
            local: macStore,
            recordNameBuilder: { OwnZoneRecordName.make(type: $0, wireID: $1, key: self.ownKey) }
        )
        macCoord.zoneIsComplete = true
        macCoord.ignoresKey = { key in key == bindingKey && !dailyCirclesEnabled() }

        let phoneCoord = SyncCoordinator(
            accounts: accounts,
            state: try SyncStateStore(folder: folder.appending(path: "phone-\(UUID().uuidString)")),
            database: .privateDatabase,
            space: .own,
            local: phoneStore,
            recordNameBuilder: { OwnZoneRecordName.make(type: $0, wireID: $1, key: self.ownKey) }
        )
        phoneCoord.ignoresKey = { key in key == bindingKey && !dailyCirclesEnabled() }

        let phoneWriter = PhoneSyncWriter(
            coordinator: phoneCoord,
            zone: .own(belongs: { record in
                OwnZoneScope(accounts: accounts).verdict(for: record, lookup: { phoneStore.record(for: $0) }) == .belongs
            })
        )
        let macDriver = InMemorySyncDriver(coordinator: macCoord, server: server)
        let phoneDriver = InMemorySyncDriver(coordinator: phoneCoord, server: server)
        return (macStore, phoneStore, macCoord, phoneCoord, phoneWriter, macDriver, phoneDriver, server)
    }

    private func writeBindingsRow(
        _ bindings: PersonRecipientBindings,
        updatedAt: Date,
        in context: ModelContext
    ) throws {
        let key = PeopleDecisionKeys.recipientBindings
        let existing = try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == key }, in: context)
        if bindings.isEmpty {
            if let existing { context.delete(existing) }
            return
        }
        let payload = try XCTUnwrap(PersonBindingStore.encodePayload(bindings))
        let encoded = try XCTUnwrap(LibraryDecisions.encode(payload))
        if let existing {
            existing.value = encoded
            existing.updatedAt = updatedAt
        } else {
            context.insert(LocalDecision(key: key, value: encoded, updatedAt: updatedAt))
        }
    }

    private func readBindingsRow(in context: ModelContext) throws -> PersonRecipientBindings {
        let key = PeopleDecisionKeys.recipientBindings
        guard let row = try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == key }, in: context),
              let data = LibraryDecisions.decode(row.value) as? Data else {
            return PersonRecipientBindings()
        }
        return PersonBindingStore.decodePayload(data)
    }

    private func captureDidSave(
        _ context: ModelContext,
        spaces: Set<SyncSpace> = [.shared, .own],
        _ mutate: () throws -> Void
    ) throws -> SyncLocalChanges {
        final class Box: @unchecked Sendable { var changes = SyncLocalChanges() }
        let box = Box()
        let observer = NotificationCenter.default.addObserver(
            forName: ModelContext.didSave,
            object: context,
            queue: nil
        ) { note in
            box.changes.merge(SyncSaveFilter.changes(in: note.userInfo, spaces: spaces))
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        try mutate()
        try context.save()
        return box.changes
    }

    // MARK: - 1. Flag-off equivalence with main (zero sync, zero reads/writes)

    func testFlagOffIsEquivalentToMainZeroSyncZeroReadsAndZeroWrites() async throws {
        XCTAssertTrue(DailyCirclesFlag.isEnabled, "DailyCirclesFlag must default on")
        XCTAssertTrue(CrossDeviceSyncKeys.isSyncedDecisionKey(PeopleDecisionKeys.recipientBindings))
        XCTAssertFalse(CrossDeviceSyncKeys.isSyncedDecisionKey(PeopleDecisionKeys.recipientBindings, dailyCirclesEnabled: false))
        XCTAssertTrue(CrossDeviceSyncKeys.isSyncedDecisionKey(PeopleDecisionKeys.recipientBindings, dailyCirclesEnabled: true))

        let container = try makeContainer()
        let mainCtx = container.mainContext
        let syncCtx = makeContext(for: container)

        // Seed local binding row directly.
        let localBindings = PersonRecipientBindings([
            "p-partner": PersonRecipientBinding(personID: "p-partner", target: .partner, autoSend: true, updatedAt: t0)
        ])
        try writeBindingsRow(localBindings, updatedAt: t0, in: mainCtx)
        try mainCtx.save()

        let bindingKey = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.personRecipientBindingsRecordID)

        // Flag off: SyncModelCoding & SwiftDataSyncStore emit ZERO binding records.
        let snapshotOff = try SyncModelCoding.decisionSnapshot(in: syncCtx, dailyCirclesEnabled: false)
        XCTAssertFalse(snapshotOff.peopleGroups.contains(where: { $0.key == bindingKey }))
        XCTAssertFalse(try SyncModelCoding.allRecords(in: syncCtx, dailyCirclesEnabled: false).contains(where: { $0.key == bindingKey }))
        XCTAssertNil(try SyncModelCoding.record(for: bindingKey, in: syncCtx, dailyCirclesEnabled: false))

        let storeOff = makeStore(syncCtx, dailyCirclesEnabled: { false })
        XCTAssertFalse(try storeOff.allRecords().contains(where: { $0.key == bindingKey }))
        XCTAssertFalse(try storeOff.allRecordsWithoutPreviews().contains(where: { $0.key == bindingKey }))
        XCTAssertNil(storeOff.record(for: bindingKey))

        // Flag off: incoming SyncRecord from another device writes NOTHING and never overwrites local row.
        let remoteBindings = PersonRecipientBindings([
            "p-friend": PersonRecipientBinding(personID: "p-friend", target: .circle("c-coffee"), autoSend: false, updatedAt: t0.addingTimeInterval(60))
        ])
        let remoteRecord = SyncModelCoding.syncedDecisionRecord(
            key: PeopleDecisionKeys.recipientBindings,
            payload: try XCTUnwrap(remoteBindings.encodeJSONString()),
            updatedAt: t0.addingTimeInterval(60)
        )
        storeOff.apply(remoteRecord)
        try storeOff.save()
        XCTAssertEqual(try readBindingsRow(in: makeContext(for: container)), localBindings)

        // Flag off: incoming deletion deletes NOTHING locally.
        let deletedKeys = storeOff.applyDeletion(bindingKey)
        try storeOff.save()
        XCTAssertTrue(deletedKeys.isEmpty)
        XCTAssertEqual(try readBindingsRow(in: makeContext(for: container)), localBindings)

        // Flag off through CloudSyncEngine: inbound OwnPeopleGroup CKRecord is ignored
        // before state.base and never triggers a server deletion on reconcile.
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let previews = SharedPreviewFiles(folder: folder.appending(path: "previews-off"))
        let engineOff = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [.init(
                space: .own,
                zoneID: ownZoneID,
                stateFolder: folder.appending(path: "engine-off"),
                recordNameKey: ownKey
            )],
            accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            previews: previews,
            dailyCirclesEnabled: { false }
        )
        var wireRec = remoteRecord
        wireRec.set("ownerAccountID", ownerAccount)
        wireRec.set(SyncSchema.idField, remoteRecord.id)
        wireRec.set(SyncSchema.formatField, 1)
        let ckRec = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: wireRec,
            space: .own,
            recordName: OwnZoneRecordName.make(type: .peopleGroup, wireID: remoteRecord.id, key: ownKey),
            zoneID: ownZoneID,
            systemFields: nil,
            assetFile: { _ in nil }
        ))
        await engineOff.testApplyFetched(modifications: [ckRec])
        XCTAssertEqual(try readBindingsRow(in: makeContext(for: container)), localBindings)
        let baseFields = await engineOff.testBaseSystemFields(for: bindingKey, in: ownZoneID)
        XCTAssertNil(baseFields, "Flag-off engine must not store binding record in state.base")
        let pending = await engineOff.testPendingKeys(for: ownZoneID)
        XCTAssertTrue(pending.saves.isEmpty && pending.deletes.isEmpty)
    }

    func testCloudSyncEngineOnOffOnSwitchDiscardsPersistedPendingWithoutServerDelete() async throws {
        let container = try makeContainer()
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let stateFolder = folder.appending(path: "engine-toggle-state")
        let previews = SharedPreviewFiles(folder: folder.appending(path: "previews-toggle"))
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let bindingKey = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.personRecipientBindingsRecordID)

        // 1. Flag ON: fetch binding record into state.base, then delete locally and reconcile -> persists `.delete`.
        let engineOn = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [.init(space: .own, zoneID: ownZoneID, stateFolder: stateFolder, recordNameKey: ownKey)],
            accounts: accounts,
            previews: previews,
            dailyCirclesEnabled: { true }
        )
        let initialBindings = PersonRecipientBindings([
            "p-partner": PersonRecipientBinding(personID: "p-partner", target: .partner, autoSend: true, updatedAt: t0)
        ])
        var wireRec = SyncModelCoding.syncedDecisionRecord(
            key: PeopleDecisionKeys.recipientBindings,
            payload: try XCTUnwrap(initialBindings.encodeJSONString()),
            ownerAccountID: ownerAccount,
            updatedAt: t0
        )
        wireRec.set(SyncSchema.idField, wireRec.id)
        wireRec.set(SyncSchema.formatField, 1)
        let ckRec = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: wireRec,
            space: .own,
            recordName: OwnZoneRecordName.make(type: .peopleGroup, wireID: wireRec.id, key: ownKey),
            zoneID: ownZoneID,
            systemFields: nil,
            assetFile: { _ in nil }
        ))
        await engineOn.testApplyFetched(modifications: [ckRec])
        await engineOn.testMarkZoneComplete(for: .own)
        let baseOn = await engineOn.testBaseSystemFields(for: bindingKey, in: ownZoneID)
        XCTAssertNotNil(baseOn)

        // Delete locally and reconcile while flag ON -> queues durable `.delete` in stateFolder.
        let delChanges = try captureDidSave(container.mainContext) {
            try writeBindingsRow(PersonRecipientBindings(), updatedAt: t0.addingTimeInterval(20), in: container.mainContext)
        }
        _ = await engineOn.reconcile(sharingScope: .wholeLibrary, localChanges: delChanges)
        let pendingWhileOn = await engineOn.testPendingKeys(for: ownZoneID)
        XCTAssertTrue(pendingWhileOn.deletes.contains(bindingKey))

        // 2. Restart engine with flag OFF on same stateFolder: init must discard persisted `.delete` without touching server!
        let engineOff = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [.init(space: .own, zoneID: ownZoneID, stateFolder: stateFolder, recordNameKey: ownKey)],
            accounts: accounts,
            previews: previews,
            dailyCirclesEnabled: { false }
        )
        let pendingAfterOff = await engineOff.testPendingKeys(for: ownZoneID)
        XCTAssertTrue(pendingAfterOff.saves.isEmpty && pendingAfterOff.deletes.isEmpty)
        let outgoingOff = await engineOff.testBuildOutgoingRecords(for: .own)
        XCTAssertTrue(outgoingOff.saves.isEmpty && outgoingOff.deletes.isEmpty)
        let baseOff = await engineOff.testBaseSystemFields(for: bindingKey, in: ownZoneID)
        XCTAssertNotNil(baseOff)

        // 3. Re-enable flag ON with a fresh local binding -> reconciles cleanly and builds outgoing save!
        let editedBindings = PersonRecipientBindings([
            "p-partner": PersonRecipientBinding(personID: "p-partner", target: .circle("c-back"), autoSend: false, updatedAt: t0.addingTimeInterval(40))
        ])
        try writeBindingsRow(editedBindings, updatedAt: t0.addingTimeInterval(40), in: container.mainContext)
        try container.mainContext.save()

        let engineBackOn = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [.init(space: .own, zoneID: ownZoneID, stateFolder: stateFolder, recordNameKey: ownKey)],
            accounts: accounts,
            previews: previews,
            dailyCirclesEnabled: { true }
        )
        await engineBackOn.testMarkZoneComplete(for: .own)
        _ = await engineBackOn.reconcile(sharingScope: .wholeLibrary)
        let pendingBackOn = await engineBackOn.testPendingKeys(for: ownZoneID)
        XCTAssertTrue(pendingBackOn.saves.contains(bindingKey))
        let outgoingBackOn = await engineBackOn.testBuildOutgoingRecords(for: .own)
        XCTAssertEqual(outgoingBackOn.saves.count, 1)
    }

    // MARK: - 2. Flag-on bidirectional Mac <-> iPhone sync in moments-own only

    func testFlagOnBidirectionalSyncMacAndIPhoneViaOwnZoneOnly() async throws {
        let macContainer = try makeContainer()
        let phoneContainer = try makeContainer()
        let macSyncCtx = makeContext(for: macContainer)
        let phoneSyncCtx = makeContext(for: phoneContainer)

        let macDecisions = LibraryDecisions()
        macDecisions.configure(container: macContainer, importingFrom: nil)
        let phoneDecisions = LibraryDecisions()
        phoneDecisions.configure(container: phoneContainer, importingFrom: nil)

        let rels = PersonRelations([
            "p-partner": .kind(.partner),
            "p-friend": .kind(.friend),
            "p-mom": .kind(.mother)
        ])

        // Mac writes bindings via PersonBindingStore -> LibraryDecisions -> SwiftData LocalDecision.
        try PersonBindingStore.setBinding(for: "p-partner", target: .partner, autoSend: true, relations: rels, defaults: macDecisions, now: t0)
        try PersonBindingStore.setBinding(for: "p-friend", target: .circle("c-coffee"), autoSend: true, relations: rels, defaults: macDecisions, now: t0)
        await macDecisions.flush()

        let pair = try makeOwnPair(macContext: macSyncCtx, phoneContext: phoneSyncCtx, dailyCirclesEnabled: { true })
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let bindingKey = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.personRecipientBindingsRecordID)

        let macRecords = try pair.macStore.allRecords()
        XCTAssertTrue(macRecords.contains(where: { $0.key == bindingKey }))

        // Must NEVER enter moments-shared (`SharingScopeResolver`), ONLY `moments-own` (`OwnZoneScope`).
        let sharedKeys = SharingScopeResolver.includedKeys(scope: .wholeLibrary, records: macRecords)
        XCTAssertFalse(sharedKeys.contains(bindingKey), "Bindings must never enter moments-shared")
        XCTAssertFalse(sharedKeys.contains(where: { $0.type == .peopleGroup }))

        let ownKeys = OwnZoneScope(accounts: accounts).includedKeys(records: macRecords)
        XCTAssertTrue(ownKeys.contains(bindingKey), "Bindings must belong in moments-own")

        // Mac pushes to moments-own; verify server stores HMAC recordName (`ok-*`).
        pair.macCoord.updateSharedKeys(ownKeys)
        pair.macCoord.reconcile(localRecords: macRecords.filter { ownKeys.contains($0.key) })
        pair.macDriver.send()
        let expectedHMACName = OwnZoneRecordName.make(type: .peopleGroup, wireID: CrossDeviceSyncKeys.personRecipientBindingsRecordID, key: ownKey)
        XCTAssertTrue(expectedHMACName.hasPrefix(OwnZoneRecordName.prefix))
        XCTAssertNotNil(pair.server.record(type: .peopleGroup, recordName: expectedHMACName))

        // iPhone fetches from moments-own and reloads LibraryDecisions.
        pair.phoneDriver.fetch()
        try pair.phoneStore.save()
        phoneDecisions.reloadFromStore()

        // Default flag off still hides activeBindings; flag on exposes synced bindings.
        XCTAssertTrue(PersonBindingStore.activeBindings(phoneDecisions, dailyCirclesEnabled: false).isEmpty)
        let phoneActive = PersonBindingStore.activeBindings(phoneDecisions, dailyCirclesEnabled: true)
        XCTAssertEqual(phoneActive.binding(for: "p-partner")?.target, .partner)
        XCTAssertEqual(phoneActive.binding(for: "p-partner")?.autoSend, true)
        XCTAssertEqual(phoneActive.binding(for: "p-friend")?.target, .circle("c-coffee"))
        XCTAssertEqual(phoneActive.binding(for: "p-friend")?.autoSend, false)

        // Prime phone snapshot (as launch catch-up does), then iPhone adds a binding and pushes back.
        _ = try pair.phoneStore.allRecordsWithoutPreviews()
        let phoneSaveChanges = try captureDidSave(phoneContainer.mainContext) {
            var updated = phoneActive
            updated = try updated.setting(.circle("c-family"), autoSend: false, for: "p-mom", relation: rels.relation(of: "p-mom"), updatedAt: t0.addingTimeInterval(30))
            try writeBindingsRow(updated, updatedAt: t0.addingTimeInterval(30), in: phoneContainer.mainContext)
        }
        let resolvedPhoneSave = try pair.phoneStore.resolveLocalChanges(phoneSaveChanges)
        XCTAssertTrue(resolvedPhoneSave.saved.contains(bindingKey))
        XCTAssertTrue(resolvedPhoneSave.deleted.isEmpty)

        pair.phoneWriter.saved(resolvedPhoneSave.saved, deleted: resolvedPhoneSave.deleted)
        pair.phoneDriver.send()

        // Mac fetches iPhone's update and reloads LibraryDecisions.
        pair.macDriver.fetch()
        try pair.macStore.save()
        macDecisions.reloadFromStore()

        let macActive = PersonBindingStore.activeBindings(macDecisions, dailyCirclesEnabled: true)
        XCTAssertEqual(macActive.boundPersonIDs, ["p-partner", "p-friend", "p-mom"])
        XCTAssertEqual(macActive.binding(for: "p-mom")?.target, .circle("c-family"))
    }

    // MARK: - 3. Partial and full binding deletion syncs from both Mac and iPhone

    func testPartialAndFullBindingDeletionSyncsFromMacAndIPhone() async throws {
        let macContainer = try makeContainer()
        let phoneContainer = try makeContainer()
        let macSyncCtx = makeContext(for: macContainer)
        let phoneSyncCtx = makeContext(for: phoneContainer)
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let bindingKey = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.personRecipientBindingsRecordID)

        let pair = try makeOwnPair(macContext: macSyncCtx, phoneContext: phoneSyncCtx, dailyCirclesEnabled: { true })

        // Seed 2 bindings on Mac and sync to iPhone.
        let initial = PersonRecipientBindings([
            "p-partner": PersonRecipientBinding(personID: "p-partner", target: .partner, autoSend: true, updatedAt: t0),
            "p-friend": PersonRecipientBinding(personID: "p-friend", target: .circle("c-1"), autoSend: false, updatedAt: t0)
        ])
        try writeBindingsRow(initial, updatedAt: t0, in: macContainer.mainContext)
        try macContainer.mainContext.save()

        let r0 = try pair.macStore.allRecords()
        let k0 = OwnZoneScope(accounts: accounts).includedKeys(records: r0)
        pair.macCoord.updateSharedKeys(k0)
        pair.macCoord.reconcile(localRecords: r0.filter { k0.contains($0.key) })
        pair.macDriver.send()
        pair.phoneDriver.fetch()
        try pair.phoneStore.save()
        _ = try pair.phoneStore.allRecordsWithoutPreviews()
        XCTAssertEqual(try readBindingsRow(in: makeContext(for: phoneContainer)).boundPersonIDs, ["p-partner", "p-friend"])

        // A) Partial delete on Mac (remove p-friend, keep p-partner) -> syncs to iPhone.
        let partial = initial.removing(personID: "p-friend")
        let macPartialChanges = try captureDidSave(macContainer.mainContext) {
            try writeBindingsRow(partial, updatedAt: t0.addingTimeInterval(20), in: macContainer.mainContext)
        }
        pair.macStore.noteLocalChanges(macPartialChanges)
        let r1 = try pair.macStore.allRecords()
        let k1 = OwnZoneScope(accounts: accounts).includedKeys(records: r1)
        pair.macCoord.updateSharedKeys(k1)
        pair.macCoord.reconcile(localRecords: r1.filter { k1.contains($0.key) })
        pair.macDriver.send()
        pair.phoneDriver.fetch()
        try pair.phoneStore.save()
        XCTAssertEqual(try readBindingsRow(in: makeContext(for: phoneContainer)).boundPersonIDs, ["p-partner"])

        // Simulate an unrelated remote LocalDecision deletion before iPhone deletes the last binding,
        // verifying snapshot stays incrementally loaded and still resolves LocalDecision deletions.
        let draftKey = CrossDeviceSyncKeys.recentDraftKey(cloudIdentifier: "cloud-temp-1")
        let draftRec = SyncModelCoding.syncedDecisionRecord(key: draftKey, payload: #"{"text":"temp"}"#, updatedAt: t0.addingTimeInterval(25))
        pair.phoneStore.apply(draftRec)
        try pair.phoneStore.save()
        _ = pair.phoneStore.applyDeletion(draftRec.key)
        try pair.phoneStore.save()

        // B) Full delete on iPhone (remove last binding p-partner -> deletes LocalDecision row) -> syncs to Mac!
        let phoneDeleteChanges = try captureDidSave(phoneContainer.mainContext) {
            try writeBindingsRow(PersonRecipientBindings(), updatedAt: t0.addingTimeInterval(40), in: phoneContainer.mainContext)
        }
        let resolvedDelete = try pair.phoneStore.resolveLocalChanges(phoneDeleteChanges)
        XCTAssertTrue(resolvedDelete.deleted.contains(bindingKey), "Deleting last binding on iPhone must resolve to binding record deletion")
        pair.phoneWriter.saved(resolvedDelete.saved, deleted: resolvedDelete.deleted)
        pair.phoneDriver.send()

        pair.macDriver.fetch()
        try pair.macStore.save()
        XCTAssertTrue(try readBindingsRow(in: makeContext(for: macContainer)).isEmpty)
        XCTAssertNil(try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == "moments.people.recipientBindings" }, in: makeContext(for: macContainer)))

        // C) Full delete on Mac -> syncs deletion to iPhone.
        let solo = PersonRecipientBindings([
            "p-friend": PersonRecipientBinding(personID: "p-friend", target: .circle("c-2"), autoSend: false, updatedAt: t0.addingTimeInterval(60))
        ])
        let macAddChanges = try captureDidSave(macContainer.mainContext) {
            try writeBindingsRow(solo, updatedAt: t0.addingTimeInterval(60), in: macContainer.mainContext)
        }
        pair.macStore.noteLocalChanges(macAddChanges)
        let r2 = try pair.macStore.allRecords()
        let k2 = OwnZoneScope(accounts: accounts).includedKeys(records: r2)
        pair.macCoord.updateSharedKeys(k2)
        pair.macCoord.reconcile(localRecords: r2.filter { k2.contains($0.key) })
        pair.macDriver.send()
        pair.phoneDriver.fetch()
        try pair.phoneStore.save()
        XCTAssertEqual(try readBindingsRow(in: makeContext(for: phoneContainer)).boundPersonIDs, ["p-friend"])

        let macFullDelete = try captureDidSave(macContainer.mainContext) {
            try writeBindingsRow(PersonRecipientBindings(), updatedAt: t0.addingTimeInterval(80), in: macContainer.mainContext)
        }
        pair.macStore.noteLocalChanges(macFullDelete)
        let r3 = try pair.macStore.allRecords()
        let k3 = OwnZoneScope(accounts: accounts).includedKeys(records: r3)
        pair.macCoord.updateSharedKeys(k3)
        pair.macCoord.reconcile(localRecords: r3.filter { k3.contains($0.key) })
        pair.macDriver.send()
        pair.phoneDriver.fetch()
        try pair.phoneStore.save()
        XCTAssertTrue(try readBindingsRow(in: makeContext(for: phoneContainer)).isEmpty)
    }

    // MARK: - 4. Conflict resolution (last-modified, disjoint edits, concurrent delete)

    func testConflictResolutionLastModifiedAndConcurrentDeletesConverge() throws {
        let macContainer = try makeContainer()
        let phoneContainer = try makeContainer()
        let macSyncCtx = makeContext(for: macContainer)
        let phoneSyncCtx = makeContext(for: phoneContainer)
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)

        let pair = try makeOwnPair(macContext: macSyncCtx, phoneContext: phoneSyncCtx, dailyCirclesEnabled: { true })

        // Establish common base `{p-partner (t0), p-friend (t0)}` on both devices.
        let base = PersonRecipientBindings([
            "p-partner": PersonRecipientBinding(personID: "p-partner", target: .partner, autoSend: false, updatedAt: t0),
            "p-friend": PersonRecipientBinding(personID: "p-friend", target: .circle("c-old"), autoSend: false, updatedAt: t0)
        ])
        try writeBindingsRow(base, updatedAt: t0, in: macContainer.mainContext)
        try macContainer.mainContext.save()

        let r0 = try pair.macStore.allRecords()
        let k0 = OwnZoneScope(accounts: accounts).includedKeys(records: r0)
        pair.macCoord.updateSharedKeys(k0)
        pair.macCoord.reconcile(localRecords: r0.filter { k0.contains($0.key) })
        pair.macDriver.send()
        pair.phoneDriver.fetch()
        try pair.phoneStore.save()
        _ = try pair.phoneStore.allRecordsWithoutPreviews()

        // Concurrent offline edits:
        // - Mac edits p-partner (t0+20, autoSend: true) AND deletes p-friend (at t0+20)
        // - iPhone edits p-partner later (t0+40, circle("c-override")) AND adds p-mom (t0+40)
        let tMac = t0.addingTimeInterval(20)
        let tPhone = t0.addingTimeInterval(40)

        let macEdited = PersonRecipientBindings([
            "p-partner": PersonRecipientBinding(personID: "p-partner", target: .partner, autoSend: true, updatedAt: tMac)
        ])
        let phoneEdited = PersonRecipientBindings([
            "p-partner": PersonRecipientBinding(personID: "p-partner", target: .circle("c-override"), autoSend: false, updatedAt: tPhone),
            "p-friend": PersonRecipientBinding(personID: "p-friend", target: .circle("c-old"), autoSend: false, updatedAt: t0),
            "p-mom": PersonRecipientBinding(personID: "p-mom", target: .circle("c-family"), autoSend: false, updatedAt: tPhone)
        ])

        let macEditChanges = try captureDidSave(macContainer.mainContext) {
            try writeBindingsRow(macEdited, updatedAt: tMac, in: macContainer.mainContext)
        }
        pair.macStore.noteLocalChanges(macEditChanges)
        let phoneEditChanges = try captureDidSave(phoneContainer.mainContext) {
            try writeBindingsRow(phoneEdited, updatedAt: tPhone, in: phoneContainer.mainContext)
        }

        // iPhone pushes first, then Mac pushes (hits serverRecordChanged -> SyncMerger three-way merge) and re-uploads merged result.
        let resolvedPhone = try pair.phoneStore.resolveLocalChanges(phoneEditChanges)
        pair.phoneWriter.saved(resolvedPhone.saved, deleted: resolvedPhone.deleted)
        pair.phoneDriver.send()

        let rMac = try pair.macStore.allRecords()
        let kMac = OwnZoneScope(accounts: accounts).includedKeys(records: rMac)
        pair.macCoord.updateSharedKeys(kMac)
        pair.macCoord.reconcile(localRecords: rMac.filter { kMac.contains($0.key) })
        // First send hits conflict and merges; second send uploads merged record.
        pair.macDriver.send()
        try pair.macStore.save()
        pair.macDriver.send()

        pair.phoneDriver.fetch()
        try pair.phoneStore.save()

        let finalMac = try readBindingsRow(in: makeContext(for: macContainer))
        let finalPhone = try readBindingsRow(in: makeContext(for: phoneContainer))
        XCTAssertEqual(finalMac, finalPhone, "Both devices must converge identically")
        // Later edit on p-partner (tPhone) won; Mac's deletion of p-friend survived; iPhone's addition of p-mom survived!
        XCTAssertEqual(finalMac.boundPersonIDs, ["p-partner", "p-mom"])
        XCTAssertEqual(finalMac.binding(for: "p-partner")?.target, .circle("c-override"))
        XCTAssertEqual(finalMac.binding(for: "p-mom")?.target, .circle("c-family"))
        XCTAssertNil(finalMac.binding(for: "p-friend"))

        // Concurrent deletion of the two remaining bindings (Mac deletes p-partner, iPhone deletes p-mom) -> converges to empty!
        let tDelMac = t0.addingTimeInterval(60)
        let tDelPhone = t0.addingTimeInterval(70)
        let macOnlyMom = finalMac.removing(personID: "p-partner")
        let phoneOnlyPartner = finalPhone.removing(personID: "p-mom")

        let macDelChanges = try captureDidSave(macContainer.mainContext) {
            try writeBindingsRow(macOnlyMom, updatedAt: tDelMac, in: macContainer.mainContext)
        }
        pair.macStore.noteLocalChanges(macDelChanges)
        let phoneDelChanges = try captureDidSave(phoneContainer.mainContext) {
            try writeBindingsRow(phoneOnlyPartner, updatedAt: tDelPhone, in: phoneContainer.mainContext)
        }

        let resolvedPhoneDel = try pair.phoneStore.resolveLocalChanges(phoneDelChanges)
        pair.phoneWriter.saved(resolvedPhoneDel.saved, deleted: resolvedPhoneDel.deleted)
        pair.phoneDriver.send()

        let rMac2 = try pair.macStore.allRecords()
        let kMac2 = OwnZoneScope(accounts: accounts).includedKeys(records: rMac2)
        pair.macCoord.updateSharedKeys(kMac2)
        pair.macCoord.reconcile(localRecords: rMac2.filter { kMac2.contains($0.key) })
        pair.macDriver.send()
        try pair.macStore.save()
        pair.macDriver.send()

        pair.phoneDriver.fetch()
        try pair.phoneStore.save()

        XCTAssertTrue(try readBindingsRow(in: makeContext(for: macContainer)).isEmpty)
        XCTAssertTrue(try readBindingsRow(in: makeContext(for: phoneContainer)).isEmpty)
    }

    // MARK: - 5. Privacy & wire gate assertions (zero face embeddings / prototypes / SFace / cross-space leaks)

    func testSyncedBindingRecordHasZeroFaceFieldsAndStaysStrictlyInOwnSpace() throws {
        let container = try makeContainer()
        let ctx = container.mainContext

        // Insert a Person and FaceObservation with non-empty embedding + cropData alongside the binding.
        let fakeEmbedding = Data(repeating: 0xAB, count: 128 * MemoryLayout<Float>.size)
        let fakeCrop = Data("synthetic-face-crop-bytes".utf8)
        let person = Person(id: "p-partner", name: "Secret Display Name", createdAt: t0, updatedAt: t0)
        let face = FaceObservation(
            id: "face-1",
            mediaID: "media-1",
            rect: (0.1, 0.2, 0.3, 0.4),
            embedding: fakeEmbedding,
            cropData: fakeCrop,
            quality: 0.92,
            personID: "p-partner",
            confirmed: true,
            createdAt: t0,
            updatedAt: t0
        )
        ctx.insert(person)
        ctx.insert(face)

        // Inject extra forbidden keys into raw stored JSON to prove outbound coding strips everything except config fields.
        let poisonedJSON = """
        [{
          "personID": "p-partner",
          "target": {"kind": "partner"},
          "autoSend": true,
          "updatedAt": "2026-12-16T09:00:00Z",
          "embedding": [0.11, 0.22],
          "centroid": [0.33, 0.44],
          "prototype": "cached-proto",
          "sface": "sface-output",
          "cropData": "raw-crop",
          "personName": "Secret Display Name"
        }]
        """
        let storedVal = try XCTUnwrap(LibraryDecisions.encode(Data(poisonedJSON.utf8)))
        ctx.insert(LocalDecision(key: PeopleDecisionKeys.recipientBindings, value: storedVal, updatedAt: t0))
        try ctx.save()

        let bindingKey = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.personRecipientBindingsRecordID)
        let syncCtx = makeContext(for: container)
        let record = try XCTUnwrap(SyncModelCoding.record(for: bindingKey, in: syncCtx, dailyCirclesEnabled: true))

        // Uses only S1-deployed OwnPeopleGroup fields (zero unknown fields).
        XCTAssertEqual(SyncSchema.unknownFields(in: record), [])
        XCTAssertEqual(record.type, .peopleGroup)
        XCTAssertEqual(record.id, CrossDeviceSyncKeys.personRecipientBindingsRecordID)

        // Encode into CloudKit CKRecord for `.own` and verify encryption, HMAC recordName, and strict schema.
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let circleZoneID = CKRecordZone.ID(zoneName: SyncStateStore.circleZoneName(for: "c-coffee"), ownerName: CKCurrentUserDefaultName)

        // Symmetric canEncode / canDecode gates; `.circle` allowlist untouched.
        XCTAssertEqual(CloudKitRecordCoding.circleAllowedTypes, [.circleMeta, .dailyMoment, .dailyReply, .dailyReaction])
        XCTAssertTrue(CloudKitRecordCoding.canEncode(.peopleGroup, in: .own, zoneID: ownZoneID))
        XCTAssertFalse(CloudKitRecordCoding.canEncode(.peopleGroup, in: .shared, zoneID: sharedZoneID))
        XCTAssertFalse(CloudKitRecordCoding.canEncode(.peopleGroup, in: .circle, zoneID: circleZoneID))
        XCTAssertFalse(CloudKitRecordCoding.canEncode(.peopleGroup, in: .own, zoneID: circleZoneID))

        var wire = record
        wire.set("ownerAccountID", ownerAccount)
        wire.set(SyncSchema.idField, record.id)
        wire.set(SyncSchema.formatField, 1)
        let hmacName = OwnZoneRecordName.make(type: .peopleGroup, wireID: record.id, key: ownKey)
        let ckRecord = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: wire,
            space: .own,
            recordName: hmacName,
            zoneID: ownZoneID,
            systemFields: nil,
            assetFile: { _ in nil }
        ))

        XCTAssertEqual(ckRecord.recordType, "OwnPeopleGroup")
        XCTAssertTrue(ckRecord.recordID.recordName.hasPrefix(OwnZoneRecordName.prefix))
        XCTAssertFalse(ckRecord.recordID.recordName.contains("recipientBindings"))
        XCTAssertFalse(ckRecord.recordID.recordName.contains("p-partner"))
        let expectedEncrypted = SyncWireNames.encryptedFields(.peopleGroup, in: .own)
        XCTAssertEqual(Set(ckRecord.allKeys()), expectedEncrypted)
        for key in expectedEncrypted {
            XCTAssertNil(ckRecord[key], "OwnPeopleGroup field \(key) must not be written in plaintext")
            XCTAssertNotNil(ckRecord.encryptedValues[key], "OwnPeopleGroup field \(key) must be encrypted")
        }
        XCTAssertTrue(CloudKitRecordCoding.canDecode(.peopleGroup, from: ckRecord, expectedSpace: .own))
        XCTAssertFalse(CloudKitRecordCoding.canDecode(.peopleGroup, from: ckRecord, expectedSpace: .shared))
        XCTAssertFalse(CloudKitRecordCoding.canDecode(.peopleGroup, from: ckRecord, expectedSpace: .circle))

        // Inspect encrypted JSON payload: ONLY allowlisted config keys; ZERO face/prototype/SFace/name fields.
        let wireJSON = try XCTUnwrap(ckRecord.encryptedValues["memberPersonIDs"] as? String)
        let forbiddenTokens = [
            "embedding", "centroid", "prototype", "sface", "SFace",
            "cropData", "rectX", "rectY", "quality", "yaw", "Secret Display Name"
        ]
        for token in forbiddenTokens {
            XCTAssertFalse(wireJSON.contains(token), "Synced binding payload must not contain \(token)")
        }
        let rawObjects = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(wireJSON.utf8)) as? [[String: Any]])
        XCTAssertEqual(rawObjects.count, 1)
        XCTAssertEqual(Set(rawObjects[0].keys), Set(["personID", "target", "autoSend", "updatedAt"]))
        let targetObj = try XCTUnwrap(rawObjects[0]["target"] as? [String: Any])
        XCTAssertEqual(Set(targetObj.keys), Set(["kind"]))

        // Malformed incoming payload must not clobber valid local bindings (direct apply AND conflict merge).
        let storeOn = makeStore(syncCtx, dailyCirclesEnabled: { true })
        let malformed = SyncModelCoding.syncedDecisionRecord(
            key: PeopleDecisionKeys.recipientBindings,
            payload: "{corrupted-json",
            updatedAt: t0.addingTimeInterval(120)
        )
        storeOn.apply(malformed)
        try storeOn.save()
        XCTAssertEqual(try readBindingsRow(in: makeContext(for: container)).boundPersonIDs, ["p-partner"])

        let mergeCorrupt = SyncMerger.merge(base: record, local: record, server: malformed)
        storeOn.apply(mergeCorrupt.merged)
        try storeOn.save()
        XCTAssertEqual(try readBindingsRow(in: makeContext(for: container)).boundPersonIDs, ["p-partner"])
        XCTAssertTrue(mergeCorrupt.needsUpload)
    }

    // MARK: - 6. C1: Flag-off SyncLibrarySnapshot equivalence with main & unloaded iPhone delete

    func testFlagOffSyncLibrarySnapshotLocalDecisionDeletionsMatchMain() throws {
        XCTAssertTrue(
            SyncLibrarySnapshot.deletionsReadWhole.contains(String(describing: LocalDecision.self)),
            "LocalDecision must remain in deletionsReadWhole to preserve main's whole-read semantics"
        )
        let container = try makeContainer()
        let main = container.mainContext
        let syncCtx = makeContext(for: container)

        // Seed Person + relations, Trip + cover choice, KnownPlaceStore, and recentDraft.
        let person = Person(id: "p-1", name: "Alex", createdAt: t0, updatedAt: t0)
        let trip = Trip(id: "t-1", name: "Trip", startDate: t0, endDate: t0.addingTimeInterval(3600), updatedAt: t0)
        main.insert(person)
        main.insert(trip)
        let relData = try XCTUnwrap(LibraryDecisions.encode(["p-1": "partner"]))
        let coverData = try XCTUnwrap(LibraryDecisions.encode(TripCoverChoice.encode(["t-1": "m-1"])))
        var book = KnownPlaceBook()
        book.places = [KnownPlace(id: "kp-1", name: "Home", role: .home, centre: GeoPoint(latitude: 1.0, longitude: 2.0), addedAt: t0)]
        let bookData = try XCTUnwrap(LibraryDecisions.encode(book.encoded()))
        let draftKey = CrossDeviceSyncKeys.recentDraftKey(cloudIdentifier: "cloud-c1")
        let draftData = try XCTUnwrap(LibraryDecisions.encode(#"{"text":"draft"}"#))
        main.insert(LocalDecision(key: PeopleDecisionKeys.relations, value: relData, updatedAt: t0))
        main.insert(LocalDecision(key: TripCoverChoice.defaultsKey, value: coverData, updatedAt: t0))
        main.insert(LocalDecision(key: KnownPlaceStore.key, value: bookData, updatedAt: t0))
        main.insert(LocalDecision(key: draftKey, value: draftData, updatedAt: t0))
        try main.save()

        let storeOff = makeStore(syncCtx, dailyCirclesEnabled: { false })
        _ = try storeOff.allRecordsWithoutPreviews()
        XCTAssertEqual(storeOff.snapshot.wholeReads, 1)

        // Flag OFF: deleting each non-binding LocalDecision row matches main verbatim
        // (resolveLocalChanges invalidates and returns empty saved/deleted, no immediate cloud push/delete).
        for keyToDelete in [PeopleDecisionKeys.relations, TripCoverChoice.defaultsKey, KnownPlaceStore.key, draftKey] {
            _ = try storeOff.allRecordsWithoutPreviews()
            let deleteChanges = try captureDidSave(main) {
                if let row = try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == keyToDelete }, in: main) {
                    main.delete(row)
                }
            }
            let resolved = try storeOff.resolveLocalChanges(deleteChanges)
            XCTAssertTrue(resolved.saved.isEmpty, "Flag-off LocalDecision delete for \(keyToDelete) must not emit saves")
            XCTAssertTrue(resolved.deleted.isEmpty, "Flag-off LocalDecision delete for \(keyToDelete) must not emit deletes")
        }
    }

    func testFlagOnIPhoneLastBindingDeletionSyncsEvenWhenSnapshotIsUnloaded() throws {
        let macContainer = try makeContainer()
        let phoneContainer = try makeContainer()
        let macSyncCtx = makeContext(for: macContainer)
        let phoneSyncCtx = makeContext(for: phoneContainer)
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let bindingKey = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.personRecipientBindingsRecordID)

        let pair = try makeOwnPair(macContext: macSyncCtx, phoneContext: phoneSyncCtx, dailyCirclesEnabled: { true })

        // Seed 1 binding + a Trip on Mac and sync both to iPhone.
        let trip = Trip(id: "t-unload", name: "Trip", startDate: t0, endDate: t0.addingTimeInterval(3600), updatedAt: t0)
        macContainer.mainContext.insert(trip)
        let initial = PersonRecipientBindings([
            "p-partner": PersonRecipientBinding(personID: "p-partner", target: .partner, autoSend: true, updatedAt: t0)
        ])
        try writeBindingsRow(initial, updatedAt: t0, in: macContainer.mainContext)
        try macContainer.mainContext.save()

        let r0 = try pair.macStore.allRecords()
        let k0 = OwnZoneScope(accounts: accounts).includedKeys(records: r0)
        pair.macCoord.updateSharedKeys(k0)
        pair.macCoord.reconcile(localRecords: r0.filter { k0.contains($0.key) })
        pair.macDriver.send()
        pair.phoneDriver.fetch()
        try pair.phoneStore.save()
        _ = try pair.phoneStore.allRecordsWithoutPreviews()

        // Deleting an unrelated LocalDecision while binding still exists must NOT emit a binding delete!
        let draftKey = CrossDeviceSyncKeys.recentDraftKey(cloudIdentifier: "cloud-unrelated")
        let draftData = try XCTUnwrap(LibraryDecisions.encode(#"{"text":"temp"}"#))
        phoneContainer.mainContext.insert(LocalDecision(key: draftKey, value: draftData, updatedAt: t0.addingTimeInterval(5)))
        try phoneContainer.mainContext.save()
        let unrelatedDelete = try captureDidSave(phoneContainer.mainContext) {
            if let row = try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == draftKey }, in: phoneContainer.mainContext) {
                phoneContainer.mainContext.delete(row)
            }
        }
        let resolvedUnrelated = try pair.phoneStore.resolveLocalChanges(unrelatedDelete)
        XCTAssertFalse(resolvedUnrelated.deleted.contains(bindingKey))
        XCTAssertTrue(resolvedUnrelated.deleted.isEmpty, "Other LocalDecision deletions stay main-equivalent")

        // Force snapshot into unloaded (`isLoaded == false`) state via a remote Trip deletion (deletionsReadWhole).
        _ = pair.phoneStore.applyDeletion(SyncRecordKey(.trip, "t-unload"))
        try pair.phoneStore.save()
        let wholeReadsBefore = pair.phoneStore.snapshot.wholeReads

        // Now delete the last binding on iPhone while snapshot is unloaded (`isLoaded == false`)!
        let phoneDeleteChanges = try captureDidSave(phoneContainer.mainContext) {
            try writeBindingsRow(PersonRecipientBindings(), updatedAt: t0.addingTimeInterval(30), in: phoneContainer.mainContext)
        }
        let resolvedUnloadedDelete = try pair.phoneStore.resolveLocalChanges(phoneDeleteChanges)
        XCTAssertEqual(pair.phoneStore.snapshot.wholeReads, wholeReadsBefore, "Snapshot was unloaded during resolveLocalChanges")
        XCTAssertTrue(
            resolvedUnloadedDelete.deleted.contains(bindingKey),
            "Deleting last binding on iPhone must still resolve binding deletion when snapshot is unloaded"
        )

        pair.phoneWriter.saved(resolvedUnloadedDelete.saved, deleted: resolvedUnloadedDelete.deleted)
        pair.phoneDriver.send()

        pair.macDriver.fetch()
        try pair.macStore.save()
        XCTAssertTrue(try readBindingsRow(in: makeContext(for: macContainer)).isEmpty)
    }
}
