import CoreGraphics
import Foundation
import SwiftData
import XCTest
@testable import Moments

private actor TestEventLog {
    private var events: [String] = []
    func append(_ event: String) { events.append(event) }
    func snapshot() -> [String] { events }
}

private final class TestCounter: @unchecked Sendable {
    var value = 0
}

@MainActor
final class PeopleEngineTests: XCTestCase {
    private func embedding(_ values: [Float]) -> Data {
        var data = Data()
        values.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }

    func testAlignmentMapsFiveSyntheticPoints() {
        let source = [
            CGPoint(x: 110, y: 80), CGPoint(x: 170, y: 82), CGPoint(x: 140, y: 120),
            CGPoint(x: 118, y: 154), CGPoint(x: 163, y: 153)
        ]
        let known = CGAffineTransform(a: 1.18, b: 0.12, c: -0.12, d: 1.18, tx: 4, ty: -8)
        let target = source.map { $0.applying(known) }
        guard let estimated = FaceAlignment.transform(from: source, to: target) else {
            return XCTFail("A non-degenerate five-point set should produce a transform")
        }
        for (actual, expected) in zip(source.map { $0.applying(estimated) }, target) {
            XCTAssertLessThan(hypot(actual.x - expected.x, actual.y - expected.y), 0.5)
        }
    }

