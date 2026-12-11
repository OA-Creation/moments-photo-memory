import CoreGraphics
import Foundation
import MomentsCore
import XCTest
@testable import MomentsPhone

/// Unit tests for the iPhone Moments tab 4-tier pinch-to-zoom persistence,
/// visible-tile anchor tracking, and Apple-Photos `9 → 5` tap vs direct open
/// routing. Synthetic in-memory data only.
@MainActor
final class MomentsPinchZoomTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults?

    override func setUp() async throws {
        suiteName = "MomentsPinchZoomTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults?.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() async throws {
        if !suiteName.isEmpty {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        defaults = nil
    }

    func testPersistenceRoundTripsAllFourTiersAndResetsUnderUITesting() throws {
        let store: UserDefaults = try XCTUnwrap(defaults)

        // Fresh store defaults to 3 columns.
        XCTAssertEqual(
            MomentsGridZoomPersistence.loadInitialTier(defaults: store, arguments: []),
            .threeColumns
        )

        for tier in MomentsGridZoomTier.allCases {
            MomentsGridZoomPersistence.save(tier, defaults: store, arguments: [])
            XCTAssertEqual(
                MomentsGridZoomPersistence.loadInitialTier(defaults: store, arguments: []),
                tier
            )
        }

        // Invalid persisted integer falls back to 3 columns safely.
        store.set(99, forKey: MomentsGridZoomTier.storageKey)
        XCTAssertEqual(
            MomentsGridZoomPersistence.loadInitialTier(defaults: store, arguments: []),
            .threeColumns
        )

        // Valid stored 9-column preference is overridden to 3 columns during UI tests.
        MomentsGridZoomPersistence.save(.nineColumns, defaults: store, arguments: [])
        XCTAssertEqual(
            MomentsGridZoomPersistence.loadInitialTier(
                defaults: store,
                arguments: ["-MomentsUITesting"]
            ),
            .threeColumns
        )
    }

    func testVisiblePhotoTrackerResolvesAnchorNearestPinchCentroidAcrossSections() {
        let tracker = MomentsVisiblePhotoTracker()
        let sectionA = makeSection(id: "sec-a", photoIDs: ["a1", "a2", "a3", "a4", "a5", "a6"])
        let sectionB = makeSection(id: "sec-b", photoIDs: ["b1", "b2", "b3"])
        let sections = [sectionA, sectionB]

        // Before any cell appears, falls back to first photo in grid.
        XCTAssertEqual(
            tracker.anchorPhotoID(
                in: sections,
                tier: .threeColumns,
                normalizedCentroid: CGPoint(x: 0.5, y: 0.5)
            ),
            "a1"
        )

        // Simulate second row of sectionA + first row of sectionB visible (6 tiles, 2 rows of 3).
        for id in ["a4", "a5", "a6", "b1", "b2", "b3"] {
            tracker.markVisible(id)
        }
        XCTAssertEqual(
            tracker.anchorPhotoID(
                in: sections,
                tier: .threeColumns,
                normalizedCentroid: CGPoint(x: 0.0, y: 0.0)
            ),
            "a4"
        )
        XCTAssertEqual(
            tracker.anchorPhotoID(
                in: sections,
                tier: .threeColumns,
                normalizedCentroid: CGPoint(x: 0.5, y: 1.0)
            ),
            "b2"
        )
        XCTAssertEqual(
            tracker.anchorPhotoID(
                in: sections,
                tier: .threeColumns,
                normalizedCentroid: CGPoint(x: 1.0, y: 1.0)
            ),
            "b3"
        )

        // Hiding top visible row shifts top-left anchor cleanly to sectionB's first tile.
        for id in ["a4", "a5", "a6"] {
            tracker.markHidden(id)
        }
        XCTAssertEqual(
            tracker.anchorPhotoID(
                in: sections,
                tier: .threeColumns,
                normalizedCentroid: CGPoint(x: 0.0, y: 0.0)
            ),
            "b1"
        )

        tracker.reset()
        XCTAssertTrue(tracker.visibleIDs.isEmpty)
    }

    func testNineColumnTapStepsToFiveWithoutPushingRouterWhileFiveThreeOneOpenPhoto() {
        let router = PhoneRouter()

        // 9 columns -> step down to 5 columns (does not push onto momentsPath).
        if case .stepDownToFiveColumns(let anchorID) = MomentsGridZoomTier.nineColumns.tapAction(for: "photo-9") {
            XCTAssertEqual(anchorID, "photo-9")
        } else {
            XCTFail("Expected 9-column tap to step down to 5 columns")
        }
        XCTAssertTrue(router.momentsPath.isEmpty)

        // 5, 3, and 1 columns -> open photo directly on PhoneRouter.
        for tier in [MomentsGridZoomTier.fiveColumns, .threeColumns, .oneColumn] {
            let photoID = "photo-\(tier.columnCount)"
            if case .openPhoto(let id) = tier.tapAction(for: photoID) {
                MomentsGridProjection.openPhoto(id, on: router)
            } else {
                XCTFail("Expected \(tier.columnCount)-column tap to open photo directly")
            }
        }
        XCTAssertEqual(router.tab, .moments)
        XCTAssertEqual(
            router.momentsPath,
            [
                .photo("photo-5", memoryID: nil),
                .photo("photo-3", memoryID: nil),
                .photo("photo-1", memoryID: nil),
            ]
        )
    }

    private func makeSection(id: String, photoIDs: [String]) -> MomentsGridSection {
        MomentsGridSection(
            id: id,
            chapterID: id,
            title: "Chapter \(id)",
            startDate: nil,
            endDate: nil,
            isShared: true,
            photos: photoIDs.map { photoID in
                MomentsPhotoEntry(
                    id: photoID,
                    chapterID: id,
                    chapterName: "Chapter \(id)",
                    title: "",
                    date: nil,
                    isVideo: false,
                    isFavorite: false,
                    writers: nil,
                    placeNames: [],
                    memoryTexts: [],
                    commentTexts: []
                )
            }
        )
    }
}
