import CoreGraphics
import Foundation
import MomentsCore
import SwiftData
import UIKit
import XCTest
@testable import MomentsPhone

final class PersonBindingMatcherTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 200_000)

    // MARK: - SFace.mlpackage bundled on iPhone

    func testSFaceModelIsBundledAndProduces128DimUnitEmbeddingOnIPhone() throws {
        let modelURL = Bundle.main.url(forResource: "SFace", withExtension: "mlmodelc")
        XCTAssertNotNil(modelURL, "SFace.mlpackage must compile into MomentsPhone.app as SFace.mlmodelc")

        let embedder = SFaceCoreMLEmbedder(bundle: .main)
        XCTAssertTrue(embedder.isAvailable, "SFaceCoreMLEmbedder must load SFace.mlmodelc on iPhone")

        let syntheticCrop = try XCTUnwrap(Self.makeSyntheticCGImage(width: 112, height: 112, seed: 7))
        let embedding = try embedder.embedding(for: syntheticCrop)
        XCTAssertEqual(embedding.count, BoundPersonMatcherRules.embeddingDimension)
        XCTAssertTrue(embedding.allSatisfy(\.isFinite))
        let norm = sqrt(embedding.reduce(0.0) { $0 + Double($1) * Double($1) })
        XCTAssertEqual(norm, 1.0, accuracy: 1e-4)
    }

    // MARK: - PersonBindingStore (`moments.people.recipientBindings`)

    @MainActor
    func testPersonBindingStoreUsesExpectedKeyPersistsToLocalDecisionAndEnforcesRoles() async throws {
        XCTAssertEqual(PersonBindingStore.key, "moments.people.recipientBindings")
        XCTAssertEqual(PeopleDecisionKeys.recipientBindings, "moments.people.recipientBindings")

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let decisions = LibraryDecisions()
        decisions.configure(container: container, importingFrom: nil)

        let relations = PersonRelations([
            "p-me": .kind(.me),
            "p-partner": .kind(.partner),
            "p-friend": .kind(.friend),
        ])

        // Binding "me" is forbidden.
        XCTAssertThrowsError(
            try PersonBindingStore.setBinding(
                for: "p-me",
                target: .partner,
                autoSend: true,
                relations: relations,
                defaults: decisions,
                now: t0
            )
        ) { error in
            XCTAssertEqual(error as? PersonBindingValidationError, .cannotBindSelf)
        }

        // Partner can enable autoSend; friend's autoSend is clamped to false.
        try PersonBindingStore.setBinding(
            for: "p-partner",
            target: .partner,
            autoSend: true,
            relations: relations,
            defaults: decisions,
            now: t0
        )
        try PersonBindingStore.setBinding(
            for: "p-friend",
            target: .circle("circle-coffee"),
            autoSend: true,
            relations: relations,
            defaults: decisions,
            now: t0
        )

        await decisions.flush()

        // Verify LocalDecision row exists under exact agreed key.
        let verifyContext = ModelContext(container)
        let rows = try verifyContext.fetch(FetchDescriptor<LocalDecision>())
        let bindingRow = try XCTUnwrap(rows.first { $0.key == "moments.people.recipientBindings" })
        let decodedValue = try XCTUnwrap(LibraryDecisions.decode(bindingRow.value) as? Data)
        let decoded = PersonBindingStore.decodePayload(decodedValue)
        XCTAssertEqual(decoded.binding(for: "p-partner")?.autoSend, true)
        XCTAssertEqual(decoded.binding(for: "p-partner")?.target, .partner)
        XCTAssertEqual(decoded.binding(for: "p-friend")?.autoSend, false)
        XCTAssertEqual(decoded.binding(for: "p-friend")?.target, .circle("circle-coffee"))

        // Reconciling drops removed person and clears autoSend if partner role is lost.
        let changedRelations = relations.setting(.kind(.friend), for: "p-partner")
        let changed = PersonBindingStore.reconcile(
            existingPersonIDs: ["p-partner"],
            relations: changedRelations,
            defaults: decisions
        )
        XCTAssertTrue(changed)
        let afterReconcile = PersonBindingStore.bindings(decisions)
        XCTAssertNil(afterReconcile.binding(for: "p-friend"))
        XCTAssertEqual(afterReconcile.binding(for: "p-partner")?.autoSend, false)
    }

    // MARK: - BoundPersonPrototypeCache

    func testPrototypeCachePrefersConfirmedPhotosFallsBackToAvatarPrunesUnboundAndExcludesBackup() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "BoundPersonPrototypeCacheTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cacheFile = tempDir.appending(path: "prototypes-v1.json")
        let avatarURL = tempDir.appending(path: "avatar-friend.jpg")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let avatarImage = try XCTUnwrap(Self.makeSyntheticCGImage(width: 112, height: 112, seed: 42))
        let jpeg = try XCTUnwrap(UIImage(cgImage: avatarImage).jpegData(compressionQuality: 0.9))
        try jpeg.write(to: avatarURL, options: .atomic)

        let realEmbedder = SFaceCoreMLEmbedder(bundle: .main)
        XCTAssertTrue(realEmbedder.isAvailable)

        let cache = BoundPersonPrototypeCache(
            fileURL: cacheFile,
            embedder: realEmbedder,
            detectFaces: { _ in [] } // forces direct embedding fallback on tight synthetic avatar
        )

        // Partner has 12 confirmed local embeddings -> capped at 10, source = .confirmedPhotos.
        let partnerSamples = (0..<12).map { index in
            BoundPersonConfirmedSample(
                observationID: "obs-\(index)",
                mediaID: "media-\(index)",
                quality: 0.9,
                rect: CGRect(x: 0.2, y: 0.2, width: 0.4, height: 0.4),
                localEmbedding: Self.unitVector(angle: Double(index) * 0.005)
            )
        }
        // Friend has 0 confirmed samples -> falls back to avatar using real SFace model.
        let sources: [String: BoundPersonSampleSource] = [
            "p-partner": BoundPersonSampleSource(
                personID: "p-partner",
                confirmedSamples: partnerSamples,
                avatarFileURL: nil
            ),
            "p-friend": BoundPersonSampleSource(
                personID: "p-friend",
                confirmedSamples: [],
                avatarFileURL: avatarURL
            ),
        ]

        let built = await cache.refresh(boundPersonIDs: ["p-partner", "p-friend"], sources: sources)
        XCTAssertEqual(built.count, 2)

        let partnerProto = try XCTUnwrap(await cache.prototype(for: "p-partner"))
        XCTAssertEqual(partnerProto.source, .confirmedPhotos)
        XCTAssertEqual(partnerProto.sampleCount, 10)
        XCTAssertEqual(partnerProto.centroid.count, 128)

        let friendProto = try XCTUnwrap(await cache.prototype(for: "p-friend"))
        XCTAssertEqual(friendProto.source, .avatarFallback)
        XCTAssertEqual(friendProto.sampleCount, 1)
        XCTAssertEqual(friendProto.centroid.count, 128)

        // Verify disk file is excluded from backup and survives reload.
        let resourceValues = try cacheFile.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(resourceValues.isExcludedFromBackup, true)

        let reloaded = BoundPersonPrototypeCache(fileURL: cacheFile, embedder: realEmbedder)
        let loadedProtos = await reloaded.prototypes(for: ["p-partner", "p-friend"])
        XCTAssertEqual(loadedProtos.count, 2)

        // Unbinding p-friend immediately prunes its prototype.
        _ = await reloaded.refresh(boundPersonIDs: ["p-partner"], sources: ["p-partner": sources["p-partner"]!])
        let friendAfterPrune = await reloaded.prototype(for: "p-friend")
        XCTAssertNil(friendAfterPrune)
    }

    @MainActor
    func testCollectSourcesReadsOnlyConfirmedBoundObservationsSortedByQuality() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext

        context.insert(FaceObservation(
            id: "obs-unconfirmed",
            mediaID: "m-1",
            rect: (0.1, 0.1, 0.3, 0.3),
            embedding: Data(),
            cropData: Data(),
            quality: 0.99,
            personID: "p-partner",
            confirmed: false,
            assignmentSource: "auto"
        ))
        context.insert(FaceObservation(
            id: "obs-confirmed-low",
            mediaID: "m-2",
            rect: (0.1, 0.1, 0.3, 0.3),
            embedding: Data(),
            cropData: Data(),
            quality: 0.60,
            personID: "p-partner",
            confirmed: true,
            assignmentSource: "user"
        ))
        context.insert(FaceObservation(
            id: "obs-confirmed-high",
            mediaID: "m-3",
            rect: (0.2, 0.2, 0.4, 0.4),
            embedding: Data(),
            cropData: Data(),
            quality: 0.92,
            personID: "p-partner",
            confirmed: true,
            assignmentSource: "user"
        ))
        context.insert(FaceObservation(
            id: "obs-other-unbound",
            mediaID: "m-4",
            rect: (0.2, 0.2, 0.4, 0.4),
            embedding: Data(),
            cropData: Data(),
            quality: 0.95,
            personID: "p-unbound",
            confirmed: true,
            assignmentSource: "user"
        ))
        try context.save()

        let sources = BoundPersonPrototypeCache.collectSources(
            for: ["p-partner"],
            in: context,
            avatars: nil
        )
        XCTAssertEqual(Set(sources.keys), ["p-partner"])
        let samples = try XCTUnwrap(sources["p-partner"]?.confirmedSamples)
        XCTAssertEqual(samples.map(\.observationID), ["obs-confirmed-high", "obs-confirmed-low"])
    }

    // MARK: - OnDemandFaceMatcher

    func testFastPathResolvesKnownPeopleInZeroMsWithoutLoadingPhotoOrRunningVision() async throws {
        let tempFile = FileManager.default.temporaryDirectory
            .appending(path: "OnDemandFastPath-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let imageLoads = LockedFlag()
        let visionCalls = LockedFlag()

        let cache = BoundPersonPrototypeCache(fileURL: tempFile, embedder: StubEmbedder(vectors: [:]))
        let matcher = OnDemandFaceMatcher(
            prototypeCache: cache,
            embedder: StubEmbedder(vectors: [:]),
            detectFaces: { _ in
                visionCalls.set()
                return []
            }
        )

        let relations = PersonRelations(["p-partner": .kind(.partner)])
        let bindings = try PersonRecipientBindings()
            .setting(.partner, autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)

        let outcome = await matcher.matchPhoto(
            knownPersonIDs: ["p-partner"],
            loadImage: {
                imageLoads.set()
                return nil
            },
            bindings: bindings,
            relations: relations,
            isManualSelectionActive: { false }
        )

        XCTAssertEqual(outcome.source, .knownPeople)
        XCTAssertEqual(outcome.resolution?.targets, [.partner])
        XCTAssertEqual(outcome.resolution?.deliveryMode, .partnerAutoSendEligible)
        XCTAssertFalse(imageLoads.value, "Fast path must not load photo pixels")
        XCTAssertFalse(visionCalls.value, "Fast path must not invoke Vision")
    }

    func testOnDemandSFaceMatchesNewPhotoAndDegradesGroupPhotoAndRejectsStrictThresholdFailures() async throws {
        let tempFile = FileManager.default.temporaryDirectory
            .appending(path: "OnDemandSlowPath-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let partnerVec = Self.unitVector(angle: 0.0)
        let friendVec = Self.unitVector(angle: .pi / 2)

        let cache = BoundPersonPrototypeCache(fileURL: tempFile, embedder: StubEmbedder(vectors: [:]))
        let sources: [String: BoundPersonSampleSource] = [
            "p-partner": BoundPersonSampleSource(
                personID: "p-partner",
                confirmedSamples: [BoundPersonConfirmedSample(
                    observationID: "o1",
                    mediaID: "m1",
                    quality: 0.9,
                    rect: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.4),
                    localEmbedding: partnerVec
                )],
                avatarFileURL: nil
            ),
            "p-friend": BoundPersonSampleSource(
                personID: "p-friend",
                confirmedSamples: [BoundPersonConfirmedSample(
                    observationID: "o2",
                    mediaID: "m2",
                    quality: 0.9,
                    rect: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.4),
                    localEmbedding: friendVec
                )],
                avatarFileURL: nil
            ),
        ]
        _ = await cache.refresh(boundPersonIDs: ["p-partner", "p-friend"], sources: sources)

        let relations = PersonRelations([
            "p-partner": .kind(.partner),
            "p-friend": .kind(.friend),
        ])
        var bindings = PersonRecipientBindings()
        bindings = try bindings.setting(.partner, autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)
        bindings = try bindings.setting(.circle("c-friends"), autoSend: false, for: "p-friend", relation: .kind(.friend), updatedAt: t0)

        let testImage = try XCTUnwrap(Self.makeSyntheticCGImage(width: 240, height: 240, seed: 3))

        // 1) Group photo with partner + friend -> preselects both and degrades autoSend.
        let groupEmbedder = SequenceEmbedder(vectors: [partnerVec, friendVec])
        let groupMatcher = OnDemandFaceMatcher(
            prototypeCache: cache,
            embedder: groupEmbedder,
            detectFaces: { _ in
                [
                    FaceCandidate(rect: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.3), quality: 0.85, points: FaceAlignment.template, yaw: 0.1),
                    FaceCandidate(rect: CGRect(x: 0.6, y: 0.2, width: 0.3, height: 0.3), quality: 0.80, points: FaceAlignment.template, yaw: -0.2),
                ]
            }
        )
        let groupOutcome = await groupMatcher.matchPhoto(
            knownPersonIDs: [],
            loadImage: { testImage },
            bindings: bindings,
            relations: relations,
            isManualSelectionActive: { false }
        )
        XCTAssertEqual(groupOutcome.source, .onDemandSFace)
        XCTAssertEqual(groupOutcome.resolution?.targets, [.partner, .circle("c-friends")])
        XCTAssertEqual(groupOutcome.resolution?.deliveryMode, .preselectConfirm)
        XCTAssertEqual(groupOutcome.resolution?.degradedFromAutoSend, true)

        // 2) Low quality (< 0.55) and turned side profile (|yaw| > 1.05) are both filtered out.
        let strictMatcher = OnDemandFaceMatcher(
            prototypeCache: cache,
            embedder: SequenceEmbedder(vectors: [partnerVec, partnerVec]),
            detectFaces: { _ in
                [
                    FaceCandidate(rect: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.3), quality: 0.50, points: FaceAlignment.template, yaw: 0.0),
                    FaceCandidate(rect: CGRect(x: 0.5, y: 0.2, width: 0.3, height: 0.3), quality: 0.90, points: FaceAlignment.template, yaw: 1.20),
                ]
            }
        )
        let strictOutcome = await strictMatcher.matchPhoto(
            knownPersonIDs: [],
            loadImage: { testImage },
            bindings: bindings,
            relations: relations,
            isManualSelectionActive: { false }
        )
        XCTAssertEqual(strictOutcome.source, .onDemandSFace)
        XCTAssertNil(strictOutcome.resolution)
        XCTAssertTrue(strictOutcome.faceMatches.isEmpty)
    }

    func testOnDemandFaceMatcherNeverOverwritesManualSelectionBeforeOrDuringAsyncRun() async throws {
        let tempFile = FileManager.default.temporaryDirectory
            .appending(path: "OnDemandManualGuard-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let partnerVec = Self.unitVector(angle: 0.0)
        let cache = BoundPersonPrototypeCache(fileURL: tempFile, embedder: StubEmbedder(vectors: [:]))
        _ = await cache.refresh(
            boundPersonIDs: ["p-partner"],
            sources: [
                "p-partner": BoundPersonSampleSource(
                    personID: "p-partner",
                    confirmedSamples: [BoundPersonConfirmedSample(
                        observationID: "o1",
                        mediaID: "m1",
                        quality: 0.9,
                        rect: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.4),
                        localEmbedding: partnerVec
                    )],
                    avatarFileURL: nil
                ),
            ]
        )

        let relations = PersonRelations(["p-partner": .kind(.partner)])
        let bindings = try PersonRecipientBindings()
            .setting(.partner, autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)

        let testImage = try XCTUnwrap(Self.makeSyntheticCGImage(width: 240, height: 240, seed: 5))

        // Case A: manual selection already active before matchPhoto starts -> never loads image.
        let loadedInCaseA = LockedFlag()
        let matcher = OnDemandFaceMatcher(
            prototypeCache: cache,
            embedder: SequenceEmbedder(vectors: [partnerVec]),
            detectFaces: { _ in
                [FaceCandidate(rect: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.4), quality: 0.9, points: FaceAlignment.template, yaw: 0.0)]
            }
        )
        let outcomeA = await matcher.matchPhoto(
            knownPersonIDs: [],
            loadImage: {
                loadedInCaseA.set()
                return testImage
            },
            bindings: bindings,
            relations: relations,
            isManualSelectionActive: { true }
        )
        XCTAssertEqual(outcomeA.source, .skippedManualSelection)
        XCTAssertNil(outcomeA.resolution)
        XCTAssertFalse(loadedInCaseA.value)

        // Case B: user manually changes recipient WHILE Vision/SFace is running -> discarded!
        let manualPickedDuringFlight = LockedFlag()
        let matcherB = OnDemandFaceMatcher(
            prototypeCache: cache,
            embedder: SequenceEmbedder(vectors: [partnerVec]),
            detectFaces: { _ in
                // Simulate the user tapping a recipient chip while Vision is in flight.
                manualPickedDuringFlight.set()
                return [FaceCandidate(rect: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.4), quality: 0.9, points: FaceAlignment.template, yaw: 0.0)]
            }
        )
        let outcomeB = await matcherB.matchPhoto(
            knownPersonIDs: [],
            loadImage: { testImage },
            bindings: bindings,
            relations: relations,
            isManualSelectionActive: { manualPickedDuringFlight.value }
        )
        XCTAssertEqual(outcomeB.source, .skippedManualSelection)
        XCTAssertNil(outcomeB.resolution)
    }

    func testMatcherErrorsNeverLogPersonIDOrEmbeddings() async throws {
        MomentsLog.journal.removeAll()
        let secretPersonID = "SECRET99PERSONID"
        let tempFile = FileManager.default.temporaryDirectory
            .appending(path: "OnDemandPrivacyLog-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let cache = BoundPersonPrototypeCache(fileURL: tempFile, embedder: StubEmbedder(vectors: [:]))
        _ = await cache.refresh(
            boundPersonIDs: [secretPersonID],
            sources: [
                secretPersonID: BoundPersonSampleSource(
                    personID: secretPersonID,
                    confirmedSamples: [BoundPersonConfirmedSample(
                        observationID: "o1",
                        mediaID: "m1",
                        quality: 0.9,
                        rect: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.4),
                        localEmbedding: Self.unitVector(angle: 0.25)
                    )],
                    avatarFileURL: nil
                ),
            ]
        )

        struct SyntheticVisionError: Error {}
        let matcher = OnDemandFaceMatcher(
            prototypeCache: cache,
            embedder: SequenceEmbedder(vectors: [Self.unitVector(angle: 0.25)]),
            detectFaces: { _ in throw SyntheticVisionError() }
        )

        let relations = PersonRelations([secretPersonID: .kind(.partner)])
        let bindings = try PersonRecipientBindings()
            .setting(.partner, autoSend: true, for: secretPersonID, relation: .kind(.partner), updatedAt: t0)
        let testImage = try XCTUnwrap(Self.makeSyntheticCGImage(width: 120, height: 120, seed: 9))

        let outcome = await matcher.matchPhoto(
            knownPersonIDs: [],
            loadImage: { testImage },
            bindings: bindings,
            relations: relations,
            isManualSelectionActive: { false }
        )
        XCTAssertEqual(outcome.source, .failed)
        XCTAssertNil(outcome.resolution)

        for event in MomentsLog.journal.recent {
            XCTAssertNil(event.idPrefix, "Matcher logs must never carry personID prefixes")
            XCTAssertFalse(event.line.contains("SECRET99"), "personID must never leak into logs")
        }
    }

    // MARK: - Helpers

    private static func unitVector(angle: Double, dimension: Int = 128) -> [Float] {
        var values = Array(repeating: Float(0), count: dimension)
        values[0] = Float(cos(angle))
        values[1] = Float(sin(angle))
        return values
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
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = false
    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
    func set() {
        lock.lock()
        storage = true
        lock.unlock()
    }
}

private final class StubEmbedder: FaceEmbedder, @unchecked Sendable {
    let isAvailable = true
    private let vectors: [Int: [Float]]
    init(vectors: [Int: [Float]]) { self.vectors = vectors }
    func embedding(for crop: CGImage) throws -> [Float] {
        vectors[crop.width] ?? Array(repeating: Float(0), count: 128)
    }
}

private final class SequenceEmbedder: FaceEmbedder, @unchecked Sendable {
    let isAvailable = true
    private let lock = NSLock()
    private var queue: [[Float]]
    init(vectors: [[Float]]) { self.queue = vectors }
    func embedding(for crop: CGImage) throws -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        guard !queue.isEmpty else { throw FaceEmbedderError.invalidOutput }
        return queue.removeFirst()
    }
}
