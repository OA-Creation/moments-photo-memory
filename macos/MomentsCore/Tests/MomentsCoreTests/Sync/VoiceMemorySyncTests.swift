import Foundation
import XCTest
@testable import MomentsCore

/// Pure `MomentsCore` tests for V14-4 `VoiceMemory` sync schema, `.circle`
/// isolation, `.shared`/`.own` scoping, `SyncCoordinator` flag gate, and
/// `PhoneWriteRule` / `PhoneSyncWriter` gating.
final class VoiceMemorySyncTests: XCTestCase {
    private let accounts = SyncAccountMap(
        currentAccountID: SyncFixtures.ownerAccount,
        partnerAccountID: SyncFixtures.partnerAccount
    )
    private let me = SyncAccountMap.localAlias
    private let partner = SyncFixtures.partnerAccount
    private let sampleSHA = String(repeating: "a", count: 64)
    private let sampleWaveform = Data(repeating: 0x40, count: WaveformBins.binCount)

    private func validatedTempFolder() throws -> URL {
        let folder = SyncFixtures.temporaryFolder()
        let tempRoot = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        let resolved = folder.resolvingSymlinksInPath().path
        guard resolved.hasPrefix(tempRoot) else {
            XCTFail("Refusing non-temp test folder: \(resolved)")
            throw NSError(domain: "VoiceMemorySyncTests", code: 1)
        }
        return folder
    }

    private func makePhoto(_ id: String, trip: String?, owner: String) -> SyncRecord {
        var photo = SyncFixtures.media(id, trip: trip)
        photo["ownerAccountID"] = .string(owner)
        return photo
    }

    private func makeVoice(
        id: String,
        mediaID: String?,
        author: String? = SyncAccountMap.localAlias,
        transcript: String? = "Synthetic ocean wind",
        locale: String? = "en-US",
        at seconds: Double = 100
    ) -> SyncRecord {
        var fields: [String: SyncValue] = [
            "durationSeconds": .double(12.5),
            "codecRaw": .string(VoiceMemoryRules.defaultCodecRaw),
            "byteCount": .int(48_000),
            "audioSHA256": .string(sampleSHA),
            "waveformBins": .data(sampleWaveform),
            "audio": .asset(SyncAssetRef(sha256: sampleSHA, byteCount: 48_000, pixelWidth: 0, pixelHeight: 0)),
            "createdAt": .date(SyncFixtures.at(50)),
            "updatedAt": .date(SyncFixtures.at(seconds))
        ]
        if let mediaID { fields["mediaID"] = .reference(mediaID) }
        if let author { fields["authorAccountID"] = .string(author) }
        if let transcript { fields["transcript"] = .string(transcript) }
        if let locale { fields["transcriptLocale"] = .string(locale) }
        return SyncRecord(type: .voiceMemory, id: id, fields: fields)
    }

    // MARK: - 1. Schema, format, upload rank, and encryption contract

