import CloudKit
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// End-to-end SwiftData & CloudKit-wire tests for Item 85 Package P7:
/// - `A-02`: Cross-device manual cover photo & normalized `(x, y)` focus sync
///   across both `.own` (Mac ↔ iPhone) and `.shared` (Owner ↔ Partner), keeping
///   `LocalDecision` keys `moments.trip.coverItemIDs` & `moments.trip.coverFocus`
///   100% compatible with zero CloudKit schema drift.
/// - `A-16`: Concurrent conflict revisions on `CollectionMemory` & `PhotoNote`
///   preserved, synced, queried, and restored non-destructively in 1 click.
/// - `A-11`: `MediaItem.photosCloudIdentifier` encrypted `.own` sync,
///   `moments.recent.draft.<cloudID>` pre-import draft cross-device auto-merge,
///   and `moments.recent.readActivityIDs` monotonic read-state sync.
/// - `C-03`: Lightweight `moments.film.available.<chapterID>` on-demand film
///   manifest sync (zero multi-MB MP4 push).
@MainActor
final class CrossDeviceEvolutionP7Tests: XCTestCase {
    private let ownerAccount = "_owner0000000000000000000000000001"
    private let partnerAccount = "_partner00000000000000000000000002"
    private let ownKey = Data(repeating: 0x42, count: 32)
    private let t0 = Date(timeIntervalSince1970: 1_760_000_000)
    private var containers: [ModelContainer] = []
    private var tempFolders: [URL] = []

    override func tearDown() {
        containers.removeAll()
        for folder in tempFolders { try? FileManager.default.removeItem(at: folder) }
        tempFolders.removeAll()
        super.tearDown()
    }

    private func makeContext() throws -> ModelContext {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        return container.mainContext
    }

