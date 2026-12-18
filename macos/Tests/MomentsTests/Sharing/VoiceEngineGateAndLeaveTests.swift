import CloudKit
import Foundation
import MomentsCore
import os
import SwiftData
import XCTest
@testable import Moments

/// Falsifiable tests for V14-5a (HIGH RISK, sync engine):
/// 1. `VoiceMemoriesFlag` OFF blocks upload, direct-read (`isKnownAsIs`), fetch/apply,
///    deletions, arrivals, `hasRemainingOwnZoneRecords`, and ghost eviction (0/0/0);
///    ON syncs shared voice + audio, isolates private-photo voice, rejects SHA-256 mismatch,
///    and emits `.voiceMemory` arrival notifications.
/// 2. Toggling `VoiceMemoriesFlag` OFF -> ON -> OFF -> ON never loses local data or audio
///    and never triggers a re-send storm; metadata edits skip `.immutable` audio asset.
/// 3. Leaving sharing (`SharingController.removeReceivedRecords`, 18 tables) deletes
///    partner voice rows and `VoiceMemories/Cache/` files while preserving 100% of own voice.
/// 4. `OwnZoneGhostEviction` protects voice-attached photos and cleans orphan synced voices
///    when ON, while remaining 0-eviction byte-identical when OFF.
/// 5. Evicted audio re-fetches one record on demand (`desiredKeys == ["audio"]`) with
///    SHA-256 verification and rejects tampered payloads.
@MainActor
final class VoiceEngineGateAndLeaveTests: XCTestCase {
    private let ownerAccount = "_owner0000000000000000000000000001"
    private let partnerAccount = "_partner00000000000000000000000002"
    private let ownKey = Data(repeating: 0x5A, count: 32)
    private let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
    private let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private var tempFolder: URL!
    private var containers: [ModelContainer] = []

    override func setUpWithError() throws {
        tempFolder = try SyntheticAudioFixture.makeVerifiedTempDirectory(name: "moments-v14-5a")
    }

    override func tearDown() {
        containers.removeAll()
        if let tempFolder { try? FileManager.default.removeItem(at: tempFolder) }
        super.tearDown()
    }

    private func makeContainer() throws -> ModelContainer {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        return container
    }

