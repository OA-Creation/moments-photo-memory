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

        await engineOn.testPassOverOwnZone()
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
        XCTAssertNil(try SyncModelCoding.find(VoiceMemory.self, #Predicate { $0.id == "v-partner-tampered" }, in: verifyOn), "mismatched SHA-256 inbound record must not insert SwiftData row")

        let arrivals = arrivedOn.withLock { $0 }
        XCTAssertFalse(arrivals.contains { $0.recordID == "v-partner-tampered" }, "mismatched SHA-256 inbound record must not fire arrival notification")
        let speechArrival = try XCTUnwrap(arrivals.first { $0.recordID == "v-from-partner" })
        XCTAssertEqual(speechArrival.kind, .voiceMemory)
        XCTAssertEqual(speechArrival.text, "Hallo vom Meer")
        let speechContent = PartnerNotifier.content(for: .single(speechArrival), partner: "Sam")
        let partner = "Sam"
        let voiceTitle = String(localized: "\(partner) left a voice memory", table: "Recent")
        XCTAssertEqual(speechContent.title, voiceTitle)
        XCTAssertEqual(speechContent.body, "Hallo vom Meer")

        let ambientArrival = try XCTUnwrap(arrivals.first { $0.recordID == "v-partner-ambient" })
        XCTAssertEqual(ambientArrival.kind, .voiceMemory)
        XCTAssertEqual(ambientArrival.text, "")
        let ambientContent = PartnerNotifier.content(for: .single(ambientArrival), partner: "Sam")
        XCTAssertEqual(ambientContent.title, voiceTitle)
        XCTAssertEqual(ambientContent.body, String(localized: "Open Moments to see it.", table: "Recent"))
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
        let sentOwn = await engine.testPassOverOwnZone()
        XCTAssertTrue(sentOwn.contains(OwnZoneRecordName.make(type: .voiceMemory, wireID: "v-toggle", key: ownKey)))
        let sent = await engine.testSendAndConfirmNextBatch(for: .shared)
        XCTAssertTrue(sent.contains(SyncRecordName.make(type: .voiceMemory, id: "v-toggle")))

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
        // Own recording on partner's photo lives in `.own` on Mac; leaving sharing saves its
        // sound beside the text file, then deletes the orphan row and its `.own` audio.
        let ownOnPartner = try VoiceAudioStore.storeSyncedAudio(from: fixture.url, voiceID: "v-own-on-p", bucket: .own, in: voiceRoot)
        let ownOnOwn = try VoiceAudioStore.storeSyncedAudio(from: fixture.url, voiceID: "v-own-keep", bucket: .own, in: voiceRoot)

        ctx.insert(partnerTrip); ctx.insert(ownTrip)
        ctx.insert(partnerPhoto); ctx.insert(ownPhoto)
        ctx.insert(VoiceMemory(id: "v-partner-on-p", mediaID: "m-partner", authorAccountID: partnerAccount, durationSeconds: 0.8, byteCount: pOnPartner.byteCount, audioSHA256: pOnPartner.sha256, createdAt: t0, updatedAt: t0))
        ctx.insert(VoiceMemory(id: "v-partner-on-own", mediaID: "m-own", authorAccountID: partnerAccount, durationSeconds: 0.8, byteCount: pOnOwn.byteCount, audioSHA256: pOnOwn.sha256, createdAt: t0, updatedAt: t0))
        ctx.insert(VoiceMemory(id: "v-own-on-p", mediaID: "m-partner", authorAccountID: SyncAccountMap.localAlias, durationSeconds: 0.8, byteCount: ownOnPartner.byteCount, audioSHA256: "", createdAt: t0, updatedAt: t0))
        ctx.insert(VoiceMemory(id: "v-own-keep", mediaID: "m-own", authorAccountID: SyncAccountMap.localAlias, durationSeconds: 0.8, byteCount: ownOnOwn.byteCount, audioSHA256: ownOnOwn.sha256, createdAt: t0, updatedAt: t0))
        // Another one of the same day; neither says what its sound is.
        let second = try writeSyntheticFixture(name: "leave-audio-2", frequencyHz: 880)
        _ = try VoiceAudioStore.storeSyncedAudio(from: second.url, voiceID: "v-own-2", bucket: .own, in: voiceRoot)
        ctx.insert(VoiceMemory(id: "v-own-2", mediaID: "m-partner", authorAccountID: SyncAccountMap.localAlias, durationSeconds: 0.8, byteCount: 1, audioSHA256: "", createdAt: t0, updatedAt: t0))
        // The sound of this one is not on the device and could not be fetched.
        ctx.insert(VoiceMemory(id: "v-own-missing", mediaID: "m-partner", authorAccountID: SyncAccountMap.localAlias, durationSeconds: 0.8, byteCount: 1, audioSHA256: String(repeating: "0", count: 64), createdAt: t0, updatedAt: t0))
        try ctx.save()
        let sound = try Data(contentsOf: fixture.url)
        let kept = tempFolder.appending(path: "kept", directoryHint: .isDirectory)

        // Runs unconditionally even while VoiceMemoriesFlag.isEnabled == false!
        for _ in 0..<2 {
            try SharingController.removeReceivedRecords(in: container, previews: nil, voiceAudioRoot: voiceRoot, removeThumbnails: false, keptWordsFolder: kept)
        }

        let files = try FileManager.default.contentsOfDirectory(at: kept, includingPropertiesForKeys: nil)
        let sounds = files.filter { $0.pathExtension == "m4a" }
        XCTAssertEqual(Set(try sounds.map { try Data(contentsOf: $0) }), [sound, second.data], "two own recordings were here")
        XCTAssertEqual(sounds.count, 2)
        let texts = files.filter { $0.pathExtension == "md" }
        XCTAssertEqual(texts.count, 1)
        let text: String = try String(contentsOf: XCTUnwrap(texts.first), encoding: .utf8)
        for file in sounds { XCTAssertTrue(text.contains(file.lastPathComponent), text) }

        let verify = ModelContext(container)
        let remaining = try verify.fetch(FetchDescriptor<VoiceMemory>())
        XCTAssertEqual(Set(remaining.map(\.id)), ["v-own-keep", "v-own-missing"], "what could not be saved stays too")
        XCTAssertNil(VoiceAudioStore.existingAudioFileURL(for: "v-partner-on-p", in: voiceRoot))
        XCTAssertNil(VoiceAudioStore.existingAudioFileURL(for: "v-partner-on-own", in: voiceRoot))
        XCTAssertNil(VoiceAudioStore.existingAudioFileURL(for: "v-own-on-p", in: voiceRoot))
        XCTAssertEqual(VoiceAudioStore.existingAudioFileURL(for: "v-own-keep", in: voiceRoot)?.bucket, .own)
    }

    /// A recording whose sound is only in iCloud comes here first and is saved
    /// too; without an answer its row stays.
    func testAnOwnRecordingIsFetchedBeforeThePhotoGoes() async throws {
        final class Backend: VoiceAudioCloudBackend, @unchecked Sendable {
            let record: CKRecord?
            init(_ record: CKRecord?) { self.record = record }
            func fetchVoiceAudioRecord(with id: CKRecord.ID, desiredKeys: [CKRecord.FieldKey]) async throws -> CKRecord? {
                record?.recordID == id ? record : nil
            }
        }
        let fixture = try writeSyntheticFixture(name: "only-in-icloud")
        for answers in [true, false] {
            let id: String = "v-far-\(UUID().uuidString)"
            let container = try makeContainer()
            let context: ModelContext = container.mainContext
            let photo = MediaItem(id: "m-partner", captureDate: t0, width: 1, height: 1, source: .file, updatedAt: t0)
            photo.sourceRaw = SyncModelCoding.sharedSourceRaw
            photo.ownerAccountID = partnerAccount
            context.insert(photo)
            context.insert(VoiceMemory(id: id, mediaID: photo.id, authorAccountID: SyncAccountMap.localAlias, durationSeconds: 0.8, byteCount: fixture.data.count, audioSHA256: fixture.sha256, createdAt: t0, updatedAt: t0))
            try context.save()

            let record = CKRecord(recordType: "VoiceMemory", recordID: CKRecord.ID(recordName: SyncRecordName.make(type: .voiceMemory, id: id), zoneID: sharedZoneID))
            record["audio"] = CKAsset(fileURL: fixture.url)
            await VoiceAudioStore.shared.configure(sharedBackend: Backend(answers ? record : nil), sharedZoneID: sharedZoneID, isEnabled: { true })
            addTeardownBlock { await VoiceAudioStore.shared.configure(isEnabled: { VoiceMemoriesFlag.isEnabled }) }

            let place: URL = WordsKeptOnLeaving.folder(for: container)
            let list: () -> Set<URL> = { Set((try? FileManager.default.contentsOfDirectory(at: place, includingPropertiesForKeys: nil)) ?? []) }
            let before: Set<URL> = list()
            addTeardownBlock { list().subtracting(before).forEach { try? FileManager.default.removeItem(at: $0) } }

            let store = try SyncStateStore(folder: tempFolder.appending(path: id, directoryHint: .isDirectory))
            let settings = SyncStateStore.Settings(partnerAccountID: partnerAccount, role: .participant, zoneOwnerName: partnerAccount, sharingSince: t0)
            try store.saveSettings(settings)
            let controller = SharingController()
            controller.testConfigureLifecycleState(container: container, settingsStore: store, settings: settings, phase: .shared(isOwner: false))
            await controller.shareEnded()

            let sounds: [URL] = list().subtracting(before).filter { $0.pathExtension == "m4a" }
            XCTAssertEqual(try sounds.map { try Data(contentsOf: $0) }, answers ? [fixture.data] : [])
            let check = ModelContext(container)
            XCTAssertEqual(try check.fetchCount(FetchDescriptor<MediaItem>()), 0)
            XCTAssertEqual(try check.fetch(FetchDescriptor<VoiceMemory>()).map(\.id), answers ? [] : [id])
            list().subtracting(before).forEach { try? FileManager.default.removeItem(at: $0) }
        }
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
            voiceMemoriesEnabled: false
        )
        XCTAssertEqual(resultOff.evictedVoiceMemoryCount, 0, "flag OFF must evict 0 voice memories")
        XCTAssertTrue(resultOff.evictedVoiceMemoryIDs.isEmpty)
        XCTAssertNotNil(VoiceAudioStore.existingAudioFileURL(for: "v-dangling-off", in: rootOff))

        // 4B) Flag ON: voice-attached unbacked photo is protected; voice held by another zone
        //     (`otherZonesHold == true`) is never evicted; dangling synced voice in Own/ is
        //     recorded in `evictedVoiceMemoryIDs` and its Mac Own/ file is removed ONLY when
        //     `removeEvictedVoiceAudioFiles` runs after `ctx.save()`.
        let containerOn = try makeContainer()
        let ctx = containerOn.mainContext
        let rootOn = VoiceAudioStore.rootFolder(in: tempFolder.appending(path: "ghost-on", directoryHint: .isDirectory))
        let protectedPhoto = MediaItem(id: "m-voice-protected", captureDate: t0, width: 640, height: 480, source: .file, updatedAt: t0)
        protectedPhoto.sourceRaw = SyncModelCoding.sharedSourceRaw
        protectedPhoto.ownerAccountID = SyncAccountMap.localAlias
        let storedKeep = try VoiceAudioStore.storeSyncedAudio(from: fixture.url, voiceID: "v-keep-photo", bucket: .own, in: rootOn)
        let storedOrphan = try VoiceAudioStore.storeSyncedAudio(from: fixture.url, voiceID: "v-orphan", bucket: .own, in: rootOn)
        let storedSharedHeld = try VoiceAudioStore.storeSyncedAudio(from: fixture.url, voiceID: "v-shared-held", bucket: .own, in: rootOn)
        ctx.insert(protectedPhoto)
        ctx.insert(VoiceMemory(id: "v-keep-photo", mediaID: "m-voice-protected", authorAccountID: SyncAccountMap.localAlias, durationSeconds: 0.8, byteCount: storedKeep.byteCount, audioSHA256: storedKeep.sha256, createdAt: t0, updatedAt: t0))
        ctx.insert(VoiceMemory(id: "v-orphan", mediaID: "m-already-gone", authorAccountID: SyncAccountMap.localAlias, durationSeconds: 0.8, byteCount: storedOrphan.byteCount, audioSHA256: storedOrphan.sha256, createdAt: t0, updatedAt: t0))
        ctx.insert(VoiceMemory(id: "v-shared-held", mediaID: "m-shared-held-photo", authorAccountID: SyncAccountMap.localAlias, durationSeconds: 0.8, byteCount: storedSharedHeld.byteCount, audioSHA256: storedSharedHeld.sha256, createdAt: t0, updatedAt: t0))
        try ctx.save()

        let sharedHeldKey = SyncRecordKey(.voiceMemory, "v-shared-held")
        let resultOn = try await OwnZoneGhostEviction.evictUnbackedGhosts(
            in: ctx,
            ownZoneBaseKeys: [
                SyncRecordKey(.mediaItem, "m-voice-protected"),
                SyncRecordKey(.voiceMemory, "v-orphan"),
                sharedHeldKey,
            ],
            otherZonesHold: { $0 == sharedHeldKey },
            previews: nil, avatars: nil, photosSource: nil,
            voiceMemoriesEnabled: true
        )
        // Before `ctx.save()` + post-save cleanup, the Mac Own/ file must still exist on disk.
        XCTAssertEqual(VoiceAudioStore.existingAudioFileURL(for: "v-orphan", in: rootOn)?.bucket, .own,
                       "evictUnbackedGhosts must not delete audio files before save commits")
        try ctx.save()
        OwnZoneGhostEviction.removeEvictedVoiceAudioFiles(for: resultOn, in: rootOn)

        XCTAssertEqual(resultOn.evictedMediaCount, 0, "photo with VoiceMemory must be protected from ghost eviction")
        XCTAssertEqual(resultOn.evictedVoiceMemoryCount, 1)
        XCTAssertEqual(resultOn.evictedVoiceMemoryIDs, ["v-orphan"])
        let remaining = try ModelContext(containerOn).fetch(FetchDescriptor<VoiceMemory>())
        XCTAssertEqual(Set(remaining.map(\.id)), Set(["v-keep-photo", "v-shared-held"]),
                       "voice held by another zone (.shared) must never be evicted")
        XCTAssertNil(VoiceAudioStore.existingAudioFileURL(for: "v-orphan", in: rootOn),
                     "post-save ghost cleanup must remove Mac Own/ audio file")
        XCTAssertEqual(VoiceAudioStore.existingAudioFileURL(for: "v-keep-photo", in: rootOn)?.bucket, .own)
        XCTAssertEqual(VoiceAudioStore.existingAudioFileURL(for: "v-shared-held", in: rootOn)?.bucket, .own)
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
        await engine.testPassOverOwnZone()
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
        await engine.testPassOverOwnZone()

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

    // MARK: - 7. Round A Must-Fix #1: Inbound missing SHA rejected & forged SHA never overwrites Own/

    func testInboundVoiceSecurityRejectsTamperedMissingSHAAndNeverOverwritesOwn() async throws {
        let container = try makeContainer()
        let ctx = container.mainContext
        let voiceRoot = VoiceAudioStore.rootFolder(in: tempFolder.appending(path: "sec-store", directoryHint: .isDirectory))

        let trip = Trip(id: "t-sec", name: "Sec Trip", updatedAt: t0)
        let photo = MediaItem(id: "m-sec", captureDate: t0, width: 640, height: 480, trip: trip, updatedAt: t0)
        let goodFixture = try writeSyntheticFixture(name: "sec-good", frequencyHz: 440)
        let evilFixture = try writeSyntheticFixture(name: "sec-evil", frequencyHz: 880)
        XCTAssertNotEqual(goodFixture.sha256, evilFixture.sha256)

        let storedGood = try VoiceAudioStore.storeSyncedAudio(from: goodFixture.url, voiceID: "v-good-own", bucket: .own, in: voiceRoot)
        ctx.insert(trip); ctx.insert(photo)
        ctx.insert(VoiceMemory(
            id: "v-good-own", mediaID: "m-sec", authorAccountID: SyncAccountMap.localAlias,
            durationSeconds: 0.8, byteCount: storedGood.byteCount, audioSHA256: storedGood.sha256,
            transcript: "Original good recording", createdAt: t0, updatedAt: t0
        ))
        try ctx.save()

        let engine = try makeEngine(container: container, folderName: "sec-engine", voiceAudioRoot: voiceRoot, voiceMemoriesEnabled: { true })
        await engine.testCompleteFetchPass(forZoneID: sharedZoneID)
        await engine.testCompleteFetchPass(forZoneID: ownZoneID)
        let arrived = OSAllocatedUnfairLock<[SyncArrival]>(initialState: [])
        await engine.setArrivalsHandler { batch in arrived.withLock { $0.append(contentsOf: batch) } }

        // 1A) Missing/nil audioSHA256 on inbound CKRecord: 0 disk write, 0 SwiftData row, 0 arrival.
        let missingSHA = try makeIncomingVoiceCKRecord(
            id: "v-missing-sha", mediaID: "m-sec", authorAccountID: partnerAccount,
            audioURL: evilFixture.url, sha256: evilFixture.sha256, byteCount: evilFixture.data.count,
            transcript: "Missing SHA", space: .shared
        )
        missingSHA["audioSHA256"] = nil

        // 1B) Forged audioSHA256 matching evil bytes against existing local Own/ voice: must NOT overwrite Own/.
        let forgedOwn = try makeIncomingVoiceCKRecord(
            id: "v-good-own", mediaID: "m-sec", authorAccountID: ownerAccount,
            audioURL: evilFixture.url, sha256: evilFixture.sha256, byteCount: evilFixture.data.count,
            transcript: "Forged overwrite", space: .own
        )

        await engine.testApplyFetched(modifications: [missingSHA, forgedOwn])

        let verifyCtx = ModelContext(container)
        XCTAssertNil(VoiceAudioStore.existingAudioFileURL(for: "v-missing-sha", in: voiceRoot), "missing audioSHA256 must write 0 bytes to disk")
        XCTAssertNil(try SyncModelCoding.find(VoiceMemory.self, #Predicate { $0.id == "v-missing-sha" }, in: verifyCtx), "missing audioSHA256 must insert 0 rows")
        XCTAssertTrue(arrived.withLock { $0 }.isEmpty, "rejected inbound records must emit 0 arrivals")

        let intactURL = try XCTUnwrap(VoiceAudioStore.existingAudioFileURL(for: "v-good-own", in: voiceRoot))
        XCTAssertEqual(intactURL.bucket, .own)
        XCTAssertEqual(try Data(contentsOf: intactURL.url), goodFixture.data, "forged inbound audioSHA256 must never overwrite intact Own/ audio")
        let intactRow = try XCTUnwrap(try SyncModelCoding.find(VoiceMemory.self, #Predicate { $0.id == "v-good-own" }, in: verifyCtx))
        XCTAssertEqual(intactRow.audioSHA256, goodFixture.sha256)
        XCTAssertEqual(intactRow.transcript, "Original good recording")
    }

    // MARK: - 8. Round A Must-Fix #2: Real ownerName systemFields evicted edit + serverRecordChanged keeps base["audio"]

    func testEvictedAudioTranscriptEditWithRealOwnerNameSystemFieldsAndServerConflictPreservesAudio() async throws {
        let container = try makeContainer()
        let ctx = container.mainContext
        let voiceRoot = VoiceAudioStore.rootFolder(in: tempFolder.appending(path: "mf2-store", directoryHint: .isDirectory))

        let trip = Trip(id: "t-mf2", name: "MF2 Trip", updatedAt: t0)
        let photo = MediaItem(id: "m-mf2", captureDate: t0, width: 640, height: 480, trip: trip, updatedAt: t0)
        let fixture = try writeSyntheticFixture(name: "mf2-audio", frequencyHz: 440)
        let stored = try VoiceAudioStore.storeSyncedAudio(from: fixture.url, voiceID: "v-mf2", bucket: .cache, in: voiceRoot)
        let voice = VoiceMemory(
            id: "v-mf2", mediaID: "m-mf2", authorAccountID: SyncAccountMap.localAlias,
            durationSeconds: 0.8, byteCount: stored.byteCount, audioSHA256: stored.sha256,
            transcript: "Original", createdAt: t0, updatedAt: t0
        )
        ctx.insert(trip); ctx.insert(photo); ctx.insert(voice)
        try ctx.save()

        let engine = try makeEngine(container: container, folderName: "mf2-engine", voiceAudioRoot: voiceRoot, voiceMemoriesEnabled: { true })
        await engine.testMarkZoneComplete(forZoneID: sharedZoneID)
        await engine.testMarkZoneComplete(forZoneID: ownZoneID)
        await engine.reconcile(sharingScope: .selectedTrips(["t-mf2"]))
        await engine.testPassOverOwnZone()
        _ = await engine.testSendAndConfirmNextBatch(for: .shared)

        // Simulate CloudKit returning a server record whose zoneID.ownerName is the real
        // `ownerAccount` (`_<id>`) rather than `CKCurrentUserDefaultName`, updating base systemFields.
        let realOwnerZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: ownerAccount)
        let serverVoiceID = CKRecord.ID(recordName: SyncRecordName.make(type: .voiceMemory, id: "v-mf2"), zoneID: realOwnerZoneID)
        let serverSnapshot = CKRecord(recordType: "VoiceMemory", recordID: serverVoiceID)
        serverSnapshot[SyncSchema.idField] = "v-mf2" as NSString
        serverSnapshot["mediaID"] = "m-mf2" as NSString
        serverSnapshot["authorAccountID"] = ownerAccount as NSString
        serverSnapshot["durationSeconds"] = NSNumber(value: 0.8)
        serverSnapshot["codecRaw"] = VoiceMemoryRules.defaultCodecRaw as NSString
        serverSnapshot["byteCount"] = NSNumber(value: stored.byteCount)
        serverSnapshot["audioSHA256"] = stored.sha256 as NSString
        serverSnapshot["waveformBins"] = WaveformBins.silent as NSData
        serverSnapshot["transcript"] = "Original" as NSString
        serverSnapshot["createdAt"] = t0 as NSDate
        serverSnapshot["updatedAt"] = t0 as NSDate
        serverSnapshot["audio"] = CKAsset(fileURL: fixture.url)
        await engine.testApplyFetched(modifications: [serverSnapshot])

        // 2A) Evict local .m4a, edit transcript, and verify encodeNextBatch succeeds (0 refused, no audio upload!).
        VoiceAudioStore.removeAudioFiles(voiceIDs: ["v-mf2"], bucket: nil, in: voiceRoot)
        XCTAssertNil(VoiceAudioStore.existingAudioFileURL(for: "v-mf2", in: voiceRoot))

        voice.transcript = "Edited after eviction"
        voice.updatedAt = t0.addingTimeInterval(30)
        try ctx.save()
        await engine.reconcile(sharingScope: .selectedTrips(["t-mf2"]), localChanges: .unknown)
        await engine.testPassOverOwnZone()

        let encoded = await engine.testEncodeNextBatch(for: .shared)
        XCTAssertTrue(encoded.refusedRecordNames.isEmpty, "evicted-audio transcript edit with real ownerName systemFields must not be refused")
        let editedCK = try XCTUnwrap(encoded.saves.first { $0.recordType == "VoiceMemory" })
        XCTAssertEqual(editedCK["transcript"] as? String, "Edited after eviction")
        XCTAssertFalse(editedCK.changedKeys().contains("audio"), "metadata edit must never write or clear immutable audio asset")

        // 2B) Server wins conflict (`serverRecordChanged`) with NO downloaded CKAsset.fileURL:
        // must converge with needsUpload == false and keep base["audio"] != nil.
        voice.transcript = "Stale local edit"
        voice.updatedAt = t0.addingTimeInterval(40)
        try ctx.save()
        await engine.reconcile(sharingScope: .selectedTrips(["t-mf2"]), localChanges: .unknown)
        await engine.testPassOverOwnZone()

        let newerServer = CKRecord(recordType: "VoiceMemory", recordID: serverVoiceID)
        newerServer[SyncSchema.idField] = "v-mf2" as NSString
        newerServer["mediaID"] = "m-mf2" as NSString
        newerServer["authorAccountID"] = ownerAccount as NSString
        newerServer["durationSeconds"] = NSNumber(value: 0.8)
        newerServer["codecRaw"] = VoiceMemoryRules.defaultCodecRaw as NSString
        newerServer["byteCount"] = NSNumber(value: stored.byteCount)
        newerServer["audioSHA256"] = stored.sha256 as NSString
        newerServer["waveformBins"] = WaveformBins.silent as NSData
        newerServer["transcript"] = "Newer server transcript" as NSString
        newerServer["createdAt"] = t0 as NSDate
        newerServer["updatedAt"] = t0.addingTimeInterval(120) as NSDate
        // Intentionally omit `newerServer["audio"]` to mirror CKError.serverRecordChanged without downloaded CKAsset.

        let rawConflict = await engine.testSimulateServerRecordConflict(serverRecord: newerServer, for: .shared)
        let conflict = try XCTUnwrap(rawConflict)
        XCTAssertFalse(conflict.needsUpload, "when server wins transcript conflict, missing CKAsset must not trigger spurious re-upload")
        XCTAssertTrue(conflict.baseHasAudio, "base['audio'] must be preserved across asset-less serverRecordChanged")

        await engine.reconcile(sharingScope: .selectedTrips(["t-mf2"]), localChanges: .unknown)
        let pendingAfter = await engine.testPendingKeys(for: sharedZoneID)
        XCTAssertFalse(pendingAfter.saves.contains(SyncRecordKey(.voiceMemory, "v-mf2")), "reconcile after server-won conflict must queue 0 fake diffs")
    }

    // MARK: - 9. Round A Must-Fix #3: configure() and flag-off cancel/abort in-flight fetchAudioOnDemand

    func testVoiceAudioStoreConfigureAndFlagOffCancelInFlightFetchWithZeroCacheWrite() async throws {
        let fixture = try writeSyntheticFixture(name: "race-audio", frequencyHz: 440)
        let recordID = CKRecord.ID(recordName: SyncRecordName.make(type: .voiceMemory, id: "v-race"), zoneID: sharedZoneID)
        let serverRec = CKRecord(recordType: "VoiceMemory", recordID: recordID)
        serverRec["audio"] = CKAsset(fileURL: fixture.url)

        actor BlockingVoiceBackend: VoiceAudioCloudBackend {
            private var fetchStarted: CheckedContinuation<Void, Never>?
            private var fetchRelease: CheckedContinuation<CKRecord?, Never>?
            private var started = false
            private var response: CKRecord?

            func setResponse(_ rec: CKRecord?) { response = rec }

            func waitUntilStarted() async {
                if started { return }
                await withCheckedContinuation { cont in fetchStarted = cont }
            }

            func release() {
                fetchRelease?.resume(returning: response)
                fetchRelease = nil
            }

            func fetchVoiceAudioRecord(with id: CKRecord.ID, desiredKeys: [CKRecord.FieldKey]) async throws -> CKRecord? {
                started = true
                fetchStarted?.resume()
                fetchStarted = nil
                return await withCheckedContinuation { cont in fetchRelease = cont }
            }
        }

        // Case A: configure() called mid-flight (leave sharing / account switch) cancels & writes 0 bytes.
        let storeAFolder = tempFolder.appending(path: "race-store-a", directoryHint: .isDirectory)
        let storeA = VoiceAudioStore(storeFolder: storeAFolder, platform: .macOS, isEnabled: { true })
        let backendA = BlockingVoiceBackend()
        await backendA.setResponse(serverRec)
        await storeA.configure(sharedBackend: backendA, sharedZoneID: sharedZoneID)

        let fetchTaskA = Task { await storeA.fetchAudioOnDemand(voiceID: "v-race", expectedSHA256: fixture.sha256, isOwn: false) }
        await backendA.waitUntilStarted()
        await storeA.configure() // Simulates leave-sharing / account switch teardown.
        await backendA.release()
        let resultA = await fetchTaskA.value
        XCTAssertNil(resultA, "in-flight fetch cancelled by configure() must return nil")
        XCTAssertNil(VoiceAudioStore.existingAudioFileURL(for: "v-race", in: VoiceAudioStore.rootFolder(in: storeAFolder)),
                     "cancelled fetch must write 0 bytes to Cache/")

        // Invitation acceptance also reconfigures the same shared zone. A
        // retry must use its new backend even while the old read is blocked.
        let old = BlockingVoiceBackend()
        await old.setResponse(serverRec)
        await storeA.configure(sharedBackend: old, sharedZoneID: sharedZoneID)
        let interrupted = Task { await storeA.fetchAudioOnDemand(voiceID: "v-race", expectedSHA256: fixture.sha256, isOwn: false) }
        await old.waitUntilStarted()
        let accepted = BlockingVoiceBackend()
        await accepted.setResponse(serverRec)
        await storeA.configure(sharedBackend: accepted, sharedZoneID: sharedZoneID)
        let retry = Task { await storeA.fetchAudioOnDemand(voiceID: "v-race", expectedSHA256: fixture.sha256, isOwn: false) }
        await accepted.waitUntilStarted()
        await old.release()
        let cancelled = await interrupted.value
        XCTAssertNil(cancelled)
        await accepted.release()
        let recovered = await retry.value
        XCTAssertNotNil(recovered)

        // Case B: VoiceMemoriesFlag flipped OFF mid-flight aborts before writing to Cache/.
        let storeBFolder = tempFolder.appending(path: "race-store-b", directoryHint: .isDirectory)
        let enabledLock = OSAllocatedUnfairLock<Bool>(initialState: true)
        let storeB = VoiceAudioStore(storeFolder: storeBFolder, platform: .macOS, isEnabled: { enabledLock.withLock { $0 } })
        let backendB = BlockingVoiceBackend()
        await backendB.setResponse(serverRec)
        await storeB.configure(sharedBackend: backendB, sharedZoneID: sharedZoneID)

        let fetchTaskB = Task { await storeB.fetchAudioOnDemand(voiceID: "v-race", expectedSHA256: fixture.sha256, isOwn: false) }
        await backendB.waitUntilStarted()
        enabledLock.withLock { $0 = false }
        await backendB.release()
        let resultB = await fetchTaskB.value
        XCTAssertNil(resultB, "in-flight fetch when flag turns OFF must return nil")
        XCTAssertNil(VoiceAudioStore.existingAudioFileURL(for: "v-race", in: VoiceAudioStore.rootFolder(in: storeBFolder)),
                     "flag-off fetch must write 0 bytes to Cache/")
    }

    // MARK: - 10. Round B Must-Fix #4: Mac Own/ audio removed on ghost eviction & remote deletion ONLY after save commits

    func testOwnZoneGhostEvictionAndRemoteDeletionRemoveMacOwnAudioOnlyAfterSaveCommits() async throws {
        struct SimulatedSaveError: Error {}
        let fixture = try writeSyntheticFixture(name: "mf4-own-audio", frequencyHz: 440)

        // Helper that creates an engine with a synced `.own` voice stored in `Own/`.
        func setupSyncedOwnVoice(
            prefix: String,
            voiceID: String,
            dropPhotoAfterSync: Bool
        ) async throws -> (container: ModelContainer, engine: CloudSyncEngine, voiceRoot: URL) {
            let container = try makeContainer()
            let ctx = container.mainContext
            let voiceRoot = VoiceAudioStore.rootFolder(in: tempFolder.appending(path: "\(prefix)-store", directoryHint: .isDirectory))
            let trip = Trip(id: "\(prefix)-trip", name: "Own Trip", updatedAt: t0)
            let photo = MediaItem(id: "\(prefix)-photo", captureDate: t0, width: 640, height: 480, trip: trip, updatedAt: t0)
            let stored = try VoiceAudioStore.storeSyncedAudio(from: fixture.url, voiceID: voiceID, bucket: .own, in: voiceRoot)
            let voice = VoiceMemory(
                id: voiceID, mediaID: photo.id, authorAccountID: SyncAccountMap.localAlias,
                durationSeconds: 0.8, byteCount: stored.byteCount, audioSHA256: stored.sha256,
                transcript: "Mac own recording", createdAt: t0, updatedAt: t0
            )
            ctx.insert(trip); ctx.insert(photo); ctx.insert(voice)
            try ctx.save()

            let engine = try makeEngine(container: container, folderName: "\(prefix)-engine", voiceAudioRoot: voiceRoot, voiceMemoriesEnabled: { true })
            await engine.testMarkZoneComplete(forZoneID: sharedZoneID)
            await engine.testMarkZoneComplete(forZoneID: ownZoneID)
            await engine.reconcile(sharingScope: .selectedTrips([]))
            let sentOwn = await engine.testSendAndConfirmNextBatch(for: .own)
            XCTAssertTrue(sentOwn.contains(OwnZoneRecordName.make(type: .voiceMemory, wireID: voiceID, key: ownKey)))

            if dropPhotoAfterSync {
                ctx.delete(photo)
                try ctx.save()
            }
            return (container, engine, voiceRoot)
        }

        // 10A) `handleOwnZoneRemotelyDeleted`: failed save preserves Own/ file; committed save removes Own/ file.
        let ghostFail = try await setupSyncedOwnVoice(prefix: "mf4-ghost-fail", voiceID: "v-ghost-fail", dropPhotoAfterSync: true)
        await ghostFail.engine.testSetInjectSaveError { SimulatedSaveError() }
        let ghostFailResult = await ghostFail.engine.testHandleOwnZoneRemotelyDeleted()
        XCTAssertEqual(ghostFailResult.evictedVoiceMemoryCount, 1)
        XCTAssertEqual(VoiceAudioStore.existingAudioFileURL(for: "v-ghost-fail", in: ghostFail.voiceRoot)?.bucket, .own,
                       "failed saveLibrary() during ghost eviction must NOT delete Mac Own/ audio")

        let ghostOK = try await setupSyncedOwnVoice(prefix: "mf4-ghost-ok", voiceID: "v-ghost-ok", dropPhotoAfterSync: true)
        let ghostOKResult = await ghostOK.engine.testHandleOwnZoneRemotelyDeleted()
        XCTAssertEqual(ghostOKResult.evictedVoiceMemoryCount, 1)
        XCTAssertNil(try SyncModelCoding.find(VoiceMemory.self, #Predicate { $0.id == "v-ghost-ok" }, in: ModelContext(ghostOK.container)))
        XCTAssertNil(VoiceAudioStore.existingAudioFileURL(for: "v-ghost-ok", in: ghostOK.voiceRoot),
                     "committed ghost eviction must remove Mac Own/ audio file")

        // 10B) `applyFetched` remote deletion of `OwnVoiceMemory`: failed save preserves Own/ file; committed save removes Own/ file.
        let delFail = try await setupSyncedOwnVoice(prefix: "mf4-del-fail", voiceID: "v-del-fail", dropPhotoAfterSync: false)
        await delFail.engine.testSetInjectSaveError { SimulatedSaveError() }
        let delFailName = OwnZoneRecordName.make(type: .voiceMemory, wireID: "v-del-fail", key: ownKey)
        await delFail.engine.testApplyFetched(
            modifications: [],
            deletions: [(id: CKRecord.ID(recordName: delFailName, zoneID: ownZoneID), type: "OwnVoiceMemory")]
        )
        XCTAssertEqual(VoiceAudioStore.existingAudioFileURL(for: "v-del-fail", in: delFail.voiceRoot)?.bucket, .own,
                       "failed saveLocal() during remote deletion must NOT delete Mac Own/ audio")

        let delOK = try await setupSyncedOwnVoice(prefix: "mf4-del-ok", voiceID: "v-del-ok", dropPhotoAfterSync: false)
        let delOKName = OwnZoneRecordName.make(type: .voiceMemory, wireID: "v-del-ok", key: ownKey)
        await delOK.engine.testApplyFetched(
            modifications: [],
            deletions: [(id: CKRecord.ID(recordName: delOKName, zoneID: ownZoneID), type: "OwnVoiceMemory")]
        )
        XCTAssertNil(try SyncModelCoding.find(VoiceMemory.self, #Predicate { $0.id == "v-del-ok" }, in: ModelContext(delOK.container)))
        XCTAssertNil(VoiceAudioStore.existingAudioFileURL(for: "v-del-ok", in: delOK.voiceRoot),
                     "committed remote deletion must remove Mac Own/ audio file")
    }

    // MARK: - 11. Round B Must-Fix #5: flushQueuedArrivalsIfReady drops queued .voiceMemory when flag turns OFF mid-batch

    func testFlushQueuedArrivalsDropsVoiceMemoryWhenFlagTurnsOffMidBatch() async throws {
        let container = try makeContainer()
        let ctx = container.mainContext
        let voiceRoot = VoiceAudioStore.rootFolder(in: tempFolder.appending(path: "mf5-store", directoryHint: .isDirectory))

        let trip = Trip(id: "t-mf5", name: "Batch Trip", updatedAt: t0)
        let photo = MediaItem(id: "m-mf5", captureDate: t0, width: 640, height: 480, trip: trip, updatedAt: t0)
        ctx.insert(trip); ctx.insert(photo)
        try ctx.save()

        let flagLock = OSAllocatedUnfairLock<Bool>(initialState: true)
        let engine = try makeEngine(
            container: container, folderName: "mf5-engine", voiceAudioRoot: voiceRoot,
            voiceMemoriesEnabled: { flagLock.withLock { $0 } }
        )
        await engine.testCompleteFetchPass(forZoneID: sharedZoneID)
        await engine.testCompleteFetchPass(forZoneID: ownZoneID)
        let arrived = OSAllocatedUnfairLock<[SyncArrival]>(initialState: [])
        await engine.setArrivalsHandler { batch in arrived.withLock { $0.append(contentsOf: batch) } }

        let fixture = try writeSyntheticFixture(name: "mf5-partner-audio", frequencyHz: 520)
        let incomingDropped = try makeIncomingVoiceCKRecord(
            id: "v-batch-dropped", mediaID: "m-mf5", authorAccountID: partnerAccount,
            audioURL: fixture.url, sha256: fixture.sha256, byteCount: fixture.data.count,
            transcript: "Should drop on flag OFF", space: .shared
        )

        // Open arrival batch while ON, fetch partner voice (queued), flip flag OFF, then end batch.
        await engine.testBeginFetchArrivalBatch()
        await engine.testApplyFetched(modifications: [incomingDropped])
        XCTAssertTrue(arrived.withLock { $0 }.isEmpty, "arrivals remain queued while fetch batch is open")

        flagLock.withLock { $0 = false }
        await engine.testEndFetchArrivalBatch()
        XCTAssertTrue(arrived.withLock { $0 }.isEmpty,
                      "flushQueuedArrivalsIfReady must drop queued .voiceMemory arrivals when VoiceMemoriesFlag turns OFF mid-batch")

        // Falsifiability control: with flag ON through end of batch, a second voice arrival IS emitted.
        flagLock.withLock { $0 = true }
        let incomingDelivered = try makeIncomingVoiceCKRecord(
            id: "v-batch-delivered", mediaID: "m-mf5", authorAccountID: partnerAccount,
            audioURL: fixture.url, sha256: fixture.sha256, byteCount: fixture.data.count,
            transcript: "Delivered while ON", space: .shared
        )
        await engine.testBeginFetchArrivalBatch()
        await engine.testApplyFetched(modifications: [incomingDelivered])
        await engine.testEndFetchArrivalBatch()
        let delivered = arrived.withLock { $0 }
        XCTAssertEqual(delivered.map(\.recordID), ["v-batch-delivered"])
        XCTAssertEqual(delivered.first?.kind, .voiceMemory)
    }

    // MARK: - 12. Round B Nit #4: phonePushOnly engine respects live VoiceMemoriesFlag OFF -> ON -> OFF toggle

    func testPhonePushOnlyEngineRespectsLiveVoiceMemoriesFlagToggle() async throws {
        let container = try makeContainer()
        let ctx = container.mainContext
        let voiceRoot = VoiceAudioStore.rootFolder(in: tempFolder.appending(path: "phone-push-store", directoryHint: .isDirectory))

        let sharedTrip = Trip(id: "t-phone-shared", name: "Phone Shared", updatedAt: t0)
        let privateTrip = Trip(id: "t-phone-private", name: "Phone Private", updatedAt: t0)
        let sharedPhoto = MediaItem(id: "m-phone-shared", captureDate: t0, width: 640, height: 480, trip: sharedTrip, updatedAt: t0)
        let privatePhoto = MediaItem(id: "m-phone-private", captureDate: t0, width: 640, height: 480, trip: privateTrip, updatedAt: t0)
        let fixture = try writeSyntheticFixture(name: "phone-voice", frequencyHz: 440)
        let storedShared = try VoiceAudioStore.storeSyncedAudio(from: fixture.url, voiceID: "v-phone-shared", bucket: .cache, in: voiceRoot)
        let storedPrivate = try VoiceAudioStore.storeSyncedAudio(from: fixture.url, voiceID: "v-phone-private", bucket: .cache, in: voiceRoot)

        let vShared = VoiceMemory(
            id: "v-phone-shared", mediaID: "m-phone-shared", authorAccountID: SyncAccountMap.localAlias,
            durationSeconds: 0.8, byteCount: storedShared.byteCount, audioSHA256: storedShared.sha256,
            transcript: "Phone shared voice", createdAt: t0, updatedAt: t0
        )
        let vPrivate = VoiceMemory(
            id: "v-phone-private", mediaID: "m-phone-private", authorAccountID: SyncAccountMap.localAlias,
            durationSeconds: 0.8, byteCount: storedPrivate.byteCount, audioSHA256: storedPrivate.sha256,
            transcript: "Phone private voice", createdAt: t0, updatedAt: t0
        )
        ctx.insert(sharedTrip); ctx.insert(privateTrip)
        ctx.insert(sharedPhoto); ctx.insert(privatePhoto)
        ctx.insert(vShared); ctx.insert(vPrivate)
        try ctx.save()

        let flagLock = OSAllocatedUnfairLock<Bool>(initialState: false)
        let root = tempFolder.appending(path: "phone-push-engine", directoryHint: .isDirectory)
        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                .init(space: .shared, zoneID: sharedZoneID, stateFolder: root.appending(path: "shared", directoryHint: .isDirectory), phonePushOnly: true),
                .init(space: .own, zoneID: ownZoneID, stateFolder: root.appending(path: "own", directoryHint: .isDirectory), phonePushOnly: true, recordNameKey: ownKey),
            ],
            accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            previews: SharedPreviewFiles(folder: root.appending(path: "previews", directoryHint: .isDirectory)),
            voiceAudioRoot: voiceRoot,
            voiceMemoriesEnabled: { flagLock.withLock { $0 } }
        )
        await engine.testMarkZoneComplete(forZoneID: sharedZoneID)
        await engine.testMarkZoneComplete(forZoneID: ownZoneID)

        // Seed `m-phone-shared` and its chapter into `.shared` zone base (as synced from Mac) so PhoneWriteRule recognizes it as shared.
        let sharedTripRecord = SyncRecord(type: .trip, id: "t-phone-shared", fields: [
            SyncSchema.idField: .string("t-phone-shared"),
            "name": .string("Phone Shared"),
            "updatedAt": .date(t0),
        ])
        let sharedTripCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: sharedTripRecord, space: .shared,
            recordName: SyncRecordName.make(type: .trip, id: "t-phone-shared"),
            zoneID: sharedZoneID, systemFields: nil, assetFileByField: { _, _ in nil }
        ))
        let sharedPhotoRecord = SyncRecord(type: .mediaItem, id: "m-phone-shared", fields: [
            SyncSchema.idField: .string("m-phone-shared"),
            "tripID": .reference("t-phone-shared"),
            "captureDate": .date(t0),
            "width": .int(640),
            "height": .int(480),
            "updatedAt": .date(t0),
        ])
        let sharedPhotoCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: sharedPhotoRecord, space: .shared,
            recordName: SyncRecordName.make(type: .mediaItem, id: "m-phone-shared"),
            zoneID: sharedZoneID, systemFields: nil, assetFileByField: { _, _ in nil }
        ))
        await engine.testApplyFetched(modifications: [sharedTripCK, sharedPhotoCK])

        let sharedKey = SyncRecordKey(.voiceMemory, "v-phone-shared")
        let privateKey = SyncRecordKey(.voiceMemory, "v-phone-private")

        // 1) Flag OFF: both phonePushOnly slots queue 0 voice saves.
        await engine.phoneSyncPrepare(saved: [sharedKey, privateKey], deleted: [])
        await engine.testPhoneCatchUp(for: .shared)
        await engine.testPhoneCatchUp(for: .own)
        let sharedOff = await engine.testPendingKeys(for: sharedZoneID)
        let ownOff = await engine.testPendingKeys(for: ownZoneID)
        XCTAssertTrue(sharedOff.saves.filter { $0.type == .voiceMemory }.isEmpty, "phonePushOnly .shared must queue 0 voice saves while OFF")
        XCTAssertTrue(ownOff.saves.filter { $0.type == .voiceMemory }.isEmpty, "phonePushOnly .own must queue 0 voice saves while OFF")

        // 2) Flip OFF -> ON on SAME live engine: shared voice goes to .shared + .own; private voice goes to .own only.
        flagLock.withLock { $0 = true }
        await engine.phoneSyncPrepare(saved: [sharedKey, privateKey], deleted: [])
        await engine.testPhoneCatchUp(for: .shared)
        await engine.testPhoneCatchUp(for: .own)
        let sharedOn = await engine.testPendingKeys(for: sharedZoneID)
        let ownOn = await engine.testPendingKeys(for: ownZoneID)
        XCTAssertTrue(sharedOn.saves.contains(sharedKey), "phonePushOnly .shared must upload shared-photo voice after OFF -> ON")
        XCTAssertFalse(sharedOn.saves.contains(privateKey), "phonePushOnly .shared must never upload private-photo voice")
        XCTAssertTrue(ownOn.saves.contains(sharedKey), "phonePushOnly .own must upload shared-photo voice after OFF -> ON")
        XCTAssertTrue(ownOn.saves.contains(privateKey), "phonePushOnly .own must upload private-photo voice after OFF -> ON")

        _ = await engine.testSendAndConfirmNextBatch(for: .shared)
        _ = await engine.testSendAndConfirmNextBatch(for: .own)

        // 3) Flip ON -> OFF on SAME live engine: new voice writes are blocked again and 0 deletes are queued.
        flagLock.withLock { $0 = false }
        let storedOffAgain = try VoiceAudioStore.storeSyncedAudio(from: fixture.url, voiceID: "v-phone-off-again", bucket: .cache, in: voiceRoot)
        ctx.insert(VoiceMemory(
            id: "v-phone-off-again", mediaID: "m-phone-shared", authorAccountID: SyncAccountMap.localAlias,
            durationSeconds: 0.8, byteCount: storedOffAgain.byteCount, audioSHA256: storedOffAgain.sha256,
            transcript: "Blocked after ON -> OFF", createdAt: t0.addingTimeInterval(60), updatedAt: t0.addingTimeInterval(60)
        ))
        try ctx.save()
        let offAgainKey = SyncRecordKey(.voiceMemory, "v-phone-off-again")
        await engine.phoneSyncPrepare(saved: [offAgainKey], deleted: [])
        await engine.testPhoneCatchUp(for: .shared)
        await engine.testPhoneCatchUp(for: .own)
        let sharedOffAgain = await engine.testPendingKeys(for: sharedZoneID)
        let ownOffAgain = await engine.testPendingKeys(for: ownZoneID)
        XCTAssertFalse(sharedOffAgain.saves.contains(offAgainKey), "phonePushOnly .shared must block new voice after ON -> OFF")
        XCTAssertFalse(ownOffAgain.saves.contains(offAgainKey), "phonePushOnly .own must block new voice after ON -> OFF")
        XCTAssertTrue(sharedOffAgain.deletes.filter { $0.type == .voiceMemory }.isEmpty)
        XCTAssertTrue(ownOffAgain.deletes.filter { $0.type == .voiceMemory }.isEmpty)
    }
}
