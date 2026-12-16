import CoreGraphics
import Foundation
import MomentsCore
import XCTest
@testable import MomentsPhone

final class PersonBindingMatcherTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 200_000)

    func testFeatureDisabledByDefaultSkipsWithoutLoadingPhotoOrRunningVision() async throws {
        XCTAssertFalse(DailyCirclesFlag.isEnabled)
        let (cache, cleanup) = try await makeCache(vectors: ["p-partner": Self.unitVector(0.0)])
        defer { cleanup() }

        let imageLoaded = LockedFlag()
        let visionRan = LockedFlag()
        let matcher = OnDemandFaceMatcher(
            prototypeCache: cache,
            embedder: SequenceEmbedder(vectors: [Self.unitVector(0.0)]),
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
            isManualSelectionActive: { false }
        )
        XCTAssertEqual(outcome.source, .skippedFeatureDisabled)
        XCTAssertNil(outcome.resolution)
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

        for event in MomentsLog.journal.recent {
            XCTAssertNil(event.idPrefix)
            XCTAssertFalse(event.line.contains("SECRET99"))
        }
    }

    // MARK: - Helpers

    private func makeCache(vectors: [String: [Float]]) async throws -> (BoundPersonPrototypeCache, () -> Void) {
        let tempFile = FileManager.default.temporaryDirectory
            .appending(path: "OnDemandMatcherTests-\(UUID().uuidString).json")
        let cache = BoundPersonPrototypeCache(fileURL: tempFile, embedder: SequenceEmbedder(vectors: []))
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
            _ = await cache.refresh(boundPersonIDs: Set(sources.keys), sources: sources, dailyCirclesEnabled: true)
        }
        return (cache, { try? FileManager.default.removeItem(at: tempFile) })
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

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = false
    var value: Bool { lock.lock(); defer { lock.unlock() }; return storage }
    func set() { lock.lock(); storage = true; lock.unlock() }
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