    func testVoiceMemorySchemaContractFormatOneAndNoLocalState() {
        XCTAssertEqual(SyncFormat.current, 1)
        XCTAssertEqual(SyncFormat.oldestWritable, 1)
        XCTAssertEqual(SyncRecordType.voiceMemory.rawValue, "VoiceMemory")
        XCTAssertEqual(SyncRecordType.voiceMemory.spaces, [.shared, .own])
        XCTAssertEqual(SyncRecordType.voiceMemory.uploadRank, 3)
        XCTAssertTrue(SyncRecordType.voiceMemory.isVoiceMemoryType)
        XCTAssertFalse(SyncRecordType.voiceMemory.isCoupleRitualType)
        XCTAssertFalse(VoiceMemoriesFlag.defaultEnabled)

        let spec = SyncRecordType.voiceMemory.spec
        XCTAssertEqual(spec.ownership, .authored(field: "authorAccountID"))
        XCTAssertEqual(spec.stampField, "updatedAt")
        XCTAssertEqual(spec.editorField, "authorAccountID")

        let expectedFields: Set<String> = [
            "mediaID", "authorAccountID", "durationSeconds", "codecRaw",
            "byteCount", "audioSHA256", "waveformBins", "audio",
            "transcript", "transcriptLocale", "createdAt", "updatedAt"
        ]
        XCTAssertEqual(spec.fieldNames, expectedFields)
        XCTAssertFalse(spec.fieldNames.contains("transcriptStatusRaw"), "local-only status must never enter SyncSchema")

        // Immutable audio asset & metadata, mutable transcript without MemoryRevision creation.
        XCTAssertEqual(spec.field("audio")?.kind, .asset)
        XCTAssertEqual(spec.field("audio")?.merge, .immutable)
        XCTAssertEqual(spec.field("mediaID")?.kind, .reference)
        XCTAssertEqual(spec.field("mediaID")?.target, .mediaItem)
        XCTAssertEqual(spec.field("mediaID")?.merge, .immutable)
        XCTAssertEqual(spec.field("authorAccountID")?.isAccount, true)
        XCTAssertEqual(spec.field("authorAccountID")?.nilMeansLocal, true)
        XCTAssertEqual(spec.field("authorAccountID")?.merge, .immutable)
        XCTAssertEqual(spec.field("transcript")?.merge, .latestWins)
        XCTAssertEqual(spec.field("transcript")?.isAuthoredText, false)
        XCTAssertEqual(spec.field("transcriptLocale")?.merge, .latestWins)
        XCTAssertEqual(spec.field("updatedAt")?.merge, .stamp)

        // Wire names & encryption gate.
        XCTAssertEqual(SyncWireNames.recordTypeName(.voiceMemory, in: .shared), "VoiceMemory")
        XCTAssertEqual(SyncWireNames.recordTypeName(.voiceMemory, in: .own), "OwnVoiceMemory")
        XCTAssertNil(SyncWireNames.recordTypeName(.voiceMemory, in: .ownPreviews))
        XCTAssertNil(SyncWireNames.recordTypeName(.voiceMemory, in: .circle))
        XCTAssertTrue(SyncWireNames.encryptedFields(.voiceMemory, in: .shared).isEmpty)
        let ownEncrypted = SyncWireNames.encryptedFields(.voiceMemory, in: .own)
        XCTAssertFalse(ownEncrypted.contains("audio"), "CKAsset must not be listed in encryptedValues")
        XCTAssertEqual(
            ownEncrypted,
            expectedFields.subtracting(["audio"]).union([SyncSchema.idField, SyncSchema.formatField])
        )
    }

    // MARK: - 2. `.circle` 100% blocked outbound & inbound

    func testVoiceMemoryIsBlockedInCircleWireCoordinatorAndPhoneRule() throws {
        XCTAssertFalse(SyncRecordType.voiceMemory.spaces.contains(.circle))
        XCTAssertFalse(SyncWireNames.circleAllowedTypes.contains(.voiceMemory))
        XCTAssertFalse(SyncWireNames.isPermitted(.voiceMemory, in: .circle))
        XCTAssertNil(SyncWireNames.recordTypeName(.voiceMemory, in: .circle))
        XCTAssertNil(SyncWireNames.decode(recordTypeName: "VoiceMemory", in: .circle))
        XCTAssertNil(SyncWireNames.decode(recordTypeName: "OwnVoiceMemory", in: .circle))

        let folder = try validatedTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let voice = makeVoice(id: "voice-circle", mediaID: "m1")
        let local = InMemorySyncLocalStore([voice])
        let coordinator = SyncCoordinator(
            accounts: accounts,
            state: try SyncStateStore(folder: folder),
            database: .privateDatabase,
            space: .circle,
            local: local
        )
        // Even with VoiceMemoriesFlag explicitly enabled, `.circle` must block 100%.
        coordinator.voiceMemoriesEnabled = { true }

        coordinator.localRecordChanged(voice.key)
        XCTAssertNil(coordinator.pending.pending(voice.key))
        coordinator.reconcile(localRecords: [voice])
        XCTAssertNil(coordinator.pending.pending(voice.key))

        let wire = accounts.toWire(voice)
        let name = SyncRecordName.make(type: .voiceMemory, id: wire.id)
        XCTAssertNil(coordinator.fetched(wire, recordName: name, systemFields: nil))
        XCTAssertFalse(coordinator.isInZone(voice.key))

        let circleRule = PhoneWriteRule(
            accounts: accounts,
            zone: .circle(id: "circle-1", belongs: { _ in true }),
            voiceMemoriesEnabled: true
        )
        XCTAssertFalse(circleRule.maySend(voice, in: coordinator))
    }

