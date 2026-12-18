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
        let location = LibraryLocation(
            storeURL: storeURL,
            correctionLogURL: folder.appending(path: "trip-corrections.jsonl")
        )

        // Seed a V14 store with a photo and own/partner VoiceMemory metadata rows.
        let ownBytesA = Data("synthetic-own-voice-recording-A".utf8)
        let ownBytesB = Data("synthetic-own-voice-recording-B".utf8)
        let partnerCacheBytes = Data(repeating: 0xCC, count: 2_200_000) // ~2.2 MB cache file
        let ownFileNameA = VoiceCachePolicy.fileName(for: "voice-own-a")
        let ownFileNameB = VoiceCachePolicy.fileName(for: "voice-own-b")
        let partnerFileName = VoiceCachePolicy.fileName(for: "voice-partner-1")

        do {
            let container = try MomentsPersistence.makeContainer(url: storeURL)
            let context = container.mainContext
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
            try context.save()
        }

        let fileManager = FileManager.default
        let ownDir = folder
            .appending(path: VoiceCachePolicy.rootFolderName, directoryHint: .isDirectory)
            .appending(path: VoiceCachePolicy.ownFolderName, directoryHint: .isDirectory)
        let cacheDir = folder
            .appending(path: VoiceCachePolicy.rootFolderName, directoryHint: .isDirectory)
            .appending(path: VoiceCachePolicy.cacheFolderName, directoryHint: .isDirectory)
        try fileManager.createDirectory(at: ownDir, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        let ownURLA = ownDir.appending(path: ownFileNameA)
        let ownURLB = ownDir.appending(path: ownFileNameB)
        let hiddenTempURL = ownDir.appending(path: ".in-progress.tmp")
        let partnerCacheURL = cacheDir.appending(path: partnerFileName)
        try ownBytesA.write(to: ownURLA)
        try ownBytesB.write(to: ownURLB)
        try Data("temp".utf8).write(to: hiddenTempURL)
        try partnerCacheBytes.write(to: partnerCacheURL)

        // librarySize must include Own/ and exclude the 2.2 MB Cache/.
        let estimatedSize = LibraryBackup.librarySize(location)
        XCTAssertLessThan(estimatedSize, 2_000_000, "librarySize must exclude VoiceMemories/Cache/")

        // 1. Daily backup clones Own/ and strictly excludes Cache/ and dotfiles.
        let dailyBackup = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults, now: now)
        let dailyOwn = LibraryBackup.ownVoiceMemoriesFolder(in: dailyBackup)
        let dailyCache = dailyBackup
            .appending(path: VoiceCachePolicy.rootFolderName, directoryHint: .isDirectory)
            .appending(path: VoiceCachePolicy.cacheFolderName, directoryHint: .isDirectory)
        XCTAssertEqual(try Data(contentsOf: dailyOwn.appending(path: ownFileNameA)), ownBytesA)
        XCTAssertEqual(try Data(contentsOf: dailyOwn.appending(path: ownFileNameB)), ownBytesB)
        XCTAssertFalse(fileManager.fileExists(atPath: dailyOwn.appending(path: ".in-progress.tmp").path))
        XCTAssertFalse(fileManager.fileExists(atPath: dailyCache.path), "daily backup must never include VoiceMemories/Cache/")

        // 2. Before-upgrade backup (simulating V13 -> V14 upgrade) also clones Own/ and excludes Cache/.
        LibraryBackup.recordOpened(location: location, schemaVersion: "13.0.0")
        let upgradeBackup = try XCTUnwrap(
            LibraryBackup.backUpBeforeUpgradeIfNeeded(
                location: location,
                defaults: defaults,
                now: now.addingTimeInterval(60),
                schemaVersion: "14.0.0"
            )
        )
        let upgradeOwn = LibraryBackup.ownVoiceMemoriesFolder(in: upgradeBackup)
        let upgradeCache = upgradeBackup
            .appending(path: VoiceCachePolicy.rootFolderName, directoryHint: .isDirectory)
            .appending(path: VoiceCachePolicy.cacheFolderName, directoryHint: .isDirectory)
        XCTAssertEqual(LibraryBackup.readManifest(in: upgradeBackup)?.kind, .beforeUpgrade)
        XCTAssertEqual(try Data(contentsOf: upgradeOwn.appending(path: ownFileNameA)), ownBytesA)
        XCTAssertEqual(try Data(contentsOf: upgradeOwn.appending(path: ownFileNameB)), ownBytesB)
        XCTAssertFalse(fileManager.fileExists(atPath: upgradeCache.path), "beforeUpgrade backup must never include VoiceMemories/Cache/")

        // 3. In-place restore: deletes own A, corrupts own B, adds newer own C, keeps partner cache.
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
