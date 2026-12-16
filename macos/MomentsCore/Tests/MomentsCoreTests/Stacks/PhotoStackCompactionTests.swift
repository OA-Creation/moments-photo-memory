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
        let compactedViaQuality: [StackPhoto] = withVectors.map { photo in
            var quality = photo.quality
            quality?.visualClusterID = clusterIDs[photo.id]
            return StackPhoto(
                id: photo.id,
                captureDate: photo.captureDate,
                perceptualHash: photo.perceptualHash,
                featurePrint: nil,
                quality: quality
            )
        }
        let actual = detector.detect(compactedViaQuality)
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
}