    // MARK: - 3. Unshared private photo voice never enters `.shared`

    func testVoiceOnUnsharedPrivatePhotoNeverEntersSharedAndFlagOffBlocksAll() {
        let sharedTrip = SyncFixtures.trip("t-shared")
        let privateTrip = SyncFixtures.trip("t-private")
        let sharedPhoto = SyncFixtures.media("m-shared", trip: "t-shared")
        let privatePhoto = SyncFixtures.media("m-private", trip: "t-private")
        let loosePhoto = SyncFixtures.media("m-loose", trip: nil)

        let voiceOnShared = makeVoice(id: "v-shared", mediaID: "m-shared")
        let voiceOnPrivate = makeVoice(id: "v-private", mediaID: "m-private")
        let voiceOnLoose = makeVoice(id: "v-loose", mediaID: "m-loose")
        let voiceNoMedia = makeVoice(id: "v-nomedia", mediaID: nil)
        let all = [sharedTrip, privateTrip, sharedPhoto, privatePhoto, loosePhoto,
                   voiceOnShared, voiceOnPrivate, voiceOnLoose, voiceNoMedia]

        // Flag OFF (default): zero voice memories enter `.shared` in either scope.
        let offSelected = SharingScopeResolver.includedKeys(scope: .selectedTrips(["t-shared"]), records: all)
        XCTAssertFalse(offSelected.contains(voiceOnShared.key))
        XCTAssertFalse(offSelected.contains(voiceOnPrivate.key))
        let offWhole = SharingScopeResolver.includedKeys(scope: .wholeLibrary, records: all)
        XCTAssertFalse(offWhole.contains(voiceOnShared.key))
        XCTAssertFalse(offWhole.contains(voiceOnPrivate.key))

        // Flag ON: only voice attached to shared photo enters `.shared`; private & loose stay out.
        let onSelected = SharingScopeResolver.includedKeys(
            scope: .selectedTrips(["t-shared"]),
            records: all,
            voiceMemoriesEnabled: true
        )
        XCTAssertTrue(onSelected.contains(voiceOnShared.key))
        XCTAssertFalse(onSelected.contains(voiceOnPrivate.key), "voice on unshared private photo must never enter .shared")
        XCTAssertFalse(onSelected.contains(voiceOnLoose.key), "voice on untripped private photo must never enter .shared")
        XCTAssertFalse(onSelected.contains(voiceNoMedia.key))

        let onWhole = SharingScopeResolver.includedKeys(
            scope: .wholeLibrary,
            records: all,
            voiceMemoriesEnabled: true
        )
        XCTAssertTrue(onWhole.contains(voiceOnShared.key))
        XCTAssertTrue(onWhole.contains(voiceOnPrivate.key))
    }

    // MARK: - 4. My voice on partner's photo never enters `.own`

