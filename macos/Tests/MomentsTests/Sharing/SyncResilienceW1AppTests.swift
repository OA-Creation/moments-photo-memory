import CloudKit
import Foundation
import MomentsCore
import os
import Security
import SwiftData
import XCTest
@testable import Moments

/// W1 Mac app resilience tests covering:
/// - S-01: `.own` remote zone deletion recovery (reset preview state + re-reconcile);
/// - S-02: `inFlight` recordName match with legacy `systemFields` & `OwnZoneKeychain.resolveKey`
///   protection against delayed iCloud Keychain sync;
/// - S-03: retryable CloudKit error whitelist, `.limitExceeded` batch halving,
///   `OwnPreviewTransport` quota/rate-limit surfacing, and `ZoneDirectRead` `.tokenExpired` balance;
/// - S-07: `LibraryBackup` `AuthorNames` round-trip and `BackupController` midnight sleep schedule.
final class SyncResilienceW1AppTests: XCTestCase {
    private var folder: URL!
    private var containers: [ModelContainer] = []
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "SyncResilienceW1AppTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        containers.removeAll()
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    // MARK: - S-01: `.own` remote zone deletion recovery

    @MainActor
    func testOwnZoneRemoteDeletionClearsBasesNotifiesControllerAndRepopulatesOnReconcile() async throws {
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)

        let trip = Trip(id: "t-own-recreate", name: "Private Trip", updatedAt: t0)
        let photo = MediaItem(id: "m-own-recreate", captureDate: t0, width: 100, height: 100, title: "", trip: trip, updatedAt: t0)
        photo.ownerAccountID = MomentsAccount.localID
        modelContainer.mainContext.insert(trip)
        modelContainer.mainContext.insert(photo)
        try modelContainer.mainContext.save()