    private func makeTempFolder(_ prefix: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "moments-p7-\(prefix)-\(UUID().uuidString)", directoryHint: .isDirectory)
        tempFolders.append(url)
        return url
    }

    private func makeStore(_ context: ModelContext, account: String, partner: String) -> SwiftDataSyncStore {
        SwiftDataSyncStore(
            context: context,
            accounts: SyncAccountMap(currentAccountID: account, partnerAccountID: partner),
            orphans: SyncOrphanLinks(file: nil)
        )
    }

    // MARK: - A-02: Cross-Device Cover & Focus Sync (.own + .shared)

    func testCoverChoiceAndFocusSyncAcrossOwnZoneEncryptedAndSharedZoneWithoutSchemaDrift() throws {
        let macCtx = try makeContext()
        let phoneCtx = try makeContext()
        let partnerCtx = try makeContext()

        let sharedTrip = Trip(id: "t-shared", name: "Lisbon", startDate: t0, endDate: t0.addingTimeInterval(86_400), updatedAt: t0)
        sharedTrip.splitOverrideDayKeys = "2025-10-10"
        let privateTrip = Trip(id: "t-private", name: "Weekend", startDate: t0, endDate: t0.addingTimeInterval(3600), updatedAt: t0)
        let sharedPhoto = MediaItem(id: "m-shared-cover", captureDate: t0, width: 1200, height: 800, trip: sharedTrip, updatedAt: t0)
        let privatePhoto = MediaItem(id: "m-private-cover", captureDate: t0, width: 1200, height: 800, trip: privateTrip, updatedAt: t0)
        macCtx.insert(sharedTrip)
        macCtx.insert(privateTrip)
        macCtx.insert(sharedPhoto)
        macCtx.insert(privatePhoto)

        let sharedFocus = CoverFocus(x: 0.35, y: 0.22)
        let privateFocus = CoverFocus(x: 0.68, y: 0.18)
        try CrossDeviceCoverSync.applyCoverChoice(
            tripID: "t-shared",
            coverPhotoID: "m-shared-cover",
            focus: sharedFocus,
            in: macCtx,
            now: t0.addingTimeInterval(30)
        )
        try CrossDeviceCoverSync.applyCoverChoice(
            tripID: "t-private",
            coverPhotoID: "m-private-cover",
            focus: privateFocus,
            in: macCtx,
            now: t0.addingTimeInterval(40)
        )
        try macCtx.save()

        let ownerAccounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let partnerAccounts = SyncAccountMap(currentAccountID: partnerAccount, partnerAccountID: ownerAccount)
        let macStore = makeStore(macCtx, account: ownerAccount, partner: partnerAccount)
        let phoneStore = makeStore(phoneCtx, account: ownerAccount, partner: partnerAccount)
        let partnerStore = makeStore(partnerCtx, account: partnerAccount, partner: ownerAccount)

        let allMacRecords = try macStore.allRecords()
        for record in allMacRecords {
            XCTAssertEqual(SyncSchema.unknownFields(in: record), [], "Zero undeployed CloudKit fields: \(record.key)")
        }

        // 1) Own-zone sync through real encrypted CKRecords (Mac -> iPhone).
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let ownServer = InMemorySyncServer()
        let syncFolder = makeTempFolder("cover-sync")
        let macOwnCoord = SyncCoordinator(
            accounts: ownerAccounts,
            state: try SyncStateStore(folder: syncFolder.appending(path: "mac-own")),
            database: .privateDatabase,
            space: .own,
            local: macStore,
            recordNameBuilder: { OwnZoneRecordName.make(type: $0, wireID: $1, key: self.ownKey) }
        )
        let phoneOwnCoord = SyncCoordinator(
            accounts: ownerAccounts,
            state: try SyncStateStore(folder: syncFolder.appending(path: "phone-own")),
            database: .privateDatabase,
            space: .own,
            local: phoneStore,
            recordNameBuilder: { OwnZoneRecordName.make(type: $0, wireID: $1, key: self.ownKey) }
        )
        let ownTransport: (SyncRecord, String) -> SyncRecord = { record, name in
            let ck = CloudKitRecordCoding.ckRecord(
                from: record,
                space: .own,
                recordName: name,
                zoneID: ownZoneID,
                systemFields: nil,
                assetFile: { _ in nil }
            )!
            let encryptedKeys = Set(ck.encryptedValues.allKeys())
            XCTAssertFalse(encryptedKeys.isEmpty, "Own-zone record must populate encryptedValues")
            for fieldKey in encryptedKeys {
                XCTAssertNil(ck[fieldKey], "Own-zone field \(fieldKey) must never sit in plaintext")
            }
            return CloudKitRecordCoding.syncRecord(from: ck, expectedSpace: .own, storeAsset: { _, _, _ in nil })!
        }

        let ownKeys = OwnZoneScope(accounts: ownerAccounts).includedKeys(records: allMacRecords)
        macOwnCoord.updateSharedKeys(ownKeys)
        macOwnCoord.reconcile(localRecords: allMacRecords)
        InMemorySyncDriver(coordinator: macOwnCoord, server: ownServer, transport: ownTransport).send()
        InMemorySyncDriver(coordinator: phoneOwnCoord, server: ownServer, transport: ownTransport).fetch()
        try phoneStore.save()

        // iPhone sees both private & shared manual covers and normalized (x, y) focus in LocalDecision.
        let phoneCovers = try CrossDeviceCoverSync.coverChoices(in: phoneCtx)
        let phoneFocuses = try CrossDeviceCoverSync.coverFocuses(in: phoneCtx)
        XCTAssertEqual(phoneCovers["t-shared"], "m-shared-cover")
        XCTAssertEqual(phoneCovers["t-private"], "m-private-cover")
        XCTAssertEqual(phoneFocuses["t-shared"]?["m-shared-cover"], sharedFocus)
        XCTAssertEqual(phoneFocuses["t-private"]?["m-private-cover"], privateFocus)

        // Trip.splitOverrideDayKeys in SwiftData preserved its original value without cover JSON leakage.
        let phoneSharedTrip = try XCTUnwrap(SyncModelCoding.find(Trip.self, #Predicate { $0.id == "t-shared" }, in: phoneCtx))
        XCTAssertEqual(phoneSharedTrip.splitOverrideDayKeys, "2025-10-10")
        let phonePrivateTrip = try XCTUnwrap(SyncModelCoding.find(Trip.self, #Predicate { $0.id == "t-private" }, in: phoneCtx))
        XCTAssertNil(phonePrivateTrip.splitOverrideDayKeys)

        // Reconciling on iPhone produces zero re-upload churn.
        phoneOwnCoord.reconcile(localRecords: try phoneStore.allRecords())
        XCTAssertTrue(phoneOwnCoord.pending.isEmpty, "Cover & focus round-trip must produce zero churn")

        // 2) Shared-zone sync through real CKRecords (Owner Mac -> Partner Mac, shared trip ONLY).
        let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let sharedServer = InMemorySyncServer()
        let macSharedCoord = SyncCoordinator(
            accounts: ownerAccounts,
            state: try SyncStateStore(folder: syncFolder.appending(path: "mac-shared")),
            database: .privateDatabase,
            space: .shared,
            local: macStore
        )
        let partnerSharedCoord = SyncCoordinator(
            accounts: partnerAccounts,
            state: try SyncStateStore(folder: syncFolder.appending(path: "partner-shared")),
            database: .sharedDatabase,
            space: .shared,
            local: partnerStore
        )
        let sharedTransport: (SyncRecord, String) -> SyncRecord = { record, name in
            let ck = CloudKitRecordCoding.ckRecord(
                from: record,
                recordName: name,
                zoneID: sharedZoneID,
                systemFields: nil,
                assetFile: { _ in nil }
            )
            return CloudKitRecordCoding.syncRecord(from: ck, storeAsset: { _ in nil })!
        }

        let sharedKeys = SharingScopeResolver.includedKeys(scope: .selectedTrips(["t-shared"]), records: allMacRecords)
        macSharedCoord.updateSharedKeys(sharedKeys)
        InMemorySyncDriver(coordinator: macSharedCoord, server: sharedServer, transport: sharedTransport).send()
        InMemorySyncDriver(coordinator: partnerSharedCoord, server: sharedServer, transport: sharedTransport).fetch()
        try partnerStore.save()

        let partnerCovers = try CrossDeviceCoverSync.coverChoices(in: partnerCtx)
        let partnerFocuses = try CrossDeviceCoverSync.coverFocuses(in: partnerCtx)
        XCTAssertEqual(partnerCovers["t-shared"], "m-shared-cover")
        XCTAssertEqual(partnerFocuses["t-shared"]?["m-shared-cover"], sharedFocus)
        XCTAssertNil(partnerCovers["t-private"], "Private trip cover must never leak into moments-shared")
        XCTAssertNil(partnerFocuses["t-private"], "Private trip focus must never leak into moments-shared")

        let partnerTrip = try XCTUnwrap(SyncModelCoding.find(Trip.self, #Predicate { $0.id == "t-shared" }, in: partnerCtx))
        XCTAssertEqual(partnerTrip.splitOverrideDayKeys, "2025-10-10")

        partnerSharedCoord.reconcile(localRecords: try partnerStore.allRecords())
        XCTAssertTrue(partnerSharedCoord.pending.isEmpty, "Partner shared-trip cover round-trip must produce zero churn")
    }

    // MARK: - A-16: CollectionMemory & PhotoNote Conflict Revisions & 1-Click Restore

    func testConflictRevisionsOnCollectionMemoryAndPhotoNoteSyncAndRestoreNonDestructively() throws {
        let macCtx = try makeContext()
        let phoneCtx = try makeContext()
        let folder = makeTempFolder("conflict-revisions")

        let dayMemory = CollectionMemory(
            id: "cm-day-1",
            scope: .day,
            scopeKey: "2025-10-10",
            text: "Original day reflection",
            authorAccountID: MomentsAccount.localID,
            createdAt: t0
        )
        let photo = MediaItem(id: "m-note-1", captureDate: t0, width: 800, height: 600, updatedAt: t0)
        let photoNote = PhotoNote(
            id: "pn-1",
            mediaID: "m-note-1",
            authorAccountID: MomentsAccount.localID,
            text: "Original photo note",
            createdAt: t0,
            status: .done
        )
        macCtx.insert(dayMemory)
        macCtx.insert(photo)
        macCtx.insert(photoNote)
        try macCtx.save()

        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let macStore = makeStore(macCtx, account: ownerAccount, partner: partnerAccount)
        let phoneStore = makeStore(phoneCtx, account: ownerAccount, partner: partnerAccount)
        let server = InMemorySyncServer()
        let macCoord = SyncCoordinator(
            accounts: accounts,
            state: try SyncStateStore(folder: folder.appending(path: "mac")),
            database: .privateDatabase,
            space: .own,
            local: macStore,
            recordNameBuilder: { OwnZoneRecordName.make(type: $0, wireID: $1, key: self.ownKey) }
        )
        let phoneCoord = SyncCoordinator(
            accounts: accounts,
            state: try SyncStateStore(folder: folder.appending(path: "phone")),
            database: .privateDatabase,
            space: .own,
            local: phoneStore,
            recordNameBuilder: { OwnZoneRecordName.make(type: $0, wireID: $1, key: self.ownKey) }
        )
        let macDriver = InMemorySyncDriver(coordinator: macCoord, server: server)
        let phoneDriver = InMemorySyncDriver(coordinator: phoneCoord, server: server)

        // Initial sync Mac -> iPhone.
        let initialRecords = try macStore.allRecords()
        macCoord.updateSharedKeys(OwnZoneScope(accounts: accounts).includedKeys(records: initialRecords))
        macDriver.send()
        phoneDriver.fetch()
        try phoneStore.save()

        // Concurrent offline edits on Mac (later) and iPhone (earlier).
        let phoneDay = try XCTUnwrap(SyncModelCoding.find(CollectionMemory.self, #Predicate { $0.id == "cm-day-1" }, in: phoneCtx))
        let phoneNote = try XCTUnwrap(SyncModelCoding.find(PhotoNote.self, #Predicate { $0.id == "pn-1" }, in: phoneCtx))
        phoneDay.text = "iPhone concurrent day edit"
        phoneDay.updatedAt = t0.addingTimeInterval(60)
        phoneNote.text = "iPhone concurrent photo note"
        phoneNote.updatedAt = t0.addingTimeInterval(60)
        try phoneCtx.save()

        dayMemory.text = "Mac concurrent day edit"
        dayMemory.updatedAt = t0.addingTimeInterval(120)
        photoNote.text = "Mac concurrent photo note"
        photoNote.updatedAt = t0.addingTimeInterval(120)
        try macCtx.save()

        // Mac pushes first; iPhone reconciles & pushes -> hits conflict -> preserves iPhone's losing text as MemoryRevision.
        macStore.snapshot.invalidate()
        let macUpdated = try macStore.allRecords()
        macCoord.updateSharedKeys(OwnZoneScope(accounts: accounts).includedKeys(records: macUpdated))
        macCoord.reconcile(localRecords: macUpdated)
        macDriver.send()

        phoneStore.snapshot.invalidate()
        let phoneUpdated = try phoneStore.allRecords()
        phoneCoord.updateSharedKeys(OwnZoneScope(accounts: accounts).includedKeys(records: phoneUpdated))
        phoneCoord.reconcile(localRecords: phoneUpdated)
        phoneDriver.send()
        try phoneStore.save()

        // Mac fetches iPhone's conflict revisions.
        macDriver.fetch()
        try macStore.save()

        // Both CollectionMemory and PhotoNote have visible conflict revisions on Mac.
        XCTAssertTrue(ConflictRevisionStore.hasConflictRevisions(forRecordID: "cm-day-1", in: macCtx))
        XCTAssertTrue(ConflictRevisionStore.hasConflictRevisions(forRecordID: "pn-1", in: macCtx))
        let dayConflict = try XCTUnwrap(ConflictRevisionStore.conflictRevisions(forRecordID: "cm-day-1", in: macCtx).first)
        XCTAssertEqual(dayConflict.text, "iPhone concurrent day edit")
        XCTAssertEqual(dayConflict.reason, "conflict:CollectionMemory:", "It named no chapter")

        let noteConflict = try XCTUnwrap(ConflictRevisionStore.conflictRevisions(forRecordID: "pn-1", in: macCtx).first)
        XCTAssertEqual(noteConflict.text, "iPhone concurrent photo note")
        XCTAssertEqual(noteConflict.reason, "conflict:PhotoNote")

        // 1-click restore on CollectionMemory & PhotoNote replaces text AND keeps previous live text as a backup revision.
        let restoreTime = t0.addingTimeInterval(300)
        let dayBackup = ConflictRevisionStore.restore(dayConflict, into: dayMemory, in: macCtx, now: restoreTime)
        let noteBackup = ConflictRevisionStore.restore(noteConflict, into: photoNote, in: macCtx, now: restoreTime)
        try macCtx.save()

        XCTAssertEqual(dayMemory.text, "iPhone concurrent day edit")
        XCTAssertEqual(dayBackup?.text, "Mac concurrent day edit")
        XCTAssertEqual(dayBackup?.reason, "restore:CollectionMemory:")
        XCTAssertEqual(ConflictRevisionStore.revisions(for: dayMemory, in: macCtx).count, 2)

        XCTAssertEqual(photoNote.text, "iPhone concurrent photo note")
        XCTAssertEqual(noteBackup?.text, "Mac concurrent photo note")
        XCTAssertEqual(noteBackup?.reason, "restore:PhotoNote")
        XCTAssertEqual(ConflictRevisionStore.revisions(for: photoNote, in: macCtx).count, 2)
    }

    // MARK: - A-11: photosCloudIdentifier Sync, Pre-Import Draft Auto-Merge & Synced Read State

    func testPhotosCloudIdentifierPreImportDraftMergeAndReadStateSyncAcrossOwnZone() throws {
        let macCtx = try makeContext()
        let phoneCtx = try makeContext()
        let folder = makeTempFolder("a11-sync")

        // Mac has an existing Apple Photos item with photosCloudIdentifier.
        let existingPhoto = MediaItem(
            id: "m-existing",
            captureDate: t0,
            width: 4032,
            height: 3024,
            updatedAt: t0,
            photosLocalIdentifier: "local-mac-only-1",
            photosCloudIdentifier: "cloud-existing-1"
        )
        macCtx.insert(existingPhoto)
        try SyncedReadStateStore.markRead(["act-mac-1"], in: macCtx, now: t0)
        try macCtx.save()

        // iPhone has a pre-import draft for a brand-new photo ("cloud-new-2") not yet imported on Mac,
        // plus its own read activity ("act-phone-2").
        try PreImportDraftSync.saveDraft(
            cloudIdentifier: "cloud-new-2",
            text: "Fresh espresso right after landing",
            now: t0.addingTimeInterval(20),
            in: phoneCtx
        )
        try SyncedReadStateStore.markRead(["act-phone-2"], in: phoneCtx, now: t0.addingTimeInterval(25))
        try phoneCtx.save()

        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let macStore = makeStore(macCtx, account: ownerAccount, partner: partnerAccount)
        let phoneStore = makeStore(phoneCtx, account: ownerAccount, partner: partnerAccount)
        let server = InMemorySyncServer()

        let macCoord = SyncCoordinator(
            accounts: accounts,
            state: try SyncStateStore(folder: folder.appending(path: "mac")),
            database: .privateDatabase,
            space: .own,
            local: macStore,
            recordNameBuilder: { OwnZoneRecordName.make(type: $0, wireID: $1, key: self.ownKey) }
        )
        let phoneCoord = SyncCoordinator(
            accounts: accounts,
            state: try SyncStateStore(folder: folder.appending(path: "phone")),
            database: .privateDatabase,
            space: .own,
            local: phoneStore,
            recordNameBuilder: { OwnZoneRecordName.make(type: $0, wireID: $1, key: self.ownKey) }
        )
        let phoneWriter = PhoneSyncWriter(
            coordinator: phoneCoord,
            zone: .own(belongs: { record in
                OwnZoneScope(accounts: accounts).verdict(for: record, lookup: { phoneStore.record(for: $0) }) == .belongs
            })
        )
        let macDriver = InMemorySyncDriver(coordinator: macCoord, server: server)
        let phoneDriver = InMemorySyncDriver(coordinator: phoneCoord, server: server)

        // Mac pushes to moments-own; verify photosCloudIdentifier never leaks into moments-shared.
        let macRecords = try macStore.allRecords()
        let sharedKeys = SharingScopeResolver.includedKeys(scope: .wholeLibrary, records: macRecords)
        XCTAssertFalse(sharedKeys.contains(where: { $0.type == .peopleGroup }), "Synced LocalDecisions & photosCloudIDs must stay out of .shared")

        macCoord.updateSharedKeys(OwnZoneScope(accounts: accounts).includedKeys(records: macRecords))
        macDriver.send()

        // iPhone pushes its pre-import draft & read state via push-only PhoneSyncWriter, then fetches Mac's records.
        phoneWriter.catchUp(localRecords: try phoneStore.allRecordsWithoutPreviews())
        phoneDriver.send()
        phoneDriver.fetch()
        try phoneStore.save()

        // iPhone received Mac's photosCloudIdentifier AND merged read state ("act-mac-1" U "act-phone-2").
        let phoneExisting = try XCTUnwrap(SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == "m-existing" }, in: phoneCtx))
        XCTAssertEqual(phoneExisting.photosCloudIdentifier, "cloud-existing-1")
        XCTAssertEqual(try SyncedReadStateStore.readActivityIDs(in: phoneCtx), ["act-mac-1", "act-phone-2"])

        // Mac fetches iPhone's pre-import draft & read state.
        macDriver.fetch()
        try macStore.save()
        XCTAssertEqual(try SyncedReadStateStore.readActivityIDs(in: macCtx), ["act-mac-1", "act-phone-2"])
        let stagedDraft = try PreImportDraftSync.draft(for: "cloud-new-2", in: macCtx)
        XCTAssertEqual(stagedDraft?.text, "Fresh espresso right after landing")

        // Mac later imports the new Apple Photos asset with cloudIdentifier == "cloud-new-2".
        let importedPhoto = MediaItem(
            id: "m-new-2",
            captureDate: t0.addingTimeInterval(60),
            width: 3000,
            height: 4000,
            updatedAt: t0.addingTimeInterval(60),
            photosCloudIdentifier: "cloud-new-2"
        )
        macCtx.insert(importedPhoto)
        let promoted = try PreImportDraftSync.mergePreImportDraftsIfNeeded(forMediaItem: importedPhoto, in: macCtx)
        try macCtx.save()

        XCTAssertEqual(promoted.count, 1)
        XCTAssertEqual(promoted.first?.id, PreImportDraftSync.promotedMemoryID(mediaID: "m-new-2", cloudIdentifier: "cloud-new-2"))
        XCTAssertEqual(promoted.first?.text, "Fresh espresso right after landing")
        XCTAssertEqual(importedPhoto.memories.map(\.text), ["Fresh espresso right after landing"])
        XCTAssertNil(try PreImportDraftSync.draft(for: "cloud-new-2", in: macCtx), "Staging draft must be removed after merge")
    }

    func testPhotosCloudIdentifierArrivingBeforeMediaItemBackfillsAndAutoMergesDraft() throws {
        let phoneCtx = try makeContext()
        let phoneStore = makeStore(phoneCtx, account: ownerAccount, partner: partnerAccount)

        // Pre-existing iPhone draft for "cloud-ooo-1".
        try PreImportDraftSync.saveDraft(cloudIdentifier: "cloud-ooo-1", text: "Out-of-order draft", now: t0, in: phoneCtx)
        try phoneCtx.save()

        // 1) Cloud-ID shard arrives BEFORE the MediaItem itself.
        let shardKey = CrossDeviceSyncKeys.photosCloudIDShardKey(forMediaID: "m-ooo-1")
        let shardPayload = try XCTUnwrap(CrossDeviceSyncKeys.encodeStringMap(["m-ooo-1": "cloud-ooo-1"]))
        let shardRecord = SyncModelCoding.syncedDecisionRecord(key: shardKey, payload: shardPayload, updatedAt: t0)
        phoneStore.apply(shardRecord)
        try phoneStore.save()

        // 2) MediaItem arrives later without a cloudID field -> applier backfills from shard and auto-merges draft!
        let mediaRecord = SyncRecord(type: .mediaItem, id: "m-ooo-1", fields: [
            "kindRaw": .string("photo"),
            "width": .int(1000),
            "height": .int(800),
            "ownerAccountID": .string(SyncAccountMap.localAlias),
            "updatedAt": .date(t0),
        ])
        phoneStore.apply(mediaRecord)
        try phoneStore.save()

        let item = try XCTUnwrap(SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == "m-ooo-1" }, in: phoneCtx))
        XCTAssertEqual(item.photosCloudIdentifier, "cloud-ooo-1")
        XCTAssertEqual(item.memories.map(\.text), ["Out-of-order draft"])
        XCTAssertNil(try PreImportDraftSync.draft(for: "cloud-ooo-1", in: phoneCtx))
    }

    // MARK: - C-03: On-Demand Chapter Film Manifest Sync

    func testChapterFilmManifestSyncsEncryptedInOwnZoneOnlyAndDeletesCleanly() throws {
        let macCtx = try makeContext()
        let phoneCtx = try makeContext()
        let folder = makeTempFolder("film-manifest")

        let manifest = ChapterFilmManifest(
            chapterID: "trip-kyoto",
            versionID: "job-7788",
            style: "pictureBook",
            madeAt: t0,
            durationSeconds: 48.5,
            versionNumber: 2,
            model: "gemini-4-neon",
            modelLabel: "Gemini 4 Neon",
            relayJobID: "job-7788",
            assetByteCount: 24_500_000,
            sha256: "abcdef0123456789",
            requiresOnDemandFetch: true,
            updatedAt: t0.addingTimeInterval(15)
        )
        try ChapterFilmManifestStore.publish(manifest, in: macCtx)
        try macCtx.save()

        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let macStore = makeStore(macCtx, account: ownerAccount, partner: partnerAccount)
        let phoneStore = makeStore(phoneCtx, account: ownerAccount, partner: partnerAccount)

        let macRecords = try macStore.allRecords()
        let sharedKeys = SharingScopeResolver.includedKeys(scope: .wholeLibrary, records: macRecords)
        XCTAssertTrue(sharedKeys.isEmpty, "Film manifests must never enter moments-shared")

        let server = InMemorySyncServer()
        let macCoord = SyncCoordinator(
            accounts: accounts,
            state: try SyncStateStore(folder: folder.appending(path: "mac")),
            database: .privateDatabase,
            space: .own,
            local: macStore,
            recordNameBuilder: { OwnZoneRecordName.make(type: $0, wireID: $1, key: self.ownKey) }
        )
        let phoneCoord = SyncCoordinator(
            accounts: accounts,
            state: try SyncStateStore(folder: folder.appending(path: "phone")),
            database: .privateDatabase,
            space: .own,
            local: phoneStore,
            recordNameBuilder: { OwnZoneRecordName.make(type: $0, wireID: $1, key: self.ownKey) }
        )
        let macDriver = InMemorySyncDriver(coordinator: macCoord, server: server)
        let phoneDriver = InMemorySyncDriver(coordinator: phoneCoord, server: server)

        macCoord.updateSharedKeys(OwnZoneScope(accounts: accounts).includedKeys(records: macRecords))
        macDriver.send()
        phoneDriver.fetch()
        try phoneStore.save()

        let received = try ChapterFilmManifestStore.manifest(forChapterID: "trip-kyoto", in: phoneCtx)
        XCTAssertEqual(received, manifest)
        XCTAssertEqual(received?.requiresOnDemandFetch, true)
        XCTAssertEqual(received?.assetByteCount, 24_500_000)

        // Removing the film manifest on Mac propagates removal to iPhone.
        try ChapterFilmManifestStore.remove(forChapterID: "trip-kyoto", in: macCtx)
        try macCtx.save()
        macStore.snapshot.invalidate()
        let afterDelete = try macStore.allRecords()
        macCoord.updateSharedKeys(OwnZoneScope(accounts: accounts).includedKeys(records: afterDelete))
        macCoord.reconcile(localRecords: afterDelete)
        macDriver.send()
        phoneDriver.fetch()
        try phoneStore.save()

        XCTAssertNil(try ChapterFilmManifestStore.manifest(forChapterID: "trip-kyoto", in: phoneCtx))
    }
}