    func testMyVoiceOnPartnersPhotoNeverEntersOwnZone() {
        let myPhoto = makePhoto("m-mine", trip: "t1", owner: me)
        let partnerPhoto = makePhoto("m-partner", trip: "t1", owner: partner)
        let trip = SyncFixtures.trip("t1")

        let myVoiceOnMyPhoto = makeVoice(id: "v-my-on-my", mediaID: "m-mine", author: me)
        let myVoiceOnPartnerPhoto = makeVoice(id: "v-my-on-partner", mediaID: "m-partner", author: me)
        let partnerVoiceOnMyPhoto = makeVoice(id: "v-partner-on-my", mediaID: "m-mine", author: partner)
        let partnerVoiceOnPartnerPhoto = makeVoice(id: "v-partner-on-partner", mediaID: "m-partner", author: partner)
        let orphanVoice = makeVoice(id: "v-orphan", mediaID: "m-missing", author: me)
        let noMediaVoice = makeVoice(id: "v-nomedia", mediaID: nil, author: me)

        let records = [
            trip, myPhoto, partnerPhoto,
            myVoiceOnMyPhoto, myVoiceOnPartnerPhoto, partnerVoiceOnMyPhoto,
            partnerVoiceOnPartnerPhoto, orphanVoice, noMediaVoice
        ]
        var byKey: [SyncRecordKey: SyncRecord] = [:]
        for record in records { byKey[record.key] = record }

        // Flag OFF (default): zero voice memories enter `.own`.
        let offScope = OwnZoneScope(accounts: accounts)
        XCTAssertFalse(offScope.includedKeys(records: records).contains(myVoiceOnMyPhoto.key))
        XCTAssertEqual(offScope.verdict(for: myVoiceOnMyPhoto, lookup: { byKey[$0] }), .excluded)

        // Flag ON: only my voice on my own photo belongs in `.own`.
        let onScope = OwnZoneScope(accounts: accounts, voiceMemoriesEnabled: true)
        let included = onScope.includedKeys(records: records)
        XCTAssertTrue(included.contains(myVoiceOnMyPhoto.key))
        XCTAssertFalse(included.contains(myVoiceOnPartnerPhoto.key), "my voice on partner's photo must never go to .own")
        XCTAssertFalse(included.contains(partnerVoiceOnMyPhoto.key), "partner's voice must never go to .own")
        XCTAssertFalse(included.contains(partnerVoiceOnPartnerPhoto.key))
        XCTAssertFalse(included.contains(orphanVoice.key))
        XCTAssertFalse(included.contains(noMediaVoice.key))

        XCTAssertEqual(onScope.verdict(for: myVoiceOnMyPhoto, lookup: { byKey[$0] }), .belongs)
        XCTAssertEqual(onScope.verdict(for: myVoiceOnPartnerPhoto, lookup: { byKey[$0] }), .excluded)
        XCTAssertEqual(onScope.verdict(for: partnerVoiceOnMyPhoto, lookup: { byKey[$0] }), .excluded)
        XCTAssertEqual(onScope.verdict(for: orphanVoice, lookup: { byKey[$0] }), .undecided)
        XCTAssertEqual(onScope.verdict(for: noMediaVoice, lookup: { byKey[$0] }), .excluded)
    }

    // MARK: - 5. Coordinator flag gate, merge without MemoryRevision, and zero arrivals

