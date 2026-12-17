import Foundation
import XCTest
@testable import MomentsCore

/// Pins the `SyncWireNames` read-only circle gate helpers (`circleAllowedTypes`,
/// `isPermitted(_:in:)`, `isCircleZoneName(_:)`) on Linux and macOS.
final class CircleWireGateTests: XCTestCase {
    private static let expectedCircleAllowed: Set<SyncRecordType> = [
        .circleMeta,
        .dailyMoment,
        .dailyReply,
        .dailyReaction
    ]

    func testCircleAllowedTypesMatchesExactFourDailyTypes() {
        XCTAssertEqual(SyncWireNames.circleAllowedTypes, Self.expectedCircleAllowed)
        XCTAssertEqual(SyncWireNames.circleAllowedTypes.count, 4)

        let spacesDerived = Set(SyncRecordType.allCases.filter { $0.spaces.contains(.circle) })
        XCTAssertEqual(spacesDerived, SyncWireNames.circleAllowedTypes)
    }

    func testIsPermittedBlocksEveryNonDailyTypeInCircleAndAllowsDailyFour() {
        let nonDaily = SyncRecordType.allCases.filter { !Self.expectedCircleAllowed.contains($0) }
        XCTAssertEqual(nonDaily.count, 22)

        for type in nonDaily {
            XCTAssertFalse(SyncWireNames.isPermitted(type, in: .circle), "\(type.rawValue) must not be permitted in .circle")
            XCTAssertNil(SyncWireNames.recordTypeName(type, in: .circle))
            XCTAssertNil(SyncWireNames.decode(recordTypeName: type.rawValue, in: .circle))
            XCTAssertNil(SyncWireNames.decode(recordTypeName: SyncWireNames.ownPrefix + type.rawValue, in: .circle))
            XCTAssertTrue(SyncWireNames.encryptedFields(type, in: .circle).isEmpty)
        }

        for type in Self.expectedCircleAllowed {
            XCTAssertTrue(SyncWireNames.isPermitted(type, in: .circle), "\(type.rawValue) must be permitted in .circle")
            XCTAssertEqual(SyncWireNames.recordTypeName(type, in: .circle), type.rawValue)
            XCTAssertEqual(SyncWireNames.decode(recordTypeName: type.rawValue, in: .circle), type)
            XCTAssertNil(SyncWireNames.decode(recordTypeName: SyncWireNames.ownPrefix + type.rawValue, in: .circle))
            XCTAssertTrue(SyncWireNames.encryptedFields(type, in: .circle).isEmpty)
        }

        XCTAssertNil(SyncWireNames.decode(recordTypeName: "", in: .circle))
        XCTAssertNil(SyncWireNames.decode(recordTypeName: SyncSchema.deviceRecordType, in: .circle))
        XCTAssertNil(SyncWireNames.decode(recordTypeName: "cloudkit.share", in: .circle))
    }

    func testIsCircleZoneNameMatchesPrefixIncludingMalformedSuffixes() {
        XCTAssertTrue(SyncWireNames.isCircleZoneName(SyncStateStore.circleZoneName(for: "circle-1")))
        XCTAssertTrue(SyncWireNames.isCircleZoneName("moments-circle-"))
        XCTAssertTrue(SyncWireNames.isCircleZoneName("moments-circle-moments-shared"))

        XCTAssertFalse(SyncWireNames.isCircleZoneName(SyncStateStore.defaultZoneName))
        XCTAssertFalse(SyncWireNames.isCircleZoneName(SyncStateStore.ownZoneName))
        XCTAssertFalse(SyncWireNames.isCircleZoneName(SyncStateStore.ownPreviewsZoneName))
        XCTAssertFalse(SyncWireNames.isCircleZoneName("Moments"))
        XCTAssertFalse(SyncWireNames.isCircleZoneName(""))
    }

    func testSharedOwnAndOwnPreviewsWireMappingIsUnchanged() {
        let legacyShared: Set<SyncRecordType> = [
            .place, .tag, .trip, .mediaItem, .previewAsset, .memory, .memoryRevision,
            .mediaTag, .favorite, .placeOverride, .userGroup, .userGroupItem,
            .photoNote, .placeNote, .collectionMemory, .comment
        ]
        let legacyOwn: Set<SyncRecordType> = [
            .place, .tag, .trip, .mediaItem, .memory, .memoryRevision,
            .mediaTag, .favorite, .placeOverride, .userGroup, .userGroupItem,
            .photoNote, .placeNote, .collectionMemory, .comment,
            .person, .peopleGroup, .knownPlaceBook, .faceObservation
        ]

        for type in legacyShared {
            XCTAssertTrue(SyncWireNames.isPermitted(type, in: .shared))
            XCTAssertEqual(SyncWireNames.recordTypeName(type, in: .shared), type.rawValue)
            XCTAssertEqual(SyncWireNames.decode(recordTypeName: type.rawValue, in: .shared), type)
            XCTAssertTrue(SyncWireNames.encryptedFields(type, in: .shared).isEmpty)
        }

        for type in legacyOwn {
            XCTAssertTrue(SyncWireNames.isPermitted(type, in: .own))
            XCTAssertEqual(SyncWireNames.recordTypeName(type, in: .own), "Own" + type.rawValue)
            XCTAssertEqual(SyncWireNames.decode(recordTypeName: "Own" + type.rawValue, in: .own), type)
            let expectedEncrypted = Set(type.spec.fields.filter { $0.kind != .asset }.map(\.name))
                .union([SyncSchema.idField, SyncSchema.formatField])
            XCTAssertEqual(SyncWireNames.encryptedFields(type, in: .own), expectedEncrypted)
        }

        XCTAssertTrue(SyncWireNames.isPermitted(.previewAsset, in: .ownPreviews))
        XCTAssertEqual(SyncWireNames.recordTypeName(.previewAsset, in: .ownPreviews), "OwnPreviewAsset")
        XCTAssertEqual(SyncWireNames.decode(recordTypeName: "OwnPreviewAsset", in: .ownPreviews), .previewAsset)
        XCTAssertEqual(
            SyncWireNames.encryptedFields(.previewAsset, in: .ownPreviews),
            ["mediaID", "updatedAt", "updatedBy", SyncSchema.idField, SyncSchema.formatField]
        )
    }
}