        let key = Data(repeating: 0x21, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let previewsZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)
        let previews = SharedPreviewFiles(folder: folder.appending(path: "s01-previews", directoryHint: .isDirectory))
        _ = try previews.write(Data("synthetic-preview".utf8), mediaID: "m-own-recreate")
        let accounts = SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: nil)

        let engine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "s01-own", directoryHint: .isDirectory),
                    recordNameKey: key
                )
            ],
            excludedZoneIDs: [previewsZoneID],
            accounts: accounts,
            previews: previews
        )

        let backend = ScriptedOwnPreviewBackend()
        let transport = OwnPreviewTransport(backend: backend, zoneID: previewsZoneID, nameKey: key, previews: previews)

        // Initial reconcile & confirmed upload + preview sync.
        let initialOut = await engine.reconcile(sharingScope: nil)
        XCTAssertEqual(initialOut.desiredOwnMediaIDs, ["m-own-recreate"])
        _ = await engine.testSendAndConfirmNextBatch(for: .own, now: t0)
        let baseKeysBefore = await engine.currentZoneKeys(space: .own)
        XCTAssertFalse(baseKeysBefore.isEmpty)
        await transport.syncPreviews(desiredMediaIDs: ["m-own-recreate"], sources: [], pruneStrays: true)
        XCTAssertEqual(backend.listCallCount, 1)

        // Wire ownZoneRecreated handler just like SharingController does.
        let recreated = OSAllocatedUnfairLock(initialState: false)
        await engine.setOwnZoneRecreatedHandler {
            recreated.withLock { $0 = true }
        }

        // Remote deletion of `moments-own` triggers recovery.
        await engine.testHandleOwnZoneRemotelyDeleted()
        XCTAssertTrue(recreated.withLock { $0 }, "onOwnZoneRecreated must fire on remote .own deletion")
        let keysAfterDelete = await engine.currentZoneKeys(space: .own)
        XCTAssertTrue(keysAfterDelete.isEmpty, "stale bases must be cleared so local records re-upload")

        // Resetting transport forces re-listing and re-upload after cloud previews were wiped too.
        backend.wipeServer()
        await transport.resetKnownServerState()
        let rebuiltOut = await engine.reconcile(sharingScope: nil)
        XCTAssertEqual(rebuiltOut.desiredOwnMediaIDs, ["m-own-recreate"])
        let statusAfterReconcile = await engine.status(for: .own)
        XCTAssertGreaterThan(statusAfterReconcile.pendingCount, 0, "local own records must be re-queued after recreate")

        await transport.syncPreviews(desiredMediaIDs: rebuiltOut.desiredOwnMediaIDs, sources: [], pruneStrays: false)
        XCTAssertEqual(backend.listCallCount, 2, "resetKnownServerState must force a fresh server listing")
        XCTAssertEqual(backend.presentNames, [OwnPreviewTransport.recordName(mediaID: "m-own-recreate", key: key)])
    }

    // MARK: - S-02: Keychain race guard & inFlight recordName match

    func testOwnZoneKeychainResolveKeyDefersWhenRemoteZoneAlreadyHasKeyedRecords() async throws {
        let backend = TestKeychainBackend()
        let acct = "_synthetic-delayed-keychain"

        // Empty keychain + remote zone already has ok-* records -> MUST NOT mint a conflicting key.
        let awaiting = try await OwnZoneKeychain.resolveKey(
            accountID: acct,
            backend: backend,
            remoteZoneHasKeyedRecords: { true }
        )
        XCTAssertEqual(awaiting, .awaitingKeychainSync)
        XCTAssertNil(try OwnZoneKeychain.loadExistingKey(accountID: acct, backend: backend))
        XCTAssertEqual(backend.addCount, 0)

        // Empty keychain + remote probe unavailable (offline -> nil) -> also defers safely.
        let offline = try await OwnZoneKeychain.resolveKey(
            accountID: acct,
            backend: backend,
            remoteZoneHasKeyedRecords: { nil }
        )
        XCTAssertEqual(offline, .awaitingKeychainSync)
        XCTAssertEqual(backend.addCount, 0)

        // Empty keychain + remote zone confirmed absent/empty (false) -> creates key cleanly.
        let created = try await OwnZoneKeychain.resolveKey(
            accountID: acct,
            backend: backend,
            remoteZoneHasKeyedRecords: { false }
        )
        guard case .key(let minted) = created else {
            return XCTFail("expected a newly created key when remote zone has no keyed records")
        }
        XCTAssertEqual(minted.count, 32)
        XCTAssertEqual(backend.addCount, 1)

        // Subsequent call returns existing key immediately without probing CloudKit.
        let probed = OSAllocatedUnfairLock(initialState: false)
        let reused = try await OwnZoneKeychain.resolveKey(
            accountID: acct,
            backend: backend,
            remoteZoneHasKeyedRecords: {
                probed.withLock { $0 = true }
                return true
            }
        )
        XCTAssertEqual(reused, .key(minted))
        XCTAssertFalse(probed.withLock { $0 }, "existing key must return without remote probe")
    }

    @MainActor
    func testInFlightMatchesArchivedSystemFieldsRecordNameWithoutInfiniteLoop() async throws {
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)

        let oldKey = Data(repeating: 0x11, count: 32)
        let newKey = Data(repeating: 0x22, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let accounts = SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: nil)

        // Engine runs with `newKey`, but fetches a record created earlier under `oldKey`.
        let engine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "s02-own", directoryHint: .isDirectory),
                    recordNameKey: newKey
                )
            ],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: folder.appending(path: "s02-previews", directoryHint: .isDirectory))
        )

        let legacyName = OwnZoneRecordName.make(type: .trip, wireID: "t-key-mismatch", key: oldKey)
        var wireTrip = SyncRecord(type: .trip, id: "t-key-mismatch")
        wireTrip["name"] = .string("Initial")
        wireTrip["updatedAt"] = .date(t0)
        wireTrip[SyncSchema.idField] = .string("t-key-mismatch")
        let fetchedCK = try XCTUnwrap(
            CloudKitRecordCoding.ckRecord(
                from: wireTrip,
                space: .own,
                recordName: legacyName,
                zoneID: ownZoneID,
                systemFields: nil,
                assetFile: { _ in nil }
            )
        )
        await engine.testApplyFetched(modifications: [fetchedCK])

        // Edit the fetched trip locally and reconcile.
        let trips = try modelContainer.mainContext.fetch(FetchDescriptor<Trip>())
        let localTrip = try XCTUnwrap(trips.first { $0.id == "t-key-mismatch" })
        localTrip.name = "Updated Under New Key"
        localTrip.updatedAt = t0.addingTimeInterval(60)
        try modelContainer.mainContext.save()

        await engine.reconcile(sharingScope: nil)
        let pendingBeforeSend = await engine.status(for: .own).pendingCount
        XCTAssertEqual(pendingBeforeSend, 1)

        // Sending & confirming MUST key `inFlight` by `legacyName` and drain pending to 0.
        let sentNames = await engine.testSendAndConfirmNextBatch(for: .own, now: t0.addingTimeInterval(60))
        XCTAssertEqual(sentNames, [legacyName])
        let pendingAfterSend = await engine.status(for: .own).pendingCount
        XCTAssertEqual(pendingAfterSend, 0, "matching inFlight by actual CKRecord recordName must prevent infinite re-upload")
    }

    // MARK: - S-03: Retryable errors, `.limitExceeded` batch halving, transport & direct read

    func testSendFailureDispositionWhitelistsRetryableErrorsAndHalvesLimitExceeded() {
        XCTAssertEqual(CloudSyncEngine.sendFailureDisposition(for: .serverResponseLost), .retry)
        XCTAssertEqual(CloudSyncEngine.sendFailureDisposition(for: .batchRequestFailed), .retry)
        XCTAssertEqual(CloudSyncEngine.sendFailureDisposition(for: .assetFileModified), .retry)
        XCTAssertEqual(CloudSyncEngine.sendFailureDisposition(for: .limitExceeded), .halveBatchAndRetry)
        XCTAssertEqual(CloudSyncEngine.sendFailureDisposition(for: .quotaExceeded), .quotaExceeded)
        XCTAssertEqual(CloudSyncEngine.sendFailureDisposition(for: .invalidArguments), .refuse)
    }

    @MainActor
    func testCloudSyncEngineRetriesTransientErrorsAndHalvesBatchSizeOnLimitExceeded() async throws {
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)

        let trip = Trip(id: "t-retry", name: "Retry Trip", updatedAt: t0)
        modelContainer.mainContext.insert(trip)
        try modelContainer.mainContext.save()

        let key = Data(repeating: 0x33, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let engine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "s03-own", directoryHint: .isDirectory),
                    recordNameKey: key
                )
            ],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: nil),
            previews: SharedPreviewFiles(folder: folder.appending(path: "s03-previews", directoryHint: .isDirectory))
        )

        await engine.reconcile(sharingScope: nil)
        let pendingInitial = await engine.status(for: .own).pendingCount
        let limitInitial = await engine.testSendBatchLimit(for: .own)
        XCTAssertEqual(pendingInitial, 1)
        XCTAssertEqual(limitInitial, CloudSyncEngine.defaultSendBatchLimit)

        // Retryable errors MUST keep the change in pending.
        for code in [CKError.Code.serverResponseLost, .batchRequestFailed, .assetFileModified] {
            await engine.testSimulateSendFailure(CKError(code), for: .own, now: t0)
            let pendingAfterRetryable = await engine.status(for: .own).pendingCount
            XCTAssertEqual(pendingAfterRetryable, 1, "CKError.\(code) must remain queued for retry")
        }

        // `.limitExceeded` keeps the change queued AND halves the batch size once per batch.
        await engine.testSimulateSendFailure(CKError(.limitExceeded), for: .own, now: t0)
        let pendingAfterLimit = await engine.status(for: .own).pendingCount
        let limitAfterFirst = await engine.testSendBatchLimit(for: .own)
        XCTAssertEqual(pendingAfterLimit, 1)
        XCTAssertEqual(limitAfterFirst, CloudSyncEngine.defaultSendBatchLimit / 2)

        await engine.testSimulateSendFailure(CKError(.limitExceeded), for: .own, now: t0)
        let limitAfterSecond = await engine.testSendBatchLimit(for: .own)
        XCTAssertEqual(limitAfterSecond, CloudSyncEngine.defaultSendBatchLimit / 4)

        // Permanent refusal removes the item from pending.
        await engine.testSimulateSendFailure(CKError(.invalidArguments), for: .own, now: t0)
        let pendingAfterRefused = await engine.status(for: .own).pendingCount
        XCTAssertEqual(pendingAfterRefused, 0)
    }

    func testOwnPreviewTransportSurfacesQuotaExceededAndHonorsRateLimitBackoff() async throws {
        let key = Data(repeating: 0x44, count: 32)
        let zoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)
        let previews = SharedPreviewFiles(folder: folder.appending(path: "s03-transport", directoryHint: .isDirectory))
        _ = try previews.write(Data("preview-a".utf8), mediaID: "m1")
        _ = try previews.write(Data("preview-b".utf8), mediaID: "m2")

        let clock = OSAllocatedUnfairLock(initialState: t0)
        let backend = ScriptedOwnPreviewBackend()
        backend.nextModifySaveError = CKError(.quotaExceeded)

        let transport = OwnPreviewTransport(
            backend: backend,
            zoneID: zoneID,
            nameKey: key,
            previews: previews,
            uploadBatchSize: 1,
            now: { clock.withLock { $0 } }
        )

        let quotaSurfaced = OSAllocatedUnfairLock(initialState: false)
        await transport.setQuotaExceededHandler { _ in
            quotaSurfaced.withLock { $0 = true }
        }

        await transport.syncPreviews(desiredMediaIDs: ["m1", "m2"], sources: [], pruneStrays: false)
        XCTAssertTrue(quotaSurfaced.withLock { $0 }, "per-record quotaExceeded must surface to handler")
        let heldAfterQuota = await transport.isStorageHeld
        XCTAssertTrue(heldAfterQuota, "quotaExceeded must activate SyncStorageHold")
        XCTAssertEqual(backend.modifyCalls, 1, "remaining upload batches must stop once quota is exceeded")

        // Another pass while held makes zero upload attempts.
        await transport.syncPreviews(desiredMediaIDs: ["m1", "m2"], sources: [], pruneStrays: false)
        XCTAssertEqual(backend.modifyCalls, 1)

        // Release hold and inject rate limit with Retry-After = 30s.
        await transport.tryNow()
        let heldAfterTryNow = await transport.isStorageHeld
        XCTAssertFalse(heldAfterTryNow)
        backend.nextModifySaveError = CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 30.0])
        await transport.syncPreviews(desiredMediaIDs: ["m1", "m2"], sources: [], pruneStrays: false)
        let retryAt = await transport.rateLimitRetryAt
        XCTAssertEqual(retryAt, t0.addingTimeInterval(30))
        let callsAfterLimit = backend.modifyCalls

        // Calling again before 30s elapses skips hammering the backend.
        clock.withLock { $0 = t0.addingTimeInterval(10) }
        await transport.syncPreviews(desiredMediaIDs: ["m1", "m2"], sources: [], pruneStrays: false)
        XCTAssertEqual(backend.modifyCalls, callsAfterLimit)

        // After 30s elapses with healthy backend, both previews upload cleanly.
        backend.nextModifySaveError = nil
        clock.withLock { $0 = t0.addingTimeInterval(31) }
        await transport.syncPreviews(desiredMediaIDs: ["m1", "m2"], sources: [], pruneStrays: false)
        XCTAssertEqual(backend.presentNames.count, 2)
    }

    @MainActor
    func testDirectReadTokenExpiredBalancesFetchPassWithoutClearingPriorTrouble() async throws {
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)

        let key = Data(repeating: 0x55, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let engine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "s03-direct", directoryHint: .isDirectory),
                    recordNameKey: key
                )
            ],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: nil),
            previews: SharedPreviewFiles(folder: folder.appending(path: "s03-direct-previews", directoryHint: .isDirectory))
        )

        await engine.testSeedFetchTrouble(.busy, in: .own)
        let result = await engine.testSimulateDirectReadTokenExpired(in: .own, answeredFirstPage: true)
        XCTAssertTrue(result.expired, "changeTokenExpired must mark token file expired")
        XCTAssertEqual(result.trouble, .busy, "interrupted direct read must not falsely clear prior fetch trouble")
    }

    // MARK: - S-07: Backup AuthorNames & BackupController midnight sleep

    @MainActor
    func testLibraryBackupPreservesAndRestoresAuthorNamesOnCurrentSchema() throws {
        let suiteName = "moments-w1-author-names-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let location = LibraryLocation(
            storeURL: folder.appending(path: "Moments.store"),
            correctionLogURL: folder.appending(path: "trip-corrections.jsonl")
        )
        let container = try MomentsPersistence.makeContainer(url: location.storeURL)
        container.mainContext.insert(MediaItem(id: "synthetic-author-photo"))
        try container.mainContext.save()

        defaults.set("Alex", forKey: AuthorNames.myNameKey)
        defaults.set("Sam", forKey: AuthorNames.partnerNameKey)

        let backup = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults, now: t0)

        // Restore onto a fresh defaults domain (simulating a new Mac).
        let targetSuiteName = "moments-w1-author-names-target-\(UUID().uuidString)"
        let targetDefaults = try XCTUnwrap(UserDefaults(suiteName: targetSuiteName))
        defer { targetDefaults.removePersistentDomain(forName: targetSuiteName) }

        try LibraryBackup.scheduleRestore(from: backup, location: location)
        let notice = try XCTUnwrap(LibraryBackup.performPendingRestore(location: location, defaults: targetDefaults, now: t0.addingTimeInterval(600)))
        XCTAssertNil(notice.failure)
        XCTAssertEqual(targetDefaults.string(forKey: AuthorNames.myNameKey), "Alex")
        XCTAssertEqual(targetDefaults.string(forKey: AuthorNames.partnerNameKey), "Sam")
    }

    @MainActor
    func testBackupControllerSleepsUntilLocalMidnightOnceTodaysBackupIsDone() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let dayStart = calendar.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 0, minute: 0, second: 0))!
        let backedUpAt = dayStart.addingTimeInterval(9 * 3_600) // 09:00 UTC
        let checkedAt = dayStart.addingTimeInterval(14 * 3_600 + 1_800) // 14:30 UTC (9.5h before midnight)
        let entry = BackupEntry(
            folderName: "2026-12-11 daily",
            manifest: BackupManifest(kind: .daily, createdAt: backedUpAt, appVersion: "1.0.0", schemaVersion: "11.0.0")
        )

        let delayWhenDone = BackupController.nextCheckDelaySeconds(
            newest: entry,
            failed: false,
            now: checkedAt,
            calendar: calendar
        )
        XCTAssertEqual(delayWhenDone, 9.5 * 3_600 + BackupController.midnightMarginSeconds, accuracy: 0.1)

        // When failed or no backup today, falls back to the 1-hour interval.
        let delayWhenFailed = BackupController.nextCheckDelaySeconds(
            newest: entry,
            failed: true,
            now: checkedAt,
            calendar: calendar
        )
        XCTAssertEqual(delayWhenFailed, BackupController.checkIntervalSeconds)

        let yesterday = BackupEntry(
            folderName: "2026-12-10 daily",
            manifest: BackupManifest(kind: .daily, createdAt: dayStart.addingTimeInterval(-3_600), appVersion: "1.0.0", schemaVersion: "11.0.0")
        )
        let delayWhenYesterday = BackupController.nextCheckDelaySeconds(
            newest: yesterday,
            failed: false,
            now: checkedAt,
            calendar: calendar
        )
        XCTAssertEqual(delayWhenYesterday, BackupController.checkIntervalSeconds)
    }

    // MARK: - X-05: LibraryDecisions cache refresh after sync write

    @MainActor
    func testLibraryDecisionsReloadFromStoreRefreshesSyncedKeysWithoutClobberingDirty() async throws {
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)

        let decisions = LibraryDecisions()
        decisions.configure(container: modelContainer, importingFrom: nil)

        // Simulate a background sync context writing a new LocalDecision row directly to SQLite.
        let bgContext = ModelContext(modelContainer)
        let syncedKey = "moments.test.syncedDecision"
        let dirtyKey = "moments.test.dirtyDecision"
        let encodedSynced = try XCTUnwrap(LibraryDecisions.encode(["Lisbon", "Porto"]))
        bgContext.insert(LocalDecision(key: syncedKey, value: encodedSynced))
        let encodedOldDirty = try XCTUnwrap(LibraryDecisions.encode("stale-from-store"))
        bgContext.insert(LocalDecision(key: dirtyKey, value: encodedOldDirty))
        try bgContext.save()

        // Local in-memory edit on `dirtyKey` has not been flushed yet.
        decisions.set("fresh-local-value", forKey: dirtyKey)

        // Reloading from store picks up `syncedKey` while keeping `dirtyKey`'s in-memory edit intact.
        decisions.reloadFromStore()
        XCTAssertEqual(decisions.stringArray(forKey: syncedKey), ["Lisbon", "Porto"])
        XCTAssertEqual(decisions.string(forKey: dirtyKey), "fresh-local-value")
        await decisions.flush()
    }
}

