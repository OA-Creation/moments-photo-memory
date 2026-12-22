import CloudKit
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Falsifiable app-layer tests for V14-4 `VoiceMemory` CloudKit coding,
/// `.immutable` `CKAsset` anti-wipe guard, missing-file outbound refusal,
/// `.circle` L5 blocking, SwiftData coding/applying/validation, snapshot
/// incremental updates, and `SyncSaveFilter`.
@MainActor
final class VoiceSyncCodingTests: XCTestCase {
    private let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
    private let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
    private let circleZoneID = CKRecordZone.ID(zoneName: SyncStateStore.circleZoneName(for: "friends-1"), ownerName: CKCurrentUserDefaultName)
    private let ownerAccount = "_owner0000000000000000000000000001"
    private let partnerAccount = "_partner00000000000000000000000002"
    private let ownKey = Data(repeating: 0x3C, count: 32)
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private var tempFolder: URL!
    private var containers: [ModelContainer] = []

    override func setUpWithError() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("moments-v14-4-\(UUID().uuidString)", isDirectory: true)
        let tempRoot = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        let resolvedDir = dir.resolvingSymlinksInPath().path
        guard resolvedDir.hasPrefix(tempRoot) else {
            XCTFail("HARD RULE violation: test folder outside temporaryDirectory (\(resolvedDir))")
            throw NSError(domain: "VoiceSyncCodingTests", code: 1)
        }
        TestDataIsolationGuard.assertSafeFileURL(dir, purpose: "VoiceSyncCodingTests")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempFolder = dir
    }

    override func tearDown() {
        containers.removeAll()
        if let tempFolder { try? FileManager.default.removeItem(at: tempFolder) }
        super.tearDown()
    }

    private func makeContext() throws -> ModelContext {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        return container.mainContext
    }

    private func makeStore(_ context: ModelContext, scaleEnabled: Bool = false) -> SwiftDataSyncStore {
        SwiftDataSyncStore(
            context: context,
            accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            orphans: SyncOrphanLinks(file: nil),
            scaleEnabled: { scaleEnabled }
        )
    }

    private func writeSyntheticAudio(name: String, bytes: Data = Data("synthetic-m4a-payload-for-v14-4".utf8)) throws -> (url: URL, data: Data, sha256: String) {
        let url = tempFolder.appendingPathComponent(name)
        TestDataIsolationGuard.assertSafeFileURL(url, purpose: "VoiceSyncCodingTests.audio")
        try bytes.write(to: url, options: .atomic)
        return (url, bytes, VoiceMemoryRules.sha256Hex(of: bytes))
    }

    private func makeVoiceModel(
        id: String = "voice-1",
        mediaID: String = "media-1",
        author: String = SyncAccountMap.localAlias,
        audioData: Data,
        transcript: String? = "Original sea breeze words",
        locale: String? = "en-US",
        status: VoiceTranscriptState = .ready,
        at date: Date? = nil
    ) -> VoiceMemory {
        let stamp = date ?? t0
        return VoiceMemory(
            id: id,
            mediaID: mediaID,
            authorAccountID: author,
            durationSeconds: 14.25,
            codecRaw: VoiceMemoryRules.defaultCodecRaw,
            byteCount: audioData.count,
            audioSHA256: VoiceMemoryRules.sha256Hex(of: audioData),
            waveformBins: WaveformBins.normalize(samples: [0.1, 0.5, 0.9, 0.4]),
            transcript: transcript,
            transcriptLocale: locale,
            transcriptStatusRaw: status.rawValue,
            createdAt: stamp,
            updatedAt: stamp
        )
    }

    /// Simulates CloudKit's `.changedKeys` save policy applying an update CKRecord onto the server's existing CKRecord.
    private func applyChangedKeys(from delta: CKRecord, onto server: CKRecord) {
        let encryptedChanged = Set(delta.encryptedValues.changedKeys())
        for key in delta.changedKeys() where !encryptedChanged.contains(key) {
            server[key] = delta[key]
        }
        for key in delta.encryptedValues.changedKeys() {
            server.encryptedValues[key] = delta.encryptedValues[key]
        }
    }

    // MARK: - 1. Core falsifiable test: evicted `.m4a` + transcript edit never puts `"audio"` in changedKeys() and server asset survives

    func testEvictedAudioTranscriptEditNeverWipesServerAssetInSharedAndOwn() throws {
        for space in [SyncSpace.shared, SyncSpace.own] {
            let zoneID = (space == .shared) ? sharedZoneID : ownZoneID
            let recordName = (space == .shared)
                ? SyncRecordName.make(type: .voiceMemory, id: "voice-\(space.rawValue)")
                : OwnZoneRecordName.make(type: .voiceMemory, wireID: "voice-\(space.rawValue)", key: ownKey)

            let localAudio = try writeSyntheticAudio(
                name: "local-\(space.rawValue).m4a",
                bytes: Data("synthetic-aac-audio-\(space.rawValue)-bytes".utf8)
            )
            // Separate server-side copy simulating CloudKit's stored asset blob.
            let serverAudio = try writeSyntheticAudio(
                name: "server-\(space.rawValue).m4a",
                bytes: localAudio.data
            )

            let context = try makeContext()
            let voice = makeVoiceModel(id: "voice-\(space.rawValue)", mediaID: "media-1", audioData: localAudio.data)
            context.insert(voice)
            try context.save()

            var initialRecord = SyncModelCoding.record(voice)
            initialRecord.fields[SyncSchema.idField] = .string(voice.id)
            initialRecord = SyncFormat.stamped(initialRecord, format: SyncFormat.current)

            // 1. Initial upload carries the CKAsset.
            let initialCK = try XCTUnwrap(
                CloudKitRecordCoding.ckRecord(
                    from: initialRecord,
                    space: space,
                    recordName: recordName,
                    zoneID: zoneID,
                    systemFields: nil,
                    assetFileByField: { field, _ in
                        XCTAssertEqual(field, "audio")
                        return localAudio.url
                    }
                ),
                "initial upload with valid .m4a must succeed in \(space)"
            )
            let initialAsset = try XCTUnwrap(initialCK["audio"] as? CKAsset)
            XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(initialAsset.fileURL)), localAudio.data)

            // Verify `.own` encrypts all 11 non-asset fields + `mid` + `fmt` while keeping `audio` as `CKAsset`.
            if space == .own {
                let expectedEncrypted = SyncWireNames.encryptedFields(.voiceMemory, in: .own)
                XCTAssertEqual(Set(initialCK.encryptedValues.allKeys()), expectedEncrypted)
                for key in expectedEncrypted {
                    XCTAssertNil(initialCK[key], "OwnVoiceMemory.\(key) must be encrypted")
                }
                XCTAssertNotNil(initialCK["audio"] as? CKAsset)
            }

            // Prepare simulated server record holding the uploaded asset + archived systemFields.
            let serverCK = try XCTUnwrap(
                CloudKitRecordCoding.ckRecord(
                    from: initialRecord,
                    space: space,
                    recordName: recordName,
                    zoneID: zoneID,
                    systemFields: nil,
                    assetFileByField: { _, _ in serverAudio.url }
                )
            )
            let systemFields = CloudKitRecordCoding.encodeSystemFields(serverCK)

            // 2. Evict local `.m4a` file from disk, then edit transcript in SwiftData.
            try FileManager.default.removeItem(at: localAudio.url)
            XCTAssertFalse(FileManager.default.fileExists(atPath: localAudio.url.path))

            voice.transcript = "Edited transcript after local cache eviction"
            voice.transcriptLocale = "de-DE"
            voice.transcriptStatus = .edited
            voice.updatedAt = t0.addingTimeInterval(60)
            try context.save()

            var editedRecord = SyncModelCoding.record(voice)
            editedRecord.fields[SyncSchema.idField] = .string(voice.id)
            editedRecord = SyncFormat.stamped(editedRecord, format: SyncFormat.current)

            // 3. Encode update CKRecord: assetFileByField returns nil (evicted), must NOT be called for "audio",
            //    and "audio" must NEVER enter changedKeys() or encryptedValues.changedKeys().
            var queriedAssetFields: [String] = []
            let updatedCK = try XCTUnwrap(
                CloudKitRecordCoding.ckRecord(
                    from: editedRecord,
                    space: space,
                    recordName: recordName,
                    zoneID: zoneID,
                    systemFields: systemFields,
                    assetFileByField: { field, _ in
                        queriedAssetFields.append(field)
                        return nil
                    }
                ),
                "updating transcript after eviction must still build CKRecord in \(space)"
            )
            XCTAssertTrue(queriedAssetFields.isEmpty, "immutable audio must be skipped without querying local file in \(space)")
            XCTAssertFalse(Set(updatedCK.changedKeys()).contains("audio"), "audio must NEVER enter changedKeys() on update in \(space)")
            XCTAssertFalse(Set(updatedCK.encryptedValues.changedKeys()).contains("audio"))
            XCTAssertNil(updatedCK["audio"], "delta update CKRecord must not attach or overwrite audio")

            if space == .shared {
                XCTAssertTrue(Set(updatedCK.changedKeys()).contains("transcript"))
                XCTAssertEqual(updatedCK["transcript"] as? String, "Edited transcript after local cache eviction")
            } else {
                XCTAssertTrue(Set(updatedCK.encryptedValues.changedKeys()).contains("transcript"))
                XCTAssertEqual(updatedCK.encryptedValues["transcript"] as? String, "Edited transcript after local cache eviction")
            }

            // 4. Apply delta changedKeys onto simulated server record: server CKAsset survives intact!
            applyChangedKeys(from: updatedCK, onto: serverCK)
            let survivingAsset = try XCTUnwrap(serverCK["audio"] as? CKAsset, "server CKAsset must survive transcript edit in \(space)")
            let survivingBytes = try Data(contentsOf: try XCTUnwrap(survivingAsset.fileURL))
            XCTAssertEqual(survivingBytes, localAudio.data)
            XCTAssertEqual(VoiceMemoryRules.sha256Hex(of: survivingBytes), localAudio.sha256)
            if space == .shared {
                XCTAssertEqual(serverCK["transcript"] as? String, "Edited transcript after local cache eviction")
            } else {
                XCTAssertEqual(serverCK.encryptedValues["transcript"] as? String, "Edited transcript after local cache eviction")
            }

            // 5. Even when a local `.m4a` IS still on disk, transcript edits still omit "audio" (0-byte re-upload).
            let stillPresent = try writeSyntheticAudio(name: "still-here-\(space.rawValue).m4a", bytes: localAudio.data)
            let updatedWithFileCK = try XCTUnwrap(
                CloudKitRecordCoding.ckRecord(
                    from: editedRecord,
                    space: space,
                    recordName: recordName,
                    zoneID: zoneID,
                    systemFields: systemFields,
                    assetFileByField: { _, _ in stillPresent.url }
                )
            )
            XCTAssertFalse(Set(updatedWithFileCK.changedKeys()).contains("audio"))
            XCTAssertFalse(Set(updatedWithFileCK.encryptedValues.changedKeys()).contains("audio"))
        }
    }

    // MARK: - 2. Core falsifiable test: new record without valid `.m4a` file is refused outbound

    func testNewVoiceMemoryWithoutValidAudioFileIsRefusedOutbound() throws {
        let validBytes = Data("valid-synthetic-m4a".utf8)
        let context = try makeContext()
        let voice = makeVoiceModel(id: "voice-new", mediaID: "media-1", audioData: validBytes)
        context.insert(voice)
        try context.save()

        var record = SyncModelCoding.record(voice)
        record.fields[SyncSchema.idField] = .string(voice.id)
        record = SyncFormat.stamped(record, format: SyncFormat.current)

        let missingPath = tempFolder.appendingPathComponent("does-not-exist.m4a")
        let emptyFile = tempFolder.appendingPathComponent("empty.m4a")
        try Data().write(to: emptyFile)
        let truncatedFile = tempFolder.appendingPathComponent("truncated.m4a")
        try Data("short".utf8).write(to: truncatedFile)
        let corruptedSameLengthBytes = Data(repeating: 0x42, count: validBytes.count)
        XCTAssertEqual(corruptedSameLengthBytes.count, validBytes.count)
        XCTAssertNotEqual(corruptedSameLengthBytes, validBytes)
        let corruptedSameLengthFile = tempFolder.appendingPathComponent("corrupted-same-len.m4a")
        try corruptedSameLengthBytes.write(to: corruptedSameLengthFile)
        let oversizedFile = tempFolder.appendingPathComponent("oversized.m4a")
        try Data(repeating: 0x55, count: VoiceMemoryRules.maximumByteCount + 1).write(to: oversizedFile)

        for space in [SyncSpace.shared, SyncSpace.own] {
            let zoneID = (space == .shared) ? sharedZoneID : ownZoneID
            let name = (space == .shared)
                ? SyncRecordName.make(type: .voiceMemory, id: voice.id)
                : OwnZoneRecordName.make(type: .voiceMemory, wireID: voice.id, key: ownKey)

            // (a) assetFileByField returns nil
            XCTAssertNil(
                CloudKitRecordCoding.ckRecord(from: record, space: space, recordName: name, zoneID: zoneID, systemFields: nil, assetFileByField: { _, _ in nil }),
                "new VoiceMemory with nil audio URL must be refused outbound in \(space)"
            )
            // (b) non-existent file URL
            XCTAssertNil(
                CloudKitRecordCoding.ckRecord(from: record, space: space, recordName: name, zoneID: zoneID, systemFields: nil, assetFileByField: { _, _ in missingPath }),
                "new VoiceMemory with missing .m4a file must be refused outbound in \(space)"
            )
            // (c) empty 0-byte file
            XCTAssertNil(
                CloudKitRecordCoding.ckRecord(from: record, space: space, recordName: name, zoneID: zoneID, systemFields: nil, assetFileByField: { _, _ in emptyFile }),
                "new VoiceMemory with empty .m4a file must be refused outbound in \(space)"
            )
            // (c2) truncated non-empty file (byteCount mismatch)
            XCTAssertNil(
                CloudKitRecordCoding.ckRecord(from: record, space: space, recordName: name, zoneID: zoneID, systemFields: nil, assetFileByField: { _, _ in truncatedFile }),
                "new VoiceMemory with truncated .m4a (size != SyncAssetRef.byteCount) must be refused outbound in \(space)"
            )
            // (c3) same-length corrupted file (SHA-256 mismatch)
            XCTAssertNil(
                CloudKitRecordCoding.ckRecord(from: record, space: space, recordName: name, zoneID: zoneID, systemFields: nil, assetFileByField: { _, _ in corruptedSameLengthFile }),
                "new VoiceMemory with corrupted same-size .m4a (SHA-256 != SyncAssetRef.sha256) must be refused outbound in \(space)"
            )
            // (d) oversized (> 2 MiB) file
            XCTAssertNil(
                CloudKitRecordCoding.ckRecord(from: record, space: space, recordName: name, zoneID: zoneID, systemFields: nil, assetFileByField: { _, _ in oversizedFile }),
                "new VoiceMemory exceeding 2 MiB must be refused outbound in \(space)"
            )
            // (e) record missing `audio` SyncAssetRef field
            var withoutAudioField = record
            withoutAudioField.fields["audio"] = nil
            let existingFile = try writeSyntheticAudio(name: "unused-\(space.rawValue).m4a", bytes: validBytes)
            XCTAssertNil(
                CloudKitRecordCoding.ckRecord(from: withoutAudioField, space: space, recordName: name, zoneID: zoneID, systemFields: nil, assetFileByField: { _, _ in existingFile.url }),
                "new VoiceMemory missing audio field must be refused outbound in \(space)"
            )
            // (f) corrupt systemFields falls back to new record and still refuses missing file
            XCTAssertNil(
                CloudKitRecordCoding.ckRecord(from: record, space: space, recordName: name, zoneID: zoneID, systemFields: Data("corrupt".utf8), assetFileByField: { _, _ in nil }),
                "corrupt systemFields with missing file must be refused outbound in \(space)"
            )
        }
    }

    // MARK: - 3. Core falsifiable test: `.circle` 100% blocked outbound & inbound at L5

    func testVoiceMemoryBlockedInCircleOutboundAndInbound() throws {
        let audio = try writeSyntheticAudio(name: "circle-blocked.m4a")
        let voice = makeVoiceModel(id: "voice-circle", mediaID: "media-1", audioData: audio.data)
        var record = SyncModelCoding.record(voice)
        record.fields[SyncSchema.idField] = .string(voice.id)
        let name = SyncRecordName.make(type: .voiceMemory, id: voice.id)

        var assetCalls = 0
        XCTAssertFalse(CloudKitRecordCoding.canEncode(.voiceMemory, in: .circle, zoneID: circleZoneID))
        XCTAssertNil(
            CloudKitRecordCoding.ckRecord(
                from: record, space: .circle, recordName: name, zoneID: circleZoneID, systemFields: nil,
                assetFileByField: { _, _ in assetCalls += 1; return audio.url }
            )
        )
        // Even mis-tagged `.shared`/`.own` targeting a circle zoneID must be blocked.
        for wrongSpace in [SyncSpace.shared, .own, .ownPreviews] {
            XCTAssertNil(
                CloudKitRecordCoding.ckRecord(
                    from: record, space: wrongSpace, recordName: name, zoneID: circleZoneID, systemFields: nil,
                    assetFileByField: { _, _ in assetCalls += 1; return audio.url }
                )
            )
        }
        XCTAssertEqual(assetCalls, 0)

        let inboundPlain = CKRecord(recordType: "VoiceMemory", recordID: CKRecord.ID(recordName: name, zoneID: circleZoneID))
        inboundPlain["mediaID"] = "media-1" as NSString
        inboundPlain["audio"] = CKAsset(fileURL: audio.url)
        let inboundOwn = CKRecord(recordType: "OwnVoiceMemory", recordID: CKRecord.ID(recordName: name, zoneID: circleZoneID))
        inboundOwn.encryptedValues["mediaID"] = "media-1" as NSString
        inboundOwn["audio"] = CKAsset(fileURL: audio.url)

        var storeCalls = 0
        for expectedSpace in SyncSpace.allCases {
            XCTAssertNil(CloudKitRecordCoding.syncRecord(from: inboundPlain, expectedSpace: expectedSpace) { _, _, _ in storeCalls += 1; return nil })
            XCTAssertNil(CloudKitRecordCoding.syncRecord(from: inboundOwn, expectedSpace: expectedSpace) { _, _, _ in storeCalls += 1; return nil })
        }
        XCTAssertEqual(storeCalls, 0)
    }

    // MARK: - 4. Full-stack SwiftData validation, immutability, snapshot incremental reads, save filter, and scoping

    func testSwiftDataApplyValidationImmutabilitySnapshotAndScopes() throws {
        let audio = try writeSyntheticAudio(name: "full-stack.m4a", bytes: Data("swiftdata-voice-payload".utf8))
        let validSHA = audio.sha256

        // (a) Validation rejects malformed payloads under both scaleEnabled = false and true.
        for scaleOn in [false, true] {
            let context = try makeContext()
            let store = makeStore(context, scaleEnabled: scaleOn)
            let invalidCases: [[String: SyncValue]] = [
                // Empty mediaID
                ["mediaID": .reference("   "), "durationSeconds": .double(5), "codecRaw": .string("aac_m4a"), "byteCount": .int(audio.data.count), "audioSHA256": .string(validSHA)],
                // Duration too short (< 0.5 s)
                ["mediaID": .reference("m1"), "durationSeconds": .double(0.2), "codecRaw": .string("aac_m4a"), "byteCount": .int(audio.data.count), "audioSHA256": .string(validSHA)],
                // Duration > 180 s
                ["mediaID": .reference("m1"), "durationSeconds": .double(181.0), "codecRaw": .string("aac_m4a"), "byteCount": .int(audio.data.count), "audioSHA256": .string(validSHA)],
                // Byte count > 2 MiB
                ["mediaID": .reference("m1"), "durationSeconds": .double(5), "codecRaw": .string("aac_m4a"), "byteCount": .int(VoiceMemoryRules.maximumByteCount + 1), "audioSHA256": .string(validSHA)],
                // Unsupported codec
                ["mediaID": .reference("m1"), "durationSeconds": .double(5), "codecRaw": .string("opus"), "byteCount": .int(audio.data.count), "audioSHA256": .string(validSHA)],
                // Invalid SHA-256
                ["mediaID": .reference("m1"), "durationSeconds": .double(5), "codecRaw": .string("aac_m4a"), "byteCount": .int(audio.data.count), "audioSHA256": .string("not-a-sha")],
                // Mismatched audio asset ref checksum
                ["mediaID": .reference("m1"), "durationSeconds": .double(5), "codecRaw": .string("aac_m4a"), "byteCount": .int(audio.data.count), "audioSHA256": .string(validSHA),
                 "audio": .asset(SyncAssetRef(sha256: String(repeating: "b", count: 64), byteCount: audio.data.count, pixelWidth: 0, pixelHeight: 0))]
            ]
            for (idx, fields) in invalidCases.enumerated() {
                let rec = SyncRecord(type: .voiceMemory, id: "bad-voice-\(idx)", fields: fields)
                XCTAssertFalse(store.applyCheckingPresence(rec), "case \(idx) must be rejected (scale=\(scaleOn))")
            }
            try store.save()
            XCTAssertTrue(try context.fetch(FetchDescriptor<VoiceMemory>()).isEmpty)
        }

        // (b) Insert + update preserves immutable fields and keeps transcriptStatusRaw local-only.
        let context = try makeContext()
        let store = makeStore(context, scaleEnabled: true)
        let original = makeVoiceModel(id: "voice-keep", mediaID: "m-shared", audioData: audio.data, transcript: "First text", status: .edited)
        let wireRecord = SyncModelCoding.record(original)
        XCTAssertNil(wireRecord["transcriptStatusRaw"])
        XCTAssertEqual(SyncSchema.unknownFields(in: wireRecord), [])

        XCTAssertTrue(store.applyCheckingPresence(wireRecord))
        try store.save()

        var tamperedUpdate = wireRecord
        tamperedUpdate["mediaID"] = .reference("m-hijacked")
        tamperedUpdate["authorAccountID"] = .string(partnerAccount)
        tamperedUpdate["durationSeconds"] = .double(99.0)
        tamperedUpdate["audioSHA256"] = .string(String(repeating: "f", count: 64))
        tamperedUpdate["transcript"] = .string("Updated transcript")
        tamperedUpdate["transcriptLocale"] = .string("zh-Hans")
        tamperedUpdate["updatedAt"] = .date(t0.addingTimeInterval(30))
        XCTAssertTrue(store.applyCheckingPresence(tamperedUpdate))
        try store.save()

        let persisted = try XCTUnwrap(try context.fetch(FetchDescriptor<VoiceMemory>()).first { $0.id == "voice-keep" })
        XCTAssertEqual(persisted.mediaID, "m-shared", "immutable mediaID must be preserved on update")
        XCTAssertEqual(persisted.authorAccountID, SyncAccountMap.localAlias)
        XCTAssertEqual(persisted.durationSeconds, 14.25)
        XCTAssertEqual(persisted.audioSHA256, validSHA)
        XCTAssertEqual(persisted.transcript, "Updated transcript")
        XCTAssertEqual(persisted.transcriptLocale, "zh-Hans")
        XCTAssertEqual(persisted.transcriptStatus, .ready)

        // (c) SyncLibrarySnapshot incremental re-read & resolveKeys + SyncSaveFilter isolation.
        let snapshot = SyncLibrarySnapshot()
        let firstRead = try snapshot.read(in: context)
        XCTAssertTrue(firstRead.wasWhole)
        XCTAssertEqual(snapshot.wholeReads, 1)
        XCTAssertTrue(firstRead.records.contains { $0.key == SyncRecordKey(.voiceMemory, "voice-keep") })

        let saveInfo: [AnyHashable: Any]? = try captureDidSave(context) {
            persisted.transcript = "Incremental edit"
            persisted.updatedAt = t0.addingTimeInterval(90)
        }
        XCTAssertTrue(SyncSaveFilter.touchesSyncedRecords(saveInfo, spaces: [.shared]))
        XCTAssertTrue(SyncSaveFilter.touchesSyncedRecords(saveInfo, spaces: [.own]))
        XCTAssertFalse(SyncSaveFilter.touchesSyncedRecords(saveInfo, spaces: [.circle]))

        let changes = SyncSaveFilter.changes(in: saveInfo, spaces: [.shared, .own])
        let resolved = try snapshot.resolveKeys(for: changes, in: context)
        XCTAssertEqual(resolved.saved, [SyncRecordKey(.voiceMemory, "voice-keep")])
        XCTAssertFalse(resolved.unknownRows)
        let secondRead = try snapshot.read(in: context)
        XCTAssertFalse(secondRead.wasWhole)
        XCTAssertEqual(snapshot.wholeReads, 1, "editing VoiceMemory must not force a whole snapshot re-read")
        XCTAssertEqual(secondRead.records.first { $0.key == SyncRecordKey(.voiceMemory, "voice-keep") }?["transcript"], .string("Incremental edit"))

        // (d) Deletion through SwiftDataSyncStore removes VoiceMemory.
        XCTAssertEqual(store.applyDeletion(SyncRecordKey(.voiceMemory, "voice-keep")), [SyncRecordKey(.voiceMemory, "voice-keep")])
        try store.save()
        XCTAssertTrue(try context.fetch(FetchDescriptor<VoiceMemory>()).isEmpty)

        // (e) End-to-end SwiftData -> SharingScopeResolver / OwnZoneScope isolation:
        //     - voice on unshared private photo never enters `.shared`
        //     - my voice on partner's photo never enters `.own`
        let scopeCtx = try makeContext()
        let sharedTrip = Trip(id: "t-shared", name: "Shared", updatedAt: t0)
        let privateTrip = Trip(id: "t-private", name: "Private", updatedAt: t0)
        let mySharedPhoto = MediaItem(id: "m-my-shared", captureDate: t0, trip: sharedTrip, updatedAt: t0)
        mySharedPhoto.ownerAccountID = SyncAccountMap.localAlias
        let myPrivatePhoto = MediaItem(id: "m-my-private", captureDate: t0, trip: privateTrip, updatedAt: t0)
        myPrivatePhoto.ownerAccountID = SyncAccountMap.localAlias
        let partnerSharedPhoto = MediaItem(id: "m-partner-shared", captureDate: t0, trip: sharedTrip, updatedAt: t0)
        partnerSharedPhoto.ownerAccountID = partnerAccount
        let voiceSharedMine = makeVoiceModel(id: "v-shared-mine", mediaID: "m-my-shared", author: SyncAccountMap.localAlias, audioData: audio.data)
        let voicePrivateMine = makeVoiceModel(id: "v-private-mine", mediaID: "m-my-private", author: SyncAccountMap.localAlias, audioData: audio.data)
        let voiceMineOnPartner = makeVoiceModel(id: "v-mine-on-partner", mediaID: "m-partner-shared", author: SyncAccountMap.localAlias, audioData: audio.data)
        for model: any PersistentModel in [sharedTrip, privateTrip, mySharedPhoto, myPrivatePhoto, partnerSharedPhoto, voiceSharedMine, voicePrivateMine, voiceMineOnPartner] {
            scopeCtx.insert(model)
        }
        try scopeCtx.save()

        let allRecords = try makeStore(scopeCtx).allRecords()
        let sharedKeys = SharingScopeResolver.includedKeys(
            scope: .selectedTrips(["t-shared"]),
            records: allRecords,
            voiceMemoriesEnabled: true
        )
        XCTAssertTrue(sharedKeys.contains(SyncRecordKey(.voiceMemory, "v-shared-mine")))
        XCTAssertTrue(sharedKeys.contains(SyncRecordKey(.voiceMemory, "v-mine-on-partner")))
        XCTAssertFalse(sharedKeys.contains(SyncRecordKey(.voiceMemory, "v-private-mine")), "voice on unshared private photo must never go to .shared")

        let ownKeys = OwnZoneScope(
            accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            voiceMemoriesEnabled: true
        ).includedKeys(records: allRecords)
        XCTAssertTrue(ownKeys.contains(SyncRecordKey(.voiceMemory, "v-shared-mine")))
        XCTAssertTrue(ownKeys.contains(SyncRecordKey(.voiceMemory, "v-private-mine")))
        XCTAssertFalse(ownKeys.contains(SyncRecordKey(.voiceMemory, "v-mine-on-partner")), "my voice on partner's photo must never go to .own")
    }

    // MARK: - 5. End-to-end conflict-merge (`saveConflicted` + `fetched`) after `.m4a` eviction never wipes server `CKAsset`

    func testConflictMergeAfterEvictionNeverPutsAudioInChangedKeysAndKeepsServerAsset() throws {
        for space in [SyncSpace.shared, SyncSpace.own] {
            let zoneID = (space == .shared) ? sharedZoneID : ownZoneID
            let stateDir = tempFolder.appendingPathComponent("conflict-\(space.rawValue)", isDirectory: true)
            TestDataIsolationGuard.assertSafeFileURL(stateDir, purpose: "VoiceSyncCodingTests.conflict")

            let localAudio = try writeSyntheticAudio(
                name: "conflict-local-\(space.rawValue).m4a",
                bytes: Data("conflict-protected-aac-\(space.rawValue)-payload".utf8)
            )
            let serverAudio = try writeSyntheticAudio(
                name: "conflict-server-\(space.rawValue).m4a",
                bytes: localAudio.data
            )

            let context = try makeContext()
            let store = makeStore(context)
            let trip = Trip(id: "t1", name: "Trip", updatedAt: t0)
            let photo = MediaItem(id: "m1", captureDate: t0, trip: trip, updatedAt: t0)
            photo.ownerAccountID = SyncAccountMap.localAlias
            let voice = makeVoiceModel(
                id: "v-conflict-\(space.rawValue)",
                mediaID: "m1",
                audioData: localAudio.data,
                transcript: "Initial transcript",
                at: t0
            )
            context.insert(trip)
            context.insert(photo)
            context.insert(voice)
            try context.save()

            let coordinator = SyncCoordinator(
                accounts: store.accounts,
                state: try SyncStateStore(folder: stateDir),
                database: .privateDatabase,
                space: space,
                local: store,
                recordNameBuilder: space == .own
                    ? { type, wireID in OwnZoneRecordName.make(type: type, wireID: wireID, key: self.ownKey) }
                    : nil
            )
            coordinator.voiceMemoriesEnabled = { true }

            // 1. Initial upload establishes server CKRecord + archived systemFields in SyncStateStore.
            let rows = try store.allRecords()
            if space == .shared {
                coordinator.updateSharedKeys(SharingScopeResolver.includedKeys(
                    scope: .selectedTrips([trip.id]), records: rows, voiceMemoriesEnabled: true
                ))
            }
            coordinator.reconcile(localRecords: rows)
            let initialBatch = coordinator.outgoingBatch(limit: 20)
            var serverVoiceCK: CKRecord?
            for item in initialBatch {
                guard case .save(let rec, let name, let sysFields, let change) = item else { continue }
                let ck = try XCTUnwrap(
                    CloudKitRecordCoding.ckRecord(
                        from: rec, space: space, recordName: name, zoneID: zoneID, systemFields: sysFields,
                        assetFileByField: { _, _ in localAudio.url }
                    )
                )
                if rec.type == .voiceMemory {
                    serverVoiceCK = try XCTUnwrap(
                        CloudKitRecordCoding.ckRecord(
                            from: rec, space: space, recordName: name, zoneID: zoneID, systemFields: nil,
                            assetFileByField: { _, _ in serverAudio.url }
                        )
                    )
                }
                var echoed = try XCTUnwrap(
                    CloudKitRecordCoding.syncRecord(from: ck, expectedSpace: space) { _, _, _ in nil }
                )
                if let localRec = store.record(for: change.key) {
                    for field in echoed.type.spec.fields where field.kind == .asset {
                        if let localAsset = localRec.fields[field.name] { echoed.fields[field.name] = localAsset }
                    }
                }
                coordinator.didSave(change, serverRecord: echoed, recordName: name, systemFields: CloudKitRecordCoding.encodeSystemFields(ck))
            }
            let liveServerCK = try XCTUnwrap(serverVoiceCK)
            let wireName = liveServerCK.recordID.recordName

            // 2. Evict local `.m4a` file from disk.
            try FileManager.default.removeItem(at: localAudio.url)
            XCTAssertFalse(FileManager.default.fileExists(atPath: localAudio.url.path))

            // 3. Path A (`saveConflicted`): local edits transcript (t0 + 120s), while another device wrote (t0 + 60s).
            //    Test both server conflict record WITH downloaded CKAsset and WITHOUT re-downloaded CKAsset.
            for (round, serverProvidesAsset) in [true, false].enumerated() {
                let serverTranscript = "Other device edit #\(round)"
                let localTranscript = "Mac winning edit #\(round)"
                let serverEditTime = t0.addingTimeInterval(Double(60 + round * 100))
                let localEditTime = t0.addingTimeInterval(Double(120 + round * 100))

                // Advance simulated server record (with its original CKAsset still intact).
                if space == .shared {
                    liveServerCK["transcript"] = serverTranscript as NSString
                    liveServerCK["updatedAt"] = serverEditTime as NSDate
                } else {
                    liveServerCK.encryptedValues["transcript"] = serverTranscript as NSString
                    liveServerCK.encryptedValues["updatedAt"] = serverEditTime as NSDate
                }
                let serverSysFields = CloudKitRecordCoding.encodeSystemFields(liveServerCK)
                let serverDecoded = try XCTUnwrap(
                    CloudKitRecordCoding.syncRecord(from: liveServerCK, expectedSpace: space) { url, _, _ in
                        guard serverProvidesAsset, let data = try? Data(contentsOf: url) else { return nil }
                        return SyncAssetRef(sha256: SharedPreview.sha256(data), byteCount: data.count, pixelWidth: 0, pixelHeight: 0)
                    }
                )

                // Local edit after eviction -> outgoingBatch -> server rejects with conflict.
                voice.transcript = localTranscript
                voice.updatedAt = localEditTime
                try context.save()
                store.noteLocalChanges(.unknown)
                coordinator.localRecordChanged(SyncRecordKey(.voiceMemory, voice.id))

                let firstAttempt = coordinator.outgoingBatch(limit: 10)
                guard case .save(_, _, _, let conflictChange)? = firstAttempt.first(where: {
                    if case .save(_, _, _, let ch) = $0 { return ch.key == SyncRecordKey(.voiceMemory, voice.id) }
                    return false
                }) else {
                    return XCTFail("Expected queued save before conflict in \(space) round \(round)")
                }

                let mergeResult = coordinator.saveConflicted(
                    conflictChange,
                    serverRecord: serverDecoded,
                    recordName: wireName,
                    systemFields: serverSysFields
                )
                try store.save()
                XCTAssertEqual(mergeResult?.needsUpload, true)

                // Merged save leaves with updated server systemFields; assetFileByField returns nil (evicted) and must NOT be called.
                let retryBatch = coordinator.outgoingBatch(limit: 10)
                guard case .save(let mergedWire, let retryName, let retrySysFields, let retryChange)? = retryBatch.first(where: {
                    if case .save(_, _, _, let ch) = $0 { return ch.key == SyncRecordKey(.voiceMemory, voice.id) }
                    return false
                }) else {
                    return XCTFail("Expected merged retry save after saveConflicted in \(space) round \(round)")
                }
                XCTAssertNotNil(retrySysFields)
                var queriedFields: [String] = []
                let mergedCK = try XCTUnwrap(
                    CloudKitRecordCoding.ckRecord(
                        from: mergedWire, space: space, recordName: retryName, zoneID: zoneID, systemFields: retrySysFields,
                        assetFileByField: { field, _ in queriedFields.append(field); return nil }
                    ),
                    "conflict-merged CKRecord must encode after .m4a eviction in \(space) round \(round)"
                )
                XCTAssertTrue(queriedFields.isEmpty)
                XCTAssertFalse(Set(mergedCK.changedKeys()).contains("audio"))
                XCTAssertFalse(Set(mergedCK.encryptedValues.changedKeys()).contains("audio"))

                applyChangedKeys(from: mergedCK, onto: liveServerCK)
                let survivingAsset = try XCTUnwrap(liveServerCK["audio"] as? CKAsset)
                XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(survivingAsset.fileURL)), localAudio.data)
                if space == .shared {
                    XCTAssertEqual(liveServerCK["transcript"] as? String, localTranscript)
                } else {
                    XCTAssertEqual(liveServerCK.encryptedValues["transcript"] as? String, localTranscript)
                }

                var savedEcho = mergedWire
                savedEcho.fields[SyncSchema.idField] = nil
                coordinator.didSave(retryChange, serverRecord: savedEcho, recordName: retryName, systemFields: CloudKitRecordCoding.encodeSystemFields(liveServerCK))
            }

            // 4. Path B (`fetched` concurrent edit): local edits transcript while evicted, then `fetched` delivers older concurrent server update.
            voice.transcript = "Local edit before concurrent fetch"
            voice.updatedAt = t0.addingTimeInterval(500)
            try context.save()
            store.noteLocalChanges(.unknown)

            if space == .shared {
                liveServerCK["transcript"] = "Older server edit during fetch" as NSString
                liveServerCK["updatedAt"] = t0.addingTimeInterval(450) as NSDate
            } else {
                liveServerCK.encryptedValues["transcript"] = "Older server edit during fetch" as NSString
                liveServerCK.encryptedValues["updatedAt"] = t0.addingTimeInterval(450) as NSDate
            }
            let fetchSysFields = CloudKitRecordCoding.encodeSystemFields(liveServerCK)
            let fetchedWire = try XCTUnwrap(
                CloudKitRecordCoding.syncRecord(from: liveServerCK, expectedSpace: space) { url, _, _ in
                    guard let data = try? Data(contentsOf: url) else { return nil }
                    return SyncAssetRef(sha256: SharedPreview.sha256(data), byteCount: data.count, pixelWidth: 0, pixelHeight: 0)
                }
            )
            let fetchMerge = coordinator.fetched(fetchedWire, recordName: wireName, systemFields: fetchSysFields)
            try store.save()
            XCTAssertEqual(fetchMerge?.needsUpload, true)

            let postFetchBatch = coordinator.outgoingBatch(limit: 10)
            guard case .save(let postFetchWire, let postFetchName, let postFetchSysFields, _)? = postFetchBatch.first(where: {
                if case .save(_, _, _, let ch) = $0 { return ch.key == SyncRecordKey(.voiceMemory, voice.id) }
                return false
            }) else {
                return XCTFail("Expected merged save after concurrent fetched in \(space)")
            }
            var fetchQueriedFields: [String] = []
            let postFetchCK = try XCTUnwrap(
                CloudKitRecordCoding.ckRecord(
                    from: postFetchWire, space: space, recordName: postFetchName, zoneID: zoneID, systemFields: postFetchSysFields,
                    assetFileByField: { field, _ in fetchQueriedFields.append(field); return nil }
                )
            )
            XCTAssertTrue(fetchQueriedFields.isEmpty)
            XCTAssertFalse(Set(postFetchCK.changedKeys()).contains("audio"))
            XCTAssertFalse(Set(postFetchCK.encryptedValues.changedKeys()).contains("audio"))

            applyChangedKeys(from: postFetchCK, onto: liveServerCK)
            let postFetchAsset = try XCTUnwrap(liveServerCK["audio"] as? CKAsset)
            XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(postFetchAsset.fileURL)), localAudio.data)
            if space == .shared {
                XCTAssertEqual(liveServerCK["transcript"] as? String, "Local edit before concurrent fetch")
            } else {
                XCTAssertEqual(liveServerCK.encryptedValues["transcript"] as? String, "Local edit before concurrent fetch")
            }
        }
    }

    // MARK: - 6. End-to-end `sendRefused` for missing `.m4a` does not loop, does not block siblings, and recovers when file arrives

    func testSendRefusedForMissingAudioDoesNotLoopDoesNotBlockSiblingsAndRecoversOnceFileArrives() throws {
        for space in [SyncSpace.shared, SyncSpace.own] {
            let zoneID = (space == .shared) ? sharedZoneID : ownZoneID
            let stateDir = tempFolder.appendingPathComponent("refused-\(space.rawValue)", isDirectory: true)
            TestDataIsolationGuard.assertSafeFileURL(stateDir, purpose: "VoiceSyncCodingTests.refused")

            let audioBytes = Data("delayed-voice-audio-\(space.rawValue)-bytes".utf8)
            let delayedAudioURL = tempFolder.appendingPathComponent("delayed-\(space.rawValue).m4a")
            XCTAssertFalse(FileManager.default.fileExists(atPath: delayedAudioURL.path))

            let context = try makeContext()
            let store = makeStore(context)
            let trip = Trip(id: "t1", name: "Trip", updatedAt: t0)
            let photo = MediaItem(id: "m1", captureDate: t0, trip: trip, updatedAt: t0)
            photo.ownerAccountID = SyncAccountMap.localAlias
            let voice = makeVoiceModel(id: "v-missing-\(space.rawValue)", mediaID: "m1", audioData: audioBytes, at: t0)
            let siblingMemory = Memory(id: "mem-sibling", text: "Sibling words", authorAccountID: SyncAccountMap.localAlias, createdAt: t0, updatedAt: t0, mediaItem: photo)
            let siblingComment = Comment(id: "c-sibling", memoryID: "mem-sibling", text: "Sibling comment", createdAt: t0, updatedAt: t0)
            context.insert(trip)
            context.insert(photo)
            context.insert(voice)
            context.insert(siblingMemory)
            context.insert(siblingComment)
            try context.save()

            let state = try SyncStateStore(folder: stateDir)
            let coordinator = SyncCoordinator(
                accounts: store.accounts,
                state: state,
                database: .privateDatabase,
                space: space,
                local: store,
                recordNameBuilder: space == .own
                    ? { type, wireID in OwnZoneRecordName.make(type: type, wireID: wireID, key: self.ownKey) }
                    : nil
            )
            coordinator.voiceMemoriesEnabled = { true }

            let voiceKey = SyncRecordKey(.voiceMemory, voice.id)
            let memoryKey = SyncRecordKey(.memory, siblingMemory.id)
            let commentKey = SyncRecordKey(.comment, siblingComment.id)

            // Queue Trip, MediaItem, VoiceMemory (missing .m4a), Memory (rank 3), and Comment (rank 4) in one pass.
            let rows = try store.allRecords()
            if space == .shared {
                coordinator.updateSharedKeys(SharingScopeResolver.includedKeys(
                    scope: .selectedTrips([trip.id]), records: rows, voiceMemoriesEnabled: true
                ))
            }
            coordinator.reconcile(localRecords: rows)
            let batch1 = coordinator.outgoingBatch(limit: 20)
            var refusedKeys: [SyncRecordKey] = []
            var savedKeys: [SyncRecordKey] = []

            for item in batch1 {
                guard case .save(let rec, let name, let sysFields, let change) = item else { continue }
                guard let ck = CloudKitRecordCoding.ckRecord(
                    from: rec, space: space, recordName: name, zoneID: zoneID, systemFields: sysFields,
                    assetFileByField: { _, _ in
                        FileManager.default.fileExists(atPath: delayedAudioURL.path) ? delayedAudioURL : nil
                    }
                ) else {
                    coordinator.sendRefused(change)
                    refusedKeys.append(change.key)
                    continue
                }
                savedKeys.append(change.key)
                let echoed = try XCTUnwrap(CloudKitRecordCoding.syncRecord(from: ck, expectedSpace: space) { _, _, _ in nil })
                coordinator.didSave(change, serverRecord: echoed, recordName: name, systemFields: CloudKitRecordCoding.encodeSystemFields(ck))
            }

            // Missing-file voice refused, sibling Memory + Comment still sent in the SAME pass!
            XCTAssertEqual(refusedKeys, [voiceKey])
            XCTAssertTrue(savedKeys.contains(memoryKey), "sibling Memory must not be blocked by refused VoiceMemory in \(space)")
            XCTAssertTrue(savedKeys.contains(commentKey), "rank-4 sibling Comment must not be blocked by refused VoiceMemory in \(space)")
            XCTAssertFalse(coordinator.isInZone(voiceKey))
            XCTAssertTrue(coordinator.isInZone(memoryKey))
            XCTAssertTrue(coordinator.isInZone(commentKey))

            // Must NOT tight-loop on the next outgoingBatch.
            XCTAssertTrue(coordinator.pending.isEmpty, "sendRefused must clear pending so missing-file voice does not loop in \(space)")
            XCTAssertTrue(coordinator.outgoingBatch(limit: 20).isEmpty)

            // Once the `.m4a` file lands on disk, Mac reconcile re-queues and uploads it cleanly.
            try audioBytes.write(to: delayedAudioURL, options: .atomic)
            coordinator.reconcile(localRecords: try store.allRecords())
            let batch2 = coordinator.outgoingBatch(limit: 20)
            guard case .save(let recoveredWire, let recoveredName, let recoveredSysFields, let recoveredChange)? = batch2.first else {
                return XCTFail("Expected reconcile to re-enqueue voice once .m4a file arrived in \(space)")
            }
            XCTAssertEqual(recoveredChange.key, voiceKey)
            let recoveredCK = try XCTUnwrap(
                CloudKitRecordCoding.ckRecord(
                    from: recoveredWire, space: space, recordName: recoveredName, zoneID: zoneID, systemFields: recoveredSysFields,
                    assetFileByField: { _, _ in delayedAudioURL }
                )
            )
            let uploadedAsset = try XCTUnwrap(recoveredCK["audio"] as? CKAsset)
            XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(uploadedAsset.fileURL)), audioBytes)
            coordinator.didSave(recoveredChange, serverRecord: recoveredWire, recordName: recoveredName, systemFields: CloudKitRecordCoding.encodeSystemFields(recoveredCK))
            XCTAssertTrue(coordinator.isInZone(voiceKey))
        }

        // Also verify iPhone PhoneSyncWriter catchUp recovers after sendRefused once the .m4a file arrives.
        let phoneDir = tempFolder.appendingPathComponent("refused-phone", isDirectory: true)
        TestDataIsolationGuard.assertSafeFileURL(phoneDir, purpose: "VoiceSyncCodingTests.refusedPhone")
        let phoneAudioBytes = Data("phone-delayed-voice-bytes".utf8)
        let phoneAudioURL = tempFolder.appendingPathComponent("phone-delayed.m4a")

        let phoneCtx = try makeContext()
        let phoneStore = makeStore(phoneCtx)
        let trip = Trip(id: "t-phone", name: "Phone Trip", updatedAt: t0)
        let photo = MediaItem(id: "m-phone", captureDate: t0, trip: trip, updatedAt: t0)
        photo.ownerAccountID = SyncAccountMap.localAlias
        let phoneVoice = makeVoiceModel(id: "v-phone-missing", mediaID: "m-phone", audioData: phoneAudioBytes, at: t0)
        let phoneMemory = Memory(id: "mem-phone-sibling", text: "Phone sibling", authorAccountID: SyncAccountMap.localAlias, createdAt: t0, updatedAt: t0, mediaItem: photo)
        phoneCtx.insert(trip)
        phoneCtx.insert(photo)
        phoneCtx.insert(phoneVoice)
        phoneCtx.insert(phoneMemory)
        try phoneCtx.save()

        let phoneState = try SyncStateStore(folder: phoneDir)
        // The zone holds the photo together with its chapter.
        let tripRecord = try XCTUnwrap(phoneStore.record(for: SyncRecordKey(.trip, "t-phone")))
        phoneState.setBase(tripRecord, recordName: SyncRecordName.make(type: .trip, id: "t-phone"), systemFields: nil)
        let photoRecord = try XCTUnwrap(phoneStore.record(for: SyncRecordKey(.mediaItem, "m-phone")))
        phoneState.setBase(photoRecord, recordName: SyncRecordName.make(type: .mediaItem, id: "m-phone"), systemFields: nil)
        let phoneCoord = SyncCoordinator(
            accounts: phoneStore.accounts,
            state: phoneState,
            database: .privateDatabase,
            space: .shared,
            local: phoneStore
        )
        let writer = PhoneSyncWriter(
            coordinator: phoneCoord,
            zone: .shared,
            coupleRitualsEnabled: { false },
            voiceMemoriesEnabled: { true }
        )
        let phoneVoiceKey = SyncRecordKey(.voiceMemory, phoneVoice.id)
        let phoneMemKey = SyncRecordKey(.memory, phoneMemory.id)

        writer.saved([phoneVoiceKey, phoneMemKey], deleted: [])
        let phoneBatch1 = phoneCoord.outgoingBatch(limit: 20)
        var phoneSaved: [SyncRecordKey] = []
        for item in phoneBatch1 {
            guard case .save(let rec, let name, let sysFields, let change) = item else { continue }
            guard let ck = CloudKitRecordCoding.ckRecord(
                from: rec, space: .shared, recordName: name, zoneID: sharedZoneID, systemFields: sysFields,
                assetFileByField: { _, _ in FileManager.default.fileExists(atPath: phoneAudioURL.path) ? phoneAudioURL : nil }
            ) else {
                phoneCoord.sendRefused(change)
                continue
            }
            phoneSaved.append(change.key)
            let echoed = try XCTUnwrap(CloudKitRecordCoding.syncRecord(from: ck, expectedSpace: .shared) { _, _, _ in nil })
            phoneCoord.didSave(change, serverRecord: echoed, recordName: name, systemFields: CloudKitRecordCoding.encodeSystemFields(ck))
        }
        XCTAssertEqual(phoneSaved, [phoneMemKey])
        XCTAssertFalse(phoneCoord.isInZone(phoneVoiceKey))
        XCTAssertTrue(phoneCoord.outgoingBatch(limit: 20).isEmpty, "phone sendRefused must not tight-loop")

        try phoneAudioBytes.write(to: phoneAudioURL, options: .atomic)
        writer.catchUp(localRecords: try phoneStore.allRecordsWithoutPreviews())
        let phoneBatch2 = phoneCoord.outgoingBatch(limit: 20)
        guard case .save(let phoneWire, let phoneName, let phoneSysFields, let phoneChange)? = phoneBatch2.first else {
            return XCTFail("Expected PhoneSyncWriter.catchUp to recover missing-file voice once .m4a arrived")
        }
        XCTAssertEqual(phoneChange.key, phoneVoiceKey)
        let phoneCK = try XCTUnwrap(
            CloudKitRecordCoding.ckRecord(
                from: phoneWire, space: .shared, recordName: phoneName, zoneID: sharedZoneID, systemFields: phoneSysFields,
                assetFileByField: { _, _ in phoneAudioURL }
            )
        )
        XCTAssertNotNil(phoneCK["audio"] as? CKAsset)
    }

    private func captureDidSave(_ context: ModelContext, _ mutate: () -> Void) throws -> [AnyHashable: Any]? {
        final class Box: @unchecked Sendable { var info: [AnyHashable: Any]? }
        let box = Box()
        let observer = NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: context, queue: nil) { note in
            box.info = note.userInfo
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        mutate()
        try context.save()
        return box.info
    }
}