    func testCoordinatorFlagGateMergeAndZeroArrivals() throws {
        let folder = try validatedTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let photo = makePhoto("m1", trip: "t1", owner: me)
        let voice = makeVoice(id: "v1", mediaID: "m1", author: me, transcript: "Initial transcript", at: 100)
        let local = InMemorySyncLocalStore([photo, voice])
        let state = try SyncStateStore(folder: folder)

        var flagEnabled = false
        let coordinator = SyncCoordinator(
            accounts: accounts,
            state: state,
            database: .privateDatabase,
            space: .shared,
            local: local
        )
        coordinator.voiceMemoriesEnabled = { flagEnabled }

        // Flag OFF: ignores local changes, reconcile, and inbound fetches.
        coordinator.localRecordChanged(voice.key)
        XCTAssertNil(coordinator.pending.pending(voice.key))
        coordinator.reconcile(localRecords: [photo, voice])
        XCTAssertNil(coordinator.pending.pending(voice.key))

        let partnerVoice = makeVoice(id: "v-partner", mediaID: "m1", author: partner, transcript: "Partner words", at: 110)
        let partnerWire = SyncAccountMap(currentAccountID: partner, partnerAccountID: SyncFixtures.ownerAccount).toWire(partnerVoice)
        let partnerWireName = SyncRecordName.make(type: .voiceMemory, id: partnerVoice.id)
        XCTAssertNil(coordinator.arrival(of: partnerWire), "flag OFF must emit no arrival")
        XCTAssertNil(coordinator.fetched(partnerWire, recordName: partnerWireName, systemFields: nil))
        XCTAssertNil(local.record(for: partnerVoice.key))

        // Flag ON: sends own voice, receives partner voice, emits `.voiceMemory` arrival in V14-5a.
        flagEnabled = true
        coordinator.updateSharedKeys([photo.key, voice.key], wholeLibrary: true)
        coordinator.reconcile(localRecords: [photo, voice])
        XCTAssertEqual(coordinator.pending.pending(voice.key)?.operation, SyncPendingChange.Operation.save)
        let batch = coordinator.outgoingBatch(limit: 20)
        guard case .save(let sentRecord, let sentName, _, let sentChange)? = batch.first(where: { item in
            if case .save(_, _, _, let change) = item { return change.key == voice.key }
            return false
        }) else {
            return XCTFail("Expected outgoing save for \(voice.key)")
        }
        coordinator.didSave(sentChange, serverRecord: sentRecord, recordName: sentName, systemFields: nil)
        XCTAssertTrue(coordinator.isInZone(voice.key))

        XCTAssertEqual(
            coordinator.arrival(of: partnerWire),
            SyncArrival(kind: .voiceMemory, recordID: partnerVoice.id, memoryID: nil, text: "Partner words")
        )
        _ = coordinator.fetched(partnerWire, recordName: partnerWireName, systemFields: nil)
        XCTAssertEqual(local.record(for: partnerVoice.key)?["transcript"], SyncValue.string("Partner words"))

        // Toggling flag ON -> OFF must emit zero deletions even when base exists.
        flagEnabled = false
        coordinator.reconcile(localRecords: [photo])
        coordinator.updateSharedKeys([photo.key])
        XCTAssertNil(coordinator.pending.pending(voice.key), "turning flag off must never delete server voice records")
        coordinator.fetchedDeletion(type: .voiceMemory, recordName: partnerWireName)
        XCTAssertNotNil(local.record(for: partnerVoice.key), "flag off must ignore remote deletions")

        // Concurrent transcript edit merges latestWins with zero MemoryRevision and preserves immutable audio.
        let base = voice
        var editedLocal = base
        editedLocal["transcript"] = .string("Edited on Mac")
        editedLocal["updatedAt"] = .date(SyncFixtures.at(200))
        editedLocal["audioSHA256"] = .string(String(repeating: "f", count: 64))
        var editedServer = base
        editedServer["transcript"] = .string("Edited on iPhone")
        editedServer["updatedAt"] = .date(SyncFixtures.at(150))
        let merged = SyncMerger.merge(base: base, local: editedLocal, server: editedServer)
        XCTAssertEqual(merged.merged["transcript"], .string("Edited on Mac"))
        XCTAssertEqual(merged.merged["audioSHA256"], .string(sampleSHA), "immutable fields must keep server value")
        XCTAssertEqual(merged.merged["audio"], base["audio"])
        XCTAssertTrue(merged.keptRevisions.isEmpty, "VoiceMemory transcript has text: false and must not create MemoryRevision")
    }

    // MARK: - 6. PhoneWriteRule & PhoneSyncWriter gating