// MARK: - Test Doubles

private final class TestKeychainBackend: OwnZoneKeychainBackend, @unchecked Sendable {
    private struct Key: Hashable {
        let service: String
        let account: String
        let synchronizable: Bool
    }

    private let lock = NSLock()
    private var storage: [Key: Data] = [:]
    private(set) var addCount = 0

    private func makeKey(_ query: [String: Any]) -> Key {
        Key(
            service: query[kSecAttrService as String] as? String ?? "",
            account: query[kSecAttrAccount as String] as? String ?? "",
            synchronizable: (query[kSecAttrSynchronizable as String] as? Bool) ?? false
        )
    }

    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, data: Data?) {
        lock.withLock {
            guard let data = storage[makeKey(query)] else { return (errSecItemNotFound, nil) }
            return (errSecSuccess, data)
        }
    }

    func add(_ item: [String: Any]) -> OSStatus {
        lock.withLock {
            addCount += 1
            let key = makeKey(item)
            if storage[key] != nil { return errSecDuplicateItem }
            guard let data = item[kSecValueData as String] as? Data else { return errSecParam }
            storage[key] = data
            return errSecSuccess
        }
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        lock.withLock {
            storage.removeValue(forKey: makeKey(query)) != nil ? errSecSuccess : errSecItemNotFound
        }
    }
}

