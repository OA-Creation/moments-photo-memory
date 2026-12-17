import CoreGraphics
import Darwin
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Mirrors the pre-compaction `photo-stacks-v1.plist` schema (no `visualClusterID`
/// on either `PhotoStackAnalysis` or `StackQuality`) to test upgrade from an old
/// library and safe downgrade decoding of a compacted plist.
private struct LegacyStackQualityV1: Codable, Equatable {
    var sharpness: Double
    var faceCount: Int
    var faceQuality: Double
    var eyesOpen: Double
}

private struct LegacyPhotoStackAnalysisV1: Codable, Equatable {
    var featurePrint: Data?
    var quality: LegacyStackQualityV1?
    var failedTries: Int?
}

private final class AnalyzerPauseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var paused: Bool
    private var calls = 0

    init(paused: Bool) { self.paused = paused }
    func setPaused(_ value: Bool) { lock.withLock { paused = value } }
    func isPaused() -> Bool { lock.withLock { paused } }
    func noteCall() { lock.withLock { calls += 1 } }
    var callCount: Int { lock.withLock { calls } }
}

@MainActor
final class PhotoStackVectorCompactionTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_700_000_000)

    private func floatData(_ values: [Float]) -> Data {
        values.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private func detect(_ photos: [StackPhoto], using store: PhotoStackAnalysisStore, decisions: [StackDecision] = []) -> PhotoStackIndex {
        PhotoStackDetector().detect(photos.map { photo in
            let entry = store.entries[photo.id]
            return StackPhoto(
                id: photo.id,
                captureDate: photo.captureDate,
                perceptualHash: photo.perceptualHash,
                featurePrint: entry?.featurePrint,
                visualClusterID: entry?.visualClusterID,
                quality: entry?.quality
            )
        }, decisions: decisions)
    }

    private func waitForFile(_ url: URL, condition: ([String: PhotoStackAnalysis]) -> Bool) async -> [String: PhotoStackAnalysis]? {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let read = PhotoStackAnalysisStore.read(from: url), condition(read) {
                return read
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return PhotoStackAnalysisStore.read(from: url)
    }

    private static func currentMemoryMB() -> (footprint: Double, heapInUse: Double) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size) / 4
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
            }
        }
        let footprint = result == KERN_SUCCESS ? Double(info.phys_footprint) / (1024.0 * 1024.0) : 0
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        let heapInUse = Double(stats.size_in_use) / (1024.0 * 1024.0)
        return (footprint, heapInUse)
    }

    // MARK: - 1. v1 -> v2 migration, crash before commit, post-commit cleanup, and downgrade -> re-upgrade

    func testV1ToV2MigrationCrashSafetyAndDowngradeReupgradePreservation() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "stack-v1-v2-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let v1URL = folder.appending(path: "photo-stacks-v1.plist")
        let v2URL = folder.appending(path: "photo-stacks-v2.plist")

        var vecA = [Float](repeating: 0, count: 2_048); vecA[0] = 1
        var vecB = [Float](repeating: 0, count: 2_048); vecB[1] = 1

        // Write a strict legacy v1 plist (no visualClusterID anywhere).
        let legacy: [String: LegacyPhotoStackAnalysisV1] = [
            "legacy-a1": LegacyPhotoStackAnalysisV1(featurePrint: floatData(vecA), quality: LegacyStackQualityV1(sharpness: 120, faceCount: 1, faceQuality: 0.6, eyesOpen: 1)),
            "legacy-a2": LegacyPhotoStackAnalysisV1(featurePrint: floatData(vecA), quality: LegacyStackQualityV1(sharpness: 480, faceCount: 1, faceQuality: 0.9, eyesOpen: 1)),
            "legacy-b1": LegacyPhotoStackAnalysisV1(featurePrint: floatData(vecB), quality: LegacyStackQualityV1(sharpness: 300, faceCount: 0, faceQuality: 0, eyesOpen: 0)),
        ]
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let legacyData = try encoder.encode(legacy)
        try legacyData.write(to: v1URL, options: .atomic)

        // All 3 share the same dHash (0), so Vision similarity is required to keep legacy-b1 apart.
        let photos = [
            StackPhoto(id: "legacy-a1", captureDate: base.addingTimeInterval(0), perceptualHash: 0),
            StackPhoto(id: "legacy-a2", captureDate: base.addingTimeInterval(1), perceptualHash: 0),
            StackPhoto(id: "legacy-b1", captureDate: base.addingTimeInterval(2), perceptualHash: 0),
        ]
        let now = base.addingTimeInterval(30 * 86_400)

        // Crash before v2 commit: reading v1 without saving leaves v1 completely intact.
        do {
            let crashedBeforeSave = PhotoStackAnalysisStore(fileURL: v2URL, legacyFileURL: v1URL)
            await crashedBeforeSave.loaded()
            XCTAssertEqual(crashedBeforeSave.retainedFeaturePrintCount, 3)
            XCTAssertFalse(FileManager.default.fileExists(atPath: v2URL.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: v1URL.path))
        }

        // Failed atomic v2 write (destination blocked by an existing directory) must also keep v1 intact.
        let blockedV2URL = folder.appending(path: "blocked-v2-dir", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: blockedV2URL, withIntermediateDirectories: true)
        do {
            let blockedStore = PhotoStackAnalysisStore(fileURL: blockedV2URL, legacyFileURL: v1URL)
            await blockedStore.loaded()
            _ = await blockedStore.compactHistoricalFeaturePrints(photos: photos, now: now)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertTrue(FileManager.default.fileExists(atPath: v1URL.path), "Failed v2 commit must leave v1 intact")
            XCTAssertEqual(try Data(contentsOf: v1URL), legacyData)
        }

        // Normal v1 -> v2 migration and compaction.
        let store = PhotoStackAnalysisStore(fileURL: v2URL, legacyFileURL: v1URL)
        await store.loaded()
        XCTAssertEqual(store.retainedFeaturePrintCount, 3)

        let beforeIndex = detect(photos, using: store)
        XCTAssertEqual(beforeIndex.stacks.count, 1)
        XCTAssertEqual(beforeIndex.stack(containing: "legacy-a1")?.memberIDs, ["legacy-a1", "legacy-a2"])
        XCTAssertEqual(beforeIndex.stack(containing: "legacy-a1")?.coverID, "legacy-a2")
        XCTAssertNil(beforeIndex.stack(containing: "legacy-b1"))

        let unloaded = await store.compactHistoricalFeaturePrints(photos: photos, now: now)
        XCTAssertEqual(unloaded, 3)
        XCTAssertEqual(store.retainedFeaturePrintCount, 0)
        XCTAssertEqual(detect(photos, using: store), beforeIndex, "Bursts and covers must stay identical after legacy compaction")

        // Wait for v2 file to persist and verify size drop + post-commit removal of v1.
        let persisted = await waitForFile(v2URL) { $0["legacy-a1"]?.featurePrint == nil && $0["legacy-a1"]?.visualClusterID != nil }
        XCTAssertNotNil(persisted)
        let removalDeadline = Date().addingTimeInterval(5)
        while FileManager.default.fileExists(atPath: v1URL.path), Date() < removalDeadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: v1URL.path), "Legacy v1 file must be deleted after v2 commits atomically")
        let compactedData = try Data(contentsOf: v2URL)
        XCTAssertLessThan(compactedData.count, legacyData.count / 10, "Compacted v2 plist must shrink drastically")

        // Downgrade -> write to v1 -> re-upgrade:
        // Older app finds no v1 (rebuilds cleanly into v1 without dHash degradation) and can never touch v2.
        // Even if the older app writes v1 entries without visualClusterID or featurePrint, re-upgrading reads v2.
        let downgradedWrite: [String: LegacyPhotoStackAnalysisV1] = [
            "legacy-a1": LegacyPhotoStackAnalysisV1(featurePrint: nil, quality: LegacyStackQualityV1(sharpness: 120, faceCount: 1, faceQuality: 0.6, eyesOpen: 1)),
            "legacy-a2": LegacyPhotoStackAnalysisV1(featurePrint: nil, quality: LegacyStackQualityV1(sharpness: 480, faceCount: 1, faceQuality: 0.9, eyesOpen: 1)),
            "legacy-b1": LegacyPhotoStackAnalysisV1(featurePrint: nil, quality: LegacyStackQualityV1(sharpness: 300, faceCount: 0, faceQuality: 0, eyesOpen: 0)),
        ]
        try encoder.encode(downgradedWrite).write(to: v1URL, options: .atomic)

        let reupgraded = PhotoStackAnalysisStore(fileURL: v2URL, legacyFileURL: v1URL)
        await reupgraded.loaded()
        XCTAssertEqual(reupgraded.entries["legacy-a1"]?.visualClusterID, reupgraded.entries["legacy-a2"]?.visualClusterID)
        XCTAssertNotEqual(reupgraded.entries["legacy-a1"]?.visualClusterID, reupgraded.entries["legacy-b1"]?.visualClusterID)
        XCTAssertEqual(reupgraded.entries["legacy-a2"]?.quality?.sharpness, 480)
        XCTAssertEqual(detect(photos, using: reupgraded), beforeIndex, "Downgrade write to v1 followed by re-upgrade must preserve v2 stacks identically")
    }

    // MARK: - 2. Partially compacted library (settled + already compacted + incomplete/retrying + recent)

    func testPartiallyCompactedLibraryPreservesExistingAndSkipsIncompleteOrRecentChains() async {
        let store = PhotoStackAnalysisStore(fileURL: nil)
        let now = base.addingTimeInterval(30 * 86_400)
        let oldDay1 = base
        let oldDay2 = base.addingTimeInterval(86_400)
        let oldDay3 = base.addingTimeInterval(2 * 86_400)
        let recent = now.addingTimeInterval(-3_600)

        var vecA = [Float](repeating: 0, count: 2_048); vecA[0] = 1
        var vecB = [Float](repeating: 0, count: 2_048); vecB[1] = 1

        let photos: [StackPhoto] = [
            // Chain 1: already compacted historical burst.
            StackPhoto(id: "done-1", captureDate: oldDay1.addingTimeInterval(0), perceptualHash: 0),
            StackPhoto(id: "done-2", captureDate: oldDay1.addingTimeInterval(1), perceptualHash: 0),
            // Chain 2: uncompacted complete historical burst + distinct neighbor.
            StackPhoto(id: "todo-a1", captureDate: oldDay2.addingTimeInterval(0), perceptualHash: 0),
            StackPhoto(id: "todo-a2", captureDate: oldDay2.addingTimeInterval(1), perceptualHash: 0),
            StackPhoto(id: "todo-b1", captureDate: oldDay2.addingTimeInterval(2), perceptualHash: 0),
            // Chain 3: incomplete historical chain (retrying neighbor must prevent premature compaction).
            StackPhoto(id: "retry-1", captureDate: oldDay3.addingTimeInterval(0), perceptualHash: 0),
            StackPhoto(id: "retry-2", captureDate: oldDay3.addingTimeInterval(1), perceptualHash: 0),
            // Chain 4: recent burst (< 7 days old) keeps live vectors.
            StackPhoto(id: "recent-1", captureDate: recent.addingTimeInterval(0), perceptualHash: 0),
            StackPhoto(id: "recent-2", captureDate: recent.addingTimeInterval(1), perceptualHash: 0),
        ]

        store.merge([
            "done-1": PhotoStackAnalysis(featurePrint: nil, quality: StackQuality(sharpness: 100), visualClusterID: "vc-done-1"),
            "done-2": PhotoStackAnalysis(featurePrint: nil, quality: StackQuality(sharpness: 350), visualClusterID: "vc-done-1"),
            "todo-a1": PhotoStackAnalysis(featurePrint: vecA, quality: StackQuality(sharpness: 200)),
            "todo-a2": PhotoStackAnalysis(featurePrint: vecA, quality: StackQuality(sharpness: 500)),
            "todo-b1": PhotoStackAnalysis(featurePrint: vecB, quality: StackQuality(sharpness: 250)),
            "retry-1": PhotoStackAnalysis(featurePrint: vecA, quality: StackQuality(sharpness: 180)),
            "retry-2": PhotoStackAnalysis(featurePrint: nil, quality: nil, failedTries: 1),
            "recent-1": PhotoStackAnalysis(featurePrint: vecA, quality: StackQuality(sharpness: 150)),
            "recent-2": PhotoStackAnalysis(featurePrint: vecA, quality: StackQuality(sharpness: 420)),
        ])

        let beforeIndex = detect(photos, using: store)
        let unloaded = await store.compactHistoricalFeaturePrints(photos: photos, now: now)

        XCTAssertEqual(unloaded, 3, "Only complete historical chain 2 should compact")
        XCTAssertEqual(store.entries["done-1"]?.visualClusterID, "vc-done-1")
        XCTAssertEqual(store.entries["done-2"]?.visualClusterID, "vc-done-1")
        XCTAssertNil(store.entries["todo-a1"]?.featurePrint)
        XCTAssertNil(store.entries["todo-a2"]?.featurePrint)
        XCTAssertNil(store.entries["todo-b1"]?.featurePrint)
        XCTAssertEqual(store.entries["todo-a1"]?.visualClusterID, store.entries["todo-a2"]?.visualClusterID)
        XCTAssertNotEqual(store.entries["todo-a1"]?.visualClusterID, store.entries["todo-b1"]?.visualClusterID)
        XCTAssertNotNil(store.entries["retry-1"]?.featurePrint, "Chain with retrying neighbor must retain its vector")
        XCTAssertNotNil(store.entries["recent-1"]?.featurePrint, "Recent chain must retain its live vector")
        XCTAssertNotNil(store.entries["recent-2"]?.featurePrint)
        XCTAssertEqual(detect(photos, using: store), beforeIndex)
    }

    // MARK: - 2b. Data-safety stack preservation edge cases (Must-Fix #2)

    func testPartiallyCompactedSingleChainDoesNotSplitOnLatePhoto() async {
        let store = PhotoStackAnalysisStore(fileURL: nil)
        let now = base.addingTimeInterval(30 * 86_400)
        var vecA = [Float](repeating: 0, count: 16); vecA[0] = 1

        // Already-compacted [p1, p2] joined by late arrival p3 (and leading p0 in a second chain).
        let chain1 = [
            StackPhoto(id: "p1", captureDate: base.addingTimeInterval(0), perceptualHash: 0),
            StackPhoto(id: "p2", captureDate: base.addingTimeInterval(1), perceptualHash: 0),
            StackPhoto(id: "p3", captureDate: base.addingTimeInterval(2), perceptualHash: 0),
        ]
        let chain2 = [
            StackPhoto(id: "q0", captureDate: base.addingTimeInterval(600), perceptualHash: 0),
            StackPhoto(id: "q1", captureDate: base.addingTimeInterval(601), perceptualHash: 0),
            StackPhoto(id: "q2", captureDate: base.addingTimeInterval(602), perceptualHash: 0),
        ]
        // Bridging chain: v2 joins two distinct already-compacted clusters -> must stay uncompacted.
        let chain3 = [
            StackPhoto(id: "b1", captureDate: base.addingTimeInterval(1_200), perceptualHash: 0),
            StackPhoto(id: "b2", captureDate: base.addingTimeInterval(1_201), perceptualHash: 0),
            StackPhoto(id: "b3", captureDate: base.addingTimeInterval(1_202), perceptualHash: 0),
        ]
        let allPhotos = chain1 + chain2 + chain3

        store.merge([
            "p1": PhotoStackAnalysis(featurePrint: nil, quality: StackQuality(sharpness: 100), visualClusterID: "vc-p1"),
            "p2": PhotoStackAnalysis(featurePrint: nil, quality: StackQuality(sharpness: 300), visualClusterID: "vc-p1"),
            "p3": PhotoStackAnalysis(featurePrint: vecA, quality: StackQuality(sharpness: 200)),
            "q0": PhotoStackAnalysis(featurePrint: vecA, quality: StackQuality(sharpness: 150)),
            "q1": PhotoStackAnalysis(featurePrint: nil, quality: StackQuality(sharpness: 400), visualClusterID: "vc-q1"),
            "q2": PhotoStackAnalysis(featurePrint: nil, quality: StackQuality(sharpness: 250), visualClusterID: "vc-q1"),
            "b1": PhotoStackAnalysis(featurePrint: nil, quality: StackQuality(sharpness: 100), visualClusterID: "vc-b1"),
            "b2": PhotoStackAnalysis(featurePrint: vecA, quality: StackQuality(sharpness: 200)),
            "b3": PhotoStackAnalysis(featurePrint: nil, quality: StackQuality(sharpness: 300), visualClusterID: "vc-b3"),
        ])

        let beforeIndex = detect(allPhotos, using: store)
        XCTAssertEqual(beforeIndex.stack(containing: "p1")?.memberIDs, ["p1", "p2", "p3"])
        XCTAssertEqual(beforeIndex.stack(containing: "q0")?.memberIDs, ["q0", "q1", "q2"])
        XCTAssertEqual(beforeIndex.stack(containing: "b1")?.memberIDs, ["b1", "b2", "b3"])

        let unloaded = await store.compactHistoricalFeaturePrints(photos: allPhotos, now: now)
        XCTAssertEqual(unloaded, 2, "p3 and q0 should compact into existing clusters while bridging b2 stays uncompacted")
        XCTAssertEqual(store.entries["p3"]?.visualClusterID, "vc-p1")
        XCTAssertEqual(store.entries["q0"]?.visualClusterID, "vc-q1")
        XCTAssertNotNil(store.entries["b2"]?.featurePrint, "Bridging vector must stay intact so stack never splits")
        XCTAssertEqual(detect(allPhotos, using: store), beforeIndex)
    }

    func testSoftDeletedPhotoInScanPlanDoesNotSplitLiveBurstDuringCompaction() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext

        let live1 = MediaItem(
            id: "live-1", captureDate: base.addingTimeInterval(0), kind: .photo,
            photosLocalIdentifier: "SYNTH/live-1", perceptualHash: "0000000000000000"
        )
        let deletedMid = MediaItem(
            id: "deleted-mid", captureDate: base.addingTimeInterval(1), kind: .photo,
            photosLocalIdentifier: "SYNTH/deleted-mid", perceptualHash: "0000000000000000"
        )
        deletedMid.deletedAt = Date()
        let live2 = MediaItem(
            id: "live-2", captureDate: base.addingTimeInterval(2), kind: .photo,
            photosLocalIdentifier: "SYNTH/live-2", perceptualHash: "0000000000000000"
        )
        for item in [live1, deletedMid, live2] { context.insert(item) }
        try context.save()

        let vecA: [Float] = [1, 0, 0, 0]
        let vecB: [Float] = [0, 1, 0, 0]
        let store = PhotoStackAnalysisStore(fileURL: nil)
        store.merge([
            "live-1": PhotoStackAnalysis(featurePrint: vecA, quality: StackQuality(sharpness: 100)),
            "deleted-mid": PhotoStackAnalysis(featurePrint: vecB, quality: StackQuality(sharpness: 500)),
            "live-2": PhotoStackAnalysis(featurePrint: vecA, quality: StackQuality(sharpness: 250)),
        ])

        let livePhotos = [
            StackPhoto(id: "live-1", captureDate: base.addingTimeInterval(0), perceptualHash: 0),
            StackPhoto(id: "live-2", captureDate: base.addingTimeInterval(2), perceptualHash: 0),
        ]
        let beforeLiveIndex = detect(livePhotos, using: store)
        XCTAssertEqual(beforeLiveIndex.stack(containing: "live-1")?.memberIDs, ["live-1", "live-2"])

        let box = AnalyzerPauseBox(paused: false)
        let analyzer = PhotoStackAnalyzer(
            store: store,
            isPaused: { false },
            loadImage: { _ in nil },
            measure: { _ in
                box.noteCall()
                return (PhotoStackAnalysis(featurePrint: vecA, quality: StackQuality(sharpness: 100)), false)
            }
        )
        analyzer.configure(container: container)
        analyzer.analyzeIfNeeded()

        let deadline = Date().addingTimeInterval(5)
        while analyzer.isRunning, Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertEqual(box.callCount, 0)
        XCTAssertNil(store.entries["live-1"]?.featurePrint)
        XCTAssertNil(store.entries["live-2"]?.featurePrint)
        XCTAssertNotNil(store.entries["live-1"]?.visualClusterID)
        XCTAssertEqual(
            store.entries["live-1"]?.visualClusterID,
            store.entries["live-2"]?.visualClusterID,
            "Soft-deleted photo sitting between live shots must not split their compacted cluster"
        )
        XCTAssertNotNil(store.entries["deleted-mid"], "Soft-deleted photo analysis stays retained for Recently Deleted restore")
        XCTAssertEqual(detect(livePhotos, using: store), beforeLiveIndex)
    }

    func testCrossPartnerDuplicateCounterpartDoesNotBlockOrSplitCompaction() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext

        let subsecondBase = base.addingTimeInterval(0.425)

        let own1 = MediaItem(
            id: "own-burst-1",
            captureDate: subsecondBase,
            latitude: 35.0116,
            longitude: 135.7681,
            kind: .photo,
            width: 4032,
            height: 3024,
            perceptualHash: "0123456789abcdef"
        )
        own1.sourceRaw = MediaSource.photos.rawValue
        own1.ownerAccountID = MomentsAccount.localID

        let partnerCounterpart = MediaItem(
            id: "partner-dup-1",
            captureDate: subsecondBase.addingTimeInterval(0.02),
            latitude: 35.01162,
            longitude: 135.7681,
            kind: .photo,
            width: 2048,
            height: 1536,
            perceptualHash: nil
        )
        partnerCounterpart.sourceRaw = SyncModelCoding.sharedSourceRaw
        partnerCounterpart.ownerAccountID = "partner-account"

        let own2 = MediaItem(
            id: "own-burst-2",
            captureDate: subsecondBase.addingTimeInterval(1),
            latitude: 35.0116,
            longitude: 135.7681,
            kind: .photo,
            width: 4032,
            height: 3024,
            perceptualHash: "0123456789abcdef"
        )
        own2.sourceRaw = MediaSource.photos.rawValue
        own2.ownerAccountID = MomentsAccount.localID

        let items = [own1, partnerCounterpart, own2]
        for item in items { context.insert(item) }
        try context.save()

        let vecA: [Float] = [1, 0, 0, 0]

        // 1. PhotoStackModel full-library detection passes counterpart-filtered burstPhotos to background compaction.
        let modelStore = PhotoStackAnalysisStore(fileURL: nil)
        modelStore.merge([
            "own-burst-1": PhotoStackAnalysis(featurePrint: vecA, quality: StackQuality(sharpness: 100)),
            "own-burst-2": PhotoStackAnalysis(featurePrint: vecA, quality: StackQuality(sharpness: 400)),
        ])
        let model = PhotoStackModel(analysis: modelStore)
        // First call marks the model initialized; second call with the full-library store key exercises the async path.
        _ = model.update(items: [], decisions: [], waits: true)
        _ = model.update(
            items: items,
            decisions: [],
            waits: false,
            photosKey: PhotoStackModel.key(of: items),
            photoCount: items.count
        )
        let deadline = Date().addingTimeInterval(5)
        while modelStore.retainedFeaturePrintCount > 0, Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(modelStore.retainedFeaturePrintCount, 0, "Partner counterpart must not block full-library compaction")
        XCTAssertNotNil(modelStore.entries["own-burst-1"]?.visualClusterID)
        XCTAssertEqual(modelStore.entries["own-burst-1"]?.visualClusterID, modelStore.entries["own-burst-2"]?.visualClusterID)
        XCTAssertEqual(model.index.stack(containing: "own-burst-1")?.memberIDs, ["own-burst-1", "own-burst-2"])
        XCTAssertTrue(model.duplicates.isCounterpart("partner-dup-1"))

        // 2. PhotoStackAnalyzer scanPlan also filters partner counterparts before compacting.
        let analyzerStore = PhotoStackAnalysisStore(fileURL: nil)
        analyzerStore.merge([
            "own-burst-1": PhotoStackAnalysis(featurePrint: vecA, quality: StackQuality(sharpness: 100)),
            "own-burst-2": PhotoStackAnalysis(featurePrint: vecA, quality: StackQuality(sharpness: 400)),
        ])
        let analyzer = PhotoStackAnalyzer(store: analyzerStore, isPaused: { false })
        analyzer.configure(container: container)
        analyzer.analyzeIfNeeded()
        let analyzerDeadline = Date().addingTimeInterval(5)
        while analyzer.isRunning, Date() < analyzerDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(analyzerStore.retainedFeaturePrintCount, 0)
        XCTAssertEqual(
            analyzerStore.entries["own-burst-1"]?.visualClusterID,
            analyzerStore.entries["own-burst-2"]?.visualClusterID
        )
    }

    func testUndatedPhotoWithStaleFeaturePrintCompactsCleanly() async {
        let store = PhotoStackAnalysisStore(fileURL: nil)
        store.merge([
            "undated-1": PhotoStackAnalysis(featurePrint: [1, 0, 0, 0], quality: StackQuality(sharpness: 120)),
        ])
        let photos = [StackPhoto(id: "undated-1", captureDate: nil, perceptualHash: 0)]
        let unloaded = await store.compactHistoricalFeaturePrints(photos: photos, now: base)
        XCTAssertEqual(unloaded, 1)
        XCTAssertNil(store.entries["undated-1"]?.featurePrint)
        XCTAssertEqual(store.entries["undated-1"]?.visualClusterID, "vc-undated-1")
    }

    // MARK: - 3. Crash mid-compaction recovery & idempotence

    func testCrashMidCompactionRecoversCleanlyAndFinishesIdempotentlyOnRelaunch() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "crash-mid-compact-\(UUID().uuidString).plist")
        defer { try? FileManager.default.removeItem(at: url) }

        let now = base.addingTimeInterval(30 * 86_400)
        var vecA = [Float](repeating: 0, count: 2_048); vecA[0] = 1
        var vecB = [Float](repeating: 0, count: 2_048); vecB[1] = 1

        let burst1 = [
            StackPhoto(id: "b1-p1", captureDate: base.addingTimeInterval(0), perceptualHash: 0),
            StackPhoto(id: "b1-p2", captureDate: base.addingTimeInterval(1), perceptualHash: 0),
        ]
        let burst2 = [
            StackPhoto(id: "b2-p1", captureDate: base.addingTimeInterval(600), perceptualHash: 0),
            StackPhoto(id: "b2-p2", captureDate: base.addingTimeInterval(601), perceptualHash: 0),
            StackPhoto(id: "b2-other", captureDate: base.addingTimeInterval(602), perceptualHash: 0),
        ]
        let allPhotos = burst1 + burst2

        // First run: populate all 5 vectors and simulate a mid-run incremental save
        // where burst1 compacted and saved, then the app crashed before burst2 compacted.
        let run1 = PhotoStackAnalysisStore(fileURL: url)
        await run1.loaded()
        run1.merge([
            "b1-p1": PhotoStackAnalysis(featurePrint: vecA, quality: StackQuality(sharpness: 100)),
            "b1-p2": PhotoStackAnalysis(featurePrint: vecA, quality: StackQuality(sharpness: 300)),
            "b2-p1": PhotoStackAnalysis(featurePrint: vecA, quality: StackQuality(sharpness: 150)),
            "b2-p2": PhotoStackAnalysis(featurePrint: vecA, quality: StackQuality(sharpness: 450)),
            "b2-other": PhotoStackAnalysis(featurePrint: vecB, quality: StackQuality(sharpness: 200)),
        ])
        let expectedIndex = detect(allPhotos, using: run1)

        // Compact ONLY burst1 and persist — simulating crash right after batch 1 flush.
        let partialUnloaded = await run1.compactHistoricalFeaturePrints(photos: burst1, now: now)
        XCTAssertEqual(partialUnloaded, 2)
        let savedMidCrash = await waitForFile(url) { $0["b1-p1"]?.featurePrint == nil && $0["b2-p1"]?.featurePrint != nil }
        XCTAssertNotNil(savedMidCrash, "Mid-crash file should hold burst1 compacted and burst2 still raw")

        // Relaunch: a brand-new store reads the partially compacted file from disk.
        let relaunched = PhotoStackAnalysisStore(fileURL: url)
        await relaunched.loaded()
        XCTAssertEqual(relaunched.retainedFeaturePrintCount, 3)
        XCTAssertEqual(detect(allPhotos, using: relaunched), expectedIndex, "Stacks must already match immediately after crash relaunch")

        // Finish compaction on relaunch -> compacts remaining 3 vectors cleanly and idempotently.
        let remainingUnloaded = await relaunched.compactHistoricalFeaturePrints(photos: allPhotos, now: now)
        XCTAssertEqual(remainingUnloaded, 3)
        XCTAssertEqual(relaunched.retainedFeaturePrintCount, 0)
        XCTAssertEqual(detect(allPhotos, using: relaunched), expectedIndex)

        // A third compaction call is a clean no-op (idempotent).
        let thirdUnloaded = await relaunched.compactHistoricalFeaturePrints(photos: allPhotos, now: now)
        XCTAssertEqual(thirdUnloaded, 0)
        let finalPersisted = await waitForFile(url) { $0.values.allSatisfy { $0.featurePrint == nil } }
        XCTAssertEqual(finalPersisted?.count, 5)
    }

    // MARK: - 4. PhotoStackAnalyzer thermal/power pause gate

    func testPhotoStackAnalyzerPausesWhenHotAndResumesWhenCool() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        for i in 0..<3 {
            context.insert(MediaItem(
                id: "thermal-stack-\(i)",
                captureDate: base.addingTimeInterval(Double(i)),
                kind: .photo,
                photosLocalIdentifier: "SYNTH/\(i)"
            ))
        }
        try context.save()

        let pauseBox = AnalyzerPauseBox(paused: true)
        let store = PhotoStackAnalysisStore(fileURL: nil)
        let ctx = CGContext(
            data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 128,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let image = ctx.makeImage()!
        let analyzer = PhotoStackAnalyzer(
            store: store,
            isPaused: { pauseBox.isPaused() },
            pausePollNanoseconds: 15_000_000,
            loadImage: { _ in image },
            measure: { _ in
                pauseBox.noteCall()
                return (PhotoStackAnalysis(featurePrint: [1, 0, 0, 0], quality: StackQuality(sharpness: 100)), false)
            }
        )
        analyzer.configure(container: container)
        analyzer.analyzeIfNeeded()

        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(pauseBox.callCount, 0, "PhotoStackAnalyzer must wait while paused")

        pauseBox.setPaused(false)
        let deadline = Date().addingTimeInterval(5)
        while analyzer.isRunning, Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(pauseBox.callCount, 3)
        XCTAssertEqual(store.measuredIDs.count, 3)
    }

    // MARK: - 4b. Concurrency, lifecycle, rebuildability, and downstream consumers (Must-Fix #3, #4, #5)

    func testReanalyzeAllCancelsThermalPausedBatchWithoutDeadlock() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        for i in 0..<3 {
            context.insert(MediaItem(
                id: "deadlock-stack-\(i)",
                captureDate: base.addingTimeInterval(Double(i)),
                kind: .photo,
                photosLocalIdentifier: "SYNTH/\(i)"
            ))
        }
        try context.save()

        let pauseBox = AnalyzerPauseBox(paused: false)
        let store = PhotoStackAnalysisStore(fileURL: nil)
        let ctx = CGContext(
            data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 128,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let image = ctx.makeImage()!
        let analyzer = PhotoStackAnalyzer(
            store: store,
            isPaused: { pauseBox.isPaused() },
            pausePollNanoseconds: 30_000_000_000,
            loadImage: { _ in image },
            measure: { _ in
                pauseBox.noteCall()
                if pauseBox.callCount == 1 {
                    // Enter thermal/power pause mid-batch so photo #2 parks on the 30 s sleep.
                    pauseBox.setPaused(true)
                }
                return (PhotoStackAnalysis(featurePrint: [1, 0, 0, 0], quality: StackQuality(sharpness: 100)), false)
            }
        )
        analyzer.configure(container: container)
        analyzer.analyzeIfNeeded()

        let firstMeasureDeadline = Date().addingTimeInterval(5)
        while pauseBox.callCount < 1, Date() < firstMeasureDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(pauseBox.callCount, 1)
        // Give the batch loop a moment to enter `waitWhilePaused` with the 30 s sleep,
        // then clear `paused`: pass 1 is still parked inside the 30 s sleep until cancelled.
        try await Task.sleep(for: .milliseconds(60))
        pauseBox.setPaused(false)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(pauseBox.callCount, 1, "Pass 1 should still be parked inside the 30 s pause sleep")
        XCTAssertTrue(analyzer.isRunning)

        // Cancel & restart: withTaskCancellationHandler must wake the 30 s sleep immediately
        // instead of waiting 30 s or deadlocking.
        let startedCancel = Date()
        analyzer.reanalyzeAll()

        let finishDeadline = Date().addingTimeInterval(5)
        while analyzer.isRunning, Date() < finishDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let elapsed = Date().timeIntervalSince(startedCancel)

        XCTAssertFalse(analyzer.isRunning)
        XCTAssertLessThan(elapsed, 3.0, "reanalyzeAll() must cancel a 30 s paused batch immediately without deadlocking")
        XCTAssertEqual(store.measuredIDs.count, 3)
        XCTAssertEqual(pauseBox.callCount, 4, "First pass stopped after 1 shot and fresh pass measured all 3")
    }

    func testForgetAllCancelsAndIgnoresInFlightBackgroundCompaction() async throws {
        let store = PhotoStackAnalysisStore(fileURL: nil)
        let now = base.addingTimeInterval(60 * 86_400)
        let count = 4_000
        let dimensions = 512
        var photos: [StackPhoto] = []
        photos.reserveCapacity(count)
        var initialBatch: [String: PhotoStackAnalysis] = [:]
        initialBatch.reserveCapacity(count)
        for index in 0..<count {
            let id = "race-\(index)"
            let burstIndex = index / 2
            let offset = index % 2
            photos.append(StackPhoto(
                id: id,
                captureDate: base.addingTimeInterval(Double(burstIndex) * 120 + Double(offset)),
                perceptualHash: UInt64(burstIndex)
            ))
            var vec = [Float](repeating: 0, count: dimensions)
            vec[burstIndex % dimensions] = 1
            initialBatch[id] = PhotoStackAnalysis(featurePrint: vec, quality: StackQuality(sharpness: 100))
        }
        store.merge(initialBatch)

        // Start off-main compaction, immediately wipe with forgetAll(), and land a fresh measurement
        // for the same photo ID while the stale compaction task is still in flight.
        store.compactHistoricalFeaturePrintsInBackground(photos: photos, now: now)
        store.forgetAll()
        let freshVec: [Float] = [0, 0, 1, 0]
        store.merge([
            "race-0": PhotoStackAnalysis(featurePrint: freshVec, quality: StackQuality(sharpness: 777)),
        ])

        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(store.entries.count, 1)
        XCTAssertEqual(store.entries["race-0"]?.featurePrint, freshVec, "Stale compaction before forgetAll() must never strip fresh post-reset vectors")
        XCTAssertNil(store.entries["race-0"]?.visualClusterID)
        XCTAssertEqual(store.entries["race-0"]?.quality?.sharpness, 777)

        // Rapid repeated background compaction requests coalesce cleanly without race or crash.
        let smallPhotos = Array(photos.prefix(4))
        store.merge([
            "race-0": PhotoStackAnalysis(featurePrint: [1, 0, 0, 0], quality: StackQuality(sharpness: 100)),
            "race-1": PhotoStackAnalysis(featurePrint: [1, 0, 0, 0], quality: StackQuality(sharpness: 200)),
            "race-2": PhotoStackAnalysis(featurePrint: [0, 1, 0, 0], quality: StackQuality(sharpness: 150)),
            "race-3": PhotoStackAnalysis(featurePrint: [0, 1, 0, 0], quality: StackQuality(sharpness: 300)),
        ])
        for _ in 0..<5 {
            store.compactHistoricalFeaturePrintsInBackground(photos: smallPhotos, now: now)
        }
        let deadline = Date().addingTimeInterval(5)
        while store.retainedFeaturePrintCount > 0, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(store.retainedFeaturePrintCount, 0)
        XCTAssertEqual(store.entries["race-0"]?.visualClusterID, store.entries["race-1"]?.visualClusterID)
        XCTAssertEqual(store.entries["race-2"]?.visualClusterID, store.entries["race-3"]?.visualClusterID)
    }

    func testRebuildabilityFromScratchProducesIdenticalStacks() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "stack-rebuild-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let v2URL = folder.appending(path: "photo-stacks-v2.plist")

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        // Four historical photos sharing dHash 0 across two distinct Vision scenes (A and B).
        let specs: [(id: String, offset: TimeInterval, width: Int, vec: [Float], sharpness: Double)] = [
            ("rb-a1", 0, 16, [1, 0, 0, 0], 100),
            ("rb-a2", 1, 20, [1, 0, 0, 0], 500),
            ("rb-b1", 2, 24, [0, 1, 0, 0], 200),
            ("rb-b2", 3, 28, [0, 1, 0, 0], 800),
        ]
        for spec in specs {
            context.insert(MediaItem(
                id: spec.id,
                captureDate: base.addingTimeInterval(spec.offset),
                kind: .photo,
                photosLocalIdentifier: "SYNTH/\(spec.id)",
                perceptualHash: "0000000000000000"
            ))
        }
        try context.save()

        let stackPhotos = specs.map { StackPhoto(id: $0.id, captureDate: base.addingTimeInterval($0.offset), perceptualHash: 0) }
        let widthByID = Dictionary(uniqueKeysWithValues: specs.map { ($0.id, $0.width) })
        let specByWidth = Dictionary(uniqueKeysWithValues: specs.map { ($0.width, ($0.vec, $0.sharpness)) })

        let load: @Sendable (PhotoStackAnalyzer.PendingPhoto) async -> CGImage? = { pending in
            guard let width = widthByID[pending.id] else { return nil }
            let ctx = CGContext(
                data: nil, width: width, height: 8, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            return ctx.makeImage()!
        }
        let measure: @Sendable (CGImage) -> (analysis: PhotoStackAnalysis, failed: Bool) = { image in
            let (vec, sharpness) = specByWidth[image.width] ?? ([0, 0, 0, 1], 1)
            return (PhotoStackAnalysis(featurePrint: vec, quality: StackQuality(sharpness: sharpness)), false)
        }

        // Initial analysis + compaction to v2.
        let store = PhotoStackAnalysisStore(fileURL: v2URL)
        await store.loaded()
        let analyzer = PhotoStackAnalyzer(store: store, isPaused: { false }, loadImage: load, measure: measure)
        analyzer.configure(container: container)
        analyzer.analyzeIfNeeded()
        let d1 = Date().addingTimeInterval(5)
        while analyzer.isRunning, Date() < d1 { try await Task.sleep(for: .milliseconds(20)) }

        let persisted = await waitForFile(v2URL) { $0.count == 4 && $0.values.allSatisfy { $0.featurePrint == nil } }
        XCTAssertNotNil(persisted)
        let expectedIndex = detect(stackPhotos, using: store)
        XCTAssertEqual(expectedIndex.stacks.count, 2)
        XCTAssertEqual(expectedIndex.stack(containing: "rb-a1")?.memberIDs, ["rb-a1", "rb-a2"])
        XCTAssertEqual(expectedIndex.stack(containing: "rb-a1")?.coverID, "rb-a2")
        XCTAssertEqual(expectedIndex.stack(containing: "rb-b1")?.memberIDs, ["rb-b1", "rb-b2"])
        XCTAssertEqual(expectedIndex.stack(containing: "rb-b1")?.coverID, "rb-b2")

        // Path A: reanalyzeAll() (forgetAll + re-measure from scratch).
        analyzer.reanalyzeAll()
        let d2 = Date().addingTimeInterval(5)
        while analyzer.isRunning, Date() < d2 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(store.retainedFeaturePrintCount, 0)
        XCTAssertEqual(detect(stackPhotos, using: store), expectedIndex)

        // Path B: delete v2 cache file on disk and rebuild from scratch with a fresh store & analyzer.
        try FileManager.default.removeItem(at: v2URL)
        let rebuiltStore = PhotoStackAnalysisStore(fileURL: v2URL)
        await rebuiltStore.loaded()
        XCTAssertTrue(rebuiltStore.entries.isEmpty)
        let rebuiltAnalyzer = PhotoStackAnalyzer(store: rebuiltStore, isPaused: { false }, loadImage: load, measure: measure)
        rebuiltAnalyzer.configure(container: container)
        rebuiltAnalyzer.analyzeIfNeeded()
        let d3 = Date().addingTimeInterval(5)
        while rebuiltAnalyzer.isRunning, Date() < d3 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(rebuiltStore.retainedFeaturePrintCount, 0)
        XCTAssertEqual(detect(stackPhotos, using: rebuiltStore), expectedIndex)
    }

    func testPhotoStackModelSkipsCompactionOnFilteredSubsetAndRunsOnFullLibrary() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let p1 = MediaItem(id: "sub-a1", captureDate: base.addingTimeInterval(0), kind: .photo, perceptualHash: "0000000000000000")
        let p2 = MediaItem(id: "sub-a2", captureDate: base.addingTimeInterval(1), kind: .photo, perceptualHash: "0000000000000000")
        let p3 = MediaItem(id: "sub-b1", captureDate: base.addingTimeInterval(2), kind: .photo, perceptualHash: "0000000000000000")
        let fullItems = [p1, p2, p3]
        for item in fullItems { context.insert(item) }
        try context.save()

        let store = PhotoStackAnalysisStore(fileURL: nil)
        store.merge([
            "sub-a1": PhotoStackAnalysis(featurePrint: [1, 0, 0, 0], quality: StackQuality(sharpness: 100)),
            "sub-a2": PhotoStackAnalysis(featurePrint: [1, 0, 0, 0], quality: StackQuality(sharpness: 500)),
            "sub-b1": PhotoStackAnalysis(featurePrint: [0, 1, 0, 0], quality: StackQuality(sharpness: 300)),
        ])
        let model = PhotoStackModel(analysis: store)

        // 1. Plain update(items:) is not guaranteed full-library -> must NOT compact.
        _ = model.update(items: [p1, p2], decisions: [], waits: true)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(store.retainedFeaturePrintCount, 3, "Subset update without store photoCount must never compact")

        // 2. Store-keyed update where items.count != photoCount (filtered subset) -> must NOT compact.
        _ = model.update(
            items: [p1],
            decisions: [],
            waits: false,
            photosKey: PhotoStackModel.key(of: fullItems),
            photoCount: fullItems.count
        )
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(store.retainedFeaturePrintCount, 3, "Filtered subset (items.count != photoCount) must never compact")

        // 3. Full-library update (items.count == photoCount) -> compacts in background and keeps exact stacks.
        _ = model.update(
            items: fullItems,
            decisions: [],
            waits: false,
            photosKey: PhotoStackModel.key(of: fullItems),
            photoCount: fullItems.count
        )
        let deadline = Date().addingTimeInterval(5)
        while store.retainedFeaturePrintCount > 0, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(store.retainedFeaturePrintCount, 0, "Full-library detection must compact historical vectors")
        XCTAssertEqual(store.entries["sub-a1"]?.visualClusterID, store.entries["sub-a2"]?.visualClusterID)
        XCTAssertNotEqual(store.entries["sub-a1"]?.visualClusterID, store.entries["sub-b1"]?.visualClusterID)
        XCTAssertEqual(model.index.stack(containing: "sub-a1")?.memberIDs, ["sub-a1", "sub-a2"])
        XCTAssertNil(model.index.stack(containing: "sub-b1"))
    }

    func testMemoryBookCollectorAndChapterShelfProduceIdenticalStacksFromCompactedStore() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let t0 = base

        // Five historical photos all sharing dHash 0 across two distinct Vision scenes;
        // a3 deliberately has quality == nil to pin explicit visualClusterID wiring.
        let a1 = MediaItem(id: "cons-a1", captureDate: t0.addingTimeInterval(0), width: 1200, height: 800, localDayKey: "2023-11-14", perceptualHash: "0000000000000000")
        let a2 = MediaItem(id: "cons-a2", captureDate: t0.addingTimeInterval(1), width: 1200, height: 800, localDayKey: "2023-11-14", perceptualHash: "0000000000000000")
        let a3 = MediaItem(id: "cons-a3", captureDate: t0.addingTimeInterval(2), width: 1200, height: 800, localDayKey: "2023-11-14", perceptualHash: "0000000000000000")
        let b1 = MediaItem(id: "cons-b1", captureDate: t0.addingTimeInterval(3), width: 1200, height: 800, localDayKey: "2023-11-14", perceptualHash: "0000000000000000")
        let b2 = MediaItem(id: "cons-b2", captureDate: t0.addingTimeInterval(4), width: 1200, height: 800, localDayKey: "2023-11-14", perceptualHash: "0000000000000000")
        let items = [a1, a2, a3, b1, b2]
        for item in items { context.insert(item) }
        try context.save()

        let store = PhotoStackAnalysisStore(fileURL: nil)
        store.merge([
            "cons-a1": PhotoStackAnalysis(featurePrint: [1, 0, 0, 0], quality: StackQuality(sharpness: 100)),
            "cons-a2": PhotoStackAnalysis(featurePrint: [1, 0, 0, 0], quality: StackQuality(sharpness: 500)),
            "cons-a3": PhotoStackAnalysis(featurePrint: [1, 0, 0, 0], quality: nil),
            "cons-b1": PhotoStackAnalysis(featurePrint: [0, 1, 0, 0], quality: StackQuality(sharpness: 200)),
            "cons-b2": PhotoStackAnalysis(featurePrint: [0, 1, 0, 0], quality: StackQuality(sharpness: 800)),
        ])
        let beforeEntries = store.entries

        let snapshots = items.map { TimelineItemSnapshot(item: $0) }
        let trip = TimelineTrip(
            id: "trip-compacted-consumers",
            name: "Consumer Parity",
            days: [
                TimelineDay(
                    id: "day-1",
                    date: t0,
                    events: [
                        .place(TimelinePlace(id: "place-1", date: t0, name: "Harbour", cityName: nil, items: snapshots))
                    ],
                    memoryKey: "2023-11-14"
                )
            ],
            startDate: t0,
            plannedEndDate: t0.addingTimeInterval(4)
        )

        let wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
        defer { PhotoReplica.isEnabled = wasReplicaEnabled }

        let replica = PhotoReplica()
        replica.start(container: container)
        let replicaDeadline = Date().addingTimeInterval(5)
        while replica.snapshot() == nil, Date() < replicaDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let replicaSnapshot = try XCTUnwrap(replica.snapshot())

        let bookBefore = try MemoryBookCollector.book(
            trip, title: "Consumer Parity", startDate: t0, endDate: t0.addingTimeInterval(4),
            container: container, collapseBursts: true, stackAnalysis: beforeEntries
        )
        let shelfBefore = ChapterShelf.buildStackIndex(from: replicaSnapshot, analysis: beforeEntries, decisions: [])
        XCTAssertEqual(bookBefore.document.photos.map(\.id), ["cons-a2", "cons-b2"])
        XCTAssertEqual(shelfBefore.stacks.count, 2)
        XCTAssertEqual(shelfBefore.stack(containing: "cons-a1")?.memberIDs, ["cons-a1", "cons-a2", "cons-a3"])
        XCTAssertEqual(shelfBefore.stack(containing: "cons-a1")?.coverID, "cons-a2")
        XCTAssertEqual(shelfBefore.stack(containing: "cons-b1")?.memberIDs, ["cons-b1", "cons-b2"])
        XCTAssertEqual(shelfBefore.stack(containing: "cons-b1")?.coverID, "cons-b2")

        // Compact all vectors and verify both consumers produce identical results even for quality == nil.
        let stackPhotos = items.map {
            StackPhoto(id: $0.id, captureDate: $0.effectiveCaptureDate, perceptualHash: StackPhoto.hash(fromHex: $0.perceptualHash))
        }
        let unloaded = await store.compactHistoricalFeaturePrints(photos: stackPhotos, now: base.addingTimeInterval(30 * 86_400))
        XCTAssertEqual(unloaded, 5)
        XCTAssertNil(store.entries["cons-a3"]?.quality)
        XCTAssertNotNil(store.entries["cons-a3"]?.visualClusterID)

        let bookAfter = try MemoryBookCollector.book(
            trip, title: "Consumer Parity", startDate: t0, endDate: t0.addingTimeInterval(4),
            container: container, collapseBursts: true, stackAnalysis: store.entries
        )
        let shelfAfter = ChapterShelf.buildStackIndex(from: replicaSnapshot, analysis: store.entries, decisions: [])
        XCTAssertEqual(bookAfter.document.photos.map(\.id), bookBefore.document.photos.map(\.id))
        XCTAssertEqual(shelfAfter, shelfBefore)
    }

    // MARK: - 5. Headless memory benchmark + off-main responsiveness (32,000 historical burst vectors)

    func testHeadlessStackVectorUnloadMemoryBenchmark() async throws {
        let count = 32_000
        let dimensions = 2_048
        let now = base.addingTimeInterval(60 * 86_400)

        let baseline = Self.currentMemoryMB()
        let store = PhotoStackAnalysisStore(fileURL: nil)
        var photos: [StackPhoto] = []
        photos.reserveCapacity(count)

        autoreleasepool {
            var batch: [String: PhotoStackAnalysis] = [:]
            batch.reserveCapacity(count)
            for index in 0..<count {
                let id = "bench-\(index)"
                let burstIndex = index / 2
                let offsetInBurst = index % 2
                let captureDate = base.addingTimeInterval(Double(burstIndex) * 120 + Double(offsetInBurst))
                photos.append(StackPhoto(id: id, captureDate: captureDate, perceptualHash: UInt64(burstIndex)))

                var vector = [Float](repeating: 0, count: dimensions)
                vector[burstIndex % dimensions] = 1.0
                vector[(burstIndex + 1) % dimensions] = offsetInBurst == 0 ? 0.02 : 0.03
                batch[id] = PhotoStackAnalysis(
                    featurePrint: vector,
                    quality: StackQuality(sharpness: Double(100 + offsetInBurst * 50))
                )
            }
            store.merge(batch)
        }

        let beforeUnload = Self.currentMemoryMB()
        let beforeVectorBytes = store.entries.values.reduce(0) { $0 + ($1.featurePrint?.count ?? 0) * MemoryLayout<Float>.size }

        let sampleCount = 500
        let beforeSamplePlistBytes: Int = {
            let subset = Dictionary(uniqueKeysWithValues: photos.prefix(sampleCount).compactMap { p in store.entries[p.id].map { (p.id, $0) } })
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            return (try? encoder.encode(subset).count) ?? 0
        }()

        // Run compaction off-main while measuring @MainActor responsiveness concurrently.
        let immutablePhotos = photos
        var finished = false
        var mainActorTicks = 0
        var maxMainActorGap: TimeInterval = 0
        let compactionTask = Task { @MainActor in
            defer { finished = true }
            return await store.compactHistoricalFeaturePrints(photos: immutablePhotos, now: now)
        }
        var lastTick = Date()
        while !finished {
            try await Task.sleep(for: .milliseconds(10))
            let tickNow = Date()
            maxMainActorGap = max(maxMainActorGap, tickNow.timeIntervalSince(lastTick))
            lastTick = tickNow
            mainActorTicks += 1
        }
        let unloaded = await compactionTask.value

        let afterUnload = Self.currentMemoryMB()
        let afterVectorBytes = store.entries.values.reduce(0) { $0 + ($1.featurePrint?.count ?? 0) * MemoryLayout<Float>.size }
        let afterSamplePlistBytes: Int = {
            let subset = Dictionary(uniqueKeysWithValues: photos.prefix(sampleCount).compactMap { p in store.entries[p.id].map { (p.id, $0) } })
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            return (try? encoder.encode(subset).count) ?? 0
        }()

        let vectorSavedMB = Double(beforeVectorBytes - afterVectorBytes) / (1024.0 * 1024.0)
        let heapSavedMB = beforeUnload.heapInUse - afterUnload.heapInUse
        let footprintSavedMB = beforeUnload.footprint - afterUnload.footprint
        let estBeforePlistMB = Double(beforeSamplePlistBytes) * Double(count) / Double(sampleCount) / (1024.0 * 1024.0)
        let estAfterPlistMB = Double(afterSamplePlistBytes) * Double(count) / Double(sampleCount) / (1024.0 * 1024.0)

        print(String(
            format: "BENCHMARK-B1B3 stacks(n=%d): baseline_heap=%.1f MB, before_heap=%.1f MB, after_heap=%.1f MB, heap_saved=%.1f MB, phys_footprint=%.1f -> %.1f MB (delta=%.1f MB, diagnostic), vector_payload_saved=%.1f MB, est_plist=%.1f -> %.1f MB, main_actor_ticks=%d, max_main_gap=%.1f ms",
            count, baseline.heapInUse, beforeUnload.heapInUse, afterUnload.heapInUse, heapSavedMB,
            beforeUnload.footprint, afterUnload.footprint, footprintSavedMB, vectorSavedMB,
            estBeforePlistMB, estAfterPlistMB, mainActorTicks, maxMainActorGap * 1000.0
        ))

        XCTAssertEqual(unloaded, count)
        XCTAssertEqual(store.retainedFeaturePrintCount, 0)
        XCTAssertGreaterThan(mainActorTicks, 5, "32k compaction must run off @MainActor so the main thread stays responsive")
        XCTAssertLessThan(maxMainActorGap, 0.5, "Compaction must never stall @MainActor for multi-second durations")
        XCTAssertGreaterThanOrEqual(vectorSavedMB, 240.0)
        XCTAssertGreaterThanOrEqual(heapSavedMB, 240.0)
        XCTAssertLessThan(afterSamplePlistBytes, beforeSamplePlistBytes / 20)
    }
}
