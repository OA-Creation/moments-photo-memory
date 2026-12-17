import Foundation
import XCTest
@testable import MomentsCore

final class PhotoStackCompactionTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_700_000_000)

    func testUnloadingFeaturePrintsIntoVisualClusterIDsProducesIdenticalStacks() {
        let detector = PhotoStackDetector()
        let sceneA: [Float] = [1, 0, 0, 0]
        let sceneANear: [Float] = [0.99, 0.08, 0, 0]
        let sceneB: [Float] = [0, 1, 0, 0]
        let sceneBNear: [Float] = [0.05, 0.99, 0, 0]

        // Notice all 5 photos share the exact same perceptual hash (0), so
        // without visualClusterID, unloading featurePrint would wrongly merge sceneA and sceneB!
        let withVectors: [StackPhoto] = [
            StackPhoto(id: "p1", captureDate: base.addingTimeInterval(0), perceptualHash: 0, featurePrint: sceneA, quality: StackQuality(sharpness: 100)),
            StackPhoto(id: "p2", captureDate: base.addingTimeInterval(1), perceptualHash: 0, featurePrint: sceneANear, quality: StackQuality(sharpness: 500)),
            StackPhoto(id: "p3", captureDate: base.addingTimeInterval(2), perceptualHash: 0, featurePrint: sceneA, quality: StackQuality(sharpness: 200)),
            StackPhoto(id: "p4", captureDate: base.addingTimeInterval(3), perceptualHash: 0, featurePrint: sceneB, quality: StackQuality(sharpness: 300)),
            StackPhoto(id: "p5", captureDate: base.addingTimeInterval(4), perceptualHash: 0, featurePrint: sceneBNear, quality: StackQuality(sharpness: 900)),
        ]

        let expected = detector.detect(withVectors)
        XCTAssertEqual(expected.stacks.count, 2)
        XCTAssertEqual(expected.stack(containing: "p1")?.memberIDs, ["p1", "p2", "p3"])
        XCTAssertEqual(expected.stack(containing: "p1")?.coverID, "p2")
        XCTAssertEqual(expected.stack(containing: "p4")?.memberIDs, ["p4", "p5"])
        XCTAssertEqual(expected.stack(containing: "p4")?.coverID, "p5")

        let clusterIDs = detector.visualClusterIDs(for: withVectors)
        // Compact: drop featurePrint completely, keeping only quality + visualClusterID.
        let compacted: [StackPhoto] = withVectors.map { photo in
            StackPhoto(
                id: photo.id,
                captureDate: photo.captureDate,
                perceptualHash: photo.perceptualHash,
                featurePrint: nil,
                visualClusterID: clusterIDs[photo.id],
                quality: photo.quality
            )
        }
        let actual = detector.detect(compacted)
        XCTAssertEqual(actual, expected, "Unloading featurePrint into visualClusterID must preserve exact stacks and covers")
    }

    func testVisualClusterIDsBreakAcrossFailedPhotoWithoutMergingNeighbours() {
        let detector = PhotoStackDetector()
        let vec: [Float] = [1, 0, 0, 0]
        let photos: [StackPhoto] = [
            StackPhoto(id: "a", captureDate: base.addingTimeInterval(0), perceptualHash: 0x0, featurePrint: vec),
            StackPhoto(id: "failed", captureDate: base.addingTimeInterval(1), perceptualHash: 0xFFFF_FFFF_FFFF_FFFF, featurePrint: nil),
            StackPhoto(id: "b", captureDate: base.addingTimeInterval(2), perceptualHash: 0x0, featurePrint: vec),
        ]
        let expected = detector.detect(photos)
        XCTAssertTrue(expected.isEmpty)

        let clusterIDs = detector.visualClusterIDs(for: photos)
        XCTAssertNil(clusterIDs["failed"])
        XCTAssertNotEqual(clusterIDs["a"], clusterIDs["b"])

        let compacted = photos.map { photo in
            StackPhoto(
                id: photo.id,
                captureDate: photo.captureDate,
                perceptualHash: photo.perceptualHash,
                featurePrint: nil,
                visualClusterID: clusterIDs[photo.id]
            )
        }
        XCTAssertEqual(detector.detect(compacted), expected)
    }

    func testVisualClusterIDsPreservePartiallyCompactedChainsInBothDirections() {
        let detector = PhotoStackDetector()
        let vecA: [Float] = [1, 0, 0, 0]
        let vecB: [Float] = [0, 1, 0, 0]

        func compact(_ photos: [StackPhoto]) -> [StackPhoto] {
            let clusterIDs = detector.visualClusterIDs(for: photos)
            return photos.map { photo in
                if photo.featurePrint != nil, let clusterID = clusterIDs[photo.id] {
                    return StackPhoto(
                        id: photo.id,
                        captureDate: photo.captureDate,
                        perceptualHash: photo.perceptualHash,
                        featurePrint: nil,
                        visualClusterID: clusterID,
                        quality: photo.quality
                    )
                }
                return photo
            }
        }

        // Case A: Late photo arrives AFTER an already-compacted burst.
        let trailing: [StackPhoto] = [
            StackPhoto(id: "p1", captureDate: base.addingTimeInterval(0), perceptualHash: 0, visualClusterID: "vc-p1"),
            StackPhoto(id: "p2", captureDate: base.addingTimeInterval(1), perceptualHash: 0, visualClusterID: "vc-p1"),
            StackPhoto(id: "p3", captureDate: base.addingTimeInterval(2), perceptualHash: 0, featurePrint: vecA),
        ]
        let trailingBefore = detector.detect(trailing)
        XCTAssertEqual(trailingBefore.stack(containing: "p1")?.memberIDs, ["p1", "p2", "p3"])
        let trailingIDs = detector.visualClusterIDs(for: trailing)
        XCTAssertEqual(trailingIDs["p3"], "vc-p1")
        XCTAssertEqual(detector.detect(compact(trailing)), trailingBefore)

        // Case B: Late photo arrives BEFORE an already-compacted burst (e.g. second camera or date edit).
        let leading: [StackPhoto] = [
            StackPhoto(id: "p0", captureDate: base.addingTimeInterval(0), perceptualHash: 0, featurePrint: vecA),
            StackPhoto(id: "p1", captureDate: base.addingTimeInterval(1), perceptualHash: 0, visualClusterID: "vc-p1"),
            StackPhoto(id: "p2", captureDate: base.addingTimeInterval(2), perceptualHash: 0, visualClusterID: "vc-p1"),
        ]
        let leadingBefore = detector.detect(leading)
        XCTAssertEqual(leadingBefore.stack(containing: "p0")?.memberIDs, ["p0", "p1", "p2"])
        let leadingIDs = detector.visualClusterIDs(for: leading)
        XCTAssertEqual(leadingIDs["p0"], "vc-p1")
        XCTAssertEqual(detector.detect(compact(leading)), leadingBefore)

        // Case C: Already-compacted prefix followed by a matching photo and a Vision-distinct photo.
        let splitAfter: [StackPhoto] = [
            StackPhoto(id: "m1", captureDate: base.addingTimeInterval(0), perceptualHash: 0, visualClusterID: "vc-m1"),
            StackPhoto(id: "m2", captureDate: base.addingTimeInterval(1), perceptualHash: 0, featurePrint: vecA),
            StackPhoto(id: "m3", captureDate: base.addingTimeInterval(2), perceptualHash: 0, featurePrint: vecB),
        ]
        let splitBefore = detector.detect(splitAfter)
        XCTAssertEqual(splitBefore.stack(containing: "m1")?.memberIDs, ["m1", "m2"])
        XCTAssertNil(splitBefore.stack(containing: "m3"))
        let splitIDs = detector.visualClusterIDs(for: splitAfter)
        XCTAssertEqual(splitIDs["m2"], "vc-m1")
        XCTAssertNotEqual(splitIDs["m3"], "vc-m1")
        XCTAssertEqual(detector.detect(compact(splitAfter)), splitBefore)

        // Case D: Uncompacted photo bridges two distinct already-compacted clusters.
        // Compaction must leave the bridging photo uncompacted rather than splitting the stack.
        let bridging: [StackPhoto] = [
            StackPhoto(id: "c1", captureDate: base.addingTimeInterval(0), perceptualHash: 0, visualClusterID: "vc-c1"),
            StackPhoto(id: "v2", captureDate: base.addingTimeInterval(1), perceptualHash: 0, featurePrint: vecA),
            StackPhoto(id: "c3", captureDate: base.addingTimeInterval(2), perceptualHash: 0, visualClusterID: "vc-c3"),
        ]
        let bridgingBefore = detector.detect(bridging)
        XCTAssertEqual(bridgingBefore.stack(containing: "c1")?.memberIDs, ["c1", "v2", "c3"])
        XCTAssertNil(detector.visualClusterIDs(for: bridging)["v2"])
        XCTAssertEqual(detector.detect(compact(bridging)), bridgingBefore)

        // Case E: Late photo inserted between two photos sharing an existing cluster ID
        // where dHash matches only the left neighbour — must not merge the right neighbour.
        let neighbourConflict: [StackPhoto] = [
            StackPhoto(id: "x1", captureDate: base.addingTimeInterval(0), perceptualHash: 0, visualClusterID: "vc-x"),
            StackPhoto(id: "x2", captureDate: base.addingTimeInterval(1), perceptualHash: 0, featurePrint: vecA),
            StackPhoto(id: "x3", captureDate: base.addingTimeInterval(2), perceptualHash: 0xFFFF_FFFF_FFFF_FFFF, visualClusterID: "vc-x"),
        ]
        let conflictBefore = detector.detect(neighbourConflict)
        XCTAssertEqual(conflictBefore.stack(containing: "x1")?.memberIDs, ["x1", "x2"])
        XCTAssertNil(conflictBefore.stack(containing: "x3"))
        XCTAssertNil(detector.visualClusterIDs(for: neighbourConflict)["x2"])
        XCTAssertEqual(detector.detect(compact(neighbourConflict)), conflictBefore)
    }

    func testVisualClusterIDsDoNotBakeMaximumSpanAcrossStackDecisionsOrTripSubsets() {
        let detector = PhotoStackDetector()
        let vecA: [Float] = [1, 0, 0, 0]

        // 18 identical shots 4 s apart (span 68 s > 60 s maximumSpan) with alternating
        // perceptual hashes so only Vision / visualClusterID can keep consecutive shots together.
        let photos: [StackPhoto] = (0..<18).map { index in
            StackPhoto(
                id: String(format: "p%02d", index),
                captureDate: base.addingTimeInterval(Double(index) * 4),
                perceptualHash: index.isMultiple(of: 2) ? 0 : 0xFFFF_FFFF_FFFF_FFFF,
                featurePrint: vecA
            )
        }

        let clusterIDs = detector.visualClusterIDs(for: photos)
        let compacted = photos.map { photo in
            StackPhoto(
                id: photo.id,
                captureDate: photo.captureDate,
                perceptualHash: photo.perceptualHash,
                featurePrint: nil,
                visualClusterID: clusterIDs[photo.id]
            )
        }

        // Full library: detect itself still enforces the 60 s maximumSpan identically.
        let fullBefore = detector.detect(photos)
        let fullAfter = detector.detect(compacted)
        XCTAssertEqual(fullAfter, fullBefore)
        XCTAssertEqual(fullBefore.stack(containing: "p00")?.memberIDs.count, 16)
        XCTAssertEqual(fullBefore.stack(containing: "p16")?.memberIDs, ["p16", "p17"])

        // StackDecision claims p00...p14: p15 (t=60 s) and p16 (t=64 s) must still stack.
        let decision = StackDecision(
            id: "stack-p00",
            memberIDs: (0..<15).map { String(format: "p%02d", $0) },
            isUnstacked: true
        )
        let decisionBefore = detector.detect(photos, decisions: [decision])
        let decisionAfter = detector.detect(compacted, decisions: [decision])
        XCTAssertEqual(decisionBefore.stack(containing: "p15")?.memberIDs, ["p15", "p16", "p17"])
        XCTAssertEqual(decisionAfter, decisionBefore)

        // Trip subset starting at p15: must still stack [p15, p16].
        let subsetBefore = detector.detect(Array(photos[15...16]))
        let subsetAfter = detector.detect(Array(compacted[15...16]))
        XCTAssertEqual(subsetBefore.stack(containing: "p15")?.memberIDs, ["p15", "p16"])
        XCTAssertEqual(subsetAfter, subsetBefore)
    }

    func testVisualClusterIDsFallbackToPerceptualHashOnMismatchedOrDegenerateVectors() {
        let detector = PhotoStackDetector()

        // Mismatched dimensions (e.g. Vision revision upgrade) with matching dHash -> stack preserved.
        let mismatchedSameHash: [StackPhoto] = [
            StackPhoto(id: "m1", captureDate: base.addingTimeInterval(0), perceptualHash: 0, featurePrint: [1, 0, 0, 0]),
            StackPhoto(id: "m2", captureDate: base.addingTimeInterval(1), perceptualHash: 0, featurePrint: [1, 0, 0, 0, 0, 0, 0, 0]),
        ]
        let mismatchSameBefore = detector.detect(mismatchedSameHash)
        XCTAssertEqual(mismatchSameBefore.stack(containing: "m1")?.memberIDs, ["m1", "m2"])
        let mismatchSameIDs = detector.visualClusterIDs(for: mismatchedSameHash)
        XCTAssertEqual(mismatchSameIDs["m1"], mismatchSameIDs["m2"])
        XCTAssertEqual(
            detector.detect(mismatchedSameHash.map {
                StackPhoto(id: $0.id, captureDate: $0.captureDate, perceptualHash: $0.perceptualHash, visualClusterID: mismatchSameIDs[$0.id])
            }),
            mismatchSameBefore
        )

        // Mismatched dimensions with differing dHash -> stay apart.
        let mismatchedDiffHash: [StackPhoto] = [
            StackPhoto(id: "d1", captureDate: base.addingTimeInterval(0), perceptualHash: 0, featurePrint: [1, 0, 0, 0]),
            StackPhoto(id: "d2", captureDate: base.addingTimeInterval(1), perceptualHash: 0xFFFF_FFFF_FFFF_FFFF, featurePrint: [1, 0, 0, 0, 0, 0, 0, 0]),
        ]
        let mismatchDiffBefore = detector.detect(mismatchedDiffHash)
        XCTAssertTrue(mismatchDiffBefore.isEmpty)
        let mismatchDiffIDs = detector.visualClusterIDs(for: mismatchedDiffHash)
        XCTAssertNotEqual(mismatchDiffIDs["d1"], mismatchDiffIDs["d2"])
        XCTAssertEqual(
            detector.detect(mismatchedDiffHash.map {
                StackPhoto(id: $0.id, captureDate: $0.captureDate, perceptualHash: $0.perceptualHash, visualClusterID: mismatchDiffIDs[$0.id])
            }),
            mismatchDiffBefore
        )

        // Zero vector (degenerate norm == 0) with matching dHash -> stack preserved.
        let zeroVector: [StackPhoto] = [
            StackPhoto(id: "z1", captureDate: base.addingTimeInterval(0), perceptualHash: 0, featurePrint: [0, 0, 0, 0]),
            StackPhoto(id: "z2", captureDate: base.addingTimeInterval(1), perceptualHash: 0, featurePrint: [1, 0, 0, 0]),
        ]
        let zeroBefore = detector.detect(zeroVector)
        XCTAssertEqual(zeroBefore.stack(containing: "z1")?.memberIDs, ["z1", "z2"])
        let zeroIDs = detector.visualClusterIDs(for: zeroVector)
        XCTAssertEqual(zeroIDs["z1"], zeroIDs["z2"])
        XCTAssertEqual(
            detector.detect(zeroVector.map {
                StackPhoto(id: $0.id, captureDate: $0.captureDate, perceptualHash: $0.perceptualHash, visualClusterID: zeroIDs[$0.id])
            }),
            zeroBefore
        )
    }
}
