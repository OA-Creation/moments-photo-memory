import CoreGraphics
import Foundation
import MomentsCore
import XCTest
@testable import MomentsPhone

final class PersonBindingMatcherTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 200_000)

    func testFeatureDisabledOverrideSkipsSlowPathWithoutReadingCacheBuildingEmbedderOrRunningVision() async throws {
        XCTAssertTrue(DailyCirclesFlag.isEnabled)
        let (tempFile, cleanup) = try await makePersistedCacheFile(vectors: ["p-partner": Self.unitVector(0.0)])
        defer { cleanup() }

        let cacheEmbedderBuilt = LockedFlag()
        let matcherEmbedderBuilt = LockedFlag()
        let imageLoaded = LockedFlag()
        let visionRan = LockedFlag()
        let coldCache = BoundPersonPrototypeCache(
            fileURL: tempFile,
            embedderFactory: {
                cacheEmbedderBuilt.set()
                return SequenceEmbedder(vectors: [])
            }
        )
        let matcher = OnDemandFaceMatcher(
            prototypeCache: coldCache,
            embedderFactory: {
                matcherEmbedderBuilt.set()
                return SequenceEmbedder(vectors: [Self.unitVector(0.0)])
            },
            detectFaces: { _ in visionRan.set(); return [] }
        )
        let rels = PersonRelations(["p-partner": .kind(.partner)])
        let bindings = try PersonRecipientBindings()
            .setting(.partner, autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)

        // Slow path (knownPersonIDs empty) with flag off: must not read cache, build embedder, load image, or run Vision.
        let slowOutcome = await matcher.matchPhoto(
            knownPersonIDs: [],
            loadImage: { imageLoaded.set(); return nil },
            bindings: bindings,
            relations: rels,
            dailyCirclesEnabled: false,
            isManualSelectionActive: { false }
        )
        XCTAssertEqual(slowOutcome.source, .skippedFeatureDisabled)
        XCTAssertNil(slowOutcome.resolution)
        XCTAssertFalse(cacheEmbedderBuilt.value)
        XCTAssertFalse(matcherEmbedderBuilt.value)
        XCTAssertFalse(imageLoaded.value)
        XCTAssertFalse(visionRan.value)

        // Fast path is also gated off while DailyCirclesFlag is off.
        let fastOutcome = await matcher.matchPhoto(
            knownPersonIDs: ["p-partner"],
            loadImage: { imageLoaded.set(); return nil },
            bindings: bindings,
            relations: rels,
            dailyCirclesEnabled: false,
            isManualSelectionActive: { false }
        )
        XCTAssertEqual(fastOutcome.source, .skippedFeatureDisabled)
        XCTAssertNil(fastOutcome.resolution)
        XCTAssertFalse(matcherEmbedderBuilt.value)
        XCTAssertFalse(imageLoaded.value)
        XCTAssertFalse(visionRan.value)
    }

    func testFastPathUsesKnownPeopleWithoutLoadingPhotoOrRunningVision() async throws {
        let (cache, cleanup) = try await makeCache(vectors: [:])
        defer { cleanup() }

        let imageLoaded = LockedFlag()
        let visionRan = LockedFlag()
        let matcher = OnDemandFaceMatcher(
            prototypeCache: cache,
            embedder: SequenceEmbedder(vectors: []),
            detectFaces: { _ in visionRan.set(); return [] }
        )
        let rels = PersonRelations(["p-partner": .kind(.partner)])
        let bindings = try PersonRecipientBindings()
            .setting(.partner, autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)

        let outcome = await matcher.matchPhoto(
            knownPersonIDs: ["p-partner"],
            loadImage: { imageLoaded.set(); return nil },
            bindings: bindings,
            relations: rels,
            dailyCirclesEnabled: true,
            isManualSelectionActive: { false }
        )
        XCTAssertEqual(outcome.source, .knownPeople)
        XCTAssertEqual(outcome.resolution?.targets, [.partner])
        XCTAssertEqual(outcome.resolution?.deliveryMode, .partnerAutoSendEligible)
        XCTAssertFalse(imageLoaded.value)
        XCTAssertFalse(visionRan.value)
    }

    func testOnDemandSFaceMatchesNewPhotoDegradesGroupPhotoAndFiltersStrictThresholds() async throws {
        let partnerVec = Self.unitVector(0.0)
        let friendVec = Self.unitVector(.pi / 2)
        let (cache, cleanup) = try await makeCache(vectors: ["p-partner": partnerVec, "p-friend": friendVec])
        defer { cleanup() }

        let rels = PersonRelations(["p-partner": .kind(.partner), "p-friend": .kind(.friend)])
        var bindings = try PersonRecipientBindings()
            .setting(.partner, autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)
        bindings = try bindings.setting(.circle("c-friends"), autoSend: false, for: "p-friend", relation: .kind(.friend), updatedAt: t0)
        let image = try XCTUnwrap(Self.makeSyntheticCGImage(width: 200, height: 200, seed: 3))

        // Group photo: partner + friend -> preselect both, degrade autoSend.
        let groupMatcher = OnDemandFaceMatcher(
            prototypeCache: cache,
            embedder: SequenceEmbedder(vectors: [partnerVec, friendVec]),
            detectFaces: { _ in [
                FaceCandidate(rect: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.3), quality: 0.85, points: FaceAlignment.template, yaw: 0.1),
                FaceCandidate(rect: CGRect(x: 0.6, y: 0.2, width: 0.3, height: 0.3), quality: 0.80, points: FaceAlignment.template, yaw: -0.2),
            ] }
        )
        let group = await groupMatcher.matchPhoto(
            knownPersonIDs: [], loadImage: { image }, bindings: bindings, relations: rels,
            dailyCirclesEnabled: true, isManualSelectionActive: { false }
        )
        XCTAssertEqual(group.source, .onDemandSFace)
        XCTAssertEqual(group.resolution?.targets, [.partner, .circle("c-friends")])
        XCTAssertEqual(group.resolution?.deliveryMode, .preselectConfirm)
        XCTAssertEqual(group.resolution?.degradedFromAutoSend, true)
        XCTAssertEqual(group.unmatchedFaceCount, 0)

        // Low quality (< 0.55) and side profile (|yaw| > 1.05) filtered out.
        let strictMatcher = OnDemandFaceMatcher(
            prototypeCache: cache,
            embedder: SequenceEmbedder(vectors: [partnerVec, partnerVec]),
            detectFaces: { _ in [
                FaceCandidate(rect: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.3), quality: 0.50, points: FaceAlignment.template, yaw: 0.0),
                FaceCandidate(rect: CGRect(x: 0.5, y: 0.2, width: 0.3, height: 0.3), quality: 0.90, points: FaceAlignment.template, yaw: 1.20),
            ] }
        )
        let filtered = await strictMatcher.matchPhoto(
            knownPersonIDs: [], loadImage: { image }, bindings: bindings, relations: rels,
            dailyCirclesEnabled: true, isManualSelectionActive: { false }
        )
        XCTAssertEqual(filtered.source, .onDemandSFace)
        XCTAssertNil(filtered.resolution)
        XCTAssertTrue(filtered.faceMatches.isEmpty)
        XCTAssertEqual(filtered.unmatchedFaceCount, 2)
    }

    func testNewGroupPhotoWithPartnerAndUnrecognizedOrSideProfileFaceDegradesAutoSend() async throws {
        let partnerVec = Self.unitVector3D(a: 1.0, b: 0.0)
        let friendVec = Self.unitVector3D(a: 0.0, b: 1.0)
        let strangerVec = Self.unitVector3D(a: 0.0, b: 0.0) // orthogonal [0, 0, 1, ...]
        let (cache, cleanup) = try await makeCache(vectors: ["p-partner": partnerVec, "p-friend": friendVec])
        defer { cleanup() }

        let rels = PersonRelations(["p-partner": .kind(.partner), "p-friend": .kind(.friend)])
        var bindings = try PersonRecipientBindings()
            .setting(.partner, autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)
        bindings = try bindings.setting(.circle("c-friends"), autoSend: false, for: "p-friend", relation: .kind(.friend), updatedAt: t0)
        let image = try XCTUnwrap(Self.makeSyntheticCGImage(width: 200, height: 200, seed: 4))

        // Baseline: partner alone stays auto-send eligible with 0 unmatched faces.
        let soloMatcher = OnDemandFaceMatcher(
            prototypeCache: cache,
            embedder: SequenceEmbedder(vectors: [partnerVec]),
            detectFaces: { _ in [
                FaceCandidate(rect: CGRect(x: 0.2, y: 0.2, width: 0.4, height: 0.4), quality: 0.90, points: FaceAlignment.template, yaw: 0.0),
            ] }
        )
        let solo = await soloMatcher.matchPhoto(
            knownPersonIDs: [], loadImage: { image }, bindings: bindings, relations: rels,
            dailyCirclesEnabled: true, isManualSelectionActive: { false }
        )
        XCTAssertEqual(solo.source, .onDemandSFace)
        XCTAssertEqual(solo.resolution?.targets, [.partner])
        XCTAssertEqual(solo.resolution?.deliveryMode, .partnerAutoSendEligible)
        XCTAssertEqual(solo.resolution?.degradedFromAutoSend, false)
        XCTAssertEqual(solo.resolution?.hasUnboundNonPartnerPerson, false)
        XCTAssertEqual(solo.unmatchedFaceCount, 0)

        // Scenario A: partner + unknown/unbound stranger -> degrade to .preselectConfirm, preserve unmatchedFaceCount == 1.
        let withStrangerMatcher = OnDemandFaceMatcher(
            prototypeCache: cache,
            embedder: SequenceEmbedder(vectors: [partnerVec, strangerVec]),
            detectFaces: { _ in [
                FaceCandidate(rect: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.3), quality: 0.90, points: FaceAlignment.template, yaw: 0.0),
                FaceCandidate(rect: CGRect(x: 0.6, y: 0.2, width: 0.3, height: 0.3), quality: 0.85, points: FaceAlignment.template, yaw: 0.1),
            ] }
        )
        let withStranger = await withStrangerMatcher.matchPhoto(
            knownPersonIDs: [], loadImage: { image }, bindings: bindings, relations: rels,
            dailyCirclesEnabled: true, isManualSelectionActive: { false }
        )
        XCTAssertEqual(withStranger.source, .onDemandSFace)
        XCTAssertEqual(withStranger.resolution?.targets, [.partner])
        XCTAssertEqual(withStranger.resolution?.deliveryMode, .preselectConfirm)
        XCTAssertEqual(withStranger.resolution?.degradedFromAutoSend, true)
        XCTAssertEqual(withStranger.resolution?.hasUnboundNonPartnerPerson, true)
        XCTAssertEqual(withStranger.unmatchedFaceCount, 1)
        XCTAssertEqual(withStranger.faceMatches.map(\.personID), ["p-partner"])

        // Scenario B: partner + side-profile & low-quality extra faces -> degrade to .preselectConfirm, preserve unmatchedFaceCount == 2.
        let withFilteredFacesMatcher = OnDemandFaceMatcher(
            prototypeCache: cache,
            embedder: SequenceEmbedder(vectors: [partnerVec]),
            detectFaces: { _ in [
                FaceCandidate(rect: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.3), quality: 0.90, points: FaceAlignment.template, yaw: 0.0),
                FaceCandidate(rect: CGRect(x: 0.5, y: 0.2, width: 0.2, height: 0.2), quality: 0.85, points: FaceAlignment.template, yaw: -1.20),
                FaceCandidate(rect: CGRect(x: 0.75, y: 0.2, width: 0.2, height: 0.2), quality: 0.50, points: FaceAlignment.template, yaw: 0.0),
            ] }
        )
        let withFiltered = await withFilteredFacesMatcher.matchPhoto(
            knownPersonIDs: [], loadImage: { image }, bindings: bindings, relations: rels,
            dailyCirclesEnabled: true, isManualSelectionActive: { false }
        )
        XCTAssertEqual(withFiltered.source, .onDemandSFace)
        XCTAssertEqual(withFiltered.resolution?.targets, [.partner])
        XCTAssertEqual(withFiltered.resolution?.deliveryMode, .preselectConfirm)
        XCTAssertEqual(withFiltered.resolution?.degradedFromAutoSend, true)
        XCTAssertEqual(withFiltered.resolution?.hasUnboundNonPartnerPerson, true)
        XCTAssertEqual(withFiltered.unmatchedFaceCount, 2)

        // Scenario C: partner + bound friend + stranger -> removing friend chip must NOT re-promote to autoSend.
        let threePeopleMatcher = OnDemandFaceMatcher(
            prototypeCache: cache,
            embedder: SequenceEmbedder(vectors: [partnerVec, friendVec, strangerVec]),
            detectFaces: { _ in [
                FaceCandidate(rect: CGRect(x: 0.05, y: 0.2, width: 0.25, height: 0.3), quality: 0.90, points: FaceAlignment.template, yaw: 0.0),
                FaceCandidate(rect: CGRect(x: 0.35, y: 0.2, width: 0.25, height: 0.3), quality: 0.88, points: FaceAlignment.template, yaw: 0.0),
                FaceCandidate(rect: CGRect(x: 0.65, y: 0.2, width: 0.25, height: 0.3), quality: 0.85, points: FaceAlignment.template, yaw: 0.0),
            ] }
        )
        let threePeople = await threePeopleMatcher.matchPhoto(
            knownPersonIDs: [], loadImage: { image }, bindings: bindings, relations: rels,
            dailyCirclesEnabled: true, isManualSelectionActive: { false }
        )
        XCTAssertEqual(threePeople.unmatchedFaceCount, 1)
        let afterRemovingFriend = try XCTUnwrap(threePeople.resolution?.afterRemoving(target: .circle("c-friends")))
        XCTAssertEqual(afterRemovingFriend.targets, [.partner])
        XCTAssertEqual(afterRemovingFriend.deliveryMode, .preselectConfirm)
        XCTAssertTrue(afterRemovingFriend.degradedFromAutoSend)
        XCTAssertTrue(afterRemovingFriend.hasUnboundNonPartnerPerson)
    }

    func testStrictThresholdsEnforceDistanceMarginQualityAndNegativeYawBoundaries() async throws {
        let partnerVec = Self.unitVector3D(a: 1.0, b: 0.0)
        let friendVec = Self.unitVector3D(a: 0.0, b: 1.0)
        let (cache, cleanup) = try await makeCache(vectors: ["p-partner": partnerVec, "p-friend": friendVec])
        defer { cleanup() }

        let rels = PersonRelations(["p-partner": .kind(.partner), "p-friend": .kind(.friend)])
        var bindings = try PersonRecipientBindings()
            .setting(.partner, autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)
        bindings = try bindings.setting(.circle("c-friends"), autoSend: false, for: "p-friend", relation: .kind(.friend), updatedAt: t0)
        let image = try XCTUnwrap(Self.makeSyntheticCGImage(width: 200, height: 200, seed: 6))

        func runSingleFace(quality: Double, yaw: Double?, vector: [Float]) async -> OnDemandFaceMatchOutcome {
            let matcher = OnDemandFaceMatcher(
                prototypeCache: cache,
                embedder: SequenceEmbedder(vectors: [vector]),
                detectFaces: { _ in [
                    FaceCandidate(rect: CGRect(x: 0.2, y: 0.2, width: 0.4, height: 0.4), quality: quality, points: FaceAlignment.template, yaw: yaw),
                ] }
            )
            return await matcher.matchPhoto(
                knownPersonIDs: [], loadImage: { image }, bindings: bindings, relations: rels,
                dailyCirclesEnabled: true, isManualSelectionActive: { false }
            )
        }

        // Cosine distance boundary (<= 0.50): d = 0.51 rejected, d = 0.49 accepted.
        let distTooFar = await runSingleFace(quality: 0.90, yaw: 0.0, vector: Self.unitVector3D(a: 0.49, b: 0.0))
        XCTAssertNil(distTooFar.resolution)
        XCTAssertTrue(distTooFar.faceMatches.isEmpty)
        XCTAssertEqual(distTooFar.unmatchedFaceCount, 1)

        let distWithin = await runSingleFace(quality: 0.90, yaw: 0.0, vector: Self.unitVector3D(a: 0.51, b: 0.0))
        XCTAssertEqual(distWithin.resolution?.targets, [.partner])
        XCTAssertEqual(distWithin.resolution?.deliveryMode, .partnerAutoSendEligible)
        XCTAssertEqual(distWithin.unmatchedFaceCount, 0)

        // Second-best margin boundary (>= 0.08): d_partner = 0.30, d_friend = 0.37 (margin 0.07) rejected;
        // d_partner = 0.30, d_friend = 0.39 (margin 0.09) accepted.
        let marginTooSmall = await runSingleFace(quality: 0.90, yaw: 0.0, vector: Self.unitVector3D(a: 0.70, b: 0.63))
        XCTAssertNil(marginTooSmall.resolution)
        XCTAssertTrue(marginTooSmall.faceMatches.isEmpty)
        XCTAssertEqual(marginTooSmall.unmatchedFaceCount, 1)

        let marginWithin = await runSingleFace(quality: 0.90, yaw: 0.0, vector: Self.unitVector3D(a: 0.70, b: 0.61))
        XCTAssertEqual(marginWithin.resolution?.targets, [.partner])
        XCTAssertEqual(marginWithin.unmatchedFaceCount, 0)

        // Negative yaw boundary (|yaw| <= 1.05): -1.06 rejected, -1.05 accepted.
        let negYawRejected = await runSingleFace(quality: 0.90, yaw: -1.06, vector: partnerVec)
        XCTAssertNil(negYawRejected.resolution)
        XCTAssertEqual(negYawRejected.unmatchedFaceCount, 1)

        let negYawAccepted = await runSingleFace(quality: 0.90, yaw: -1.05, vector: partnerVec)
        XCTAssertEqual(negYawAccepted.resolution?.targets, [.partner])
        XCTAssertEqual(negYawAccepted.unmatchedFaceCount, 0)

        // Quality boundary (>= 0.55): 0.54 rejected, 0.55 accepted.
        let qualityRejected = await runSingleFace(quality: 0.54, yaw: 0.0, vector: partnerVec)
        XCTAssertNil(qualityRejected.resolution)
        XCTAssertEqual(qualityRejected.unmatchedFaceCount, 1)

        let qualityAccepted = await runSingleFace(quality: 0.55, yaw: 0.0, vector: partnerVec)
        XCTAssertEqual(qualityAccepted.resolution?.targets, [.partner])
        XCTAssertEqual(qualityAccepted.unmatchedFaceCount, 0)
    }

    @MainActor
    func testSlowPathRunsDetectionAndEmbeddingOnVisionLaneOffMainThread() async throws {
        XCTAssertTrue(Thread.isMainThread)
        let partnerVec = Self.unitVector(0.0)
        let (cache, cleanup) = try await makeCache(vectors: ["p-partner": partnerVec])
        defer { cleanup() }

        let recorder = QueueRecorder()
        let embedder = HookedEmbedder {
            recorder.record()
            return partnerVec
        }
        let matcher = OnDemandFaceMatcher(
            prototypeCache: cache,
            embedder: embedder,
            detectFaces: { _ in
                recorder.record()
                return [FaceCandidate(rect: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.4), quality: 0.9, points: FaceAlignment.template, yaw: 0.0)]
            }
        )
        let rels = PersonRelations(["p-partner": .kind(.partner)])
        let bindings = try PersonRecipientBindings()
            .setting(.partner, autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)
        let image = try XCTUnwrap(Self.makeSyntheticCGImage(width: 160, height: 160, seed: 8))

        let outcome = await matcher.matchPhoto(
            knownPersonIDs: [],
            loadImage: { image },
            bindings: bindings,
            relations: rels,
            dailyCirclesEnabled: true,
            isManualSelectionActive: { false }
        )
        XCTAssertEqual(outcome.source, .onDemandSFace)
        XCTAssertEqual(outcome.resolution?.targets, [.partner])

        let entries = recorder.snapshot()
        XCTAssertEqual(entries.count, 2, "expected detection followed by embedding")
        for entry in entries {
            XCTAssertEqual(entry.queueName, "Moments.VisionLane")
            XCTAssertFalse(entry.isMainThread)
        }
    }

    func testSwitchingPhotoSupersedesInFlightMatchInLoadImageAndVisionLane() async throws {
        let partnerVec = Self.unitVector(0.0)
        let friendVec = Self.unitVector(.pi / 2)
        let (cache, cleanup) = try await makeCache(vectors: ["p-partner": partnerVec, "p-friend": friendVec])
        defer { cleanup() }

        let rels = PersonRelations(["p-partner": .kind(.partner), "p-friend": .kind(.friend)])
        var bindings = try PersonRecipientBindings()
            .setting(.partner, autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)
        bindings = try bindings.setting(.circle("c-friends"), autoSend: false, for: "p-friend", relation: .kind(.friend), updatedAt: t0)
        let imageA = try XCTUnwrap(Self.makeSyntheticCGImage(width: 160, height: 160, seed: 11))
        let imageB = try XCTUnwrap(Self.makeSyntheticCGImage(width: 160, height: 160, seed: 12))

        // Case 1: Photo A suspended in loadImage, Photo B enters slow path and completes first.
        let loadAEntered = AsyncGate()
        let loadARelease = AsyncGate()
        let detectCalls = LockedCounter()
        let matcherLoadSwitch = OnDemandFaceMatcher(
            prototypeCache: cache,
            embedder: SequenceEmbedder(vectors: [friendVec, partnerVec]),
            detectFaces: { _ in
                detectCalls.increment()
                return [FaceCandidate(rect: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.4), quality: 0.9, points: FaceAlignment.template, yaw: 0.0)]
            }
        )
        let taskA = Task {
            await matcherLoadSwitch.matchPhoto(
                knownPersonIDs: [],
                loadImage: {
                    await loadAEntered.open()
                    await loadARelease.wait()
                    return imageA
                },
                bindings: bindings,
                relations: rels,
                dailyCirclesEnabled: true,
                isManualSelectionActive: { false }
            )
        }
        await loadAEntered.wait()

        let outcomeB = await matcherLoadSwitch.matchPhoto(
            knownPersonIDs: [],
            loadImage: { imageB },
            bindings: bindings,
            relations: rels,
            dailyCirclesEnabled: true,
            isManualSelectionActive: { false }
        )
        XCTAssertEqual(outcomeB.source, .onDemandSFace)
        XCTAssertEqual(outcomeB.resolution?.targets, [.circle("c-friends")])

        await loadARelease.open()
        let outcomeA = await taskA.value
        XCTAssertEqual(outcomeA.source, .cancelled)
        XCTAssertNil(outcomeA.resolution)
        XCTAssertTrue(outcomeA.faceMatches.isEmpty)
        XCTAssertEqual(detectCalls.value, 1, "superseded photo A must not run Vision detection")

        // Case 2: Photo A suspended inside VisionLane detectFaces, Photo B takes 0 ms fast path.
        let detectAEntered = AsyncGate()
        let detectARelease = DispatchSemaphore(value: 0)
        let embedCalls = LockedCounter()
        let matcherVisionSwitch = OnDemandFaceMatcher(
            prototypeCache: cache,
            embedder: HookedEmbedder {
                embedCalls.increment()
                return partnerVec
            },
            detectFaces: { _ in
                Task { await detectAEntered.open() }
                _ = detectARelease.wait(timeout: .now() + 5)
                return [
                    FaceCandidate(rect: CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.3), quality: 0.9, points: FaceAlignment.template, yaw: 0.0),
                    FaceCandidate(rect: CGRect(x: 0.5, y: 0.1, width: 0.3, height: 0.3), quality: 0.9, points: FaceAlignment.template, yaw: 0.0),
                ]
            }
        )
        let taskVisionA = Task {
            await matcherVisionSwitch.matchPhoto(
                knownPersonIDs: [],
                loadImage: { imageA },
                bindings: bindings,
                relations: rels,
                dailyCirclesEnabled: true,
                isManualSelectionActive: { false }
            )
        }
        await detectAEntered.wait()

        let fastB = await matcherVisionSwitch.matchPhoto(
            knownPersonIDs: ["p-friend"],
            loadImage: { nil },
            bindings: bindings,
            relations: rels,
            dailyCirclesEnabled: true,
            isManualSelectionActive: { false }
        )
        XCTAssertEqual(fastB.source, .knownPeople)
        XCTAssertEqual(fastB.resolution?.targets, [.circle("c-friends")])

        detectARelease.signal()
        let visionOutcomeA = await taskVisionA.value
        XCTAssertEqual(visionOutcomeA.source, .cancelled)
        XCTAssertNil(visionOutcomeA.resolution)
        XCTAssertEqual(embedCalls.value, 0, "cancellation flag must stop embedding inside VisionLane.run")
    }

    func testTaskCancellationAndCancelCurrentReturnCancelledAndStopVisionLoop() async throws {
        let partnerVec = Self.unitVector(0.0)
        let (cache, cleanup) = try await makeCache(vectors: ["p-partner": partnerVec])
        defer { cleanup() }

        let rels = PersonRelations(["p-partner": .kind(.partner)])
        let bindings = try PersonRecipientBindings()
            .setting(.partner, autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)
        let image = try XCTUnwrap(Self.makeSyntheticCGImage(width: 160, height: 160, seed: 13))

        // 1. Pre-cancelled task returns .cancelled before building embedder or loading image.
        let embedderBuilt = LockedFlag()
        let loadImageCalled = LockedFlag()
        let preCancelMatcher = OnDemandFaceMatcher(
            prototypeCache: cache,
            embedderFactory: {
                embedderBuilt.set()
                return SequenceEmbedder(vectors: [partnerVec])
            },
            detectFaces: { _ in [] }
        )
        let startGate = AsyncGate()
        let preCancelledTask = Task {
            await startGate.wait()
            return await preCancelMatcher.matchPhoto(
                knownPersonIDs: [],
                loadImage: { loadImageCalled.set(); return image },
                bindings: bindings,
                relations: rels,
                dailyCirclesEnabled: true,
                isManualSelectionActive: { false }
            )
        }
        preCancelledTask.cancel()
        await startGate.open()
        let preCancelledOutcome = await preCancelledTask.value
        XCTAssertEqual(preCancelledOutcome.source, .cancelled)
        XCTAssertNil(preCancelledOutcome.resolution)
        XCTAssertFalse(embedderBuilt.value, "cancelled task must not resolve/load SFace embedder")
        XCTAssertFalse(loadImageCalled.value)

        // 2. External Task.cancel() while suspended in loadImage returning nil -> .cancelled (not .failed or .skippedManualSelection).
        let loadEntered = AsyncGate()
        let loadRelease = AsyncGate()
        let cancelDuringLoadMatcher = OnDemandFaceMatcher(
            prototypeCache: cache,
            embedder: SequenceEmbedder(vectors: [partnerVec]),
            detectFaces: { _ in [] }
        )
        let loadTask = Task {
            await cancelDuringLoadMatcher.matchPhoto(
                knownPersonIDs: [],
                loadImage: {
                    await loadEntered.open()
                    await loadRelease.wait()
                    return nil
                },
                bindings: bindings,
                relations: rels,
                dailyCirclesEnabled: true,
                isManualSelectionActive: { false }
            )
        }
        await loadEntered.wait()
        loadTask.cancel()
        await loadRelease.open()
        let loadCancelledOutcome = await loadTask.value
        XCTAssertEqual(loadCancelledOutcome.source, .cancelled)
        XCTAssertNil(loadCancelledOutcome.resolution)

        // 3. cancelCurrent() mid-VisionLane multi-face loop stops subsequent face embeddings.
        let firstEmbedEntered = AsyncGate()
        let firstEmbedRelease = DispatchSemaphore(value: 0)
        let embedCount = LockedCounter()
        let cancelLoopMatcher = OnDemandFaceMatcher(
            prototypeCache: cache,
            embedder: HookedEmbedder {
                let n = embedCount.increment()
                if n == 1 {
                    Task { await firstEmbedEntered.open() }
                    _ = firstEmbedRelease.wait(timeout: .now() + 5)
                }
                return partnerVec
            },
            detectFaces: { _ in [
                FaceCandidate(rect: CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.3), quality: 0.9, points: FaceAlignment.template, yaw: 0.0),
                FaceCandidate(rect: CGRect(x: 0.5, y: 0.1, width: 0.3, height: 0.3), quality: 0.9, points: FaceAlignment.template, yaw: 0.0),
            ] }
        )
        let loopTask = Task {
            await cancelLoopMatcher.matchPhoto(
                knownPersonIDs: [],
                loadImage: { image },
                bindings: bindings,
                relations: rels,
                dailyCirclesEnabled: true,
                isManualSelectionActive: { false }
            )
        }
        await firstEmbedEntered.wait()
        await cancelLoopMatcher.cancelCurrent()
        firstEmbedRelease.signal()
        let loopOutcome = await loopTask.value
        XCTAssertEqual(loopOutcome.source, .cancelled)
        XCTAssertNil(loopOutcome.resolution)
        XCTAssertEqual(embedCount.value, 1, "second face must not be embedded after cancelCurrent()")
    }

    func testManualSelectionIsNeverOverwrittenBeforeOrDuringAsyncVisionRun() async throws {
        let partnerVec = Self.unitVector(0.0)
        let (cache, cleanup) = try await makeCache(vectors: ["p-partner": partnerVec])
        defer { cleanup() }

        let rels = PersonRelations(["p-partner": .kind(.partner)])
        let bindings = try PersonRecipientBindings()
            .setting(.partner, autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)
        let image = try XCTUnwrap(Self.makeSyntheticCGImage(width: 200, height: 200, seed: 5))

        // Before start: never loads image.
        let loadedBefore = LockedFlag()
        let matcherA = OnDemandFaceMatcher(
            prototypeCache: cache,
            embedder: SequenceEmbedder(vectors: [partnerVec]),
            detectFaces: { _ in [FaceCandidate(rect: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.4), quality: 0.9, points: FaceAlignment.template, yaw: 0.0)] }
        )
        let outcomeA = await matcherA.matchPhoto(
            knownPersonIDs: [], loadImage: { loadedBefore.set(); return image },
            bindings: bindings, relations: rels, dailyCirclesEnabled: true, isManualSelectionActive: { true }
        )
        XCTAssertEqual(outcomeA.source, .skippedManualSelection)
        XCTAssertNil(outcomeA.resolution)
        XCTAssertFalse(loadedBefore.value)

        // During in-flight Vision pass: discarded before returning.
        let pickedDuringFlight = LockedFlag()
        let matcherB = OnDemandFaceMatcher(
            prototypeCache: cache,
            embedder: SequenceEmbedder(vectors: [partnerVec]),
            detectFaces: { _ in
                pickedDuringFlight.set()
                return [FaceCandidate(rect: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.4), quality: 0.9, points: FaceAlignment.template, yaw: 0.0)]
            }
        )
        let outcomeB = await matcherB.matchPhoto(
            knownPersonIDs: [], loadImage: { image }, bindings: bindings, relations: rels,
            dailyCirclesEnabled: true, isManualSelectionActive: { pickedDuringFlight.value }
        )
        XCTAssertEqual(outcomeB.source, .skippedManualSelection)
        XCTAssertNil(outcomeB.resolution)
    }

    func testMatcherErrorsNeverLogPersonIDOrEmbeddings() async throws {
        MomentsLog.journal.removeAll()
        let secretID = "SECRET99PERSONID"
        let (cache, cleanup) = try await makeCache(vectors: [secretID: Self.unitVector(0.25)])
        defer { cleanup() }

        struct SyntheticVisionError: Error {}
        let matcher = OnDemandFaceMatcher(
            prototypeCache: cache,
            embedder: SequenceEmbedder(vectors: [Self.unitVector(0.25)]),
            detectFaces: { _ in throw SyntheticVisionError() }
        )
        let rels = PersonRelations([secretID: .kind(.partner)])
        let bindings = try PersonRecipientBindings()
            .setting(.partner, autoSend: true, for: secretID, relation: .kind(.partner), updatedAt: t0)
        let image = try XCTUnwrap(Self.makeSyntheticCGImage(width: 120, height: 120, seed: 9))

        let outcome = await matcher.matchPhoto(
            knownPersonIDs: [], loadImage: { image }, bindings: bindings, relations: rels,
            dailyCirclesEnabled: true, isManualSelectionActive: { false }
        )
        XCTAssertEqual(outcome.source, .failed)
        XCTAssertNil(outcome.resolution)

        let events = MomentsLog.journal.recent.filter { $0.name == "ondemand-face-match-failed" }
        XCTAssertEqual(events.count, 1, "expected exactly one diagnostic error event")
        for event in events {
            XCTAssertNil(event.idPrefix)
            XCTAssertFalse(event.line.contains("SECRET99"))
            XCTAssertFalse(event.line.contains(secretID))
            XCTAssertFalse(event.line.contains("0.9689"))
        }
        for event in MomentsLog.journal.recent {
            XCTAssertNil(event.idPrefix)
            XCTAssertFalse(event.line.contains("SECRET99"))
        }
    }

    func testRealSFaceCoreMLEmbedderEndToEndSmoke() async throws {
        let realEmbedder = SFaceCoreMLEmbedder(bundle: .main)
        XCTAssertTrue(realEmbedder.isAvailable)
        let image = try XCTUnwrap(Self.makeSyntheticCGImage(width: 160, height: 160, seed: 21))
        let crop = try XCTUnwrap(FaceAlignment.alignedCrop(image, points: FaceAlignment.template))
        let prototypeVector = try realEmbedder.embedding(for: crop)
        XCTAssertEqual(prototypeVector.count, BoundPersonMatcherRules.embeddingDimension)

        let (cache, cleanup) = try await makeCache(vectors: ["p-partner": prototypeVector])
        defer { cleanup() }

        let rels = PersonRelations(["p-partner": .kind(.partner)])
        let bindings = try PersonRecipientBindings()
            .setting(.partner, autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)
        let matcher = OnDemandFaceMatcher(
            prototypeCache: cache,
            embedder: realEmbedder,
            detectFaces: { _ in [
                FaceCandidate(rect: CGRect(x: 0.1, y: 0.1, width: 0.6, height: 0.6), quality: 0.92, points: FaceAlignment.template, yaw: 0.0),
            ] }
        )

        let outcome = await matcher.matchPhoto(
            knownPersonIDs: [],
            loadImage: { image },
            bindings: bindings,
            relations: rels,
            dailyCirclesEnabled: true,
            isManualSelectionActive: { false }
        )
        XCTAssertEqual(outcome.source, .onDemandSFace)
        XCTAssertEqual(outcome.resolution?.targets, [.partner])
        XCTAssertEqual(outcome.resolution?.deliveryMode, .partnerAutoSendEligible)
        XCTAssertEqual(outcome.faceMatches.map(\.personID), ["p-partner"])
        XCTAssertEqual(outcome.unmatchedFaceCount, 0)
    }

    // MARK: - Helpers

    private func makePersistedCacheFile(vectors: [String: [Float]]) async throws -> (URL, () -> Void) {
        let tempFile = FileManager.default.temporaryDirectory
            .appending(path: "OnDemandMatcherTests-\(UUID().uuidString).json")
        let seedCache = BoundPersonPrototypeCache(fileURL: tempFile, embedder: SequenceEmbedder(vectors: []))
        var sources: [String: BoundPersonSampleSource] = [:]
        for (id, vec) in vectors {
            sources[id] = BoundPersonSampleSource(
                personID: id,
                confirmedSamples: [BoundPersonConfirmedSample(
                    observationID: "o-\(id)", mediaID: "m-\(id)", quality: 0.9,
                    rect: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.4), localEmbedding: vec
                )],
                avatarFileURL: nil
            )
        }
        if !sources.isEmpty {
            _ = await seedCache.refresh(boundPersonIDs: Set(sources.keys), sources: sources, dailyCirclesEnabled: true)
        }
        return (tempFile, { try? FileManager.default.removeItem(at: tempFile) })
    }

    private func makeCache(vectors: [String: [Float]]) async throws -> (BoundPersonPrototypeCache, () -> Void) {
        let (tempFile, cleanup) = try await makePersistedCacheFile(vectors: vectors)
        let cache = BoundPersonPrototypeCache(fileURL: tempFile, embedder: SequenceEmbedder(vectors: []))
        return (cache, cleanup)
    }

    private static func unitVector(_ angle: Double, dimension: Int = 128) -> [Float] {
        var v = Array(repeating: Float(0), count: dimension)
        v[0] = Float(cos(angle))
        v[1] = Float(sin(angle))
        return v
    }

    /// Constructs a unit vector `[a, b, sqrt(1 - a^2 - b^2), 0, ...]` so cosine distance
    /// to `[1, 0, 0, ...]` is `1 - a` and to `[0, 1, 0, ...]` is `1 - b`.
    private static func unitVector3D(a: Double, b: Double, dimension: Int = 128) -> [Float] {
        var v = Array(repeating: Float(0), count: dimension)
        let remainder = max(0.0, 1.0 - a * a - b * b)
        v[0] = Float(a)
        v[1] = Float(b)
        v[2] = Float(sqrt(remainder))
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

private actor AsyncGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if opened { return }
        await withCheckedContinuation { continuation in
            if opened {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
        }
    }

    func open() {
        opened = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = false
    var value: Bool { lock.lock(); defer { lock.unlock() }; return storage }
    func set() { lock.lock(); storage = true; lock.unlock() }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return storage }
    @discardableResult
    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        storage += 1
        return storage
    }
}

private final class QueueRecorder: @unchecked Sendable {
    struct Entry: Sendable {
        let queueName: String?
        let isMainThread: Bool
    }
    private let lock = NSLock()
    private var entries: [Entry] = []
    func record() {
        let entry = Entry(queueName: OperationQueue.current?.name, isMainThread: Thread.isMainThread)
        lock.lock()
        entries.append(entry)
        lock.unlock()
    }
    func snapshot() -> [Entry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}

private final class HookedEmbedder: FaceEmbedder, @unchecked Sendable {
    let isAvailable = true
    private let handler: @Sendable () throws -> [Float]
    init(_ handler: @escaping @Sendable () throws -> [Float]) { self.handler = handler }
    func embedding(for crop: CGImage) throws -> [Float] { try handler() }
}

private final class SequenceEmbedder: FaceEmbedder, @unchecked Sendable {
    let isAvailable = true
    private let lock = NSLock()
    private var queue: [[Float]]
    init(vectors: [[Float]]) { self.queue = vectors }
    func embedding(for crop: CGImage) throws -> [Float] {
        lock.lock(); defer { lock.unlock() }
        guard !queue.isEmpty else { throw FaceEmbedderError.invalidOutput }
        return queue.removeFirst()
    }
}
