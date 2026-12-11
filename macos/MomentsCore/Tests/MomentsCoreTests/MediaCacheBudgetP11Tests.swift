import Foundation
import XCTest
@testable import MomentsCore

final class MediaCacheBudgetP11Tests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var tempFolder: URL!
    private let t0 = Date(timeIntervalSince1970: 1_780_000_000)

    override func setUpWithError() throws {
        suiteName = "moments.p11.cachebudget.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        tempFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaCacheBudgetP11Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempFolder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempFolder)
    }

    func testDefaultBudgetIsOneGigabyteAndPersistsAllTiers() {
        XCTAssertEqual(MediaCacheBudget.default, .gb1)
        XCTAssertEqual(MediaCacheBudget.current(in: defaults), .gb1)
        XCTAssertEqual(MediaCacheBudget.gb1.byteLimit, 1_073_741_824)
        XCTAssertEqual(MediaCacheBudget.mb500.byteLimit, 524_288_000)
        XCTAssertEqual(MediaCacheBudget.gb5.byteLimit, 5_368_709_120)
        XCTAssertNil(MediaCacheBudget.unlimited.byteLimit)
        XCTAssertTrue(MediaCacheBudget.unlimited.skipsEviction)
        XCTAssertFalse(MediaCacheBudget.gb1.skipsEviction)

        for tier in MediaCacheBudget.allCases {
            MediaCacheBudget.save(tier, to: defaults)
            XCTAssertEqual(defaults.string(forKey: MediaCacheBudget.defaultsKey), tier.rawValue)
            XCTAssertEqual(MediaCacheBudget.current(in: defaults), tier)
        }

        defaults.set("not-a-valid-tier", forKey: MediaCacheBudget.defaultsKey)
        XCTAssertEqual(MediaCacheBudget.current(in: defaults), .gb1)
    }

    func testUnlimitedBudgetSkipsEvictionCompletely() {
        let entries = [
            MediaCacheBudget.Entry(id: "old.mp4", byteCount: 3_000_000_000, lastAccessedAt: t0),
            MediaCacheBudget.Entry(id: "mid.mp4", byteCount: 3_000_000_000, lastAccessedAt: t0.addingTimeInterval(60)),
            MediaCacheBudget.Entry(id: "new.mp4", byteCount: 3_000_000_000, lastAccessedAt: t0.addingTimeInterval(120))
        ]
        let plan = MediaCacheBudget.evictionPlan(entries: entries, budget: .unlimited)
        XCTAssertEqual(plan.evictedIDs, [])
        XCTAssertEqual(plan.reclaimedBytes, 0)
        XCTAssertEqual(plan.remainingBytes, 9_000_000_000)
        XCTAssertEqual(plan.initialBytes, 9_000_000_000)
    }

    func testFiniteBudgetEvictsOldestAccessedFirstAndRespectsPins() {
        let mb300: Int64 = 300 * 1_024 * 1_024
        let entries = [
            MediaCacheBudget.Entry(id: "oldest-pinned.mp4", byteCount: mb300, lastAccessedAt: t0),
            MediaCacheBudget.Entry(id: "second-oldest.mp4", byteCount: mb300, lastAccessedAt: t0.addingTimeInterval(10)),
            MediaCacheBudget.Entry(id: "third-a.mp4", byteCount: mb300, lastAccessedAt: t0.addingTimeInterval(20)),
            MediaCacheBudget.Entry(id: "third-b.mp4", byteCount: mb300, lastAccessedAt: t0.addingTimeInterval(20)),
            MediaCacheBudget.Entry(id: "newest.mp4", byteCount: mb300, lastAccessedAt: t0.addingTimeInterval(30))
        ]
        // Total = 1500 MB, budget = 1 GB (1024 MB) -> must reclaim >= 476 MB -> 2 entries (600 MB).
        let plan = MediaCacheBudget.evictionPlan(
            entries: entries,
            budget: .gb1,
            pinnedIDs: ["oldest-pinned.mp4"]
        )
        XCTAssertEqual(plan.evictedIDs, ["second-oldest.mp4", "third-a.mp4"])
        XCTAssertEqual(plan.reclaimedBytes, 2 * mb300)
        XCTAssertEqual(plan.remainingBytes, 3 * mb300)
        XCTAssertLessThanOrEqual(plan.remainingBytes, MediaCacheBudget.gb1.byteLimit!)
    }

    func testOnDemandCloudMediaKeysAreDeterministicAndOpaqueInOwnZone() {
        let motion = OnDemandCloudMediaKey.motionKey(mediaID: "media-42")
        let film = OnDemandCloudMediaKey.filmKey(chapterID: "trip-kyoto", version: "job-7")
        XCTAssertEqual(motion, "motion-media-42")
        XCTAssertEqual(film, "film-trip-kyoto-vjob-7")
        XCTAssertTrue(OnDemandCloudMediaKey.isOnDemandKey(motion))
        XCTAssertTrue(OnDemandCloudMediaKey.isOnDemandKey("video-media-42"))
        XCTAssertTrue(OnDemandCloudMediaKey.isOnDemandKey(film))
        XCTAssertFalse(OnDemandCloudMediaKey.isOnDemandKey("media-42"))

        let key = Data(repeating: 0xAB, count: 32)
        let ownName1 = OnDemandCloudMediaKey.ownRecordName(logicalKey: film, key: key)
        let ownName2 = OnDemandCloudMediaKey.ownRecordName(logicalKey: film, key: key)
        XCTAssertEqual(ownName1, ownName2)
        XCTAssertTrue(OnDemandCloudMediaKey.isOnDemandOwnRecordName(ownName1))
        XCTAssertFalse(OwnZoneRecordName.isKeyed(ownName1), "on-demand own names use 'od-' prefix distinct from photo preview 'ok-' names")
        XCTAssertFalse(ownName1.contains("kyoto"), "own-zone record names must not leak plaintext chapter IDs")

        let sharedName1 = OnDemandCloudMediaKey.sharedRecordName(logicalKey: motion)
        let sharedName2 = OnDemandCloudMediaKey.sharedRecordName(logicalKey: motion)
        XCTAssertEqual(sharedName1, sharedName2)
        XCTAssertTrue(OnDemandCloudMediaKey.cacheFileName(for: motion).hasSuffix(".mp4"))
    }

    func testFilmFolderLocalArtifactsAndLightweightBackupFilter() throws {
        let folder = FilmFolder(root: tempFolder)
        let record = FilmChapterRecord(chapterID: "chapter-alpha", title: "Alpha", style: "watercolor")
        let v1 = FilmChapterRecord.Version(id: "job-1", style: "watercolor", madeAt: t0)
        _ = try folder.addVersion(
            v1,
            files: [
                "film.mp4": Data("synthetic-mp4-bytes".utf8),
                "poster.jpg": Data("synthetic-jpg".utf8),
                "source.zip": Data("synthetic-zip".utf8),
                "script.json": Data("{\"shots\":[]}".utf8)
            ],
            to: record
        )
        let artifacts = folder.localFilmArtifacts()
        XCTAssertEqual(artifacts.count, 1)
        XCTAssertEqual(artifacts.first?.chapterID, "chapter-alpha")
        XCTAssertEqual(artifacts.first?.versionID, "job-1")
        XCTAssertEqual(artifacts.first?.filmURL, folder.filmURL("chapter-alpha", version: "job-1"))

        XCTAssertTrue(FilmFolder.isLightweightBackupMetadataFile(URL(fileURLWithPath: "/tmp/record.json")))
        XCTAssertTrue(FilmFolder.isLightweightBackupMetadataFile(URL(fileURLWithPath: "/tmp/script.json")))
        XCTAssertTrue(FilmFolder.isLightweightBackupMetadataFile(URL(fileURLWithPath: "/tmp/character.json")))
        XCTAssertFalse(FilmFolder.isLightweightBackupMetadataFile(URL(fileURLWithPath: "/tmp/film.mp4")))
        XCTAssertFalse(FilmFolder.isLightweightBackupMetadataFile(URL(fileURLWithPath: "/tmp/clip.MOV")))
        XCTAssertFalse(FilmFolder.isLightweightBackupMetadataFile(URL(fileURLWithPath: "/tmp/source.zip")))
        XCTAssertFalse(FilmFolder.isLightweightBackupMetadataFile(URL(fileURLWithPath: "/tmp/poster.jpg")))
        XCTAssertFalse(FilmFolder.isLightweightBackupMetadataFile(URL(fileURLWithPath: "/tmp/.hidden.json")))
    }
}
