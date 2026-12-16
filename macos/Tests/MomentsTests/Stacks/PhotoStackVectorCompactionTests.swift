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

    // MARK: - 1. Old library with legacy v1 vectors + downgrade readability

    func testOldLibraryWithLegacyV1VectorsCompactsLosslesslyAndDowngradesCleanly() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "legacy-v1-stacks-\(UUID().uuidString).plist")
        defer { try? FileManager.default.removeItem(at: url) }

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
        try legacyData.write(to: url, options: .atomic)

        // Load legacy file into current store.
        let store = PhotoStackAnalysisStore(fileURL: url)
        await store.loaded()
        XCTAssertEqual(store.retainedFeaturePrintCount, 3)

        // All 3 share the same dHash (0), so Vision similarity is required to keep legacy-b1 apart.
        let photos = [
            StackPhoto(id: "legacy-a1", captureDate: base.addingTimeInterval(0), perceptualHash: 0),
            StackPhoto(id: "legacy-a2", captureDate: base.addingTimeInterval(1), perceptualHash: 0),
            StackPhoto(id: "legacy-b1", captureDate: base.addingTimeInterval(2), perceptualHash: 0),
        ]
        let beforeIndex = detect(photos, using: store)
        XCTAssertEqual(beforeIndex.stacks.count, 1)
        XCTAssertEqual(beforeIndex.stack(containing: "legacy-a1")?.memberIDs, ["legacy-a1", "legacy-a2"])
        XCTAssertEqual(beforeIndex.stack(containing: "legacy-a1")?.coverID, "legacy-a2")
        XCTAssertNil(beforeIndex.stack(containing: "legacy-b1"))

        let now = base.addingTimeInterval(30 * 86_400)
        let unloaded = store.compactHistoricalFeaturePrints(photos: photos, now: now)
        XCTAssertEqual(unloaded, 3)
        XCTAssertEqual(store.retainedFeaturePrintCount, 0)
        XCTAssertEqual(detect(photos, using: store), beforeIndex, "Bursts and covers must stay identical after legacy compaction")

        // Wait for compacted file to persist and verify size drop + reload parity.
        let persisted = await waitForFile(url) { $0["legacy-a1"]?.featurePrint == nil && $0["legacy-a1"]?.visualClusterID != nil }
        XCTAssertNotNil(persisted)
        let compactedData = try Data(contentsOf: url)
        XCTAssertLessThan(compactedData.count, legacyData.count / 10, "Compacted plist must shrink drastically")

        // Downgrade check: an older app decoding only LegacyPhotoStackAnalysisV1 reads the file without throwing
        // and retains all StackQuality measurements.
        let downgraded = try PropertyListDecoder().decode([String: LegacyPhotoStackAnalysisV1].self, from: compactedData)
        XCTAssertEqual(downgraded.count, 3)
        XCTAssertNil(downgraded["legacy-a1"]?.featurePrint)
        XCTAssertEqual(downgraded["legacy-a2"]?.quality?.sharpness, 480)
        XCTAssertEqual(downgraded["legacy-a2"]?.quality?.faceCount, 1)
    }

    // MARK: - 2. Partially compacted library (settled + already compacted + incomplete/retrying + recent)

    func testPartiallyCompactedLibraryPreservesExistingAndSkipsIncompleteOrRecentChains() {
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
            "done-1": PhotoStackAnalysis(featurePrint: nil, quality: StackQuality(sharpness: 100, visualClusterID: "vc-done-1"), visualClusterID: "vc-done-1"),
            "done-2": PhotoStackAnalysis(featurePrint: nil, quality: StackQuality(sharpness: 350, visualClusterID: "vc-done-1"), visualClusterID: "vc-done-1"),
            "todo-a1": PhotoStackAnalysis(featurePrint: vecA, quality: StackQuality(sharpness: 200)),
            "todo-a2": PhotoStackAnalysis(featurePrint: vecA, quality: StackQuality(sharpness: 500)),
            "todo-b1": PhotoStackAnalysis(featurePrint: vecB, quality: StackQuality(sharpness: 250)),
            "retry-1": PhotoStackAnalysis(featurePrint: vecA, quality: StackQuality(sharpness: 180)),
            "retry-2": PhotoStackAnalysis(featurePrint: nil, quality: nil, failedTries: 1),
            "recent-1": PhotoStackAnalysis(featurePrint: vecA, quality: StackQuality(sharpness: 150)),
            "recent-2": PhotoStackAnalysis(featurePrint: vecA, quality: StackQuality(sharpness: 420)),
        ])

        let beforeIndex = detect(photos, using: store)
        let unloaded = store.compactHistoricalFeaturePrints(photos: photos, now: now)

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
        let partialUnloaded = run1.compactHistoricalFeaturePrints(photos: burst1, now: now)
        XCTAssertEqual(partialUnloaded, 2)
        let savedMidCrash = await waitForFile(url) { $0["b1-p1"]?.featurePrint == nil && $0["b2-p1"]?.featurePrint != nil }
        XCTAssertNotNil(savedMidCrash, "Mid-crash file should hold burst1 compacted and burst2 still raw")

        // Relaunch: a brand-new store reads the partially compacted file from disk.
        let relaunched = PhotoStackAnalysisStore(fileURL: url)
        await relaunched.loaded()
        XCTAssertEqual(relaunched.retainedFeaturePrintCount, 3)
        XCTAssertEqual(detect(allPhotos, using: relaunched), expectedIndex, "Stacks must already match immediately after crash relaunch")

        // Finish compaction on relaunch -> compacts remaining 3 vectors cleanly and idempotently.
        let remainingUnloaded = relaunched.compactHistoricalFeaturePrints(photos: allPhotos, now: now)
        XCTAssertEqual(remainingUnloaded, 3)
        XCTAssertEqual(relaunched.retainedFeaturePrintCount, 0)
        XCTAssertEqual(detect(allPhotos, using: relaunched), expectedIndex)

        // A third compaction call is a clean no-op (idempotent).
        XCTAssertEqual(relaunched.compactHistoricalFeaturePrints(photos: allPhotos, now: now), 0)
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

    // MARK: - 5. Headless memory benchmark (32,000 historical burst vectors)

    func testHeadlessStackVectorUnloadMemoryBenchmark() throws {
        let count = 32_000
        let dimensions = 2_048
        let now = base.addingTimeInterval(60 * 86_400)

        let baseline = Self.currentMemoryMB()
        let store = PhotoStackAnalysisStore(fileURL: nil)
        var photos: [StackPhoto] = []
        photos.reserveCapacity(count)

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
        batch.removeAll(keepingCapacity: false)

        let beforeUnload = Self.currentMemoryMB()
        let beforeVectorBytes = store.entries.values.reduce(0) { $0 + ($1.featurePrint?.count ?? 0) * MemoryLayout<Float>.size }

        let sampleCount = 500
        let beforeSamplePlistBytes: Int = {
            let subset = Dictionary(uniqueKeysWithValues: photos.prefix(sampleCount).compactMap { p in store.entries[p.id].map { (p.id, $0) } })
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            return (try? encoder.encode(subset).count) ?? 0
        }()

        let unloaded = store.compactHistoricalFeaturePrints(photos: photos, now: now)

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
            format: "BENCHMARK-B1B3 stacks(n=%d): baseline_heap=%.1f MB, before_heap=%.1f MB, after_heap=%.1f MB, heap_saved=%.1f MB, phys_footprint=%.1f -> %.1f MB (immediate_drop=%.1f MB), vector_payload_saved=%.1f MB, est_plist=%.1f -> %.1f MB",
            count, baseline.heapInUse, beforeUnload.heapInUse, afterUnload.heapInUse, heapSavedMB,
            beforeUnload.footprint, afterUnload.footprint, footprintSavedMB, vectorSavedMB,
            estBeforePlistMB, estAfterPlistMB
        ))

        XCTAssertEqual(unloaded, count)
        XCTAssertEqual(store.retainedFeaturePrintCount, 0)
        XCTAssertGreaterThanOrEqual(vectorSavedMB, 240.0)
        XCTAssertGreaterThanOrEqual(heapSavedMB, 240.0)
        XCTAssertGreaterThan(footprintSavedMB, 0.0)
        XCTAssertLessThan(afterSamplePlistBytes, beforeSamplePlistBytes / 20)
    }
}
