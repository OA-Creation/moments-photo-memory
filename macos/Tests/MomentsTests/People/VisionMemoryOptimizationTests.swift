import CoreGraphics
import Darwin
import Foundation
import MomentsCore
import SwiftData
import Vision
import XCTest
@testable import Moments

private final class MutableThermalBox: @unchecked Sendable {
    private let lock = NSLock()
    private var lowPower: Bool
    private var thermal: BackgroundThermalState

    init(lowPower: Bool = false, thermal: BackgroundThermalState = .nominal) {
        self.lowPower = lowPower
        self.thermal = thermal
    }

    func set(lowPower: Bool, thermal: BackgroundThermalState) {
        lock.lock()
        self.lowPower = lowPower
        self.thermal = thermal
        lock.unlock()
    }

    func snapshot() -> (lowPowerMode: Bool, thermalState: BackgroundThermalState) {
        lock.lock()
        defer { lock.unlock() }
        return (lowPower, thermal)
    }
}

private final class CallRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private var total = 0
    private var threadMainFlags: [Bool] = []

    func record(_ key: String) {
        lock.lock()
        counts[key, default: 0] += 1
        total += 1
        threadMainFlags.append(Thread.isMainThread)
        lock.unlock()
    }

    var totalCount: Int { lock.withLock { total } }
    var countsByKey: [String: Int] { lock.withLock { counts } }
    var ranOnMainThread: Bool { lock.withLock { threadMainFlags.contains(true) } }
}

private final class DeinitTrackedModel: @unchecked Sendable {
    let payload: [UInt8]
    init(bytes: Int = 1_024) {
        self.payload = [UInt8](repeating: 7, count: bytes)
    }
}