private final class ScriptedOwnPreviewBackend: OwnPreviewCloudBackend, @unchecked Sendable {
    private struct State {
        var presentNames: Set<String> = []
        var listCallCount = 0
        var modifyCalls = 0
        var nextModifySaveError: (any Error)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var presentNames: Set<String> { state.withLock { $0.presentNames } }
    var listCallCount: Int { state.withLock { $0.listCallCount } }
    var modifyCalls: Int { state.withLock { $0.modifyCalls } }
    var nextModifySaveError: (any Error)? {
        get { state.withLock { $0.nextModifySaveError } }
        set { state.withLock { $0.nextModifySaveError = newValue } }
    }

    func wipeServer() {
        state.withLock { $0.presentNames.removeAll() }
    }

    func ensureZone(_ zoneID: CKRecordZone.ID) async throws {}

    func listPresentRecordNames(in zoneID: CKRecordZone.ID) async throws -> Set<String> {
        state.withLock {
            $0.listCallCount += 1
            return $0.presentNames
        }
    }

    func modifyRecords(
        saving: [CKRecord],
        deleting: [CKRecord.ID]
    ) async throws -> (saved: Set<CKRecord.ID>, deleted: Set<CKRecord.ID>) {
        let outcome = try await modifyRecordsDetailed(saving: saving, deleting: deleting)
        return (outcome.saved, outcome.deleted)
    }

    func modifyRecordsDetailed(
        saving: [CKRecord],
        deleting: [CKRecord.ID]
    ) async throws -> OwnPreviewModifyOutcome {
        state.withLock { s in
            s.modifyCalls += 1
            if let error = s.nextModifySaveError, !saving.isEmpty {
                var saveErrors: [CKRecord.ID: any Error] = [:]
                for record in saving {
                    saveErrors[record.recordID] = error
                }
                return OwnPreviewModifyOutcome(saved: [], deleted: [], saveErrors: saveErrors)
            }
            var saved = Set<CKRecord.ID>()
            for record in saving {
                s.presentNames.insert(record.recordID.recordName)
                saved.insert(record.recordID)
            }
            var deleted = Set<CKRecord.ID>()
            for id in deleting {
                s.presentNames.remove(id.recordName)
                deleted.insert(id)
            }
            return OwnPreviewModifyOutcome(saved: saved, deleted: deleted)
        }
    }

    func fetchRecord(with id: CKRecord.ID) async throws -> CKRecord? {
        nil
    }
}