    func testPhoneWriteRuleAndWriterGateVoiceMemoryInSharedAndOwn() throws {
        let folder = try validatedTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let myPhoto = makePhoto("m-mine", trip: "t-shared", owner: me)
        let privatePhoto = makePhoto("m-private", trip: "t-private", owner: me)
        let partnerPhoto = makePhoto("m-partner", trip: "t-shared", owner: partner)

        let voiceOnShared = makeVoice(id: "v-shared", mediaID: "m-mine", author: me)
        let voiceOnPrivate = makeVoice(id: "v-private", mediaID: "m-private", author: me)
        let myVoiceOnPartner = makeVoice(id: "v-my-on-partner", mediaID: "m-partner", author: me)
        let partnerVoice = makeVoice(id: "v-partner", mediaID: "m-mine", author: partner)

        let all = [myPhoto, privatePhoto, partnerPhoto, voiceOnShared, voiceOnPrivate, myVoiceOnPartner, partnerVoice]
        var byKey: [SyncRecordKey: SyncRecord] = [:]
        for record in all { byKey[record.key] = record }

        // `.shared` phone writer
        let sharedState = try SyncStateStore(folder: folder.appendingPathComponent("shared"))
        let sharedTrip = SyncFixtures.trip("t-shared")
        sharedState.setBase(sharedTrip, recordName: SyncRecordName.make(type: .trip, id: sharedTrip.id), systemFields: nil)
        sharedState.setBase(myPhoto, recordName: SyncRecordName.make(type: .mediaItem, id: myPhoto.id), systemFields: nil)
        sharedState.setBase(partnerPhoto, recordName: SyncRecordName.make(type: .mediaItem, id: partnerPhoto.id), systemFields: nil)
        let sharedLocal = InMemorySyncLocalStore(all)
        let sharedCoord = SyncCoordinator(
            accounts: accounts,
            state: sharedState,
            database: .privateDatabase,
            space: .shared,
            local: sharedLocal
        )
        var voiceEnabled = false
        let sharedWriter = PhoneSyncWriter(
            coordinator: sharedCoord,
            zone: .shared,
            coupleRitualsEnabled: { false },
            voiceMemoriesEnabled: { voiceEnabled }
        )

        // Flag OFF: zero sends, zero catch-up, zero deletions.
        XCTAssertFalse(sharedWriter.rule.maySend(voiceOnShared, in: sharedCoord))
        sharedWriter.catchUp(localRecords: all)
        XCTAssertNil(sharedCoord.pending.pending(voiceOnShared.key))
        sharedState.setBase(voiceOnShared, recordName: SyncRecordName.make(type: .voiceMemory, id: voiceOnShared.id), systemFields: nil)
        XCTAssertTrue(sharedWriter.rule.deletionsToSend([voiceOnShared.key], in: sharedCoord).isEmpty)
        sharedState.removeBase(voiceOnShared.key)

        // Flag ON: allows own voice on shared photos (mine or partner's), blocks private photo & partner's voice.
        voiceEnabled = true
        XCTAssertTrue(sharedWriter.rule.maySend(voiceOnShared, in: sharedCoord))
        XCTAssertTrue(sharedWriter.rule.maySend(myVoiceOnPartner, in: sharedCoord))
        XCTAssertFalse(sharedWriter.rule.maySend(voiceOnPrivate, in: sharedCoord), "unshared photo voice blocked in .shared")
        XCTAssertFalse(sharedWriter.rule.maySend(partnerVoice, in: sharedCoord), "partner's voice is read-only")

        // `.own` phone writer: allows my voice on my photo, blocks my voice on partner's photo.
        let ownState = try SyncStateStore(folder: folder.appendingPathComponent("own"))
        let ownCoord = SyncCoordinator(
            accounts: accounts,
            state: ownState,
            database: .privateDatabase,
            space: .own,
            local: InMemorySyncLocalStore(all)
        )
        let ownWriter = PhoneSyncWriter(
            coordinator: ownCoord,
            zone: .own(belongs: { record in
                OwnZoneScope(accounts: self.accounts, voiceMemoriesEnabled: voiceEnabled)
                    .verdict(for: record, lookup: { byKey[$0] }) == .belongs
            }),
            coupleRitualsEnabled: { false },
            voiceMemoriesEnabled: { voiceEnabled }
        )
        XCTAssertTrue(ownWriter.rule.maySend(voiceOnShared, in: ownCoord))
        XCTAssertTrue(ownWriter.rule.maySend(voiceOnPrivate, in: ownCoord))
        XCTAssertFalse(ownWriter.rule.maySend(myVoiceOnPartner, in: ownCoord), "my voice on partner's photo must never go to .own")
        XCTAssertFalse(ownWriter.rule.maySend(partnerVoice, in: ownCoord))
    }

    // MARK: - 7. Partner arrival notifications for VoiceMemory

