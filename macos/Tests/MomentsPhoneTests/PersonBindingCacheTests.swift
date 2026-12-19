import CoreGraphics
import Foundation
import MomentsCore
import SwiftData
import UIKit
import XCTest
@testable import MomentsPhone

final class PersonBindingCacheTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 200_000)

    func testSFaceModelIsBundledAndProduces128DimUnitEmbeddingOnIPhone() throws {
        XCTAssertNotNil(
            Bundle.main.url(forResource: "SFace", withExtension: "mlmodelc"),
            "SFace.mlpackage must compile into MomentsPhone.app as SFace.mlmodelc"
        )
        let embedder = SFaceCoreMLEmbedder(bundle: .main)
        XCTAssertTrue(embedder.isAvailable)

        let crop = try XCTUnwrap(Self.makeSyntheticCGImage(width: 112, height: 112, seed: 7))
        let embedding = try embedder.embedding(for: crop)
        XCTAssertEqual(embedding.count, BoundPersonMatcherRules.embeddingDimension)
        XCTAssertTrue(embedding.allSatisfy(\.isFinite))
        let norm = sqrt(embedding.reduce(0.0) { $0 + Double($1) * Double($1) })
        XCTAssertEqual(norm, 1.0, accuracy: 1e-4)
    }

    @MainActor
    func testPersonBindingStoreRespectsDailyCirclesFlagAndPersistsUnderAgreedKey() async throws {
        XCTAssertEqual(PersonBindingStore.key, "moments.people.recipientBindings")
        XCTAssertTrue(DailyCirclesFlag.isEnabled, "DailyCirclesFlag must default on")

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let decisions = LibraryDecisions()
        decisions.configure(container: container, importingFrom: nil)

        let rels = PersonRelations(["p-me": .kind(.me), "p-partner": .kind(.partner), "p-friend": .kind(.friend)])

        XCTAssertThrowsError(try PersonBindingStore.setBinding(for: "p-me", target: .partner, autoSend: true, relations: rels, defaults: decisions, now: t0)) {
            XCTAssertEqual($0 as? PersonBindingValidationError, .cannotBindSelf)
        }
        try PersonBindingStore.setBinding(for: "p-partner", target: .partner, autoSend: true, relations: rels, defaults: decisions, now: t0)
        try PersonBindingStore.setBinding(for: "p-friend", target: .circle("c-coffee"), autoSend: true, relations: rels, defaults: decisions, now: t0)
        await decisions.flush()

        // Explicit flag off -> activeBindings stays empty.
        XCTAssertTrue(PersonBindingStore.activeBindings(decisions, dailyCirclesEnabled: false).isEmpty)

        // Default flag on -> exposes stored bindings with partner-only autoSend enforced.
        let active = PersonBindingStore.activeBindings(decisions)
        XCTAssertEqual(active.binding(for: "p-partner")?.autoSend, true)
        XCTAssertEqual(active.binding(for: "p-friend")?.autoSend, false)

        // Stored directly in LocalDecision under moments.people.recipientBindings.
        let rows = try ModelContext(container).fetch(FetchDescriptor<LocalDecision>())
        let row = try XCTUnwrap(rows.first { $0.key == "moments.people.recipientBindings" })
        let decoded = PersonBindingStore.decodePayload(try XCTUnwrap(LibraryDecisions.decode(row.value) as? Data))
        XCTAssertEqual(decoded.binding(for: "p-friend")?.target, .circle("c-coffee"))
    }

    func testPrototypeCacheHonorsFlagPrefersConfirmedFallsBackToAvatarAndExcludesBackup() async throws {
        XCTAssertTrue(
            BoundPersonPrototypeCache.defaultFileURL.path.contains("/Caches/BoundPersonPrototypes/"),
            "Prototypes must live under Caches, never in Application Support or library backups"
        )
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "BoundPersonCacheTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let cacheFile = tempDir.appending(path: "prototypes-v1.json")
        let avatarURL = tempDir.appending(path: "avatar-friend.jpg")
        let avatarImage = try XCTUnwrap(Self.makeSyntheticCGImage(width: 112, height: 112, seed: 42))
        try XCTUnwrap(UIImage(cgImage: avatarImage).jpegData(compressionQuality: 0.9)).write(to: avatarURL, options: .atomic)

        let realEmbedder = SFaceCoreMLEmbedder(bundle: .main)
        XCTAssertTrue(realEmbedder.isAvailable)
        let cache = BoundPersonPrototypeCache(fileURL: cacheFile, embedder: realEmbedder, detectFaces: { _ in [] })

        let partnerSamples = (0..<12).map { i in
            BoundPersonConfirmedSample(
                observationID: "obs-\(i)", mediaID: "m-\(i)", quality: 0.9,
                rect: CGRect(x: 0.2, y: 0.2, width: 0.4, height: 0.4),
                localEmbedding: Self.unitVector(Double(i) * 0.005)
            )
        }
        let sources: [String: BoundPersonSampleSource] = [
            "p-partner": BoundPersonSampleSource(personID: "p-partner", confirmedSamples: partnerSamples, avatarFileURL: nil),
            "p-friend": BoundPersonSampleSource(personID: "p-friend", confirmedSamples: [], avatarFileURL: avatarURL),
        ]

        // Explicit flag off -> no-op, writes no file.
        let disabled = await cache.refresh(boundPersonIDs: ["p-partner", "p-friend"], sources: sources, dailyCirclesEnabled: false)
        XCTAssertTrue(disabled.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheFile.path))

        // Enabled -> caps confirmed at 10, falls back to avatar via real SFace, excludes from backup.
        let built = await cache.refresh(boundPersonIDs: ["p-partner", "p-friend"], sources: sources, dailyCirclesEnabled: true)
        XCTAssertEqual(built.count, 2)

        let partnerRaw = await cache.prototype(for: "p-partner", dailyCirclesEnabled: true)
        let partnerProto = try XCTUnwrap(partnerRaw)
        XCTAssertEqual(partnerProto.source, .confirmedPhotos)
        XCTAssertEqual(partnerProto.sampleCount, 10)

        let friendRaw = await cache.prototype(for: "p-friend", dailyCirclesEnabled: true)
        let friendProto = try XCTUnwrap(friendRaw)
        XCTAssertEqual(friendProto.source, .avatarFallback)
        XCTAssertEqual(friendProto.sampleCount, 1)
        XCTAssertEqual(friendProto.centroid.count, 128)

        let dirVals = try cacheFile.deletingLastPathComponent().resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(dirVals.isExcludedFromBackup, true, "Cache parent directory must be excluded from backup")
        let vals = try cacheFile.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(vals.isExcludedFromBackup, true, "Cache file must be excluded from backup")

        // Reloads from disk and prunes unbound people (erasing unbound personID & vector bytes on disk).
        let reloaded = BoundPersonPrototypeCache(fileURL: cacheFile, embedder: realEmbedder)
        let loadedCount = await reloaded.prototypes(for: ["p-partner", "p-friend"], dailyCirclesEnabled: true).count
        XCTAssertEqual(loadedCount, 2)
        _ = await reloaded.refresh(boundPersonIDs: ["p-partner"], sources: ["p-partner": sources["p-partner"]!], dailyCirclesEnabled: true)
        let pruned = await reloaded.prototype(for: "p-friend", dailyCirclesEnabled: true)
        XCTAssertNil(pruned)
        let rawDiskText = try String(contentsOf: cacheFile, encoding: .utf8)
        XCTAssertFalse(rawDiskText.contains("p-friend"), "Unbound personID must be erased from persisted JSON bytes")
        XCTAssertTrue(rawDiskText.contains("p-partner"))
    }

    func testCollectSourcesFiltersConfirmedBoundOnlyAndHonorsFlag() async throws {
        let container = try await MainActor.run { () throws -> ModelContainer in
            let container = try MomentsPersistence.makeContainer(inMemory: true)
            let ctx = container.mainContext
            ctx.insert(FaceObservation(id: "o-auto", mediaID: "m1", rect: (0.1, 0.1, 0.3, 0.3), embedding: Data(), cropData: Data(), quality: 0.99, personID: "p-partner", confirmed: false, assignmentSource: "auto"))
            ctx.insert(FaceObservation(id: "o-low", mediaID: "m2", rect: (0.1, 0.1, 0.3, 0.3), embedding: Data(), cropData: Data(), quality: 0.60, personID: "p-partner", confirmed: true, assignmentSource: "user"))
            ctx.insert(FaceObservation(id: "o-high", mediaID: "m3", rect: (0.2, 0.2, 0.4, 0.4), embedding: Data(), cropData: Data(), quality: 0.92, personID: "p-partner", confirmed: true, assignmentSource: "user"))
            ctx.insert(FaceObservation(id: "o-other", mediaID: "m4", rect: (0.2, 0.2, 0.4, 0.4), embedding: Data(), cropData: Data(), quality: 0.95, personID: "p-unbound", confirmed: true, assignmentSource: "user"))
            try ctx.save()
            return container
        }

        let disabledSources = await BoundPersonPrototypeCache.collectSources(for: ["p-partner"], in: container, avatars: nil, dailyCirclesEnabled: false)
        XCTAssertTrue(disabledSources.isEmpty)
        let sources = await BoundPersonPrototypeCache.collectSources(for: ["p-partner"], in: container, avatars: nil)
        XCTAssertEqual(Set(sources.keys), ["p-partner"])
        XCTAssertEqual(sources["p-partner"]?.confirmedSamples.map(\.observationID), ["o-high", "o-low"])
    }

    // MARK: - Reentrancy, cancellation & flag-off disk-I/O guarantees

    func testRefreshReentrancyDoesNotResurrectInvalidatedOrClearedVectors() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "BoundPersonReentrancy-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let cacheFile = tempDir.appending(path: "prototypes-v1.json")
        let photo = try XCTUnwrap(Self.makeSyntheticCGImage(width: 200, height: 200, seed: 11))
        let stubEmbedder = ConstantEmbedder(vector: Self.unitVector(0.2))
        let faceRect = CGRect(x: 0.2, y: 0.2, width: 0.4, height: 0.4)
        let cache = BoundPersonPrototypeCache(
            fileURL: cacheFile,
            embedder: stubEmbedder,
            detectFaces: { _ in [FaceCandidate(rect: faceRect, quality: 0.9, points: FaceAlignment.template)] }
        )

        let friendSource = BoundPersonSampleSource(
            personID: "p-friend",
            confirmedSamples: [BoundPersonConfirmedSample(observationID: "o-f1", mediaID: "m-f1", quality: 0.9, rect: faceRect)],
            avatarFileURL: nil
        )

        // Part A: invalidate(personID:) while refresh is suspended in photoLoader must prevent resurrection.
        let gateA = AsyncSuspendGate()
        let refreshTaskA = Task {
            await cache.refresh(
                boundPersonIDs: ["p-friend"],
                sources: ["p-friend": friendSource],
                dailyCirclesEnabled: true,
                photoLoader: { _ in
                    await gateA.enterAndWait()
                    return photo
                }
            )
        }
        await gateA.waitUntilEntered()
        await cache.invalidate(personID: "p-friend", dailyCirclesEnabled: true)
        await gateA.release()
        _ = await refreshTaskA.value

        let friendAfterInvalidate = await cache.prototype(for: "p-friend", dailyCirclesEnabled: true)
        XCTAssertNil(friendAfterInvalidate, "Invalidated person must not resurrect after in-flight refresh resumes")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheFile.path), "Disk cache must not be written after stale refresh")

        // Part B: clear() while refresh is suspended must prevent resurrection and leave disk empty.
        let partnerSource = BoundPersonSampleSource(
            personID: "p-partner",
            confirmedSamples: [BoundPersonConfirmedSample(
                observationID: "o-p1", mediaID: "m-p1", quality: 0.9, rect: faceRect,
                localEmbedding: Self.unitVector(0.0)
            )],
            avatarFileURL: nil
        )
        _ = await cache.refresh(boundPersonIDs: ["p-partner"], sources: ["p-partner": partnerSource], dailyCirclesEnabled: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheFile.path))

        let gateB = AsyncSuspendGate()
        let refreshTaskB = Task {
            await cache.refresh(
                boundPersonIDs: ["p-partner", "p-friend"],
                sources: ["p-partner": partnerSource, "p-friend": friendSource],
                dailyCirclesEnabled: true,
                photoLoader: { _ in
                    await gateB.enterAndWait()
                    return photo
                }
            )
        }
        await gateB.waitUntilEntered()
        await cache.clear()
        await gateB.release()
        _ = await refreshTaskB.value

        let afterClear = await cache.prototypes(for: ["p-partner", "p-friend"], dailyCirclesEnabled: true)
        XCTAssertTrue(afterClear.isEmpty, "Cleared prototypes must stay empty after stale refresh resumes")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheFile.path), "Cache file must remain deleted after clear()")

        // Part C: unbinding the last person deletes prototypes-v1.json instead of leaving an empty file.
        _ = await cache.refresh(boundPersonIDs: ["p-partner"], sources: ["p-partner": partnerSource], dailyCirclesEnabled: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheFile.path))
        await cache.invalidate(personID: "p-partner", dailyCirclesEnabled: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheFile.path))
    }

    func testCancelledRefreshExitsEarlyWithoutDeletingExistingCachedPrototype() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "BoundPersonCancel-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let cacheFile = tempDir.appending(path: "prototypes-v1.json")
        let faceRect = CGRect(x: 0.2, y: 0.2, width: 0.4, height: 0.4)
        let originalVec = Self.unitVector(0.1)
        let cache = BoundPersonPrototypeCache(fileURL: cacheFile, embedder: ConstantEmbedder(vector: Self.unitVector(0.8)))

        let initialSource = BoundPersonSampleSource(
            personID: "p-partner",
            confirmedSamples: [BoundPersonConfirmedSample(
                observationID: "o-1", mediaID: "m-1", quality: 0.9, rect: faceRect, localEmbedding: originalVec
            )],
            avatarFileURL: nil
        )
        _ = await cache.refresh(boundPersonIDs: ["p-partner"], sources: ["p-partner": initialSource], dailyCirclesEnabled: true)
        let beforeRaw = await cache.prototype(for: "p-partner", dailyCirclesEnabled: true)
        let beforeProto = try XCTUnwrap(beforeRaw)

        // Trigger a refresh with a new fingerprint that suspends in photoLoader, then cancel it.
        let updatedSource = BoundPersonSampleSource(
            personID: "p-partner",
            confirmedSamples: [BoundPersonConfirmedSample(observationID: "o-2", mediaID: "m-2", quality: 0.95, rect: faceRect)],
            avatarFileURL: nil
        )
        let gate = AsyncSuspendGate()
        let task = Task {
            await cache.refresh(
                boundPersonIDs: ["p-partner"],
                sources: ["p-partner": updatedSource],
                dailyCirclesEnabled: true,
                photoLoader: { _ in
                    await gate.enterAndWait()
                    return nil
                }
            )
        }
        await gate.waitUntilEntered()
        task.cancel()
        await gate.release()
        _ = await task.value

        let afterProto = await cache.prototype(for: "p-partner", dailyCirclesEnabled: true)
        XCTAssertEqual(afterProto, beforeProto, "Cancelling refresh must keep existing cached prototype intact")

        let reloaded = BoundPersonPrototypeCache(fileURL: cacheFile, embedder: ConstantEmbedder(vector: originalVec))
        let diskProto = await reloaded.prototype(for: "p-partner", dailyCirclesEnabled: true)
        XCTAssertEqual(diskProto, beforeProto, "Cancelling refresh must not erase persisted prototype on disk")
    }

    func testFlagOffPerformsZeroDiskReadsOrWritesIncludingInvalidate() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "BoundPersonFlagOff-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let cacheFile = tempDir.appending(path: "prototypes-v1.json")
        let faceRect = CGRect(x: 0.2, y: 0.2, width: 0.4, height: 0.4)
        let source = BoundPersonSampleSource(
            personID: "p-partner",
            confirmedSamples: [BoundPersonConfirmedSample(
                observationID: "o-1", mediaID: "m-1", quality: 0.9, rect: faceRect,
                localEmbedding: Self.unitVector(0.0)
            )],
            avatarFileURL: nil
        )

        // Seed a persisted cache file while flag is enabled.
        let seeder = BoundPersonPrototypeCache(fileURL: cacheFile, embedder: ConstantEmbedder(vector: Self.unitVector(0.0)))
        _ = await seeder.refresh(boundPersonIDs: ["p-partner"], sources: ["p-partner": source], dailyCirclesEnabled: true)
        let originalBytes = try Data(contentsOf: cacheFile)
        let originalMtime = try FileManager.default.attributesOfItem(atPath: cacheFile.path)[.modificationDate] as? Date

        // Fresh cache with explicit flag off: every read/refresh/invalidate is a zero-I/O no-op.
        let cache = BoundPersonPrototypeCache(fileURL: cacheFile, embedder: ConstantEmbedder(vector: Self.unitVector(0.0)))
        XCTAssertTrue(DailyCirclesFlag.isEnabled)
        let singleOff = await cache.prototype(for: "p-partner", dailyCirclesEnabled: false)
        let listOff = await cache.prototypes(for: ["p-partner"], dailyCirclesEnabled: false)
        let refreshOff = await cache.refresh(boundPersonIDs: [], sources: [:], dailyCirclesEnabled: false)
        await cache.invalidate(personID: "p-partner", dailyCirclesEnabled: false)

        XCTAssertNil(singleOff)
        XCTAssertTrue(listOff.isEmpty)
        XCTAssertTrue(refreshOff.isEmpty)
        XCTAssertEqual(try Data(contentsOf: cacheFile), originalBytes, "Flag-off calls must not rewrite or delete cache file")
        let afterMtime = try FileManager.default.attributesOfItem(atPath: cacheFile.path)[.modificationDate] as? Date
        XCTAssertEqual(afterMtime, originalMtime, "Flag-off calls must not touch cache file mtime")

        // Enabling flag later still sees the untouched persisted entry (proving invalidate did not mutate or load/rewrite).
        let stillOnDisk = await cache.prototype(for: "p-partner", dailyCirclesEnabled: true)
        XCTAssertEqual(stillOnDisk?.personID, "p-partner")

        // clear() unconditionally removes residual cache files even when the flag is off (for account switch/restore).
        await cache.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheFile.path))
    }

    // MARK: - Fingerprint caching, photoLoader IoU / cropData, store lifecycle & collectSources edges

    func testFingerprintSkipsUnchangedRefreshAndRecomputesWhenInputsChange() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "BoundPersonFingerprint-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let cacheFile = tempDir.appending(path: "prototypes-v1.json")
        let avatarURL = tempDir.appending(path: "avatar-a.jpg")
        let photo = try XCTUnwrap(Self.makeSyntheticCGImage(width: 160, height: 160, seed: 3))
        try XCTUnwrap(UIImage(cgImage: photo).jpegData(compressionQuality: 0.7)).write(to: avatarURL, options: .atomic)

        let embedder = CountingEmbedder(vector: Self.unitVector(0.3))
        let photoLoads = LockedCounter()
        let faceRect = CGRect(x: 0.2, y: 0.2, width: 0.4, height: 0.4)
        let cache = BoundPersonPrototypeCache(
            fileURL: cacheFile,
            embedder: embedder,
            detectFaces: { _ in [FaceCandidate(rect: faceRect, quality: 0.9, points: FaceAlignment.template)] }
        )

        let sourceV1 = BoundPersonSampleSource(
            personID: "p-partner",
            confirmedSamples: [BoundPersonConfirmedSample(observationID: "o1", mediaID: "m1", quality: 0.9, rect: faceRect)],
            avatarFileURL: avatarURL
        )
        _ = await cache.refresh(boundPersonIDs: ["p-partner"], sources: ["p-partner": sourceV1], dailyCirclesEnabled: true) { _ in
            photoLoads.increment()
            return photo
        }
        XCTAssertEqual(embedder.calls, 1)
        XCTAssertEqual(photoLoads.value, 1)

        // Identical fingerprint -> 0 embedder calls and 0 photo loads.
        _ = await cache.refresh(boundPersonIDs: ["p-partner"], sources: ["p-partner": sourceV1], dailyCirclesEnabled: true) { _ in
            photoLoads.increment()
            return photo
        }
        XCTAssertEqual(embedder.calls, 1, "Unchanged fingerprint must skip recomputation")
        XCTAssertEqual(photoLoads.value, 1, "Unchanged fingerprint must skip photoLoader")

        // Updated confirmed sample list -> fingerprint changes -> recomputes.
        let sourceV2 = BoundPersonSampleSource(
            personID: "p-partner",
            confirmedSamples: [BoundPersonConfirmedSample(observationID: "o2", mediaID: "m2", quality: 0.95, rect: faceRect)],
            avatarFileURL: avatarURL
        )
        _ = await cache.refresh(boundPersonIDs: ["p-partner"], sources: ["p-partner": sourceV2], dailyCirclesEnabled: true) { _ in
            photoLoads.increment()
            return photo
        }
        XCTAssertEqual(embedder.calls, 2)
        XCTAssertEqual(photoLoads.value, 2)

        // Modifying avatar file size on disk -> fingerprint changes -> recomputes.
        let biggerAvatar = try XCTUnwrap(Self.makeSyntheticCGImage(width: 240, height: 240, seed: 99))
        try XCTUnwrap(UIImage(cgImage: biggerAvatar).jpegData(compressionQuality: 1.0)).write(to: avatarURL, options: .atomic)
        let sourceV3 = BoundPersonSampleSource(
            personID: "p-partner",
            confirmedSamples: [BoundPersonConfirmedSample(observationID: "o2", mediaID: "m2", quality: 0.95, rect: faceRect)],
            avatarFileURL: avatarURL
        )
        XCTAssertNotEqual(sourceV3.fingerprint, sourceV2.fingerprint)
        _ = await cache.refresh(boundPersonIDs: ["p-partner"], sources: ["p-partner": sourceV3], dailyCirclesEnabled: true) { _ in
            photoLoads.increment()
            return photo
        }
        XCTAssertEqual(embedder.calls, 3)
        XCTAssertEqual(photoLoads.value, 3)
    }

    func testPhotoLoaderIoUSelectionAndCropDataPath() async throws {
        // 1) selectCandidate unit checks: group photo IoU, zero rect rejection, low-overlap rejection.
        let faceA = FaceCandidate(rect: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.3), quality: 0.9, points: FaceAlignment.template)
        let faceB = FaceCandidate(rect: CGRect(x: 0.6, y: 0.2, width: 0.3, height: 0.3), quality: 0.95, points: FaceAlignment.template)
        XCTAssertEqual(BoundPersonPrototypeCache.selectCandidate([faceA, faceB], matching: CGRect(x: 0.11, y: 0.21, width: 0.29, height: 0.29)), faceA)
        XCTAssertNil(BoundPersonPrototypeCache.selectCandidate([faceA, faceB], matching: .zero), "Zero rect with multiple faces must be rejected")
        XCTAssertEqual(BoundPersonPrototypeCache.selectCandidate([faceA], matching: .zero), faceA)
        XCTAssertNil(BoundPersonPrototypeCache.selectCandidate([faceA, faceB], matching: CGRect(x: 0.0, y: 0.8, width: 0.1, height: 0.1)), "Non-overlapping rect must be rejected")

        // 2) End-to-end photoLoader group-photo IoU + cropData path (without calling photoLoader).
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "BoundPersonCropIoU-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let cacheFile = tempDir.appending(path: "prototypes-v1.json")
        let photo = try XCTUnwrap(Self.makeSyntheticCGImage(width: 200, height: 200, seed: 17))
        let cropBytes = try XCTUnwrap(UIImage(cgImage: try XCTUnwrap(Self.makeSyntheticCGImage(width: 112, height: 112, seed: 23))).jpegData(compressionQuality: 0.9))

        let embedder = CountingEmbedder(vector: Self.unitVector(0.4))
        let photoLoads = LockedCounter()
        let cache = BoundPersonPrototypeCache(
            fileURL: cacheFile,
            embedder: embedder,
            detectFaces: { img in img.width == 200 ? [faceA, faceB] : [] }
        )

        let sources: [String: BoundPersonSampleSource] = [
            "p-photo": BoundPersonSampleSource(
                personID: "p-photo",
                confirmedSamples: [BoundPersonConfirmedSample(observationID: "o-p", mediaID: "m-group", quality: 0.9, rect: faceA.rect)],
                avatarFileURL: nil
            ),
            "p-crop": BoundPersonSampleSource(
                personID: "p-crop",
                confirmedSamples: [BoundPersonConfirmedSample(observationID: "o-c", mediaID: "m-crop", quality: 0.9, rect: faceB.rect, cropData: cropBytes)],
                avatarFileURL: nil
            ),
        ]
        _ = await cache.refresh(boundPersonIDs: ["p-photo", "p-crop"], sources: sources, dailyCirclesEnabled: true) { mediaID in
            photoLoads.increment()
            return mediaID == "m-group" ? photo : nil
        }

        let photoProto = await cache.prototype(for: "p-photo", dailyCirclesEnabled: true)
        let cropProto = await cache.prototype(for: "p-crop", dailyCirclesEnabled: true)
        XCTAssertEqual(photoProto?.source, .confirmedPhotos)
        XCTAssertEqual(cropProto?.source, .confirmedPhotos)
        XCTAssertEqual(photoLoads.value, 1, "cropData sample must not invoke photoLoader")
        XCTAssertEqual(embedder.calls, 2)
    }

    @MainActor
    func testPersonBindingStoreLifecycleAndCorruptedPayloadFallback() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let decisions = LibraryDecisions()
        decisions.configure(container: container, importingFrom: nil)

        var rels = PersonRelations([
            "p-me": .kind(.me),
            "p-partner": .kind(.partner),
            "p-a": .kind(.friend),
            "p-b": .kind(.bestFriend),
            "p-c": .kind(.colleague),
        ])
        try PersonBindingStore.setBinding(for: "p-partner", target: .partner, autoSend: true, relations: rels, defaults: decisions, now: t0)
        try PersonBindingStore.setBinding(for: "p-a", target: .circle("c-1"), autoSend: false, relations: rels, defaults: decisions, now: t0)
        try PersonBindingStore.setBinding(for: "p-b", target: .circle("c-1"), autoSend: false, relations: rels, defaults: decisions, now: t0)
        try PersonBindingStore.setBinding(for: "p-c", target: .circle("c-2"), autoSend: false, relations: rels, defaults: decisions, now: t0)

        // removeBindings(forCircleID:) removes both p-a and p-b, keeps p-partner and p-c.
        PersonBindingStore.removeBindings(forCircleID: "c-1", defaults: decisions)
        let afterCircleRemove = PersonBindingStore.bindings(decisions)
        XCTAssertEqual(afterCircleRemove.boundPersonIDs, ["p-partner", "p-c"])

        // merge(sourceID:into:) moves p-c onto p-a (which had none), and drops if target is .me.
        PersonBindingStore.merge(sourceID: "p-c", into: "p-a", relations: rels, defaults: decisions)
        XCTAssertEqual(PersonBindingStore.bindings(decisions).binding(for: "p-a")?.target, .circle("c-2"))
        XCTAssertNil(PersonBindingStore.bindings(decisions).binding(for: "p-c"))
        PersonBindingStore.merge(sourceID: "p-a", into: "p-me", relations: rels, defaults: decisions)
        XCTAssertNil(PersonBindingStore.bindings(decisions).binding(for: "p-me"))

        // reconcile drops deleted person and clamps autoSend when partner loses role.
        rels = rels.setting(.kind(.friend), for: "p-partner")
        XCTAssertTrue(PersonBindingStore.reconcile(existingPersonIDs: ["p-partner"], relations: rels, defaults: decisions))
        XCTAssertEqual(PersonBindingStore.bindings(decisions).binding(for: "p-partner")?.autoSend, false)

        // Removing the last binding deletes the LocalDecision row cleanly.
        PersonBindingStore.removeBinding(for: "p-partner", defaults: decisions)
        await decisions.flush()
        let rows = try ModelContext(container).fetch(FetchDescriptor<LocalDecision>())
        XCTAssertNil(rows.first { $0.key == PersonBindingStore.key })

        // Corrupted JSON bytes safely fall back to empty bindings.
        decisions.set(Data("not-valid-json".utf8), forKey: PersonBindingStore.key)
        XCTAssertTrue(PersonBindingStore.bindings(decisions).isEmpty)
        XCTAssertTrue(PersonBindingStore.decodePayload(Data([0xFF, 0x00])).isEmpty)
    }

    func testCollectSourcesBackgroundContainerDeduplicatesCapsDecodesEmbeddingAndPicksAvatar() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "BoundPersonCollectEdges-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let avatarFiles = PersonAvatarFiles(folder: tempDir)
        let avatarData = try XCTUnwrap(UIImage(cgImage: try XCTUnwrap(Self.makeSyntheticCGImage(width: 64, height: 64, seed: 5))).jpegData(compressionQuality: 0.8))
        try avatarFiles.write(avatarData, personID: "p-partner")

        let validVec = Self.unitVector(0.5)
        var validEmbeddingBytes = Data(capacity: 128 * MemoryLayout<Float>.size)
        validVec.withUnsafeBytes { validEmbeddingBytes.append(contentsOf: $0) }
        let badEmbeddingBytes = Data([0x01, 0x02, 0x03])

        let container = try await MainActor.run { () throws -> ModelContainer in
            let container = try MomentsPersistence.makeContainer(inMemory: true)
            let ctx = container.mainContext
            // Same mediaID "m-dup" with two confirmed observations -> keeps higher quality only.
            ctx.insert(FaceObservation(id: "o-dup-low", mediaID: "m-dup", rect: (0.1, 0.1, 0.2, 0.2), embedding: badEmbeddingBytes, cropData: Data(), quality: 0.50, personID: "p-partner", confirmed: true, assignmentSource: "user"))
            ctx.insert(FaceObservation(id: "o-dup-high", mediaID: "m-dup", rect: (0.1, 0.1, 0.2, 0.2), embedding: validEmbeddingBytes, cropData: Data(), quality: 0.99, personID: "p-partner", confirmed: true, assignmentSource: "user"))
            // 11 additional distinct confirmed photos -> total 12 unique media, capped at 10.
            // Put truncated embedding bytes on i == 10 (quality 0.90, rank #2) so it enters top 10.
            for i in 0..<11 {
                ctx.insert(FaceObservation(
                    id: "o-extra-\(i)", mediaID: "m-\(i)", rect: (0.2, 0.2, 0.3, 0.3),
                    embedding: i == 10 ? badEmbeddingBytes : Data(), cropData: Data(),
                    quality: 0.70 + Double(i) * 0.02, personID: "p-partner", confirmed: true, assignmentSource: "user"
                ))
            }
            try ctx.save()
            return container
        }

        let sources = await BoundPersonPrototypeCache.collectSources(
            for: ["p-partner", "p-no-avatar"],
            in: container,
            avatars: avatarFiles,
            dailyCirclesEnabled: true
        )
        let partner = try XCTUnwrap(sources["p-partner"])
        XCTAssertEqual(partner.confirmedSamples.count, BoundPersonMatcherRules.maxConfirmedSamples, "Must cap confirmed samples at 10")
        XCTAssertEqual(partner.confirmedSamples.first?.observationID, "o-dup-high", "Same mediaID must deduplicate keeping highest quality")
        XCTAssertFalse(partner.confirmedSamples.contains { $0.observationID == "o-dup-low" })
        XCTAssertEqual(partner.confirmedSamples.first?.localEmbedding?.count, 128)
        let truncatedSample = try XCTUnwrap(
            partner.confirmedSamples.first(where: { $0.observationID == "o-extra-10" }),
            "o-extra-10 (quality 0.90) must be included in top 10 samples"
        )
        XCTAssertNil(truncatedSample.localEmbedding, "Truncated embedding bytes must decode as nil")
        XCTAssertEqual(partner.avatarFileURL, avatarFiles.url(personID: "p-partner"))
        XCTAssertNil(sources["p-no-avatar"]?.avatarFileURL)
    }

    func testRefreshPrunedUnboundPersonPersistsBeforeConcurrentSupersede() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "BoundPersonPruneSupersede-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let cacheFile = tempDir.appending(path: "prototypes-v1.json")
        let photo = try XCTUnwrap(Self.makeSyntheticCGImage(width: 200, height: 200, seed: 31))
        let faceRect = CGRect(x: 0.2, y: 0.2, width: 0.4, height: 0.4)
        let cache = BoundPersonPrototypeCache(
            fileURL: cacheFile,
            embedder: ConstantEmbedder(vector: Self.unitVector(0.2)),
            detectFaces: { _ in [FaceCandidate(rect: faceRect, quality: 0.9, points: FaceAlignment.template)] }
        )

        let oldSource = BoundPersonSampleSource(
            personID: "p-old",
            confirmedSamples: [BoundPersonConfirmedSample(
                observationID: "o-old", mediaID: "m-old", quality: 0.9, rect: faceRect,
                localEmbedding: Self.unitVector(0.0)
            )],
            avatarFileURL: nil
        )
        let newSource = BoundPersonSampleSource(
            personID: "p-new",
            confirmedSamples: [BoundPersonConfirmedSample(
                observationID: "o-new", mediaID: "m-new", quality: 0.9, rect: faceRect
            )],
            avatarFileURL: nil
        )

        // Path A: p-old on disk -> refresh1 unbinds p-old and suspends computing p-new ->
        // concurrent invalidate("p-new") supersedes refresh1 -> disk must already have erased p-old.
        _ = await cache.refresh(boundPersonIDs: ["p-old"], sources: ["p-old": oldSource], dailyCirclesEnabled: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheFile.path))

        let gateA = AsyncSuspendGate()
        let taskA = Task {
            await cache.refresh(
                boundPersonIDs: ["p-new"],
                sources: ["p-new": newSource],
                dailyCirclesEnabled: true,
                photoLoader: { _ in
                    await gateA.enterAndWait()
                    return photo
                }
            )
        }
        await gateA.waitUntilEntered()
        await cache.invalidate(personID: "p-new", dailyCirclesEnabled: true)
        await gateA.release()
        let returnedA = await taskA.value

        XCTAssertTrue(returnedA.isEmpty, "Superseded refresh must not return unbound or invalidated people")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheFile.path), "Disk file must be deleted when p-old was pruned before supersede")

        // Path B: p-old on disk -> refresh1 unbinds p-old and suspends computing p-new ->
        // concurrent refresh2(boundPersonIDs: []) supersedes refresh1 -> zero p-old bytes remain on disk.
        _ = await cache.refresh(boundPersonIDs: ["p-old"], sources: ["p-old": oldSource], dailyCirclesEnabled: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheFile.path))

        let gateB = AsyncSuspendGate()
        let taskB = Task {
            await cache.refresh(
                boundPersonIDs: ["p-new"],
                sources: ["p-new": newSource],
                dailyCirclesEnabled: true,
                photoLoader: { _ in
                    await gateB.enterAndWait()
                    return photo
                }
            )
        }
        await gateB.waitUntilEntered()
        let returnedB2 = await cache.refresh(boundPersonIDs: [], sources: [:], dailyCirclesEnabled: true)
        await gateB.release()
        let returnedB1 = await taskB.value

        XCTAssertTrue(returnedB2.isEmpty)
        XCTAssertTrue(returnedB1.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheFile.path), "Disk file must not retain orphaned p-old vectors after concurrent refresh supersede")

        let reloaded = BoundPersonPrototypeCache(fileURL: cacheFile, embedder: ConstantEmbedder(vector: Self.unitVector(0.2)))
        let reloadedOld = await reloaded.prototype(for: "p-old", dailyCirclesEnabled: true)
        XCTAssertNil(reloadedOld, "Cold reload must never recover pruned p-old vector")
    }

    private static func unitVector(_ angle: Double, dimension: Int = 128) -> [Float] {
        var v = Array(repeating: Float(0), count: dimension)
        v[0] = Float(cos(angle))
        v[1] = Float(sin(angle))
        return v
    }

    private static func makeSyntheticCGImage(width: Int, height: Int, seed: UInt8) -> CGImage? {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let offset = (y * width + x) * 4
                bytes[offset] = UInt8((x &+ Int(seed) &* 13) % 256)
                bytes[offset + 1] = UInt8((y &+ Int(seed) &* 7) % 256)
                bytes[offset + 2] = UInt8(((x ^ y) &+ Int(seed)) % 256)
                bytes[offset + 3] = 255
            }
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }
}

private final class ConstantEmbedder: FaceEmbedder, @unchecked Sendable {
    let isAvailable = true
    private let vector: [Float]
    init(vector: [Float]) { self.vector = vector }
    func embedding(for crop: CGImage) throws -> [Float] { vector }
}

private final class CountingEmbedder: FaceEmbedder, @unchecked Sendable {
    let isAvailable = true
    private let vector: [Float]
    private let lock = NSLock()
    private var count = 0
    var calls: Int { lock.lock(); defer { lock.unlock() }; return count }
    init(vector: [Float]) { self.vector = vector }
    func embedding(for crop: CGImage) throws -> [Float] {
        lock.lock()
        count += 1
        lock.unlock()
        return vector
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}

private actor AsyncSuspendGate {
    private var entered = false
    private var released = false
    private var enteredWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func enterAndWait() async {
        entered = true
        enteredWaiter?.resume()
        enteredWaiter = nil
        guard !released else { return }
        await withCheckedContinuation { continuation in
            releaseWaiter = continuation
        }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { continuation in
            enteredWaiter = continuation
        }
    }

    func release() {
        released = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}
