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
        XCTAssertFalse(DailyCirclesFlag.isEnabled, "DailyCirclesFlag must default off")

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

        // Default flag off -> activeBindings stays empty.
        XCTAssertTrue(PersonBindingStore.activeBindings(decisions).isEmpty)

        // Flag on -> exposes stored bindings with partner-only autoSend enforced.
        let active = PersonBindingStore.activeBindings(decisions, dailyCirclesEnabled: true)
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

        // Default DailyCirclesFlag off -> no-op, writes no file.
        let disabled = await cache.refresh(boundPersonIDs: ["p-partner", "p-friend"], sources: sources)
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

        let vals = try cacheFile.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(vals.isExcludedFromBackup, true)

        // Reloads from disk and prunes unbound people.
        let reloaded = BoundPersonPrototypeCache(fileURL: cacheFile, embedder: realEmbedder)
        let loadedCount = await reloaded.prototypes(for: ["p-partner", "p-friend"], dailyCirclesEnabled: true).count
        XCTAssertEqual(loadedCount, 2)
        _ = await reloaded.refresh(boundPersonIDs: ["p-partner"], sources: ["p-partner": sources["p-partner"]!], dailyCirclesEnabled: true)
        let pruned = await reloaded.prototype(for: "p-friend", dailyCirclesEnabled: true)
        XCTAssertNil(pruned)
    }

    @MainActor
    func testCollectSourcesFiltersConfirmedBoundOnlyAndHonorsFlag() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let ctx = container.mainContext
        ctx.insert(FaceObservation(id: "o-auto", mediaID: "m1", rect: (0.1, 0.1, 0.3, 0.3), embedding: Data(), cropData: Data(), quality: 0.99, personID: "p-partner", confirmed: false, assignmentSource: "auto"))
        ctx.insert(FaceObservation(id: "o-low", mediaID: "m2", rect: (0.1, 0.1, 0.3, 0.3), embedding: Data(), cropData: Data(), quality: 0.60, personID: "p-partner", confirmed: true, assignmentSource: "user"))
        ctx.insert(FaceObservation(id: "o-high", mediaID: "m3", rect: (0.2, 0.2, 0.4, 0.4), embedding: Data(), cropData: Data(), quality: 0.92, personID: "p-partner", confirmed: true, assignmentSource: "user"))
        ctx.insert(FaceObservation(id: "o-other", mediaID: "m4", rect: (0.2, 0.2, 0.4, 0.4), embedding: Data(), cropData: Data(), quality: 0.95, personID: "p-unbound", confirmed: true, assignmentSource: "user"))
        try ctx.save()

        XCTAssertTrue(BoundPersonPrototypeCache.collectSources(for: ["p-partner"], in: ctx, avatars: nil).isEmpty)
        let sources = BoundPersonPrototypeCache.collectSources(for: ["p-partner"], in: ctx, avatars: nil, dailyCirclesEnabled: true)
        XCTAssertEqual(Set(sources.keys), ["p-partner"])
        XCTAssertEqual(sources["p-partner"]?.confirmedSamples.map(\.observationID), ["o-high", "o-low"])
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
