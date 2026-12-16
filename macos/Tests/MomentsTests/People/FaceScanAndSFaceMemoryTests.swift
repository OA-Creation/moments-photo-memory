import CoreGraphics
import Darwin
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

private final class FaceTestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var total = 0
    private var mainFlags: [Bool] = []

    func record() {
        lock.withLock {
            total += 1
            mainFlags.append(Thread.isMainThread)
        }
    }

    var count: Int { lock.withLock { total } }
    var ranOnMainThread: Bool { lock.withLock { mainFlags.contains(true) } }
}

private final class DeinitTrackedSFacePayload: @unchecked Sendable {
    let bytes: [UInt8]
    init(size: Int = 64 * 1024) { self.bytes = [UInt8](repeating: 3, count: size) }
}

@MainActor
final class FaceScanAndSFaceMemoryTests: XCTestCase {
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

    private static func currentFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size) / 4
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }

    func testSFaceLazyLoadsOnFirstEmbeddingAndReleasesAfterIdleTimeout() async throws {
        let loads = FaceTestCounter()
        weak var weakPayload: DeinitTrackedSFacePayload?
        let embedder = SFaceCoreMLEmbedder(idleTimeout: 0.12) {
            loads.record()
            let payload = DeinitTrackedSFacePayload()
            weakPayload = payload
            return { _ in
                _ = payload.bytes.first
                return [Float](repeating: 0.1, count: 128)
            }
        }

        XCTAssertTrue(embedder.isAvailable)
        XCTAssertFalse(embedder.isModelLoaded, "init must not load SFace synchronously")
        XCTAssertEqual(loads.count, 0)

        let crop = Self.syntheticImage()
        let first = try embedder.embedding(for: crop)
        XCTAssertEqual(first.count, 128)
        XCTAssertTrue(embedder.isModelLoaded)
        XCTAssertEqual(loads.count, 1)
        XCTAssertNotNil(weakPayload)

        // Second call while active reuses the loaded model without reloading.
        _ = try embedder.embedding(for: crop)
        XCTAssertEqual(loads.count, 1)

        // Wait past idleTimeout -> model must be released and deallocated.
        let deadline = Date().addingTimeInterval(2.0)
        while embedder.isModelLoaded, Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(embedder.isModelLoaded, "SFace model must unload after idle timeout")
        XCTAssertNil(weakPayload, "Unloaded SFace model must be deallocated")

        // Next call transparently reloads the model.
        _ = try embedder.embedding(for: crop)
        XCTAssertTrue(embedder.isModelLoaded)
        XCTAssertEqual(loads.count, 2)
        XCTAssertEqual(SFaceCoreMLEmbedder.defaultIdleTimeout, 60)
    }

    func testSFaceConcurrentFirstEmbeddingLoadsModelOnce() async throws {
        let loads = FaceTestCounter()
        let embedder = SFaceCoreMLEmbedder(idleTimeout: 0) {
            loads.record()
            Thread.sleep(forTimeInterval: 0.05)
            return { _ in [Float](repeating: 0.25, count: 128) }
        }
        let crop = Self.syntheticImage()
        async let v1: [Float] = Task.detached { try embedder.embedding(for: crop) }.value
        async let v2: [Float] = Task.detached { try embedder.embedding(for: crop) }.value
        let (r1, r2) = try await (v1, v2)
        XCTAssertEqual(r1.count, 128)
        XCTAssertEqual(r2.count, 128)
        XCTAssertEqual(loads.count, 1, "Concurrent callers must serialize first-time model load")
        embedder.unloadIfIdle()
        XCTAssertFalse(embedder.isModelLoaded)
    }

    func testFaceScanBatchesWritesOffMainThreadAtLowerFrequency() async throws {
        struct StubEmbedder: FaceEmbedder {
            let isAvailable = true
            func embedding(for crop: CGImage) throws -> [Float] { [Float](repeating: 0.1, count: 128) }
        }
        let descriptors = (0..<150).map {
            PeopleMediaDescriptor(id: "face-batch-\($0)", bookmarkData: nil, photosLocalIdentifier: nil)
        }
        let pipeline = PeopleScanPipeline(embedder: StubEmbedder(), detect: { _ in [] }, isPaused: { false })
        let image = Self.syntheticImage(width: 64, height: 64)
        let saveCalls = FaceTestCounter()
        let savedIDs = FaceTestCounter()

        try await Task.detached(priority: .utility) {
            try await PeopleScanController.runScanLoop(
                descriptors: descriptors,
                pipeline: pipeline,
                saveBatchSize: PeopleScanController.defaultSaveBatchSize,
                saveMaxInterval: 60,
                loadImage: { _ in image },
                saveBatch: { _, scanned, _ in
                    saveCalls.record()
                    for _ in scanned { savedIDs.record() }
                }
            )
        }.value

        XCTAssertEqual(PeopleScanController.defaultSaveBatchSize, 128)
        XCTAssertEqual(saveCalls.count, 2, "150 photos at batch size 128 must commit only twice (vs 10 times at 16)")
        XCTAssertFalse(saveCalls.ranOnMainThread, "Face scan loop must run off @MainActor")
        XCTAssertEqual(savedIDs.count, 150)
    }

    func testFaceScanSkipsEmptySavesWhenNoImagesAreLocal() async throws {
        struct StubEmbedder: FaceEmbedder {
            let isAvailable = true
            func embedding(for crop: CGImage) throws -> [Float] { [Float](repeating: 0.1, count: 128) }
        }
        let descriptors = (0..<20).map {
            PeopleMediaDescriptor(id: "face-missing-\($0)", bookmarkData: nil, photosLocalIdentifier: nil)
        }
        let pipeline = PeopleScanPipeline(embedder: StubEmbedder(), detect: { _ in [] }, isPaused: { false })
        let saveCalls = FaceTestCounter()

        try await PeopleScanController.runScanLoop(
            descriptors: descriptors,
            pipeline: pipeline,
            saveBatchSize: 128,
            saveMaxInterval: 60,
            loadImage: { _ in nil },
            saveBatch: { _, _, _ in saveCalls.record() }
        )
        XCTAssertEqual(saveCalls.count, 0, "Unavailable photos must not trigger empty SwiftData commits")
    }

    func testHeadlessSFaceLazyLoadAndUnloadBenchmark() throws {
        let beforeInit = Self.currentFootprintMB()
        let sface = SFaceCoreMLEmbedder(bundle: .main, idleTimeout: 60)
        let afterInit = Self.currentFootprintMB()
        XCTAssertFalse(sface.isModelLoaded, "SFace must not load during init")
        var afterLoad = afterInit
        var afterUnload = afterInit
        if sface.isAvailable {
            _ = try? sface.embedding(for: Self.syntheticImage(width: 112, height: 112))
            afterLoad = Self.currentFootprintMB()
            XCTAssertTrue(sface.isModelLoaded)
            sface.unloadIfIdle()
            afterUnload = Self.currentFootprintMB()
            XCTAssertFalse(sface.isModelLoaded)
        }
        print(String(
            format: "BENCHMARK-B1B2 sface(available=%@): init_delta=%.1f MB, lazy_load=%.1f -> %.1f MB (+%.1f MB avoided at launch), after_unload=%.1f MB (-%.1f MB)",
            sface.isAvailable ? "true" : "false",
            afterInit - beforeInit,
            afterInit, afterLoad, afterLoad - afterInit,
            afterUnload, afterLoad - afterUnload
        ))
    }
}
