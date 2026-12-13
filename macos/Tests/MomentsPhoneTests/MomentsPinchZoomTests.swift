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

    func testVisiblePhotoTrackerFollowsTilesOnAndOffScreen() {
        let tracker = MomentsVisiblePhotoTracker()
        for id in ["a4", "a5", "b1"] {
            tracker.markVisible(id)
        }
        tracker.markHidden("a4")
        XCTAssertEqual(tracker.visibleIDs, ["a5", "b1"])
        tracker.reset()
        XCTAssertTrue(tracker.visibleIDs.isEmpty)
    }

    /// Tiles report where they are only while a pinch is on, so scrolling
    /// never pays for it (maple 2026-12-12).
    func testTileFramesAreReportedOnlyWhileAPinchIsOn() {
        let frames = MomentsPinchFrames()
        var told: [String] = []
        frames.onReport = { (id: String, _: CGRect) in told.append(id) }

        frames.report("p1", frame: CGRect(x: 0, y: 0, width: 120, height: 120))
        XCTAssertFalse(frames.isMeasuring)
        XCTAssertTrue(told.isEmpty, "no pinch: nothing is reported")

        frames.start()
        XCTAssertTrue(frames.isMeasuring)
        frames.report("p1", frame: CGRect(x: 0, y: 0, width: 120, height: 120))
        frames.report("p1", frame: CGRect(x: 0, y: 40, width: 78, height: 78))
        XCTAssertEqual(told, ["p1", "p1"])

        frames.stop()
        XCTAssertFalse(frames.isMeasuring)
        frames.report("p2", frame: CGRect(x: 0, y: 0, width: 120, height: 120))
        XCTAssertEqual(told, ["p1", "p1"])
    }

    /// The grid's pinch is a system pinch that cancels the tap under it, may
    /// run with the grid's scroll and the sideways-swipe guard, and never
    /// with the long-press menu or another pan.
    func testThePinchCancelsTapsAndLeavesTheMenuAlone() throws {
        let page = UIView(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let hooks = MomentsPinchHooks(
            frames: MomentsPinchFrames(),
            currentTier: { .threeColumns },
            isEnabled: { true },
            reduceMotion: false,
            onEvent: { _ in }
        )
        MomentsPinchCoordinator.attach(to: page, navigationController: nil, hooks: hooks)
        MomentsPinchCoordinator.attach(to: page, navigationController: nil, hooks: hooks)
        let pinches: [UIGestureRecognizer] = (page.gestureRecognizers ?? []).filter { $0.name == "moments.gridPinch" }
        XCTAssertEqual(pinches.count, 1, "attaching twice must add one pinch")
        let pinch = try XCTUnwrap(pinches.first as? UIPinchGestureRecognizer)
        let coordinator = try XCTUnwrap(pinch.delegate as? MomentsPinchCoordinator)
        XCTAssertTrue(pinch.cancelsTouchesInView, "a pinch must cancel the tap on the photo under it")
        XCTAssertFalse(pinch.delaysTouchesBegan, "a tap must not wait for the pinch")

        let scroll = UIScrollView(frame: page.bounds)
        page.addSubview(scroll)
        XCTAssertTrue(coordinator.gestureRecognizer(pinch, shouldRecognizeSimultaneouslyWith: scroll.panGestureRecognizer))

        let guardView = UIView(frame: page.bounds)
        PhoneSidewaysSwipeGuard.attach(to: guardView)
        let sideways = try XCTUnwrap(guardView.gestureRecognizers?.first { $0.name == "moments.sidewaysSwipeGuard" })
        XCTAssertTrue(coordinator.gestureRecognizer(pinch, shouldRecognizeSimultaneouslyWith: sideways))

        // What SwiftUI hangs on the grid's own scroll view (PR #583 review
        // S1): the long-press menu's driver, a tile's tap, any other pan,
        // and a real context-menu interaction's recognizers.
        let menuDriver = UILongPressGestureRecognizer()
        menuDriver.name = "com.apple.UIKit.longPressClickDriverPrimary"
        scroll.addGestureRecognizer(menuDriver)
        let tap = UITapGestureRecognizer()
        scroll.addGestureRecognizer(tap)
        let otherPan = UIPanGestureRecognizer()
        scroll.addGestureRecognizer(otherPan)
        let before: Set<ObjectIdentifier> = Set((scroll.gestureRecognizers ?? []).map(ObjectIdentifier.init))
        scroll.addInteraction(UIContextMenuInteraction(delegate: MenuDelegate()))
        let menuRecognizers: [UIGestureRecognizer] = (scroll.gestureRecognizers ?? []).filter {
            !before.contains(ObjectIdentifier($0))
        }
        XCTAssertFalse(menuRecognizers.isEmpty, "the context-menu interaction added no recognizers to test")
        for other in [menuDriver, tap, otherPan] + menuRecognizers {
            XCTAssertTrue(other.view === scroll)
            XCTAssertFalse(
                coordinator.gestureRecognizer(pinch, shouldRecognizeSimultaneouslyWith: other),
                "the pinch must not run with \(other) on the grid's scroll view"
            )
        }
        XCTAssertFalse(coordinator.gestureRecognizer(pinch, shouldRecognizeSimultaneouslyWith: UIPanGestureRecognizer()))
        XCTAssertFalse(coordinator.gestureRecognizer(pinch, shouldRecognizeSimultaneouslyWith: UITapGestureRecognizer()))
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

private final class MenuDelegate: NSObject, UIContextMenuInteractionDelegate {
    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        nil
    }
}