    private func makeEngine(
        container: ModelContainer,
        folderName: String,
        voiceAudioRoot: URL,
        voiceMemoriesEnabled: @escaping @Sendable () -> Bool
    ) throws -> CloudSyncEngine {
        let root = tempFolder.appending(path: folderName, directoryHint: .isDirectory)
        let previews = SharedPreviewFiles(folder: root.appending(path: "previews", directoryHint: .isDirectory))
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let zones: [CloudSyncEngine.ZoneRegistration] = [
            .init(space: .shared, zoneID: sharedZoneID, stateFolder: root.appending(path: "shared", directoryHint: .isDirectory)),
            .init(space: .own, zoneID: ownZoneID, stateFolder: root.appending(path: "own", directoryHint: .isDirectory), recordNameKey: ownKey),
        ]
        return try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: zones,
            accounts: accounts,
            previews: previews,
            voiceAudioRoot: voiceAudioRoot,
            voiceMemoriesEnabled: voiceMemoriesEnabled
        )
    }

    private func writeSyntheticFixture(name: String, frequencyHz: Double = 440.0) throws -> (url: URL, data: Data, sha256: String) {
        let url = tempFolder.appending(path: "\(name).m4a")
        let data = try SyntheticAudioFixture.writeM4A(to: url, durationSeconds: 0.8, frequencyHz: frequencyHz)
        return (url, data, VoiceMemoryRules.sha256Hex(of: data))
    }

    private func makeIncomingVoiceCKRecord(
        id: String,
        mediaID: String,
        authorAccountID: String,
        audioURL: URL,
        sha256: String,
        byteCount: Int,
        transcript: String?,
        space: SyncSpace
    ) throws -> CKRecord {
        var rec = SyncRecord(type: .voiceMemory, id: id, fields: [
            SyncSchema.idField: .string(id),
            "mediaID": .reference(mediaID),
            "authorAccountID": .string(authorAccountID),
            "durationSeconds": .double(0.8),
            "codecRaw": .string(VoiceMemoryRules.defaultCodecRaw),
            "byteCount": .int(byteCount),
            "audioSHA256": .string(sha256),
            "waveformBins": .data(WaveformBins.silent),
            "audio": .asset(SyncAssetRef(sha256: sha256, byteCount: byteCount, pixelWidth: 0, pixelHeight: 0)),
            "createdAt": .date(t0),
            "updatedAt": .date(t0),
        ])
        if let transcript { rec.fields["transcript"] = .string(transcript) }
        let recordName = space == .own
            ? OwnZoneRecordName.make(type: .voiceMemory, wireID: id, key: ownKey)
            : SyncRecordName.make(type: .voiceMemory, id: id)
        let zoneID = space == .own ? ownZoneID : sharedZoneID
        return try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: rec, space: space, recordName: recordName, zoneID: zoneID,
            systemFields: nil, assetFileByField: { field, _ in field == "audio" ? audioURL : nil }
        ))
    }

    // MARK: - 1. Flag OFF 0/0/0 gate vs Flag ON sync, isolation, SHA check & arrival notification

    func testVoiceFlagOffBlocksAllPathsAndFlagOnSyncsIsolatesAndNotifies() async throws {
        XCTAssertFalse(VoiceMemoriesFlag.defaultEnabled, "VoiceMemoriesFlag must remain default OFF")

        let container = try makeContainer()
        let ctx = container.mainContext
        let voiceRoot = VoiceAudioStore.rootFolder(in: tempFolder.appending(path: "gate-store", directoryHint: .isDirectory))

        let sharedTrip = Trip(id: "t-shared", name: "Shared", updatedAt: t0)
        let privateTrip = Trip(id: "t-private", name: "Private", updatedAt: t0)
        let sharedPhoto = MediaItem(id: "m-shared", captureDate: t0, width: 800, height: 600, trip: sharedTrip, updatedAt: t0)
        let privatePhoto = MediaItem(id: "m-private", captureDate: t0, width: 800, height: 600, trip: privateTrip, updatedAt: t0)
        let sharedFixture = try writeSyntheticFixture(name: "own-shared", frequencyHz: 440)
        let privateFixture = try writeSyntheticFixture(name: "own-private", frequencyHz: 520)
        let storedShared = try VoiceAudioStore.storeSyncedAudio(from: sharedFixture.url, voiceID: "v-own-shared", bucket: .own, in: voiceRoot)
        let storedPrivate = try VoiceAudioStore.storeSyncedAudio(from: privateFixture.url, voiceID: "v-own-private", bucket: .own, in: voiceRoot)

        let sharedVoice = VoiceMemory(
            id: "v-own-shared", mediaID: "m-shared", authorAccountID: SyncAccountMap.localAlias,
            durationSeconds: 0.8, codecRaw: VoiceMemoryRules.defaultCodecRaw,
            byteCount: storedShared.byteCount, audioSHA256: storedShared.sha256,
            waveformBins: WaveformBins.silent, transcript: "Waves at sunset",
            createdAt: t0, updatedAt: t0
        )
        let privateVoice = VoiceMemory(
            id: "v-own-private", mediaID: "m-private", authorAccountID: SyncAccountMap.localAlias,
            durationSeconds: 0.8, codecRaw: VoiceMemoryRules.defaultCodecRaw,
            byteCount: storedPrivate.byteCount, audioSHA256: storedPrivate.sha256,
            waveformBins: WaveformBins.silent, transcript: "Private note",
            createdAt: t0, updatedAt: t0
        )
        ctx.insert(sharedTrip); ctx.insert(privateTrip)
        ctx.insert(sharedPhoto); ctx.insert(privatePhoto)
        ctx.insert(sharedVoice); ctx.insert(privateVoice)
        try ctx.save()

        // 1A) Flag OFF: 0 sent in .shared and .own.
        let engineOff = try makeEngine(container: container, folderName: "engine-off", voiceAudioRoot: voiceRoot, voiceMemoriesEnabled: { false })
        await engineOff.testCompleteFetchPass(forZoneID: sharedZoneID)
        await engineOff.testCompleteFetchPass(forZoneID: ownZoneID)
        let arrivedOff = OSAllocatedUnfairLock<[SyncArrival]>(initialState: [])
        await engineOff.setArrivalsHandler { batch in arrivedOff.withLock { $0.append(contentsOf: batch) } }
        await engineOff.reconcile(sharingScope: .selectedTrips(["t-shared"]))

        let sharedPendingOff = await engineOff.testPendingKeys(for: sharedZoneID)
        let ownPendingOff = await engineOff.testPendingKeys(for: ownZoneID)
        XCTAssertTrue(sharedPendingOff.saves.filter { $0.type == .voiceMemory }.isEmpty, "flag OFF must send 0 voice records in .shared")
        XCTAssertTrue(ownPendingOff.saves.filter { $0.type == .voiceMemory }.isEmpty, "flag OFF must send 0 voice records in .own")

        // 1B) Flag OFF: direct-read `isKnownAsIs == true`, `applyFetched` receives 0 rows / 0 audio files / 0 deletions / 0 arrivals.
        let partnerFixture = try writeSyntheticFixture(name: "partner-voice", frequencyHz: 660)
        let incomingShared = try makeIncomingVoiceCKRecord(
            id: "v-from-partner", mediaID: "m-shared", authorAccountID: partnerAccount,
            audioURL: partnerFixture.url, sha256: partnerFixture.sha256, byteCount: partnerFixture.data.count,
            transcript: "Hallo vom Meer", space: .shared
        )
        let incomingOwn = try makeIncomingVoiceCKRecord(
            id: "v-from-other-mac", mediaID: "m-private", authorAccountID: ownerAccount,
            audioURL: partnerFixture.url, sha256: partnerFixture.sha256, byteCount: partnerFixture.data.count,
            transcript: "From other Mac", space: .own
        )
        let knownSharedOff = await engineOff.testIsKnownAsIs(incomingShared, in: .shared)
        let knownOwnOff = await engineOff.testIsKnownAsIs(incomingOwn, in: .own)
        XCTAssertTrue(knownSharedOff, "flag OFF must treat VoiceMemory as known-as-is")
        XCTAssertTrue(knownOwnOff, "flag OFF must treat OwnVoiceMemory as known-as-is")

        let ownDeleteName = OwnZoneRecordName.make(type: .voiceMemory, wireID: "v-own-private", key: ownKey)
        await engineOff.testApplyFetched(
            modifications: [incomingShared, incomingOwn],
            deletions: [(id: CKRecord.ID(recordName: ownDeleteName, zoneID: ownZoneID), type: "OwnVoiceMemory")]
        )
        let checkOff = ModelContext(container)
        XCTAssertNil(try SyncModelCoding.find(VoiceMemory.self, #Predicate { $0.id == "v-from-partner" }, in: checkOff))
        XCTAssertNil(try SyncModelCoding.find(VoiceMemory.self, #Predicate { $0.id == "v-from-other-mac" }, in: checkOff))
        XCTAssertNotNil(try SyncModelCoding.find(VoiceMemory.self, #Predicate { $0.id == "v-own-private" }, in: checkOff))
        XCTAssertNil(VoiceAudioStore.existingAudioFileURL(for: "v-from-partner", in: voiceRoot))
        XCTAssertTrue(arrivedOff.withLock { $0 }.isEmpty, "flag OFF must emit 0 voice arrivals")

        // 1C) `hasRemainingOwnZoneRecords` is false when only VoiceMemory exists and flag OFF.
        let voiceOnlyContainer = try makeContainer()
        let onlyPhoto = MediaItem(id: "m-only", captureDate: t0, width: 100, height: 100, updatedAt: t0)
        onlyPhoto.sourceRaw = SyncModelCoding.sharedSourceRaw
        onlyPhoto.ownerAccountID = partnerAccount
        voiceOnlyContainer.mainContext.insert(onlyPhoto)
        voiceOnlyContainer.mainContext.insert(VoiceMemory(
            id: "v-only", mediaID: "m-only", authorAccountID: SyncAccountMap.localAlias,
            durationSeconds: 0.8, byteCount: storedShared.byteCount, audioSHA256: storedShared.sha256,
            createdAt: t0, updatedAt: t0
        ))
        try voiceOnlyContainer.mainContext.save()
        let voiceOnlyOff = try makeEngine(container: voiceOnlyContainer, folderName: "voice-only-off", voiceAudioRoot: voiceRoot, voiceMemoriesEnabled: { false })
        let hasOwnOff = await voiceOnlyOff.testHasRemainingOwnZoneRecords()
        XCTAssertFalse(hasOwnOff)

        // 1D) Flag ON: shared voice syncs in .shared with CKAsset, private voice stays in .own only,
        // incoming partner voice stores Cache/ audio and emits `.voiceMemory` arrival notification.
        let engineOn = try makeEngine(container: container, folderName: "engine-on", voiceAudioRoot: voiceRoot, voiceMemoriesEnabled: { true })
        await engineOn.testCompleteFetchPass(forZoneID: sharedZoneID)
        await engineOn.testCompleteFetchPass(forZoneID: ownZoneID)
        let arrivedOn = OSAllocatedUnfairLock<[SyncArrival]>(initialState: [])
        await engineOn.setArrivalsHandler { batch in arrivedOn.withLock { $0.append(contentsOf: batch) } }
        await engineOn.reconcile(sharingScope: .selectedTrips(["t-shared"]))

        let sharedPendingOn = await engineOn.testPendingKeys(for: sharedZoneID)
        let ownPendingOn = await engineOn.testPendingKeys(for: ownZoneID)
        XCTAssertTrue(sharedPendingOn.saves.contains(SyncRecordKey(.voiceMemory, "v-own-shared")))
        XCTAssertFalse(sharedPendingOn.saves.contains(SyncRecordKey(.voiceMemory, "v-own-private")), "private-photo voice must never enter .shared")
        XCTAssertTrue(ownPendingOn.saves.contains(SyncRecordKey(.voiceMemory, "v-own-private")))

        let outgoingShared = await engineOn.testBuildOutgoingRecords(for: .shared)
        let encodedVoice = try XCTUnwrap(outgoingShared.saves.first { $0.recordType == "VoiceMemory" })
        XCTAssertNotNil(encodedVoice["audio"] as? CKAsset, "new VoiceMemory must attach audio CKAsset")

        // Incoming ambient voice (no transcript) + incoming transcribed voice.
        let ambientFixture = try writeSyntheticFixture(name: "partner-ambient", frequencyHz: 330)
        let incomingAmbient = try makeIncomingVoiceCKRecord(
            id: "v-partner-ambient", mediaID: "m-shared", authorAccountID: partnerAccount,
            audioURL: ambientFixture.url, sha256: ambientFixture.sha256, byteCount: ambientFixture.data.count,
            transcript: nil, space: .shared
        )
        // Tampered inbound audio (declared SHA does not match bytes) must NOT write to Cache/.
        let tampered = try makeIncomingVoiceCKRecord(
            id: "v-partner-tampered", mediaID: "m-shared", authorAccountID: partnerAccount,
            audioURL: ambientFixture.url, sha256: ambientFixture.sha256, byteCount: ambientFixture.data.count,
            transcript: "Bad audio", space: .shared
        )
        tampered["audioSHA256"] = partnerFixture.sha256 as NSString
        await engineOn.testApplyFetched(modifications: [incomingShared, incomingAmbient, tampered])

        let verifyOn = ModelContext(container)
        XCTAssertEqual(try SyncModelCoding.find(VoiceMemory.self, #Predicate { $0.id == "v-from-partner" }, in: verifyOn)?.transcript, "Hallo vom Meer")
        XCTAssertEqual(VoiceAudioStore.existingAudioFileURL(for: "v-from-partner", in: voiceRoot)?.bucket, .cache)
        XCTAssertEqual(VoiceAudioStore.existingAudioFileURL(for: "v-partner-ambient", in: voiceRoot)?.bucket, .cache)
        XCTAssertNil(VoiceAudioStore.existingAudioFileURL(for: "v-partner-tampered", in: voiceRoot), "mismatched SHA-256 inbound audio must not write to cache")

        let arrivals = arrivedOn.withLock { $0 }
        let speechArrival = try XCTUnwrap(arrivals.first { $0.recordID == "v-from-partner" })
        XCTAssertEqual(speechArrival.kind, .voiceMemory)
        XCTAssertEqual(speechArrival.text, "Hallo vom Meer")
        let speechContent = PartnerNotifier.content(for: .single(speechArrival), partner: "Sam")
        XCTAssertEqual(speechContent.title, "Sam left a voice memory")
        XCTAssertEqual(speechContent.body, "Hallo vom Meer")

        let ambientArrival = try XCTUnwrap(arrivals.first { $0.recordID == "v-partner-ambient" })
        XCTAssertEqual(ambientArrival.kind, .voiceMemory)
        XCTAssertEqual(ambientArrival.text, "")
        let ambientContent = PartnerNotifier.content(for: .single(ambientArrival), partner: "Sam")
        XCTAssertEqual(ambientContent.title, "Sam left a voice memory")
        XCTAssertEqual(ambientContent.body, "Open Moments to see it.")
    }

    // MARK: - 2. Toggling flag OFF -> ON -> OFF -> ON never loses data or storms re-sends

    func testTogglingVoiceFlagNeverLosesDataOrStormsResends() async throws {
        let container = try makeContainer()
        let ctx = container.mainContext
        let voiceRoot = VoiceAudioStore.rootFolder(in: tempFolder.appending(path: "toggle-store", directoryHint: .isDirectory))

        let trip = Trip(id: "t-toggle", name: "Toggle Trip", updatedAt: t0)
        let photo = MediaItem(id: "m-toggle", captureDate: t0, width: 640, height: 480, trip: trip, updatedAt: t0)
        let fixture = try writeSyntheticFixture(name: "toggle-voice", frequencyHz: 480)
        let stored = try VoiceAudioStore.storeSyncedAudio(from: fixture.url, voiceID: "v-toggle", bucket: .own, in: voiceRoot)
        let voice = VoiceMemory(
            id: "v-toggle", mediaID: "m-toggle", authorAccountID: SyncAccountMap.localAlias,
            durationSeconds: 0.8, byteCount: stored.byteCount, audioSHA256: stored.sha256,
            transcript: "Initial words", createdAt: t0, updatedAt: t0
        )
        ctx.insert(trip); ctx.insert(photo); ctx.insert(voice)
        try ctx.save()

        let flagLock = OSAllocatedUnfairLock<Bool>(initialState: false)
        let engine = try makeEngine(
            container: container, folderName: "toggle-engine", voiceAudioRoot: voiceRoot,
            voiceMemoriesEnabled: { flagLock.withLock { $0 } }
        )
        await engine.testMarkZoneComplete(forZoneID: sharedZoneID)
        await engine.testMarkZoneComplete(forZoneID: ownZoneID)

        // Pass 1 (OFF): 0 voice saves queued.
        await engine.reconcile(sharingScope: .selectedTrips(["t-toggle"]))
        var pending = await engine.testPendingKeys(for: sharedZoneID)
        XCTAssertFalse(pending.saves.contains(SyncRecordKey(.voiceMemory, "v-toggle")))

        // Pass 2 (ON): queued once, then confirmed as uploaded in base.
        flagLock.withLock { $0 = true }
        await engine.reconcile(sharingScope: .selectedTrips(["t-toggle"]))
        pending = await engine.testPendingKeys(for: sharedZoneID)
        XCTAssertTrue(pending.saves.contains(SyncRecordKey(.voiceMemory, "v-toggle")))
        let sent = await engine.testSendAndConfirmNextBatch(for: .shared)
        XCTAssertTrue(sent.contains(SyncRecordName.make(type: .voiceMemory, id: "v-toggle")))
        let sentOwn = await engine.testSendAndConfirmNextBatch(for: .own)
        XCTAssertTrue(sentOwn.contains(OwnZoneRecordName.make(type: .voiceMemory, wireID: "v-toggle", key: ownKey)))

        // Pass 3 (OFF): 0 saves, 0 deletes; local row and Own/ audio file untouched.
        flagLock.withLock { $0 = false }
        await engine.reconcile(sharingScope: .selectedTrips(["t-toggle"]))
        pending = await engine.testPendingKeys(for: sharedZoneID)
        let ownPending = await engine.testPendingKeys(for: ownZoneID)
        XCTAssertTrue(pending.saves.filter { $0.type == .voiceMemory }.isEmpty)
        XCTAssertTrue(pending.deletes.filter { $0.type == .voiceMemory }.isEmpty, "toggling OFF must never queue deletes")
        XCTAssertTrue(ownPending.deletes.filter { $0.type == .voiceMemory }.isEmpty)
        XCTAssertNotNil(VoiceAudioStore.existingAudioFileURL(for: "v-toggle", in: voiceRoot))

        // Pass 4 (ON again): 0 re-send storm because base digest still matches local!
        flagLock.withLock { $0 = true }
        await engine.reconcile(sharingScope: .selectedTrips(["t-toggle"]))
        pending = await engine.testPendingKeys(for: sharedZoneID)
        let ownPendingAfter = await engine.testPendingKeys(for: ownZoneID)
        XCTAssertTrue(pending.saves.filter { $0.type == .voiceMemory }.isEmpty, "toggling ON again must not storm re-sends")
        XCTAssertTrue(ownPendingAfter.saves.filter { $0.type == .voiceMemory }.isEmpty)

        // Verify data + file 100% preserved.
        let verifyCtx = ModelContext(container)
        let preserved = try XCTUnwrap(try SyncModelCoding.find(VoiceMemory.self, #Predicate { $0.id == "v-toggle" }, in: verifyCtx))
        XCTAssertEqual(preserved.transcript, "Initial words")
        XCTAssertEqual(VoiceAudioStore.existingAudioFileURL(for: "v-toggle", in: voiceRoot)?.bucket, .own)
    }

    // MARK: - 3. Leave-Sharing 18-Table Cleanup (removes partner voice & Cache/, keeps 100% own voice)

    func testRemoveReceivedRecordsCleansPartnerVoiceAndCacheKeepingOwnVoice() throws {
        let container = try makeContainer()
        let ctx = container.mainContext
        let voiceRoot = VoiceAudioStore.rootFolder(in: tempFolder.appending(path: "leave-store", directoryHint: .isDirectory))

        let partnerTrip = Trip(id: "t-partner", name: "Partner Trip", updatedAt: t0)
        let ownTrip = Trip(id: "t-own", name: "Own Trip", updatedAt: t0)
        let partnerPhoto = MediaItem(id: "m-partner", captureDate: t0, width: 800, height: 600, source: .file, trip: partnerTrip, updatedAt: t0)
        partnerPhoto.sourceRaw = SyncModelCoding.sharedSourceRaw
        partnerPhoto.ownerAccountID = partnerAccount
        let ownPhoto = MediaItem(id: "m-own", captureDate: t0, width: 800, height: 600, source: .file, trip: ownTrip, updatedAt: t0)
        ownPhoto.ownerAccountID = SyncAccountMap.localAlias

        let fixture = try writeSyntheticFixture(name: "leave-audio")
        let pOnPartner = try VoiceAudioStore.storeSyncedAudio(from: fixture.url, voiceID: "v-partner-on-p", bucket: .cache, in: voiceRoot)
        let pOnOwn = try VoiceAudioStore.storeSyncedAudio(from: fixture.url, voiceID: "v-partner-on-own", bucket: .cache, in: voiceRoot)
        let ownOnPartner = try VoiceAudioStore.storeSyncedAudio(from: fixture.url, voiceID: "v-own-on-p", bucket: .cache, in: voiceRoot)
        let ownOnOwn = try VoiceAudioStore.storeSyncedAudio(from: fixture.url, voiceID: "v-own-keep", bucket: .own, in: voiceRoot)

        ctx.insert(partnerTrip); ctx.insert(ownTrip)
        ctx.insert(partnerPhoto); ctx.insert(ownPhoto)
        ctx.insert(VoiceMemory(id: "v-partner-on-p", mediaID: "m-partner", authorAccountID: partnerAccount, durationSeconds: 0.8, byteCount: pOnPartner.byteCount, audioSHA256: pOnPartner.sha256, createdAt: t0, updatedAt: t0))
        ctx.insert(VoiceMemory(id: "v-partner-on-own", mediaID: "m-own", authorAccountID: partnerAccount, durationSeconds: 0.8, byteCount: pOnOwn.byteCount, audioSHA256: pOnOwn.sha256, createdAt: t0, updatedAt: t0))
        ctx.insert(VoiceMemory(id: "v-own-on-p", mediaID: "m-partner", authorAccountID: SyncAccountMap.localAlias, durationSeconds: 0.8, byteCount: ownOnPartner.byteCount, audioSHA256: ownOnPartner.sha256, createdAt: t0, updatedAt: t0))
        ctx.insert(VoiceMemory(id: "v-own-keep", mediaID: "m-own", authorAccountID: SyncAccountMap.localAlias, durationSeconds: 0.8, byteCount: ownOnOwn.byteCount, audioSHA256: ownOnOwn.sha256, createdAt: t0, updatedAt: t0))
        try ctx.save()

        // Runs unconditionally even while VoiceMemoriesFlag.isEnabled == false!
        try SharingController.removeReceivedRecords(in: container, previews: nil, voiceAudioRoot: voiceRoot, removeThumbnails: false)

        let verify = ModelContext(container)
        let remaining = try verify.fetch(FetchDescriptor<VoiceMemory>())
        XCTAssertEqual(remaining.map(\.id), ["v-own-keep"], "only own voice on surviving own photo must remain")
        XCTAssertNil(VoiceAudioStore.existingAudioFileURL(for: "v-partner-on-p", in: voiceRoot))
        XCTAssertNil(VoiceAudioStore.existingAudioFileURL(for: "v-partner-on-own", in: voiceRoot))
        XCTAssertNil(VoiceAudioStore.existingAudioFileURL(for: "v-own-on-p", in: voiceRoot))
        XCTAssertEqual(VoiceAudioStore.existingAudioFileURL(for: "v-own-keep", in: voiceRoot)?.bucket, .own)
    }

    // MARK: - 4. OwnZoneGhostEviction: flag OFF = 0 evicted; flag ON protects voice photo & cleans orphan

    func testOwnZoneGhostEvictionVoiceProtectionAndFlagOffZeroEviction() async throws {
        let fixture = try writeSyntheticFixture(name: "ghost-audio")

        // 4A) Flag OFF: 0 voice memories evicted even when dangling.
        let containerOff = try makeContainer()
        let rootOff = VoiceAudioStore.rootFolder(in: tempFolder.appending(path: "ghost-off", directoryHint: .isDirectory))
        let storedDanglingOff = try VoiceAudioStore.storeSyncedAudio(from: fixture.url, voiceID: "v-dangling-off", bucket: .cache, in: rootOff)
        containerOff.mainContext.insert(VoiceMemory(
            id: "v-dangling-off", mediaID: "m-missing", authorAccountID: SyncAccountMap.localAlias,
            durationSeconds: 0.8, byteCount: storedDanglingOff.byteCount, audioSHA256: storedDanglingOff.sha256,
            createdAt: t0, updatedAt: t0
        ))
        try containerOff.mainContext.save()
        let resultOff = try await OwnZoneGhostEviction.evictUnbackedGhosts(
            in: containerOff.mainContext,
            ownZoneBaseKeys: [SyncRecordKey(.voiceMemory, "v-dangling-off")],
            otherZonesHold: { _ in false },
            previews: nil, avatars: nil, photosSource: nil,
            voiceAudioRoot: rootOff, voiceMemoriesEnabled: false
        )
        XCTAssertEqual(resultOff.evictedVoiceMemoryCount, 0, "flag OFF must evict 0 voice memories")
        XCTAssertNotNil(VoiceAudioStore.existingAudioFileURL(for: "v-dangling-off", in: rootOff))

        // 4B) Flag ON: voice-attached unbacked photo is protected; dangling synced voice + cache file are evicted.
        let containerOn = try makeContainer()
        let ctx = containerOn.mainContext
        let rootOn = VoiceAudioStore.rootFolder(in: tempFolder.appending(path: "ghost-on", directoryHint: .isDirectory))
        let protectedPhoto = MediaItem(id: "m-voice-protected", captureDate: t0, width: 640, height: 480, source: .file, updatedAt: t0)
        protectedPhoto.sourceRaw = SyncModelCoding.sharedSourceRaw
        protectedPhoto.ownerAccountID = SyncAccountMap.localAlias
        let storedKeep = try VoiceAudioStore.storeSyncedAudio(from: fixture.url, voiceID: "v-keep-photo", bucket: .own, in: rootOn)
        let storedOrphan = try VoiceAudioStore.storeSyncedAudio(from: fixture.url, voiceID: "v-orphan", bucket: .cache, in: rootOn)
        ctx.insert(protectedPhoto)
        ctx.insert(VoiceMemory(id: "v-keep-photo", mediaID: "m-voice-protected", authorAccountID: SyncAccountMap.localAlias, durationSeconds: 0.8, byteCount: storedKeep.byteCount, audioSHA256: storedKeep.sha256, createdAt: t0, updatedAt: t0))
        ctx.insert(VoiceMemory(id: "v-orphan", mediaID: "m-already-gone", authorAccountID: SyncAccountMap.localAlias, durationSeconds: 0.8, byteCount: storedOrphan.byteCount, audioSHA256: storedOrphan.sha256, createdAt: t0, updatedAt: t0))
        try ctx.save()

        let resultOn = try await OwnZoneGhostEviction.evictUnbackedGhosts(
            in: ctx,
            ownZoneBaseKeys: [SyncRecordKey(.mediaItem, "m-voice-protected"), SyncRecordKey(.voiceMemory, "v-orphan")],
            otherZonesHold: { _ in false },
            previews: nil, avatars: nil, photosSource: nil,
            voiceAudioRoot: rootOn, voiceMemoriesEnabled: true
        )
        try ctx.save()
        XCTAssertEqual(resultOn.evictedMediaCount, 0, "photo with VoiceMemory must be protected from ghost eviction")
        XCTAssertEqual(resultOn.evictedVoiceMemoryCount, 1)
        let remaining = try ModelContext(containerOn).fetch(FetchDescriptor<VoiceMemory>())
        XCTAssertEqual(remaining.map(\.id), ["v-keep-photo"])
        XCTAssertNil(VoiceAudioStore.existingAudioFileURL(for: "v-orphan", in: rootOn))
        XCTAssertEqual(VoiceAudioStore.existingAudioFileURL(for: "v-keep-photo", in: rootOn)?.bucket, .own)
    }

    // MARK: - 5. Evicted audio on-demand re-fetch (`desiredKeys: ["audio"]`) + SHA-256 rejection

    func testEvictedAudioRefetchesOneRecordOnDemandAndRejectsSHA256Mismatch() async throws {
        let storeFolder = tempFolder.appending(path: "refetch-store", directoryHint: .isDirectory)
        let goodFixture = try writeSyntheticFixture(name: "refetch-good", frequencyHz: 440)
        let wrongFixture = try writeSyntheticFixture(name: "refetch-wrong", frequencyHz: 880)
        XCTAssertNotEqual(goodFixture.sha256, wrongFixture.sha256)

        final class MockVoiceBackend: VoiceAudioCloudBackend, @unchecked Sendable {
            private let lock = OSAllocatedUnfairLock<([String: CKRecord], [(CKRecord.ID, [CKRecord.FieldKey])])>(initialState: ([:], []))

            func put(_ record: CKRecord) {
                lock.withLock { $0.0[record.recordID.recordName] = record }
            }

            var calls: [(CKRecord.ID, [CKRecord.FieldKey])] {
                lock.withLock { $0.1 }
            }

            func fetchVoiceAudioRecord(with id: CKRecord.ID, desiredKeys: [CKRecord.FieldKey]) async throws -> CKRecord? {
                lock.withLock { state in
                    state.1.append((id, desiredKeys))
                    return state.0[id.recordName]
                }
            }
        }

        let sharedBackend = MockVoiceBackend()
        let ownBackend = MockVoiceBackend()
        let partnerID = "v-partner-evicted"
        let ownID = "v-own-evicted"
        let badID = "v-bad-sha"

        let partnerRec = CKRecord(recordType: "VoiceMemory", recordID: CKRecord.ID(recordName: SyncRecordName.make(type: .voiceMemory, id: partnerID), zoneID: sharedZoneID))
        partnerRec["audio"] = CKAsset(fileURL: goodFixture.url)
        sharedBackend.put(partnerRec)

        let ownRec = CKRecord(recordType: "OwnVoiceMemory", recordID: CKRecord.ID(recordName: OwnZoneRecordName.make(type: .voiceMemory, wireID: ownID, key: ownKey), zoneID: ownZoneID))
        ownRec["audio"] = CKAsset(fileURL: goodFixture.url)
        ownBackend.put(ownRec)

        let badRec = CKRecord(recordType: "VoiceMemory", recordID: CKRecord.ID(recordName: SyncRecordName.make(type: .voiceMemory, id: badID), zoneID: sharedZoneID))
        badRec["audio"] = CKAsset(fileURL: wrongFixture.url)
        sharedBackend.put(badRec)

        // 5A) Flag OFF: 0 backend calls, returns nil.
        let storeOff = VoiceAudioStore(storeFolder: storeFolder, platform: .macOS, isEnabled: { false })
        await storeOff.configure(ownBackend: ownBackend, ownZoneID: ownZoneID, ownNameKey: ownKey, sharedBackend: sharedBackend, sharedZoneID: sharedZoneID)
        let offURL = await storeOff.fetchAudioOnDemand(voiceID: partnerID, expectedSHA256: goodFixture.sha256, isOwn: false)
        XCTAssertNil(offURL)
        XCTAssertEqual(sharedBackend.calls.count, 0)

        // 5B) Flag ON: partner evicted audio fetches exactly 1 record with desiredKeys == ["audio"] and caches locally.
        let storeOn = VoiceAudioStore(storeFolder: storeFolder, platform: .macOS, isEnabled: { true })
        await storeOn.configure(ownBackend: ownBackend, ownZoneID: ownZoneID, ownNameKey: ownKey, sharedBackend: sharedBackend, sharedZoneID: sharedZoneID)
        let partnerURL = await storeOn.fetchAudioOnDemand(voiceID: partnerID, expectedSHA256: goodFixture.sha256, isOwn: false)
        XCTAssertNotNil(partnerURL)
        XCTAssertEqual(sharedBackend.calls.count, 1)
        XCTAssertEqual(sharedBackend.calls[0].1, ["audio"])
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(partnerURL)), goodFixture.data)

        // Second call hits local Cache/ with 0 extra CloudKit fetches.
        let cachedHit = await storeOn.fetchAudioOnDemand(voiceID: partnerID, expectedSHA256: goodFixture.sha256, isOwn: false)
        XCTAssertEqual(cachedHit, partnerURL)
        XCTAssertEqual(sharedBackend.calls.count, 1)

        // 5C) Own evicted audio fetches from ownBackend with keyed recordName and desiredKeys == ["audio"].
        let ownURL = await storeOn.fetchAudioOnDemand(voiceID: ownID, expectedSHA256: goodFixture.sha256, isOwn: true)
        XCTAssertNotNil(ownURL)
        XCTAssertEqual(ownBackend.calls.count, 1)
        XCTAssertEqual(ownBackend.calls[0].0.recordName, OwnZoneRecordName.make(type: .voiceMemory, wireID: ownID, key: ownKey))
        XCTAssertEqual(ownBackend.calls[0].1, ["audio"])

        // 5D) SHA-256 mismatch is rejected and writes 0 bytes to Cache/.
        let rejectedURL = await storeOn.fetchAudioOnDemand(voiceID: badID, expectedSHA256: goodFixture.sha256, isOwn: false)
        XCTAssertNil(rejectedURL, "SHA-256 mismatch must be rejected")
        let cachedBad = await storeOn.existingAudio(for: badID)
        XCTAssertNil(cachedBad, "rejected audio must never be persisted to disk")
    }

    // MARK: - 6. Refused-slice hardening (missing-file voice slice drains into valid records behind it)

    func testBuildBatchDrainsPastFullyRefusedMissingAudioVoiceSliceToValidRecords() async throws {
        let container = try makeContainer()
        let ctx = container.mainContext
        let voiceRoot = VoiceAudioStore.rootFolder(in: tempFolder.appending(path: "refused-slice-store", directoryHint: .isDirectory))

        let trip = Trip(id: "t-slice", name: "Slice Trip", updatedAt: t0)
        let photo = MediaItem(id: "m-slice", captureDate: t0, width: 640, height: 480, trip: trip, updatedAt: t0)
        let memory = Memory(id: "mem-slice", text: "Anchor memory", authorAccountID: SyncAccountMap.localAlias, createdAt: t0, updatedAt: t0, mediaItem: photo)
        ctx.insert(trip); ctx.insert(photo); ctx.insert(memory)
        try ctx.save()

        let engine = try makeEngine(
            container: container, folderName: "refused-slice-engine", voiceAudioRoot: voiceRoot,
            voiceMemoriesEnabled: { true }
        )
        await engine.testMarkZoneComplete(forZoneID: sharedZoneID)
        await engine.testMarkZoneComplete(forZoneID: ownZoneID)
        await engine.reconcile(sharingScope: .selectedTrips(["t-slice"]))
        _ = await engine.testSendAndConfirmNextBatch(for: .shared)

        // Now queue 3 missing-file voice memories (alphabetically first at rank 3)
        // followed by 1 valid voice memory (with real .m4a file) and 1 valid comment (rank 4).
        let fixture = try writeSyntheticFixture(name: "slice-valid", frequencyHz: 440)
        let validStored = try VoiceAudioStore.storeSyncedAudio(from: fixture.url, voiceID: "v-z-valid", bucket: .own, in: voiceRoot)
        for idx in 1...3 {
            ctx.insert(VoiceMemory(
                id: "v-a-missing-\(idx)", mediaID: "m-slice", authorAccountID: SyncAccountMap.localAlias,
                durationSeconds: 0.8, byteCount: validStored.byteCount, audioSHA256: validStored.sha256,
                transcript: "Missing file \(idx)", createdAt: t0, updatedAt: t0
            ))
        }
        ctx.insert(VoiceMemory(
            id: "v-z-valid", mediaID: "m-slice", authorAccountID: SyncAccountMap.localAlias,
            durationSeconds: 0.8, byteCount: validStored.byteCount, audioSHA256: validStored.sha256,
            transcript: "Valid audio present", createdAt: t0, updatedAt: t0
        ))
        ctx.insert(Comment(id: "c-after-voices", memoryID: "mem-slice", text: "Valid comment behind refused slice", authorAccountID: SyncAccountMap.localAlias, createdAt: t0, updatedAt: t0))
        try ctx.save()

        await engine.reconcile(sharingScope: .selectedTrips(["t-slice"]), localChanges: .unknown)

        // With batchLimit = 2, slice 1 is ONLY [v-a-missing-1, v-a-missing-2] (100% refused).
        // `encodeNextBatch` must drain past it into slice 2 (refusing v-a-missing-3 and encoding v-z-valid).
        let batch = await engine.testEncodeNextBatch(for: .shared, batchLimit: 2)
        let savedNames = batch.saves.map(\.recordID.recordName)
        XCTAssertTrue(savedNames.contains(SyncRecordName.make(type: .voiceMemory, id: "v-z-valid")),
                      "buildBatch must keep draining past a fully-refused slice so valid records go out; got saves=\(savedNames)")
        let expectedRefused = (1...3).map { SyncRecordName.make(type: .voiceMemory, id: "v-a-missing-\($0)") }
        XCTAssertEqual(Set(batch.refusedRecordNames), Set(expectedRefused),
                       "all refused missing-file voice records must be returned for syncEngine.state removal")
        let pendingAfter = await engine.testPendingKeys(for: sharedZoneID)
        for idx in 1...3 {
            XCTAssertFalse(pendingAfter.saves.contains(SyncRecordKey(.voiceMemory, "v-a-missing-\(idx)")))
        }
        XCTAssertTrue(pendingAfter.saves.contains(SyncRecordKey(.comment, "c-after-voices")),
                      "valid comment behind the slice remains queued for the next batch")
    }
}
