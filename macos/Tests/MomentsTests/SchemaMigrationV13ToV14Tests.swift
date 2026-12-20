import Foundation
import MomentsCore
import SQLite3
import SwiftData
import XCTest
@testable import Moments

/// Verifies the lightweight `SchemaV13 -> SchemaV14` migration (plus chained
/// `V12 -> V13 -> V14` and `V11 -> V12 -> V13 -> V14` paths) adding standalone
/// `VoiceMemory` with `#Index` on `id` and `mediaID`, and verifies Mac
/// `LibraryBackup` daily / before-upgrade backup and restore of
/// `VoiceMemories/Own/` while strictly excluding `VoiceMemories/Cache/`.
/// Temp folders and synthetic data only.
@MainActor
final class SchemaMigrationV13ToV14Tests: XCTestCase {
    private var folder: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUpWithError() throws {
        let tempRoot = FileManager.default.temporaryDirectory.standardizedFileURL
        folder = tempRoot
            .appending(path: "moments-v13-v14-\(UUID().uuidString)", directoryHint: .isDirectory)
            .standardizedFileURL
        guard folder.path.hasPrefix(tempRoot.path) else {
            throw NSError(
                domain: "SchemaMigrationV13ToV14Tests",
                code: 99,
                userInfo: [NSLocalizedDescriptionKey: "Test folder must live under temporaryDirectory"]
            )
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        suiteName = "moments-v13-v14-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDownWithError() throws {
        defaults?.removePersistentDomain(forName: suiteName)
        if let folder {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private var storeURL: URL { folder.appending(path: "Moments.store") }

    private static let expectedVoiceIndexes: [String: [String]] = [
        "ZVOICEMEMORY": ["ZID", "ZMEDIAID"]
    ]

    private static let expectedRitualIndexes: [String: [String]] = [
        "ZMEMORYSTAMP": ["ZID", "ZMEMORYID"],
        "ZMILESTONEDATE": ["ZID", "ZKINDRAW", "ZDAYKEY"],
        "ZTIMECAPSULE": ["ZID", "ZUNLOCKDAYKEY", "ZMEDIAID"],
        "ZWISHLISTPLACE": ["ZID", "ZVISITEDAT"]
    ]

    private static let expectedV11Indexes: [String: [String]] = [
        "ZMEDIAITEM": ["ZID", "ZDELETEDAT", "ZTRIPID", "ZLOCALDAYKEY"],
        "ZMEMORY": ["ZID", "ZMEDIAID"],
        "ZMEMORYREVISION": ["ZID"],
        "ZPLACE": ["ZID"],
        "ZPLACEOVERRIDE": ["ZID", "ZMEDIAID"],
        "ZTRIP": ["ZID"],
        "ZTAG": ["ZID"],
        "ZMEDIATAG": ["ZID", "ZMEDIAID"],
        "ZFAVORITE": ["ZID", "ZMEDIAID"],
        "ZUSERGROUP": ["ZID", "ZKINDRAW"],
        "ZUSERGROUPITEM": ["ZID", "ZGROUPID", "ZMEDIAID"],
        "ZFACEOBSERVATION": ["ZID", "ZMEDIAID", "ZPERSONID"]
    ]

    func testSchemaV14EntityCountAndMigrationPlan() {
        XCTAssertEqual(SchemaV13.models.count, 28)
        XCTAssertEqual(SchemaV14.models.count, 29)
        XCTAssertEqual(MomentsMigrationPlan.schemas.last?.versionIdentifier, Schema.Version(14, 0, 0))
        XCTAssertEqual(LibraryBackup.currentSchemaVersion, "14.0.0")
    }

    func testSchemaV13StoreMigratesToV14PreservingAllDataAndAddingVoiceMemory() throws {
        let createdDate = Date(timeIntervalSince1970: 1_700_200_000)

        // 1. Seed a real on-disk V13 store across all 28 V13 entities.
        do {
            let v13 = try MomentsPersistence.makeV13Container(url: storeURL)
            let context = v13.mainContext

            let place = Place(id: "v13-place", name: "Synthetic Bay", latitude: 0.07, longitude: 0.08)
            let trip = Trip(id: "v13-trip", name: "Synthetic V13 Trip")
            let item = MediaItem(
                id: "v13-photo-1",
                captureDate: createdDate,
                title: "Synthetic V13 Photo",
                tripID: "v13-trip",
                place: place,
                trip: trip,
                localDayKey: "2026-12-17",
                dailySourceJSON: "{\"schemaVersion\":1}"
            )
            let memory = Memory(
                id: "v13-memory-1",
                text: "Synthetic V13 memory",
                mediaItem: item,
                sealedUntilBothWritten: true
            )
            let revision = MemoryRevision(id: "v13-rev-1", text: "Draft v13", baseRevision: 1, memory: memory)
            let override = PlaceOverride(mediaID: "v13-photo-1", nameOverride: "Synthetic Bay Pier", mediaItem: item)
            let tag = Tag(id: "v13-tag-1", displayName: "Synthetic Tag")
            let mediaTag = MediaTag(id: "v13-photo-1:v13-tag-1", mediaItem: item, tag: tag)
            let favorite = Favorite(isFavorite: true, mediaItem: item)
            let group = UserGroup(id: "v13-group-1", name: "Synthetic Chapter", kind: .chapter)
            let groupItem = UserGroupItem(id: "v13-group-item-1", groupID: "v13-group-1", mediaID: "v13-photo-1")
            let person = Person(id: "v13-person-1", name: "Synthetic Person")
            let face = FaceObservation(
                id: "v13-face-1",
                mediaID: "v13-photo-1",
                rect: (0.1, 0.2, 0.3, 0.3),
                embedding: Data([1, 2, 3, 4]),
                cropData: Data([5, 6]),
                quality: 0.93,
                personID: "v13-person-1",
                confirmed: true
            )
            let scan = FaceScanRecord(id: "v13-photo-1")
            let photoNote = PhotoNote(id: "v13-photo-note-1", mediaID: "v13-photo-1", text: "Synthetic photo note")
            let placeNote = PlaceNote(id: "v13-place-note-1", placeName: "Synthetic Bay", text: "Evening breeze")
            let collectionMemory = CollectionMemory(id: "v13-col-mem-1", scope: .trip, scopeKey: "v13-trip", text: "Synthetic trip memory")
            let importSource = ImportSource(id: "v13-source-1", kind: .folder, name: "Synthetic Folder")
            let decision = LocalDecision(key: "synthetic.v13.decision", value: Data([14]))
            let comment = Comment(id: "v13-comment-1", memoryID: "v13-memory-1", text: "Synthetic comment")
            let circle = DailyCircle(id: "v13-circle-1", zoneName: "moments-circle-v13-circle-1", name: "Synthetic Circle")
            let moment = DailyMoment(id: "v13-moment-1", circleID: "v13-circle-1", createdAt: createdDate, updatedAt: createdDate, remarkText: "Synthetic daily")
            let reply = DailyReply(id: "v13-reply-1", dailyMomentID: "v13-moment-1", text: "Synthetic reply", createdAt: createdDate, updatedAt: createdDate)
            let reaction = DailyReaction(dailyMomentID: "v13-moment-1", accountID: "acct-friend", isLiked: true, changedAt: createdDate)
            let stamp = MemoryStamp(memoryID: "v13-memory-1", accountID: "acct-partner", stampKindRaw: MemoryStampKind.love.rawValue, changedAt: createdDate)
            let milestone = MilestoneDate(id: MilestoneDate.togetherStartID, title: "Together since", kind: .togetherStart, dayKey: "2024-06-01", createdAt: createdDate, updatedAt: createdDate)
            let capsule = TimeCapsule(id: "v13-capsule-1", mediaID: "v13-photo-1", text: "Synthetic capsule", unlockDayKey: "2027-12-17", sealedAt: createdDate, createdAt: createdDate, updatedAt: createdDate)
            let wishlist = WishlistPlace(id: "v13-wish-1", displayName: "Synthetic Cove Town", proposedByAccountID: "acct-partner", reason: "For the quiet coast", createdAt: createdDate, updatedAt: createdDate)

            context.insert(place)
            context.insert(trip)
            context.insert(item)
            context.insert(memory)
            context.insert(revision)
            context.insert(override)
            context.insert(tag)
            context.insert(mediaTag)
            context.insert(favorite)
            context.insert(group)
            context.insert(groupItem)
            context.insert(person)
            context.insert(face)
            context.insert(scan)
            context.insert(photoNote)
            context.insert(placeNote)
            context.insert(collectionMemory)
            context.insert(importSource)
            context.insert(decision)
            context.insert(comment)
            context.insert(circle)
            context.insert(moment)
            context.insert(reply)
            context.insert(reaction)
            context.insert(stamp)
            context.insert(milestone)
            context.insert(capsule)
            context.insert(wishlist)
            try context.save()
        }

        // Confirm V13 SQLite has no ZVOICEMEMORY table yet.
        let tablesBefore = try Self.tableNames(in: storeURL)
        XCTAssertFalse(tablesBefore.contains("ZVOICEMEMORY"), "V13 store must not contain ZVOICEMEMORY")

        let syntheticAudio = Data(repeating: 0x5A, count: 1_234)
        let sha256 = VoiceMemoryRules.sha256Hex(of: syntheticAudio)
        let bins = WaveformBins.normalize(samples: [0.1, 0.4, 0.8, 1.0, 0.3])

        // 2. Open with live V14 container + MomentsMigrationPlan.
        do {
            let v14 = try MomentsPersistence.makeContainer(url: storeURL)
            let context = v14.mainContext

            // Every V13 record, relationship, and optional field remains intact.
            let items = try context.fetch(FetchDescriptor<MediaItem>())
            XCTAssertEqual(items.map(\.id), ["v13-photo-1"])
            let migratedItem = try XCTUnwrap(items.first)
            XCTAssertEqual(migratedItem.title, "Synthetic V13 Photo")
            XCTAssertEqual(migratedItem.dailySourceJSON, "{\"schemaVersion\":1}")
            XCTAssertEqual(migratedItem.place?.id, "v13-place")
            XCTAssertEqual(migratedItem.trip?.id, "v13-trip")
            let migratedMemory = try XCTUnwrap(migratedItem.memories.first)
            XCTAssertEqual(migratedMemory.text, "Synthetic V13 memory")
            XCTAssertEqual(migratedMemory.sealedUntilBothWritten, true)
            XCTAssertTrue(migratedMemory.isSealedUntilBothWritten)
            XCTAssertEqual(migratedMemory.revisions.map(\.text), ["Draft v13"])
            XCTAssertEqual(migratedItem.tags.map(\.displayName), ["Synthetic Tag"])
            XCTAssertTrue(migratedItem.isFavorite)
            XCTAssertEqual(migratedItem.placeOverrideName, "Synthetic Bay Pier")

            XCTAssertEqual(try context.fetch(FetchDescriptor<UserGroup>()).map(\.id), ["v13-group-1"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<UserGroupItem>()).map(\.id), ["v13-group-item-1"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<Person>()).map(\.name), ["Synthetic Person"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<FaceObservation>()).map(\.personID), ["v13-person-1"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<FaceScanRecord>()).map(\.id), ["v13-photo-1"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<PhotoNote>()).map(\.text), ["Synthetic photo note"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<PlaceNote>()).map(\.placeName), ["Synthetic Bay"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<CollectionMemory>()).map(\.text), ["Synthetic trip memory"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<ImportSource>()).map(\.name), ["Synthetic Folder"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<LocalDecision>()).map(\.key), ["synthetic.v13.decision"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<Comment>()).map(\.text), ["Synthetic comment"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<DailyCircle>()).map(\.id), ["v13-circle-1"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<DailyMoment>()).map(\.remarkText), ["Synthetic daily"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<DailyReply>()).map(\.text), ["Synthetic reply"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<DailyReaction>()).map(\.id), ["v13-moment-1:acct-friend"])
            XCTAssertEqual(try MemoryStamp.lookup(memoryID: "v13-memory-1", accountID: "acct-partner", in: context)?.stampKind, .love)
            XCTAssertEqual(try context.fetch(FetchDescriptor<MilestoneDate>()).map(\.id), [MilestoneDate.togetherStartID])
            XCTAssertEqual(try context.fetch(FetchDescriptor<TimeCapsule>()).map(\.id), ["v13-capsule-1"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<WishlistPlace>()).map(\.displayName), ["Synthetic Cove Town"])

            // VoiceMemory table starts empty and accepts inserts.
            XCTAssertTrue(try context.fetch(FetchDescriptor<VoiceMemory>()).isEmpty)

            let voice = VoiceMemory(
                id: "v14-voice-1",
                mediaID: "v13-photo-1",
                authorAccountID: MomentsAccount.localID,
                durationSeconds: 18.5,
                codecRaw: VoiceMemoryRules.defaultCodecRaw,
                byteCount: syntheticAudio.count,
                audioSHA256: sha256,
                waveformBins: bins,
                transcript: "Waves by the pier at dusk",
                transcriptLocale: "en-US",
                transcriptStatusRaw: VoiceTranscriptState.ready.rawValue,
                createdAt: createdDate,
                updatedAt: createdDate
            )
            context.insert(voice)
            try context.save()
        }

        // 3. Reopen V14 store and exercise readback, update, and delete on VoiceMemory.
        do {
            let reopened = try MomentsPersistence.makeContainer(url: storeURL)
            let context = reopened.mainContext

            let targetMediaID = "v13-photo-1"
            let fetched = try context.fetch(
                FetchDescriptor<VoiceMemory>(predicate: #Predicate { $0.mediaID == targetMediaID })
            )
            XCTAssertEqual(fetched.count, 1)
            let voice = try XCTUnwrap(fetched.first)
            XCTAssertEqual(voice.id, "v14-voice-1")
            XCTAssertEqual(voice.mediaID, "v13-photo-1")
            XCTAssertEqual(voice.authorAccountID, MomentsAccount.localID)
            XCTAssertEqual(voice.durationSeconds, 18.5, accuracy: 0.001)
            XCTAssertEqual(voice.codecRaw, VoiceMemoryRules.defaultCodecRaw)
            XCTAssertEqual(voice.byteCount, syntheticAudio.count)
            XCTAssertEqual(voice.audioSHA256, sha256)
            XCTAssertEqual(voice.waveformBins, bins)
            XCTAssertEqual(voice.waveformBins.count, WaveformBins.binCount)
            XCTAssertEqual(voice.transcript, "Waves by the pier at dusk")
            XCTAssertEqual(voice.transcriptLocale, "en-US")
            XCTAssertEqual(voice.transcriptStatus, .ready)

            voice.transcript = "Edited waves note"
            voice.transcriptStatus = .edited
            try context.save()

            let updated = try XCTUnwrap(try context.fetch(FetchDescriptor<VoiceMemory>()).first)
            XCTAssertEqual(updated.transcript, "Edited waves note")
            XCTAssertEqual(updated.transcriptStatusRaw, VoiceTranscriptState.edited.rawValue)

            context.delete(updated)
            try context.save()
            XCTAssertTrue(try context.fetch(FetchDescriptor<VoiceMemory>()).isEmpty)
        }

        // 4. Verify sqlite_master has ZVOICEMEMORY, its indexes, and all V13/V11 indexes.
        try assertVoiceTableAndPriorIndexes(in: storeURL, contextLabel: "V13 -> V14")
    }

    func testChainedV12ThroughV13ToV14MigrationSucceeds() throws {
        let createdDate = Date(timeIntervalSince1970: 1_700_210_000)

        do {
            let v12 = try MomentsPersistence.makeV12Container(url: storeURL)
            let context = v12.mainContext
            let place = SchemaV11.Place(id: "v12-chain-place", name: "Synthetic V12 Cove")
            let trip = SchemaV11.Trip(id: "v12-chain-trip", name: "Chained V12 Trip")
            let item = SchemaV11.MediaItem(
                id: "v12-chain-photo",
                captureDate: createdDate,
                title: "Chained V12 Photo",
                tripID: "v12-chain-trip",
                place: place,
                trip: trip
            )
            let memory = SchemaV11.Memory(id: "v12-chain-memory", text: "Chained V12 memory", mediaItem: item)
            let circle = DailyCircle(id: "v12-chain-circle", zoneName: "moments-circle-v12-chain", name: "Circle")
            let moment = DailyMoment(id: "v12-chain-moment", circleID: "v12-chain-circle", createdAt: createdDate, updatedAt: createdDate, remarkText: "Daily V12")
            context.insert(place)
            context.insert(trip)
            context.insert(item)
            context.insert(memory)
            context.insert(circle)
            context.insert(moment)
            try context.save()
        }

        XCTAssertFalse(try Self.tableNames(in: storeURL).contains("ZVOICEMEMORY"))

        do {
            let v14 = try MomentsPersistence.makeContainer(url: storeURL)
            let context = v14.mainContext

            let item = try XCTUnwrap(try context.fetch(FetchDescriptor<MediaItem>()).first)
            XCTAssertEqual(item.id, "v12-chain-photo")
            XCTAssertEqual(item.place?.id, "v12-chain-place")
            XCTAssertEqual(item.trip?.id, "v12-chain-trip")
            XCTAssertNil(item.dailySourceJSON)
            let memory = try XCTUnwrap(item.memories.first)
            XCTAssertEqual(memory.id, "v12-chain-memory")
            XCTAssertNil(memory.sealedUntilBothWritten)
            XCTAssertEqual(try context.fetch(FetchDescriptor<DailyMoment>()).map(\.remarkText), ["Daily V12"])

            let audio = Data([0x11, 0x22, 0x33])
            context.insert(VoiceMemory(
                id: "v12-chain-voice",
                mediaID: "v12-chain-photo",
                durationSeconds: 4.2,
                byteCount: audio.count,
                audioSHA256: VoiceMemoryRules.sha256Hex(of: audio)
            ))
            try context.save()
            XCTAssertEqual(try context.fetch(FetchDescriptor<VoiceMemory>()).map(\.id), ["v12-chain-voice"])
        }

        try assertVoiceTableAndPriorIndexes(in: storeURL, contextLabel: "V12 -> V13 -> V14")
    }

    func testChainedV11ThroughV12AndV13ToV14MigrationSucceeds() throws {
        do {
            let v11 = try MomentsPersistence.makeV11Container(url: storeURL)
            let context = v11.mainContext
            let trip = SchemaV11.Trip(id: "v11-chain-trip", name: "Chained V11 Trip")
            let item = SchemaV11.MediaItem(id: "v11-chain-photo", title: "Chained V11 Photo", trip: trip)
            let memory = SchemaV11.Memory(id: "v11-chain-memory", text: "Chained V11 memory", mediaItem: item)
            context.insert(trip)
            context.insert(item)
            context.insert(memory)
            context.insert(Comment(id: "v11-chain-comment", memoryID: "v11-chain-memory", text: "Chained comment"))
            try context.save()
        }

        XCTAssertFalse(try Self.tableNames(in: storeURL).contains("ZVOICEMEMORY"))

        do {
            let v14 = try MomentsPersistence.makeContainer(url: storeURL)
            let context = v14.mainContext

            let item = try XCTUnwrap(try context.fetch(FetchDescriptor<MediaItem>()).first)
            XCTAssertEqual(item.id, "v11-chain-photo")
            XCTAssertEqual(item.trip?.id, "v11-chain-trip")
            XCTAssertNil(item.dailySourceJSON)
            let memory = try XCTUnwrap(item.memories.first)
            XCTAssertEqual(memory.id, "v11-chain-memory")
            XCTAssertNil(memory.sealedUntilBothWritten)
            XCTAssertEqual(try context.fetch(FetchDescriptor<Comment>()).map(\.id), ["v11-chain-comment"])

            let audio = Data([0x44, 0x55, 0x66])
            context.insert(VoiceMemory(
                id: "v11-chain-voice",
                mediaID: "v11-chain-photo",
                durationSeconds: 7.0,
                byteCount: audio.count,
                audioSHA256: VoiceMemoryRules.sha256Hex(of: audio),
                transcript: nil,
                transcriptStatusRaw: VoiceTranscriptState.ambient.rawValue
            ))
            try context.save()
            let saved = try XCTUnwrap(try context.fetch(FetchDescriptor<VoiceMemory>()).first)
            XCTAssertEqual(saved.id, "v11-chain-voice")
            XCTAssertEqual(saved.transcriptStatus, .ambient)
        }

        try assertVoiceTableAndPriorIndexes(in: storeURL, contextLabel: "V11 -> V12 -> V13 -> V14")
    }

    func testDailyAndBeforeUpgradeBackupsCloneOwnVoiceAudioAndExcludePartnerCache() throws {
        let now = Date(timeIntervalSince1970: 1_790_100_000)
        let libraryFolder = folder.appending(path: "library-main", directoryHint: .isDirectory)
        let outsideFolder = folder.appending(path: "outside-external", directoryHint: .isDirectory)
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: libraryFolder, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: outsideFolder, withIntermediateDirectories: true)

        let liveStoreURL = libraryFolder.appending(path: "Moments.store")
        let location = LibraryLocation(
            storeURL: liveStoreURL,
            correctionLogURL: libraryFolder.appending(path: "trip-corrections.jsonl")
        )

        // Seed a V14 store with a photo and own/partner VoiceMemory metadata rows.
        let ownBytesA = Data(repeating: 0x41, count: 128_000)
        let ownBytesB = Data(repeating: 0x42, count: 64_000)
        let totalOwnBytes = Int64(ownBytesA.count + ownBytesB.count)
        let partnerCacheBytes = Data(repeating: 0xCC, count: 2_200_000) // ~2.2 MB cache file
        let outsideLargeBytes = Data(repeating: 0xEE, count: 1_200_000) // ~1.2 MB external symlink target
        let ownFileNameA = VoiceCachePolicy.fileName(for: "voice-own-a")
        let ownFileNameB = VoiceCachePolicy.fileName(for: "voice-own-b")
        let partnerFileName = VoiceCachePolicy.fileName(for: "voice-partner-1")

        try placeDetachedStore(at: liveStoreURL) { context in
            context.insert(MediaItem(id: "photo-voice-1"))
            context.insert(VoiceMemory(
                id: "voice-own-a",
                mediaID: "photo-voice-1",
                authorAccountID: MomentsAccount.localID,
                durationSeconds: 6.0,
                byteCount: ownBytesA.count,
                audioSHA256: VoiceMemoryRules.sha256Hex(of: ownBytesA)
            ))
            context.insert(VoiceMemory(
                id: "voice-partner-1",
                mediaID: "photo-voice-1",
                authorAccountID: "acct-partner",
                durationSeconds: 9.0,
                byteCount: partnerCacheBytes.count,
                audioSHA256: VoiceMemoryRules.sha256Hex(of: partnerCacheBytes)
            ))
        }

        // Measure librarySize on the WAL-free detached store before adding VoiceMemories/
        // so the Own/ inclusion assertion is exact and immune to async `-wal` teardown.
        let baseLibrarySize = LibraryBackup.librarySize(location)

        let ownDir = libraryFolder
            .appending(path: VoiceCachePolicy.rootFolderName, directoryHint: .isDirectory)
            .appending(path: VoiceCachePolicy.ownFolderName, directoryHint: .isDirectory)
        let cacheDir = libraryFolder
            .appending(path: VoiceCachePolicy.rootFolderName, directoryHint: .isDirectory)
            .appending(path: VoiceCachePolicy.cacheFolderName, directoryHint: .isDirectory)
        try fileManager.createDirectory(at: ownDir, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        let ownURLA = ownDir.appending(path: ownFileNameA)
        let ownURLB = ownDir.appending(path: ownFileNameB)
        let hiddenTempURL = ownDir.appending(path: ".in-progress.tmp")
        let externalTargetURL = outsideFolder.appending(path: "external-secret.m4a")
        let childSymlinkURL = ownDir.appending(path: "symlinked-outside.m4a")
        let partnerCacheURL = cacheDir.appending(path: partnerFileName)
        try ownBytesA.write(to: ownURLA)
        try ownBytesB.write(to: ownURLB)
        try Data("temp".utf8).write(to: hiddenTempURL)
        try outsideLargeBytes.write(to: externalTargetURL)
        try fileManager.createSymbolicLink(at: childSymlinkURL, withDestinationURL: externalTargetURL)
        try partnerCacheBytes.write(to: partnerCacheURL)

        // Exact falsifiable librarySize check: counts Own/ (192 KB) to the byte,
        // excluding Cache/ (2.2 MB), dotfiles, and external symlink target (1.2 MB).
        let estimatedSize = LibraryBackup.librarySize(location)
        XCTAssertEqual(
            estimatedSize,
            baseLibrarySize + totalOwnBytes,
            "librarySize must equal store size + VoiceMemories/Own/ bytes (excluding Cache/ and symlinks)"
        )

        // 1. Daily backup clones Own/ and strictly excludes Cache/, dotfiles, and child symlinks.
        let dailyBackup = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults, now: now)
        let dailyOwn = LibraryBackup.ownVoiceMemoriesFolder(in: dailyBackup)
        let dailyCache = dailyBackup
            .appending(path: VoiceCachePolicy.rootFolderName, directoryHint: .isDirectory)
            .appending(path: VoiceCachePolicy.cacheFolderName, directoryHint: .isDirectory)
        XCTAssertEqual(try Data(contentsOf: dailyOwn.appending(path: ownFileNameA)), ownBytesA)
        XCTAssertEqual(try Data(contentsOf: dailyOwn.appending(path: ownFileNameB)), ownBytesB)
        XCTAssertFalse(fileManager.fileExists(atPath: dailyOwn.appending(path: ".in-progress.tmp").path))
        XCTAssertFalse(
            fileManager.fileExists(atPath: dailyOwn.appending(path: "symlinked-outside.m4a").path),
            "daily backup must skip symlinks placed inside VoiceMemories/Own/"
        )
        XCTAssertFalse(fileManager.fileExists(atPath: dailyCache.path), "daily backup must never include VoiceMemories/Cache/")

        // Remove the stray child symlink before testing valid restore flows below.
        try fileManager.removeItem(at: childSymlinkURL)

        // 2. Before-upgrade backup triggers via the default LibraryBackup.currentSchemaVersion ("14.0.0")
        //    when the library was last opened under "13.0.0", labels the manifest "13.0.0", and clones Own/.
        LibraryBackup.recordOpened(location: location, schemaVersion: "13.0.0")
        let upgradeBackup = try XCTUnwrap(
            LibraryBackup.backUpBeforeUpgradeIfNeeded(
                location: location,
                defaults: defaults,
                now: now.addingTimeInterval(60)
            ),
            "backUpBeforeUpgradeIfNeeded must trigger on default currentSchemaVersion (14.0.0)"
        )
        let upgradeManifest = try XCTUnwrap(LibraryBackup.readManifest(in: upgradeBackup))
        XCTAssertEqual(upgradeManifest.kind, .beforeUpgrade)
        XCTAssertEqual(upgradeManifest.schemaVersion, "13.0.0")
        let upgradeOwn = LibraryBackup.ownVoiceMemoriesFolder(in: upgradeBackup)
        let upgradeCache = upgradeBackup
            .appending(path: VoiceCachePolicy.rootFolderName, directoryHint: .isDirectory)
            .appending(path: VoiceCachePolicy.cacheFolderName, directoryHint: .isDirectory)
        XCTAssertEqual(try Data(contentsOf: upgradeOwn.appending(path: ownFileNameA)), ownBytesA)
        XCTAssertEqual(try Data(contentsOf: upgradeOwn.appending(path: ownFileNameB)), ownBytesB)
        XCTAssertFalse(fileManager.fileExists(atPath: upgradeCache.path), "beforeUpgrade backup must never include VoiceMemories/Cache/")

        // Recording opened at default currentSchemaVersion (14.0.0) suppresses a second upgrade backup.
        LibraryBackup.recordOpened(location: location)
        XCTAssertEqual(LibraryBackup.lastOpenedSchema(location), "14.0.0")
        XCTAssertNil(
            LibraryBackup.backUpBeforeUpgradeIfNeeded(
                location: location,
                defaults: defaults,
                now: now.addingTimeInterval(120)
            )
        )

        // 3. In-place atomic restore: deletes own A, corrupts own B, adds newer own C, keeps partner cache.
        let ownFileNameC = VoiceCachePolicy.fileName(for: "voice-own-c-newer")
        let ownBytesC = Data("synthetic-newer-own-recording-C".utf8)
        try fileManager.removeItem(at: ownURLA)
        try Data("corrupted".utf8).write(to: ownURLB)
        try ownBytesC.write(to: ownDir.appending(path: ownFileNameC))

        try LibraryBackup.scheduleRestore(from: dailyBackup, location: location)
        let notice = try XCTUnwrap(
            LibraryBackup.performPendingRestore(location: location, defaults: defaults, now: now.addingTimeInterval(600))
        )
        XCTAssertNil(notice.failure)
        XCTAssertEqual(try Data(contentsOf: ownURLA), ownBytesA, "deleted own voice recording must be restored")
        XCTAssertEqual(try Data(contentsOf: ownURLB), ownBytesB, "corrupted own voice recording must be restored from backup")
        XCTAssertEqual(try Data(contentsOf: ownDir.appending(path: ownFileNameC)), ownBytesC, "newer extra local own recording must not be deleted")
        XCTAssertEqual(try Data(contentsOf: partnerCacheURL), partnerCacheBytes, "existing local partner cache must stay untouched")
        let restoreLeftovers = try fileManager.contentsOfDirectory(atPath: libraryFolder.path).filter { $0.hasPrefix(".restore-") }
        XCTAssertEqual(restoreLeftovers, [])

        // 4. Restore onto a fresh Mac location restores Own/ and does NOT create Cache/.
        let freshRoot = folder.appending(path: "fresh-mac", directoryHint: .isDirectory)
        let freshLocation = LibraryLocation(
            storeURL: freshRoot.appending(path: "Library/Moments.store"),
            correctionLogURL: freshRoot.appending(path: "Library/trip-corrections.jsonl")
        )
        try LibraryBackup.scheduleRestore(from: dailyBackup, location: freshLocation)
        let freshNotice = try XCTUnwrap(
            LibraryBackup.performPendingRestore(location: freshLocation, defaults: defaults, now: now.addingTimeInterval(1_200))
        )
        XCTAssertNil(freshNotice.failure)
        XCTAssertEqual(try Data(contentsOf: freshLocation.ownVoiceMemoriesFolder.appending(path: ownFileNameA)), ownBytesA)
        XCTAssertEqual(try Data(contentsOf: freshLocation.ownVoiceMemoriesFolder.appending(path: ownFileNameB)), ownBytesB)
        let freshCache = freshLocation.folder
            .appending(path: VoiceCachePolicy.rootFolderName, directoryHint: .isDirectory)
            .appending(path: VoiceCachePolicy.cacheFolderName, directoryHint: .isDirectory)
        XCTAssertFalse(fileManager.fileExists(atPath: freshCache.path), "restoring onto a fresh Mac must not carry partner cache")
    }

    func testOwnVoiceBackupAndRestoreRefuseSymlinkEscapesOnSourceAndDestination() throws {
        let now = Date(timeIntervalSince1970: 1_790_200_000)
        let fileManager = FileManager.default
        let outside = folder.appending(path: "outside-sandbox", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: outside, withIntermediateDirectories: true)

        let victimOriginal = Data("outside-victim-do-not-overwrite".utf8)
        let secretOriginal = Data(repeating: 0x99, count: 512_000)
        let victimName = VoiceCachePolicy.fileName(for: "voice-victim")
        let victimURL = outside.appending(path: victimName)
        let secretURL = outside.appending(path: "secret.m4a")
        try victimOriginal.write(to: victimURL)
        try secretOriginal.write(to: secretURL)

        // Build a valid backup containing victimName and sub/victimName.
        let seedFolder = folder.appending(path: "seed-lib", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: seedFolder, withIntermediateDirectories: true)
        let seedLocation = LibraryLocation(
            storeURL: seedFolder.appending(path: "Moments.store"),
            correctionLogURL: seedFolder.appending(path: "trip-corrections.jsonl")
        )
        try seedStore(at: seedLocation.storeURL, itemIDs: ["backup-item"])
        let backupOwnBytes = Data("backup-voice-payload".utf8)
        try fileManager.createDirectory(at: seedLocation.ownVoiceMemoriesFolder.appending(path: "sub", directoryHint: .isDirectory), withIntermediateDirectories: true)
        try backupOwnBytes.write(to: seedLocation.ownVoiceMemoriesFolder.appending(path: victimName))
        try backupOwnBytes.write(to: seedLocation.ownVoiceMemoriesFolder.appending(path: "sub/\(victimName)"))
        let validBackup = try LibraryBackup.makeBackup(.daily, location: seedLocation, defaults: defaults, now: now)

        // 1. Fresh restore destination where VoiceMemories/Own is symlinked to `outside`:
        //    must fail cleanly, never create Moments.store, and never touch `outside`.
        do {
            let freshLib = folder.appending(path: "dest-own-symlink", directoryHint: .isDirectory)
            let freshVoiceParent = freshLib.appending(path: VoiceCachePolicy.rootFolderName, directoryHint: .isDirectory)
            try fileManager.createDirectory(at: freshVoiceParent, withIntermediateDirectories: true)
            try fileManager.createSymbolicLink(
                at: freshVoiceParent.appending(path: VoiceCachePolicy.ownFolderName),
                withDestinationURL: outside
            )
            let location = LibraryLocation(
                storeURL: freshLib.appending(path: "Moments.store"),
                correctionLogURL: freshLib.appending(path: "trip-corrections.jsonl")
            )
            try LibraryBackup.scheduleRestore(from: validBackup, location: location)
            let notice = try XCTUnwrap(LibraryBackup.performPendingRestore(location: location, defaults: defaults, now: now))
            XCTAssertNotNil(notice.failure, "restore must refuse symlinked VoiceMemories/Own destination")
            XCTAssertFalse(fileManager.fileExists(atPath: location.storeURL.path), "store must not be swapped in when Own destination is a symlink")
            XCTAssertEqual(try Data(contentsOf: victimURL), victimOriginal, "outside victim must never be overwritten")
        }

        // 2. Existing library where VoiceMemories itself is symlinked to `outside`:
        //    both librarySize, makeBackup, and restore must refuse/ignore it without touching `outside`.
        do {
            let liveLib = folder.appending(path: "dest-parent-symlink", directoryHint: .isDirectory)
            try fileManager.createDirectory(at: liveLib, withIntermediateDirectories: true)
            let location = LibraryLocation(
                storeURL: liveLib.appending(path: "Moments.store"),
                correctionLogURL: liveLib.appending(path: "trip-corrections.jsonl")
            )
            try placeDetachedStore(at: location.storeURL) { context in
                context.insert(MediaItem(id: "live-keep"))
            }
            let baseSize = LibraryBackup.librarySize(location)
            try fileManager.createSymbolicLink(
                at: liveLib.appending(path: VoiceCachePolicy.rootFolderName),
                withDestinationURL: outside
            )
            XCTAssertEqual(
                LibraryBackup.librarySize(location),
                baseSize,
                "librarySize must not follow a symlinked VoiceMemories folder"
            )
            XCTAssertThrowsError(try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults, now: now)) { error in
                guard case LibraryBackupError.copyFailed = error else {
                    return XCTFail("Expected LibraryBackupError.copyFailed, got \(error)")
                }
            }
            try LibraryBackup.scheduleRestore(from: validBackup, location: location)
            let notice = try XCTUnwrap(LibraryBackup.performPendingRestore(location: location, defaults: defaults, now: now))
            XCTAssertNotNil(notice.failure, "restore must refuse symlinked VoiceMemories parent")
            XCTAssertEqual(try storedMediaIDs(at: location.storeURL), ["live-keep"])
            XCTAssertEqual(try Data(contentsOf: victimURL), victimOriginal)
        }

        // 3. Existing library where Own/sub is a symlink to `outside`, or Own/<victimName> is a file/dangling symlink:
        for variant in ["subdir-symlink", "file-symlink", "dangling-file-symlink"] {
            let liveLib = folder.appending(path: "dest-\(variant)", directoryHint: .isDirectory)
            let location = LibraryLocation(
                storeURL: liveLib.appending(path: "Moments.store"),
                correctionLogURL: liveLib.appending(path: "trip-corrections.jsonl")
            )
            try fileManager.createDirectory(at: location.ownVoiceMemoriesFolder, withIntermediateDirectories: true)
            try seedStore(at: location.storeURL, itemIDs: ["live-keep-\(variant)"])
            switch variant {
            case "subdir-symlink":
                try fileManager.createSymbolicLink(
                    at: location.ownVoiceMemoriesFolder.appending(path: "sub"),
                    withDestinationURL: outside
                )
            case "file-symlink":
                try fileManager.createSymbolicLink(
                    at: location.ownVoiceMemoriesFolder.appending(path: victimName),
                    withDestinationURL: victimURL
                )
            default:
                try fileManager.createSymbolicLink(
                    at: location.ownVoiceMemoriesFolder.appending(path: victimName),
                    withDestinationURL: outside.appending(path: "dangling-target.m4a")
                )
            }
            try LibraryBackup.scheduleRestore(from: validBackup, location: location)
            let notice = try XCTUnwrap(LibraryBackup.performPendingRestore(location: location, defaults: defaults, now: now))
            XCTAssertNotNil(notice.failure, "restore must refuse \(variant) inside VoiceMemories/Own/")
            XCTAssertEqual(try storedMediaIDs(at: location.storeURL), ["live-keep-\(variant)"])
            XCTAssertEqual(try Data(contentsOf: victimURL), victimOriginal)
            XCTAssertFalse(fileManager.fileExists(atPath: outside.appending(path: "dangling-target.m4a").path))
        }

        // 4. Crafted backups with source symlinks (backup/VoiceMemories/Own -> outside, AND child symlink inside Own):
        for sourceCase in ["backup-own-dir-symlink", "backup-child-file-symlink"] {
            let craftedBackup = folder.appending(path: "crafted-\(sourceCase)", directoryHint: .isDirectory)
            try fileManager.copyItem(at: validBackup, to: craftedBackup)
            let craftedOwn = LibraryBackup.ownVoiceMemoriesFolder(in: craftedBackup)
            try fileManager.removeItem(at: craftedOwn)
            if sourceCase == "backup-own-dir-symlink" {
                try fileManager.createSymbolicLink(at: craftedOwn, withDestinationURL: outside)
            } else {
                try fileManager.createDirectory(at: craftedOwn, withIntermediateDirectories: true)
                try fileManager.createSymbolicLink(
                    at: craftedOwn.appending(path: "escape.m4a"),
                    withDestinationURL: secretURL
                )
            }

            let targetLib = folder.appending(path: "target-\(sourceCase)", directoryHint: .isDirectory)
            let location = LibraryLocation(
                storeURL: targetLib.appending(path: "Moments.store"),
                correctionLogURL: targetLib.appending(path: "trip-corrections.jsonl")
            )
            try fileManager.createDirectory(at: targetLib, withIntermediateDirectories: true)
            try seedStore(at: location.storeURL, itemIDs: ["live-untouched-\(sourceCase)"])

            try LibraryBackup.scheduleRestore(from: craftedBackup, location: location)
            let notice = try XCTUnwrap(LibraryBackup.performPendingRestore(location: location, defaults: defaults, now: now))
            XCTAssertNotNil(notice.failure, "restore must refuse \(sourceCase)")
            XCTAssertEqual(try storedMediaIDs(at: location.storeURL), ["live-untouched-\(sourceCase)"])
            XCTAssertFalse(fileManager.fileExists(atPath: location.ownVoiceMemoriesFolder.appending(path: "secret.m4a").path))
            XCTAssertFalse(fileManager.fileExists(atPath: location.ownVoiceMemoriesFolder.appending(path: "escape.m4a").path))
        }

        // 5. Direct cloneOwnVoiceMemories must refuse a destination escaping destinationRoot.
        let confinedRoot = folder.appending(path: "confined-root", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: confinedRoot, withIntermediateDirectories: true)
        XCTAssertThrowsError(
            try LibraryBackup.cloneOwnVoiceMemories(
                from: seedLocation.ownVoiceMemoriesFolder,
                sourceRoot: seedFolder,
                to: outside,
                destinationRoot: confinedRoot
            )
        ) { error in
            guard case LibraryBackupError.copyFailed = error else {
                return XCTFail("Expected LibraryBackupError.copyFailed, got \(error)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: victimURL), victimOriginal)
    }

    func testOwnVoiceRestoreFailureRollsBackStoreAndOwnAudioAtomically() throws {
        let now = Date(timeIntervalSince1970: 1_790_300_000)
        let fileManager = FileManager.default
        let liveFolder = folder.appending(path: "rollback-lib", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: liveFolder, withIntermediateDirectories: true)
        let location = LibraryLocation(
            storeURL: liveFolder.appending(path: "Moments.store"),
            correctionLogURL: liveFolder.appending(path: "trip-corrections.jsonl")
        )

        let fileA = VoiceCachePolicy.fileName(for: "voice-rollback-a")
        let fileB = VoiceCachePolicy.fileName(for: "voice-rollback-b")
        let backupBytesA = Data("backup-voice-A".utf8)
        let backupBytesB = Data("backup-voice-B".utf8)
        let liveBytesA = Data("live-voice-A-current".utf8)
        let liveBytesB = Data("live-voice-B-current".utf8)

        // 1. Seed backup state and take backup.
        try seedStore(at: location.storeURL, itemIDs: ["backup-photo"])
        try fileManager.createDirectory(at: location.ownVoiceMemoriesFolder, withIntermediateDirectories: true)
        try backupBytesA.write(to: location.ownVoiceMemoriesFolder.appending(path: fileA))
        try backupBytesB.write(to: location.ownVoiceMemoriesFolder.appending(path: fileB))
        let backup = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults, now: now)

        // 2. Advance live library (both store and Own/ audio) so rollback is observable.
        try seedStore(at: location.storeURL, itemIDs: ["backup-photo", "live-photo-newer"])
        try liveBytesA.write(to: location.ownVoiceMemoriesFolder.appending(path: fileA))
        try liveBytesB.write(to: location.ownVoiceMemoriesFolder.appending(path: fileB))

        // 3. Make one backed-up own voice file unreadable so staging fails mid-restore.
        let unreadableFile = LibraryBackup.ownVoiceMemoriesFolder(in: backup).appending(path: fileB)
        try fileManager.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadableFile.path)
        defer { try? fileManager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: unreadableFile.path) }
        XCTAssertFalse(
            fileManager.isReadableFile(atPath: unreadableFile.path),
            "needs a non-root user so chmod 000 blocks reading the backup file"
        )

        try LibraryBackup.scheduleRestore(from: backup, location: location)
        let notice = try XCTUnwrap(
            LibraryBackup.performPendingRestore(location: location, defaults: defaults, now: now.addingTimeInterval(600))
        )
        try fileManager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: unreadableFile.path)

        XCTAssertNotNil(notice.failure, "restore must report failure and never swallow own-voice errors")
        XCTAssertEqual(
            try storedMediaIDs(at: location.storeURL),
            ["backup-photo", "live-photo-newer"],
            "Moments.store must stay at its pre-restore state when own-voice restore fails"
        )
        XCTAssertEqual(
            try Data(contentsOf: location.ownVoiceMemoriesFolder.appending(path: fileA)),
            liveBytesA,
            "first own voice file must not be half-overwritten on restore failure"
        )
        XCTAssertEqual(
            try Data(contentsOf: location.ownVoiceMemoriesFolder.appending(path: fileB)),
            liveBytesB,
            "second own voice file must stay untouched on restore failure"
        )
        let leftovers = try fileManager.contentsOfDirectory(atPath: liveFolder.path).filter { $0.hasPrefix(".restore-") }
        XCTAssertEqual(leftovers, [], "failed restore must leave no .restore-* staging or aside directories")
        let ownHidden = try fileManager.contentsOfDirectory(atPath: location.ownVoiceMemoriesFolder.path).filter { $0.hasPrefix(".") }
        XCTAssertEqual(ownHidden, [], "failed restore must leave no stray hidden temp files in Own/")
    }

    func testCleanUpLeftoversRollsBackInterruptedOwnVoiceRestorePreservingCache() throws {
        let fileManager = FileManager.default
        let liveFolder = folder.appending(path: "crash-recovery-lib", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: liveFolder, withIntermediateDirectories: true)
        let location = LibraryLocation(
            storeURL: liveFolder.appending(path: "Moments.store"),
            correctionLogURL: liveFolder.appending(path: "trip-corrections.jsonl")
        )
        let ownFile = VoiceCachePolicy.fileName(for: "voice-crash-own")
        let partnerFile = VoiceCachePolicy.fileName(for: "voice-crash-partner")
        let oldOwnBytes = Data("old-own-audio-before-crash".utf8)
        let partialBackupOwnBytes = Data("partial-backup-own-audio".utf8)
        let partnerCacheBytes = Data("partner-cache-must-survive".utf8)

        try seedStore(at: location.storeURL, itemIDs: ["old-photo-before-crash"])
        let cacheDir = location.voiceMemoriesFolder.appending(path: VoiceCachePolicy.cacheFolderName, directoryHint: .isDirectory)
        try fileManager.createDirectory(at: location.ownVoiceMemoriesFolder, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try oldOwnBytes.write(to: location.ownVoiceMemoriesFolder.appending(path: ownFile))
        try partnerCacheBytes.write(to: cacheDir.appending(path: partnerFile))

        // Simulate a crash after Moments.store + VoiceMemories/Own moved to .restore-old-*
        // and backup's VoiceMemories/Own moved in, but before backup's Moments.store moved in.
        let aside = liveFolder.appending(path: ".restore-old-synthetic", directoryHint: .isDirectory)
        let staging = liveFolder.appending(path: ".restore-staging-synthetic", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: aside, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
        for name in try fileManager.contentsOfDirectory(atPath: liveFolder.path) where name.hasPrefix("Moments.store") {
            try fileManager.moveItem(at: liveFolder.appending(path: name), to: aside.appending(path: name))
        }
        try fileManager.moveItem(
            at: location.ownVoiceMemoriesFolder,
            to: aside.appending(path: LibraryBackup.restoreOwnVoiceEntryName, directoryHint: .isDirectory)
        )
        try fileManager.createDirectory(at: location.ownVoiceMemoriesFolder, withIntermediateDirectories: true)
        try partialBackupOwnBytes.write(to: location.ownVoiceMemoriesFolder.appending(path: ownFile))

        try LibraryBackup.cleanUpLeftovers(location: location)

        XCTAssertEqual(try storedMediaIDs(at: location.storeURL), ["old-photo-before-crash"])
        XCTAssertEqual(
            try Data(contentsOf: location.ownVoiceMemoriesFolder.appending(path: ownFile)),
            oldOwnBytes,
            "cleanUpLeftovers must roll back old VoiceMemories/Own/ on interrupted restore"
        )
        XCTAssertEqual(
            try Data(contentsOf: cacheDir.appending(path: partnerFile)),
            partnerCacheBytes,
            "cleanUpLeftovers must never touch VoiceMemories/Cache/"
        )
        XCTAssertFalse(fileManager.fileExists(atPath: aside.path))
        XCTAssertFalse(fileManager.fileExists(atPath: staging.path))
    }

    func testCleanUpLeftoversRetainsAsideWhenOwnVoiceRollbackIsBlocked() throws {
        let fileManager = FileManager.default
        let outside = folder.appending(path: "probe7-outside", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: outside, withIntermediateDirectories: true)
        let victimBytes = Data("outside-victim-untouched".utf8)
        let victimURL = outside.appending(path: "victim.m4a")
        try victimBytes.write(to: victimURL)

        let ownFile = VoiceCachePolicy.fileName(for: "voice-probe7-own")
        let irreplaceableBytes = Data("irreplaceable-own-voice-recording".utf8)

        // 1. Interrupted restore before commit (!liveStore && asideStore): Own rollback blocked
        //    by a symlink at VoiceMemories/Own. Moments.store stays aside, symlink is NOT followed,
        //    and non-empty .restore-old-* retaining VoiceMemories-Own MUST NOT be deleted.
        do {
            let liveFolder = folder.appending(path: "probe7-interrupted", directoryHint: .isDirectory)
            try fileManager.createDirectory(at: liveFolder, withIntermediateDirectories: true)
            let location = LibraryLocation(
                storeURL: liveFolder.appending(path: "Moments.store"),
                correctionLogURL: liveFolder.appending(path: "trip-corrections.jsonl")
            )
            let aside = liveFolder.appending(path: ".restore-old-probe7", directoryHint: .isDirectory)
            let asideOwn = aside.appending(path: LibraryBackup.restoreOwnVoiceEntryName, directoryHint: .isDirectory)
            try fileManager.createDirectory(at: asideOwn, withIntermediateDirectories: true)
            try placeDetachedStore(at: aside.appending(path: "Moments.store")) { context in
                context.insert(MediaItem(id: "probe7-old-photo"))
            }
            try irreplaceableBytes.write(to: asideOwn.appending(path: ownFile))

            // Block Own rollback with a symlink at VoiceMemories/Own -> outside.
            try fileManager.createDirectory(at: location.voiceMemoriesFolder, withIntermediateDirectories: true)
            try fileManager.createSymbolicLink(at: location.ownVoiceMemoriesFolder, withDestinationURL: outside)

            XCTAssertThrowsError(try LibraryBackup.cleanUpLeftovers(location: location))

            XCTAssertFalse(fileManager.fileExists(atPath: location.storeURL.path))
            XCTAssertEqual(try storedMediaIDs(at: aside.appending(path: "Moments.store")), ["probe7-old-photo"])
            XCTAssertEqual(try Data(contentsOf: victimURL), victimBytes, "blocked rollback must never follow symlink")
            XCTAssertFalse(fileManager.fileExists(atPath: outside.appending(path: ownFile).path))
            XCTAssertTrue(
                fileManager.fileExists(atPath: asideOwn.appending(path: ownFile).path),
                "cleanUpLeftovers must never delete a non-empty .restore-old-* when VoiceMemories-Own rollback failed"
            )
            XCTAssertEqual(try Data(contentsOf: asideOwn.appending(path: ownFile)), irreplaceableBytes)
        }

        // 2. Partial swapIn catch-block leftover (liveStore exists, asideStore already moved back,
        //    aside still holds VoiceMemories-Own): must NOT delete aside while blocked, and MUST
        //    recover VoiceMemories-Own once live Own/ is clear.
        do {
            let liveFolder = folder.appending(path: "probe7-partial-catch", directoryHint: .isDirectory)
            try fileManager.createDirectory(at: liveFolder, withIntermediateDirectories: true)
            let location = LibraryLocation(
                storeURL: liveFolder.appending(path: "Moments.store"),
                correctionLogURL: liveFolder.appending(path: "trip-corrections.jsonl")
            )
            try placeDetachedStore(at: location.storeURL) { context in
                context.insert(MediaItem(id: "probe7-live-photo"))
            }
            let aside = liveFolder.appending(path: ".restore-old-partial", directoryHint: .isDirectory)
            let asideOwn = aside.appending(path: LibraryBackup.restoreOwnVoiceEntryName, directoryHint: .isDirectory)
            try fileManager.createDirectory(at: asideOwn, withIntermediateDirectories: true)
            try irreplaceableBytes.write(to: asideOwn.appending(path: ownFile))

            try fileManager.createDirectory(at: location.voiceMemoriesFolder, withIntermediateDirectories: true)
            try fileManager.createSymbolicLink(at: location.ownVoiceMemoriesFolder, withDestinationURL: outside)

            XCTAssertThrowsError(try LibraryBackup.cleanUpLeftovers(location: location))
            XCTAssertTrue(
                fileManager.fileExists(atPath: asideOwn.appending(path: ownFile).path),
                "partial swapIn leftover must retain VoiceMemories-Own when blocked"
            )

            // Once the blocking symlink is removed, cleanUpLeftovers recovers Own/ and removes empty aside.
            try fileManager.removeItem(at: location.ownVoiceMemoriesFolder)
            try LibraryBackup.cleanUpLeftovers(location: location)
            XCTAssertEqual(try Data(contentsOf: location.ownVoiceMemoriesFolder.appending(path: ownFile)), irreplaceableBytes)
            XCTAssertFalse(fileManager.fileExists(atPath: aside.path))
        }
    }

    /// Seeds a V14 store in a scratch directory and copies it into `destinationURL`
    /// as a self-contained WAL-free SQLite file (`PRAGMA journal_mode=DELETE`),
    /// avoiding async Core Data `-wal` teardown races when measuring `librarySize`.
    private func placeDetachedStore(
        at destinationURL: URL,
        populate: (ModelContext) throws -> Void
    ) throws {
        let scratch = folder.appending(path: "scratch-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let scratchStore = scratch.appending(path: "Moments.store")
        do {
            let container = try MomentsPersistence.makeContainer(url: scratchStore)
            try populate(container.mainContext)
            try container.mainContext.save()
        }
        try LibraryBackup.copyDatabase(from: scratchStore, to: destinationURL)
    }

    private func seedStore(at url: URL, itemIDs: [String]) throws {
        let container = try MomentsPersistence.makeContainer(url: url)
        let context = container.mainContext
        let existing = Set(try context.fetch(FetchDescriptor<MediaItem>()).map(\.id))
        for id in itemIDs where !existing.contains(id) {
            context.insert(MediaItem(id: id))
        }
        try context.save()
    }

    private func storedMediaIDs(at url: URL) throws -> [String] {
        let container = try MomentsPersistence.makeContainer(url: url)
        return try container.mainContext.fetch(FetchDescriptor<MediaItem>()).map(\.id).sorted()
    }

    // MARK: - SQLite Inspection Helpers

    private func assertVoiceTableAndPriorIndexes(in url: URL, contextLabel: String) throws {
        let tables = try Self.tableNames(in: url)
        XCTAssertTrue(tables.contains("ZVOICEMEMORY"), "\(contextLabel) store is missing ZVOICEMEMORY")

        let indexed = try Self.indexedColumns(in: url)
        for (table, columns) in Self.expectedVoiceIndexes {
            for column in columns {
                XCTAssertTrue(
                    indexed[table, default: []].contains(column),
                    "\(table).\(column) has no index after \(contextLabel)"
                )
            }
        }
        for (table, columns) in Self.expectedRitualIndexes {
            for column in columns {
                XCTAssertTrue(
                    indexed[table, default: []].contains(column),
                    "\(table).\(column) lost its V13 index after \(contextLabel)"
                )
            }
        }
        for (table, columns) in Self.expectedV11Indexes {
            for column in columns {
                XCTAssertTrue(
                    indexed[table, default: []].contains(column),
                    "\(table).\(column) lost its V11 index after \(contextLabel)"
                )
            }
        }
    }

    private static func tableNames(in url: URL) throws -> Set<String> {
        let database = try open(url)
        defer { sqlite3_close(database) }
        let rows = try Self.rows("SELECT name FROM sqlite_master WHERE type = 'table'", in: database)
        return Set(rows.compactMap { $0.first?.uppercased() })
    }

    private static func indexedColumns(in url: URL) throws -> [String: Set<String>] {
        let database = try open(url)
        defer { sqlite3_close(database) }
        let indexes = try rows("SELECT tbl_name, name FROM sqlite_master WHERE type = 'index'", in: database)
        var result: [String: Set<String>] = [:]
        for index in indexes {
            let table = index[0]
            let name = index[1].replacingOccurrences(of: "\"", with: "\"\"")
            let columns = try rows("PRAGMA index_info(\"\(name)\")", in: database)
            if let leading = columns.first(where: { $0[0] == "0" }) {
                result[table.uppercased(), default: []].insert(leading[2].uppercased())
            }
        }
        return result
    }

    private static func open(_ url: URL) throws -> OpaquePointer {
        var database: OpaquePointer?
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let database else {
            sqlite3_close(database)
            throw CocoaError(.fileReadUnknown)
        }
        sqlite3_busy_timeout(database, 2_000)
        return database
    }

    private static func rows(_ sql: String, in database: OpaquePointer) throws -> [[String]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            let message = String(cString: sqlite3_errmsg(database))
            sqlite3_finalize(statement)
            throw NSError(domain: "SchemaMigrationV13ToV14Tests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
        defer { sqlite3_finalize(statement) }
        var result: [[String]] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let count = sqlite3_column_count(statement)
            var row: [String] = []
            for column in 0..<count {
                let text = sqlite3_column_text(statement, column)
                row.append(text.map { String(cString: $0) } ?? "")
            }
            result.append(row)
        }
        return result
    }
}
