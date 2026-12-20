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

private final class WeakSFacePayloadBox: @unchecked Sendable {
    private let lock = NSLock()
    private weak var storage: DeinitTrackedSFacePayload?

    func set(_ value: DeinitTrackedSFacePayload?) {
        lock.withLock { storage = value }
    }

    var isAlive: Bool {
        lock.withLock { storage != nil }
    }
}

private final class LogRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [PeopleScanLogEvent] = []
    func append(_ event: PeopleScanLogEvent) { lock.withLock { events.append(event) } }
    var all: [PeopleScanLogEvent] { lock.withLock { events } }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [PeopleScanDisplayProgress] = []

    func append(_ event: PeopleScanDisplayProgress) {
        lock.withLock { events.append(event) }
    }

    var all: [PeopleScanDisplayProgress] {
        lock.withLock { events }
    }
}

private final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag: Bool

    init(_ initial: Bool) { self.flag = initial }

    var value: Bool {
        get { lock.withLock { flag } }
        set { lock.withLock { flag = newValue } }
    }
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
        let weakPayload = WeakSFacePayloadBox()
        let embedder = SFaceCoreMLEmbedder(idleTimeout: 0.12) {
            loads.record()
            let payload = DeinitTrackedSFacePayload()
            weakPayload.set(payload)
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
        XCTAssertTrue(weakPayload.isAlive)

        // Second call while active reuses the loaded model without reloading.
        _ = try embedder.embedding(for: crop)
        XCTAssertEqual(loads.count, 1)

        // Wait past idleTimeout -> model must be released and deallocated.
        let deadline = Date().addingTimeInterval(2.0)
        while embedder.isModelLoaded, Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(embedder.isModelLoaded, "SFace model must unload after idle timeout")
        XCTAssertFalse(weakPayload.isAlive, "Unloaded SFace model must be deallocated")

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

    func testSFaceUnloadIfIdleRefusesToUnloadWhileEmbeddingIsInFlight() async throws {
        let loads = FaceTestCounter()
        let weakPayload = WeakSFacePayloadBox()
        let entered = expectation(description: "SFace predictor entered")
        let release = DispatchSemaphore(value: 0)
        let embedder = SFaceCoreMLEmbedder(idleTimeout: 0) {
            loads.record()
            let payload = DeinitTrackedSFacePayload()
            weakPayload.set(payload)
            return { _ in
                entered.fulfill()
                release.wait()
                _ = payload.bytes.first
                return [Float](repeating: 0.3, count: 128)
            }
        }

        let crop = Self.syntheticImage()
        let inFlight = Task.detached(priority: .userInitiated) { try embedder.embedding(for: crop) }

        await fulfillment(of: [entered], timeout: 2.0)
        embedder.unloadIfIdle()
        XCTAssertTrue(embedder.isModelLoaded, "unloadIfIdle must not unload while an embedding is in flight")
        XCTAssertTrue(weakPayload.isAlive, "Payload must stay alive while prediction is in flight")
        XCTAssertEqual(loads.count, 1)

        release.signal()
        let vector = try await inFlight.value
        XCTAssertEqual(vector.count, 128)

        embedder.unloadIfIdle()
        XCTAssertFalse(embedder.isModelLoaded, "unloadIfIdle must unload once in-flight predictions finish")
        XCTAssertFalse(weakPayload.isAlive, "Payload must be deallocated after idle unload")
        XCTAssertEqual(loads.count, 1)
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

        let finalProgress = try await Task.detached(priority: .utility) {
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
        XCTAssertEqual(finalProgress.completed, 150)
        XCTAssertEqual(finalProgress.total, 150)
        XCTAssertFalse(finalProgress.isPaused)
    }

    func testFaceScanFlushesPartialBatchWhenSaveMaxIntervalElapses() async throws {
        struct StubEmbedder: FaceEmbedder {
            let isAvailable = true
            func embedding(for crop: CGImage) throws -> [Float] { [Float](repeating: 0.1, count: 128) }
        }
        let descriptors = (0..<4).map {
            PeopleMediaDescriptor(id: "face-interval-\($0)", bookmarkData: nil, photosLocalIdentifier: nil)
        }
        let pipeline = PeopleScanPipeline(embedder: StubEmbedder(), detect: { _ in [] }, isPaused: { false })
        let image = Self.syntheticImage(width: 64, height: 64)
        let saveCalls = FaceTestCounter()
        let savedIDs = FaceTestCounter()

        _ = try await Task.detached(priority: .utility) {
            try await PeopleScanController.runScanLoop(
                descriptors: descriptors,
                pipeline: pipeline,
                saveBatchSize: 128,
                saveMaxInterval: 0.05,
                loadImage: { _ in
                    try? await Task.sleep(for: .milliseconds(35))
                    return image
                },
                saveBatch: { _, scanned, _ in
                    saveCalls.record()
                    for _ in scanned { savedIDs.record() }
                }
            )
        }.value

        XCTAssertGreaterThanOrEqual(saveCalls.count, 2, "saveMaxInterval must flush partial batches before hitting saveBatchSize")
        XCTAssertEqual(savedIDs.count, 4)
    }

    func testRunScanLoopReturnsFinalProgressAndClearsPausedOnQuickResume() async throws {
        struct StubEmbedder: FaceEmbedder {
            let isAvailable = true
            func embedding(for crop: CGImage) throws -> [Float] { [Float](repeating: 0.1, count: 128) }
        }
        let paused = AtomicFlag(true)
        let descriptors = (0..<3).map {
            PeopleMediaDescriptor(id: "face-pause-\($0)", bookmarkData: nil, photosLocalIdentifier: nil)
        }
        let pipeline = PeopleScanPipeline(
            embedder: StubEmbedder(),
            detect: { _ in [] },
            isPaused: {
                if paused.value {
                    paused.value = false
                    return true
                }
                return false
            },
            pausePollNanoseconds: 10_000_000
        )
        let image = Self.syntheticImage(width: 64, height: 64)
        let recorder = ProgressRecorder()
        let logs = LogRecorder()

        let finalProgress = try await Task.detached(priority: .utility) {
            try await PeopleScanController.runScanLoop(
                descriptors: descriptors,
                pipeline: pipeline,
                saveBatchSize: 128,
                saveMaxInterval: 60,
                loadImage: { _ in image },
                saveBatch: { _, _, _ in },
                onProgress: { recorder.append($0) },
                log: { logs.append($0) }
            )
        }.value

        // The release log says when the scan started, waited, went on and finished, in counts only.
        let lines = logs.all
        XCTAssertEqual(lines.first, .scanStarted(pending: 3))
        XCTAssertEqual(lines.filter { if case .scanPaused = $0 { return true } else { return false } }.count, 1)
        XCTAssertTrue(lines.contains(.scanResumed(scanned: 0, total: 3)))
        guard case let .scanFinished(scanned, total, faces, skipped, _)? = lines.last else {
            return XCTFail("The scan's last line must say it finished: \(lines)")
        }
        XCTAssertEqual([scanned, total, faces, skipped], [3, 3, 0, 0])

        let events = recorder.all
        XCTAssertTrue(events.contains(where: \.isPaused), "Should emit paused state when pipeline pauses")
        XCTAssertEqual(events.last?.completed, 3)
        XCTAssertEqual(events.last?.isPaused, false, "Quick resume within 0.2s must clear isPaused")
        XCTAssertEqual(finalProgress, PeopleScanDisplayProgress(completed: 3, total: 3, skippedUnavailable: 0, isPaused: false))
    }

    func testPeopleScanStoreBatchedSaveHandlesMixedScannedFailedRetriesAndDuplicateRects() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let seedContext = ModelContext(container)
        let embedding = Data(repeating: 7, count: 128 * MemoryLayout<Float>.size)
        let crop = Data([1, 2, 3, 4])

        // Seed the photos this synthetic batch says it scanned.
        for id in ["new-with-face", "new-no-face", "recovered-id", "retry-id", "already-scanned", "dup-face-id"] {
            seedContext.insert(MediaItem(id: id))
        }
        // Seed: (1) previously failed photo that succeeds now, (2) already-scanned photo,
        // (3) existing FaceObservation whose rect will be duplicated in the new batch.
        seedContext.insert(FaceScanRecord(id: "recovered-id", scannedAt: .distantPast, version: -1))
        seedContext.insert(FaceScanRecord(id: "already-scanned", scannedAt: .distantPast, version: 1))
        seedContext.insert(FaceObservation(
            mediaID: "dup-face-id",
            rect: (0.1, 0.2, 0.3, 0.4),
            embedding: embedding,
            cropData: crop,
            quality: 0.9,
            assignmentSource: "auto"
        ))
        try seedContext.save()

        let store = PeopleScanStore(modelContainer: container)
        let results: [PeopleScanResult] = [
            PeopleScanResult(mediaID: "new-with-face", faces: [
                FaceObservationDraft(rect: (0.2, 0.2, 0.25, 0.25), quality: 0.95, embedding: embedding, cropData: crop),
            ]),
            PeopleScanResult(mediaID: "new-no-face", faces: []),
            PeopleScanResult(mediaID: "recovered-id", faces: [
                FaceObservationDraft(rect: (0.4, 0.4, 0.2, 0.2), quality: 0.85, embedding: embedding, cropData: crop),
            ]),
            PeopleScanResult(mediaID: "retry-id", faces: [
                FaceObservationDraft(rect: (0.5, 0.5, 0.2, 0.2), quality: 0.8, embedding: embedding, cropData: crop),
            ], failed: true),
            PeopleScanResult(mediaID: "dup-face-id", faces: [
                FaceObservationDraft(rect: (0.1, 0.2, 0.3, 0.4), quality: 0.9, embedding: embedding, cropData: crop),
                FaceObservationDraft(rect: (0.6, 0.1, 0.2, 0.2), quality: 0.88, embedding: embedding, cropData: crop),
            ]),
        ]

        try await store.save(
            results: results,
            scannedIDs: ["new-with-face", "new-no-face", "recovered-id", "dup-face-id"],
            failedIDs: ["retry-id", "already-scanned"],
            version: 1
        )

        let verifyContext = ModelContext(container)
        let records = Dictionary(
            uniqueKeysWithValues: try verifyContext.fetch(FetchDescriptor<FaceScanRecord>()).map { ($0.id, $0.version) }
        )
        XCTAssertEqual(records["new-with-face"], 1)
        XCTAssertEqual(records["new-no-face"], 1)
        XCTAssertEqual(records["recovered-id"], 1, "Previously failed photo must flip to scanned version")
        XCTAssertEqual(records["dup-face-id"], 1)
        XCTAssertEqual(records["retry-id"], -1, "First failure must be recorded as negative retry count")
        XCTAssertEqual(records["already-scanned"], 1, "Already-scanned record must not be downgraded by a failed entry")

        let faces = try verifyContext.fetch(FetchDescriptor<FaceObservation>())
        let facesByMedia = Dictionary(grouping: faces, by: \.mediaID)
        XCTAssertEqual(facesByMedia["new-with-face"]?.count, 1)
        XCTAssertEqual(facesByMedia["recovered-id"]?.count, 1)
        XCTAssertNil(facesByMedia["retry-id"], "Faces from a retryable failed pass must not be persisted yet")
        XCTAssertEqual(facesByMedia["dup-face-id"]?.count, 2, "Duplicate rect must be skipped while distinct rect on same photo is inserted")
    }

    func testGroupingLogLineCountsGroupsTheRowShowsAndNamedPeople() {
        func face(_ id: String, media: String) -> PeopleFaceSnapshot {
            PeopleFaceSnapshot(id: id, personID: nil, clusterID: nil, confirmed: false, assignmentSource: "auto", rejectedPersonIDs: "", embedding: Data(), mediaID: media)
        }
        // Group "big": 5 faces in 5 photos (shown). Group "small": 3 faces in 2 photos (not shown).
        // One loose face, and 2 faces of a named person.
        var snapshots: [PeopleFaceSnapshot] = []
        var assignments: [PeopleFaceAssignment] = []
        func add(_ id: String, media: String, person: String? = nil, cluster: String?) {
            snapshots.append(face(id, media: media))
            assignments.append(PeopleFaceAssignment(id: id, personID: person, clusterID: cluster, confirmed: false, assignmentSource: "auto"))
        }
        for index in 0..<5 { add("big-\(index)", media: "photo-\(index)", cluster: "big") }
        for index in 0..<3 { add("small-\(index)", media: "photo-\(index % 2)", cluster: "small") }
        add("loose", media: "photo-9", cluster: "loose-1")
        add("named-0", media: "photo-7", person: "p1", cluster: nil)
        add("named-1", media: "photo-8", person: "p1", cluster: nil)
        let snapshot = PeopleStoreAssignmentSnapshot(faces: snapshots, people: [
            PeoplePersonSnapshot(id: "p1", isNamedAndShown: true),
            PeoplePersonSnapshot(id: "p2", isNamedAndShown: false)
        ])

        let event = PeopleScanController.groupingFinishedEvent(assignments, snapshot: snapshot, minimumUnnamedPhotos: 5, startedAt: Date())

        XCTAssertEqual(event, .groupingFinished(faces: 11, groups: 2, shownGroups: 1, namedPeople: 1, seconds: 0))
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
            autoreleasepool {
                _ = try? sface.embedding(for: Self.syntheticImage(width: 112, height: 112))
            }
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