@MainActor
final class VisionMemoryOptimizationTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_700_000_000)

    nonisolated private static func syntheticImage(width: Int = 112, height: Int = 112) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(red: 0.4, green: 0.5, blue: 0.6, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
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

    // MARK: - 1. SFace Lazy-Load & Idle Release

    func testSFaceLazyLoadsOnFirstEmbeddingAndReleasesAfterIdleTimeout() async throws {
        let loads = CallRecorder()
        weak var weakModel: DeinitTrackedModel?
        let embedder = SFaceCoreMLEmbedder(idleTimeout: 0.12) {
            loads.record("load")
            let model = DeinitTrackedModel(bytes: 64 * 1024)
            weakModel = model
            return { _ in
                _ = model.payload.first
                return [Float](repeating: 0.1, count: 128)
            }
        }

        XCTAssertTrue(embedder.isAvailable)
        XCTAssertFalse(embedder.isModelLoaded, "init must not load SFace synchronously")
        XCTAssertEqual(loads.totalCount, 0)

        let crop = Self.syntheticImage()
        let first = try embedder.embedding(for: crop)
        XCTAssertEqual(first.count, 128)
        XCTAssertTrue(embedder.isModelLoaded)
        XCTAssertEqual(loads.totalCount, 1)
        XCTAssertNotNil(weakModel)

        // Second call while active reuses the loaded model without reloading.
        _ = try embedder.embedding(for: crop)
        XCTAssertEqual(loads.totalCount, 1)

        // Wait past idleTimeout -> model must be released and deallocated.
        let deadline = Date().addingTimeInterval(2.0)
        while embedder.isModelLoaded, Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(embedder.isModelLoaded, "SFace model must unload after idle timeout")
        XCTAssertNil(weakModel, "Unloaded SFace model must be deallocated")

        // Next call transparently reloads the model.
        _ = try embedder.embedding(for: crop)
        XCTAssertTrue(embedder.isModelLoaded)
        XCTAssertEqual(loads.totalCount, 2)
        XCTAssertEqual(SFaceCoreMLEmbedder.defaultIdleTimeout, 60)
    }

    func testSFaceConcurrentFirstEmbeddingLoadsModelOnce() async throws {
        let loads = CallRecorder()
        let embedder = SFaceCoreMLEmbedder(idleTimeout: 0) {
            loads.record("load")
            Thread.sleep(forTimeInterval: 0.05)
            return { _ in [Float](repeating: 0.25, count: 128) }
        }
        let crop = Self.syntheticImage()
        async let v1: [Float] = Task.detached { try embedder.embedding(for: crop) }.value
        async let v2: [Float] = Task.detached { try embedder.embedding(for: crop) }.value
        let (r1, r2) = try await (v1, v2)
        XCTAssertEqual(r1.count, 128)
        XCTAssertEqual(r2.count, 128)
        XCTAssertEqual(loads.totalCount, 1, "Concurrent callers must serialize first-time model load")
        embedder.unloadIfIdle()
        XCTAssertFalse(embedder.isModelLoaded)
    }

    // MARK: - 2. Thermal / Power Gate Across Vision Scanners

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

        let thermal = MutableThermalBox(lowPower: false, thermal: .serious)
        let gate = BackgroundWorkGate(pollIntervalNanoseconds: 15_000_000, stateProvider: { thermal.snapshot() })
        let store = PhotoStackAnalysisStore(fileURL: nil)
        let measuredCalls = CallRecorder()
        let image = Self.syntheticImage(width: 64, height: 64)
        let analyzer = PhotoStackAnalyzer(
            store: store,
            gate: gate,
            loadImage: { _ in image },
            measure: { _ in
                measuredCalls.record("measure")
                return (PhotoStackAnalysis(featurePrint: [1, 0, 0, 0], quality: StackQuality(sharpness: 100)), false)
            }
        )
        analyzer.configure(container: container)
        analyzer.analyzeIfNeeded()

        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(measuredCalls.totalCount, 0, "PhotoStackAnalyzer must not run Vision while thermal state is .serious")

        thermal.set(lowPower: false, thermal: .nominal)
        let deadline = Date().addingTimeInterval(5)
        while analyzer.isRunning, Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(measuredCalls.totalCount, 3)
        XCTAssertEqual(store.measuredIDs.count, 3)
    }

    func testVisualSceneAndScreenImageSweepsPauseWhenLowPowerAndResume() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        container.mainContext.insert(MediaItem(id: "gate-photo-1", kind: .photo, photosLocalIdentifier: "SYNTH/gate-1"))
        try container.mainContext.save()

        let thermal = MutableThermalBox(lowPower: true, thermal: .nominal)
        let gate = BackgroundWorkGate(pollIntervalNanoseconds: 15_000_000, stateProvider: { thermal.snapshot() })
        let calls = CallRecorder()
        let image = Self.syntheticImage(width: 64, height: 64)

        let sceneURL = FileManager.default.temporaryDirectory.appending(path: "gate-scene-\(UUID().uuidString).json")
        let screenURL = FileManager.default.temporaryDirectory.appending(path: "gate-screen-\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: sceneURL)
            try? FileManager.default.removeItem(at: screenURL)
        }
        let sceneCache = VisualSceneTagCache(fileURL: sceneURL, version: "test")
        let screenChecks = ScreenImageChecks(fileURL: screenURL, rules: "test")
        let decisions = LibraryDecisions()

        let task = Task {
            async let s1 = VisualSceneSweep.run(
                container: container,
                cache: sceneCache,
                throttleNanoseconds: 0,
                gate: gate,
                load: { _ in image },
                classify: { _ in calls.record("scene"); return [("beach", 0.92)] }
            )
            async let s2 = ScreenImageSweep.run(
                container: container,
                checks: screenChecks,
                decisions: decisions,
                gate: gate,
                load: { _ in image },
                classify: { _ in calls.record("screen"); return [("beach", 0.92)] }
            )
            return await (s1, s2)
        }

        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(calls.totalCount, 0, "Both sweeps must pause in Low Power Mode")

        thermal.set(lowPower: false, thermal: .nominal)
        let (sceneOutcome, screenOutcome) = await task.value
        XCTAssertEqual(sceneOutcome.classified, 1)
        XCTAssertEqual(screenOutcome.checked, 1)
    }

    // MARK: - 3. Duplicate Vision Scan Dedupe + Pinned ScreenImageSweep Output

    func testScreenImageAndVisualSceneSweepsShareOneVisionPassWithIdenticalScreenOutput() async throws {
        func makeFixtureContainer() throws -> ModelContainer {
            let container = try MomentsPersistence.makeContainer(inMemory: true)
            let context = container.mainContext
            context.insert(MediaItem(id: "dedupe-order-page", kind: .photo, width: 1_170, height: 2_532, photosLocalIdentifier: "SYNTH/order"))
            context.insert(MediaItem(id: "dedupe-beach", kind: .photo, width: 4_000, height: 3_000, photosLocalIdentifier: "SYNTH/beach"))
            context.insert(MediaItem(id: "dedupe-unsure", kind: .photo, width: 1_200, height: 1_200, photosLocalIdentifier: "SYNTH/unsure"))
            context.insert(MediaItem(id: "dedupe-gps-beach", latitude: 33.5, longitude: -7.6, kind: .photo, width: 4_000, height: 3_000, photosLocalIdentifier: "SYNTH/gps"))
            try context.save()
            return container
        }

        let orderImg = Self.syntheticImage(width: 2, height: 1)
        let beachImg = Self.syntheticImage(width: 3, height: 1)
        let unsureImg = Self.syntheticImage(width: 4, height: 1)

        let fakeClassify: @Sendable (CGImage) -> [(identifier: String, confidence: Float)]? = { image in
            switch image.width {
            case 2: return [("screenshot", 0.95), ("document", 0.55), ("irrelevant", 0.001)]
            case 3: return [("beach", 0.92), ("outdoor", 0.88), ("sky", 0.72)]
            default: return [("screenshot", 0.60)]
            }
        }
        let fakeLoadFor = { (recorder: CallRecorder?) -> @Sendable (PhotoStackAnalyzer.PendingPhoto) async -> CGImage? in
            { photo in
                recorder?.record(photo.id)
                switch photo.id {
                case "dedupe-order-page": return orderImg
                case "dedupe-unsure": return unsureImg
                default: return beachImg
                }
            }
        }

        // Baseline: ScreenImageSweep without shared cache.
        let baselineContainer = try makeFixtureContainer()
        let baselineChecksURL = FileManager.default.temporaryDirectory.appending(path: "pin-base-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: baselineChecksURL) }
        let baselineChecks = ScreenImageChecks(fileURL: baselineChecksURL, rules: "test")
        let baselineDecisions = LibraryDecisions()
        let baselineOutcome = await ScreenImageSweep.run(
            container: baselineContainer,
            checks: baselineChecks,
            decisions: baselineDecisions,
            gate: BackgroundWorkGate(stateProvider: { (false, .nominal) }),
            classificationCache: nil,
            load: fakeLoadFor(nil),
            classify: fakeClassify
        )
        let baselineFlags = Dictionary(uniqueKeysWithValues: try ModelContext(baselineContainer)
            .fetch(FetchDescriptor<MediaItem>()).map { ($0.id, $0.isScreenshot) })

        // Deduplicated: VisualSceneSweep + ScreenImageSweep share one VisionClassificationCache.
        let sharedContainer = try makeFixtureContainer()
        let sharedChecksURL = FileManager.default.temporaryDirectory.appending(path: "pin-shared-\(UUID().uuidString).json")
        let sharedSceneURL = FileManager.default.temporaryDirectory.appending(path: "pin-scene-\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: sharedChecksURL)
            try? FileManager.default.removeItem(at: sharedSceneURL)
        }
        let sharedChecks = ScreenImageChecks(fileURL: sharedChecksURL, rules: "test")
        let sharedSceneCache = VisualSceneTagCache(fileURL: sharedSceneURL, version: "test")
        let sharedDecisions = LibraryDecisions()
        let sharedVisionCache = VisionClassificationCache()
        let loadCounts = CallRecorder()
        let visionCounts = CallRecorder()
        let openGate = BackgroundWorkGate(stateProvider: { (false, .nominal) })

        let countedClassify: @Sendable (CGImage) -> [(identifier: String, confidence: Float)]? = { image in
            visionCounts.record("\(image.width)")
            return fakeClassify(image)
        }

        // Run VisualSceneSweep first, then ScreenImageSweep — overlapping photos must not re-decode or re-run Vision.
        let sceneOutcome = await VisualSceneSweep.run(
            container: sharedContainer,
            cache: sharedSceneCache,
            throttleNanoseconds: 0,
            gate: openGate,
            classificationCache: sharedVisionCache,
            load: fakeLoadFor(loadCounts),
            classify: countedClassify
        )
        let sharedScreenOutcome = await ScreenImageSweep.run(
            container: sharedContainer,
            checks: sharedChecks,
            decisions: sharedDecisions,
            gate: openGate,
            classificationCache: sharedVisionCache,
            load: fakeLoadFor(loadCounts),
            classify: countedClassify
        )
        let sharedFlags = Dictionary(uniqueKeysWithValues: try ModelContext(sharedContainer)
            .fetch(FetchDescriptor<MediaItem>()).map { ($0.id, $0.isScreenshot) })

        // Pin ScreenImageSweep output 100% identical to baseline.
        XCTAssertEqual(sharedScreenOutcome, baselineOutcome)
        XCTAssertEqual(sharedChecks.hiddenIDs, baselineChecks.hiddenIDs)
        XCTAssertEqual(sharedFlags, baselineFlags)
        XCTAssertEqual(sceneOutcome.classified, 4)
        XCTAssertEqual(sceneOutcome.tagged, 2, "dedupe-beach and dedupe-gps-beach receive scene tags")

        // 4 unique photos across BOTH sweeps -> loaded and classified at most once each (4 total, not 7!).
        XCTAssertEqual(loadCounts.totalCount, 4, "Overlapping photos must decode only once across both sweeps")
        XCTAssertEqual(visionCounts.totalCount, 4, "Overlapping photos must run VNClassifyImageRequest only once")
    }

    // MARK: - 4. Lower Face Write-to-Store Frequency

    func testFaceScanBatchesWritesOffMainThreadAtLowerFrequency() async throws {
        struct StubEmbedder: FaceEmbedder {
            let isAvailable = true
            func embedding(for crop: CGImage) throws -> [Float] { [Float](repeating: 0.1, count: 128) }
        }
        let descriptors = (0..<150).map {
            PeopleMediaDescriptor(id: "face-batch-\($0)", bookmarkData: nil, photosLocalIdentifier: nil)
        }
        let pipeline = PeopleScanPipeline(
            embedder: StubEmbedder(),
            detect: { _ in [] },
            gate: BackgroundWorkGate(stateProvider: { (false, .nominal) })
        )
        let image = Self.syntheticImage(width: 64, height: 64)
        let saveCalls = CallRecorder()
        let savedIDs = CallRecorder()

        try await Task.detached(priority: .utility) {
            try await PeopleScanController.runScanLoop(
                descriptors: descriptors,
                pipeline: pipeline,
                saveBatchSize: PeopleScanController.defaultSaveBatchSize,
                saveMaxInterval: 60,
                loadImage: { _ in image },
                saveBatch: { _, scanned, _ in
                    saveCalls.record("save")
                    for id in scanned { savedIDs.record(id) }
                }
            )
        }.value

        XCTAssertEqual(PeopleScanController.defaultSaveBatchSize, 128)
        XCTAssertEqual(saveCalls.totalCount, 2, "150 photos at batch size 128 must commit only twice (vs 10 times at 16)")
        XCTAssertFalse(saveCalls.ranOnMainThread, "Face scan loop must run off @MainActor")
        XCTAssertEqual(savedIDs.totalCount, 150)
    }

    // MARK: - 5. Historical Stack Vector Unloading + Headless Memory Benchmark

    func testCompactingHistoricalStackVectorsPreservesBurstsAndShrinksDiskFile() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "stack-compact-\(UUID().uuidString).plist")
        defer { try? FileManager.default.removeItem(at: url) }

        let store = PhotoStackAnalysisStore(fileURL: url)
        let now = base.addingTimeInterval(30 * 86_400)
        let oldBase = base // 30 days old -> historical
        let recentBase = now.addingTimeInterval(-3_600) // 1 hour old -> recent, kept

        var vecA = [Float](repeating: 0, count: 2_048); vecA[0] = 1
        var vecB = [Float](repeating: 0, count: 2_048); vecB[1] = 1

        let photos: [StackPhoto] = [
            StackPhoto(id: "old-a1", captureDate: oldBase.addingTimeInterval(0), perceptualHash: 0),
            StackPhoto(id: "old-a2", captureDate: oldBase.addingTimeInterval(1), perceptualHash: 0),
            StackPhoto(id: "old-b1", captureDate: oldBase.addingTimeInterval(2), perceptualHash: 0),
            StackPhoto(id: "recent-1", captureDate: recentBase.addingTimeInterval(0), perceptualHash: 0),
            StackPhoto(id: "recent-2", captureDate: recentBase.addingTimeInterval(1), perceptualHash: 0),
        ]
        store.merge([
            "old-a1": PhotoStackAnalysis(featurePrint: vecA, quality: StackQuality(sharpness: 100)),
            "old-a2": PhotoStackAnalysis(featurePrint: vecA, quality: StackQuality(sharpness: 400)),
            "old-b1": PhotoStackAnalysis(featurePrint: vecB, quality: StackQuality(sharpness: 200)),
            "recent-1": PhotoStackAnalysis(featurePrint: vecA, quality: StackQuality(sharpness: 150)),
            "recent-2": PhotoStackAnalysis(featurePrint: vecA, quality: StackQuality(sharpness: 300)),
        ])

        let detector = PhotoStackDetector()
        let beforeIndex = detector.detect(photos.map { photo in
            let entry = store.entries[photo.id]
            return StackPhoto(id: photo.id, captureDate: photo.captureDate, perceptualHash: photo.perceptualHash,
                              featurePrint: entry?.featurePrint, visualClusterID: entry?.visualClusterID, quality: entry?.quality)
        })

        let unloaded = store.compactHistoricalFeaturePrints(photos: photos, detector: detector, now: now)
        XCTAssertEqual(unloaded, 3, "Only the 3 historical photos should unload their vectors")
        XCTAssertNil(store.entries["old-a1"]?.featurePrint)
        XCTAssertNil(store.entries["old-a2"]?.featurePrint)
        XCTAssertNil(store.entries["old-b1"]?.featurePrint)
        XCTAssertNotNil(store.entries["recent-1"]?.featurePrint, "Recent burst keeps its live vector")
        XCTAssertNotNil(store.entries["recent-2"]?.featurePrint)
        XCTAssertEqual(store.entries["old-a1"]?.visualClusterID, store.entries["old-a2"]?.visualClusterID)
        XCTAssertNotEqual(store.entries["old-a1"]?.visualClusterID, store.entries["old-b1"]?.visualClusterID)

        let afterIndex = detector.detect(photos.map { photo in
            let entry = store.entries[photo.id]
            return StackPhoto(id: photo.id, captureDate: photo.captureDate, perceptualHash: photo.perceptualHash,
                              featurePrint: entry?.featurePrint, visualClusterID: entry?.visualClusterID, quality: entry?.quality)
        })
        XCTAssertEqual(afterIndex, beforeIndex, "Burst detection must remain identical after unloading historical vectors")
    }

    /// Headless memory benchmark measuring real `phys_footprint` (MB) and
    /// serialized plist size before vs after unloading 32,000 historical
    /// 2,048-float burst vectors (representing a 50k-photo library) plus
    /// SFace lazy-load/release footprint.
    func testHeadlessMemoryBenchmarkStackVectorUnloadAndSFaceLazyLoad() throws {
        let count = 32_000
        let dimensions = 2_048
        let now = base.addingTimeInterval(60 * 86_400)

        let baseline = Self.currentMemoryMB()
        let store = PhotoStackAnalysisStore(fileURL: nil)
        var photos: [StackPhoto] = []
        photos.reserveCapacity(count)

        // Populate 32,000 historical burst-candidate photos (16,000 2-shot bursts)
        // each with an independent 2,048-float Vision featurePrint (~8 KB/photo = 250 MiB payload).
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

        // Also benchmark real bundled SFace lazy-load vs idle release when present.
        let sfaceBeforeInit = Self.currentMemoryMB()
        let sface = SFaceCoreMLEmbedder(bundle: .main, idleTimeout: 60)
        let sfaceAfterInit = Self.currentMemoryMB()
        var sfaceAfterLoad = sfaceAfterInit
        var sfaceAfterUnload = sfaceAfterInit
        if sface.isAvailable {
            XCTAssertFalse(sface.isModelLoaded, "SFace must not load during init")
            _ = try? sface.embedding(for: Self.syntheticImage(width: 112, height: 112))
            sfaceAfterLoad = Self.currentMemoryMB()
            sface.unloadIfIdle()
            sfaceAfterUnload = Self.currentMemoryMB()
            XCTAssertFalse(sface.isModelLoaded)
        }

        let vectorSavedMB = Double(beforeVectorBytes - afterVectorBytes) / (1024.0 * 1024.0)
        let heapSavedMB = beforeUnload.heapInUse - afterUnload.heapInUse
        let footprintSavedMB = beforeUnload.footprint - afterUnload.footprint
        let estimatedBeforePlistMB = Double(beforeSamplePlistBytes) * Double(count) / Double(sampleCount) / (1024.0 * 1024.0)
        let estimatedAfterPlistMB = Double(afterSamplePlistBytes) * Double(count) / Double(sampleCount) / (1024.0 * 1024.0)

        print(String(
            format: "BENCHMARK-B1B stacks(n=%d): baseline_heap=%.1f MB, before_heap=%.1f MB, after_heap=%.1f MB, heap_saved=%.1f MB, phys_footprint=%.1f -> %.1f MB (immediate_drop=%.1f MB), vector_payload_saved=%.1f MB, est_plist=%.1f -> %.1f MB",
            count, baseline.heapInUse, beforeUnload.heapInUse, afterUnload.heapInUse, heapSavedMB,
            beforeUnload.footprint, afterUnload.footprint, footprintSavedMB, vectorSavedMB,
            estimatedBeforePlistMB, estimatedAfterPlistMB
        ))
        print(String(
            format: "BENCHMARK-B1B sface(available=%@): init_delta_phys=%.1f MB, lazy_load_phys=%.1f -> %.1f MB (+%.1f MB avoided at launch), after_unload_phys=%.1f MB (-%.1f MB)",
            sface.isAvailable ? "true" : "false",
            sfaceAfterInit.footprint - sfaceBeforeInit.footprint,
            sfaceAfterInit.footprint, sfaceAfterLoad.footprint, sfaceAfterLoad.footprint - sfaceAfterInit.footprint,
            sfaceAfterUnload.footprint, sfaceAfterLoad.footprint - sfaceAfterUnload.footprint
        ))

        XCTAssertEqual(unloaded, count)
        XCTAssertEqual(store.retainedFeaturePrintCount, 0)
        XCTAssertGreaterThanOrEqual(vectorSavedMB, 240.0, "Unloading 32k 2,048-float vectors must release >= 240 MB of vector payload")
        XCTAssertGreaterThanOrEqual(heapSavedMB, 240.0, "Live malloc heap must drop by >= 240 MB after unloading historical vectors")
        XCTAssertGreaterThan(footprintSavedMB, 0.0, "Process physical footprint should drop immediately after compaction")
        XCTAssertLessThan(afterSamplePlistBytes, beforeSamplePlistBytes / 20, "Compacted plist must be >95% smaller")
    }
}
