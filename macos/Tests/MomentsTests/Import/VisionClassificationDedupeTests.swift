import CoreGraphics
import Foundation
import MomentsCore
import SwiftData
import Vision
import XCTest
@testable import Moments

private final class SweepThermalBox: @unchecked Sendable {
    private let lock = NSLock()
    private var lowPower: Bool
    private var thermal: BackgroundThermalState

    init(lowPower: Bool = false, thermal: BackgroundThermalState = .nominal) {
        self.lowPower = lowPower
        self.thermal = thermal
    }

    func set(lowPower: Bool, thermal: BackgroundThermalState) {
        lock.withLock {
            self.lowPower = lowPower
            self.thermal = thermal
        }
    }

    func snapshot() -> (lowPowerMode: Bool, thermalState: BackgroundThermalState) {
        lock.withLock { (lowPower, thermal) }
    }
}

private final class SweepCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var total = 0

    func record() { lock.withLock { total += 1 } }
    var count: Int { lock.withLock { total } }
}

@MainActor
final class VisionClassificationDedupeTests: XCTestCase {
    nonisolated private static func syntheticImage(width: Int = 64, height: Int = 64) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(red: 0.4, green: 0.5, blue: 0.6, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    func testVisualSceneAndScreenImageSweepsPauseWhenLowPowerOrHotAndResume() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        container.mainContext.insert(MediaItem(id: "gate-photo-1", kind: .photo, photosLocalIdentifier: "SYNTH/gate-1"))
        try container.mainContext.save()

        let thermal = SweepThermalBox(lowPower: true, thermal: .serious)
        let gate = BackgroundWorkGate(pollIntervalNanoseconds: 15_000_000, stateProvider: { thermal.snapshot() })
        let calls = SweepCallCounter()
        let image = Self.syntheticImage()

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
                classify: { _ in calls.record(); return [("beach", 0.92)] }
            )
            async let s2 = ScreenImageSweep.run(
                container: container,
                checks: screenChecks,
                decisions: decisions,
                gate: gate,
                load: { _ in image },
                classify: { _ in calls.record(); return [("beach", 0.92)] }
            )
            return await (s1, s2)
        }

        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(calls.count, 0, "Both sweeps must pause in Low Power Mode / serious thermal state")

        thermal.set(lowPower: false, thermal: .nominal)
        let (sceneOutcome, screenOutcome) = await task.value
        XCTAssertEqual(sceneOutcome.classified, 1)
        XCTAssertEqual(screenOutcome.checked, 1)
    }

    /// Pins `ScreenImageSweep`'s output (hidden IDs, checked count, `isScreenshot`
    /// flags, and `checks.hiddenIDs`) 100% identical with vs without the shared
    /// `VisionClassificationCache`, while proving overlapping photos decode and
    /// run `VNClassifyImageRequest` only once across both sweeps.
    func testScreenImageAndVisualSceneSweepsDedupeVisionWithPinnedScreenOutput() async throws {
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
        let fakeLoadFor = { (counter: SweepCallCounter?) -> @Sendable (PhotoStackAnalyzer.PendingPhoto) async -> CGImage? in
            { photo in
                counter?.record()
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
        let openGate = BackgroundWorkGate(stateProvider: { (false, .nominal) })

        let baselineOutcome = await ScreenImageSweep.run(
            container: baselineContainer,
            checks: baselineChecks,
            decisions: baselineDecisions,
            gate: openGate,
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
        let loadCounts = SweepCallCounter()
        let visionCounts = SweepCallCounter()

        let countedClassify: @Sendable (CGImage) -> [(identifier: String, confidence: Float)]? = { image in
            visionCounts.record()
            return fakeClassify(image)
        }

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

        XCTAssertEqual(sharedScreenOutcome, baselineOutcome)
        XCTAssertEqual(sharedChecks.hiddenIDs, baselineChecks.hiddenIDs)
        XCTAssertEqual(sharedFlags, baselineFlags)
        XCTAssertEqual(sceneOutcome.classified, 4)
        XCTAssertEqual(sceneOutcome.tagged, 2)
        XCTAssertEqual(loadCounts.count, 4, "Overlapping photos must decode only once across both sweeps")
        XCTAssertEqual(visionCounts.count, 4, "Overlapping photos must run VNClassifyImageRequest only once")
    }

    func testPhotoEditAndInPlaceFileChangeInvalidateCachedVisionClassification() async throws {
        // 1. Editing an in-place folder file updates mtime + byte size -> changes contentVersion.
        let fileURL = FileManager.default.temporaryDirectory.appending(path: "vision-edit-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        try Data("pre-edit-bytes".utf8).write(to: fileURL)
        let bookmark = Data((OriginalMediaBookmark.pathFallbackPrefix + fileURL.path).utf8)
        let beforeVersion = ScreenImageSweep.contentVersion(
            photosLocalIdentifier: nil,
            bookmark: bookmark,
            pixelWidth: 1_000,
            pixelHeight: 800,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        try Data("post-edit-different-pixel-bytes-longer".utf8).write(to: fileURL)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_500)], ofItemAtPath: fileURL.path)
        let afterVersion = ScreenImageSweep.contentVersion(
            photosLocalIdentifier: nil,
            bookmark: bookmark,
            pixelWidth: 1_000,
            pixelHeight: 800,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        XCTAssertNotEqual(beforeVersion, afterVersion, "In-place file edits must change contentVersion")

        // 2. ThumbnailCache.followPhotosEdits invalidates VisionClassificationCache.shared.
        await VisionClassificationCache.shared.removeAll()
        let calls = SweepCallCounter()
        let preEdit = await VisionClassificationCache.shared.classify(
            mediaID: "edit-photo-1",
            revision: VNClassifyImageRequest.currentRevision,
            contentVersion: "same-version"
        ) {
            calls.record()
            return .classified([VisionClassificationObservation(identifier: "screenshot", confidence: 0.95)])
        }
        XCTAssertEqual(preEdit, .classified([VisionClassificationObservation(identifier: "screenshot", confidence: 0.95)]))
        XCTAssertEqual(calls.count, 1)

        await ThumbnailCache.shared.followPhotosEdits(redo: ["edit-photo-1"], ifSavedBefore: [:])

        let postEdit = await VisionClassificationCache.shared.classify(
            mediaID: "edit-photo-1",
            revision: VNClassifyImageRequest.currentRevision,
            contentVersion: "same-version"
        ) {
            calls.record()
            return .classified([VisionClassificationObservation(identifier: "beach", confidence: 0.92)])
        }
        XCTAssertEqual(postEdit, .classified([VisionClassificationObservation(identifier: "beach", confidence: 0.92)]))
        XCTAssertEqual(calls.count, 2, "followPhotosEdits must invalidate VisionClassificationCache.shared")
        await VisionClassificationCache.shared.removeAll()
    }
}