    func testAlignedCropUsesTopHalfOfYDownImage() {
        let width = 400, height = 800
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            let red = y < height / 2 // The first row in CGImage memory is the top of the image.
            for x in 0..<width {
                let offset = (y * width + x) * 4
                bytes[offset] = red ? 220 : 20
                bytes[offset + 1] = 0
                bytes[offset + 2] = red ? 20 : 220
                bytes[offset + 3] = 255
            }
        }
        let provider = CGDataProvider(data: Data(bytes) as CFData)!
        let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        let crop = FaceAlignment.alignedCrop(image, points: FaceAlignment.template)!
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8,
                                bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(crop, in: CGRect(x: -55, y: -55, width: 112, height: 112))
        XCTAssertGreaterThan(pixel[0], pixel[2])
    }

    func testAverageLinkSplitsTwoSyntheticClustersAndHonoursThreshold() {
        let vectors: [[Float]] = [[1, 0], [0.98, 0.05], [-1, 0], [-0.98, -0.05]]
        XCTAssertEqual(FaceClustering.averageLink(vectors, threshold: 0.65).count, 2)
        XCTAssertEqual(FaceClustering.averageLink(vectors, threshold: 2.1).count, 1)
        // The expected grouping is the result of the naive member-pair
        // average-link calculation for this four-vector synthetic set.
        XCTAssertEqual(FaceClustering.averageLink([[1, 0], [0.9, 0.1], [0, 1], [0, 0.9]], threshold: 0.2), [[0, 1], [2, 3]])
    }

    func testStoppedClusteringLeavesEveryPendingFaceUnassigned() {
        let faces = [
            PeopleFaceSnapshot(id: "pending-a", personID: nil, clusterID: "pending-pending-a", confirmed: false, assignmentSource: "auto", rejectedPersonIDs: "", embedding: embedding([1, 0])),
            PeopleFaceSnapshot(id: "pending-b", personID: nil, clusterID: "pending-pending-b", confirmed: false, assignmentSource: "auto", rejectedPersonIDs: "", embedding: embedding([0.99, 0.01])),
            PeopleFaceSnapshot(id: "pending-c", personID: nil, clusterID: "pending-pending-c", confirmed: false, assignmentSource: "auto", rejectedPersonIDs: "", embedding: embedding([-1, 0]))
        ]
        let checks = TestCounter()
        let result = PeopleScanController.makeAssignmentsResult(faces: faces, people: [], shouldStop: {
            // Stop at the first check: an interrupted run must persist no cluster ids.
            checks.value += 1
            return true
        })
        XCTAssertTrue(result.clusteringStopped)
        XCTAssertEqual(result.assignments.map(\.clusterID), faces.map(\.clusterID))
    }

    func testIncrementalAssignmentKeepsConfirmedPersonIDsStable() {
        let confirmed: [(id: String, centroid: [Float])] = [
            ("person-a", [1, 0, 0]), ("person-b", [0, 1, 0])
        ]
        XCTAssertEqual(FaceClustering.assignIncrementally([0.99, 0.02, 0], to: confirmed), "person-a")
        XCTAssertNil(FaceClustering.assignIncrementally([-1, 0, 0], to: confirmed))
    }

    func testRejectedFaceIsNeverReassigned() {
        let face = FaceObservation(
            mediaID: "synthetic-media",
            rect: (0, 0, 1, 1),
            embedding: embedding([1, 0]),
            cropData: Data([1]),
            quality: 1,
            personID: "synthetic-person",
            confirmed: true,
            assignmentSource: "user"
        )
        PeopleStoreActions.remove(face: face)
        XCTAssertTrue(face.rejectedPersonIDSet.contains("synthetic-person"))
        XCTAssertFalse(face.canAssign(to: "synthetic-person"))
        XCTAssertNil(FaceClustering.assignIncrementally(
            [1, 0],
            to: [(id: "synthetic-person", centroid: [1, 0])],
            rejecting: face.rejectedPersonIDSet
        ))
    }

    func testAutoAssignedFacesDoNotMoveUserCentroid() {
        // The confirmed face is the person's only centre. The other face of the
        // person was only machine-assigned, so it must not pull the centre its
        // way (a face like it would otherwise be suggested too).
        let faces = [
            PeopleFaceSnapshot(id: "user-face", personID: "synthetic-person", clusterID: nil, confirmed: true, assignmentSource: "user", rejectedPersonIDs: "", embedding: embedding([1, 0]), mediaID: "photo-user"),
            PeopleFaceSnapshot(id: "auto-face", personID: "synthetic-person", clusterID: nil, confirmed: true, assignmentSource: "auto", rejectedPersonIDs: "", embedding: embedding([-1, 0]), mediaID: "photo-auto"),
            PeopleFaceSnapshot(id: "candidate", personID: nil, clusterID: "pending-candidate", confirmed: false, assignmentSource: "auto", rejectedPersonIDs: "", embedding: embedding([1, 0]), mediaID: "photo-candidate")
        ]
        // `shouldStop: { false }`: the default stop check also stops when the
        // Mac runs on battery, in Low Power Mode or is hot, which would leave
        // every face as it was and fail this test on a laptop off the charger.
        let result = PeopleScanController.makeAssignmentsResult(
            faces: faces,
            people: [PeoplePersonSnapshot(id: "synthetic-person")],
            shouldStop: { false }
        )
        XCTAssertFalse(result.clusteringStopped)
        let assignments = result.assignments
        let candidate = assignments.first { $0.id == "candidate" }
        XCTAssertEqual(candidate?.personID, "synthetic-person")
        XCTAssertEqual(candidate?.assignmentSource, "auto")
        XCTAssertFalse(candidate?.confirmed ?? true)
        // A face that is only machine-assigned keeps its person and stays confirmed.
        let autoFace = assignments.first { $0.id == "auto-face" }
        XCTAssertEqual(autoFace?.personID, "synthetic-person")
        XCTAssertTrue(autoFace?.confirmed ?? false)
    }

    /// Running on battery alone never pauses the People scan; Low Power Mode
    /// and a hot Mac do.
    func testOnlyLowPowerModeOrAHotMacPausesTheScan() {
        XCTAssertFalse(FaceClustering.powerPauses(lowPowerMode: false, thermalState: .nominal))
        XCTAssertFalse(FaceClustering.powerPauses(lowPowerMode: false, thermalState: .fair))
        XCTAssertTrue(FaceClustering.powerPauses(lowPowerMode: true, thermalState: .nominal))
        XCTAssertTrue(FaceClustering.powerPauses(lowPowerMode: false, thermalState: .serious))
        XCTAssertTrue(FaceClustering.powerPauses(lowPowerMode: false, thermalState: .critical))
    }

    func testZeroFaceItemIsMarkedScanned() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let store = PeopleScanStore(modelContainer: container)
        try await store.save(
            results: [PeopleScanResult(mediaID: "synthetic-zero-face", faces: [])],
            scannedIDs: ["synthetic-zero-face"],
            version: 1
        )
        let records = try container.mainContext.fetch(FetchDescriptor<FaceScanRecord>())
        XCTAssertEqual(records.map(\.id), ["synthetic-zero-face"])
        XCTAssertTrue(try container.mainContext.fetch(FetchDescriptor<FaceObservation>()).isEmpty)
    }

    /// Like Photos, only a photo someone opens is downloaded from iCloud:
    /// scanning asks PhotoKit for what is on this Mac, the viewer may download.
    func testOnlyAnOpenedPhotoMayDownloadFromICloud() async {
        let photos = NetworkRecordingPhotosSource()
        let descriptor = PeopleMediaDescriptor(id: "synthetic-icloud", bookmarkData: nil, photosLocalIdentifier: "SYNTH/L0/001")
        _ = await PeopleImageLoader.load(descriptor, allowDownload: false, photoSource: photos)
        _ = await PeopleImageLoader.load(descriptor, allowDownload: true, photoSource: photos)
        XCTAssertEqual(photos.networkAccess, [false, true])
    }

    func testViewerKeepsOnlyFullSizeLocalCopies() {
        // A 4,032-pixel photo: PhotoKit returns about 2,000 when it is here.
        XCTAssertTrue(PhotoViewerImageCache.isFullSize(width: 2_000, height: 1_500, photoPixels: 4_032))
        XCTAssertTrue(PhotoViewerImageCache.isFullSize(width: 1_900, height: 1_425, photoPixels: 4_032))
        // The small copy Optimize Mac Storage keeps is not the photo.
        XCTAssertFalse(PhotoViewerImageCache.isFullSize(width: 512, height: 384, photoPixels: 4_032))
        // A small photo is full size at its own size.
        XCTAssertTrue(PhotoViewerImageCache.isFullSize(width: 800, height: 600, photoPixels: 800))
    }

    /// A plain synthetic picture of this size.
    nonisolated private static func syntheticImage(width: Int, height: Int) -> CGImage? {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.setFillColor(red: 0.6, green: 0.5, blue: 0.4, alpha: 1)
        context?.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context?.makeImage()
    }

    /// Vision failing on a photo is not "no faces": the photo is marked
    /// failed, so it is tried again instead of being recorded as faceless.
    func testAPhotoVisionFailsOnIsMarkedFailed() async throws {
        struct Working: FaceEmbedder {
            let isAvailable = true
            func embedding(for crop: CGImage) throws -> [Float] { [1, 0] }
        }
        struct VisionFailure: Error {}
        let pipeline = PeopleScanPipeline(embedder: Working(), detect: { (_: CGImage) throws -> [FaceCandidate] in throw VisionFailure() })
        let image: CGImage = try XCTUnwrap(Self.syntheticImage(width: 64, height: 64))
        let results: [PeopleScanResult] = await pipeline.scanDetailed([PeopleScanItem(id: "synthetic-unreadable", image: image)])
        XCTAssertEqual(results.map(\.mediaID), ["synthetic-unreadable"])
        XCTAssertEqual(results.first?.failed, true)
        XCTAssertEqual(results.first?.faces.count, 0)
    }

    /// Each photo's detection and embedding run on `VisionLane`, never on a
    /// task's own thread.
    func testAFaceScanRunsOnTheVisionLane() async throws {
        final class Queues: @unchecked Sendable {
            private let lock = NSLock()
            private var names: [String] = []
            func note() { lock.lock(); names.append(OperationQueue.current?.name ?? "none"); lock.unlock() }
            func snapshot() -> [String] { lock.lock(); defer { lock.unlock() }; return names }
        }
        struct Noting: FaceEmbedder {
            let queues: Queues
            let isAvailable = true
            func embedding(for crop: CGImage) throws -> [Float] { queues.note(); return [1, 0] }
        }
        let queues = Queues()
        let face = FaceCandidate(rect: CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.2), quality: 0.9, points: FaceAlignment.template)
        let pipeline = PeopleScanPipeline(embedder: Noting(queues: queues), detect: { (_: CGImage) throws -> [FaceCandidate] in
            queues.note()
            return [face]
        })
        let image: CGImage = try XCTUnwrap(Self.syntheticImage(width: 400, height: 800))
        let results: [PeopleScanResult] = await pipeline.scanDetailed([PeopleScanItem(id: "synthetic-lane", image: image)])
        XCTAssertEqual(results.first?.faces.count, 1)
        XCTAssertEqual(queues.snapshot(), ["Moments.VisionLane", "Moments.VisionLane"], "detection, then the embedding")
    }

    /// Twice as many face scans at once as the Mac has cores, each waiting
    /// on Vision, all come back. Vision's work here is let go only by a task,
    /// as Vision's own queues need a free thread: run on the task threads, the
    /// scans would hold every one of them and wait for good, as the chapter
    /// judge and cover passes did on 12-07.
    func testMoreFaceScansAtOnceThanCoresAllComeBack() async throws {
        struct Working: FaceEmbedder {
            let isAvailable = true
            func embedding(for crop: CGImage) throws -> [Float] { [1, 0] }
        }
        let image: CGImage = try XCTUnwrap(Self.syntheticImage(width: 64, height: 64))
        let callers: Int = ProcessInfo.processInfo.activeProcessorCount * 2
        let vision = DispatchSemaphore(value: 0)
        let detect: @Sendable (CGImage) throws -> [FaceCandidate] = { (_: CGImage) throws -> [FaceCandidate] in
            vision.wait()
            return []
        }
        let done = expectation(description: "every face scan came back")
        done.expectedFulfillmentCount = callers
        for index in 0..<callers {
            Task.detached(priority: .utility) {
                let pipeline = PeopleScanPipeline(embedder: Working(), detect: detect)
                let results: [PeopleScanResult] = await pipeline.scanDetailed([PeopleScanItem(id: "synthetic-\(index)", image: image)])
                XCTAssertEqual(results.count, 1)
                done.fulfill()
            }
        }
        Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 200_000_000)
            for _ in 0..<callers { vision.signal() }
        }
        // Should this fail, free the waiting scans from outside the task
        // threads, so the tests after it can run.
        DispatchQueue.global().asyncAfter(deadline: .now() + 40) {
            for _ in 0..<callers { vision.signal() }
        }
        await fulfillment(of: [done], timeout: 30)
    }

    /// The face model failing on one face keeps the other face found, and
    /// marks the photo failed so it is tried again.
    func testAFaceTheModelFailsOnMarksThePhotoFailed() async throws {
        final class Calls: @unchecked Sendable { var count = 0 }
        struct FailsFirst: FaceEmbedder {
            let calls: Calls
            let isAvailable = true
            func embedding(for crop: CGImage) throws -> [Float] {
                calls.count += 1
                if calls.count == 1 { throw FaceEmbedderError.invalidOutput }
                return [0, 1]
            }
        }
        // Two faces whose eyes, nose and mouth sit where the alignment
        // template puts them, so both crop.
        let face = FaceCandidate(rect: CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.2), quality: 0.9, points: FaceAlignment.template)
        let pipeline = PeopleScanPipeline(embedder: FailsFirst(calls: Calls()), detect: { (_: CGImage) throws -> [FaceCandidate] in [face, face] })
        let image: CGImage = try XCTUnwrap(Self.syntheticImage(width: 400, height: 800))
        let results: [PeopleScanResult] = await pipeline.scanDetailed([PeopleScanItem(id: "synthetic-half-read", image: image)])
        XCTAssertEqual(results.first?.failed, true)
        XCTAssertEqual(results.first?.faces.count, 1)
    }

    /// A photo whose scan failed stays to be scanned for two more tries
    /// (`ScanRetry`); the third failed try records it as scanned with what
    /// it found, so it is not tried for ever.
    func testAFailedScanIsTriedThreeTimes() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        container.mainContext.insert(MediaItem(id: "synthetic-flaky"))
        try container.mainContext.save()
        let draft = FaceObservationDraft(rect: (0.1, 0.1, 0.2, 0.2), quality: 0.8, embedding: embedding([1, 0]), cropData: Data([1]))
        let failed = PeopleScanResult(mediaID: "synthetic-flaky", faces: [draft], failed: true)
        for attempt in 1...3 {
            // A store per pass, as each scan makes its own.
            let before: [PeopleMediaDescriptor] = try await PeopleScanStore(modelContainer: container).pendingDescriptors()
            XCTAssertEqual(before.map(\.id), ["synthetic-flaky"], "to scan before try \(attempt)")
            try await PeopleScanStore(modelContainer: container).save(results: [failed], scannedIDs: [], failedIDs: ["synthetic-flaky"], version: 1)
            let faces: Int = try ModelContext(container).fetchCount(FetchDescriptor<FaceObservation>())
            XCTAssertEqual(faces, attempt == 3 ? 1 : 0, "what a failed try found is kept only from its last try")
        }
        let after: [PeopleMediaDescriptor] = try await PeopleScanStore(modelContainer: container).pendingDescriptors()
        XCTAssertEqual(after.map(\.id), [])
        let records: [FaceScanRecord] = try ModelContext(container).fetch(FetchDescriptor<FaceScanRecord>())
        XCTAssertEqual(records.map(\.version), [1])
    }

    func testAPhotoReadAfterAFailedTryIsScanned() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        container.mainContext.insert(MediaItem(id: "synthetic-second-try"))
        try container.mainContext.save()
        try await PeopleScanStore(modelContainer: container).save(
            results: [PeopleScanResult(mediaID: "synthetic-second-try", faces: [], failed: true)],
            scannedIDs: [],
            failedIDs: ["synthetic-second-try"],
            version: 1
        )
        try await PeopleScanStore(modelContainer: container).save(
            results: [PeopleScanResult(mediaID: "synthetic-second-try", faces: [])],
            scannedIDs: ["synthetic-second-try"],
            version: 1
        )
        let records: [FaceScanRecord] = try ModelContext(container).fetch(FetchDescriptor<FaceScanRecord>())
        XCTAssertEqual(records.map(\.id), ["synthetic-second-try"])
        XCTAssertEqual(records.map(\.version), [1])
        // A failure reported later does not undo the scan.
        try await PeopleScanStore(modelContainer: container).save(results: [], scannedIDs: [], failedIDs: ["synthetic-second-try"], version: 1)
        let pending: [PeopleMediaDescriptor] = try await PeopleScanStore(modelContainer: container).pendingDescriptors()
        XCTAssertEqual(pending.map(\.id), [])
    }

    /// The partner's photos come here without an original or an Apple Photos
    /// reference, so there is nothing to scan: they are no scan work, or
    /// every pass would try them in vain and People would always have work.
    func testThePartnersPhotosAreNoScanWork() async throws {
        let suiteName = "moments-grouping-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(PeopleScanStore.groupingVersion, forKey: PeopleScanStore.groupingVersionKey)
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let theirs = MediaItem(id: "synthetic-partner-photo")
        theirs.ownerAccountID = "synthetic-partner-account"
        context.insert(theirs)
        context.insert(MediaItem(id: "synthetic-own-photo"))
        try context.save()

        let pending: [PeopleMediaDescriptor] = try await PeopleScanStore(modelContainer: container).pendingDescriptors()
        XCTAssertEqual(pending.map(\.id), ["synthetic-own-photo"])
        context.insert(FaceScanRecord(id: "synthetic-own-photo", scannedAt: .now, version: 1))
        try context.save()
        let hasWork: Bool = try await PeopleScanStore(modelContainer: container).hasWork(defaults: defaults)
        XCTAssertFalse(hasWork, "only the partner's photo is unscanned")
    }

    func testUnavailableMediaIsLeftUnscanned() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let store = PeopleScanStore(modelContainer: container)
        let unavailable = PeopleMediaDescriptor(id: "synthetic-unavailable", bookmarkData: nil, photosLocalIdentifier: nil)
        let loaded = await PeopleImageLoader.load(unavailable, allowDownload: false)
        XCTAssertNil(loaded)
        try await store.save(
            results: [PeopleScanResult(mediaID: "synthetic-available", faces: [])],
            scannedIDs: ["synthetic-available"],
            version: 1
        )
        let records = try container.mainContext.fetch(FetchDescriptor<FaceScanRecord>())
        XCTAssertEqual(records.map(\.id), ["synthetic-available"])
        XCTAssertFalse(records.contains { $0.id == "synthetic-unavailable" })
    }

    func testScanCoordinatorWaitsForCancelledRunBeforeStartingNext() async {
        let coordinator = PeopleScanCoordinator()
        let log = TestEventLog()
        let first = Task {
            await coordinator.run {
                await log.append("first-start")
                try? await Task.sleep(nanoseconds: 50_000_000)
                await log.append("first-end")
            }
        }
        try? await Task.sleep(nanoseconds: 5_000_000)
        await coordinator.run {
            await log.append("second-start")
            await log.append("second-end")
        }
        _ = await first.value
        let events = await log.snapshot()
        XCTAssertEqual(events, ["first-start", "first-end", "second-start", "second-end"])
    }

    func testPersonFilterAndRuleUseFaceObservations() throws {
        let item = MediaItem(id: "synthetic-item")
        let other = MediaItem(id: "synthetic-other")
        let person = Person(id: "synthetic-person", name: "Synthetic")
        let observation = FaceObservation(
            mediaID: item.id,
            rect: (0.1, 0.1, 0.2, 0.2),
            embedding: Data(repeating: 0, count: 128 * MemoryLayout<Float>.size),
            cropData: Data([1, 2, 3]),
            quality: 0.9,
            personID: person.id,
            confirmed: true
        )
        let criteria = LibraryFilterCriteria(personID: person.id)
        XCTAssertEqual(LibraryFilterEngine.filteredItems([item, other], by: criteria, observations: [observation]).map(\.id), [item.id])
        let rule = UserGroupRule(field: .person, value: person.id)
        XCTAssertTrue(UserGroupRuleEngine.matches(item, ruleSet: UserGroupRuleSet(rules: [rule]), observations: [observation]))
        XCTAssertFalse(UserGroupRuleEngine.matches(other, ruleSet: UserGroupRuleSet(rules: [rule]), observations: [observation]))
    }

    func testMergeRemoveAndHideMutations() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let source = Person(id: "source", name: "Source")
        let target = Person(id: "target", name: "Target")
        let group = UserGroup(name: "Synthetic group", kind: .smart, rules: UserGroupRuleSet(rules: [UserGroupRule(field: .person, value: source.id)]))
        let observation = FaceObservation(
            mediaID: "synthetic-item",
            rect: (0, 0, 1, 1),
            embedding: Data(repeating: 0, count: 128 * MemoryLayout<Float>.size),
            cropData: Data([4, 5, 6]),
            quality: 0.9,
            personID: source.id,
            confirmed: true,
            rejectedPersonIDs: source.id
        )
        context.insert(source)
        context.insert(target)
        context.insert(group)
        context.insert(observation)
        UserDefaults.standard.set(source.id, forKey: "moments.library.person")
        defer { UserDefaults.standard.removeObject(forKey: "moments.library.person") }
        PeopleStoreActions.merge(sourceID: source.id, into: target.id, people: [source, target], observations: [observation], context: context)
        XCTAssertEqual(observation.personID, target.id)
        XCTAssertEqual(observation.rejectedPersonIDs, target.id)
        XCTAssertEqual(group.rules.rules.first?.value, target.id)
        XCTAssertEqual(UserDefaults.standard.string(forKey: "moments.library.person"), target.id)
        PeopleStoreActions.remove(face: observation)
        XCTAssertNil(observation.personID)
        PeopleStoreActions.hide(person: target)
        XCTAssertTrue(target.hidden)
    }

    func testBackgroundWriteBackPreservesConcurrentUserConfirmation() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let person = Person(id: "synthetic-person", name: "Synthetic")
        let observation = FaceObservation(
            mediaID: "synthetic-item",
            rect: (0, 0, 1, 1),
            embedding: embedding([1, 0]),
            cropData: Data([1]),
            quality: 1,
            clusterID: "pending-face"
        )
        context.insert(person)
        context.insert(observation)
        try context.save()

        let store = PeopleScanStore(modelContainer: container)
        let snapshot = try await store.assignmentSnapshot()
        observation.personID = person.id
        observation.clusterID = nil
        observation.confirmed = true
        observation.assignmentSource = "user"
        observation.updatedAt = .now
        try context.save()

        try await store.apply(
            assignments: [PeopleFaceAssignment(id: observation.id, personID: nil, clusterID: "cluster-machine", confirmed: false, assignmentSource: "auto")],
            snapshots: snapshot.faces
        )
        XCTAssertEqual(observation.personID, person.id)
        XCTAssertNil(observation.clusterID)
        XCTAssertTrue(observation.confirmed)
        XCTAssertEqual(observation.assignmentSource, "user")
    }

    func testUserConfirmationOfAScanInsertedFaceSurvivesWriteBack() async throws {
        // On disk: an in-memory store shares one row cache and hides staleness.
        let folder = FileManager.default.temporaryDirectory.appending(path: "people-race-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let container = try MomentsPersistence.makeContainer(url: folder.appending(path: "Moments.store"))
        let person = Person(id: "synthetic-person", name: "Synthetic")
        container.mainContext.insert(person)
        try container.mainContext.save()
        let store = PeopleScanStore(modelContainer: container)
        // The scan inserts the face, then the user confirms it on the main context.
        try await store.save(
            results: [PeopleScanResult(mediaID: "synthetic-item", faces: [
                FaceObservationDraft(rect: (0, 0, 1, 1), quality: 1, embedding: embedding([1, 0]), cropData: Data([1]))
            ])],
            scannedIDs: ["synthetic-item"],
            version: 1
        )
        let face = try XCTUnwrap(container.mainContext.fetch(FetchDescriptor<FaceObservation>()).first)
        face.personID = person.id
        face.clusterID = nil
        face.confirmed = true
        face.assignmentSource = "user"
        face.updatedAt = .now
        try container.mainContext.save()

        let snapshot = try await store.assignmentSnapshot()
        try await store.apply(
            assignments: [PeopleFaceAssignment(id: face.id, personID: nil, clusterID: "cluster-machine", confirmed: false, assignmentSource: "auto")],
            snapshots: snapshot.faces
        )
        let stored = try XCTUnwrap(ModelContext(container).fetch(FetchDescriptor<FaceObservation>()).first)
        XCTAssertEqual(stored.personID, person.id)
        XCTAssertTrue(stored.confirmed)
        XCTAssertEqual(stored.assignmentSource, "user")
    }

    func testUnavailableEmbedderDoesNoDetectionWork() async {
        struct Unavailable: FaceEmbedder {
            let isAvailable = false
            func embedding(for crop: CGImage) throws -> [Float] { throw FaceEmbedderError.unavailable }
        }
        let pipeline = PeopleScanPipeline(embedder: Unavailable())
        let values = await pipeline.scanDetailed([])
        XCTAssertTrue(values.isEmpty)
    }

    func testSFaceInputTensorIsRGBPlanarRawValues() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 112, height: 112, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 112, height: 112))
        let tensor = try XCTUnwrap(SFaceCoreMLEmbedder.inputTensor(from: try XCTUnwrap(context.makeImage())))
        let plane = 112 * 112
        XCTAssertEqual(tensor.count, 3 * plane)
        XCTAssertEqual(tensor[0], 255, accuracy: 1)           // channel 0 is red
        XCTAssertEqual(tensor[plane], 0, accuracy: 1)         // channel 1 is green
        XCTAssertEqual(tensor[2 * plane], 0, accuracy: 1)     // channel 2 is blue
    }

    func testNearestNeighbourChainMatchesNaiveAverageLink() {
        var generator = SyntheticRandom(seed: 7)
        for _ in 0..<6 {
            let centres = (0..<4).map { _ in (0..<16).map { _ in generator.next() * 2 - 1 } }
            let vectors: [[Float]] = (0..<60).map { index in
                centres[index % 4].map { $0 + (generator.next() - 0.5) * 0.6 }
            }
            let fast = FaceClustering.averageLink(vectors).map { $0.sorted() }.sorted { $0[0] < $1[0] }
            XCTAssertEqual(fast, naiveAverageLink(vectors, threshold: FaceClustering.defaultThreshold))
        }
    }

    func testNewFaceJoinsTheCardOfItsLook() {
        // A card of three close faces already exists; a new face with a larger
        // id looks like them and joins its card, and the card keeps its name.
        let faces = [
            PeopleFaceSnapshot(id: "member-a", personID: nil, clusterID: "cluster-member-a", confirmed: false, assignmentSource: "auto", rejectedPersonIDs: "", embedding: embedding([1, 0]), mediaID: "photo-member-a"),
            PeopleFaceSnapshot(id: "member-b", personID: nil, clusterID: "cluster-member-a", confirmed: false, assignmentSource: "auto", rejectedPersonIDs: "", embedding: embedding([0.98, 0.05]), mediaID: "photo-member-b"),
            PeopleFaceSnapshot(id: "member-c", personID: nil, clusterID: "cluster-member-a", confirmed: false, assignmentSource: "auto", rejectedPersonIDs: "", embedding: embedding([0.97, 0.06]), mediaID: "photo-member-c"),
            PeopleFaceSnapshot(id: "newcomer", personID: nil, clusterID: "pending-newcomer", confirmed: false, assignmentSource: "auto", rejectedPersonIDs: "", embedding: embedding([0.99, 0.02]), mediaID: "photo-newcomer"),
            PeopleFaceSnapshot(id: "stranger", personID: nil, clusterID: "pending-stranger", confirmed: false, assignmentSource: "auto", rejectedPersonIDs: "", embedding: embedding([-1, 0]), mediaID: "photo-stranger")
        ]
        let result = PeopleScanController.makeAssignmentsResult(faces: faces, people: [], shouldStop: { false })
        let byID: [String: String] = Dictionary(uniqueKeysWithValues: result.assignments.map { (assignment: PeopleFaceAssignment) -> (String, String) in
            (assignment.id, assignment.clusterID ?? "-")
        })
        XCTAssertEqual(byID["newcomer"], "cluster-member-a")
        XCTAssertNotEqual(byID["stranger"], "cluster-member-a")
        XCTAssertEqual(byID["member-a"], "cluster-member-a", "The card keeps its cluster id")
        XCTAssertEqual(byID["member-b"], "cluster-member-a")
        XCTAssertEqual(byID["member-c"], "cluster-member-a")
    }

    func testOldLibraryRegroupsOnce() async throws {
        // A library scanned under the old grouping rule: every photo has its
        // scan record and every face has a person, so only the grouping
        // version can ask for work. It must regroup once, not on every launch.
        let suiteName = "moments-grouping-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        XCTAssertEqual(PeopleScanStore.groupingVersion, 2)
        XCTAssertNil(defaults.object(forKey: PeopleScanStore.groupingVersionKey), "An old library has no version yet")

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        context.insert(MediaItem(id: "synthetic-old-photo"))
        context.insert(FaceScanRecord(id: "synthetic-old-photo", scannedAt: .now, version: 1))
        context.insert(Person(id: "synthetic-old-person", name: "Synthetic"))
        context.insert(FaceObservation(
            id: "synthetic-old-face",
            mediaID: "synthetic-old-photo",
            rect: (0, 0, 0.1, 0.1),
            embedding: embedding([1, 0]),
            cropData: Data([1]),
            quality: 1,
            personID: "synthetic-old-person",
            clusterID: nil,
            confirmed: true,
            assignmentSource: "user"
        ))
        try context.save()

        let store = PeopleScanStore(modelContainer: container)
        let firstRun = try await store.hasWork(defaults: defaults)
        XCTAssertTrue(firstRun, "A library from the old rule regroups once")
        defaults.set(PeopleScanStore.groupingVersion, forKey: PeopleScanStore.groupingVersionKey)
        let secondRun = try await store.hasWork(defaults: defaults)
        XCTAssertFalse(secondRun, "After the regroup it does not run again")
    }

    func testPendingFaceStillMeansWork() async throws {
        // The version is current, so only the face itself can ask for a scan:
        // a "pending-" cluster means it was never placed.
        let suiteName = "moments-grouping-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(PeopleScanStore.groupingVersion, forKey: PeopleScanStore.groupingVersionKey)

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        context.insert(MediaItem(id: "synthetic-pending-photo"))
        context.insert(FaceScanRecord(id: "synthetic-pending-photo", scannedAt: .now, version: 1))
        context.insert(FaceObservation(
            id: "synthetic-pending-face",
            mediaID: "synthetic-pending-photo",
            rect: (0, 0, 0.1, 0.1),
            embedding: embedding([1, 0]),
            cropData: Data([1]),
            quality: 1,
            clusterID: "pending-synthetic-pending-face"
        ))
        try context.save()

        let store = PeopleScanStore(modelContainer: container)
        let hasWork: Bool = try await store.hasWork(defaults: defaults)
        XCTAssertTrue(hasWork, "Faces with a pending- cluster still mean work")
    }

    private func naiveAverageLink(_ vectors: [[Float]], threshold: Float) -> [[Int]] {
        var clusters = vectors.indices.map { [$0] }
        func average(_ a: [Int], _ b: [Int]) -> Float {
            var total: Float = 0
            for i in a { for j in b { total += FaceClustering.cosineDistance(vectors[i], vectors[j]) } }
            return total / Float(a.count * b.count)
        }
        while clusters.count > 1 {
            var best: (Int, Int, Float)?
            for i in clusters.indices { for j in (i + 1)..<clusters.count {
                let d = average(clusters[i], clusters[j])
                if d < threshold, d < (best?.2 ?? .infinity) { best = (i, j, d) }
            } }
            guard let (i, j, _) = best else { break }
            clusters[i] += clusters[j]; clusters.remove(at: j)
        }
        return clusters.map { $0.sorted() }.sorted { $0[0] < $1[0] }
    }
}

/// Deterministic generator for synthetic test vectors.
private struct SyntheticRandom {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> Float {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Float(state >> 40) / Float(1 << 24)
    }
}

private final class NetworkRecordingPhotosSource: PhotosAssetSource, @unchecked Sendable {
    private(set) var networkAccess: [Bool] = []

    var authorizationStatus: PhotosAuthorizationStatus { .authorized }
    func requestAuthorization() async -> PhotosAuthorizationStatus { .authorized }
    func fetchAssets(selection: PhotosImportSelection) async throws -> [PhotosAssetDescriptor] { [] }
    func observeChanges(_ handler: @escaping @Sendable (PhotosChangeEvent) -> Void) -> any PhotosChangeObservation {
        NetworkRecordingObservation()
    }

    func thumbnailData(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async throws -> Data? {
        networkAccess.append(networkAccessAllowed)
        return nil
    }

    func thumbnailImage(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async -> CGImage? {
        networkAccess.append(networkAccessAllowed)
        return nil
    }
}

private final class NetworkRecordingObservation: PhotosChangeObservation {
    func invalidate() {}
}