    func testVoiceMemoryArrivalEmitsForPartnerOnlyAndRespectsFlag() throws {
        let folder = try validatedTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let state = try SyncStateStore(folder: folder.appendingPathComponent("arrivals"))
        let coord = SyncCoordinator(
            accounts: accounts,
            state: state,
            database: .sharedDatabase,
            space: .shared,
            local: InMemorySyncLocalStore([])
        )
        var voiceEnabled = false
        coord.voiceMemoriesEnabled = { voiceEnabled }

        let partnerSpeech = makeVoice(id: "v-arr-speech", mediaID: "m-1", author: partner, transcript: "  Ocean breeze  ")
        let partnerAmbient = makeVoice(id: "v-arr-ambient", mediaID: "m-1", author: partner, transcript: nil)
        let ownVoice = makeVoice(id: "v-arr-own", mediaID: "m-1", author: me, transcript: "My own voice")

        // Flag OFF -> nil
        XCTAssertNil(coord.arrival(of: partnerSpeech))
        XCTAssertNil(coord.arrival(of: partnerAmbient))

        // Flag ON -> partner speech and partner ambient emit `.voiceMemory`; own returns nil.
        voiceEnabled = true
        let speech = try XCTUnwrap(coord.arrival(of: partnerSpeech))
        XCTAssertEqual(speech.kind, .voiceMemory)
        XCTAssertEqual(speech.recordID, "v-arr-speech")
        XCTAssertEqual(speech.text, "Ocean breeze")
        XCTAssertFalse(speech.isDaily)

        let ambient = try XCTUnwrap(coord.arrival(of: partnerAmbient))
        XCTAssertEqual(ambient.kind, .voiceMemory)
        XCTAssertEqual(ambient.recordID, "v-arr-ambient")
        XCTAssertEqual(ambient.text, "")

        XCTAssertNil(coord.arrival(of: ownVoice), "own voice must never trigger a partner arrival")

        // Already-known record must not re-announce on edits.
        state.setBase(partnerSpeech, recordName: SyncRecordName.make(type: .voiceMemory, id: partnerSpeech.id), systemFields: nil)
        XCTAssertNil(coord.arrival(of: partnerSpeech), "edited/already-known voice must not announce again")
    }

    // MARK: - 8. Partner restore catch-up includes VoiceMemory so deleted voice does not resurrect

    func testPartnerRestoreCatchUpDeletesVoiceMemoryWithoutResurrecting() throws {
        let root = try validatedTempFolder()
        defer { try? FileManager.default.removeItem(at: root) }

        let partnerAccounts = SyncAccountMap(
            currentAccountID: SyncFixtures.partnerAccount,
            partnerAccountID: SyncFixtures.ownerAccount
        )
        let accountFolder = SyncStateStore.accountFolder(root: root, accountID: SyncFixtures.partnerAccount)
        try SyncStateStore(folder: accountFolder).saveSettings(SyncStateStore.Settings(
            scope: .selectedTrips(["t1"]),
            partnerAccountID: SyncFixtures.ownerAccount,
            role: .participant,
            zoneOwnerName: SyncFixtures.ownerAccount
        ))
        let engineFolder = SyncStateStore.engineFolder(accountFolder: accountFolder, role: .participant)
        let initialState = try SyncStateStore(folder: engineFolder)
        try initialState.saveEngineState(Data("pre-restore".utf8), for: .sharedDatabase)
        try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: SyncFixtures.at(200))

        let state = try SyncStateStore(folder: engineFolder)
        XCTAssertTrue(state.isCatchingUpAfterRestore)

        let trip = SyncFixtures.trip("t1")
        let ownerPhoto = makePhoto("m1", trip: "t1", owner: SyncFixtures.ownerAccount)
        let partnerVoice = makeVoice(id: "v-partner-deleted", mediaID: "m1", author: me, transcript: "Before restore", at: 100)
        let backupRecords = [trip, ownerPhoto, partnerVoice]

        let local = InMemorySyncLocalStore(backupRecords)
        let coordinator = SyncCoordinator(
            accounts: partnerAccounts,
            state: state,
            database: .sharedDatabase,
            space: .shared,
            local: local
        )
        coordinator.voiceMemoriesEnabled = { true }

        // First catch-up pass records the partner's restored share (via partnersShareInTheBackup).
        coordinator.updateSharedKeys([])
        coordinator.reconcile(localRecords: backupRecords)

        // Partner deletes their restored voice memory before the zone sends it down.
        _ = local.applyDeletion(partnerVoice.key)
        XCTAssertNil(local.record(for: partnerVoice.key))

        // Server delivers the old copy during catch-up: goneSinceRestore must recognize it and NOT resurrect it.
        let wireVoice = partnerAccounts.toWire(partnerVoice)
        let wireName = SyncRecordName.make(type: .voiceMemory, id: partnerVoice.id)
        _ = coordinator.fetched(wireVoice, recordName: wireName, systemFields: nil)
        XCTAssertNil(local.record(for: partnerVoice.key), "voice memory deleted during partner restore catch-up must not resurrect")
    }
}
